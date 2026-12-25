extends Node3D
## A ship in a night storm off a rocky shore, made to break temporal upscalers: lightning, rain, spray, fog, clouds, a shaking camera.
## Everything is made in code. All motion is a function of the frame number given to set_time(), nothing is simulated.
## The ship lies at the origin, its bow points to -z, the shore is ahead to the right. Sea level is y = 0, the deck is y = 0 of the ship.
## The sea is displaced in a shader by the uniform t, so Godot has no motion vectors for its waves. That is part of the test.

const LAYER_STATIC := 1
const LAYER_TRANSPARENT := 2
const LAYER_MOVING := 4

const TO_SHORE := Vector3(0.5, 0, -0.8660254)
const ALONG := Vector3(0.8660254, 0, 0.5)
const SHORE := 36.0 # distance from the ship to the shoreline
const SWELL_FRAMES := 240.0
## Direction x and z, length, height. The first one is the swell that breaks on the shore.
const WAVES: Array[Vector4] = [Vector4(0.5, -0.8660254, 25.0, 1.15), Vector4(0.94, -0.34, 13.0, 0.5), Vector4(-0.2, -0.98, 8.3, 0.27),
	Vector4(0.77, 0.64, 5.1, 0.12), Vector4(0.1, -0.995, 3.1, 0.065), Vector4(0.98, -0.2, 1.9, 0.035)]
const SWELL_EARLY := 36.0 # frames; sets when the swell hits the rocks

## Frame of the first light, where the bolt comes down, strength.
const STRIKES: Array[Array] = [[41, Vector3(-46, 0, -122), 1.0], [148, Vector3(74, 0, -96), 0.85], [207, Vector3(-120, 0, -90), 0.6],
	[263, Vector3(28.1, 21.5, -29.0), 1.0], [391, Vector3(12, 0, -150), 0.75], [428, Vector3(-46, 0, -100), 0.95], [545, Vector3(40, 0, -140), 1.0]]
## Brightness from that frame on, then it fades by a constant factor.
const FLASH: Array[float] = [0.55, 1.0, 0.8, 0.4, 0.15, 0.1, 0.7, 0.95, 0.62, 0.42, 0.26, 0.36, 0.24]

const NIGHT := Color(0.075, 0.10, 0.135) # light of the air, for ambient light and unshaded things
const FLASH_AIR := Color(0.40, 0.46, 0.60)
const HOUSE := AABB(Vector3(-2.6, 0, -2.2), Vector3(2.0, 2.35, 4.0)) # wheelhouse, in the ship

## What [method set_effects] knows. Volumetric fog is always there.
const EFFECTS: Array[String] = ["glow", "dof", "ssr", "ssil", "exposure"]

var rng := RandomNumberGenerator.new()
var noise: Image # 256 x 256, seamless
var generator := FastNoiseLite.new()
var volume_noise: ImageTexture3D
var batches: Dictionary = {} # Material -> SurfaceTool, everything added since the last _flush()
var mats: Dictionary = {}
var cube := BoxMesh.new()
var tube := CylinderMesh.new()
var ball := SphereMesh.new()
var pellet := SphereMesh.new() # for small balls
var column := CylinderMesh.new() # for thick rods

var ship := Node3D.new()
var boom := Node3D.new()
var barrel := Node3D.new()
var steering := Node3D.new()
var hook := Node3D.new()
var lighthouse_lamp := Node3D.new()
var buoy := Node3D.new()
var lanterns: Array[Node3D] = []
var flag_parts: Array[Node3D] = []
var bolts: Array[Node3D] = []
var bolt_material := StandardMaterial3D.new()
var fog_volumes: Array[FogVolume] = []
var environment := Environment.new()
var flash_light := DirectionalLight3D.new()
var sky := ShaderMaterial.new()
var time_materials: Array[ShaderMaterial] = [] # they get the uniforms t, air and ship_inverse


func setup(with_transparents: bool) -> void:
	rng.seed = 7
	for mesh: CylinderMesh in [tube, column]:
		mesh.top_radius = 1.0
		mesh.bottom_radius = 1.0
		mesh.height = 1.0
		mesh.radial_segments = 8 if mesh == tube else 40
		mesh.rings = 0
	for mesh: SphereMesh in [ball, pellet]:
		mesh.radius = 1.0
		mesh.height = 2.0
		mesh.radial_segments = 32 if mesh == ball else 10
		mesh.rings = 16 if mesh == ball else 5
	_make_materials()
	_build_light()
	_build_fog()
	_build_shore()
	_flush(self, LAYER_STATIC)
	_build_ship()
	_build_wheelhouse()
	_build_rigging()
	_flush(ship, LAYER_MOVING)
	_build_movers()
	_build_bolts(with_transparents)
	_build_sea(with_transparents)
	if with_transparents:
		_build_transparents()
	set_time(0)


func set_time(t: float) -> void:
	var at := _ship_transform(t)
	ship.transform = at
	var roll := at.basis.get_euler().z
	var pitch := at.basis.get_euler().x
	for i in lanterns.size(): # they hang down while the ship rolls, and swing a little too far
		lanterns[i].rotation = Vector3(-pitch * 1.5 + 0.13 * sin(t * 0.061 + i * 1.3), 0.0, -roll * 1.6 + 0.2 * sin(t * 0.053 + i * 2.1))
	hook.rotation = Vector3(-pitch + 0.16 * sin(t * 0.047), 0.0, -roll + 0.24 * sin(t * 0.043 + 0.6))
	boom.rotation.y = -0.3 + 0.1 * sin(t * 0.026) + 0.02 * sin(t * 0.11)
	var rolled := 0.55 * sin(t * 0.026 + 0.4)
	barrel.position = Vector3(1.35 + rolled, 0.3, -5.6)
	barrel.rotation = Vector3(0, 0, -rolled / 0.3)
	steering.rotation.z = 0.7 * sin(t * 0.031)
	for i in flag_parts.size():
		flag_parts[i].rotation.y = (0.18 + 0.05 * i) * sin(t * 0.33 - i * 0.9)
	lighthouse_lamp.rotation.y = 0.0165 * t + 0.35
	buoy.position = Vector3(8.5, _sea_height(Vector2(8.5, -15.0), t), -15.0)
	buoy.rotation = Vector3(0.2 * sin(t * 0.045), 0.0, 0.25 * sin(t * 0.037 + 1.0))

	var flash := lightning(t)
	var strike := 0
	for i in STRIKES.size():
		var own := _flash(t - float(STRIKES[i][0])) * float(STRIKES[i][2])
		bolts[i].visible = own > 0.07
		if own > 0.0:
			strike = i
	var foot: Vector3 = STRIKES[strike][1]
	bolt_material.albedo_color = Color(9.0, 10.0, 13.0) * flash
	flash_light.light_energy = 2.4 * flash
	flash_light.look_at_from_position(foot + Vector3(0, 95, 0), Vector3.ZERO)
	var air := NIGHT + FLASH_AIR * flash
	environment.ambient_light_color = Color(air.r, air.g, air.b)
	environment.fog_light_color = Color(air.r, air.g, air.b)
	sky.set_shader_parameter(&"t", float(t))
	sky.set_shader_parameter(&"flash", flash)
	sky.set_shader_parameter(&"strike", foot * 2.2 + Vector3(0, 230, 0))
	for i in fog_volumes.size():
		var start: Vector3 = fog_volumes[i].get_meta(&"start")
		fog_volumes[i].position = start + Vector3(5.0 * sin(t * 0.007 + i), 0.0, 3.0 * sin(t * 0.009 + 2.0 * i))
		fog_volumes[i].material.density = fog_volumes[i].get_meta(&"density") * (1.0 + 0.8 * sin(t * 0.045 + i * 2.2))
	var inverse := Projection(at.affine_inverse())
	for m in time_materials:
		m.set_shader_parameter(&"t", float(t))
		m.set_shader_parameter(&"air", Vector3(air.r, air.g, air.b))
		m.set_shader_parameter(&"flash", flash)
		m.set_shader_parameter(&"ship_inverse", inverse)


## Turns on these effects of the engine and no others, and returns what the camera needs for them. Without them the picture is
## easier to compare: glow, for one, spreads the light of the transparent things over opaque pixels, and with auto exposure
## the brightness no longer follows t alone.
func set_effects(on: Array[String]) -> CameraAttributes:
	environment.glow_enabled = "glow" in on
	environment.glow_intensity = 0.8
	environment.glow_hdr_threshold = 1.0
	environment.ssr_enabled = "ssr" in on # the wet deck; the sea is transparent and gets none
	environment.ssr_max_steps = 96
	environment.ssr_depth_tolerance = 0.3
	mats.deck.roughness = 0.4 if "ssr" in on else 1.0 # wetter, so that there is more to see in it
	mats.deck.metallic_specular = 0.9 if "ssr" in on else 0.5
	environment.ssil_enabled = "ssil" in on
	environment.ssil_radius = 5.0
	environment.ssil_intensity = 3.0
	if not ("dof" in on or "exposure" in on):
		return null
	var attributes := CameraAttributesPractical.new()
	attributes.dof_blur_near_enabled = "dof" in on # the ship is sharp, the shore is not
	attributes.dof_blur_near_distance = 2.5
	attributes.dof_blur_near_transition = 1.5
	attributes.dof_blur_far_enabled = "dof" in on
	attributes.dof_blur_far_distance = 18.0
	attributes.dof_blur_far_transition = 25.0
	attributes.dof_blur_amount = 0.07
	attributes.auto_exposure_enabled = "exposure" in on # the lightning dazzles, then the night is darker for a moment
	attributes.auto_exposure_scale = 0.16 # the usual brightness here, so that the night stays as it is
	attributes.auto_exposure_min_sensitivity = 64.0
	attributes.auto_exposure_max_sensitivity = 800.0
	attributes.auto_exposure_speed = 2.0
	return attributes


## Brightness 0..1 of the lightning at frame t.
func lightning(t: float) -> float:
	var sum := 0.0
	for strike in STRIKES:
		sum = maxf(sum, _flash(t - float(strike[0])) * float(strike[2]))
	return sum


func _flash(age: float) -> float:
	if age < 0.0:
		return 0.0
	var i := int(age)
	if i < FLASH.size() - 1:
		return lerpf(FLASH[i], FLASH[i + 1], age - i)
	if i < FLASH.size():
		return lerpf(FLASH[-1], FLASH[-1] * 0.74, age - i)
	var rest := FLASH[-1] * pow(0.74, age - FLASH.size() + 1.0)
	return rest if rest > 0.004 else 0.0


const CAMERA_SHAKE := 0.25 # keeps handheld and thunder shake gentle

