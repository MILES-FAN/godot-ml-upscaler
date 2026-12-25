// SPDX-License-Identifier: MIT
// The way into stock Godot on Vulkan. Godot 4.8 neither hands its command buffer to other code nor lets a project switch on
// further Vulkan features, so this DLL is also an ordinary Vulkan layer, for this process only. The layer
//   1. adds the device features XeSS and FSR use to vkCreateDevice,
//   2. looks for a compute dispatch whose push constant starts with MARKER and records the upscaler in its place,
//   3. keeps queue calls apart, because XeSS uploads its data on a queue it picks itself, from a worker thread.
// The technique (marker dispatch, layer switched on by environment variables) comes from
// github.com/W3ltraumaff3/godot-fsr-upscaler, MIT, see licenses/.
#include "ml_upscaler.h"

#include <vulkan/vk_layer.h>
#include <string.h>
#include <stdlib.h>
#include <string>
#include <vector>

#define LAYER_NAME "VK_LAYER_GODOT_ml_upscaler"

struct Instance {
	void *key;
	VkInstance handle;
	PFN_vkGetInstanceProcAddr gipa;
	PFN_vkDestroyInstance destroy;
};
struct Device {
	void *key;
	VkDevice handle;
	PFN_vkGetDeviceProcAddr gdpa;
	PFN_vkDestroyDevice destroy;
	PFN_vkDeviceWaitIdle wait_idle;
	PFN_vkCmdDispatch dispatch;
	PFN_vkCmdPushConstants push_constants;
	PFN_vkQueueSubmit submit;
	PFN_vkQueueSubmit2 submit2;
	PFN_vkQueueWaitIdle queue_wait_idle;
	PFN_vkQueuePresentKHR present;
	int kind; // DEVICE_...
};
static const int MAX_OBJECTS = 8;
static Instance g_instances[MAX_OBJECTS];
static Device g_devices[MAX_OBJECTS];
static SRWLOCK g_objects_lock = SRWLOCK_INIT;
static SRWLOCK g_queue_lock = SRWLOCK_INIT;

struct QueueGuard {
	QueueGuard() { AcquireSRWLockExclusive(&g_queue_lock); }
	~QueueGuard() { ReleaseSRWLockExclusive(&g_queue_lock); }
};

// Dispatchable handles start with the loader's dispatch table, the same for a device, its queues and command buffers.
static void *key_of(const void *handle) { return *(void *const *)handle; }

template <typename T>
static T *find(T *list, void *key) {
	for (int i = 0; i < MAX_OBJECTS; i++) {
		if (list[i].key == key) {
			return &list[i];
		}
	}
	return nullptr;
}
static Device *device_of(const void *handle) { return find(g_devices, key_of(handle)); }

int layer_device(VkDevice device) {
	const Device *d = device ? device_of(device) : nullptr;
	return d ? d->kind : DEVICE_NONE;
}
int layer_any_device() {
	int best = DEVICE_NONE;
	for (const Device &d : g_devices) {
		if (d.key && d.kind > best) {
			best = d.kind;
		}
	}
	return best;
}
void layer_wait_idle(VkDevice device) {
	const Device *d = device ? device_of(device) : nullptr;
	if (d && d->wait_idle) {
		QueueGuard guard;
		d->wait_idle(device);
	}
}

// --- the marker ---

static thread_local VkCommandBuffer t_marked = VK_NULL_HANDLE;
static thread_local uint32_t t_job = 0;

static VKAPI_ATTR void VKAPI_CALL layer_CmdPushConstants(VkCommandBuffer cmd, VkPipelineLayout layout, VkShaderStageFlags stages, uint32_t offset, uint32_t size, const void *values) {
	if (offset == 0 && size >= 20 && memcmp(values, MARKER, sizeof(MARKER)) == 0) {
		t_marked = cmd;
		t_job = ((const uint32_t *)values)[4];
	} else if (t_marked == cmd) {
		t_marked = VK_NULL_HANDLE;
	}
	device_of(cmd)->push_constants(cmd, layout, stages, offset, size, values);
}
static VKAPI_ATTR void VKAPI_CALL layer_CmdDispatch(VkCommandBuffer cmd, uint32_t x, uint32_t y, uint32_t z) {
	if (t_marked == cmd) {
		t_marked = VK_NULL_HANDLE; // first: the upscaler's own dispatches come through here too
		if (backend_run(t_job, cmd)) {
			return;
		}
		// Not recorded: the marker's own shader is a plain upscale, let it run.
	}
	device_of(cmd)->dispatch(cmd, x, y, z);
}

