extends Node3D
## Shows the upscaler and measures it. Keys: 1 to 9 choose a mode as the debug panel numbers them,
## H toggle debug panel, Space pause/resume, . step one frame, F11 fullscreen.
## Modes: xess, fsr3, fsr4, fsr4_lite, dlss, metalfx_temporal, metalfx_spatial, fsr2, bilinear, native, reference. Of the
## addon's own, the panel lists only those that the addon says can run here, and MetalFX Spatial only where the engine has it.
## For tests:  godot --path . --fixed-fps 60 -- --mode=xess --scale=0.667 --shots=<folder> [--static] [--frames=300]
## --fixedexposure turns off FSR's own exposure. --dlss_preset=K selects a DLSS render preset (0=Default, A-Z or integer ID).
## --nomask leaves out the mask for transparent things, --ab turns it on and off within the run and compares the GPU time.
## --scene=complex shows a rainy street corner full of glass, leaves, wires and particles in place of the simple scene,
## --scene=storm a ship in a thunderstorm. --every=30 saves a picture of each of the last 30 frames.
## --effects=all or --effects=glow,dof,ssr,ssil,exposure,fog turns on effects of the engine in the complex and the storm scene.
## The panel starts with all of them, a test with none.
## --glass adds glass and particles, --glass=hidden the same scene without them (to find the pixels they cover).
## Everything that moves depends on the frame number alone, so pictures of two runs can be compared.

const DebugUI := preload("debug_ui.gd")
const DEBUG_MENU_SCENE := "res://demo/debug_menu/addons/debug_menu/debug_menu.tscn"
const BACKENDS := {
	"xess": MLUpscaler.Backend.XESS,
	"fsr3": MLUpscaler.Backend.FSR3,
	"fsr4": MLUpscaler.Backend.FSR4,
	"fsr4_lite": MLUpscaler.Backend.FSR4,
	"dlss": MLUpscaler.Backend.DLSS,
	"metalfx_temporal": MLUpscaler.Backend.METALFX,
}
const BACKEND_NAMES := {
	MLUpscaler.Backend.XESS: "XeSS",
	MLUpscaler.Backend.FSR3: "FSR 3.1",
	MLUpscaler.Backend.FSR4: "FSR 4",
	MLUpscaler.Backend.DLSS: "DLSS",
	MLUpscaler.Backend.METALFX: "MetalFX Temporal",
}
## The engine's own modes; every other one is drawn in FSR 2 mode.
const ENGINE_SCALING := {
	"metalfx_spatial": Viewport.SCALING_3D_MODE_METALFX_SPATIAL,
	"bilinear": Viewport.SCALING_3D_MODE_BILINEAR,
	"native": Viewport.SCALING_3D_MODE_BILINEAR,
	"reference": Viewport.SCALING_3D_MODE_BILINEAR,
}
const FSR4_FORCE_MODES := {
	"fsr4": "int8",
	"fsr4_lite": "lite",
}
const LATENCY_WINDOW := 30


class _UpscaleTimer extends CompositorEffect:
	var _tag: String
	var _read_results: bool
	var upscale_ms := -1.0 # mask pre-pass + prepare/find_transparent/upscale
	var fsr2_ms := -1.0 # built-in FSR 2 + post (DemoUpscaleEnd -> vp_end_*)

	func _init(tag: String, cb_type: EffectCallbackType, read_results := false) -> void:
		_tag = tag
		_read_results = read_results
		effect_callback_type = cb_type

	func _render_callback(_type: int, _data: RenderData) -> void:
		var rd := RenderingServer.get_rendering_device()
		rd.capture_timestamp(_tag)
		if not _read_results:
			return
		var mask_begin := -1
		var mask_end := -1
		var up_begin := -1
		var up_end := -1
		var vp_end := -1
		for i in rd.get_captured_timestamps_count():
			var name := rd.get_captured_timestamp_name(i)
			var gpu_time := rd.get_captured_timestamp_gpu_time(i)
			match name:
				"DemoMaskBegin":
					mask_begin = gpu_time
				"DemoMaskEnd":
					mask_end = gpu_time
				"DemoUpscaleBegin":
					up_begin = gpu_time
				"DemoUpscaleEnd":
					up_end = gpu_time
				_:
					if up_end >= 0 and vp_end < 0 and name.begins_with("vp_end_"):
						vp_end = gpu_time
		var mask_ms := (mask_end - mask_begin) / 1000000.0 if (mask_begin >= 0 and mask_end >= mask_begin) else 0.0
		upscale_ms = mask_ms + (up_end - up_begin) / 1000000.0 if (up_begin >= 0 and up_end >= up_begin) else -1.0
		fsr2_ms = (vp_end - up_end) / 1000000.0 if (up_end >= 0 and vp_end >= up_end) else -1.0