## The camera stands on the deck, so it has the ship's motion and that of the hands on top.
func camera_transform(t: float) -> Transform3D:
	var s := smoothstep(0.0, 12.0, t) * CAMERA_SHAKE
	var yaw := 0.05 * sin(t * 0.067 + 0.3) + 0.034 * sin(t * 0.171 + 1.1) + 0.007 * sin(t * 0.43)
	var pitch := 0.03 * sin(t * 0.083 + 0.9) + 0.024 * sin(t * 0.213) + 0.006 * sin(t * 0.47 + 2.0)
	var roll := 0.03 * sin(t * 0.059 + 2.0) + 0.01 * sin(t * 0.19)
	for strike in STRIKES: # the thunder shakes too
		var age := t - float(strike[0])
		if age > 0.0 and age < 90.0:
			var kick: float = float(strike[2]) * age / 7.0 * exp(1.0 - age / 7.0)
			pitch += 0.021 * kick * sin(age * 0.52)
			yaw += 0.013 * kick * sin(age * 0.41)
	var sway := Vector3(0.05 * sin(t * 0.049), 0.035 * sin(t * 0.12) + 0.01 * sin(t * 0.37), 0.05 * sin(t * 0.061 + 1.0))
	var ship_at := _ship_transform(t)
	var hand_basis := Basis.from_euler(Vector3(0.02 + pitch * s, -0.27 + yaw * s, roll * s))
	var stabilized_basis := Basis.IDENTITY.slerp(ship_at.basis.orthonormalized(), 0.35) * hand_basis
	var cam_pos := ship_at * (Vector3(0.95, 1.78, 5.6) + sway * s)
	return Transform3D(stabilized_basis, cam_pos)


## Nothing is simulated: rain, splashes and spray are computed from t in shaders.
func restart_particles() -> void:
	pass


# --- The sea and the ship on it ---------------------------------------------------------------------------------------

func _wave_speed(i: int) -> float: # angle per frame
	return TAU / SWELL_FRAMES if i == 0 else sqrt(9.81 * TAU / WAVES[i].z) / 60.0


## The same waves as in the shader, for the open sea and without the sideways motion.
func _sea_height(p: Vector2, t: float) -> float:
	var y := 0.0
	for i in WAVES.size():
		var w := WAVES[i]
		y += w.w * cos(TAU / w.z * (w.x * p.x + w.y * p.y) - _wave_speed(i) * (t + SWELL_EARLY))
	return y


func _ship_transform(t: float) -> Transform3D:
	var bow := _sea_height(Vector2(0, -8), t)
	var stern := _sea_height(Vector2(0, 5), t)
	var port := _sea_height(Vector2(-2.5, -2), t)
	var starboard := _sea_height(Vector2(2.5, -2), t)
	var pitch := 0.40 * atan2(bow - stern, 13.0)
	var roll := 0.28 * atan2(starboard - port, 5.0) + 0.025 * sin(t * 0.023)
	var y := 1.85 + 0.10 * (bow + stern + port + starboard)
	return Transform3D(Basis.from_euler(Vector3(pitch, 0.02 * sin(t * 0.013), roll)), Vector3(0.12 * sin(t * 0.017), y, 0))


func _half_width(z: float) -> float:
	return 2.9 if z > -3.0 else 2.9 * sqrt(maxf(1.0 - pow((-z - 3.0) / 9.5, 1.8), 0.0))


## A place on the shore: metres along the shoreline, metres inland, height.
func _shore(u: float, s: float, y := 0.0) -> Vector3:
	return ALONG * u + TO_SHORE * (s + SHORE) + Vector3(0, y, 0)


# --- Geometry helpers -------------------------------------------------------------------------------------------------

func _add(mesh: Mesh, material: Material, xform: Transform3D) -> void:
	if not batches.has(material):
		batches[material] = SurfaceTool.new()
	batches[material].append_from(mesh, 0, xform)


## Turns what was added into one mesh per material below the given node.
func _flush(parent: Node3D, layer: int) -> void:
	for material: Material in batches:
		var instance := MeshInstance3D.new()
		instance.mesh = batches[material].commit()
		instance.material_override = material
		instance.layers = layer
		parent.add_child(instance)
	batches.clear()


func _box(material: Material, at: Vector3, size: Vector3, angles := Vector3.ZERO) -> void:
	_add(cube, material, Transform3D(Basis.from_euler(angles) * Basis.from_scale(size), at))


## Box from its lowest to its highest corner.
func _span(material: Material, a: Vector3, b: Vector3) -> void:
	_box(material, (a + b) * 0.5, b - a)


## Board from a to b.
func _beam(material: Material, a: Vector3, b: Vector3, width: float, height: float) -> void:
	var basis := Basis.looking_at(b - a)
	_add(cube, material, Transform3D(basis * Basis.from_scale(Vector3(width, height, (b - a).length())), (a + b) * 0.5))


func _rod(material: Material, a: Vector3, b: Vector3, radius: float) -> void:
	var y := (b - a).normalized()
	var x := y.cross(Vector3.FORWARD if absf(y.z) < 0.9 else Vector3.RIGHT).normalized()
	_add(column if radius > 0.2 else tube, material, Transform3D(Basis(x * radius, b - a, x.cross(y) * radius), (a + b) * 0.5))


func _ball(material: Material, at: Vector3, radius: float) -> void:
	_add(ball if radius > 0.05 else pellet, material, Transform3D(Basis.from_scale(Vector3.ONE * radius), at))


func _ring(material: Material, at: Vector3, radius: float, thickness: float, angles := Vector3(PI / 2, 0, 0)) -> void:
	var torus := TorusMesh.new()
	torus.inner_radius = radius - thickness
	torus.outer_radius = radius + thickness
	torus.rings = 32
	torus.ring_segments = 8
	_add(torus, material, Transform3D(Basis.from_euler(angles), at))


## A rope that sags between two points.
func _cable(material: Material, a: Vector3, b: Vector3, sag: float, radius := 0.012, parts := 12) -> void:
	var last := a
	for i in range(1, parts + 1):
		var f := float(i) / parts
		var p := a.lerp(b, f) - Vector3(0, sag * 4.0 * f * (1.0 - f), 0)
		_rod(material, last, p, radius)
		last = p


## A solid of revolution around y, the profile is (radius, height) from bottom to top.
func _lathe(profile: PackedVector2Array, segments := 28) -> ArrayMesh:
	var st := SurfaceTool.new()
	st.begin(Mesh.PRIMITIVE_TRIANGLES)
	for i in profile.size() - 1:
		for s in segments:
			for corner: Vector2i in [Vector2i(0, 0), Vector2i(1, 1), Vector2i(1, 0), Vector2i(0, 0), Vector2i(0, 1), Vector2i(1, 1)]:
				var p := profile[i + corner.x]
				var angle := TAU * ((s + corner.y) % segments) / segments
				st.set_smooth_group(0)
				st.set_uv(Vector2(float(s + corner.y) / segments, p.y))
				st.add_vertex(Vector3(p.x * cos(angle), p.y, p.x * sin(angle)))
	st.generate_normals()
	st.generate_tangents()
	st.index() # append_from() loses vertices without an index as soon as others have one
	return st.commit()


## A grid of points as triangles that face up, point(i, j) with i to the right and j away from the viewer.
func _surface(count: Vector2i, point: Callable, smooth: bool) -> ArrayMesh:
	var points := PackedVector3Array()
	for j in count.y + 1:
		for i in count.x + 1:
			points.append(point.call(i, j))
	var st := SurfaceTool.new()
	st.begin(Mesh.PRIMITIVE_TRIANGLES)
	st.set_smooth_group(0 if smooth else -1)
	var row := count.x + 1
	for j in count.y:
		for i in count.x:
			var a := j * row + i
			for k: int in [a, a + row, a + 1, a + 1, a + row, a + row + 1]:
				st.set_uv(Vector2(points[k].x, points[k].z))
				st.add_vertex(points[k])
	st.generate_normals()
	st.generate_tangents()
	st.index()
	return st.commit()


## Many squares in one mesh for a shader that places them: random VERTEX in 0..1, UV the corner -1..1, UV2 and CUSTOM0 random.
func _swarm(count: int) -> ArrayMesh:
	var places := PackedVector3Array()
	var corners := PackedVector2Array()
	var pairs := PackedVector2Array()
	var custom := PackedFloat32Array()
	var order := PackedInt32Array()
	for i in count:
		var place := Vector3(rng.randf(), rng.randf(), rng.randf())
		var pair := Vector2(rng.randf(), rng.randf())
		var four := PackedFloat32Array([rng.randf(), rng.randf(), rng.randf(), rng.randf()])
		for corner: Vector2 in [Vector2(-1, -1), Vector2(1, -1), Vector2(1, 1), Vector2(-1, 1)]:
			places.append(place)
			corners.append(corner)
			pairs.append(pair)
			custom.append_array(four)
		order.append_array(PackedInt32Array([4 * i, 4 * i + 1, 4 * i + 2, 4 * i, 4 * i + 2, 4 * i + 3]))
	var arrays := []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = places
	arrays[Mesh.ARRAY_TEX_UV] = corners
	arrays[Mesh.ARRAY_TEX_UV2] = pairs
	arrays[Mesh.ARRAY_CUSTOM0] = custom
	arrays[Mesh.ARRAY_INDEX] = order
	var mesh := ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays, [], {}, Mesh.ARRAY_CUSTOM_RGBA_FLOAT << Mesh.ARRAY_FORMAT_CUSTOM0_SHIFT)
	return mesh


# --- Textures and materials -------------------------------------------------------------------------------------------

func _plain(color: Color, roughness := 0.7, metallic := 0.0) -> StandardMaterial3D:
	var m := StandardMaterial3D.new()
	m.albedo_color = color
	m.roughness = roughness
	m.metallic = metallic
	return m


func _glow(color: Color, energy: float) -> StandardMaterial3D:
	var m := _plain(color * 0.3, 0.4)
	m.emission_enabled = true
	m.emission = color
	m.emission_energy_multiplier = energy
	return m


func _texture(image: Image) -> ImageTexture:
	image.generate_mipmaps()
	return ImageTexture.create_from_image(image)


## Boards that run along v, wet: smooth where the noise is low. Mapped in the space of the mesh, so that they move with the ship.
func _boards(color: Color, across: int, meters: Vector2, rough: Vector2) -> StandardMaterial3D:
	const N := 256
	var pixels := PackedByteArray()
	var bumps := PackedByteArray()
	var gloss := PackedByteArray()
	pixels.resize(N * N * 3)
	bumps.resize(N * N)
	gloss.resize(N * N)
	var n := noise.get_data()
	var width := N / across
	for y in N:
		for x in N:
			var board := x / width
			var end := posmod(y + board * 97, N) # each board has its joint elsewhere
			var gap := x % width < 2 or end < 2
			var grain := n[(y / 8 * N + posmod(x * 5 + board * 40, N))] / 255.0
			var stain := n[y * N + x] / 255.0
			var c := color * (0.8 + 0.4 * fposmod(sin(board * 12.9) * 43.7, 1.0)) * (0.7 + 0.5 * grain) * (0.75 + 0.4 * stain)
			if gap:
				c = color * 0.18
			var i := y * N + x
			pixels[3 * i] = int(clampf(c.r, 0, 1) * 255)
			pixels[3 * i + 1] = int(clampf(c.g, 0, 1) * 255)
			pixels[3 * i + 2] = int(clampf(c.b, 0, 1) * 255)
			bumps[i] = 60 if gap else int(170 + 50 * grain)
			gloss[i] = int(255 * lerpf(rough.x, rough.y, smoothstep(0.35, 0.65, stain)))
	var normal := Image.create_from_data(N, N, false, Image.FORMAT_L8, bumps)
	normal.convert(Image.FORMAT_RGBA8)
	normal.bump_map_to_normal_map(3.0)
	var m := _plain(Color.WHITE, 1.0)
	m.albedo_texture = _texture(Image.create_from_data(N, N, false, Image.FORMAT_RGB8, pixels))
	m.roughness_texture = _texture(Image.create_from_data(N, N, false, Image.FORMAT_L8, gloss))
	m.normal_enabled = true
	m.normal_texture = _texture(normal)
	m.uv1_triplanar = true
	m.uv1_triplanar_sharpness = 8.0
	m.uv1_scale = Vector3(1.0 / meters.x, 1.0 / meters.y, 1.0 / meters.y)
	m.texture_filter = BaseMaterial3D.TEXTURE_FILTER_LINEAR_WITH_MIPMAPS_ANISOTROPIC
	return m