// --- queues ---

static VKAPI_ATTR VkResult VKAPI_CALL layer_QueueSubmit(VkQueue queue, uint32_t count, const VkSubmitInfo *submits, VkFence fence) {
	QueueGuard guard;
	return device_of(queue)->submit(queue, count, submits, fence);
}
static VKAPI_ATTR VkResult VKAPI_CALL layer_QueueSubmit2(VkQueue queue, uint32_t count, const VkSubmitInfo2 *submits, VkFence fence) {
	QueueGuard guard;
	return device_of(queue)->submit2(queue, count, submits, fence);
}
static VKAPI_ATTR VkResult VKAPI_CALL layer_QueueWaitIdle(VkQueue queue) {
	QueueGuard guard;
	return device_of(queue)->queue_wait_idle(queue);
}
static VKAPI_ATTR VkResult VKAPI_CALL layer_QueuePresentKHR(VkQueue queue, const VkPresentInfoKHR *info) {
	backend_tick(); // a frame is done; before the lock, destroying a context may use the queue
	QueueGuard guard;
	return device_of(queue)->present(queue, info);
}
static VKAPI_ATTR VkResult VKAPI_CALL layer_DeviceWaitIdle(VkDevice device) {
	QueueGuard guard;
	return device_of(device)->wait_idle(device);
}

// --- instance and device ---

template <typename Link, typename Info>
static Link *link_info(const Info *info, VkStructureType type) {
	for (const VkBaseInStructure *s = (const VkBaseInStructure *)info->pNext; s; s = s->pNext) {
		if (s->sType == type && ((const Link *)s)->function == VK_LAYER_LINK_INFO) {
			return (Link *)s;
		}
	}
	return nullptr;
}

static VKAPI_ATTR VkResult VKAPI_CALL layer_CreateInstance(const VkInstanceCreateInfo *info, const VkAllocationCallbacks *alloc, VkInstance *out) {
	auto *link = link_info<VkLayerInstanceCreateInfo>(info, VK_STRUCTURE_TYPE_LOADER_INSTANCE_CREATE_INFO);
	if (!link || !link->u.pLayerInfo) {
		return VK_ERROR_INITIALIZATION_FAILED;
	}
	PFN_vkGetInstanceProcAddr gipa = link->u.pLayerInfo->pfnNextGetInstanceProcAddr;
	link->u.pLayerInfo = link->u.pLayerInfo->pNext;
	auto next = (PFN_vkCreateInstance)gipa(VK_NULL_HANDLE, "vkCreateInstance");
	const VkResult r = next ? next(info, alloc, out) : VK_ERROR_INITIALIZATION_FAILED;
	if (r != VK_SUCCESS) {
		return r;
	}
	AcquireSRWLockExclusive(&g_objects_lock);
	Instance *slot = find(g_instances, nullptr);
	if (slot) {
		*slot = { key_of(*out), *out, gipa, (PFN_vkDestroyInstance)gipa(*out, "vkDestroyInstance") };
	}
	ReleaseSRWLockExclusive(&g_objects_lock);
	return slot ? VK_SUCCESS : VK_ERROR_INITIALIZATION_FAILED;
}
static VKAPI_ATTR void VKAPI_CALL layer_DestroyInstance(VkInstance instance, const VkAllocationCallbacks *alloc) {
	Instance *i = instance ? find(g_instances, key_of(instance)) : nullptr;
	if (!i) {
		return;
	}
	const PFN_vkDestroyInstance destroy = i->destroy;
	AcquireSRWLockExclusive(&g_objects_lock);
	*i = {};
	ReleaseSRWLockExclusive(&g_objects_lock);
	destroy(instance, alloc);
}

