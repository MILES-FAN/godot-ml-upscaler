// SPDX-License-Identifier: MIT
// Contexts and jobs, the same for every upscaling library.
#include "ml_upscaler.h"

static const Backend *const BACKENDS[] = { &XESS, &FSR3, &FSR4, &DLSS }; // order also in internal/bridge.gd
static const int KINDS = 4, MAX_CONTEXTS = 16, JOB_SLOTS = 32, RETIRE_FRAMES = 8, MISSED_MAX = 60;
static Context g_contexts[MAX_CONTEXTS];
static struct {
	Job job;
	int64_t handle;
	uint32_t id;
} g_jobs[JOB_SLOTS];
static uint32_t g_next_job = 1;
static int g_missed = 0; // jobs since the last one whose dispatch was seen
static volatile LONG g_executed = 0, g_failed[KINDS] = {};
static SRWLOCK g_lock = SRWLOCK_INIT;

struct Guard {
	Guard() { AcquireSRWLockExclusive(&g_lock); }
	~Guard() { ReleaseSRWLockExclusive(&g_lock); }
};

const char *backend_version(int64_t kind) { return kind >= 0 && kind < KINDS ? BACKENDS[kind]->version() : ""; }
bool backend_failed(int64_t kind) { return kind >= 0 && kind < KINDS && (g_failed[kind] != 0 || *BACKENDS[kind]->crashed); }
int64_t backend_executed() { return g_executed; }

int64_t backend_create(const ContextRequest &rq) {
	if (rq.kind >= KINDS) {
		return -1;
	}
	const Backend &b = *BACKENDS[rq.kind];
	if (!b.version()[0]) {
		return -2;
	}
	Context c = {};
	c.device = (void *)rq.device;
	c.output_w = rq.output_w;
	c.output_h = rq.output_h;
	c.kind = (int)rq.kind;
	if (!b.create(rq, c)) {
		return c.unsupported ? -5 : -3;
	}
	{
		Guard guard;
		for (int i = 0; i < MAX_CONTEXTS; i++) {
			if (!g_contexts[i].library) {
				g_contexts[i] = c;
				report("%s %s: %ux%u to %ux%u, takes %ux%u to %ux%u\n", b.name, b.version(), rq.render_w, rq.render_h, rq.output_w, rq.output_h, c.min_w, c.min_h, c.max_w, c.max_h);
				return i + 1;
			}
		}
	}
	b.destroy(c);
	set_error("too many viewports");
	return -4;
}

static Context *context_at(int64_t handle) {
	return handle >= 1 && handle <= MAX_CONTEXTS && g_contexts[handle - 1].library ? &g_contexts[handle - 1] : nullptr;
}
static void wait_idle(const Context &c) {
	if (g_d3d12) {
		d3d12_wait_idle();
	} else {
		layer_wait_idle((VkDevice)c.device);
	}
}
static void destroy(Context &slot) {
	Context c = slot;
	slot = {};
	BACKENDS[c.kind]->destroy(c);
}

bool backend_fits(int64_t handle, uint32_t render_w, uint32_t render_h, uint32_t output_w, uint32_t output_h) {
	Guard guard;
	const Context *c = context_at(handle);
	return c && c->retire == 0 && c->output_w == output_w && c->output_h == output_h && render_w >= c->min_w && render_h >= c->min_h && render_w <= c->max_w && render_h <= c->max_h;
}
void backend_retire(int64_t handle) {
	Guard guard;
	Context *c = context_at(handle);
	if (c && c->retire == 0) {
		c->retire = RETIRE_FRAMES;
	}
}
void backend_tick() {
	Guard guard;
	for (Context &c : g_contexts) {
		if (c.library && c.retire > 0 && --c.retire == 0) {
			if (g_d3d12) { // there the frames are counted by the main loop, which may not have drawn
				wait_idle(c);
			}
			destroy(c);
		}
	}
}
void backend_drop_all(void *device) {
	Guard guard;
	for (Context &c : g_contexts) {
		if (c.library && (!device || c.device == device)) {
			wait_idle(c);
			destroy(c);
		}
	}
	if (device) {
		if (g_d3d12) {
			d3d12_wait_idle();
		} else {
			layer_wait_idle((VkDevice)device);
		}
	}
	dlss_shutdown(device);
}

int64_t backend_queue(int64_t handle, const Job &job) {
	Guard guard;
	const Context *c = context_at(handle);
	if (!c || c->retire || backend_failed(c->kind)) {
		return 0;
	}
	if (++g_missed > MISSED_MAX) { // another program sits between the engine and the graphics driver
		set_error("the upscaler's place in the frame was not found");
		InterlockedExchange(&g_failed[c->kind], 1);
		return 0;
	}
	const uint32_t id = g_next_job++;
	if (g_next_job == 0) {
		g_next_job = 1;
	}
	g_jobs[id % JOB_SLOTS] = { job, handle, id };
	return id;
}

bool backend_run(uint32_t id, void *cmd) {
	Guard guard;
	auto &slot = g_jobs[id % JOB_SLOTS];
	Context *c = slot.id == id ? context_at(slot.handle) : nullptr;
	if (!c || *BACKENDS[c->kind]->crashed) {
		return false;
	}
	slot.id = 0;
	g_missed = 0;
	if (BACKENDS[c->kind]->record(*c, slot.job, cmd) < 0) {
		InterlockedExchange(&g_failed[c->kind], 1);
	} else {
		InterlockedIncrement(&g_executed);
	}
	return true; // also after an error: the bound pipeline may be the library's by then
}