func _make_materials() -> void:
	generator.seed = 3
	generator.frequency = 0.03
	generator.fractal_octaves = 5
	noise = generator.get_seamless_image(256, 256)
	noise.convert(Image.FORMAT_L8)
	var bytes := PackedByteArray()
	generator.frequency = 0.06
	generator.fractal_octaves = 3
	for slice in generator.get_seamless_image_3d(48, 48, 48):
		slice.convert(Image.FORMAT_L8)
		bytes.append_array(slice.get_data())
	var slices: Array[Image] = []
	for i in 48:
		slices.append(Image.create_from_data(48, 48, false, Image.FORMAT_L8, bytes.slice(i * 2304, (i + 1) * 2304)))
	volume_noise = ImageTexture3D.new()
	volume_noise.create(Image.FORMAT_L8, 48, 48, 48, false, slices)

	mats.deck = _boards(Color(0.36, 0.30, 0.25), 8, Vector2(1.44, 3.2), Vector2(0.08, 0.5))
	mats.planks = _boards(Color(0.30, 0.38, 0.40), 8, Vector2(1.1, 2.4), Vector2(0.2, 0.55))
	mats.wood = _plain(Color(0.27, 0.19, 0.13), 0.35)
	mats.pale_wood = _plain(Color(0.47, 0.39, 0.29), 0.4)
	mats.rope = _plain(Color(0.62, 0.55, 0.42), 0.7)
	mats.tar = _plain(Color(0.07, 0.065, 0.06), 0.45)
	mats.iron = _plain(Color(0.16, 0.17, 0.18), 0.35, 0.6)
	mats.brass = _plain(Color(0.85, 0.62, 0.28), 0.22, 1.0)
	mats.white = _plain(Color(0.82, 0.83, 0.82), 0.35)
	mats.red = _plain(Color(0.66, 0.07, 0.05), 0.35)
	mats.orange = _plain(Color(0.9, 0.3, 0.04), 0.4)
	mats.sail = _plain(Color(0.72, 0.68, 0.58), 0.65)
	mats.sail.cull_mode = BaseMaterial3D.CULL_DISABLED
	mats.sail.backlight_enabled = true
	mats.sail.backlight = Color(0.35, 0.33, 0.28)
	mats.flame = _glow(Color(1.0, 0.62, 0.25), 6.0)
	mats.beacon = _glow(Color(1.0, 0.93, 0.75), 9.0)
	mats.window = _glow(Color(1.0, 0.66, 0.3), 2.2)
	mats.green_light = _glow(Color(0.1, 1.0, 0.35), 2.5)
	mats.red_light = _glow(Color(1.0, 0.08, 0.04), 3.0)

	mats.rock = _plain(Color(0.36, 0.35, 0.34), 1.0)
	var stone := noise.duplicate()
	mats.rock.albedo_texture = _texture(stone)
	mats.rock.roughness_texture = mats.rock.albedo_texture
	var normal := noise.duplicate()
	normal.convert(Image.FORMAT_RGBA8)
	normal.bump_map_to_normal_map(6.0)
	mats.rock.normal_enabled = true
	mats.rock.normal_texture = _texture(normal)
	mats.rock.uv1_triplanar = true
	mats.rock.uv1_world_triplanar = true
	mats.rock.uv1_scale = Vector3.ONE / 5.0
	mats.rock.roughness = 0.8


func _shader_material(code: String, parameters := {}) -> ShaderMaterial:
	var m := ShaderMaterial.new()
	m.shader = Shader.new()
	m.shader.code = code
	for key: StringName in parameters:
		m.set_shader_parameter(key, parameters[key])
	time_materials.append(m)
	return m


# --- Light, clouds, fog -----------------------------------------------------------------------------------------------

func _light(light: Light3D, at: Vector3, color: Color, energy: float, reach: float, shadow := false) -> Light3D:
	light.light_color = color
	light.light_energy = energy
	if light is OmniLight3D:
		light.omni_range = reach
	elif light is SpotLight3D:
		light.spot_range = reach
	light.shadow_enabled = shadow
	light.position = at
	return light


func _build_light() -> void:
	sky.shader = Shader.new()
	sky.shader.code = SKY
	sky.set_shader_parameter(&"noise", volume_noise)
	environment.sky = Sky.new()
	environment.sky.sky_material = sky
	# The sky changes in every frame and the reflections must follow at once, so they are made anew each time, but small.
	environment.sky.radiance_size = Sky.RADIANCE_SIZE_32
	environment.sky.process_mode = Sky.PROCESS_MODE_QUALITY
	environment.background_mode = Environment.BG_SKY
	environment.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	environment.reflected_light_source = Environment.REFLECTION_SOURCE_SKY
	environment.ambient_light_energy = 1.0
	environment.tonemap_mode = Environment.TONE_MAPPER_ACES
	environment.tonemap_exposure = 1.2
	environment.tonemap_white = 7.0
	environment.fog_enabled = true
	environment.fog_density = 0.0022
	environment.fog_sky_affect = 0.0
	var world := WorldEnvironment.new()
	world.environment = environment
	add_child(world)

	var moon := DirectionalLight3D.new() # a pale light from behind, keeps the night readable
	moon.rotation_degrees = Vector3(-42, -20, 0)
	moon.light_volumetric_fog_energy = 0.3
	add_child(_light(moon, Vector3.ZERO, Color(0.6, 0.74, 1.0), 0.6, 0.0))
	flash_light.directional_shadow_mode = DirectionalLight3D.SHADOW_PARALLEL_2_SPLITS
	flash_light.directional_shadow_max_distance = 70.0
	flash_light.light_volumetric_fog_energy = 0.7
	add_child(_light(flash_light, Vector3.ZERO, Color(0.78, 0.86, 1.0), 0.0, 0.0, true))


func _build_fog() -> void:
	environment.volumetric_fog_enabled = true
	environment.volumetric_fog_temporal_reprojection_enabled = false # it would carry light over from earlier frames
	environment.volumetric_fog_length = 85.0
	environment.volumetric_fog_detail_spread = 1.6
	environment.volumetric_fog_density = 0.0035
	environment.volumetric_fog_albedo = Color(0.75, 0.82, 0.9)
	environment.volumetric_fog_anisotropy = 0.35
	environment.volumetric_fog_ambient_inject = 0.6
	environment.volumetric_fog_sky_affect = 0.6
	# Place, size, density.
	for bank: Array in [[_shore(-6, -7, 2.0), Vector3(46, 7, 16), 0.03], [Vector3(-22, 2.5, -34), Vector3(40, 8, 26), 0.035],
			[_shore(24, -2, 5.0), Vector3(34, 9, 18), 0.03], [Vector3(1, 3.0, -9), Vector3(12, 4, 9), 0.05]]:
		var volume := FogVolume.new()
		volume.size = bank[1]
		volume.position = bank[0]
		volume.set_meta(&"start", bank[0])
		volume.set_meta(&"density", bank[2])
		volume.material = FogMaterial.new()
		volume.material.albedo = Color(0.8, 0.86, 0.92)
		volume.material.edge_fade = 0.6
		volume.material.density_texture = volume_noise
		add_child(volume)
		fog_volumes.append(volume)


## Branched bolts, one per strike: thin rods, hidden while there is no light.
func _build_bolts(with_transparents: bool) -> void:
	bolt_material.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	bolt_material.disable_fog = true
	var halo := _shader_material(HALO)
	for i in STRIKES.size():
		var node := Node3D.new()
		add_child(node)
		bolts.append(node)
		rng.seed = 100 + i
		var foot: Vector3 = STRIKES[i][1]
		var size := foot.length() / 130.0
		var glow := SurfaceTool.new()
		glow.begin(Mesh.PRIMITIVE_TRIANGLES)
		_bolt(foot + Vector3(rng.randf_range(-25, 25), 150.0 * size, 0), foot, 0.28 * size, 2, glow)
		_flush(node, LAYER_MOVING)
		for child: GeometryInstance3D in node.get_children():
			child.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		if with_transparents:
			_clear(glow.commit(), halo, Vector3.ZERO, node)


func _bolt(from: Vector3, to: Vector3, radius: float, depth: int, glow: SurfaceTool) -> void:
	var parts := 6 + 9 * depth
	var reach := from.distance_to(to)
	var last := from
	for i in range(1, parts + 1):
		var f := float(i) / parts
		var p := from.lerp(to, f)
		if i < parts:
			p += Vector3(rng.randfn(), 0.5 * rng.randfn(), rng.randfn()) * reach * 0.026
		_rod(bolt_material, last, p, radius * (1.0 - 0.4 * f))
		# The halo is a band that faces the ship.
		var side := (p - last).cross(p).normalized() * radius * 11.0
		for corner: Vector2 in [Vector2(-1, 0), Vector2(1, 0), Vector2(1, 1), Vector2(-1, 0), Vector2(1, 1), Vector2(-1, 1)]:
			glow.set_uv(corner)
			glow.add_vertex((last if corner.y < 0.5 else p) + side * corner.x)
		if depth > 0 and i > 1 and i < parts and rng.randf() < 0.36:
			var fall := (to - from).normalized()
			var direction := (fall + Vector3(rng.randfn(), 0.25 * rng.randfn(), 0.4 * rng.randfn()) * 0.75).normalized()
			_bolt(p, p + direction * reach * rng.randf_range(0.18, 0.4), radius * 0.5, depth - 1 if rng.randf() < 0.6 else 0, glow)
		last = p


# --- The shore --------------------------------------------------------------------------------------------------------

func _ground(u: float, s: float) -> float:
	var at := _shore(u, s)
	var big := generator.get_noise_2d(at.x * 0.9, at.z * 0.9)
	var edge := s + 9.0 * big + 9.0 * exp(-pow((u - 9.0) / 8.0, 2.0)) # the headland with the lighthouse
	var top := lerpf(8.5, 17.0, smoothstep(16.0, 40.0, u)) * smoothstep(-24.0, -10.0, u)
	var y := lerpf(-7.0, -0.8, smoothstep(-13.0, 0.0, edge)) + (top + 2.5) * (0.35 * smoothstep(-0.5, 1.0, edge) + 0.65 * smoothstep(1.5, 5.5, edge))
	y = lerpf(y, snappedf(y, 1.6), 0.5)
	y += 1.7 * generator.get_noise_2d(at.x * 4.0, at.z * 4.0 + 90.0) * smoothstep(-6.0, 1.0, edge)
	return lerpf(y, 8.5, smoothstep(6.0, 3.5, Vector2(u - 9.0, s - 3.0).length())) # level ground for the tower


