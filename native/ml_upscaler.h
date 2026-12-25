// SPDX-License-Identifier: MIT
// Shared by the parts of ml_upscaler.dll:
//   vulkan_layer.cpp  how the upscaler gets into stock Godot (replace these two once the engine offers an API)
//   d3d12_hooks.cpp   the same on Direct3D 12
//   contexts.cpp      contexts and jobs, the same for every upscaling library
//   xess_backend.cpp  Intel's library
//   fsr_backend.cpp   AMD's library
//   extension.cpp     the class MLUpscalerNative that GDScript talks to
#pragma once

#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>
#include <stdint.h>

#define VK_NO_PROTOTYPES
#include <vulkan/vulkan.h>

// Packed by internal/passes.gd and internal/bridge.gd, little endian. Keep both sides in step.
#pragma pack(push, 4)
struct ImageRef {
	uint64_t image; // VkImage or ID3D12Resource *
	uint64_t view; // VkImageView, not for Direct3D
	uint32_t format; // VkFormat or DXGI_FORMAT
};
struct Job {
	ImageRef color, depth, motion, mask, output; // the last for shaders to write, the others for them to read
	uint32_t render_w, render_h;
	uint32_t output_w, output_h;
	float jitter_x, jitter_y; // render pixels
	uint32_t reset;
	float sharpness; // 0..1, FSR only
	float delta_ms;
	float z_near, z_far, fov_y; // radians
};
struct ContextRequest {
	uint64_t instance, physical, device; // of Direct3D the command queue, adapter and device
	uint32_t render_w, render_h;
	uint32_t output_w, output_h;
	uint32_t kind; // 0 = XeSS, 1 = FSR 3.1, 2 = FSR 4, 3 = DLSS
	uint32_t fixed_exposure; // FSR: 1 = takes the colours as they are
	uint32_t dlss_preset; // DLSS: 0 = default, 1..26 = A..Z (NVSDK_NGX_DLSS_Hint_Render_Preset)
};
#pragma pack(pop)
static_assert(sizeof(Job) == 148 && sizeof(ContextRequest) == 52, "layout known to internal/passes.gd and internal/bridge.gd");

static const uint32_t MARKER[4] = { 0x584d4c55u, 0x9e3779b9u, 0x7f4a7c15u, 0xc2b2ae35u }; // also in internal/passes.gd

extern wchar_t g_dir[MAX_PATH]; // folder of this DLL with trailing backslash, empty = path too long

extern bool g_d3d12; // Godot draws with Direct3D 12 on this start, else with Vulkan
extern void *g_device_handle; // VkDevice or ID3D12Device * when reported by GDScript
extern void *g_physical_handle; // VkPhysicalDevice or IDXGIAdapter * when reported by GDScript

void set_error(const char *format, ...);
void report(const char *format, ...);

// --- vulkan_layer.cpp ---
bool layer_enable(); // before Godot creates its Vulkan instance; false = the plugin is switched off for this start
void layer_restore_environment(); // after that
enum { DEVICE_NONE, DEVICE_PLAIN, DEVICE_XESS }; // DEVICE_XESS = with the features XeSS needs, FSR takes both
int layer_any_device();
int layer_device(VkDevice device);
void layer_wait_idle(VkDevice device);

// --- d3d12_hooks.cpp ---
bool d3d12_hook(void *device, void *queue); // any thread, does it once
void d3d12_wait_idle();

// --- xess_backend.cpp, fsr_backend.cpp: one upscaling library each, they know nothing of Godot ---
struct Context {
	void *library; // the library's own context, nullptr = free slot
	void *device; // VkDevice or ID3D12Device *
	uint32_t output_w, output_h;
	uint32_t min_w, min_h, max_w, max_h; // render sizes it takes
	int kind; // index into BACKENDS
	int retire; // frames left before it is destroyed, 0 = in use
	bool unsupported; // create() failed for good: this card is not one the library takes
};
struct Backend {
	const char *name;
	const char *(*version)(); // "" = library not usable, see the error text
	bool (*create)(const ContextRequest &request, Context &out); // slow, any thread; sets the error text and, when no other size would do, unsupported
	void (*destroy)(Context &c);
	int (*record)(Context &c, const Job &job, void *cmd); // VkCommandBuffer or ID3D12GraphicsCommandList *; below 0 = failed
	bool *crashed; // a call raised an exception: the library is not called again
};
extern const Backend XESS, FSR3, FSR4, DLSS;
void dlss_shutdown(void *device);

// An access violation in a library must not take the game down.
template <typename F>
static int guarded(const Backend &b, F f) {
	if (*b.crashed) {
		return -1000;
	}
	__try {
		return f();
	} __except (set_error("exception 0x%08lx inside %s", GetExceptionCode(), b.name), *b.crashed = true, EXCEPTION_EXECUTE_HANDLER) {
		return -1000;
	}
}

// --- contexts.cpp: the contexts and jobs of both libraries ---
const char *backend_version(int64_t kind);
int64_t backend_create(const ContextRequest &request); // slow, any thread; handle or a negative number
bool backend_fits(int64_t handle, uint32_t render_w, uint32_t render_h, uint32_t output_w, uint32_t output_h);
void backend_retire(int64_t handle); // destroyed a few frames later
void backend_tick(); // once per frame
void backend_drop_all(void *device); // nullptr = of every device
int64_t backend_queue(int64_t handle, const Job &job); // job number for the marker, 0 = refused
bool backend_run(uint32_t job, void *cmd); // false = nothing was recorded
int64_t backend_executed();
bool backend_failed(int64_t kind);