var upscaler: MLUpscaler
var render_viewport: Viewport
var _mask_timer_begin: _UpscaleTimer
var _mask_timer_end: _UpscaleTimer
var _upscale_timer_begin: _UpscaleTimer
var _upscale_timer_end: _UpscaleTimer
var _latency_samples: Array[float] = []
var camera := Camera3D.new()
var scene_root: Node3D
var movers: Array[Node3D] = []
var moving_glass: Node3D
var particles: GPUParticles3D
var complex: Node3D
var debug_ui: DebugUI
var debug_menu: CanvasLayer
var options := {
	"mode": "xess", "scale": "0.667", "outscale": "1.0", "frames": "300", "shots": "", "static": "",
	"resize": "", "glass": "", "nomask": "", "ab": "", "scene": "", "every": "", "fixedexposure": "",
	"dlss_preset": "", "frame": "", "sharpness": "", "vsync": "", "relaunch": "", "effects": "",
}
var frame := 0
var sim_time := 0.0
var sim_frame := 0
var paused := false
var glass_enabled := true
var mask_enabled := true
var effects: Array[String] = [] # wanted ones, whether the scene has them or not
var output_scale := 1.0
var _initial_fsr4_force := ""
var _listed: Array[String] = [] # the modes in the debug panel
var _notices: Dictionary[int, String] = {} # backend -> why it is not in the panel although it was there or was asked for
var _to_probe: Array[MLUpscaler.Backend] = []
var gpu_times: Array[float] = []
var ab_times: Array = [[], []] # GPU time without and with the mask


func _ready() -> void:
	var mode_asked_for := false
	for arg in OS.get_cmdline_user_args():
		var parts := arg.trim_prefix("--").split("=", true, 1)
		options[parts[0]] = parts[1] if parts.size() > 1 else "1"
		mode_asked_for = mode_asked_for or parts[0] == "mode"
	_initial_fsr4_force = OS.get_environment("ML_UPSCALER_FSR4_FORCE").to_lower()
	var vsync_on: bool = (options.shots == "") if options.vsync == "" else (options.vsync != "0")
	DisplayServer.window_set_vsync_mode(DisplayServer.VSYNC_ENABLED if vsync_on else DisplayServer.VSYNC_DISABLED)
	paused = options.static != ""
	if options.frame != "":
		sim_time = maxf(float(options.frame), 0.0)
		sim_frame = int(sim_time)
	glass_enabled = options.glass != "hidden" and (options.glass != "" or options.scene != "" or options.shots == "")
	mask_enabled = options.nomask == ""
	if options.effects == "all" or options.effects == "" and not options.shots:
		effects.assign(DebugUI.EFFECTS.map(func(item: Array) -> String: return item[0]))
	else:
		effects.assign(options.effects.split(",", false))
	output_scale = clampf(float(options.outscale), 0.25, 1.0)
	if not options.shots and _initial_fsr4_force == "lite" and options.mode == "fsr4":
		options.mode = "fsr4_lite"
	render_viewport = get_viewport()
	if options.sharpness != "":
		render_viewport.fsr_sharpness = clampf(float(options.sharpness), 0.0, 2.0)
	if not options.shots and _needs_fsr4_relaunch(options.mode) and _relaunch_with_fsr4_force(options.mode):
		return
	add_child(camera)
	camera.current = true
	if not options.shots:
		get_window().size_changed.connect(_update_render_target_size)
		_update_render_target_size()
	_load_scene()

	if not options.shots and not mode_asked_for and not (options.mode in _listed_modes()):
		options.mode = "fsr3" # nobody asked for XeSS: no need to say that it is missing
	_add_upscaler()
	set_mode(options.mode)
	RenderingServer.viewport_set_measure_render_time(render_viewport.get_viewport_rid(), true)
	if options.shots:
		var reason := MLUpscaler.unavailable_reason(upscaler.backend)
		print("MLUpscaler: ", "available" if reason == "" else reason)
	else:
		_setup_debug_ui()
		_probe_backends()


func _update_render_target_size() -> void:
	if options.shots:
		return
	var win := get_window()
	var win_size := win.size
	if win_size.x <= 0 or win_size.y <= 0:
		return
	if output_scale >= 0.999:
		win.content_scale_mode = Window.CONTENT_SCALE_MODE_DISABLED
		win.content_scale_size = win_size
	else:
		var target := Vector2i(
			maxi(roundi(win_size.x * output_scale) & ~1, 64),
			maxi(roundi(win_size.y * output_scale) & ~1, 64)
		)
		win.content_scale_mode = Window.CONTENT_SCALE_MODE_VIEWPORT
		win.content_scale_aspect = Window.CONTENT_SCALE_ASPECT_IGNORE
		win.content_scale_size = target
	_sync_debug_ui()


