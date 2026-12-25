# SPDX-License-Identifier: MIT
extends RefCounted
## All calls into the native library, and what is known about each backend. Nothing here needs an instance.

const MetalFX := preload("metalfx.gd")

enum Backend { XESS, FSR3, FSR4, DLSS, METALFX } # order of BACKENDS in contexts.cpp; the library does not know METALFX
enum DLSSPreset { DEFAULT = 0, E = 5, F = 6, J = 10, K = 11, L = 12, M = 13 } # NVSDK_NGX_DLSS_Hint_Render_Preset

const NATIVE := &"MLUpscalerNative"
const NOT_LOOKED_YET := "?"
const UNSUPPORTED := -5 # from create_context: not on this card, whatever the size

static var _reasons: Array[String] = [NOT_LOOKED_YET, NOT_LOOKED_YET, NOT_LOOKED_YET, NOT_LOOKED_YET, NOT_LOOKED_YET] # why a backend cannot run, "" = it can


## One frame's work for an upscaler, in render pixels, milliseconds and radians.
class Job:
	var color: RID
	var depth: RID
	var motion: RID
	var mask: RID
	var output: RID
	var render_size: Vector2i
	var output_size: Vector2i
	var jitter: Vector2
	var reset := false
	var sharpness := 0.0 # 0 to 1
	var delta_ms := 0.0
	var near := 0.0
	var far := 0.0
	var fov_y := 0.0

	## struct Job in ml_upscaler.h.
	func pack(rd: RenderingDevice) -> PackedByteArray:
		var job := StreamPeerBuffer.new()
		for image: RID in [color, depth, motion, mask, output]:
			job.put_u64(rd.get_driver_resource(RenderingDevice.DRIVER_RESOURCE_TEXTURE, image, 0))
			job.put_u64(rd.get_driver_resource(RenderingDevice.DRIVER_RESOURCE_TEXTURE_VIEW, image, 0))
			job.put_u32(rd.get_driver_resource(RenderingDevice.DRIVER_RESOURCE_TEXTURE_DATA_FORMAT, image, 0))
		for size: Vector2i in [render_size, output_size]:
			job.put_u32(size.x)
			job.put_u32(size.y)
		job.put_float(jitter.x)
		job.put_float(jitter.y)
		job.put_u32(1 if reset else 0)
		for number: float in [sharpness, delta_ms, near, far, fov_y]:
			job.put_float(number)
		return job.data_array


## By the player or developer, for a game that does not start with the addon.
static func switched_off() -> bool:
	return "--no-ml-upscaler" in OS.get_cmdline_args() + OS.get_cmdline_user_args() or OS.has_environment("ML_UPSCALER_OFF")


static func unavailable_reason(which: Backend) -> String:
	if _reasons[which] == NOT_LOOKED_YET:
		_reasons[which] = _find_reason(which)
	return _reasons[which]


static func _find_reason(which: Backend) -> String:
	if which == Backend.METALFX:
		if switched_off():
			return "switched off"
		return "" if MetalFX.supported() else "exists only on Apple systems, with the Forward+ renderer on Metal"
	if not OS.has_feature("windows") or not OS.has_feature("x86_64"):
		return "exists only for Windows x86_64"
	if OS.has_environment("ML_UPSCALER_NO_LIBRARY"): # to see on Windows what other systems get
		return "switched off by ML_UPSCALER_NO_LIBRARY"
	if not ClassDB.class_exists(NATIVE):
		return "the native library is not loaded"
	if RenderingServer.get_current_rendering_method() != "forward_plus":
		return "needs the Forward+ renderer"
	# With the device AMD's library says at once whether this card gets FSR 4. Only the render thread may ask for it.
	var handles: Array[int] = [0, 0]
	var rd := RenderingServer.get_rendering_device()
	if rd and RenderingServer.is_on_render_thread():
		_read_device(rd, handles)
	elif rd and OS.get_thread_caller_id() == OS.get_main_thread_id():
		RenderingServer.call_on_render_thread(_read_device.bind(rd, handles))
		RenderingServer.force_sync()
	var device: int = _native(&"device_ready", [1 if _is_d3d12() else 0, handles[0], handles[1]]) # 0 = for none, 1 = for FSR alone
	if device == 0 or (device == 1 and which == Backend.XESS):
		return "switched off, or no device with the features needed: see diagnostics()"
	if _native(&"version", [which]) == "":
		return last_error()
	return ""