// What Godot asks for plus what XeSS and FSR use. Only XeSS's mutable descriptors are a must, the rest makes it faster. Godot
// itself switches on 8-bit and 16-bit shader numbers and storage images without a format where the card has them.
// XeSS is not asked here: a layer sees other VkPhysicalDevice handles than the program, the loader would refuse them.
static VkResult create_extended(const Instance *inst, PFN_vkCreateDevice next, VkPhysicalDevice physical, const VkDeviceCreateInfo *info, const VkAllocationCallbacks *alloc, VkDevice *out) {
	auto enumerate = (PFN_vkEnumerateDeviceExtensionProperties)inst->gipa(inst->handle, "vkEnumerateDeviceExtensionProperties");
	auto get_features = (PFN_vkGetPhysicalDeviceFeatures2)inst->gipa(inst->handle, "vkGetPhysicalDeviceFeatures2");
	auto get_properties = (PFN_vkGetPhysicalDeviceProperties)inst->gipa(inst->handle, "vkGetPhysicalDeviceProperties");
	if (!enumerate || !get_features || !get_properties) {
		return VK_ERROR_FEATURE_NOT_PRESENT;
	}
	VkPhysicalDeviceProperties props;
	get_properties(physical, &props);
	report("%s, vendor 0x%04x, Vulkan %u.%u\n", props.deviceName, props.vendorID, VK_API_VERSION_MAJOR(props.apiVersion), VK_API_VERSION_MINOR(props.apiVersion));

	uint32_t count = 0;
	enumerate(physical, nullptr, &count, nullptr);
	std::vector<VkExtensionProperties> have(count);
	enumerate(physical, nullptr, &count, have.data());
	std::vector<const char *> names(info->ppEnabledExtensionNames, info->ppEnabledExtensionNames + info->enabledExtensionCount);
	auto add = [&](const char *name) {
		for (const char *n : names) {
			if (strcmp(n, name) == 0) {
				return true;
			}
		}
		for (const VkExtensionProperties &e : have) {
			if (strcmp(e.extensionName, name) == 0) {
				names.push_back(name);
				report("+ %s\n", name);
				return true;
			}
		}
		return false;
	};
	if (props.apiVersion < VK_API_VERSION_1_2 || !add(VK_EXT_MUTABLE_DESCRIPTOR_TYPE_EXTENSION_NAME)) {
		report("no %s\n", VK_EXT_MUTABLE_DESCRIPTOR_TYPE_EXTENSION_NAME);
		return VK_ERROR_FEATURE_NOT_PRESENT;
	}

	VkPhysicalDeviceMutableDescriptorTypeFeaturesEXT mutable_type = { VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_MUTABLE_DESCRIPTOR_TYPE_FEATURES_EXT };
	VkPhysicalDeviceShaderIntegerDotProductFeatures dot = { VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SHADER_INTEGER_DOT_PRODUCT_FEATURES };
	VkPhysicalDeviceScalarBlockLayoutFeatures scalar = { VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SCALAR_BLOCK_LAYOUT_FEATURES };
	VkPhysicalDeviceComputeShaderDerivativesFeaturesKHR derivatives = { VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_COMPUTE_SHADER_DERIVATIVES_FEATURES_KHR }; // FSR
	// FSR 4 alone. The three before the last are for the network of the Radeon RX 9000.
	VkPhysicalDeviceSubgroupSizeControlFeatures subgroup_size = { VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SUBGROUP_SIZE_CONTROL_FEATURES };
	VkPhysicalDeviceVulkanMemoryModelFeatures memory_model = { VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_MEMORY_MODEL_FEATURES };
	VkPhysicalDeviceCooperativeMatrixFeaturesKHR matrix = { VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_COOPERATIVE_MATRIX_FEATURES_KHR };
	VkPhysicalDeviceShaderFloat8FeaturesEXT float8 = { VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SHADER_FLOAT8_FEATURES_EXT };
	VkPhysicalDeviceDescriptorIndexingFeatures indexing = { VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DESCRIPTOR_INDEXING_FEATURES };
	VkBaseOutStructure *wanted[] = { (VkBaseOutStructure *)&mutable_type, (VkBaseOutStructure *)&dot, (VkBaseOutStructure *)&scalar, (VkBaseOutStructure *)&derivatives,
		(VkBaseOutStructure *)&subgroup_size, (VkBaseOutStructure *)&memory_model, (VkBaseOutStructure *)&matrix, (VkBaseOutStructure *)&float8, (VkBaseOutStructure *)&indexing };
	const int WANTED = sizeof(wanted) / sizeof(wanted[0]);
	const bool use[] = { true, add(VK_KHR_SHADER_INTEGER_DOT_PRODUCT_EXTENSION_NAME), true, add(VK_KHR_COMPUTE_SHADER_DERIVATIVES_EXTENSION_NAME),
		add(VK_EXT_SUBGROUP_SIZE_CONTROL_EXTENSION_NAME), true, add(VK_KHR_COOPERATIVE_MATRIX_EXTENSION_NAME), add(VK_EXT_SHADER_FLOAT8_EXTENSION_NAME), true };
	// DLSS extensions (no-op on drivers that do not expose them).
	add("VK_NVX_binary_import");
	add("VK_NVX_image_view_handle");
	add("VK_KHR_push_descriptor");

	auto in_chain = [&](VkStructureType type) {
		for (const VkBaseInStructure *s = (const VkBaseInStructure *)info->pNext; s; s = s->pNext) {
			if (s->sType == type) {
				return true;
			}
		}
		return false;
	};
	// The structures for a whole Vulkan version may not stand beside the single ones used here. Godot has none so far.
	if (in_chain(VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_FEATURES) || in_chain(VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_FEATURES)) {
		report("this engine version asks for Vulkan features in a new way\n");
		return VK_ERROR_FEATURE_NOT_PRESENT;
	}
	VkPhysicalDeviceFeatures2 query = { VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2 };
	for (int i = 0; i < WANTED; i++) {
		if (use[i]) {
			wanted[i]->pNext = (VkBaseOutStructure *)query.pNext;
			query.pNext = wanted[i];
		}
	}
	get_features(physical, &query);
	matrix.cooperativeMatrixRobustBufferAccess = VK_FALSE;
	const VkBool32 partially_bound = indexing.descriptorBindingPartiallyBound; // the only one of its many that is used
	indexing = { VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DESCRIPTOR_INDEXING_FEATURES };
	indexing.descriptorBindingPartiallyBound = partially_bound;
	if (!mutable_type.mutableDescriptorType || !query.features.shaderStorageImageWriteWithoutFormat) {
		report("the card lacks a feature XeSS needs\n");
		return VK_ERROR_FEATURE_NOT_PRESENT;
	}
	VkDeviceCreateInfo extended = *info;
	const void *chain = info->pNext;
	for (int i = 0; i < WANTED; i++) {
		if (use[i] && !in_chain(wanted[i]->sType)) {
			wanted[i]->pNext = (VkBaseOutStructure *)chain;
			chain = wanted[i];
		}
	}
	extended.pNext = chain;
	extended.enabledExtensionCount = (uint32_t)names.size();
	extended.ppEnabledExtensionNames = names.data();
	const VkResult r = next(physical, &extended, alloc, out);
	report("device with XeSS's features: VkResult %d\n", (int)r);
	return r;
}