func _render_target_size() -> Vector2i:
	var win := get_window()
	if win.content_scale_mode == Window.CONTENT_SCALE_MODE_VIEWPORT and win.content_scale_size.x > 0 and win.content_scale_size.y > 0:
		return win.content_scale_size
	return Vector2i(get_viewport().get_visible_rect().size)


func _setup_debug_ui() -> void:
	debug_ui = DebugUI.new()
	add_child(debug_ui)
	debug_ui.mode_selected.connect(set_mode)
	debug_ui.driver_selected.connect(set_driver)
	debug_ui.output_scale_changed.connect(set_output_scale)
	debug_ui.scale_changed.connect(set_scale_value)
	debug_ui.scene_selected.connect(set_scene)
	debug_ui.glass_toggled.connect(set_glass)
	debug_ui.effect_toggled.connect(set_effect)
	debug_ui.pause_toggled.connect(set_paused)
	debug_ui.step_requested.connect(step_frame)
	debug_ui.reset_frame_requested.connect(reset_frame)
	debug_ui.mask_toggled.connect(set_transparency_mask)
	debug_ui.auto_exposure_toggled.connect(set_fsr_auto_exposure)
	debug_ui.dlss_preset_changed.connect(set_dlss_preset)
	debug_ui.sharpness_changed.connect(set_fsr_sharpness)
	debug_ui.vsync_toggled.connect(set_vsync)
	debug_ui.fullscreen_toggled.connect(set_fullscreen)
	debug_ui.reset_history_requested.connect(reset_history)
	debug_ui.diagnostics_requested.connect(_push_diagnostics)
	if ResourceLoader.exists(DEBUG_MENU_SCENE):
		debug_menu = (load(DEBUG_MENU_SCENE) as PackedScene).instantiate() as CanvasLayer
		add_child(debug_menu)
		debug_menu.style = debug_menu.Style.VISIBLE_DETAILED
	_refresh_modes()


func _refresh_debug_menu() -> void:
	if debug_menu and not debug_menu.thread.is_alive():
		debug_menu.call_deferred(&"update_settings_label")


## The modes to offer: the engine's own, and of the addon's upscalers those that it says can run here.
func _listed_modes() -> Array[String]:
	var available := MLUpscaler.available_backends()
	var listed: Array[String] = []
	var rd := RenderingServer.get_rendering_device()
	for item: Array in DebugUI.MODES:
		var mode: String = item[0]
		if BACKENDS.has(mode) and not (BACKENDS[mode] in available):
			continue
		if mode == "metalfx_spatial" and not (rd and rd.has_feature(RenderingDevice.SUPPORTS_METALFX_SPATIAL)):
			continue
		listed.append(mode)
	return listed


## Every frame, as the addon may find out at any time that the card refuses an upscaler. A mode that is not listed cannot
## stay chosen either: FSR 3.1 takes its place, as it does inside the addon, and the panel says why.
func _refresh_modes() -> void:
	var listed := _listed_modes()
	if listed == _listed:
		return
	var gone: Array[String] = [options.mode]
	gone.append_array(_listed)
	for mode: String in gone:
		if BACKENDS.has(mode) and not (mode in listed):
			var which: MLUpscaler.Backend = BACKENDS[mode]
			_notices[which] = "%s is unavailable: %s" % [BACKEND_NAMES[which], MLUpscaler.unavailable_reason(which)]
	_listed = listed
	if options.mode in listed:
		_sync_debug_ui()
	else:
		set_mode("fsr3" if "fsr3" in listed else "fsr2")


## The addon knows that a card refuses an upscaler only once it has tried to make one. Try them now, one after the other,
## so that the list is right before somebody picks from it. Not the chosen one, which the viewport makes anyway, and not
## FSR 3.1, which stays in the list as shaders.
func _probe_backends() -> void:
	for which: MLUpscaler.Backend in MLUpscaler.available_backends():
		if which != MLUpscaler.Backend.FSR3 and not (upscaler.active and which == upscaler.backend):
			_to_probe.append(which)
	_probe_next()


func _probe_next(_ok := true, _message := "") -> void:
	if not _to_probe.is_empty():
		upscaler.probe_backend(_to_probe.pop_front(), _probe_next)


