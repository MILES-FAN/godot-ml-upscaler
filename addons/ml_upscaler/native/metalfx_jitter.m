// SPDX-License-Identifier: MIT
// macOS, Godot before 4.8: tells MetalFX Temporal where in the pixel each frame was sampled.
//
// The engine moves the camera by a part of a pixel in every frame and has to tell MetalFX by how much, in pixels. Godot 4.7
// leaves out the step from parts of the picture to pixels, and turns the sign of y (github.com/godotengine/godot/pull/125680).
// The numbers arrive some thousand times too small, so MetalFX takes all frames for samples of the same spot and averages
// them: a still picture gets softer instead of sharper. No script can reach these numbers, so this corrects them on their
// way, in the two setters of MetalFX that the engine calls.
//
// To see what the engine does by itself, set the environment variable ML_UPSCALER_KEEP_JITTER=1.
#import <Foundation/Foundation.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <math.h>
#include <stdlib.h>

#include "gdextension_interface.h"

typedef void (*SetFloat)(id, SEL, float);
typedef id (*MakeScaler)(id, SEL, id);

static SetFloat g_set_x, g_set_y;
static MakeScaler g_make;

static float size_of(id scaler, const char *name) {
	return (float)((NSUInteger(*)(id, SEL))objc_msgSend)(scaler, sel_registerName(name));
}

// With the size left out it is never more than half a pixel of a picture this large. Anything above is right and stays as it is.
static float corrected(float jitter, float size, float sign) {
	return fabsf(jitter) * size <= 0.5001f ? jitter * size * sign : jitter;
}

static void set_x(id self, SEL name, float jitter) {
	g_set_x(self, name, corrected(jitter, size_of(self, "inputWidth"), 1.0f));
}

static void set_y(id self, SEL name, float jitter) {
	g_set_y(self, name, corrected(jitter, size_of(self, "inputHeight"), -1.0f));
}

// The class behind the protocol MTLFXTemporalScaler is known only once there is an object of it.
static id make(id self, SEL name, id device) {
	id scaler = g_make(self, name, device);
	static dispatch_once_t once;
	if (scaler) {
		dispatch_once(&once, ^{
			Method x = class_getInstanceMethod(object_getClass(scaler), sel_registerName("setJitterOffsetX:"));
			Method y = class_getInstanceMethod(object_getClass(scaler), sel_registerName("setJitterOffsetY:"));
			if (x && y) {
				g_set_x = (SetFloat)method_getImplementation(x);
				g_set_y = (SetFloat)method_getImplementation(y);
				method_setImplementation(x, (IMP)set_x);
				method_setImplementation(y, (IMP)set_y);
			}
		});
	}
	return scaler;
}

static void nothing(void *userdata, GDExtensionInitializationLevel level) {}

__attribute__((visibility("default"))) GDExtensionBool ml_upscaler_init(GDExtensionInterfaceGetProcAddress get_proc_address,
		GDExtensionClassLibraryPtr library, GDExtensionInitialization *initialization) {
	initialization->minimum_initialization_level = GDEXTENSION_INITIALIZATION_SCENE;
	initialization->initialize = nothing;
	initialization->deinitialize = nothing;

	GDExtensionGodotVersion2 version = { 0 };
	GDExtensionInterfaceGetGodotVersion2 get_version = (GDExtensionInterfaceGetGodotVersion2)get_proc_address("get_godot_version2");
	if (get_version) {
		get_version(&version);
	}
	const BOOL off = getenv("ML_UPSCALER_OFF") || [NSProcessInfo.processInfo.arguments containsObject:@"--no-ml-upscaler"];
	if (version.major != 4 || version.minor != 7 || off || getenv("ML_UPSCALER_KEEP_JITTER")) {
		return 1;
	}
	Class descriptor = objc_getClass("MTLFXTemporalScalerDescriptor"); // the engine links MetalFX; nil on systems without it
	Method method = descriptor ? class_getInstanceMethod(descriptor, sel_registerName("newTemporalScalerWithDevice:")) : NULL;
	if (method) {
		g_make = (MakeScaler)method_getImplementation(method);
		method_setImplementation(method, (IMP)make);
	}
	return 1;
}
