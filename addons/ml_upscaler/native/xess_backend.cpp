// SPDX-License-Identifier: MIT
// Intel XeSS Super Resolution on Vulkan and Direct3D 12. Intel's libxess.dll is loaded as it is: its licence forbids changing it, on
// disk and in memory. The declarations below mirror xess.h, xess_vk.h and xess_d3d12.h of the XeSS SDK 3.0.2.
#include "ml_upscaler.h"

#include <stdio.h>

struct Size {
	uint32_t w, h;
};
struct XeView {
	VkImageView view;
	VkImage image;
	VkImageSubresourceRange range;
	VkFormat format;
	uint32_t w, h;
};
template <typename Image> // XeView, or ID3D12Resource * as void *
struct XeExecute {
	Image color, velocity, depth, exposure, mask, output;
	float jitter_x, jitter_y, exposure_scale;
	uint32_t reset, w, h;
	Size bases[6];
};
struct XeExecuteD3D12 {
	XeExecute<void *> common;
	void *heap; // nullptr = its own
	uint32_t heap_offset;
};
struct XeInit {
	Size output;
	int quality;
	uint32_t flags, creation_mask, visible_mask;
	void *buffer_heap;
	uint64_t buffer_offset;
	void *texture_heap;
	uint64_t texture_offset;
	void *cache;
};
struct XeVersion {
	uint16_t major, minor, patch, reserved;
};
static_assert(sizeof(XeView) == 48 && sizeof(XeExecute<XeView>) == 360 && sizeof(XeExecuteD3D12) == 136 && sizeof(XeInit) == 64, "XeSS layout");

enum { QUALITY_ULTRA_PERFORMANCE = 100, QUALITY_AA = 106 };
enum { FLAG_INVERTED_DEPTH = 1 << 1, FLAG_RESPONSIVE_MASK = 1 << 3, FLAG_AUTOEXPOSURE = 1 << 8 };

static struct {
	int (*version)(XeVersion *);
	int (*create_vulkan)(void *instance, void *physical, void *device, void **);
	int (*create_d3d12)(void *device, void **);
	int (*init)(void *, const XeInit *);
	int (*execute)(void *, void *cmd, const void *);
	int (*destroy)(void *);
	int (*input_size)(void *, const Size *, int, Size *, Size *, Size *);
	int (*velocity_scale)(void *, float, float);
	int (*log)(void *, int, void (*)(const char *, int));
} xe;
static char g_version[32] = "";
static bool g_tried = false;
static bool g_crashed = false; // a call raised an exception: the library is not called again

static const char *version();
static bool create(const ContextRequest &rq, Context &c);
static void destroy(Context &c);
static int record(Context &c, const Job &j, void *cmd);
extern const Backend XESS = { "XeSS", version, create, destroy, record, &g_crashed };

static void on_message(const char *text, int level) { report("XeSS %s: %s\n", level >= 3 ? "error" : "warning", text); }

static const char *version() {
	if (g_tried) {
		return g_version;
	}
	g_tried = true;
	wchar_t path[MAX_PATH];
	swprintf_s(path, L"%slibxess.dll", g_dir);
	HMODULE dll = LoadLibraryExW(path, nullptr, LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR | LOAD_LIBRARY_SEARCH_DEFAULT_DIRS);
	if (!dll) {
		set_error("libxess.dll not loaded, Windows error %lu", GetLastError());
		return g_version;
	}
	const struct {
		const char *name;
		void *target;
	} symbols[] = {
		{ "xessGetVersion", &xe.version },
		{ "xessVKCreateContext", &xe.create_vulkan },
		{ "xessD3D12CreateContext", &xe.create_d3d12 },
		{ g_d3d12 ? "xessD3D12Init" : "xessVKInit", &xe.init },
		{ g_d3d12 ? "xessD3D12Execute" : "xessVKExecute", &xe.execute },
		{ "xessDestroyContext", &xe.destroy },
		{ "xessGetOptimalInputResolution", &xe.input_size },
		{ "xessSetVelocityScale", &xe.velocity_scale },
		{ "xessSetLoggingCallback", &xe.log },
	};
	for (const auto &s : symbols) {
		if (!(*(FARPROC *)s.target = GetProcAddress(dll, s.name))) {
			set_error("libxess.dll lacks %s", s.name);
			return g_version;
		}
	}
	XeVersion v = {};
	if (guarded(XESS, [&] { return xe.version(&v); }) == 0) {
		sprintf_s(g_version, "%u.%u.%u", v.major, v.minor, v.patch);
	}
	return g_version;
}