func _sync_debug_ui() -> void:
	if not debug_ui or not render_viewport:
		return
	var target_size := _render_target_size()
	var source_scale := render_viewport.scaling_3d_scale
	var source_size := Vector2i(maxi(roundi(target_size.x * source_scale), 1), maxi(roundi(target_size.y * source_scale), 1))
	debug_ui.apply_state({
		"mode": options.mode,
		"modes": _listed,
		"notice": "\n".join(PackedStringArray(_notices.values())),
		"driver": RenderingServer.get_current_rendering_driver_name().to_lower(),
		"scene": options.scene,
		"output_scale": output_scale,
		"target_size": target_size,
		"source_size": source_size,
		"scale": float(options.scale),
		"glass": glass_enabled,
		"effects": effects,
		"scene_effects": complex.EFFECTS if complex else [],
		"paused": paused,
		"mask": mask_enabled,
		"auto_exposure": upscaler.fsr_auto_exposure,
		"dlss_preset": upscaler.dlss_preset if upscaler else 0,
		"vsync": DisplayServer.window_get_vsync_mode() != DisplayServer.VSYNC_DISABLED,
		"fullscreen": _is_fullscreen(),
		"sharpness": render_viewport.fsr_sharpness,
	})
	_refresh_debug_menu()


func _push_diagnostics() -> void:
	if not debug_ui:
		return
	var avail_names := PackedStringArray()
	for b: MLUpscaler.Backend in MLUpscaler.available_backends():
		avail_names.append(MLUpscaler.Backend.keys()[b])
	var lines: PackedStringArray = [
		"Godot: %s" % Engine.get_version_info().string,
		"GPU: %s" % RenderingServer.get_video_adapter_name(),
		"Available backends: %s" % (", ".join(avail_names) if avail_names.size() > 0 else "none"),
	]
	for which: MLUpscaler.Backend in BACKEND_NAMES:
		lines.append("%s: %s (%s)" % [BACKEND_NAMES[which], MLUpscaler.version(which), _backend_status(which)])
	lines.append("")
	lines.append(MLUpscaler.diagnostics())
	debug_ui.set_diagnostics_text("\n".join(lines))


static func _backend_status(which: MLUpscaler.Backend) -> String:
	var reason := MLUpscaler.unavailable_reason(which)
	return "available" if reason == "" else reason


## This is all a game needs, next to FSR 2 as the viewport's scaling mode.
func _add_upscaler() -> void:
	upscaler = MLUpscaler.new()
	upscaler.fsr_auto_exposure = not options.fixedexposure
	if options.dlss_preset != "":
		upscaler.dlss_preset = MLUpscaler.dlss_preset_from_name(options.dlss_preset)
	upscaler.transparency_mask.enabled = mask_enabled
	upscaler.attach(render_viewport)
	var compositor := Compositor.new()
	if options.shots:
		compositor.compositor_effects = [upscaler] if options.nomask else [upscaler.transparency_mask, upscaler]
	else:
		_mask_timer_begin = _UpscaleTimer.new("DemoMaskBegin", CompositorEffect.EFFECT_CALLBACK_TYPE_PRE_TRANSPARENT)
		_mask_timer_end = _UpscaleTimer.new("DemoMaskEnd", CompositorEffect.EFFECT_CALLBACK_TYPE_PRE_TRANSPARENT)
		_mask_timer_begin.enabled = mask_enabled
		_mask_timer_end.enabled = mask_enabled
		_upscale_timer_begin = _UpscaleTimer.new("DemoUpscaleBegin", CompositorEffect.EFFECT_CALLBACK_TYPE_POST_TRANSPARENT)
		_upscale_timer_end = _UpscaleTimer.new("DemoUpscaleEnd", CompositorEffect.EFFECT_CALLBACK_TYPE_POST_TRANSPARENT, true)
		compositor.compositor_effects = [
			_mask_timer_begin, upscaler.transparency_mask, _mask_timer_end,
			_upscale_timer_begin, upscaler, _upscale_timer_end,
		]
	camera.compositor = compositor


func _load_scene() -> void:
	if scene_root:
		remove_child(scene_root)
		scene_root.queue_free()
	movers.clear()
	moving_glass = null
	particles = null
	complex = null
	camera.transform = Transform3D.IDENTITY
	scene_root = Node3D.new()
	add_child(scene_root)
	if options.scene: # complex or storm: a scene of its own
		complex = load("res://demo/%s/%s_scene.gd" % [options.scene, options.scene]).new()
		scene_root.add_child(complex)
		complex.setup(glass_enabled)
	else:
		_build_scene()
	_apply_effects()
	_apply_scene_time(0.0 if options.shots else sim_time)
	if upscaler:
		upscaler.reset_history()


func _apply_effects() -> void:
	camera.attributes = complex.set_effects(effects) if complex else null


func _apply_scene_time(t: float) -> void:
	if complex:
		complex.set_time(t)
		camera.transform = complex.camera_transform(t)
	else:
		_move_simple_scene(t)


func _needs_fsr4_relaunch(mode: String) -> bool:
	if options.shots != "" or DisplayServer.get_name() == "headless" or not FSR4_FORCE_MODES.has(mode):
		return false
	var want: String = FSR4_FORCE_MODES[mode]
	if _initial_fsr4_force == want or (mode == "fsr4" and _initial_fsr4_force == "rdna2"):
		return false
	if options.relaunch == want:
		return false
	return true


