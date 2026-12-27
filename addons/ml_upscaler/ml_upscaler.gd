# SPDX-License-Identifier: MIT
class_name MLUpscaler
extends CompositorEffect
## Intel XeSS, AMD FSR 3.1, AMD FSR 4 and NVIDIA DLSS upscaling for stock Godot, Forward+.
## XeSS, FSR 4, DLSS and AMD's own build of FSR 3.1 exist for Windows alone, on Vulkan or Direct3D 12. Elsewhere FSR 3.1 runs as
## compute shaders. On Apple systems there is also MetalFX Temporal, which is the engine's own; this effect tells it about
## transparent things and sharpens, neither of which the engine does. The viewport's fsr_sharpness counts for FSR and MetalFX.
##
## Put [member transparency_mask] and then this into the effects of a [Compositor], call [method attach] for the viewport
## and set that viewport to FSR 2 ([constant Viewport.SCALING_3D_MODE_FSR2]) with the render scale of your choice. The
## engine's own FSR 2 draws until an upscaler is ready and whenever none can run, so there is always a picture.
##
## How it works: the viewport stays in FSR 2 mode, so the engine keeps jittering the camera. Only the render buffers are
## told to use an upscaler that exists on Apple systems alone; the renderer then skips its own pass and still reads
## "color_upscaled". This effect fills that texture: with a compute dispatch that the native part replaces by the library,
## or with the shaders of FSR 3.1.
## The technique comes from github.com/W3ltraumaff3/godot-fsr-upscaler, MIT, see licenses/.

const _Bridge := preload("internal/bridge.gd")
const _Fsr3 := preload("internal/fsr3.gd")
const _MetalFX := preload("internal/metalfx.gd")
const _Passes := preload("internal/passes.gd")
const _TransparencyMask := preload("internal/transparency_mask.gd")
const _View := preload("internal/view.gd")

const Backend = _Bridge.Backend
const DLSSPreset = _Bridge.DLSSPreset

## Which upscaler draws: MetalFX where there is one, else XeSS, unless you choose. Where the chosen one cannot run, FSR 3.1
## takes its place. FSR 4 runs only on the cards AMD's library takes it on, see [method unavailable_reason]. May change at
## any time, the engine's FSR 2 fills the gap of a few frames. FSR 3.1 costs more on Apple systems than elsewhere, as the
## render buffers have to be rebuilt twice in every frame there.
var backend: Backend = Backend.METALFX if metalfx_supported() else Backend.XESS
## DLSS only: NGX render preset hint (0 = Default). Known values are listed in [constant DLSSPreset]. Any positive integer
## is passed through unchanged so newer DLSS DLLs can use new presets; unsupported values fall back to Default inside NGX.
var dlss_preset: int = DLSSPreset.DEFAULT
## Both FSR, not XeSS. On = it measures how bright the picture is, as AMD advises. Off = it takes the colours as they are,
## which can look a little better when the scene is lit so that it needs no exposure correction. May change at any time.
var fsr_auto_exposure := true
## Off = the engine's FSR 2.
var active := true
## Finds particles, glass and other transparent things, which have no motion of their own and would leave trails. It
## belongs into the compositor's effects before this one; without it the upscaler works, but knows nothing of them.
var transparency_mask: CompositorEffect = _TransparencyMask.new()
## A camera that moves or turns further than this in one frame starts a new history.
var cut_distance := 25.0
var cut_angle := deg_to_rad(40.0)

var _passes := _Passes.new()
var _views: Array[_View] = []
var _probe_tasks: Array[int] = [] # main thread only


## Why this backend cannot run on this start of the program, "" = it can. A size it does not take shows only later, and so
## does a card that FSR 4 does not support: a few frames after [member backend] is set to it.
static func unavailable_reason(which := Backend.XESS) -> String:
	var reason := _Bridge.unavailable_reason(which)
	return _Fsr3.unavailable_reason() if which == Backend.FSR3 and reason != "" else reason


## The upscaler's name and version, such as "FSR 3.1.6". That of AMD's library is complete only once it has run.
static func version(which: Backend) -> String:
	if which == Backend.FSR3 and _Bridge.unavailable_reason(which) != "" and unavailable_reason(which) == "":
		return _Fsr3.NAME
	return _Bridge.version(which)


