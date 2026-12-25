// SPDX-License-Identifier: MIT
// AMD FSR 3.1 and FSR 4 on Vulkan and Direct3D 12, from AMD's signed DLLs of the FSR SDK 2.4.0. They are used as they are,
// but for the development option in fsr_force.cpp. The declarations below mirror ffx_api.h, ffx_api_types.h, ffx_upscale.h, ffx_api_vk.h and ffx_api_dx12.h.
#include "ml_upscaler.h"

#include <stdio.h>
#include <string.h>

#include <string>

struct Header {
	uint64_t type;
	const void *next;
};
struct Size {
	uint32_t w, h;
};
struct Float2 {
	float x, y;
};
typedef void (*Message)(uint32_t type, const wchar_t *text);
struct DeviceInfo {
	VkDevice device;
	VkPhysicalDevice physical;
	PFN_vkGetDeviceProcAddr proc;
};
struct GetVersions {
	Header h;
	uint64_t effect;
	void *device;
	uint64_t *count, *ids;
	const char **names;
};
struct ChooseVersion {
	Header h;
	uint64_t id;
};
struct ApiVersion {
	Header h;
	uint32_t version;
};
struct UseVulkan {
	Header h;
	DeviceInfo device;
};
struct UseD3D12 {
	Header h;
	void *device;
};
struct CreateUpscale {
	Header h;
	uint32_t flags;
	Size render, output;
	Message message;
};
struct Resource {
	void *image;
	uint32_t type, format, w, h, depth, mips, flags, usage;
	uint32_t state;
};
struct Dispatch {
	Header h;
	void *cmd;
	Resource color, depth, motion, exposure, reactive, composition, output;
	Float2 jitter, motion_scale;
	Size render, upscale;
	bool sharpen;
	float sharpness, delta_ms, pre_exposure;
	bool reset;
	float z_near, z_far, fov_y, meters;
	uint32_t flags;
};
static_assert(sizeof(Resource) == 48 && sizeof(CreateUpscale) == 48 && sizeof(Dispatch) == 432, "FSR layout");

enum : uint64_t {
	EFFECT_UPSCALE = 0x10000,
	TYPE_GET_VERSIONS = 4,
	TYPE_CHOOSE_VERSION = 5,
	TYPE_USE_VULKAN = 0x01000003,
	TYPE_USE_D3D12 = 2,
	TYPE_CREATE = EFFECT_UPSCALE,
	TYPE_DISPATCH = EFFECT_UPSCALE | 1,
	TYPE_API_VERSION = EFFECT_UPSCALE | 0x0b,
};
enum { FLAG_HDR = 1 << 0, FLAG_INVERTED_DEPTH = 1 << 3, FLAG_AUTOEXPOSURE = 1 << 5, FLAG_DYNAMIC_RESOLUTION = 1 << 6, FLAG_CHECKS = 1 << 7 };
enum { STATE_WRITE = 1 << 1, STATE_READ = (1 << 2) | (1 << 3) };
static const uint32_t API_VERSION = (4u << 22) | (1u << 12) | 2u; // of the headers mirrored here, not of the upscaler

static struct {
	uint32_t (*create)(void **, const Header *, const void *);
	uint32_t (*destroy)(void **, const void *);
	uint32_t (*query)(void **, Header *);
	uint32_t (*dispatch)(void **, const Header *);
} ffx;
static PFN_vkGetDeviceProcAddr g_proc = nullptr;
static char g_version[2][32] = {}; // of 3.1 and of 4
static char g_fsr4_error[256] = "";
static const char *g_forced = ""; // see fsr_force.cpp
static bool g_tried = false;
static bool g_crashed = false;

const char *fsr_force(HMODULE module);
template <int I> static const char *version();
static bool create(const ContextRequest &rq, Context &c);
static void destroy(Context &c);
static int record(Context &c, const Job &j, void *cmd);
extern const Backend FSR3 = { "FSR", version<0>, create, destroy, record, &g_crashed };
extern const Backend FSR4 = { "FSR", version<1>, create, destroy, record, &g_crashed }; // the same library: one crash ends both

