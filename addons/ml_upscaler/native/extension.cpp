// SPDX-License-Identifier: MIT
// Class MLUpscalerNative: static methods for internal/bridge.gd. Written against Godot's C interface directly, so the
// plugin needs no godot-cpp. Structure after github.com/W3ltraumaff3/godot-fsr-upscaler, MIT, see licenses/.
#include "ml_upscaler.h"
#include "gdextension_interface.h"

#include <stdarg.h>
#include <stdio.h>
#include <string.h>
#include <type_traits>

wchar_t g_dir[MAX_PATH] = L"";
bool g_d3d12 = false;
void *g_device_handle = nullptr;
void *g_physical_handle = nullptr;
static bool g_on = false; // not switched off for this start
static char g_error[400] = "";
static char g_report[4096] = "";
static SRWLOCK g_text_lock = SRWLOCK_INIT;

void set_error(const char *format, ...) {
	va_list args;
	va_start(args, format);
	AcquireSRWLockExclusive(&g_text_lock);
	_vsnprintf_s(g_error, _TRUNCATE, format, args);
	ReleaseSRWLockExclusive(&g_text_lock);
	va_end(args);
}
void report(const char *format, ...) {
	va_list args;
	va_start(args, format);
	AcquireSRWLockExclusive(&g_text_lock);
	const size_t used = strlen(g_report);
	_vsnprintf_s(g_report + used, sizeof(g_report) - used, _TRUNCATE, format, args);
	ReleaseSRWLockExclusive(&g_text_lock);
	va_end(args);
}

static GDExtensionClassLibraryPtr g_library = nullptr;
static struct {
	GDExtensionInterfaceStringNameNewWithLatin1Chars name_new;
	GDExtensionInterfaceStringNewWithUtf8Chars string_new;
	GDExtensionInterfacePackedByteArrayOperatorIndexConst byte_at;
	GDExtensionInterfaceClassdbRegisterExtensionClass5 register_class;
	GDExtensionInterfaceClassdbRegisterExtensionClassMethod register_method;
	GDExtensionInterfaceClassdbUnregisterExtensionClass unregister_class;
	GDExtensionInterfaceClassdbConstructObject2 construct;
	GDExtensionInterfaceObjectSetInstance set_instance;
	GDExtensionVariantFromTypeConstructorFunc variant_from_int, variant_from_string;
	GDExtensionTypeFromVariantConstructorFunc int_from_variant, bytes_from_variant;
	GDExtensionPtrDestructor string_free, bytes_free;
} gd;

// Storage for engine types: String and StringName are 8 bytes, PackedByteArray 16 (extension_api.json, 64 bit).
struct alignas(8) GdString { uint8_t data[8]; };
struct alignas(8) GdBytes { uint8_t data[16]; };

enum Method { VERSION, DEVICE_READY, CREATE, FITS, RETIRE, QUEUE, EXECUTED, FAILED, LAST_ERROR, REPORT, METHOD_COUNT };
static const struct {
	const char *name;
	const char *args; // i = int, b = PackedByteArray
	char ret; // i = int, s = String
} METHODS[METHOD_COUNT] = {
	{ "version", "i", 's' }, // (kind) of the library, "" = not usable
	{ "device_ready", "iii", 'i' }, // (1 = Direct3D 12, 0 = Vulkan, logical device or 0, physical device or 0) -> 0 = none, 1 = FSR, 2 = XeSS too
	{ "create_context", "b", 'i' }, // (ContextRequest) -> handle or a negative number
	{ "context_fits", "iiiii", 'i' }, // (handle, render size, output size)
	{ "retire_context", "i", 'i' },
	{ "queue_upscale", "ib", 'i' }, // (handle, Job) -> number for the marker, 0 = refused
	{ "executed", "", 'i' }, // upscales so far
	{ "failed", "i", 'i' },
	{ "last_error", "", 's' },
	{ "report", "", 's' },
};
static const int MAX_ARGS = 5;

template <typename T>
static bool unpack(GDExtensionConstTypePtr bytes, T &out) {
	if (!bytes || !gd.byte_at(bytes, sizeof(T) - 1)) {
		set_error("wrong data size");
		return false;
	}
	memcpy(&out, gd.byte_at(bytes, 0), sizeof(T));
	return true;
}

