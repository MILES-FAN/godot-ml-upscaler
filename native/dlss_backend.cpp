// SPDX-License-Identifier: MIT
// NVIDIA DLSS Super Resolution on Vulkan and Direct3D 12.
// nvngx_dlss.dll is NOT bundled: users download it from the NVIDIA DLSS SDK and place it beside ml_upscaler.dll.
// The declarations below mirror the public C/C++ ABI of NVIDIA's NGX runtime (_nvngx.dll).
#include "ml_upscaler.h"

#include <stdio.h>
#include <string.h>

#pragma comment(lib, "version.lib")
#pragma comment(lib, "advapi32.lib")

struct ID3D11Resource;
struct ID3D12Resource;
struct NgxHandle;

enum {
	NGX_VERSION_API = 0x15,
	NGX_FEATURE_SUPER_SAMPLING = 1,
	NGX_QUALITY_MAX_PERF = 0,
	NGX_QUALITY_BALANCED = 1,
	NGX_QUALITY_MAX_QUALITY = 2,
	NGX_QUALITY_ULTRA_PERFORMANCE = 3,
	NGX_QUALITY_DLAA = 5,
	NGX_DLSS_FLAG_IS_HDR = 1 << 0,
	NGX_DLSS_FLAG_MV_LOW_RES = 1 << 1,
	NGX_DLSS_FLAG_DEPTH_INVERTED = 1 << 3,
	NGX_DLSS_FLAG_AUTO_EXPOSURE = 1 << 6,
};

static inline bool ngx_failed(uint32_t r) { return (r & 0xFFF00000u) == 0xBAD00000u; }

// Minimal MSVC vtable match for NVSDK_NGX_Parameter (8 Set, 8 Get, Reset).
struct NgxParams {
	virtual void Set(const char *name, unsigned long long value) = 0;
	virtual void Set(const char *name, float value) = 0;
	virtual void Set(const char *name, double value) = 0;
	virtual void Set(const char *name, unsigned int value) = 0;
	virtual void Set(const char *name, int value) = 0;
	virtual void Set(const char *name, ID3D11Resource *value) = 0;
	virtual void Set(const char *name, ID3D12Resource *value) = 0;
	virtual void Set(const char *name, void *value) = 0;

	virtual uint32_t Get(const char *name, unsigned long long *value) const = 0;
	virtual uint32_t Get(const char *name, float *value) const = 0;
	virtual uint32_t Get(const char *name, double *value) const = 0;
	virtual uint32_t Get(const char *name, unsigned int *value) const = 0;
	virtual uint32_t Get(const char *name, int *value) const = 0;
	virtual uint32_t Get(const char *name, ID3D11Resource **value) const = 0;
	virtual uint32_t Get(const char *name, ID3D12Resource **value) const = 0;
	virtual uint32_t Get(const char *name, void **value) const = 0;

	virtual void Reset() = 0;
};

struct NgxImageViewVk {
	VkImageView view;
	VkImage image;
	VkImageSubresourceRange range;
	VkFormat format;
	uint32_t w, h;
};
struct NgxResourceVk {
	NgxImageViewVk info;
	int type; // 0 = VkImageView
	bool read_write;
};

struct DlssContext {
	void *device;
	NgxParams *params;
	NgxHandle *handle;
	uint32_t render_w, render_h;
	uint32_t output_w, output_h;
	int quality;
	int flags;
	uint32_t preset;
};

static struct {
	uint32_t (*d3d12_init_ext)(unsigned long long app_id, const wchar_t *data_path, void *device, uint32_t sdk_version, const NgxParams *params);
	uint32_t (*d3d12_shutdown1)(void *device);
	uint32_t (*d3d12_alloc_params)(NgxParams **out);
	uint32_t (*d3d12_get_caps)(NgxParams **out);
	uint32_t (*d3d12_destroy_params)(NgxParams *params);
	uint32_t (*d3d12_create)(void *cmd, int feature, NgxParams *params, NgxHandle **out);
	uint32_t (*d3d12_eval)(void *cmd, const NgxHandle *handle, const NgxParams *params, void *callback);
	uint32_t (*d3d12_release)(NgxHandle *handle);