static func _read_device(rd: RenderingDevice, handles: Array[int]) -> void:
	handles[0] = rd.get_driver_resource(RenderingDevice.DRIVER_RESOURCE_LOGICAL_DEVICE, RID(), 0)
	handles[1] = rd.get_driver_resource(RenderingDevice.DRIVER_RESOURCE_PHYSICAL_DEVICE, RID(), 0)


static func _is_d3d12() -> bool: # the only other driver with Forward+ on Windows is Vulkan
	return RenderingServer.get_current_rendering_driver_name() == "d3d12"


static func version(which: Backend) -> String:
	if unavailable_reason(which) != "":
		return ""
	if which == Backend.METALFX:
		return MetalFX.NAME
	var prefix := "XeSS " if which == Backend.XESS else ("DLSS " if which == Backend.DLSS else "FSR ")
	return prefix + _native(&"version", [which])


static func diagnostics() -> String:
	if not ClassDB.class_exists(NATIVE):
		return unavailable_reason(Backend.XESS)
	return "XeSS: %s\nFSR 3.1: %s\nFSR 4: %s\nDLSS: %s\n%s%s" % [unavailable_reason(Backend.XESS), unavailable_reason(Backend.FSR3),
			unavailable_reason(Backend.FSR4), unavailable_reason(Backend.DLSS), _native(&"report"), last_error()]


static func last_error() -> String:
	return _native(&"last_error")


## This backend is out until the program starts again.
static func give_up(which: Backend) -> void:
	_reasons[which] = last_error()
	push_warning("ML upscaler: %s. Another upscaler takes over." % _reasons[which])


static func give_up_on_failed() -> void:
	for which: Backend in Backend.values():
		if which != Backend.METALFX and _reasons[which] == "" and _native(&"failed", [which]) != 0:
			give_up(which)


## Takes 0.1 to 2 seconds: for a worker thread. Returns the context, or 0 or less when there is none.
static func create_context(request: PackedByteArray) -> int:
	return _native(&"create_context", [request])


## struct ContextRequest in ml_upscaler.h. [param sizes]: render size, then output size.
static func pack_request(rd: RenderingDevice, sizes: Vector4i, which: Backend, fixed_exposure: bool, dlss_preset: int = 0) -> PackedByteArray:
	var request := StreamPeerBuffer.new()
	var first := RenderingDevice.DRIVER_RESOURCE_COMMAND_QUEUE if _is_d3d12() else RenderingDevice.DRIVER_RESOURCE_TOPMOST_OBJECT
	for resource in [first, RenderingDevice.DRIVER_RESOURCE_PHYSICAL_DEVICE,
			RenderingDevice.DRIVER_RESOURCE_LOGICAL_DEVICE]:
		request.put_u64(rd.get_driver_resource(resource, RID(), 0))
	for i in 4:
		request.put_u32(sizes[i])
	request.put_u32(which)
	request.put_u32(1 if fixed_exposure else 0)
	request.put_u32(maxi(dlss_preset, 0))
	return request.data_array


static func context_fits(context: int, sizes: Vector4i) -> bool:
	return _native(&"context_fits", [context, sizes.x, sizes.y, sizes.z, sizes.w]) != 0


## The library lets go of it once the graphics card is done with it.
static func retire_context(context: int) -> void:
	_native(&"retire_context", [context])


## Returns the number the marked dispatch has to carry, 0 = refused. 
static func queue_upscale(context: int, job: Job, rd: RenderingDevice) -> int:
	return _native(&"queue_upscale", [context, job.pack(rd)])


static func _native(method: StringName, args: Array = []) -> Variant:
	return ClassDB.class_call_static.callv([NATIVE, method] + args)