## A boulder with flat facets.
func _rock(at: Vector3, size: Vector3) -> void:
	var arrays := ball.get_mesh_arrays()
	var points: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
	var st := SurfaceTool.new()
	st.begin(Mesh.PRIMITIVE_TRIANGLES)
	st.set_smooth_group(-1)
	for k: int in arrays[Mesh.ARRAY_INDEX]:
		var d := points[k]
		st.set_uv(Vector2(d.x, d.z))
		st.add_vertex(at + d * size * (1.0 + 0.9 * generator.get_noise_3dv(d * 14.0 + at * 3.0)))
	st.generate_normals()
	st.generate_tangents()
	st.index()
	_add(st.commit(), mats.rock, Transform3D())


func _build_shore() -> void:
	generator.frequency = 0.035
	generator.fractal_octaves = 4
	var place := func(i: int, j: int) -> Vector3:
		var u := -44.0 + i * 1.0
		var s := -16.0 + 0.62 * j + 0.004 * j * j
		return _shore(u, s, _ground(u, s))
	_add(_surface(Vector2i(140, 62), place, false), mats.rock, Transform3D())
	# Skerries off the shore: along, inland, height, size.
	for r: Array in [[-24, -9, 0.2, 2.6], [-20, -4, 0.0, 3.4], [-13, -11, -0.4, 2.0], [-9, -7, 0.3, 2.4], [-4, -12, -0.5, 1.7], [-2, -5, 0.2, 2.8],
			[16, -11, -0.3, 2.0], [20, -7, 0.4, 2.7], [27, -10, 0.0, 2.2], [-31, -6, 0.4, 3.0], [-34, 0, 0.0, 4.0]]:
		_rock(_shore(r[0], r[1], r[2]), Vector3(r[3], r[3] * 1.05, r[3] * 0.9))

	var foot := _shore(9.0, 3.0, 8.4) # the lighthouse
	var radius := func(y: float) -> float: return lerpf(1.75, 1.15, y / 9.0)
	for i in 6:
		var y := 1.5 * i
		_add(_lathe(PackedVector2Array([Vector2(radius.call(y), y), Vector2(radius.call(y + 1.5), y + 1.5)]), 32), mats.red if i % 2 else mats.white, Transform3D(Basis(), foot))
	_rod(mats.iron, foot + Vector3(0, 9.0, 0), foot + Vector3(0, 9.2, 0), 1.75)
	for i in 20:
		var d := Vector3(cos(i * TAU / 20), 0, sin(i * TAU / 20))
		_rod(mats.iron, foot + d * 1.68 + Vector3(0, 9.2, 0), foot + d * 1.68 + Vector3(0, 10.1, 0), 0.025)
	for y: float in [9.65, 10.1]:
		_ring(mats.iron, foot + Vector3(0, y, 0), 1.68, 0.03, Vector3.ZERO)
	for i in 8:
		var d := Vector3(cos(i * TAU / 8), 0, sin(i * TAU / 8)) * 0.95
		_rod(mats.iron, foot + d + Vector3(0, 9.2, 0), foot + d + Vector3(0, 11.0, 0), 0.04)
	_add(_lathe(PackedVector2Array([Vector2(1.25, 11.0), Vector2(1.15, 11.15), Vector2(0.75, 11.7), Vector2(0.12, 12.1), Vector2(0.05, 13.2)]), 24), mats.red, Transform3D(Basis(), foot))
	for y: float in [2.2, 5.2, 7.6]:
		_box(mats.window, foot + Vector3(-0.3, y, 1.35 - 0.05 * y), Vector3(0.35, 0.6, 0.5))

	var cottage := foot + ALONG * 5.6 + TO_SHORE * 2.0 # beside it, with lit windows
	var turned := Vector3(0, -PI / 6, 0)
	var wall := Basis.from_euler(turned)
	_box(mats.white, cottage + Vector3(0, 1.2, 0), Vector3(4.2, 2.8, 3.0), turned)
	for side: float in [-1.0, 1.0]:
		_box(mats.tar, cottage + wall * Vector3(0, 3.1, 0.85 * side), Vector3(4.6, 0.12, 2.2), Vector3(0.62 * side, -PI / 6, 0))
		_box(mats.window, cottage + wall * Vector3(1.0 * side, 1.4, 1.5), Vector3(0.7, 0.8, 0.06), turned)
	_box(mats.red, cottage + wall * Vector3(1.4, 3.9, 0), Vector3(0.5, 1.2, 0.5), turned)
	for i in 16: # posts and a wire along the edge
		var a := _shore(17.0 + 2.2 * i, 5.0, _ground(17.0 + 2.2 * i, 5.0))
		var b := _shore(19.2 + 2.2 * i, 5.0, _ground(19.2 + 2.2 * i, 5.0))
		_rod(mats.pale_wood, a, a + Vector3(0, 1.3, 0), 0.05)
		_rod(mats.rope, a + Vector3(0, 1.15, 0), b + Vector3(0, 1.15, 0), 0.015)

	add_child(lighthouse_lamp)
	lighthouse_lamp.position = foot + Vector3(0, 10.1, 0)
	_rod(mats.brass, Vector3(0, -0.8, 0), Vector3(0, -0.4, 0), 0.3)
	for side: float in [-1.0, 1.0]:
		_box(mats.beacon, Vector3(0, 0, 0.3 * side), Vector3(0.7, 0.8, 0.08))
		_box(mats.brass, Vector3(0.42 * side, 0, 0), Vector3(0.06, 0.95, 0.7))
		var beam := SpotLight3D.new()
		beam.rotation.y = 0.0 if side < 0.0 else PI
		beam.rotation.x = -0.1
		beam.spot_angle = 7.0
		beam.spot_attenuation = 0.5
		beam.spot_angle_attenuation = 0.6
		beam.light_volumetric_fog_energy = 5.0
		lighthouse_lamp.add_child(_light(beam, Vector3(0, 0, 0.4 * side), Color(1.0, 0.93, 0.75), 26.0, 95.0))


# --- The ship ---------------------------------------------------------------------------------------------------------

func _build_ship() -> void:
	add_child(ship)
	for i in 41:
		var z := 8.0 - 0.5 * i
		var half := maxf(_half_width(z - 0.25), 0.1)
		_span(mats.deck, Vector3(-half, -0.3, z - 0.5), Vector3(half, 0.0, z))
		_span(mats.tar, Vector3(-half * 0.96, -2.6, z - 0.5), Vector3(half * 0.96, -0.3, z))
	# Low planks, stanchions, two ropes and a hand rail all around.
	for side: float in [-1.0, 1.0]:
		var last := Vector3(2.9 * side, 0, 8.0)
		for i in range(1, 31):
			var z := 8.0 - i * 20.4 / 30.0
			var next := Vector3(_half_width(z) * side, 0, z)
			_beam(mats.planks, last + Vector3(0, 0.14, 0), next + Vector3(0, 0.14, 0), 0.07, 0.3)
			_beam(mats.wood, last + Vector3(0, 1.0, 0), next + Vector3(0, 1.0, 0), 0.13, 0.06)
			_rod(mats.pale_wood, next, next + Vector3(0, 0.98, 0), 0.03)
			for y: float in [0.5, 0.74]:
				_rod(mats.rope, last + Vector3(0, y, 0), next + Vector3(0, y, 0), 0.011)
			last = next
	_beam(mats.wood, Vector3(0, 0.6, -11.6), Vector3(0, 2.3, -16.5), 0.22, 0.22) # bowsprit

	# Hatch with a grating, crates, coils of rope, a winch.
	_span(mats.wood, Vector3(0.0, 0, -8.6), Vector3(1.9, 0.3, -6.9))
	for i in 9:
		_span(mats.pale_wood, Vector3(0.08 + 0.2 * i, 0.3, -8.55), Vector3(0.16 + 0.2 * i, 0.35, -6.95))
		_span(mats.pale_wood, Vector3(0.05, 0.34, -8.5 + 0.18 * i), Vector3(1.85, 0.38, -8.44 + 0.18 * i))
	for c: Vector3 in [Vector3(2.15, 0.35, 0.4), Vector3(2.2, 0.3, -0.6), Vector3(2.12, 0.95, 0.3)]:
		var size := 0.68 if c.y < 0.9 else 0.5
		_box(mats.pale_wood, c, Vector3.ONE * size)
		for y: float in [-0.42, 0.0, 0.42]:
			_box(mats.iron, c + Vector3(0, y * size, 0), Vector3(size + 0.02, 0.04, size + 0.02))
	for i in 6:
		_ring(mats.rope, Vector3(0.1, 0.03 + 0.045 * i, 0.6), 0.3 - 0.012 * i, 0.026, Vector3.ZERO)
		_ring(mats.rope, Vector3(2.35, 0.03, 2.9), 0.05 + 0.055 * i, 0.026, Vector3.ZERO)
	_rod(mats.iron, Vector3(-0.35, 0.5, -10.2), Vector3(0.55, 0.5, -10.2), 0.21)
	for x: float in [-0.4, 0.6]:
		_rod(mats.red, Vector3(x - 0.03, 0.5, -10.2), Vector3(x + 0.03, 0.5, -10.2), 0.38)
	_ring(mats.orange, Vector3(-0.56, 0.75, -1.4), 0.3, 0.06, Vector3(0, 0, PI / 2)) # life ring on the wheelhouse
	for i in 4:
		_box(mats.white, Vector3(-0.5, 0.75 + 0.3 * sin(i * PI / 2), -1.4 + 0.3 * cos(i * PI / 2)), Vector3(0.1, 0.14, 0.14), Vector3(i * PI / 2, 0, 0))


func _build_wheelhouse() -> void:
	var a := HOUSE.position
	var b := HOUSE.end
	var wall: Material = mats.planks
	for z: float in [a.z, b.z]: # fore and aft walls with two windows each
		_span(wall, Vector3(a.x, 0, z - 0.04), Vector3(b.x, 1.02, z + 0.04))
		_span(wall, Vector3(a.x, 1.98, z - 0.04), Vector3(b.x, 2.3, z + 0.04))
		for x: float in [a.x + 0.05, -1.6, b.x - 0.05]:
			_span(mats.white, Vector3(x - 0.06, 1.0, z - 0.06), Vector3(x + 0.06, 2.0, z + 0.06))
	for x: float in [a.x, b.x]: # sides with three
		_span(wall, Vector3(x - 0.04, 0, a.z), Vector3(x + 0.04, 1.02, b.z))
		_span(wall, Vector3(x - 0.04, 1.98, a.z), Vector3(x + 0.04, 2.3, b.z))
		for z: float in [a.z + 0.05, -0.85, 0.5, b.z - 0.05]:
			_span(mats.white, Vector3(x - 0.06, 1.0, z - 0.06), Vector3(x + 0.06, 2.0, z + 0.06))
	for z: float in [a.z, b.z]:
		_box(mats.white, Vector3((a.x + b.x) * 0.5, 0.99, z), Vector3(2.16, 0.06, 0.16))
	for x: float in [a.x, b.x]:
		_box(mats.white, Vector3(x, 0.99, (a.z + b.z) * 0.5), Vector3(0.16, 0.06, 4.0))
	_span(mats.tar, Vector3(a.x - 0.2, 2.3, a.z - 0.25), Vector3(b.x + 0.2, 2.38, b.z + 0.25))
	_span(mats.white, Vector3(a.x - 0.22, 2.27, b.z + 0.24), Vector3(b.x + 0.22, 2.4, b.z + 0.29))
	# On the roof: chimney, search light, aerial.
	_rod(mats.iron, Vector3(-2.2, 2.38, -1.2), Vector3(-2.2, 3.3, -1.2), 0.1)
	_rod(mats.red, Vector3(-2.2, 3.05, -1.2), Vector3(-2.2, 3.2, -1.2), 0.115)
	_rod(mats.iron, Vector3(-0.9, 2.38, 0.9), Vector3(-0.9, 2.62, 0.9), 0.03)
	_rod(mats.brass, Vector3(-0.9, 2.72, 1.02), Vector3(-0.9, 2.72, 0.78), 0.12)
	_rod(mats.iron, Vector3(-1.7, 2.38, 0.4), Vector3(-1.7, 4.6, 0.4), 0.014)
	for i in 5:
		_rod(mats.iron, Vector3(-1.95 + 0.03 * i, 3.6 + 0.2 * i, 0.4), Vector3(-1.45 - 0.03 * i, 3.6 + 0.2 * i, 0.4), 0.008)
	# Inside: a desk with instruments, a lamp.
	_span(mats.wood, Vector3(-2.5, 0.0, -2.1), Vector3(-0.7, 1.0, -1.6))
	for i in 6:
		_rod(mats.brass, Vector3(-2.3 + 0.28 * i, 1.15, -1.75), Vector3(-2.3 + 0.28 * i, 1.15, -1.62), 0.09)
		_ball([mats.green_light, mats.red_light, mats.flame][i % 3], Vector3(-2.3 + 0.28 * i, 1.32, -1.65), 0.025)
	_ball(mats.flame, Vector3(-1.5, 2.12, -0.3), 0.07)
	_rod(mats.iron, Vector3(-1.5, 2.15, -0.3), Vector3(-1.5, 2.3, -0.3), 0.05)
	ship.add_child(_light(OmniLight3D.new(), Vector3(-1.5, 1.95, -0.3), Color(1.0, 0.68, 0.36), 1.5, 5.0))