static int64_t run(int method, const int64_t *i, GDExtensionConstTypePtr bytes, const char **text) {
	switch (method) {
		case VERSION:
			*text = backend_version(i[0]);
			break;
		case DEVICE_READY:
			g_d3d12 = i[0] != 0;
			if (i[1] != 0) {
				g_device_handle = (void *)(uintptr_t)i[1];
			}
			if (i[2] != 0) {
				g_physical_handle = (void *)(uintptr_t)i[2];
			}
			return !g_on ? DEVICE_NONE : g_d3d12 ? DEVICE_XESS : layer_any_device();
		case CREATE: {
			ContextRequest request;
			return unpack(bytes, request) ? backend_create(request) : -10;
		}
		case FITS:
			return backend_fits(i[0], (uint32_t)i[1], (uint32_t)i[2], (uint32_t)i[3], (uint32_t)i[4]);
		case RETIRE:
			backend_retire(i[0]);
			break;
		case QUEUE: {
			Job job;
			return unpack(bytes, job) ? backend_queue(i[0], job) : 0;
		}
		case EXECUTED:
			return backend_executed();
		case FAILED:
			return backend_failed(i[0]);
		case LAST_ERROR:
			*text = g_error;
			break;
		case REPORT:
			*text = g_report;
			break;
	}
	return 0;
}

static void method_call(void *userdata, GDExtensionClassInstancePtr, const GDExtensionConstVariantPtr *args, GDExtensionInt count, GDExtensionVariantPtr ret, GDExtensionCallError *error) {
	const int m = (int)(intptr_t)userdata;
	const int want = (int)strlen(METHODS[m].args);
	if (count != want) {
		error->error = count < want ? GDEXTENSION_CALL_ERROR_TOO_FEW_ARGUMENTS : GDEXTENSION_CALL_ERROR_TOO_MANY_ARGUMENTS;
		error->expected = want;
		return;
	}
	int64_t ints[MAX_ARGS] = {};
	int n = 0;
	GdBytes bytes = {};
	bool has_bytes = false;
	for (int a = 0; a < want; a++) {
		if (METHODS[m].args[a] == 'b') {
			gd.bytes_from_variant(&bytes, (GDExtensionVariantPtr)args[a]);
			has_bytes = true;
		} else {
			gd.int_from_variant(&ints[n++], (GDExtensionVariantPtr)args[a]);
		}
	}
	const char *text = "";
	int64_t value = run(m, ints, has_bytes ? &bytes : nullptr, &text);
	if (has_bytes) {
		gd.bytes_free(&bytes);
	}
	if (METHODS[m].ret == 'i') {
		gd.variant_from_int(ret, &value);
	} else {
		GdString s;
		gd.string_new(&s, text);
		gd.variant_from_string(ret, &s);
		gd.string_free(&s);
	}
}
static void method_ptrcall(void *userdata, GDExtensionClassInstancePtr, const GDExtensionConstTypePtr *args, GDExtensionTypePtr ret) {
	const int m = (int)(intptr_t)userdata;
	int64_t ints[MAX_ARGS] = {};
	int n = 0;
	GDExtensionConstTypePtr bytes = nullptr;
	for (int a = 0; METHODS[m].args[a]; a++) {
		if (METHODS[m].args[a] == 'b') {
			bytes = args[a];
		} else {
			ints[n++] = *(const int64_t *)args[a];
		}
	}
	const char *text = "";
	const int64_t value = run(m, ints, bytes, &text);
	if (METHODS[m].ret == 'i') {
		*(int64_t *)ret = value;
	} else {
		gd.string_free(ret);
		gd.string_new(ret, text);
	}
}

static GDExtensionObjectPtr create_instance(void *, GDExtensionBool) {
	GdString parent, self;
	gd.name_new(&parent, "RefCounted", true);
	gd.name_new(&self, "MLUpscalerNative", true);
	GDExtensionObjectPtr object = gd.construct(&parent);
	gd.set_instance(object, &self, (GDExtensionClassInstancePtr)1); // no state of its own
	return object;
}
static void free_instance(void *, GDExtensionClassInstancePtr) {}

static void register_class() {
	GdString cls, parent, no_name, hint, arg_name;
	gd.name_new(&cls, "MLUpscalerNative", true);
	gd.name_new(&parent, "RefCounted", true);
	gd.name_new(&no_name, "", true);
	gd.name_new(&arg_name, "value", true);
	gd.string_new(&hint, "");
	GDExtensionClassCreationInfo5 info = {};
	info.is_exposed = false; // exposed classes crash Godot 4.7.2 at the end of a project's first import
	info.create_instance_func = create_instance;
	info.free_instance_func = free_instance;
	gd.register_class(g_library, &cls, &parent, &info);
	auto property = [&](GDExtensionVariantType type, GdString *name) {
		GDExtensionPropertyInfo p = {};
		p.type = type;
		p.name = name;
		p.class_name = &no_name;
		p.hint_string = &hint;
		p.usage = 6; // PROPERTY_USAGE_DEFAULT
		return p;
	};
	for (int m = 0; m < METHOD_COUNT; m++) {
		GdString name;
		gd.name_new(&name, METHODS[m].name, true);
		GDExtensionPropertyInfo args[MAX_ARGS];
		GDExtensionClassMethodArgumentMetadata meta[MAX_ARGS] = {};
		uint32_t n = 0;
		for (; METHODS[m].args[n]; n++) {
			args[n] = property(METHODS[m].args[n] == 'b' ? GDEXTENSION_VARIANT_TYPE_PACKED_BYTE_ARRAY : GDEXTENSION_VARIANT_TYPE_INT, &arg_name);
		}
		GDExtensionPropertyInfo ret = property(METHODS[m].ret == 's' ? GDEXTENSION_VARIANT_TYPE_STRING : GDEXTENSION_VARIANT_TYPE_INT, &no_name);
		GDExtensionClassMethodInfo mi = {};
		mi.name = &name;
		mi.method_userdata = (void *)(intptr_t)m;
		mi.call_func = method_call;
		mi.ptrcall_func = method_ptrcall;
		mi.method_flags = GDEXTENSION_METHOD_FLAG_NORMAL | GDEXTENSION_METHOD_FLAG_STATIC;
		mi.has_return_value = true;
		mi.return_value_info = &ret;
		mi.argument_count = n;
		mi.arguments_info = args;
		mi.arguments_metadata = meta;
		gd.register_method(g_library, &cls, &mi);
	}
	gd.string_free(&hint);
}