	uint32_t (*vk_init_ext2)(unsigned long long app_id, const wchar_t *data_path, VkInstance instance, VkPhysicalDevice physical, VkDevice device,
			PFN_vkGetInstanceProcAddr gipa, PFN_vkGetDeviceProcAddr gdpa, uint32_t sdk_version, const NgxParams *params);
	uint32_t (*vk_shutdown1)(VkDevice device);
	uint32_t (*vk_alloc_params)(NgxParams **out);
	uint32_t (*vk_get_caps)(NgxParams **out);
	uint32_t (*vk_destroy_params)(NgxParams *params);
	uint32_t (*vk_create1)(VkDevice device, VkCommandBuffer cmd, int feature, NgxParams *params, NgxHandle **out);
	uint32_t (*vk_eval)(VkCommandBuffer cmd, const NgxHandle *handle, const NgxParams *params, void *callback);
	uint32_t (*vk_release)(NgxHandle *handle);

	PFN_vkGetInstanceProcAddr gipa;
	PFN_vkGetDeviceProcAddr gdpa;
} ngx;

static char g_version[32] = "";
static bool g_tried = false;
static bool g_crashed = false;
static void *g_init_device = nullptr;
static SRWLOCK g_init_lock = SRWLOCK_INIT;
static const unsigned long long APP_ID = 231313132ULL;

static const char *version();
static bool create(const ContextRequest &rq, Context &c);
static void destroy(Context &c);
static int record(Context &c, const Job &j, void *cmd);
extern const Backend DLSS = { "DLSS", version, create, destroy, record, &g_crashed };

static void read_file_version(const wchar_t *path, char *out, size_t out_size) {
	strcpy_s(out, out_size, "3");
	DWORD dummy = 0;
	const DWORD bytes = GetFileVersionInfoSizeW(path, &dummy);
	if (bytes == 0) {
		return;
	}
	void *buf = HeapAlloc(GetProcessHeap(), 0, bytes);
	if (!buf) {
		return;
	}
	if (GetFileVersionInfoW(path, 0, bytes, buf)) {
		VS_FIXEDFILEINFO *info = nullptr;
		UINT len = 0;
		if (VerQueryValueW(buf, L"\\", (void **)&info, &len) && info && len >= sizeof(VS_FIXEDFILEINFO)) {
			sprintf_s(out, out_size, "%u.%u.%u", HIWORD(info->dwFileVersionMS), LOWORD(info->dwFileVersionMS), HIWORD(info->dwFileVersionLS));
		}
	}
	HeapFree(GetProcessHeap(), 0, buf);
}

static HMODULE load_ngx_core() {
	wchar_t dir[MAX_PATH] = L"";
	DWORD size = sizeof(dir);
	if (RegGetValueW(HKEY_LOCAL_MACHINE, L"SYSTEM\\CurrentControlSet\\Services\\nvlddmkm\\NGXCore", L"NGXPath",
				RRF_RT_REG_SZ, nullptr, dir, &size) == ERROR_SUCCESS && dir[0]) {
		wchar_t full[MAX_PATH];
		swprintf_s(full, L"%s\\_nvngx.dll", dir);
		HMODULE mod = LoadLibraryExW(full, nullptr, LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR | LOAD_LIBRARY_SEARCH_DEFAULT_DIRS);
		if (mod) {
			return mod;
		}
	}
	return LoadLibraryW(L"_nvngx.dll");
}