func _relaunch(mode: String, driver: String, force_value: String) -> bool:
	var args: PackedStringArray = ["--rendering-driver", driver]
	if OS.has_feature("editor"): # an exported demo finds its files by itself
		args.append_array(["--path", ProjectSettings.globalize_path("res://")])
	var wmode := DisplayServer.window_get_mode()
	if wmode == DisplayServer.WINDOW_MODE_FULLSCREEN or wmode == DisplayServer.WINDOW_MODE_EXCLUSIVE_FULLSCREEN:
		args.append("--fullscreen")
	elif wmode == DisplayServer.WINDOW_MODE_MAXIMIZED:
		args.append("--maximized")
	else:
		var pos := DisplayServer.window_get_position()
		var sz := DisplayServer.window_get_size()
		args.append("--position")
		args.append("%d,%d" % [pos.x, pos.y])
		args.append("--resolution")
		args.append("%dx%d" % [sz.x, sz.y])
	args.append("--")
	args.append("--mode=" + mode)
	args.append("--scale=" + options.scale)
	args.append("--outscale=%.3f" % output_scale)
	args.append("--frame=%d" % sim_frame)
	args.append("--sharpness=%.2f" % (render_viewport.fsr_sharpness if render_viewport else 0.2))
	args.append("--vsync=%d" % (0 if DisplayServer.window_get_vsync_mode() == DisplayServer.VSYNC_DISABLED else 1))
	if force_value != "":
		args.append("--relaunch=" + force_value)
	args.append("--glass=" + ("1" if glass_enabled else "hidden"))
	args.append("--effects=" + (",".join(effects) if effects else "none"))
	if options.scene != "":
		args.append("--scene=" + options.scene)
	if not mask_enabled:
		args.append("--nomask")
	if (upscaler and not upscaler.fsr_auto_exposure) or (upscaler == null and options.fixedexposure != ""):
		args.append("--fixedexposure")
	if upscaler and upscaler.dlss_preset > 0:
		args.append("--dlss_preset=%d" % upscaler.dlss_preset)
	elif upscaler == null and options.dlss_preset != "":
		args.append("--dlss_preset=" + options.dlss_preset)
	if paused:
		args.append("--static")
	if force_value != "":
		OS.set_environment("ML_UPSCALER_FSR4_FORCE", force_value)
	var pid := OS.create_process(OS.get_executable_path(), args)
	if pid != -1:
		get_tree().quit()
		return true
	return false


func _relaunch_with_fsr4_force(mode: String) -> bool:
	return _relaunch(mode, RenderingServer.get_current_rendering_driver_name(), FSR4_FORCE_MODES[mode])


func set_driver(driver: String) -> void:
	driver = driver.to_lower()
	if driver == RenderingServer.get_current_rendering_driver_name().to_lower() or options.shots != "" \
			or DisplayServer.get_name() == "headless" or not (driver in ["vulkan", "d3d12", "metal"]):
		_sync_debug_ui()
		return
	_relaunch(options.mode, driver, _initial_fsr4_force)


func set_mode(mode: String) -> void:
	if _needs_fsr4_relaunch(mode) and _relaunch_with_fsr4_force(mode):
		return
	options.mode = mode
	_latency_samples.clear()
	upscaler.active = BACKENDS.has(mode)
	upscaler.backend = BACKENDS.get(mode, upscaler.backend)
	render_viewport.scaling_3d_mode = ENGINE_SCALING.get(mode, Viewport.SCALING_3D_MODE_FSR2)
	render_viewport.scaling_3d_scale = {"native": 1.0, "reference": 2.0}.get(mode, float(options.scale))
	render_viewport.msaa_3d = Viewport.MSAA_8X if mode == "reference" else Viewport.MSAA_DISABLED
	_sync_debug_ui()


func set_output_scale(value: float) -> void:
	output_scale = clampf(value, 0.25, 1.0)
	options.outscale = "%.3f" % output_scale
	_latency_samples.clear()
	_update_render_target_size()


func set_scale_value(value: float) -> void:
	options.scale = "%.3f" % clampf(value, 0.33, 1.0)
	_latency_samples.clear()
	if not (options.mode in ["native", "reference"]):
		render_viewport.scaling_3d_scale = float(options.scale)
	_sync_debug_ui()


func set_scene(scene_name: String) -> void:
	if options.scene == scene_name:
		return
	options.scene = scene_name
	_latency_samples.clear()
	_load_scene()
	_sync_debug_ui()


func set_glass(enabled: bool) -> void:
	if glass_enabled == enabled:
		return
	glass_enabled = enabled
	options.glass = "1" if enabled else "hidden"
	_load_scene()
	_sync_debug_ui()


