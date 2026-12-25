# SPDX-License-Identifier: MIT
extends RefCounted
## One viewport: decides in each frame whether one of our upscalers or the engine draws it, and remembers what the next frame needs.
## Lives on the render thread; the main thread only reads [member running] and [member backend] and asks for a reset.

const Bridge := preload("bridge.gd")
const Fsr3 := preload("fsr3.gd")
const Passes := preload("passes.gd")

const MODE_ENGINE := RenderingServer.VIEWPORT_SCALING_3D_MODE_FSR2
const MODE_OURS := RenderingServer.VIEWPORT_SCALING_3D_MODE_METALFX_TEMPORAL
## Frames a new size must last before a context is made for it, so that dragging a window makes one and not fifty.
const SETTLE_FRAMES := 12
const LONG_AGO := -10
## Values of [member Wish.backend] next to those of Bridge.Backend.
const NONE := -1
const FSR3_SHADERS := 100 # FSR 3.1 without a library


## What the main thread wants for one frame.
class Wish:
	var backend := NONE # NONE = the engine shall draw
	var metalfx := false # the engine draws, and with MetalFX, whose mode looks like ours
	var fixed_exposure := false
	var dlss_preset := 0
	var mip_bias := 0.0
	var anisotropy := 0
	var delta := 0.0


var viewport_id := 0
var render_target: RID
var wish := Wish.new()
var frame := 0
var running := false # one of ours draws

# For the next frame.
var reset := true
var last_projection := Projection.IDENTITY
var last_camera := Transform3D.IDENTITY
var last_mask_frame := LONG_AGO

# The upscaler, and what it is or was made for.
var context := 0 # the library's
var fsr3: Fsr3 # without a library
var backend := NONE
var _fixed_exposure := false
var _dlss_preset := 0
var _sizes := Vector4i.ZERO # render and output size
var _sizes_since := 0
var _refused_sizes := Vector4i.ZERO
var _task := -1
var _task_result: Array[int] = []

var _buffers: WeakRef
var _last_usable_frame := LONG_AGO


func _init(viewport: Viewport) -> void:
	viewport_id = viewport.get_instance_id()
	render_target = RenderingServer.viewport_get_render_target(viewport.get_viewport_rid())


## Between two frames: the only time the render buffers may change hands.
func begin_frame(new_wish: Wish, passes: Passes) -> void:
	frame += 1
	wish = new_wish
	_collect_context()
	if wish.metalfx: # the engine has set the buffers up for it: hands off
		running = false
		_retire()
		return
	if wish.backend != NONE and _task < 0 and (backend != wish.backend or _fixed_exposure != wish.fixed_exposure or _dlss_preset != wish.dlss_preset):
		_retire()
		backend = wish.backend
		_fixed_exposure = wish.fixed_exposure
		_dlss_preset = wish.dlss_preset
		_refused_sizes = Vector4i.ZERO
	var buffers := _get_buffers()
	if buffers == null:
		running = false
		return
	var mode := buffers.get_scaling_3d_mode()
	running = running and mode == MODE_OURS # false when the engine has set the buffers up again
	var ready := _may_run() and _has_upscaler(buffers, passes)
	if running and not ready:
		_configure(buffers, MODE_ENGINE)
		running = false
	elif ready and not running and mode == MODE_ENGINE:
		_configure(buffers, MODE_OURS)
		_create_output(buffers)
		running = true
		reset = true


## Inside a frame: these are the buffers it is drawn with, and whether its camera suits the upscalers.
func see(buffers: RenderSceneBuffersRD, usable: bool) -> void:
	if _get_buffers() != buffers:
		_buffers = weakref(buffers)
	if usable:
		_last_usable_frame = frame


## The viewport may live on without the effect: the engine upscales it again.
func release() -> void:
	if _task >= 0:
		_finish_task()
	var buffers := _get_buffers()
	if running and buffers and buffers.get_scaling_3d_mode() == MODE_OURS:
		_configure(buffers, MODE_ENGINE)
	running = false
	_retire()


func _may_run() -> bool:
	if wish.backend == NONE or backend != wish.backend or _last_usable_frame < frame - 1:
		return false
	return (Fsr3.unavailable_reason() if backend == FSR3_SHADERS else Bridge.unavailable_reason(backend as Bridge.Backend)) == ""