static VKAPI_ATTR VkResult VKAPI_CALL layer_CreateDevice(VkPhysicalDevice physical, const VkDeviceCreateInfo *info, const VkAllocationCallbacks *alloc, VkDevice *out) {
	const Instance *inst = find(g_instances, key_of(physical));
	auto *link = link_info<VkLayerDeviceCreateInfo>(info, VK_STRUCTURE_TYPE_LOADER_DEVICE_CREATE_INFO);
	if (!inst || !link || !link->u.pLayerInfo) {
		return VK_ERROR_INITIALIZATION_FAILED;
	}
	VkLayerDeviceLink *here = link->u.pLayerInfo;
	const PFN_vkGetDeviceProcAddr gdpa = here->pfnNextGetDeviceProcAddr;
	auto next = (PFN_vkCreateDevice)here->pfnNextGetInstanceProcAddr(inst->handle, "vkCreateDevice");
	if (!next) {
		return VK_ERROR_INITIALIZATION_FAILED;
	}
	link->u.pLayerInfo = here->pNext;
	VkResult r = create_extended(inst, next, physical, info, alloc, out);
	const bool extended = r == VK_SUCCESS;
	if (!extended) { // exactly what the engine asked for, so the program starts either way
		link->u.pLayerInfo = here->pNext;
		r = next(physical, info, alloc, out);
	}
	if (r != VK_SUCCESS) {
		return r;
	}
	Device d = {};
	d.key = key_of(*out);
	d.handle = *out;
	d.gdpa = gdpa;
	d.kind = extended ? DEVICE_XESS : DEVICE_PLAIN;
	d.destroy = (PFN_vkDestroyDevice)gdpa(*out, "vkDestroyDevice");
	d.wait_idle = (PFN_vkDeviceWaitIdle)gdpa(*out, "vkDeviceWaitIdle");
	d.dispatch = (PFN_vkCmdDispatch)gdpa(*out, "vkCmdDispatch");
	d.push_constants = (PFN_vkCmdPushConstants)gdpa(*out, "vkCmdPushConstants");
	d.submit = (PFN_vkQueueSubmit)gdpa(*out, "vkQueueSubmit");
	d.submit2 = (PFN_vkQueueSubmit2)gdpa(*out, "vkQueueSubmit2");
	if (!d.submit2) {
		d.submit2 = (PFN_vkQueueSubmit2)gdpa(*out, "vkQueueSubmit2KHR");
	}
	d.queue_wait_idle = (PFN_vkQueueWaitIdle)gdpa(*out, "vkQueueWaitIdle");
	d.present = (PFN_vkQueuePresentKHR)gdpa(*out, "vkQueuePresentKHR");
	AcquireSRWLockExclusive(&g_objects_lock);
	Device *slot = find(g_devices, nullptr);
	if (slot) {
		*slot = d;
	}
	ReleaseSRWLockExclusive(&g_objects_lock);
	return slot ? VK_SUCCESS : VK_ERROR_INITIALIZATION_FAILED;
}
static VKAPI_ATTR void VKAPI_CALL layer_DestroyDevice(VkDevice device, const VkAllocationCallbacks *alloc) {
	Device *d = device ? device_of(device) : nullptr;
	if (!d) {
		return;
	}
	backend_drop_all(device);
	const PFN_vkDestroyDevice destroy = d->destroy;
	AcquireSRWLockExclusive(&g_objects_lock);
	*d = {};
	ReleaseSRWLockExclusive(&g_objects_lock);
	destroy(device, alloc);
}