func _build_rigging() -> void:
	for m: Vector3 in [Vector3(0.25, 11.5, -3.6), Vector3(0.0, 9.5, -9.4)]: # masts: x, height, z
		var foot := Vector3(m.x, 0, m.z)
		var top := Vector3(m.x, m.y, m.z)
		_rod(mats.wood, foot, foot + Vector3(0, m.y * 0.55, 0), 0.13)
		_rod(mats.wood, foot + Vector3(0, m.y * 0.55, 0), top, 0.09)
		for y: float in [0.35, 1.6, m.y * 0.55, m.y * 0.8]:
			_rod(mats.iron, foot + Vector3(0, y, 0), foot + Vector3(0, y + 0.1, 0), 0.15)
		_span(mats.wood, foot + Vector3(-0.5, m.y * 0.55, -0.4), foot + Vector3(0.5, m.y * 0.55 + 0.06, 0.4))
		var yard := foot + Vector3(0, m.y * 0.78, -0.18) # with a furled sail
		_rod(mats.wood, yard - Vector3(2.9, 0, 0), yard + Vector3(2.9, 0, 0), 0.06)
		for i in 14:
			var x := -2.6 + 0.4 * i
			_add(ball, mats.sail, Transform3D(Basis.from_scale(Vector3(0.27, 0.15 + 0.02 * sin(i * 2.4), 0.15)), yard + Vector3(x, -0.13, 0)))
			_rod(mats.rope, yard + Vector3(x + 0.2, 0.08, 0.02), yard + Vector3(x + 0.2, -0.3, 0.02), 0.02)
		for side: float in [-1.0, 1.0]: # shrouds with ratlines
			var ends: Array[Vector3] = []
			for i in 5:
				var z := m.z + 0.1 + 0.42 * i
				ends.append(Vector3(_half_width(z) * side, 1.0, z))
				_rod(mats.tar, ends[i], foot + Vector3(0.1 * side, m.y * 0.75, 0), 0.014)
			for k in range(1, 17):
				var f := k / 21.0
				var up := foot + Vector3(0.1 * side, m.y * 0.75, 0)
				_rod(mats.rope, ends[0].lerp(up, f), ends[4].lerp(up, f), 0.008)
			_cable(mats.rope, yard + Vector3(2.8 * side, 0, 0), Vector3(_half_width(m.z + 3.0) * side, 1.0, m.z + 3.0), 0.25, 0.009)
			_rod(mats.rope, yard + Vector3(2.8 * side, 0, 0), top, 0.009)
	_rod(mats.tar, Vector3(0.25, 11.3, -3.6), Vector3(0, 0.9, -11.8), 0.014) # stays
	_rod(mats.tar, Vector3(0, 9.3, -9.4), Vector3(0, 2.25, -16.3), 0.014)
	_rod(mats.tar, Vector3(0.25, 11.3, -3.6), Vector3(0, 9.3, -9.4), 0.012)
	for side: float in [-1.0, 1.0]:
		_rod(mats.tar, Vector3(0.25, 11.3, -3.6), Vector3(2.8 * side, 1.0, 7.0), 0.013)
	for i in 4: # loose ropes down the mast
		_cable(mats.rope, Vector3(0.25 + 0.05 * i, 8.4 - 0.7 * i, -3.45), Vector3(0.5 + 0.12 * i, 1.0, -3.2 - 0.12 * i), 0.12, 0.009)
	_cable(mats.rope, Vector3(-0.5, 2.36, 1.9), Vector3(0.25, 4.1, -3.5), 0.12, 0.01)
	_cable(mats.rope, Vector3(0.25, 3.4, -3.5), Vector3(2.8, 2.7, 1.9), 0.22, 0.01, 18) # the lanterns hang here
	_rod(mats.pale_wood, Vector3(2.86, 0.9, 1.9), Vector3(2.8, 2.75, 1.9), 0.035)
	# The storm jib, set on the fore stay.
	var tack := Vector3(0, 2.6, -15.8)
	var head := Vector3(0, 7.6, -11.1)
	var clew := Vector3(2.9, 2.3, -11.2)
	var cloth := func(i: int, j: int) -> Vector3:
		var f := j / 12.0
		var g := i / 10.0 * (1.0 - f)
		var p: Vector3 = tack.lerp(head, f) + (clew - tack) * g
		return p + Vector3(0.9 * sin(PI * minf(g + 0.1, 1.0)) * (1.0 - f), 0, 0)
	_add(_surface(Vector2i(10, 12), cloth, true), mats.sail, Transform3D())


func _build_movers() -> void:
	for node: Node3D in [boom, barrel, steering, hook]:
		ship.add_child(node)
	add_child(buoy)
	# The boom of the main mast with its furled sail.
	boom.position = Vector3(0.25, 3.05, -3.75)
	_rod(mats.wood, Vector3(0, 0, -0.1), Vector3(0.5, 0.25, -5.0), 0.065)
	for i in 12:
		var p := Vector3(0, 0, -0.1).lerp(Vector3(0.5, 0.25, -5.0), (i + 0.7) / 12.6)
		_add(ball, mats.sail, Transform3D(Basis.from_scale(Vector3(0.14, 0.17 + 0.02 * sin(i * 3.1), 0.28)), p + Vector3(0, 0.17, 0)))
		_rod(mats.rope, p + Vector3(0.1, -0.08, 0.2), p + Vector3(0.1, 0.34, 0.2), 0.016)
	_flush(boom, LAYER_MOVING)

	var staves := PackedVector2Array([Vector2(0.0, -0.42), Vector2(0.24, -0.42), Vector2(0.285, -0.2), Vector2(0.3, 0.0), Vector2(0.285, 0.2), Vector2(0.24, 0.42), Vector2(0.0, 0.42)])
	var lying := Basis.from_euler(Vector3(PI / 2, 0, 0))
	_add(_lathe(staves, 18), mats.pale_wood, Transform3D(lying, Vector3.ZERO))
	for z: float in [-0.3, -0.12, 0.12, 0.3]:
		_ring(mats.iron, Vector3(0, 0, z), 0.283, 0.012)
	_box(mats.white, Vector3(0, 0.1, 0.42), Vector3(0.1, 0.2, 0.01)) # shows the rolling
	_flush(barrel, LAYER_MOVING)

	steering.position = Vector3(-1.65, 1.2, -1.45)
	_ring(mats.wood, Vector3.ZERO, 0.32, 0.025)
	for i in 8:
		_rod(mats.wood, Vector3.ZERO, Vector3(cos(i * TAU / 8), sin(i * TAU / 8), 0) * 0.42, 0.014)
	_flush(steering, LAYER_MOVING)

	hook.position = Vector3(1.75, 4.6, -1.2) # block and tackle, hangs from the yard
	_rod(mats.rope, Vector3(0, 0, 0), Vector3(0, -2.0, 0), 0.012)
	_rod(mats.rope, Vector3(0.05, 0, 0), Vector3(0.05, -2.0, 0), 0.012)
	_box(mats.wood, Vector3(0.025, -2.1, 0), Vector3(0.14, 0.24, 0.1))
	_ring(mats.iron, Vector3(0.025, -2.32, 0), 0.08, 0.016)
	_flush(hook, LAYER_MOVING)
	_rod(mats.tar, Vector3(1.75, 4.6, -1.2), Vector3(0.35, 8.8, -3.7), 0.012)
	_rod(mats.tar, Vector3(1.75, 4.6, -1.2), Vector3(2.85, 1.0, 1.0), 0.012)
	_flush(ship, LAYER_MOVING)

	var hung: Array[Vector3] = [Vector3(2.0, 2.68, 0.2), Vector3(0.75, 3.05, -2.4), Vector3(-0.3, 2.28, 2.02)]
	for i in hung.size():
		var lantern := Node3D.new()
		lantern.position = hung[i]
		ship.add_child(lantern)
		lanterns.append(lantern)
		_rod(mats.iron, Vector3.ZERO, Vector3(0, -0.2, 0), 0.008)
		_add(_lathe(PackedVector2Array([Vector2(0.1, -0.27), Vector2(0.03, -0.19), Vector2(0.0, -0.18)]), 12), mats.brass, Transform3D())
		_rod(mats.brass, Vector3(0, -0.52, 0), Vector3(0, -0.48, 0), 0.09)
		_add(ball, mats.flame, Transform3D(Basis.from_scale(Vector3(0.035, 0.07, 0.035)), Vector3(0, -0.39, 0)))
		for k in 6:
			var d := Vector3(cos(k * TAU / 6), 0, sin(k * TAU / 6)) * 0.085
			_rod(mats.iron, d + Vector3(0, -0.49, 0), d + Vector3(0, -0.27, 0), 0.006)
		_flush(lantern, LAYER_MOVING)
		lantern.add_child(_light(OmniLight3D.new(), Vector3(0, -0.39, 0), Color(1.0, 0.64, 0.3), 1.6, 6.5, i < 2)) # their shadows swing too

	# A flag of stiff strips, each one a node.
	var parent: Node3D = ship
	for i in 7:
		var strip := Node3D.new()
		strip.position = Vector3(0.12, 11.2, -3.6) if i == 0 else Vector3(0.2, 0, 0)
		parent.add_child(strip)
		flag_parts.append(strip)
		_box(mats.red if i < 3 else mats.white, Vector3(0.1, -0.35, 0), Vector3(0.205, 0.7, 0.012))
		_flush(strip, LAYER_MOVING)
		parent = strip

	_add(_lathe(PackedVector2Array([Vector2(0, -0.7), Vector2(0.75, -0.45), Vector2(0.85, 0.15), Vector2(0.5, 0.4), Vector2(0.16, 1.7), Vector2(0, 1.75)]), 20), mats.red, Transform3D())
	_ring(mats.white, Vector3(0, 0.1, 0), 0.86, 0.05, Vector3.ZERO)
	for i in 4:
		_rod(mats.iron, Vector3(0.45 * cos(i * PI / 2), 0.4, 0.45 * sin(i * PI / 2)), Vector3(0, 2.0, 0), 0.025)
	_ball(mats.green_light, Vector3(0, 2.05, 0), 0.13)
	_flush(buoy, LAYER_MOVING)