## Whether Godot's MetalFX Temporal upscaler is supported on this system and renderer.
static func metalfx_supported() -> bool:
	return unavailable_reason(Backend.METALFX) == ""


## Backends whose [method unavailable_reason] is currently empty. Note that hardware-only checks (such as FSR 4 card
## support or DLSS on non-RTX cards) are finalized only after context creation or [method probe_backend].
static func available_backends() -> Array[Backend]:
	var result: Array[Backend] = []
	for which: Backend in Backend.values():
		if unavailable_reason(which) == "":
			result.append(which)
	return result


## Text for a log or a bug report.
static func diagnostics() -> String:
	return "%s\nFSR 3.1 as shaders: %s\nMetalFX: %s" % [_Bridge.diagnostics(), _Fsr3.unavailable_reason(), unavailable_reason(Backend.METALFX)]


## Probes whether [param which] can create a context on this GPU without switching the viewport to it.
## Calls [param on_done](ok: bool, message: String) on the main thread when finished.
func probe_backend(which: Backend, on_done: Callable = Callable()) -> void:
	var reason := unavailable_reason(which)
	if reason != "":
		if on_done.is_valid():
			on_done.call_deferred(false, reason)
		return
	if which == Backend.METALFX or which == Backend.FSR3 and _Bridge.unavailable_reason(which) != "":
		if on_done.is_valid():
			on_done.call_deferred(true, "available")
		return
	RenderingServer.call_on_render_thread(_start_probe.bind(which, on_done))


func _start_probe(which: Backend, on_done: Callable) -> void:
	var keep := self
	if keep == null:
		return
	if _passes.rd == null:
		if on_done.is_valid():
			on_done.call_deferred(false, "rendering device is not ready")
		return
	var request := _Bridge.pack_request(_passes.rd, Vector4i(640, 360, 1280, 720), which, false)
	var task_id := WorkerThreadPool.add_task(MLUpscaler._run_probe_task.bind(which, request, on_done), false, "upscaler probe")
	_register_probe_task.call_deferred(task_id)


func _register_probe_task(task_id: int) -> void:
	var pending: Array[int] = []
	for id: int in _probe_tasks:
		if WorkerThreadPool.is_task_completed(id):
			WorkerThreadPool.wait_for_task_completion(id)
		else:
			pending.append(id)
	pending.append(task_id)
	_probe_tasks = pending


static func _run_probe_task(which: Backend, request: PackedByteArray, on_done: Callable) -> void:
	var handle := _Bridge.create_context(request)
	if handle > 0:
		_Bridge.retire_context(handle)
		if on_done.is_valid():
			on_done.call_deferred(true, "available")
		return
	var err := _Bridge.last_error()
	if handle == _Bridge.UNSUPPORTED:
		_Bridge.give_up.call_deferred(which)
	if on_done.is_valid():
		on_done.call_deferred(false, err)


## Converts "DEFAULT", a preset letter ("A"-"Z", case-insensitive), or a non-negative integer string to an NGX preset ID.
static func dlss_preset_from_name(preset_name: String) -> int:
	var s := preset_name.strip_edges().to_upper()
	if s == "" or s == "DEFAULT":
		return 0
	if s.length() == 1:
		var code := s.unicode_at(0)
		if code >= 65 and code <= 90:
			return code - 64
	if s.is_valid_int():
		return maxi(s.to_int(), 0)
	return 0


## Upscale this viewport. The effect must be in the compositor its camera or world uses.
func attach(viewport: Viewport) -> void:
	if _find_view(viewport) == null:
		_views.append(_View.new(viewport))


## The chosen backend draws this viewport right now. False = something else does, see [method current_name].
func is_running(viewport: Viewport) -> bool:
	var view := _find_view(viewport)
	if backend == Backend.METALFX:
		return view != null and _metalfx_draws(viewport)
	return view != null and view.running and (view.backend == backend or backend == Backend.FSR3 and view.backend == _View.FSR3_SHADERS)


## What draws this viewport right now, for a label or a log: "XeSS 2.0.2", "MetalFX Temporal", "FSR 2", or "" when the
## viewport is not set to FSR 2.
func current_name(viewport: Viewport) -> String:
	var view := _find_view(viewport)
	if view and view.running:
		return _Fsr3.NAME if view.backend == _View.FSR3_SHADERS else _Bridge.version(view.backend as Backend)
	if viewport.scaling_3d_mode != Viewport.SCALING_3D_MODE_FSR2:
		return ""
	return _MetalFX.NAME if view and _metalfx_draws(viewport) else "FSR 2"