func set_effect(effect: String, enabled: bool) -> void:
	if enabled and not (effect in effects):
		effects.append(effect)
	elif not enabled:
		effects.erase(effect)
	_latency_samples.clear()
	_apply_effects()
	_sync_debug_ui()


func set_paused(value: bool) -> void:
	paused = value
	_sync_debug_ui()


func step_frame(delta_frames := 1) -> void:
	paused = true
	sim_time = maxf(floorf(sim_time) + float(delta_frames), 0.0)
	sim_frame = int(sim_time)
	_apply_scene_time(sim_time)
	_sync_debug_ui()


func reset_frame() -> void:
	sim_time = 0.0
	sim_frame = 0
	_apply_scene_time(0.0)
	if complex and complex.has_method(&"restart_particles"):
		complex.restart_particles()
	elif particles:
		particles.restart()
	if upscaler:
		upscaler.reset_history()
	_sync_debug_ui()


func set_transparency_mask(enabled: bool) -> void:
	mask_enabled = enabled
	_latency_samples.clear()
	if upscaler:
		upscaler.transparency_mask.enabled = enabled
	if _mask_timer_begin:
		_mask_timer_begin.enabled = enabled
	if _mask_timer_end:
		_mask_timer_end.enabled = enabled
	_sync_debug_ui()


func set_fsr_auto_exposure(enabled: bool) -> void:
	if upscaler:
		upscaler.fsr_auto_exposure = enabled
	_sync_debug_ui()


func set_dlss_preset(preset: int) -> void:
	var clamped := maxi(preset, 0)
	options.dlss_preset = str(clamped) if clamped > 0 else ""
	_latency_samples.clear()
	if upscaler:
		upscaler.dlss_preset = clamped
	_sync_debug_ui()


func set_fsr_sharpness(value: float) -> void:
	render_viewport.fsr_sharpness = clampf(value, 0.0, 2.0)
	_sync_debug_ui()


func set_vsync(enabled: bool) -> void:
	DisplayServer.window_set_vsync_mode(DisplayServer.VSYNC_ENABLED if enabled else DisplayServer.VSYNC_DISABLED)
	_sync_debug_ui()


func _is_fullscreen() -> bool:
	var wmode := DisplayServer.window_get_mode()
	return wmode == DisplayServer.WINDOW_MODE_FULLSCREEN or wmode == DisplayServer.WINDOW_MODE_EXCLUSIVE_FULLSCREEN


func set_fullscreen(enabled: bool) -> void:
	DisplayServer.window_set_mode(DisplayServer.WINDOW_MODE_FULLSCREEN if enabled else DisplayServer.WINDOW_MODE_WINDOWED)
	_latency_samples.clear()
	_update_render_target_size()


func reset_history() -> void:
	if upscaler:
		upscaler.reset_history()


func _unhandled_key_input(event: InputEvent) -> void:
	if not event.is_pressed() or event.is_echo():
		return
	if event.ctrl_pressed or event.alt_pressed or event.meta_pressed:
		return
	var focus_owner := get_viewport().gui_get_focus_owner()
	if focus_owner is TextEdit or focus_owner is LineEdit:
		return
	if event.keycode >= KEY_1 and event.keycode <= KEY_9: # the numbers on the panel's buttons
		var listed := _listed_modes()
		if event.keycode - KEY_1 < listed.size():
			set_mode(listed[event.keycode - KEY_1])
	elif debug_ui:
		match event.keycode:
			KEY_H:
				debug_ui.toggle_panel()
			KEY_SPACE:
				set_paused(not paused)
			KEY_PERIOD:
				step_frame(1)
			KEY_F11:
				set_fullscreen(not _is_fullscreen())
			_:
				pass


