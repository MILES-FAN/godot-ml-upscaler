# SPDX-License-Identifier: MIT
extends RefCounted
## One viewport: decides in each frame whether one of our upscalers or the engine draws it, and remembers what the next frame needs.
## Lives on the render thread; the main thread only reads [member running] and [member backend] and asks for a reset.

const Bridge := preload("bridge.gd")
const Fsr3 := preload("fsr3.gd")
const MetalFX := preload("metalfx.gd")
const Passes := preload("passes.gd")

const MODE_ENGINE := RenderingServer.VIEWPORT_SCALING_3D_MODE_FSR2
const MODE_OURS := RenderingServer.VIEWPORT_SCALING_3D_MODE_METALFX_TEMPORAL
const MODE_PLAIN := RenderingServer.VIEWPORT_SCALING_3D_MODE_BILINEAR # see swap
## Frames a new output size must last before a context is made for it, so that dragging a window makes one and not fifty.
## A new render scale alone has nothing to wait for.
const SETTLE_FRAMES := 12
const LONG_AGO := -10
## Values of [member Wish.backend] next to those of Bridge.Backend.
const NONE := -1
const FSR3_SHADERS := 100 # FSR 3.1 without a library


## What the main thread wants for one frame.
class Wish:
	var backend := NONE # NONE = the engine shall draw
	var metalfx := false # the engine draws, and with MetalFX, whose mode looks like ours
	var other_mode := false # the viewport is not set to FSR 2: whatever mode the buffers have, the engine chose it
	var fixed_exposure := false
	var dlss_preset := 0
	var mip_bias := 0.0
	var anisotropy := 0
	var debanding := false
	var delta := 0.0
	# Only for View.swap:
	var history := false # SSR or SSIL is on
	## The camera's auto exposure: lowest and highest brightness, and the share of the way to a new one in this frame. Empty = off.
	var exposure := PackedFloat32Array()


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

## Where the engine has MetalFX built in, buffers in MODE_OURS would make it draw over our picture. There the scene is
## drawn in MODE_PLAIN, and [method present] rebuilds the buffers in MODE_OURS when it is too late for MetalFX in this
## frame but early enough for the engine to read our picture. A rebuild empties the buffers, so passes.gd saves what the
## engine still needs and puts it back. At native resolution the plain renderer can read the result directly.
var swap := MetalFX.engine_has_it()
var _kept_for := 0 # the buffers whose textures passes.gd keeps for us
var _exposed_frame := LONG_AGO # the last one with auto exposure
var _passes: Passes
var _buffers: WeakRef
var _last_usable_frame := LONG_AGO


func _init(viewport: Viewport) -> void:
	viewport_id = viewport.get_instance_id()
	render_target = RenderingServer.viewport_get_render_target(viewport.get_viewport_rid())


## Between two frames: the only time the render buffers may change hands.
func begin_frame(new_wish: Wish, passes: Passes) -> void:
	frame += 1
	wish = new_wish
	_passes = passes
	_collect_context()
	if wish.metalfx: # the engine has set the buffers up for it: hands off
		running = false
		_retire()
		_drop_kept()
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
		_drop_kept()
		return
	var mode := buffers.get_scaling_3d_mode()
	# False when the engine has set the buffers up again.
	running = running and not wish.other_mode and (mode == MODE_OURS or swap and mode == MODE_PLAIN)
	var ready := _may_run() and _has_upscaler(buffers, passes)
	if running and not ready:
		_configure(buffers, MODE_ENGINE)
		running = false
	elif ready and not running and mode == MODE_ENGINE:
		if swap:
			_kept_for = buffers.get_instance_id()
			passes.keep(_kept_for)
		else:
			_configure(buffers, MODE_OURS)
			_create_output(buffers)
		running = true
		reset = true
		last_mask_frame = LONG_AGO
		_exposed_frame = LONG_AGO
	if running and swap and mode != MODE_PLAIN:
		_configure(buffers, MODE_PLAIN)
		if wish.history:
			passes.restore_history(buffers)
		else:
			passes.drop_history(_kept_for)
	elif not running:
		_drop_kept()


## Inside a frame: these are the buffers it is drawn with, and whether its camera suits the upscalers.
func see(buffers: RenderSceneBuffersRD, usable: bool) -> void:
	if _get_buffers() != buffers:
		_buffers = weakref(buffers)
	if usable:
		_last_usable_frame = frame


## The mode of the buffers while the engine draws a scene that is ours to upscale.
static func drawing_mode() -> RenderingServer.ViewportScaling3DMode:
	return MODE_PLAIN if MetalFX.engine_has_it() else MODE_OURS


## After the upscaler, still inside the frame.
func present(buffers: RenderSceneBuffersRD) -> void:
	if swap:
		if buffers.get_internal_size() == buffers.get_target_size():
			_passes.hand_over(buffers)
			return
		_passes.save(buffers, wish.history)
		_configure(buffers, MODE_OURS)
		_create_output(buffers)
		_passes.hand_over(buffers)
		_passes.restore(buffers, wish.exposure, _exposed_frame != frame - 1)
		if not wish.exposure.is_empty():
			_exposed_frame = frame


## The viewport may live on without the effect: the engine upscales it again.
func release() -> void:
	if _task >= 0:
		_finish_task()
	var buffers := _get_buffers()
	if running and buffers and buffers.get_scaling_3d_mode() in [MODE_OURS, drawing_mode()]:
		_configure(buffers, MODE_ENGINE)
	running = false
	_retire()
	_drop_kept()


func _drop_kept() -> void:
	if _kept_for != 0:
		_passes.drop(_kept_for)
		_kept_for = 0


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
		if _sizes.z != sizes.z or _sizes.w != sizes.w:
			_sizes_since = frame
		_sizes = sizes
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