# --- The sea and all that is transparent ------------------------------------------------------------------------------

func _clear(mesh: Mesh, material: Material, at: Vector3, parent: Node3D = self, angles := Vector3.ZERO) -> MeshInstance3D:
	var instance := MeshInstance3D.new()
	instance.mesh = mesh
	instance.material_override = material
	instance.position = at
	instance.rotation = angles
	instance.layers = LAYER_TRANSPARENT
	instance.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	parent.add_child(instance)
	return instance


## A mesh that its shader moves: Godot cannot know where it is, so it is never culled.
func _everywhere(instance: MeshInstance3D) -> MeshInstance3D:
	instance.custom_aabb = AABB(Vector3(-400, -400, -400), Vector3(800, 800, 800))
	return instance


## One mesh in both cases. With transparents one sees through it to the rocks below, else the same shader is opaque.
func _build_sea(with_transparents: bool) -> void:
	const N := 250
	var points := PackedVector3Array()
	var order := PackedInt32Array()
	var place := func(i: int) -> float: # fine near the ship, the last cells reach the horizon
		var u := 2.0 * i / N - 1.0
		return 170.0 * (0.2 * u + 0.8 * u * u * u) if absf(u) < 0.999 else 1800.0 * signf(u)
	for j in N + 1:
		for i in N + 1:
			points.append(Vector3(place.call(i), 0, place.call(j)))
	for j in N:
		for i in N:
			var a := j * (N + 1) + i
			order.append_array(PackedInt32Array([a, a + 1, a + N + 1, a + 1, a + N + 2, a + N + 1]))
	var arrays := []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = points
	arrays[Mesh.ARRAY_INDEX] = order
	var mesh := ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	var waves := PackedVector4Array()
	var speeds := PackedFloat32Array()
	for i in WAVES.size():
		waves.append(Vector4(WAVES[i].x, WAVES[i].y, TAU / WAVES[i].z, WAVES[i].w))
		speeds.append(_wave_speed(i))
	var ripples := noise.duplicate()
	ripples.convert(Image.FORMAT_RGBA8)
	ripples.bump_map_to_normal_map(4.0)
	var water := _shader_material("shader_type spatial;\n" + ("#define CLEAR\n" if with_transparents else "") + SEA,
			{&"waves": waves, &"speeds": speeds, &"early": SWELL_EARLY, &"shore": SHORE, &"noise": _texture(noise.duplicate()), &"ripples": _texture(ripples)})
	water.render_priority = -10 # first of the transparent things, the others are tested against its depth
	var sea := _everywhere(_clear(mesh, water, Vector3.ZERO))
	sea.layers = LAYER_STATIC


func _build_transparents() -> void:
	rng.seed = 11
	var puff := Image.create_empty(128, 128, false, Image.FORMAT_RGBA8)
	for y in 128:
		for x in 128:
			var a := clampf(1.0 - Vector2(x - 63.5, y - 63.5).length() / 63.5, 0.0, 1.0)
			puff.set_pixel(x, y, Color(1, 1, 1, clampf(a * a * (3.0 - 2.0 * a) * (0.3 + 1.1 * noise.get_pixel(x, y).r), 0.0, 1.0)))
	var soft := _texture(puff)
	var noise_texture := _texture(noise.duplicate())

	# Wheelhouse windows with running drops.
	var pane := BoxMesh.new()
	pane.size = Vector3(0.9, 0.98, 0.012)
	var side_pane := BoxMesh.new()
	side_pane.size = Vector3(0.012, 0.98, 1.24)
	var glass := _shader_material(GLASS)
	for x: float in [-2.08, -1.12]:
		_clear(pane, glass, Vector3(x, 1.5, HOUSE.end.z), ship)
		_clear(pane, glass, Vector3(x, 1.5, HOUSE.position.z), ship)
	for z: float in [-1.5, -0.17, 1.14]:
		_clear(side_pane, glass, Vector3(HOUSE.end.x, 1.5, z), ship)
		_clear(side_pane, glass, Vector3(HOUSE.position.x, 1.5, z), ship)

	# A film of water that runs over the deck.
	var film := PlaneMesh.new()
	film.size = Vector2(5.8, 20.4)
	_clear(film, _shader_material(FILM, {&"noise": noise_texture}), Vector3(0, 0.012, -2.2), ship).material_override.render_priority = -5

	# Rain: box around the camera, number of drops, width and length of a streak in metres, opacity.
	for layer: Array in [[Vector3(9, 7, 9), 3000, 0.0035, 0.26, 0.5], [Vector3(34, 18, 34), 9000, 0.007, 0.34, 0.42], [Vector3(110, 42, 110), 12000, 0.02, 0.9, 0.3]]:
		var drops := _shader_material(RAIN, {&"box": layer[0], &"width": layer[2], &"streak": layer[3], &"strength": layer[4], &"house_a": HOUSE.position, &"house_b": HOUSE.end})
		drops.render_priority = 5
		_everywhere(_clear(_swarm(layer[1]), drops, Vector3.ZERO))
	_everywhere(_clear(_swarm(1500), _shader_material(SPLASH, {&"house_a": HOUSE.position, &"house_b": HOUSE.end}), Vector3.ZERO, ship))

	# Spray where the swell hits a rock: along, inland, how high it goes (m/s), number of puffs and drops.
	for burst: Array in [[-2, -4.5, 17.0, 420], [5, -6.5, 19.0, 480], [-9, -9, 15.0, 300], [17, -8, 16.0, 480], [27, -5.5, 19.0, 420], [-20, -5.0, 16.0, 300], [11, -3.5, 18.0, 420]]:
		var start := (float(burst[1]) + SHORE) / 25.0 * SWELL_FRAMES - SWELL_EARLY
		_spray(_shore(burst[0], burst[1], 0.6), Vector3(0, burst[2], 0) - TO_SHORE * 2.5, start, 4.5, 1.0, burst[3], soft)
	# And where it hits the ship's side: across the deck, once behind the wheelhouse, once right before the camera.
	for hit: Array in [[Vector3(-2.9, 0.3, -5.0), 12.0], [Vector3(-3.0, 0.3, 2.6), 28.0], [Vector3(2.9, 0.2, -3.5), 38.0]]:
		var at: Vector3 = _ship_transform(int(hit[1])) * hit[0]
		_spray(at, Vector3(-1.5 * hit[0].x, 5.2, -0.4), hit[1], 1.6, 0.5, 450, soft)

	# Sheets of mist that drift through the picture: place, size, opacity.
	for sheet: Array in [[Vector3(-14, 5, -30), Vector2(70, 14), 0.36], [_shore(8, -5, 4.0), Vector2(80, 12), 0.24], [_shore(20, -14, 3.0), Vector2(60, 9), 0.2],
			[Vector3(2, 2.6, -14.5), Vector2(26, 6), 0.26], [Vector3(3, 2.0, -5.0), Vector2(18, 4.5), 0.16]]:
		var quad := QuadMesh.new()
		quad.size = sheet[1]
		var mist := _shader_material(MIST, {&"noise": noise_texture, &"opacity": sheet[2], &"size": sheet[1], &"seed": rng.randf() * 7.0})
		var toward := Vector3(sheet[0].x, 0, sheet[0].z - 5.6)
		_clear(quad, mist, sheet[0], self, Vector3(0, atan2(-toward.x, -toward.z), 0))

	# The lighthouse beams.
	var beam := CylinderMesh.new()
	beam.top_radius = 5.2
	beam.bottom_radius = 0.35
	beam.height = 75.0
	beam.radial_segments = 48
	beam.rings = 1
	beam.cap_top = false
	beam.cap_bottom = false
	var ray := _shader_material(BEAM, {&"noise": noise_texture})
	for side: float in [-1.0, 1.0]:
		var tilt := Basis.from_euler(Vector3(0, 0.0 if side < 0.0 else PI, 0)) * Basis.from_euler(Vector3(-0.1, 0, 0))
		var cone := _clear(beam, ray, Vector3.ZERO, lighthouse_lamp)
		cone.transform = Transform3D(tilt, Vector3.ZERO) * Transform3D(Basis.from_euler(Vector3(-PI / 2, 0, 0)), Vector3(0, 0, -37.9))


func _spray(at: Vector3, velocity: Vector3, start: float, spread: float, size: float, count: int, soft: Texture2D) -> void:
	_everywhere(_clear(_swarm(count), _shader_material(SPRAY, {&"origin": at, &"velocity": velocity, &"start": fposmod(start, SWELL_FRAMES),
			&"period": SWELL_FRAMES, &"spread": spread, &"size": size, &"soft": soft}), Vector3.ZERO))


# --- Shaders ----------------------------------------------------------------------------------------------------------

## Clouds: a layer of noise is searched in steps, at half the resolution. The lightning shines inside it.
const SKY := "shader_type sky;
render_mode use_half_res_pass;
uniform sampler3D noise : repeat_enable, filter_linear;
uniform float t;
uniform float flash;
uniform vec3 strike;
const float LOW = 170.0;
const float HIGH = 460.0;

float density(vec3 p) {
	vec3 q = p * vec3(1.0, 1.3, 1.0) / 1150.0 + vec3(0.00022, 0.00006, -0.00035) * t;
	float h = (p.y - LOW) / (HIGH - LOW);
	float d = textureLod(noise, q, 0.0).r * 0.62 + textureLod(noise, q * 3.1 + 0.3, 0.0).r * 0.27 + textureLod(noise, q * 8.3 - vec3(0.0012, 0.0, 0.0) * t, 0.0).r * 0.11;
	return clamp((d - 0.40 - 0.16 * h * h) * 6.0, 0.0, 1.0) * smoothstep(0.0, 0.12, h) * smoothstep(1.0, 0.75, h);
}