func _process(delta: float) -> void:
	if options.shots and BACKENDS.has(options.mode) and not options.resize and not upscaler.is_running(get_viewport()) \
			and MLUpscaler.unavailable_reason(upscaler.backend) == "" and Time.get_ticks_msec() < 40000:
		return # compare an upscaler only once it runs
	frame += 1
	var last := int(options.frames)
	var t := 0.0
	if options.shots:
		# A test stands still except for its last 60 frames: time to load, then motion with a full history.
		t = 0.0 if options.static else float(maxi(frame - (last - 60), 0))
	else:
		if not paused:
			sim_time += minf(delta, 0.1) * 60.0
			sim_frame = int(sim_time)
		t = sim_time
	_apply_scene_time(t)
	if options.shots and frame == last - 59:
		if complex:
			complex.restart_particles()
		elif particles:
			particles.restart() # the same particles in every run
	var viewport := get_viewport()
	if not options.shots:
		_refresh_modes()
		var target_size := _render_target_size()
		var win_size := get_window().size
		var source_scale := render_viewport.scaling_3d_scale
		var source_size := Vector2i(maxi(roundi(target_size.x * source_scale), 1), maxi(roundi(target_size.y * source_scale), 1))
		var active_name := "MetalFX Spatial" if options.mode == "metalfx_spatial" else upscaler.current_name(render_viewport)
		var upscale_ms := -1.0
		if _upscale_timer_end:
			var raw_ms := -1.0
			if active_name == "FSR 2" or active_name.begins_with("MetalFX"): # the engine draws, after the addon's effect
				raw_ms = _upscale_timer_end.fsr2_ms
			elif upscaler.is_running(render_viewport):
				raw_ms = _upscale_timer_end.upscale_ms
			if raw_ms > 0.0: # 0 = the driver measures no GPU times, as on Metal
				_latency_samples.append(raw_ms)
				if _latency_samples.size() > LATENCY_WINDOW:
					_latency_samples.pop_front()
				var total := 0.0
				for sample: float in _latency_samples:
					total += sample
				upscale_ms = total / _latency_samples.size()
		debug_ui.update_stats(options.mode, active_name, source_size, target_size, win_size,
				output_scale, source_scale, Engine.get_frames_per_second(), upscale_ms,
				sim_frame)
		return
	if options.resize:
		_stress()
	if options.ab and frame > 60:
		# In turns of 30 frames, so that a clock speed that drifts hits both alike. Results come a few frames late.
		var with_mask := frame / 30 % 2
		upscaler.transparency_mask.enabled = with_mask == 1
		if frame % 30 >= 8:
			ab_times[with_mask].append(RenderingServer.viewport_get_measured_render_time_gpu(viewport.get_viewport_rid()))
	if frame > last - 60:
		gpu_times.append(RenderingServer.viewport_get_measured_render_time_gpu(viewport.get_viewport_rid()))
	if frame in [last - 20, last - 10] or (options.every and frame < last and frame >= last - int(options.every)):
		_shoot("_%d" % (last - frame))
	if frame == last:
		_finish()


func _move_simple_scene(t: float) -> void:
	camera.position = Vector3(0.02 * t, 1.6, 7.0) if options.shots else Vector3(sin(t * 0.01) * 2.0, 1.6, 7.0)
	for i in movers.size():
		movers[i].position.x = -4.0 + 3.0 * i + (0.06 * t if options.shots else sin(t * 0.03 + i) * 1.5)
		movers[i].rotation.y = 0.05 * t
	if moving_glass:
		moving_glass.position.x = -5.0 + (0.08 * t if options.shots else 4.0 + sin(t * 0.02) * 4.0)


## --resize: goes through what a player or a change of level may do.
func _stress() -> void:
	var viewport := get_viewport()
	match frame:
		80: get_window().size = Vector2i(1280, 720)
		140: viewport.scaling_3d_scale = 0.5
		200: viewport.scaling_3d_scale = 0.25 # too small for XeSS
		260: viewport.scaling_3d_scale = 0.77
		320: set_mode("fsr2")
		360: set_mode("fsr3")
		420: get_window().size = Vector2i(1920, 1080)
		500: set_mode("xess") # straight from one library to the other
		560: set_mode("fsr3")
		590: set_mode("fsr4") # on most cards it is refused, and FSR 3.1 takes over
		620: # the effect goes, the viewport stays
			camera.compositor = null
			upscaler = null
		700:
			_add_upscaler()
			set_mode(options.mode)
		740: set_mode("fsr3")
		790: upscaler.fsr_auto_exposure = false
	if frame % 60 == 59:
		print("frame %d: %s scale %.2f, %s" % [frame, get_window().size, viewport.scaling_3d_scale, upscaler.current_name(viewport) if upscaler else "engine"])


func _shoot(suffix := "") -> String:
	await RenderingServer.frame_post_draw
	var name := "%s%s%s%s%s%s" % [options.mode, "_" + options.scene if options.scene else "", "_glass" + options.glass.trim_prefix("1") if options.glass else "", "_effects" if effects else "", "_static" if options.static else "", suffix]
	get_viewport().get_texture().get_image().save_png("%s/%s.png" % [options.shots, name])
	return name


func _finish() -> void:
	var name := await _shoot()
	gpu_times.sort()
	var executed: int = ClassDB.class_call_static(&"MLUpscalerNative", &"executed") if ClassDB.class_exists(&"MLUpscalerNative") else 0
	print("RESULT %s: running=%s executed=%d gpu_median=%.2f ms" % [name, upscaler.is_running(get_viewport()), executed, gpu_times[gpu_times.size() / 2]])
	if options.ab:
		for times: Array in ab_times:
			times.sort()
		print("RESULT ab: without the mask %.2f ms, with it %.2f ms" % ab_times.map(func(times: Array) -> float: return times[times.size() / 2]))
	print(MLUpscaler.diagnostics())
	get_tree().quit()