static const char *version() {
	if (g_tried) {
		return g_version;
	}
	g_tried = true;
	wchar_t dlss_path[MAX_PATH];
	swprintf_s(dlss_path, L"%snvngx_dlss.dll", g_dir);
	if (GetFileAttributesW(dlss_path) == INVALID_FILE_ATTRIBUTES) {
		set_error("nvngx_dlss.dll is missing (download from NVIDIA DLSS SDK and place in addons/ml_upscaler/bin/)");
		return g_version;
	}
	char ver[32] = "";
	read_file_version(dlss_path, ver, sizeof(ver));
	if (!LoadLibraryExW(dlss_path, nullptr, LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR | LOAD_LIBRARY_SEARCH_DEFAULT_DIRS)) {
		set_error("nvngx_dlss.dll not loaded, Windows error %lu", GetLastError());
		return g_version;
	}
	HMODULE core = load_ngx_core();
	if (!core) {
		set_error("NVIDIA NGX runtime (_nvngx.dll) not found");
		return g_version;
	}
	const struct {
		const char *name;
		void *target;
	} common_d3d12[] = {
		{ "NVSDK_NGX_D3D12_Init_Ext", &ngx.d3d12_init_ext },
		{ "NVSDK_NGX_D3D12_Shutdown1", &ngx.d3d12_shutdown1 },
		{ "NVSDK_NGX_D3D12_AllocateParameters", &ngx.d3d12_alloc_params },
		{ "NVSDK_NGX_D3D12_GetCapabilityParameters", &ngx.d3d12_get_caps },
		{ "NVSDK_NGX_D3D12_DestroyParameters", &ngx.d3d12_destroy_params },
		{ "NVSDK_NGX_D3D12_CreateFeature", &ngx.d3d12_create },
		{ "NVSDK_NGX_D3D12_EvaluateFeature", &ngx.d3d12_eval },
		{ "NVSDK_NGX_D3D12_ReleaseFeature", &ngx.d3d12_release },
	};
	const struct {
		const char *name;
		void *target;
	} common_vk[] = {
		{ "NVSDK_NGX_VULKAN_Init_Ext2", &ngx.vk_init_ext2 },
		{ "NVSDK_NGX_VULKAN_Shutdown1", &ngx.vk_shutdown1 },
		{ "NVSDK_NGX_VULKAN_AllocateParameters", &ngx.vk_alloc_params },
		{ "NVSDK_NGX_VULKAN_GetCapabilityParameters", &ngx.vk_get_caps },
		{ "NVSDK_NGX_VULKAN_DestroyParameters", &ngx.vk_destroy_params },
		{ "NVSDK_NGX_VULKAN_CreateFeature1", &ngx.vk_create1 },
		{ "NVSDK_NGX_VULKAN_EvaluateFeature", &ngx.vk_eval },
		{ "NVSDK_NGX_VULKAN_ReleaseFeature", &ngx.vk_release },
	};
	if (g_d3d12) {
		for (const auto &s : common_d3d12) {
			if (!(*(FARPROC *)s.target = GetProcAddress(core, s.name))) {
				set_error("_nvngx.dll lacks %s", s.name);
				return g_version;
			}
		}
	} else {
		HMODULE vulkan = GetModuleHandleW(L"vulkan-1.dll");
		ngx.gipa = vulkan ? (PFN_vkGetInstanceProcAddr)GetProcAddress(vulkan, "vkGetInstanceProcAddr") : nullptr;
		ngx.gdpa = vulkan ? (PFN_vkGetDeviceProcAddr)GetProcAddress(vulkan, "vkGetDeviceProcAddr") : nullptr;
		if (!ngx.gipa || !ngx.gdpa) {
			set_error("vulkan-1.dll lacks proc address loaders");
			return g_version;
		}
		for (const auto &s : common_vk) {
			if (!(*(FARPROC *)s.target = GetProcAddress(core, s.name))) {
				set_error("_nvngx.dll lacks %s", s.name);
				return g_version;
			}
		}
	}
	strcpy_s(g_version, ver);
	return g_version;
}

static uint32_t ensure_init(const ContextRequest &rq, void *device) {
	AcquireSRWLockExclusive(&g_init_lock);
	uint32_t r = 1;
	if (g_init_device != device) {
		if (g_init_device) {
			if (g_d3d12) {
				ngx.d3d12_shutdown1(g_init_device);
			} else {
				ngx.vk_shutdown1((VkDevice)g_init_device);
			}
			g_init_device = nullptr;
		}
		r = (uint32_t)guarded(DLSS, [&] {
			return (int)(g_d3d12
					? ngx.d3d12_init_ext(APP_ID, g_dir, device, NGX_VERSION_API, nullptr)
					: ngx.vk_init_ext2(APP_ID, g_dir, (VkInstance)rq.instance, (VkPhysicalDevice)rq.physical, (VkDevice)device, ngx.gipa, ngx.gdpa, NGX_VERSION_API, nullptr));
		});
		if (!ngx_failed(r)) {
			g_init_device = device;
		}
	}
	ReleaseSRWLockExclusive(&g_init_lock);
	return r;
}

static int pick_quality(uint32_t rw, uint32_t rh, uint32_t ow, uint32_t oh) {
	if (rw >= ow && rh >= oh) {
		return NGX_QUALITY_DLAA;
	}
	const float ratio = ow > 0 ? (float)rw / (float)ow : 1.0f;
	if (ratio >= 0.63f) {
		return NGX_QUALITY_MAX_QUALITY;
	}
	if (ratio >= 0.55f) {
		return NGX_QUALITY_BALANCED;
	}
	if (ratio >= 0.45f) {
		return NGX_QUALITY_MAX_PERF;
	}
	return NGX_QUALITY_ULTRA_PERFORMANCE;
}