void sky() {
	vec3 horizon = vec3(0.06, 0.085, 0.12) + vec3(0.34, 0.41, 0.56) * flash * (0.3 + 0.8 * pow(max(dot(normalize(EYEDIR.xz + 1e-5), normalize(strike.xz)), 0.0), 6.0));
	if (AT_CUBEMAP_PASS) { // reflections do without the details
		COLOR = mix(horizon, vec3(0.035, 0.05, 0.075) + vec3(0.3, 0.36, 0.5) * flash, smoothstep(0.0, 0.7, EYEDIR.y));
	} else if (AT_HALF_RES_PASS) {
		vec4 sum = vec4(0.0);
		if (EYEDIR.y > 0.015) {
			float from = LOW / EYEDIR.y;
			float to = min(HIGH / EYEDIR.y, from + 1500.0);
			float stride = (to - from) / 32.0;
			for (int i = 0; i < 32; i++) {
				vec3 p = EYEDIR * (from + stride * (float(i) + 0.5));
				float d = density(p);
				if (d > 0.01) {
					float h = (p.y - LOW) / (HIGH - LOW);
					float edge = clamp(d - density(p + vec3(-38.0, 55.0, 30.0)) * 0.75, 0.0, 1.0); // thin toward the moon
					vec3 light = vec3(0.018, 0.027, 0.042) + vec3(0.08, 0.105, 0.145) * h + vec3(0.17, 0.215, 0.275) * edge;
					vec3 away = (p - strike) / 190.0;
					light += vec3(0.9, 1.05, 1.4) * flash * (1.0 / (1.0 + 2.2 * dot(away, away)) + 0.07 + 0.22 * edge);
					float a = 1.0 - exp(-d * stride * 0.022);
					sum += vec4(light * a, a) * (1.0 - sum.a);
					if (sum.a > 0.98) {
						break;
					}
				}
			}
		}
		COLOR = sum.rgb;
		ALPHA = sum.a;
	} else {
		vec3 open = vec3(0.065, 0.09, 0.15) + vec3(0.1, 0.13, 0.22) * flash;
		vec3 color = HALF_RES_COLOR.rgb + open * (1.0 - HALF_RES_COLOR.a);
		COLOR = mix(horizon, color, smoothstep(0.015, 0.2, EYEDIR.y));
	}
}
"

## Its first lines are added in _build_sea(). Gerstner waves: toward the shore the swell gets higher, leans over and breaks into foam.
const SEA := "
#ifdef CLEAR
render_mode depth_draw_always, cull_disabled;
uniform sampler2D screen : hint_screen_texture, repeat_disable, filter_linear;
uniform sampler2D depths : hint_depth_texture, repeat_disable, filter_nearest;
#else
render_mode cull_disabled;
#endif
uniform sampler2D noise : repeat_enable, filter_linear_mipmap;
uniform sampler2D ripples : repeat_enable, filter_linear_mipmap;
uniform vec4 waves[6]; // direction, wave number, height
uniform float speeds[6];
uniform float early;
uniform float shore;
uniform float t;
uniform vec3 air;
uniform mat4 ship_inverse;
const vec2 TO_SHORE = vec2(0.5, -0.8660254);
varying vec2 rest; // where the point is without waves
varying vec3 world;

float height_near(int i, float s) {
	float calm = mix(1.0, 0.25, smoothstep(-3.0, 5.0, s));
	return waves[i].w * (i == 0 ? mix(1.0, 1.85, smoothstep(-26.0, -8.0, s)) * calm : calm);
}

void vertex() {
	rest = VERTEX.xz;
	float s = dot(rest, TO_SHORE) - shore;
	vec3 move = vec3(0.0);
	for (int i = 0; i < 6; i++) {
		float phase = waves[i].z * dot(waves[i].xy, rest) - speeds[i] * (t + early);
		float h = height_near(i, s);
		move += vec3(-waves[i].x * sin(phase), cos(phase), -waves[i].y * sin(phase)) * h;
		if (i == 0) {
			move.xz += TO_SHORE * pow(max(cos(phase), 0.0), 3.0) * 2.2 * smoothstep(-20.0, -8.0, s) * smoothstep(3.0, -3.0, s);
		}
	}
	VERTEX += move * (1.0 - smoothstep(120.0, 170.0, length(rest)));
	world = VERTEX;
}

float half_width(float z) {
	return z > -3.0 ? 2.9 : 2.9 * sqrt(max(1.0 - pow((-z - 3.0) / 9.5, 1.8), 0.0));
}

void fragment() {
	vec3 aboard = (ship_inverse * vec4(world, 1.0)).xyz;
	if (aboard.z < 7.95 && aboard.z > -12.4 && abs(aboard.x) < half_width(aboard.z) - 0.06) {
		discard; // no water inside the ship
	}
	float s = dot(rest, TO_SHORE) - shore;
	vec2 slope = vec2(0.0);
	float crest = 0.0;
	float swell = 0.0;
	for (int i = 0; i < 6; i++) {
		float phase = waves[i].z * dot(waves[i].xy, rest) - speeds[i] * (t + early);
		float k = waves[i].z * height_near(i, s);
		slope -= waves[i].xy * k * sin(phase);
		crest += k * cos(phase);
		swell = i == 0 ? cos(phase) : swell;
	}
	float far = length(VERTEX);
	vec2 fine = texture(ripples, rest * 0.19 + t * vec2(0.0016, -0.0023)).xy + texture(ripples, rest * 0.47 + t * vec2(-0.0021, -0.0034)).xy - 1.0;
	slope += fine * 0.55 / (1.0 + far * 0.02);
	vec3 up = normalize(vec3(-slope.x, max(1.0 - 0.7 * crest, 0.25), -slope.y));
	NORMAL = normalize((VIEW_MATRIX * vec4(up, 0.0)).xyz);

	float lace = texture(noise, rest * 0.11 + t * vec2(0.0004, -0.0006)).r * 0.6 + texture(noise, rest * 0.43 - t * vec2(0.0007, 0.0009)).r * 0.4;
	float surf = smoothstep(-19.0, -7.0, s) * step(-75.0, dot(rest, vec2(0.8660254, 0.5)));
	float broken = smoothstep(0.42, 0.95, crest) + surf * smoothstep(-0.35, 0.75, swell) * 1.1 + 0.55 * smoothstep(-6.0, 1.0, s) * surf;
	float hull = max(abs(aboard.x) - half_width(clamp(aboard.z, -12.4, 7.0)), max(aboard.z - 8.0, -12.4 - aboard.z));
	broken += 0.8 * smoothstep(1.3, 0.0, hull);
	float foam = smoothstep(0.62, 0.36, lace + 0.26 - 0.34 * min(broken, 1.4)) * smoothstep(0.02, 0.3, broken);

	float lift = clamp(world.y * 0.32 + 0.25, 0.0, 1.0); // light comes through the crests
	vec3 water = mix(vec3(0.006, 0.03, 0.04), vec3(0.03, 0.2, 0.19), lift * lift);
	vec3 glow = vec3(0.12, 0.75, 0.66) * air * lift * lift * lift * (0.35 + 0.65 * surf);
	ALBEDO = mix(water, vec3(0.78, 0.84, 0.86), foam);
	ROUGHNESS = mix(0.13 + 0.1 * smoothstep(10.0, 90.0, far), 0.85, foam);
	SPECULAR = 0.5;
	EMISSION = glow * (1.0 - foam);
#ifdef CLEAR
	vec4 there = INV_PROJECTION_MATRIX * vec4(SCREEN_UV * 2.0 - 1.0, textureLod(depths, SCREEN_UV, 0.0).r, 1.0);
	float depth = VERTEX.z - there.z / there.w;
	vec2 bent = SCREEN_UV + NORMAL.xy * vec2(0.03, -0.03) * clamp(depth * 0.5, 0.0, 1.0);
	there = INV_PROJECTION_MATRIX * vec4(bent * 2.0 - 1.0, textureLod(depths, bent, 0.0).r, 1.0);
	float depth_bent = VERTEX.z - there.z / there.w;
	if (depth_bent < 0.0) { // something in front of the water
		bent = SCREEN_UV;
		depth_bent = depth;
	}
	vec3 seen = textureLod(screen, bent, 0.0).rgb * exp(-max(depth_bent, 0.0) * vec3(0.75, 0.36, 0.32));
	float mirror = 0.03 + 0.97 * pow(1.0 - clamp(dot(NORMAL, VIEW), 0.0, 1.0), 5.0);
	EMISSION += seen * (1.0 - foam) * (1.0 - mirror);
	ALPHA = smoothstep(0.0, 0.25, depth);
#endif
}
"

const HALO := "shader_type spatial;
render_mode unshaded, blend_add, cull_disabled, depth_draw_never, fog_disabled;
uniform float flash;

void fragment() {
	float a = max(1.0 - abs(UV.x), 0.0);
	ALBEDO = vec3(0.4, 0.5, 1.0) * a * a * a * flash * 0.9;
}
"

## Streaks that fall through a box around the camera, the box repeats in space. A drop falls about 16 cm per frame.
const RAIN := "shader_type spatial;
render_mode unshaded, cull_disabled, depth_draw_never, world_vertex_coords;
uniform vec3 box;
uniform float width;
uniform float streak;
uniform float strength;
uniform vec3 house_a;
uniform vec3 house_b;
uniform float t;
uniform vec3 air;
uniform mat4 ship_inverse;
varying float shine;

void vertex() {
	vec3 velocity = vec3(2.3, -9.5, -2.6) * (0.85 + 0.3 * UV2.x) / 60.0;
	vec3 at = VERTEX * box + velocity * t;
	at = CAMERA_POSITION_WORLD + mod(at - CAMERA_POSITION_WORLD, box) - box * 0.5;
	vec3 aboard = (ship_inverse * vec4(at, 1.0)).xyz;
	bool dry = all(greaterThan(aboard, house_a - vec3(0.25, 0.0, 0.3))) && all(lessThan(aboard, house_b + vec3(0.25, 0.1, 0.3)));
	dry = dry || (aboard.y < 0.0 && abs(aboard.x) < 2.9 && abs(aboard.z + 2.2) < 10.2);
	vec3 to_eye = CAMERA_POSITION_WORLD - at;
	float far = length(to_eye);
	vec3 down = normalize(velocity);
	vec3 side = normalize(cross(down, to_eye));
	float shown = max(width, far * 0.0011); // never much thinner than a pixel, it gets fainter instead
	shine = strength * width / shown * smoothstep(0.35, 1.2, far) * (0.6 + 0.8 * UV2.y) * smoothstep(0.5, 0.42, far / box.x);
	VERTEX = dry ? CAMERA_POSITION_WORLD : at + side * UV.x * shown + down * UV.y * streak * 0.5;
}

void fragment() {
	float across = 1.0 - UV.x * UV.x;
	ALBEDO = air * 2.4 + 0.05;
	ALPHA = clamp(shine * across * (1.0 - abs(UV.y)) * 1.6, 0.0, 1.0);
}
"

## Drops that burst on the deck, each one in a new place every few frames.
const SPLASH := "shader_type spatial;
render_mode unshaded, cull_disabled, depth_draw_never;
uniform vec3 house_a;
uniform vec3 house_b;
uniform float t;
uniform vec3 air;
varying float age;

vec2 hash(vec2 p) {
	return fract(sin(vec2(dot(p, vec2(12.71, 31.17)), dot(p, vec2(26.95, 18.33)))) * 437.585);
}

void vertex() {
	float clock = t / 15.0 + CUSTOM0.x;
	age = fract(clock);
	vec2 place = fract(VERTEX.xz + hash(vec2(mod(floor(clock), 64.0), CUSTOM0.y * 17.0)));
	vec3 at = vec3((place.x - 0.5) * 5.6, 0.0, 7.0 - 17.0 * place.y);
	bool roof = at.x < house_b.x && at.z > house_a.z && at.z < house_b.z;
	at.y = roof ? 2.38 : 0.01;
	vec3 side = normalize((inverse(MODELVIEW_MATRIX) * vec4(1.0, 0.0, 0.0, 0.0)).xyz);
	float wide = mix(0.015, 0.07, age) * (0.6 + 0.8 * CUSTOM0.z);
	VERTEX = at + side * UV.x * wide + vec3(0.0, (UV.y + 1.0) * mix(0.03, 0.014, age) * (0.6 + 0.8 * CUSTOM0.w), 0.0);
}