static bool create(const ContextRequest &rq, Context &c) {
	if (g_d3d12 && !d3d12_hook(c.device, (void *)rq.instance)) {
		return false;
	}
	if (!g_d3d12 && layer_device((VkDevice)c.device) != DEVICE_XESS) {
		set_error("the Vulkan device lacks the features XeSS needs");
		return false;
	}
	void *xess = nullptr;
	int r = guarded(XESS, [&] { return g_d3d12 ? xe.create_d3d12(c.device, &xess) : xe.create_vulkan((void *)rq.instance, (void *)rq.physical, c.device, &xess); });
	if (r < 0 || !xess) { // above 0 is a warning, such as an old driver
		if (!g_crashed) {
			set_error("XeSS: creating a context returned %d", r);
		}
		return false;
	}
	guarded(XESS, [&] { return xe.log(xess, 2, on_message); });
	// The best quality setting that takes this render size. Each has its own range of sizes.
	XeInit init = {};
	init.output = { rq.output_w, rq.output_h };
	for (int q = QUALITY_AA; q >= QUALITY_ULTRA_PERFORMANCE && !init.quality; q--) {
		Size best = {}, smallest = {}, largest = {};
		if (guarded(XESS, [&] { return xe.input_size(xess, &init.output, q, &best, &smallest, &largest); }) == 0 && rq.render_w >= smallest.w && rq.render_h >= smallest.h && rq.render_w <= largest.w && rq.render_h <= largest.h) {
			init.quality = q;
			c.min_w = smallest.w;
			c.min_h = smallest.h;
			c.max_w = largest.w;
			c.max_h = largest.h;
		}
	}
	init.flags = FLAG_INVERTED_DEPTH | FLAG_RESPONSIVE_MASK | FLAG_AUTOEXPOSURE;
	r = init.quality ? guarded(XESS, [&] { return xe.init(xess, &init); }) : -1;
	if (r >= 0) {
		c.library = xess;
		return true;
	}
	if (!g_crashed) {
		if (init.quality) {
			set_error("XeSS: init returned %d", r);
		} else {
			set_error("XeSS cannot upscale %ux%u to %ux%u", rq.render_w, rq.render_h, rq.output_w, rq.output_h);
		}
		guarded(XESS, [&] { return xe.destroy(xess); });
	}
	return false;
}
static void destroy(Context &c) {
	guarded(XESS, [&] { return xe.destroy(c.library); });
}

static void set(void *&image, const ImageRef &ref, uint32_t, uint32_t) { image = (void *)ref.image; }
static void set(XeView &image, const ImageRef &ref, uint32_t w, uint32_t h) {
	image = { (VkImageView)ref.view, (VkImage)ref.image, { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 }, (VkFormat)ref.format, w, h };
}
static float half(float v) { return v < -0.5f ? -0.5f : v > 0.5f ? 0.5f : v; }

template <typename Image>
static void fill(XeExecute<Image> &e, const Job &j) {
	set(e.color, j.color, j.render_w, j.render_h);
	set(e.velocity, j.motion, j.render_w, j.render_h);
	set(e.depth, j.depth, j.render_w, j.render_h);
	set(e.mask, j.mask, j.render_w, j.render_h); // 1 = ignore the history here, 0 = XeSS decides
	set(e.output, j.output, j.output_w, j.output_h);
	e.jitter_x = half(j.jitter_x);
	e.jitter_y = half(j.jitter_y);
	e.exposure_scale = 1.0f;
	e.reset = j.reset;
	e.w = j.render_w;
	e.h = j.render_h;
}
static int record(Context &c, const Job &j, void *cmd) {
	XeExecute<XeView> vulkan = {};
	XeExecuteD3D12 d3d12 = {};
	if (g_d3d12) {
		fill(d3d12.common, j);
	} else {
		fill(vulkan, j);
	}
	const int r = guarded(XESS, [&] {
		const int scale = xe.velocity_scale(c.library, (float)j.render_w, (float)j.render_h); // Godot's motion is in parts of the picture
		return scale < 0 ? scale : xe.execute(c.library, cmd, g_d3d12 ? (const void *)&d3d12 : &vulkan);
	});
	if (r < 0 && !g_crashed) {
		set_error("XeSS: execute returned %d", r);
	}
	return r;
}