static bool create(const ContextRequest &rq, Context &c) {
	if (g_d3d12 && !d3d12_hook(c.device, (void *)rq.instance)) {
		return false;
	}
	if (!g_d3d12 && layer_device((VkDevice)c.device) == DEVICE_NONE) {
		set_error("not Godot's Vulkan device");
		return false;
	}
	const uint32_t min_w = (rq.output_w + 2) / 3;
	const uint32_t min_h = (rq.output_h + 2) / 3;
	if (rq.render_w < min_w || rq.render_h < min_h || rq.render_w > rq.output_w || rq.render_h > rq.output_h) {
		set_error("DLSS cannot upscale %ux%u to %ux%u", rq.render_w, rq.render_h, rq.output_w, rq.output_h);
		return false;
	}
	// CreateFeature binds exact Width/Height and PerfQualityValue, so recreate whenever render size changes.
	c.min_w = rq.render_w;
	c.min_h = rq.render_h;
	c.max_w = rq.render_w;
	c.max_h = rq.render_h;
	uint32_t r = ensure_init(rq, c.device);
	if (ngx_failed(r)) {
		if (!g_crashed) {
			report("DLSS init -> 0x%08x\n", r);
			set_error("DLSS init returned 0x%08x", r);
			c.unsupported = true;
		}
		return false;
	}
	NgxParams *caps = nullptr;
	int available = 0;
	r = (uint32_t)guarded(DLSS, [&] {
		const uint32_t gr = g_d3d12 ? ngx.d3d12_get_caps(&caps) : ngx.vk_get_caps(&caps);
		if (!ngx_failed(gr) && caps) {
			caps->Get("SuperSampling.Available", &available);
			if (g_d3d12) {
				ngx.d3d12_destroy_params(caps);
			} else {
				ngx.vk_destroy_params(caps);
			}
		}
		return (int)gr;
	});
	if (!available) {
		if (!g_crashed) {
			set_error("DLSS is not available on this GPU or driver (0x%08x)", r);
			c.unsupported = true;
		}
		return false;
	}
	NgxParams *params = nullptr;
	r = (uint32_t)guarded(DLSS, [&] { return (int)(g_d3d12 ? ngx.d3d12_alloc_params(&params) : ngx.vk_alloc_params(&params)); });
	if (ngx_failed(r) || !params) {
		if (!g_crashed) {
			set_error("DLSS AllocateParameters returned 0x%08x", r);
		}
		return false;
	}
	auto *dc = new DlssContext{};
	dc->device = c.device;
	dc->params = params;
	dc->render_w = rq.render_w;
	dc->render_h = rq.render_h;
	dc->output_w = rq.output_w;
	dc->output_h = rq.output_h;
	dc->quality = pick_quality(rq.render_w, rq.render_h, rq.output_w, rq.output_h);
	dc->flags = NGX_DLSS_FLAG_IS_HDR | NGX_DLSS_FLAG_MV_LOW_RES | NGX_DLSS_FLAG_DEPTH_INVERTED | NGX_DLSS_FLAG_AUTO_EXPOSURE;
	dc->preset = rq.dlss_preset;
	c.library = dc;
	return true;
}

void dlss_shutdown(void *device) {
	AcquireSRWLockExclusive(&g_init_lock);
	if (g_init_device && (!device || g_init_device == device)) {
		void *dev = g_init_device;
		g_init_device = nullptr;
		guarded(DLSS, [&] {
			if (g_d3d12) {
				return (int)ngx.d3d12_shutdown1(dev);
			}
			return (int)ngx.vk_shutdown1((VkDevice)dev);
		});
	}
	ReleaseSRWLockExclusive(&g_init_lock);
}

static void destroy(Context &c) {
	auto *dc = (DlssContext *)c.library;
	if (!dc) {
		return;
	}
	guarded(DLSS, [&] {
		if (dc->handle) {
			if (g_d3d12) {
				ngx.d3d12_release(dc->handle);
			} else {
				ngx.vk_release(dc->handle);
			}
		}
		if (dc->params) {
			if (g_d3d12) {
				ngx.d3d12_destroy_params(dc->params);
			} else {
				ngx.vk_destroy_params(dc->params);
			}
		}
		return 0;
	});
	delete dc;
}