static void on_message(uint32_t type, const wchar_t *text) { // it repeats itself each frame, once is enough
	static volatile LONG seen[16] = {};
	LONG hash = 17;
	for (const wchar_t *c = text; *c; c++) {
		hash = (LONG)((ULONG)hash * 31 + *c);
	}
	for (volatile LONG &s : seen) {
		const LONG before = InterlockedCompareExchange(&s, hash, 0);
		if (before == hash) {
			return;
		}
		if (before == 0) {
			break;
		}
	}
	report("FSR %s: %ls\n", type == 0 ? "error" : "warning", text);
}

static void load() {
	if (g_tried) {
		return;
	}
	g_tried = true;
	const wchar_t *const api = g_d3d12 ? L"dx12" : L"vk";
	wchar_t path[MAX_PATH];
	swprintf_s(path, L"%samd_fidelityfx_loader_%s.dll", g_dir, api); // finds amd_fidelityfx_upscaler_... beside it
	HMODULE dll = LoadLibraryExW(path, nullptr, LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR | LOAD_LIBRARY_SEARCH_DEFAULT_DIRS);
	if (!dll) {
		set_error("amd_fidelityfx_loader_%ls.dll not loaded, Windows error %lu", api, GetLastError());
		return;
	}
	swprintf_s(path, L"%samd_fidelityfx_upscaler_%s.dll", g_dir, api);
	if (GetFileAttributesW(path) == INVALID_FILE_ATTRIBUTES) {
		set_error("amd_fidelityfx_upscaler_%ls.dll is missing", api);
		return;
	}
	if (GetEnvironmentVariableW(L"ML_UPSCALER_FSR4_FORCE", nullptr, 0) > 0) {
		HMODULE upscaler = LoadLibraryExW(path, nullptr, LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR | LOAD_LIBRARY_SEARCH_DEFAULT_DIRS);
		g_forced = upscaler ? fsr_force(upscaler) : "";
	}
	HMODULE vulkan = GetModuleHandleW(L"vulkan-1.dll");
	g_proc = vulkan ? (PFN_vkGetDeviceProcAddr)GetProcAddress(vulkan, "vkGetDeviceProcAddr") : nullptr;
	ffx.create = (decltype(ffx.create))GetProcAddress(dll, "ffxCreateContext");
	ffx.destroy = (decltype(ffx.destroy))GetProcAddress(dll, "ffxDestroyContext");
	ffx.query = (decltype(ffx.query))GetProcAddress(dll, "ffxQuery");
	ffx.dispatch = (decltype(ffx.dispatch))GetProcAddress(dll, "ffxDispatch");
	if ((!g_d3d12 && !g_proc) || !ffx.create || !ffx.destroy || !ffx.query || !ffx.dispatch) {
		set_error("amd_fidelityfx_loader_%ls.dll lacks a function", api);
		return;
	}
	const bool have_dev = g_d3d12 ? (g_device_handle != nullptr) : (g_device_handle != nullptr && g_physical_handle != nullptr);
	if (!have_dev) {
		strcpy_s(g_version[0], "3.1");
		strcpy_s(g_version[1], "4");
		return;
	}
	DeviceInfo device = { (VkDevice)g_device_handle, (VkPhysicalDevice)g_physical_handle, g_proc };
	uint64_t ids[16] = {}, count = 0;
	const char *names[16] = {};
	GetVersions list = { { TYPE_GET_VERSIONS, nullptr }, EFFECT_UPSCALE, g_d3d12 ? g_device_handle : &device, &count, nullptr, nullptr };
	int r = guarded(FSR3, [&] { return (int)ffx.query(nullptr, &list.h); });
	if (r == 0 && count > 0) {
		count = count > 16 ? 16 : count;
		list.ids = ids;
		list.names = names;
		r = guarded(FSR3, [&] { return (int)ffx.query(nullptr, &list.h); });
	}
	if (r != 0) {
		strcpy_s(g_version[0], "3.1");
		snprintf(g_fsr4_error, sizeof(g_fsr4_error), "AMD's library offers no FSR 4 for this card, only nothing (code %d)", r);
		return;
	}
	int pick3 = -1, pick4 = -1;
	for (int i = 0; i < (int)count && i < 16; i++) {
		if (pick3 < 0 && names[i] && strncmp(names[i], "3.1.", 4) == 0) {
			pick3 = i;
		}
		if (pick4 < 0 && names[i] && strncmp(names[i], "4.", 2) == 0) {
			pick4 = i;
		}
	}
	if (pick3 >= 0) {
		snprintf(g_version[0], sizeof(g_version[0]), "%s", names[pick3]);
	}
	if (pick4 >= 0) {
		snprintf(g_version[1], sizeof(g_version[1]), g_forced[0] ? "%s, %s" : "%s", names[pick4], g_forced);
	} else {
		std::string offered;
		for (int i = 0; i < (int)count && i < 16; i++) {
			offered += offered.empty() ? "" : ", ";
			offered += names[i] ? names[i] : "?";
		}
		snprintf(g_fsr4_error, sizeof(g_fsr4_error), "AMD's library offers no FSR 4 for this card, only %s (code %d)", offered.empty() ? "nothing" : offered.c_str(), r);
	}
}
template <int I> static const char *version() {
	load();
	if (I == 1 && !g_version[1][0] && g_fsr4_error[0]) {
		set_error("%s", g_fsr4_error);
	}
	return g_version[I];
}