## Forget the previous frames: for a hard cut that [member cut_distance] and [member cut_angle] miss.
func reset_history() -> void:
	for view in _views:
		view.reset = true


func _find_view(viewport: Viewport) -> _View:
	for view in _views:
		if view.viewport_id == viewport.get_instance_id():
			return view
	return null


# --- start and end ---

func _init() -> void:
	transparency_mask.passes = _passes
	effect_callback_type = EFFECT_CALLBACK_TYPE_POST_TRANSPARENT
	access_resolved_color = true
	access_resolved_depth = true
	needs_motion_vectors = true
	enabled = false
	if unavailable_reason(Backend.XESS) == "" or unavailable_reason(Backend.FSR3) == "" or unavailable_reason(Backend.DLSS) == "" or metalfx_supported():
		RenderingServer.call_on_render_thread(_passes.set_up)
		RenderingServer.frame_pre_draw.connect(_pre_draw)


func _notification(what: int) -> void:
	if what != NOTIFICATION_PREDELETE:
		return
	if metalfx_supported():
		for view in _views:
			var viewport := instance_from_id(view.viewport_id) as Viewport
			if viewport:
				_MetalFX.choose(viewport, false)
	if _passes.rd == null:
		return
	# This object is gone by the time the render thread gets there: static functions only, with all they need bound.
	if OS.get_thread_caller_id() == OS.get_main_thread_id():
		RenderingServer.force_sync() # with a separate render thread a callback of this object may be running
		for task_id: int in _probe_tasks:
			WorkerThreadPool.wait_for_task_completion(task_id)
		_probe_tasks.clear()
		MLUpscaler._release_between_frames(_views, _passes)
	else: # a callback held the last reference: the frame it belongs to still needs its buffers
		MLUpscaler._release_between_frames.call_deferred(_views, _passes)


static func _release_between_frames(views: Array[_View], passes: _Passes) -> void:
	RenderingServer.call_on_render_thread(MLUpscaler._release.bind(views, passes))


static func _release(views: Array[_View], passes: _Passes) -> void:
	for view in views:
		view.release()
	if passes:
		passes.release()


# --- once per frame, before the engine draws ---

func _pre_draw() -> void:
	var wishes := {} # _View -> _View.Wish
	var any_wanted := false
	for view: _View in _views.duplicate():
		var viewport := instance_from_id(view.viewport_id) as Viewport
		if viewport:
			if metalfx_supported():
				_MetalFX.choose(viewport, _metalfx_draws(viewport))
			wishes[view] = _wish_for(viewport)
			any_wanted = any_wanted or wishes[view].backend != _View.NONE or wishes[view].metalfx
		else:
			_views.erase(view)
			var gone: Array[_View] = [view]
			RenderingServer.call_on_render_thread(MLUpscaler._release.bind(gone, null))
	if enabled != any_wanted:
		enabled = any_wanted
	RenderingServer.call_on_render_thread(_begin_frame.bind(wishes))


func _wish_for(viewport: Viewport) -> _View.Wish:
	var wish := _View.Wish.new()
	wish.metalfx = _metalfx_draws(viewport)
	wish.other_mode = viewport.scaling_3d_mode != Viewport.SCALING_3D_MODE_FSR2
	if active and not wish.metalfx and not viewport.use_xr and viewport.scaling_3d_mode == Viewport.SCALING_3D_MODE_FSR2 \
			and viewport.scaling_3d_scale <= 1.0:
		wish.backend = _choose_backend()
	wish.fixed_exposure = (wish.backend == Backend.FSR3 or wish.backend == Backend.FSR4) and not fsr_auto_exposure
	wish.dlss_preset = maxi(dlss_preset, 0) if wish.backend == Backend.DLSS else 0
	wish.mip_bias = log(viewport.scaling_3d_scale) / log(2.0) + viewport.texture_mipmap_bias # as the engine does for FSR 2
	wish.anisotropy = viewport.anisotropic_filtering_level
	wish.debanding = viewport.use_debanding and not viewport.use_hdr_2d # as the engine: not for a target with more than 8 bits
	wish.delta = viewport.get_process_delta_time()
	# Native FSR retains the engine's history and auto exposure. Only a resize needs the workaround.
	if _MetalFX.engine_has_it() and wish.backend != _View.NONE and viewport.scaling_3d_scale < 1.0:
		wish.history = _MetalFX.needs_history(viewport)
		wish.exposure = _MetalFX.take_exposure(viewport, wish.delta)
	return wish