static NgxResourceVk make_vk_res(const ImageRef &ref, uint32_t w, uint32_t h, bool rw) {
	return { { (VkImageView)ref.view, (VkImage)ref.image, { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 }, (VkFormat)ref.format, w, h }, 0, rw };
}

static int record(Context &c, const Job &j, void *cmd) {
	auto *dc = (DlssContext *)c.library;
	NgxParams *p = dc->params;
	if (!dc->handle) {
		const uint32_t cr = (uint32_t)guarded(DLSS, [&] {
			p->Set("Width", (unsigned int)dc->render_w);
			p->Set("Height", (unsigned int)dc->render_h);
			p->Set("OutWidth", (unsigned int)dc->output_w);
			p->Set("OutHeight", (unsigned int)dc->output_h);
			p->Set("PerfQualityValue", dc->quality);
			p->Set("DLSS.Feature.Create.Flags", dc->flags);
			p->Set("CreationNodeMask", 1u);
			p->Set("VisibilityNodeMask", 1u);
			if (dc->preset > 0) {
				const unsigned int preset = (unsigned int)dc->preset;
				p->Set("DLSS.Hint.Render.Preset.DLAA", preset);
				p->Set("DLSS.Hint.Render.Preset.Quality", preset);
				p->Set("DLSS.Hint.Render.Preset.Balanced", preset);
				p->Set("DLSS.Hint.Render.Preset.Performance", preset);
				p->Set("DLSS.Hint.Render.Preset.UltraPerformance", preset);
				p->Set("DLSS.Hint.Render.Preset.UltraQuality", preset);
			}
			return (int)(g_d3d12
					? ngx.d3d12_create(cmd, NGX_FEATURE_SUPER_SAMPLING, p, &dc->handle)
					: ngx.vk_create1((VkDevice)dc->device, (VkCommandBuffer)cmd, NGX_FEATURE_SUPER_SAMPLING, p, &dc->handle));
		});
		if (ngx_failed(cr) || !dc->handle) {
			if (!g_crashed) {
				set_error("DLSS CreateFeature returned 0x%08x", cr);
			}
			return -1;
		}
		if (dc->preset > 0) {
			report("DLSS preset: %u\n", dc->preset);
		}
	}
	const uint32_t er = (uint32_t)guarded(DLSS, [&] {
		p->Set("DLSS.Render.Subrect.Dimensions.Width", (unsigned int)j.render_w);
		p->Set("DLSS.Render.Subrect.Dimensions.Height", (unsigned int)j.render_h);
		p->Set("Jitter.Offset.X", j.jitter_x);
		p->Set("Jitter.Offset.Y", j.jitter_y);
		p->Set("MV.Scale.X", (float)j.render_w);
		p->Set("MV.Scale.Y", (float)j.render_h);
		p->Set("Reset", j.reset ? 1 : 0);
		p->Set("DLSS.Pre.Exposure", 1.0f);
		if (g_d3d12) {
			p->Set("Color", (ID3D12Resource *)j.color.image);
			p->Set("Depth", (ID3D12Resource *)j.depth.image);
			p->Set("MotionVectors", (ID3D12Resource *)j.motion.image);
			p->Set("DLSS.Input.Bias.Current.Color.Mask", (ID3D12Resource *)j.mask.image);
			p->Set("Output", (ID3D12Resource *)j.output.image);
			return (int)ngx.d3d12_eval(cmd, dc->handle, p, nullptr);
		}
		NgxResourceVk color = make_vk_res(j.color, j.render_w, j.render_h, false);
		NgxResourceVk depth = make_vk_res(j.depth, j.render_w, j.render_h, false);
		NgxResourceVk motion = make_vk_res(j.motion, j.render_w, j.render_h, false);
		NgxResourceVk mask = make_vk_res(j.mask, j.render_w, j.render_h, false);
		NgxResourceVk output = make_vk_res(j.output, j.output_w, j.output_h, true);
		p->Set("Color", (void *)&color);
		p->Set("Depth", (void *)&depth);
		p->Set("MotionVectors", (void *)&motion);
		p->Set("DLSS.Input.Bias.Current.Color.Mask", (void *)&mask);
		p->Set("Output", (void *)&output);
		return (int)ngx.vk_eval((VkCommandBuffer)cmd, dc->handle, p, nullptr);
	});
	if (ngx_failed(er)) {
		if (!g_crashed) {
			set_error("DLSS EvaluateFeature returned 0x%08x", er);
		}
		return -1;
	}
	return 0;
}