static bool create(const ContextRequest &rq, Context &c) {
	if (g_d3d12 && !d3d12_hook(c.device, (void *)rq.instance)) {
		return false;
	}
	if (!g_d3d12 && layer_device((VkDevice)c.device) == DEVICE_NONE) {
		set_error("not Godot's Vulkan device");
		return false;
	}
	// At most three times as large in each direction, as in AMD's own quality modes.
	c.min_w = (rq.output_w + 2) / 3;
	c.min_h = (rq.output_h + 2) / 3;
	c.max_w = rq.render_w;
	c.max_h = rq.render_h;
	if (rq.render_w < c.min_w || rq.render_h < c.min_h || rq.render_w > rq.output_w || rq.render_h > rq.output_h) {
		set_error("FSR cannot upscale %ux%u to %ux%u", rq.render_w, rq.render_h, rq.output_w, rq.output_h);
		return false;
	}
	DeviceInfo device = { (VkDevice)c.device, (VkPhysicalDevice)rq.physical, g_proc };
	// The DLL lists what this card may run. FSR 4 is only among it for the cards AMD supports; which of its networks runs,
	// the full or the light one, is the library's own choice.
	const int which = rq.kind == 2 ? 1 : 0;
	const char *const wanted = which ? "4." : "3.1.";
	uint64_t ids[16] = {}, count = 0;
	const char *names[16] = {};
	GetVersions list = { { TYPE_GET_VERSIONS, nullptr }, EFFECT_UPSCALE, g_d3d12 ? c.device : &device, &count, nullptr, nullptr };
	int r = guarded(FSR3, [&] { return (int)ffx.query(nullptr, &list.h); });
	if (r == 0 && count > 0) {
		count = count > 16 ? 16 : count;
		list.ids = ids;
		list.names = names;
		r = guarded(FSR3, [&] { return (int)ffx.query(nullptr, &list.h); });
	}
	int pick = -1;
	for (int i = 0; r == 0 && i < (int)count && i < 16 && pick < 0; i++) {
		pick = names[i] && strncmp(names[i], wanted, strlen(wanted)) == 0 ? i : -1;
	}
	if (pick < 0) {
		if (!g_crashed) {
			std::string offered;
			for (int i = 0; r == 0 && i < (int)count; i++) {
				offered += offered.empty() ? "" : ", ";
				offered += names[i] ? names[i] : "?";
			}
			set_error("AMD's library offers no FSR %s for this card, only %s (code %d)", which ? "4" : "3.1", offered.empty() ? "nothing" : offered.c_str(), r);
			c.unsupported = true;
		}
		return false;
	}
	snprintf(g_version[which], sizeof(g_version[which]), which && g_forced[0] ? "%s, %s" : "%s", names[pick], g_forced);
	ChooseVersion choose = { { TYPE_CHOOSE_VERSION, nullptr }, ids[pick] };
	ApiVersion api = { { TYPE_API_VERSION, &choose }, API_VERSION };
	UseVulkan vulkan = { { TYPE_USE_VULKAN, &api }, device };
	UseD3D12 d3d12 = { { TYPE_USE_D3D12, &api }, c.device };
	CreateUpscale desc = { { TYPE_CREATE, g_d3d12 ? (const void *)&d3d12 : &vulkan }, FLAG_HDR | FLAG_INVERTED_DEPTH | (rq.fixed_exposure ? 0u : (uint32_t)FLAG_AUTOEXPOSURE) | FLAG_DYNAMIC_RESOLUTION, { rq.render_w, rq.render_h }, { rq.output_w, rq.output_h }, on_message };
	if (GetEnvironmentVariableW(L"ML_UPSCALER_CHECKS", nullptr, 0) > 0) {
		desc.flags |= FLAG_CHECKS;
	}
	r = guarded(FSR3, [&] { return (int)ffx.create(&c.library, &desc.h, nullptr); });
	if (r != 0 || !c.library) {
		if (!g_crashed) {
			set_error("ffxCreateContext returned %d", r);
			if (which == 1 && g_forced[0]) {
				c.unsupported = true;
			}
		}
		return false;
	}
	return true;
}
static void destroy(Context &c) {
	guarded(FSR3, [&] { return (int)ffx.destroy(&c.library, nullptr); });
}