func _metalfx_draws(viewport: Viewport) -> bool:
	return active and backend == Backend.METALFX and metalfx_supported() and _MetalFX.fits(viewport)


## The chosen one, else FSR 3.1 from the library, else as shaders. MetalFX is not ours to draw.
func _choose_backend() -> int:
	for which: Backend in [backend, Backend.FSR3]:
		if which != Backend.METALFX and _Bridge.unavailable_reason(which) == "":
			return which
	return _View.FSR3_SHADERS if _Fsr3.unavailable_reason() == "" else _View.NONE


func _begin_frame(wishes: Dictionary) -> void:
	var keep := self # see _render_callback
	if keep == null:
		return
	_Bridge.give_up_on_failed()
	for view: _View in wishes:
		view.begin_frame(wishes[view], _passes)


# --- inside the frame ---

func _render_callback(_type: int, data: RenderData) -> void:
	# With a separate render thread the program may let go of this object at any moment: hold it, or stop if it is going.
	var keep := self
	if keep == null:
		return
	var buffers := data.get_render_scene_buffers() as RenderSceneBuffersRD
	var scene := data.get_render_scene_data() as RenderSceneDataRD
	if buffers == null or scene == null or not _passes.ready:
		return
	for view in _views:
		if view.render_target == buffers.get_render_target():
			_draw_view(view, buffers, scene)
			return


func _draw_view(view: _View, buffers: RenderSceneBuffersRD, scene: RenderSceneDataRD) -> void:
	var projection := scene.get_cam_projection()
	var camera := scene.get_cam_transform()
	# The projection the scene was drawn with has the jitter in its third column.
	var jitter := Vector2(-projection.z.x, -projection.z.y) * Vector2(buffers.get_internal_size()) * 0.5
	projection.z.x = 0.0
	projection.z.y = 0.0
	# Not for orthogonal and off-centre cameras or two eyes: the engine's FSR 2 takes over in the next frame.
	var usable := projection.w.w == 0.0 and absf(jitter.x) < 1.0 and absf(jitter.y) < 1.0 and buffers.get_view_count() == 1
	view.see(buffers, usable)
	if view.running and buffers.get_scaling_3d_mode() == _View.drawing_mode():
		_prepare(view, buffers, projection, camera)
		_upscale(view, buffers, projection, jitter)
	elif view.wish.metalfx and usable and buffers.get_scaling_3d_mode() == _View.MODE_OURS:
		_prepare(view, buffers, projection, camera)
		_passes.improve_metalfx_input(buffers, view.reset)
		view.reset = false
	view.last_projection = projection
	view.last_camera = camera


## Depth, motion and mask, and whether the history is of any use.
func _prepare(view: _View, buffers: RenderSceneBuffersRD, projection: Projection, camera: Transform3D) -> void:
	var move := view.last_camera.affine_inverse() * camera
	if move.origin.length() > cut_distance or move.basis.get_rotation_quaternion().get_angle() > cut_angle:
		view.reset = true
	_passes.prepare(buffers, view.last_projection * Projection(move) * projection.inverse())
	if transparency_mask.copied:
		transparency_mask.copied = false
		_passes.find_transparent(buffers, view.frame, view.last_mask_frame == view.frame - 1 and not view.reset)
		view.last_mask_frame = view.frame
	else:
		_passes.clear_mask(buffers)


func _upscale(view: _View, buffers: RenderSceneBuffersRD, projection: Projection, jitter: Vector2) -> void:
	var job := _passes.make_job(buffers, projection, jitter, view.wish.delta, view.reset)
	if view.fsr3:
		view.fsr3.upscale(job)
		view.present(buffers)
		view.reset = false
	elif _passes.upscale_with_library(view.context, job):
		view.reset = false
	if view.wish.debanding:
		_passes.dither(buffers)