func _get_buffers() -> RenderSceneBuffersRD:
	return _buffers.get_ref() if _buffers else null


# --- the upscaler ---

## True when one for these sizes is there. Otherwise it is made, by a library on a worker thread.
func _has_upscaler(buffers: RenderSceneBuffersRD, passes: Passes) -> bool:
	var size := buffers.get_internal_size()
	var target := buffers.get_target_size()
	var sizes := Vector4i(size.x, size.y, target.x, target.y)
	if context > 0:
		if Bridge.context_fits(context, sizes):
			return true
		_retire()
	if fsr3:
		if fsr3.sizes == sizes:
			return true
		_retire()
	var loaded := backend != FSR3_SHADERS or passes.fsr3_shaders.ready(passes.rd)
	if _sizes != sizes:
		_sizes = sizes
		_sizes_since = frame
	if _task >= 0 or not loaded or _refused_sizes == sizes or frame - _sizes_since < SETTLE_FRAMES:
		return false
	if backend == FSR3_SHADERS:
		if Fsr3.takes(sizes):
			fsr3 = Fsr3.new(passes.rd, passes.fsr3_shaders, sizes, _fixed_exposure)
		else:
			_refuse("FSR cannot upscale %dx%d to %dx%d" % [size.x, size.y, target.x, target.y])
		return fsr3 != null
	_task_result = []
	_task = WorkerThreadPool.add_task(_create_context.bind(Bridge.pack_request(passes.rd, sizes, backend as Bridge.Backend, _fixed_exposure, _dlss_preset),
			_task_result), false, "upscaler context")
	return false


static func _create_context(request: PackedByteArray, result: Array[int]) -> void:
	result.append(Bridge.create_context(request))


func _collect_context() -> void:
	if _task < 0 or not WorkerThreadPool.is_task_completed(_task):
		return
	_finish_task()
	if context > 0:
		return
	if _task_result[0] == Bridge.UNSUPPORTED:
		Bridge.give_up(backend as Bridge.Backend)
	else:
		_refuse(Bridge.last_error())


func _refuse(reason: String) -> void:
	_refused_sizes = _sizes
	push_warning("ML upscaler: %s. The engine's FSR 2 stays for this size." % reason)


func _finish_task() -> void:
	WorkerThreadPool.wait_for_task_completion(_task)
	_task = -1
	context = maxi(_task_result[0], 0)


func _retire() -> void:
	if context > 0:
		Bridge.retire_context(context)
		context = 0
	if fsr3:
		fsr3.release()
		fsr3 = null


# --- the engine's render buffers ---

## The engine's own set-up of these buffers, with another upscaler in it.
func _configure(buffers: RenderSceneBuffersRD, mode: RenderingServer.ViewportScaling3DMode) -> void:
	var c := RenderSceneBuffersConfiguration.new()
	c.render_target = buffers.get_render_target()
	c.internal_size = buffers.get_internal_size()
	c.target_size = buffers.get_target_size()
	c.view_count = buffers.get_view_count()
	c.scaling_3d_mode = mode
	c.msaa_3d = buffers.get_msaa_3d()
	c.screen_space_aa = buffers.get_screen_space_aa()
	c.fsr_sharpness = buffers.get_fsr_sharpness()
	c.texture_mipmap_bias = wish.mip_bias
	c.anisotropic_filtering_level = wish.anisotropy as RenderingServer.ViewportAnisotropicFiltering
	buffers.configure(c)


## The texture the renderer reads in place of its own upscaler's.
static func _create_output(buffers: RenderSceneBuffersRD) -> void:
	buffers.create_texture(&"render_buffers", &"color_upscaled", RenderingDevice.DATA_FORMAT_R16G16B16A16_SFLOAT,
			RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT | RenderingDevice.TEXTURE_USAGE_STORAGE_BIT
			| RenderingDevice.TEXTURE_USAGE_COLOR_ATTACHMENT_BIT | RenderingDevice.TEXTURE_USAGE_INPUT_ATTACHMENT_BIT
			| RenderingDevice.TEXTURE_USAGE_CAN_COPY_TO_BIT, RenderingDevice.TEXTURE_SAMPLES_1, buffers.get_target_size(), 1, 1, true, false)