void fragment() {
	vec2 p = vec2(UV.x, UV.y * 0.5 + 0.5);
	float crown = 0.7 * smoothstep(0.5, 0.1, length(vec2(p.x * 0.6, p.y * 3.0))); // the foot, then five drops thrown outward
	for (float i = -2.0; i < 2.5; i++) {
		vec2 drop = vec2(0.42 * i, 0.75 - 0.12 * i * i + 0.1 * sin(i * 5.0));
		crown += smoothstep(0.19, 0.08, length((p - drop) * vec2(1.0, 0.7)));
	}
	ALBEDO = air * 2.6 + 0.06;
	ALPHA = clamp(crown, 0.0, 1.0) * (1.0 - age) * 0.6;
}
"

## A burst of soft puffs and small drops that starts again with each wave. Its flight is a formula.
const SPRAY := "shader_type spatial;
render_mode unshaded, cull_disabled, depth_draw_never, world_vertex_coords;
uniform sampler2D soft : filter_linear_mipmap;
uniform sampler2D depths : hint_depth_texture, repeat_disable, filter_nearest;
uniform vec3 origin;
uniform vec3 velocity;
uniform float start;
uniform float period;
uniform float spread;
uniform float size;
uniform float t;
uniform vec3 air;
varying float fade;
varying flat float drop;

void vertex() {
	float life = mix(0.9, 2.0, CUSTOM0.x) * mix(0.55, 1.0, step(0.6, size));
	float age = mod(t - start, period) / 60.0 - 0.3 * CUSTOM0.y * CUSTOM0.y;
	drop = step(0.5, UV2.x);
	vec3 random = VERTEX * 2.0 - 1.0;
	vec3 v = velocity * (0.35 + 0.75 * CUSTOM0.z) + random * vec3(1.0, 0.35, 1.0) * spread;
	float drag = mix(1.1, 0.35, drop);
	float way = (1.0 - exp(-drag * max(age, 0.0))) / drag;
	vec3 at = origin + random * vec3(1.6, 0.3, 1.6) * size + v * way + vec3(1.1, 0.0, -1.3) * age * age * (1.0 - drop) - vec3(0.0, mix(2.6, 4.6, drop), 0.0) * age * age;
	float f = age / life;
	fade = f > 0.0 && f < 1.0 ? smoothstep(0.0, 0.06, f) * (1.0 - f) * (1.0 - f) : 0.0;
	float radius = drop > 0.5 ? mix(0.018, 0.06, CUSTOM0.w) * mix(0.3, 1.0, step(0.6, size)) : size * mix(0.25, 1.35, sqrt(clamp(f, 0.0, 1.0))) * (0.6 + 0.8 * CUSTOM0.w);
	float turn = CUSTOM0.w * 40.0 + age * (random.x * 1.5);
	vec2 corner = mat2(vec2(cos(turn), sin(turn)), vec2(-sin(turn), cos(turn))) * UV;
	vec3 right = INV_VIEW_MATRIX[0].xyz;
	vec3 up = INV_VIEW_MATRIX[1].xyz;
	VERTEX = fade > 0.0 ? at + (right * corner.x + up * corner.y) * radius : vec3(0.0, -50.0, 0.0);
}

void fragment() {
	float a;
	if (drop > 0.5) {
		a = smoothstep(1.0, 0.5, length(UV)) * min(fade * 4.0, 1.0) * 0.9;
	} else {
		vec4 there = INV_PROJECTION_MATRIX * vec4(SCREEN_UV * 2.0 - 1.0, textureLod(depths, SCREEN_UV, 0.0).r, 1.0);
		float room = VERTEX.z - there.z / there.w;
		a = texture(soft, UV * 0.5 + 0.5).a * fade * 0.8 * smoothstep(0.0, 0.4, room / size) * smoothstep(0.25, 1.1, -VERTEX.z);
	}
	ALBEDO = air * 2.3 + 0.03;
	ALPHA = a;
}
"

const MIST := "shader_type spatial;
render_mode unshaded, cull_disabled, depth_draw_never;
uniform sampler2D noise : repeat_enable, filter_linear_mipmap;
uniform sampler2D depths : hint_depth_texture, repeat_disable, filter_nearest;
uniform float opacity;
uniform vec2 size;
uniform float seed;
uniform float t;
uniform vec3 air;

void fragment() {
	vec2 p = UV * size / 34.0 + seed;
	float n = texture(noise, p + t * vec2(0.0011, 0.0001)).r * 0.65 + texture(noise, p * 2.7 + t * vec2(0.0031, -0.0006)).r * 0.35;
	vec2 rim = smoothstep(vec2(0.0), vec2(0.3, 0.45), UV) * smoothstep(vec2(1.0), vec2(0.7, 0.55), UV);
	vec4 there = INV_PROJECTION_MATRIX * vec4(SCREEN_UV * 2.0 - 1.0, textureLod(depths, SCREEN_UV, 0.0).r, 1.0);
	float room = VERTEX.z - there.z / there.w;
	float pulse = 0.75 + 0.35 * sin(t * 0.05 + seed * 3.0);
	ALBEDO = air * 1.75;
	ALPHA = clamp(smoothstep(0.25, 0.75, n) * rim.x * rim.y * opacity * 1.7 * pulse * smoothstep(0.0, 2.5, room), 0.0, 1.0);
}
"

const BEAM := "shader_type spatial;
render_mode unshaded, blend_add, cull_back, depth_draw_never;
uniform sampler2D noise : repeat_enable, filter_linear_mipmap;
uniform float t;
varying vec3 world;
varying float along;

void vertex() {
	along = VERTEX.y / 75.0 + 0.5;
	world = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
}

void fragment() {
	float facing = clamp(dot(normalize(NORMAL), VIEW), 0.0, 1.0);
	float n = texture(noise, world.xz * 0.03 + vec2(world.y * 0.05, 0.0) + t * vec2(0.0012, 0.0007)).r;
	ALBEDO = vec3(1.0, 0.92, 0.72) * facing * facing * (0.35 + 1.1 * n) * 0.36 * pow(1.0 - along, 1.4) * smoothstep(0.0, 0.01, along);
}
"

## Drops run down in columns, each with a trail, and bend what is behind.
const GLASS := "shader_type spatial;
render_mode depth_draw_never;
uniform sampler2D screen : hint_screen_texture, repeat_disable, filter_linear;
uniform float t;
uniform vec3 air;
varying vec3 local;
varying vec3 facing;

void vertex() {
	local = VERTEX;
	facing = NORMAL;
}

vec2 hash(vec2 p) {
	return fract(sin(vec2(dot(p, vec2(127.1, 311.7)), dot(p, vec2(269.5, 183.3)))) * 437.585);
}

vec3 drops(vec2 p, float cells, float speed) {
	vec2 g = p * cells * vec2(1.0, 0.25);
	float column = floor(g.x);
	vec2 own = hash(vec2(column, cells));
	g.y += own.x * 9.0 + t * speed * (0.5 + own.y);
	vec2 cell = floor(g);
	vec2 f = fract(g);
	vec2 r = hash(cell);
	float x = f.x - 0.5 - (r.x - 0.5) * 0.5 - 0.09 * sin(f.y * 13.0 + r.y * 6.0);
	vec2 d = vec2(x, (f.y - 0.2) * 4.0);
	float radius = 0.13 + 0.15 * r.y;
	float head = smoothstep(radius, radius * 0.75, length(d));
	float trail = smoothstep(radius * 0.5, radius * 0.3, abs(x)) * step(0.2, f.y) * smoothstep(1.0, 0.3, f.y) * step(0.35, fract(f.y * 6.0 + r.x));
	return vec3(d / radius * head + vec2(x / radius, 0.0) * trail * (1.0 - head), max(head, 0.7 * trail));
}

void fragment() {
	vec2 p = abs(facing.z) > 0.5 ? local.xy : local.zy;
	vec3 wet = drops(p, 13.0, 0.011);
	vec3 small = drops(p + 3.7, 29.0, 0.004);
	wet = wet.z > 0.05 ? wet : small;
	float rim = pow(1.0 - abs(dot(NORMAL, VIEW)), 3.0);
	ALBEDO = vec3(0.25, 0.36, 0.4) * (1.0 - wet.z);
	ROUGHNESS = 0.06;
	SPECULAR = 0.8;
	EMISSION = (textureLod(screen, SCREEN_UV - wet.xy * vec2(0.03, 0.05), 0.0).rgb * 0.95 + air * 0.35 * smoothstep(0.2, 0.9, wet.y)) * wet.z;
	ALPHA = mix(mix(0.13, 0.8, rim), 0.95, wet.z);
}
"

## Water on the deck: it runs to the lower side, with foam at its edge and rings of rain drops.
const FILM := "shader_type spatial;
render_mode depth_draw_never;
uniform sampler2D noise : repeat_enable, filter_linear_mipmap;
uniform float t;
uniform vec3 air;
uniform mat4 ship_inverse;
varying vec3 local;

void vertex() {
	local = VERTEX;
}

vec2 hash(vec2 p) {
	return fract(sin(vec2(dot(p, vec2(127.1, 311.7)), dot(p, vec2(269.5, 183.3)))) * 437.585);
}

void fragment() {
	float z = local.z - 2.2;
	if (z < -3.0 && abs(local.x) > 2.9 * sqrt(max(1.0 - pow((-z - 3.0) / 9.5, 1.8), 0.0))) {
		discard;
	}
	float lean = ship_inverse[0].y * 14.0; // the lower side, from the ship's roll
	vec2 run = vec2(0.35 * sin(t * 0.026), t * 0.0045);
	float level = texture(noise, local.xz * vec2(0.23, 0.11) + run * vec2(0.5, -0.35)).r * 0.75 + texture(noise, local.xz * 0.61 - run * 0.7).r * 0.25;
	float cover = smoothstep(0.47, 0.56, level + 0.05 * lean * local.x / 2.9);
	float edge = cover * smoothstep(0.66, 0.52, level + 0.05 * lean * local.x / 2.9);
	vec2 cell = floor(local.xz * 5.0);
	float clock = t / 24.0 + hash(cell).x;
	vec2 d = fract(local.xz * 5.0) - 0.3 - 0.4 * hash(cell + floor(clock) * 3.0);
	float r = length(d);
	float ring = sin((r - fract(clock) * 0.45) * 60.0) * smoothstep(0.07, 0.0, abs(r - fract(clock) * 0.45)) * (1.0 - fract(clock));
	vec2 slope = d / max(r, 0.01) * ring * 0.35 + (vec2(texture(noise, local.xz * 0.9 + run).r, texture(noise, local.zx * 0.9 - run).r) - 0.5) * 0.35;
	NORMAL = normalize(NORMAL + (VIEW_MATRIX * vec4(slope.x, 0.0, slope.y, 0.0)).xyz);
	float foam = edge * smoothstep(0.5, 0.72, texture(noise, local.xz * 1.3 + run).r) * 0.7;
	ALBEDO = mix(vec3(0.03, 0.06, 0.07), vec3(0.75, 0.8, 0.82), foam);
	ROUGHNESS = mix(0.05, 0.8, foam);
	SPECULAR = 0.7;
	ALPHA = cover * mix(0.45, 0.8, foam);
}
"