static uint32_t format_of(uint32_t format) {
	if (g_d3d12) { // Godot makes its textures typeless
		switch (format) {
			case 9: // DXGI_FORMAT_R16G16B16A16_TYPELESS
				return 30;
			case 10: // ..._FLOAT
				return 4;
			case 23: // DXGI_FORMAT_R10G10B10A2_TYPELESS
				return 32;
			case 24: // ..._UNORM
				return 17;
			case 33: // DXGI_FORMAT_R16G16_TYPELESS
				return 33;
			case 39: // DXGI_FORMAT_R32_TYPELESS
				return 37;
			case 60: // DXGI_FORMAT_R8_TYPELESS
				return 35;
		}
		return 0;
	}
	switch (format) {
		case VK_FORMAT_R16G16B16A16_SFLOAT:
			return 4;
		case VK_FORMAT_A2B10G10R10_UNORM_PACK32: // Godot's colour when HDR is off for 3D
			return 17;
		case VK_FORMAT_R16G16_SFLOAT:
			return 18;
		case VK_FORMAT_R8_UNORM:
			return 25;
		case VK_FORMAT_R32_SFLOAT:
			return 28;
	}
	return 0;
}
static Resource image(const ImageRef &ref, uint32_t w, uint32_t h, bool write) {
	return { (void *)ref.image, 2, format_of(ref.format), w, h, 1, 1, 0, write ? 2u : 0u, write ? (uint32_t)STATE_WRITE : (uint32_t)STATE_READ };
}

static int record(Context &c, const Job &j, void *cmd) {
	Dispatch d = {};
	d.h.type = TYPE_DISPATCH;
	d.cmd = cmd;
	d.color = image(j.color, j.render_w, j.render_h, false);
	d.depth = image(j.depth, j.render_w, j.render_h, false);
	d.motion = image(j.motion, j.render_w, j.render_h, false);
	d.reactive = image(j.mask, j.render_w, j.render_h, false);
	d.output = image(j.output, j.output_w, j.output_h, true);
	d.jitter = { j.jitter_x, j.jitter_y };
	d.motion_scale = { (float)j.render_w, (float)j.render_h }; // Godot's motion is in parts of the picture
	d.render = { j.render_w, j.render_h };
	d.upscale = { j.output_w, j.output_h };
	d.sharpen = j.sharpness > 0.0f;
	d.sharpness = j.sharpness;
	d.delta_ms = j.delta_ms;
	d.pre_exposure = 1.0f;
	d.reset = j.reset != 0;
	d.z_near = j.z_near;
	d.z_far = j.z_far;
	d.fov_y = j.fov_y;
	d.meters = 1.0f;
	const int r = guarded(FSR3, [&] { return (int)ffx.dispatch(&c.library, &d.h); });
	if (r != 0 && !g_crashed) {
		set_error("ffxDispatch returned %d", r);
	}
	return r == 0 ? 0 : -1;
}