static void on_frame() {
	if (g_d3d12) { // on Vulkan the layer sees the frames
		backend_tick();
	}
}

static void on_initialize(void *, GDExtensionInitializationLevel level) {
	if (level == GDEXTENSION_INITIALIZATION_CORE) {
		g_on = layer_enable(); // Godot creates its Vulkan instance between these two levels
	} else if (level == GDEXTENSION_INITIALIZATION_SCENE) {
		layer_restore_environment();
		register_class();
	}
}
static void on_deinitialize(void *, GDExtensionInitializationLevel level) {
	if (level == GDEXTENSION_INITIALIZATION_SCENE) {
		backend_drop_all(nullptr);
		GdString cls;
		gd.name_new(&cls, "MLUpscalerNative", true);
		gd.unregister_class(g_library, &cls);
	}
}

extern "C" __declspec(dllexport) GDExtensionBool ml_upscaler_init(GDExtensionInterfaceGetProcAddress get, GDExtensionClassLibraryPtr library, GDExtensionInitialization *init) {
	g_library = library;
	bool ok = true;
	auto load = [&](auto &target, const char *name) {
		target = (std::remove_reference_t<decltype(target)>)get(name);
		ok = ok && target;
	};
	GDExtensionInterfaceGetVariantFromTypeConstructor from;
	GDExtensionInterfaceGetVariantToTypeConstructor to;
	GDExtensionInterfaceVariantGetPtrDestructor destructor;
	load(gd.name_new, "string_name_new_with_latin1_chars");
	load(gd.string_new, "string_new_with_utf8_chars");
	load(gd.byte_at, "packed_byte_array_operator_index_const");
	load(gd.register_class, "classdb_register_extension_class5");
	load(gd.register_method, "classdb_register_extension_class_method");
	load(gd.unregister_class, "classdb_unregister_extension_class");
	load(gd.construct, "classdb_construct_object2");
	load(gd.set_instance, "object_set_instance");
	load(from, "get_variant_from_type_constructor");
	load(to, "get_variant_to_type_constructor");
	load(destructor, "variant_get_ptr_destructor");
	GDExtensionInterfaceRegisterMainLoopCallbacks register_callbacks;
	load(register_callbacks, "register_main_loop_callbacks");
	if (!ok) {
		return false;
	}
	const GDExtensionMainLoopCallbacks callbacks = { nullptr, nullptr, on_frame };
	register_callbacks(g_library, &callbacks);
	gd.variant_from_int = from(GDEXTENSION_VARIANT_TYPE_INT);
	gd.variant_from_string = from(GDEXTENSION_VARIANT_TYPE_STRING);
	gd.int_from_variant = to(GDEXTENSION_VARIANT_TYPE_INT);
	gd.bytes_from_variant = to(GDEXTENSION_VARIANT_TYPE_PACKED_BYTE_ARRAY);
	gd.string_free = destructor(GDEXTENSION_VARIANT_TYPE_STRING);
	gd.bytes_free = destructor(GDEXTENSION_VARIANT_TYPE_PACKED_BYTE_ARRAY);
	init->minimum_initialization_level = GDEXTENSION_INITIALIZATION_CORE;
	init->initialize = on_initialize;
	init->deinitialize = on_deinitialize;
	return true;
}

BOOL WINAPI DllMain(HINSTANCE dll, DWORD reason, LPVOID) {
	if (reason == DLL_PROCESS_ATTACH) {
		DisableThreadLibraryCalls(dll);
		const DWORD n = GetModuleFileNameW(dll, g_dir, MAX_PATH);
		wchar_t *slash = n > 0 && n < MAX_PATH - 32 ? wcsrchr(g_dir, L'\\') : nullptr; // room for the file names
		*(slash ? slash + 1 : g_dir) = 0;
	}
	return TRUE;
}