// --- what the loader asks for ---

static VKAPI_ATTR PFN_vkVoidFunction VKAPI_CALL layer_GetDeviceProcAddr(VkDevice device, const char *name);
static VKAPI_ATTR PFN_vkVoidFunction VKAPI_CALL layer_GetInstanceProcAddr(VkInstance instance, const char *name);

static const struct {
	const char *name;
	PFN_vkVoidFunction function;
	bool device;
} HOOKS[] = {
	{ "vkGetInstanceProcAddr", (PFN_vkVoidFunction)layer_GetInstanceProcAddr, false },
	{ "vkCreateInstance", (PFN_vkVoidFunction)layer_CreateInstance, false },
	{ "vkDestroyInstance", (PFN_vkVoidFunction)layer_DestroyInstance, false },
	{ "vkCreateDevice", (PFN_vkVoidFunction)layer_CreateDevice, false },
	{ "vkGetDeviceProcAddr", (PFN_vkVoidFunction)layer_GetDeviceProcAddr, true },
	{ "vkDestroyDevice", (PFN_vkVoidFunction)layer_DestroyDevice, true },
	{ "vkDeviceWaitIdle", (PFN_vkVoidFunction)layer_DeviceWaitIdle, true },
	{ "vkCmdDispatch", (PFN_vkVoidFunction)layer_CmdDispatch, true },
	{ "vkCmdPushConstants", (PFN_vkVoidFunction)layer_CmdPushConstants, true },
	{ "vkQueueSubmit", (PFN_vkVoidFunction)layer_QueueSubmit, true },
	{ "vkQueueSubmit2", (PFN_vkVoidFunction)layer_QueueSubmit2, true },
	{ "vkQueueSubmit2KHR", (PFN_vkVoidFunction)layer_QueueSubmit2, true },
	{ "vkQueueWaitIdle", (PFN_vkVoidFunction)layer_QueueWaitIdle, true },
	{ "vkQueuePresentKHR", (PFN_vkVoidFunction)layer_QueuePresentKHR, true },
};