func _build_scene() -> void:
	var sun := DirectionalLight3D.new()
	sun.rotation_degrees = Vector3(-50, 30, 0)
	sun.shadow_enabled = true
	scene_root.add_child(sun)
	var environment := Environment.new()
	environment.background_mode = Environment.BG_SKY
	environment.sky = Sky.new()
	environment.sky.sky_material = ProceduralSkyMaterial.new()
	environment.tonemap_mode = Environment.TONE_MAPPER_FILMIC
	var world := WorldEnvironment.new()
	world.environment = environment
	scene_root.add_child(world)

	_box(Vector3(60, 0.1, 60), Vector3(0, -0.05, -20), _checker(Color(0.75, 0.75, 0.7), Color(0.25, 0.28, 0.3), 60.0))
	for i in 24: # thin fence posts and wires: what upscalers find hard
		_box(Vector3(0.03, 1.6, 0.03), Vector3(-6.0 + 0.5 * i, 0.8, 0.5), _plain(Color(0.9, 0.9, 0.85)))
	for i in 4:
		_box(Vector3(12, 0.012, 0.012), Vector3(0, 0.4 + 0.35 * i, 0.5), _plain(Color(0.1, 0.1, 0.1)))
	for i in 5:
		_box(Vector3(1.5, 2.0 + i % 3, 1.5), Vector3(-6.0 + 3.0 * i, 1.0 + (i % 3) * 0.5, -5.0), _checker(Color(0.8, 0.35, 0.2), Color(0.95, 0.85, 0.7), 8.0))
	for i in 3:
		var mover := MeshInstance3D.new()
		mover.mesh = TorusMesh.new()
		mover.mesh.inner_radius = 0.35
		mover.mesh.outer_radius = 0.6
		mover.position = Vector3(-4.0 + 3.0 * i, 1.2, 2.0)
		mover.rotation_degrees.x = 70
		mover.material_override = _plain([Color.CRIMSON, Color.GOLD, Color.ROYAL_BLUE][i], 0.3)
		scene_root.add_child(mover)
		movers.append(mover)
	if glass_enabled:
		_build_glass()


## What a temporal upscaler has no motion vectors for.
func _build_glass() -> void:
	_box(Vector3(2.2, 1.8, 0.02), Vector3(3.2, 1.6, 1.2), _glass(Color(0.3, 0.6, 0.9, 0.35)))
	moving_glass = _box(Vector3(1.2, 1.4, 0.02), Vector3(-5.0, 1.9, 2.6), _glass(Color(0.2, 0.9, 0.4, 0.45)))
	particles = GPUParticles3D.new()
	particles.amount = 120
	particles.lifetime = 1.0
	particles.use_fixed_seed = true
	particles.seed = 1
	particles.fixed_fps = 60
	particles.interpolate = false
	particles.position = Vector3(-1.5, 0.3, 1.5)
	var process := ParticleProcessMaterial.new()
	process.direction = Vector3(0.4, 1, 0)
	process.spread = 25.0
	process.initial_velocity_min = 3.0
	process.initial_velocity_max = 5.0
	particles.process_material = process
	var quad := QuadMesh.new()
	quad.size = Vector2(0.12, 0.12)
	var spark := _glass(Color(1.0, 0.6, 0.1, 0.8))
	spark.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	spark.billboard_mode = BaseMaterial3D.BILLBOARD_PARTICLES
	quad.material = spark
	particles.draw_pass_1 = quad
	particles.visibility_aabb = AABB(Vector3(-8, -8, -8), Vector3(16, 16, 16))
	scene_root.add_child(particles)


func _box(size: Vector3, where: Vector3, material: Material) -> MeshInstance3D:
	var box := MeshInstance3D.new()
	box.mesh = BoxMesh.new()
	box.mesh.size = size
	box.position = where
	box.material_override = material
	scene_root.add_child(box)
	return box


func _plain(color: Color, roughness := 0.8) -> StandardMaterial3D:
	var m := StandardMaterial3D.new()
	m.albedo_color = color
	m.roughness = roughness
	return m


func _glass(color: Color) -> StandardMaterial3D:
	var m := _plain(color, 0.1)
	m.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	return m


func _checker(a: Color, b: Color, repeat: float) -> StandardMaterial3D:
	var image := Image.create_empty(256, 256, false, Image.FORMAT_RGB8)
	for y in 256:
		for x in 256:
			image.set_pixel(x, y, a if (x / 32 + y / 32) % 2 == 0 else b)
	image.generate_mipmaps()
	var m := _plain(Color.WHITE)
	m.albedo_texture = ImageTexture.create_from_image(image)
	m.uv1_scale = Vector3(repeat / 4.0, repeat / 4.0, 1.0)
	m.texture_filter = BaseMaterial3D.TEXTURE_FILTER_LINEAR_WITH_MIPMAPS_ANISOTROPIC
	return m
