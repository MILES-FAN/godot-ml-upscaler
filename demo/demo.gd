extends Node3D
## Shows the upscaler and measures it. Keys: 1 XeSS, 2 FSR 3.1, 3 FSR 4, 4 the engine's FSR 2, 5 bilinear, 6 native.
## Modes: xess, fsr3, fsr4, fsr2, bilinear, native, reference.
## For tests:  godot --path . --fixed-fps 60 -- --mode=xess --scale=0.667 --shots=<folder> [--static] [--frames=300]
## --fixedexposure turns off FSR's own exposure.
## --nomask leaves out the mask for transparent things, --ab turns it on and off within the run and compares the GPU time.
## --scene=complex shows a rainy street corner full of glass, leaves, wires and particles in place of the simple scene,
## --scene=storm a ship in a thunderstorm. --every=30 saves a picture of each of the last 30 frames.
## --glass adds glass and particles, --glass=hidden the same scene without them (to find the pixels they cover).
## Everything that moves depends on the frame number alone, so pictures of two runs can be compared.

const BACKENDS := {"xess": MLUpscaler.Backend.XESS, "fsr3": MLUpscaler.Backend.FSR3, "fsr4": MLUpscaler.Backend.FSR4}

var upscaler: MLUpscaler
var camera := Camera3D.new()
var movers: Array[Node3D] = []
var moving_glass: Node3D
var particles: GPUParticles3D
var complex: Node3D
var label: Label
var options := {"mode": "xess", "scale": "0.667", "frames": "300", "shots": "", "static": "", "resize": "", "glass": "", "nomask": "", "ab": "", "scene": "", "every": "", "fixedexposure": ""}
var frame := 0
var gpu_times: Array[float] = []
var ab_times: Array = [[], []] # GPU time without and with the mask


func _ready() -> void:
	for arg in OS.get_cmdline_user_args():
		var parts := arg.trim_prefix("--").split("=", true, 1)
		options[parts[0]] = parts[1] if parts.size() > 1 else "1"
	DisplayServer.window_set_vsync_mode(DisplayServer.VSYNC_DISABLED if options.shots else DisplayServer.VSYNC_ENABLED)
	if options.scene: # complex or storm: a scene of its own
		add_child(camera)
		complex = load("res://demo/%s/%s_scene.gd" % [options.scene, options.scene]).new()
		add_child(complex)
		complex.setup(options.glass != "hidden")
	else:
		_build_scene()
	var viewport := get_viewport()

	_add_upscaler()
	_set_mode(options.mode)
	RenderingServer.viewport_set_measure_render_time(viewport.get_viewport_rid(), true)
	if options.shots:
		var reason := MLUpscaler.unavailable_reason(upscaler.backend)
		print("MLUpscaler: ", "available" if reason == "" else reason)
	else:
		label = Label.new()
		add_child(label)


## This is all a game needs, next to FSR 2 as the viewport's scaling mode.
func _add_upscaler() -> void:
	upscaler = MLUpscaler.new()
	upscaler.fsr_auto_exposure = not options.fixedexposure
	upscaler.attach(get_viewport())
	var compositor := Compositor.new()
	compositor.compositor_effects = [upscaler] if options.nomask else [upscaler.transparency_mask, upscaler]
	camera.compositor = compositor


func _set_mode(mode: String) -> void:
	options.mode = mode
	var viewport := get_viewport()
	upscaler.active = BACKENDS.has(mode)
	upscaler.backend = BACKENDS.get(mode, upscaler.backend)
	viewport.scaling_3d_mode = Viewport.SCALING_3D_MODE_BILINEAR if mode in ["bilinear", "native", "reference"] else Viewport.SCALING_3D_MODE_FSR2
	viewport.scaling_3d_scale = {"native": 1.0, "reference": 2.0}.get(mode, float(options.scale))
	viewport.msaa_3d = Viewport.MSAA_8X if mode == "reference" else Viewport.MSAA_DISABLED


func _unhandled_key_input(event: InputEvent) -> void:
	var modes := {KEY_1: "xess", KEY_2: "fsr3", KEY_3: "fsr4", KEY_4: "fsr2", KEY_5: "bilinear", KEY_6: "native"}
	if event.is_pressed() and modes.has(event.keycode):
		_set_mode(modes[event.keycode])


func _process(_delta: float) -> void:
	if options.shots and BACKENDS.has(options.mode) and not options.resize and not upscaler.is_running(get_viewport()) \
			and MLUpscaler.unavailable_reason(upscaler.backend) == "" and Time.get_ticks_msec() < 40000:
		return # compare an upscaler only once it runs
	frame += 1
	var last := int(options.frames)
	# A test stands still except for its last 60 frames: time to load, then motion with a full history.
	var t := frame if not options.shots else maxi(frame - (last - 60), 0)
	if options.static:
		t = 0
	if complex:
		complex.set_time(t)
		camera.transform = complex.camera_transform(t)
		if options.shots and frame == last - 59:
			complex.restart_particles()
	else:
		_move_simple_scene(t)
		if particles and options.shots and frame == last - 59:
			particles.restart() # the same particles in every run
	var viewport := get_viewport()
	if not options.shots:
		label.text = "%s (%s)  %d fps  GPU %.1f ms" % [options.mode, upscaler.current_name(viewport), Engine.get_frames_per_second(),
				RenderingServer.viewport_get_measured_render_time_gpu(viewport.get_viewport_rid())]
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


func _move_simple_scene(t: int) -> void:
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
		320: _set_mode("fsr2")
		360: _set_mode("fsr3")
		420: get_window().size = Vector2i(1920, 1080)
		500: _set_mode("xess") # straight from one library to the other
		560: _set_mode("fsr3")
		590: _set_mode("fsr4") # on most cards it is refused, and FSR 3.1 takes over
		620: # the effect goes, the viewport stays
			camera.compositor = null
			upscaler = null
		700:
			_add_upscaler()
			_set_mode(options.mode)
		740: _set_mode("fsr3")
		790: upscaler.fsr_auto_exposure = false
	if frame % 60 == 59:
		print("frame %d: %s scale %.2f, %s" % [frame, get_window().size, viewport.scaling_3d_scale, upscaler.current_name(viewport) if upscaler else "engine"])


func _shoot(suffix := "") -> String:
	await RenderingServer.frame_post_draw
	var name := "%s%s%s%s%s" % [options.mode, "_" + options.scene if options.scene else "", "_glass" + options.glass.trim_prefix("1") if options.glass else "", "_static" if options.static else "", suffix]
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
	add_child(camera)
	camera.current = true
	var sun := DirectionalLight3D.new()
	sun.rotation_degrees = Vector3(-50, 30, 0)
	sun.shadow_enabled = true
	add_child(sun)
	var environment := Environment.new()
	environment.background_mode = Environment.BG_SKY
	environment.sky = Sky.new()
	environment.sky.sky_material = ProceduralSkyMaterial.new()
	environment.tonemap_mode = Environment.TONE_MAPPER_FILMIC
	var world := WorldEnvironment.new()
	world.environment = environment
	add_child(world)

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
		add_child(mover)
		movers.append(mover)
	if options.glass != "hidden" and (options.glass or not options.shots):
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
	add_child(particles)


func _box(size: Vector3, where: Vector3, material: Material) -> MeshInstance3D:
	var box := MeshInstance3D.new()
	box.mesh = BoxMesh.new()
	box.mesh.size = size
	box.position = where
	box.material_override = material
	add_child(box)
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