static VKAPI_ATTR PFN_vkVoidFunction VKAPI_CALL layer_GetDeviceProcAddr(VkDevice device, const char *name) {
	const Device *d = device ? device_of(device) : nullptr;
	const PFN_vkVoidFunction next = d ? d->gdpa(device, name) : nullptr;
	for (const auto &hook : HOOKS) {
		if (hook.device && strcmp(hook.name, name) == 0) {
			return d && !next ? nullptr : hook.function; // a function that is not there stays not there
		}
	}
	return next;
}
static VKAPI_ATTR PFN_vkVoidFunction VKAPI_CALL layer_GetInstanceProcAddr(VkInstance instance, const char *name) {
	const Instance *i = instance ? find(g_instances, key_of(instance)) : nullptr;
	const PFN_vkVoidFunction next = i ? i->gipa(instance, name) : nullptr;
	for (const auto &hook : HOOKS) {
		if (strcmp(hook.name, name) == 0) {
			return i && !next ? nullptr : hook.function;
		}
	}
	return next;
}

#pragma comment(linker, "/EXPORT:vkNegotiateLoaderLayerInterfaceVersion") // vk_layer.h declares it without dllexport
extern "C" VKAPI_ATTR VkResult VKAPI_CALL vkNegotiateLoaderLayerInterfaceVersion(VkNegotiateLayerInterface *v) {
	if (!v || v->sType != LAYER_NEGOTIATE_INTERFACE_STRUCT || v->loaderLayerInterfaceVersion < 2) {
		return VK_ERROR_INITIALIZATION_FAILED;
	}
	v->loaderLayerInterfaceVersion = 2;
	v->pfnGetInstanceProcAddr = layer_GetInstanceProcAddr;
	v->pfnGetDeviceProcAddr = layer_GetDeviceProcAddr;
	v->pfnGetPhysicalDeviceProcAddr = nullptr;
	return VK_SUCCESS;
}

// --- switching the layer on, for this process only ---

struct Variable {
	const wchar_t *name;
	bool existed;
	std::wstring before;
};
static Variable g_variables[2] = { { L"VK_ADD_LAYER_PATH" }, { L"VK_INSTANCE_LAYERS" } };
static bool g_environment_changed = false;

static void append(Variable &v, const std::wstring &value) {
	const DWORD n = GetEnvironmentVariableW(v.name, nullptr, 0);
	v.existed = n > 0;
	if (v.existed) {
		v.before.resize(n);
		v.before.resize(GetEnvironmentVariableW(v.name, &v.before[0], n));
	}
	SetEnvironmentVariableW(v.name, (v.before.empty() ? value : v.before + L";" + value).c_str());
}

bool layer_enable() {
	const wchar_t *line = GetCommandLineW();
	if (wcsstr(line, L"--headless") || wcsstr(line, L"--no-ml-upscaler") || GetEnvironmentVariableW(L"ML_UPSCALER_OFF", nullptr, 0) > 0) {
		report("switched off for this start\n");
		return false;
	}
	if (!g_dir[0]) {
		report("off: the path of the DLL is too long\n");
		return false;
	}
	append(g_variables[0], std::wstring(g_dir) + L"ml_upscaler_layer.json");
	append(g_variables[1], L"" LAYER_NAME);
	g_environment_changed = true;
	return true;
}
void layer_restore_environment() { // programs started by this one must not inherit the layer
	if (g_environment_changed) {
		g_environment_changed = false;
		for (const Variable &v : g_variables) {
			SetEnvironmentVariableW(v.name, v.existed ? v.before.c_str() : nullptr);
		}
	}
}
