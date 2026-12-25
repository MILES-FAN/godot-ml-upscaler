extends Node3D
## A rainy street corner at dusk that is hard for temporal upscalers: wires, fences, leaves, neon, glass, water, particles,
## and displays whose text runs in all directions.
## Everything is made in code. All motion is a function of the frame number given to set_time().
## The shop front is the plane z = 0, the street runs along x, the camera looks to -z from the other pavement (z = 9.5).

const LAYER_STATIC := 1
const LAYER_TRANSPARENT := 2 # not seen by the reflection probe, so opaque surfaces look the same without it
const LAYER_MOVING := 4 # neither: the probe is taken once
const PATH_FRAMES := 640.0 # the camera goes from one end to the other, then back

## A 3 x 5 pixel font, one octal digit per row.
const FONT := {"A": "25755", "B": "65656", "C": "34443", "D": "65556", "E": "74647", "F": "74644", "G": "34553", "H": "55755",
	"I": "72227", "J": "11152", "K": "55655", "L": "44447", "M": "57755", "N": "65555", "O": "25552", "P": "65644", "Q": "25563",
	"R": "65655", "S": "34216", "T": "72222", "U": "55557", "V": "55552", "W": "55775", "X": "55255", "Y": "55222", "Z": "71247",
	"0": "75557", "1": "26227", "2": "61247", "3": "61216", "4": "55711", "5": "74616", "6": "34757", "7": "71122", "8": "75757",
	"9": "75716", ".": "00002", "-": "00700", ":": "02020"}
const WORDS := ["NOODLE", "RICE", "SOUP", "TEA", "EGG", "MISO", "SPICY", "SMALL", "LARGE", "HOT", "FRESH", "DAILY", "OPEN", "6.50", "8.20", "12.00", "NO.7", "WITH", "AND", "EXTRA"]

## What [method set_effects] knows.
const EFFECTS: Array[String] = ["glow", "dof", "ssr", "ssil", "exposure", "fog"]

var environment := Environment.new()
var rng := RandomNumberGenerator.new()
var noise: Image # 512 x 512, seamless
var batches: Dictionary = {} # Material -> SurfaceTool, everything added since the last _flush()
var mats: Dictionary = {}
var cube := BoxMesh.new()
var tube := CylinderMesh.new()
var ball := SphereMesh.new()
var pellet := SphereMesh.new() # for small balls
var column := CylinderMesh.new() # for thick rods

var van := Node3D.new()
var cart := Node3D.new()
var drone := Node3D.new()
var fan := Node3D.new()
var shop_fan := Node3D.new()
var sign_board := Node3D.new()
var crown := Node3D.new() # of the tree
var wheels: Array[Node3D] = []
var rotors: Array[Node3D] = []
var hologram: Node3D
var time_materials: Array[ShaderMaterial] = [] # they get the uniform t
var emitters: Array[GPUParticles3D] = []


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
	_build_ground()
	_build_shop()
	_build_upper_floor()
	_build_neighbours()
	_build_street_furniture()
	_build_foreground()
	_flush(self, LAYER_STATIC)
	_build_plants()
	_build_movers()
	_build_displays()
	if with_transparents:
		_build_transparents()
	set_time(0)


func set_time(t: float) -> void:
	var camera_x := camera_transform(t).origin.x
	# The van drives through the picture again and again, it jumps back while it is out of sight.
	van.position = Vector3(camera_x + fposmod(5.5 + 0.045 * t, 25.0) - 12.5, 0.012 * sin(t * 0.4), 4.0)
	for wheel in wheels:
		wheel.rotation.z = -van.position.x / 0.36
	cart.position = Vector3(camera_x + 0.9 + 1.7 * sin(t * 0.02), 0.0, 6.0)
	drone.position = Vector3(camera_x * 0.8 + 1.2 + 2.4 * sin(t * 0.013), 3.35 + 0.25 * sin(t * 0.031), 4.4 + 0.8 * cos(t * 0.017))
	drone.rotation = Vector3(0.08 * sin(t * 0.031), 0.4 * sin(t * 0.011), -0.16 * cos(t * 0.013))
	for i in rotors.size():
		rotors[i].rotation.y = t * (0.9 if i % 2 == 0 else -0.9) + i
	fan.rotation.z = t * 0.11
	shop_fan.rotation.y = t * 0.07
	sign_board.rotation = Vector3(0.1 * sin(t * 0.043 + 1.0), 0.0, 0.22 * sin(t * 0.055))
	crown.rotation = Vector3(0.012 * sin(t * 0.021), 0.0, 0.02 * sin(t * 0.027))
	if hologram:
		hologram.rotation.y = t * 0.012
		hologram.position.y = 4.95 + 0.06 * sin(t * 0.03)
	for m in time_materials:
		m.set_shader_parameter(&"t", float(t))


## Turns on these effects of the engine and no others, and returns what the camera needs for them. Without them the picture is
## easier to compare: glow, for one, spreads the light of the transparent things over opaque pixels.
func set_effects(on: Array[String]) -> CameraAttributes:
	environment.glow_enabled = "glow" in on
	environment.glow_intensity = 0.7
	environment.glow_hdr_threshold = 1.0
	environment.ssr_enabled = "ssr" in on # wet asphalt and pavement, tiles, dark windows; the puddles search their own
	environment.ssr_max_steps = 96
	environment.ssr_depth_tolerance = 0.3
	for m: StandardMaterial3D in [mats.asphalt, mats.pavement]: # wetter, so that there is more to see in it
		m.roughness = 0.45 if "ssr" in on else 1.0
		m.metallic_specular = 0.9 if "ssr" in on else 0.5
	environment.ssil_enabled = "ssil" in on
	environment.ssil_radius = 5.0
	environment.ssil_intensity = 3.0
	environment.volumetric_fog_enabled = "fog" in on # cones of light below the street lamps
	environment.volumetric_fog_density = 0.018
	environment.volumetric_fog_albedo = Color(0.85, 0.82, 0.88)
	environment.volumetric_fog_anisotropy = 0.3
	environment.volumetric_fog_length = 40.0
	environment.volumetric_fog_ambient_inject = 0.15
	environment.volumetric_fog_sky_affect = 0.0
	if not ("dof" in on or "exposure" in on):
		return null
	var attributes := CameraAttributesPractical.new()
	attributes.dof_blur_near_enabled = "dof" in on # the shop front is sharp, 9.5 m away
	attributes.dof_blur_near_distance = 4.0
	attributes.dof_blur_near_transition = 2.5
	attributes.dof_blur_far_enabled = "dof" in on
	attributes.dof_blur_far_distance = 13.0
	attributes.dof_blur_far_transition = 12.0
	attributes.dof_blur_amount = 0.08
	attributes.auto_exposure_enabled = "exposure" in on
	attributes.auto_exposure_scale = 0.24 # the usual brightness here, so that the picture stays as it is on average
	attributes.auto_exposure_min_sensitivity = 80.0
	attributes.auto_exposure_max_sensitivity = 480.0
	attributes.auto_exposure_speed = 1.0
	return attributes


## A smooth triangle wave: stands still at t = 0, then soon moves at a constant speed.
func camera_transform(t: float) -> Transform3D:
	var s := asin(0.99 * sin(PI * (t / PATH_FRAMES - 0.5))) / asin(0.99)
	var at := Vector3(4.6 * s, 1.62 + 0.03 * (1.0 - cos(t * 0.02)), 9.5 - 0.15 * (1.0 - cos(t * 0.01)))
	return Transform3D(Basis.from_euler(Vector3(0.075, 0.1 * s, 0.0)), at)


func restart_particles() -> void:
	for p in emitters:
		p.restart()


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
	torus.rings = 40
	torus.ring_segments = 8
	_add(torus, material, Transform3D(Basis.from_euler(angles), at))


func _quad(material: Material, at: Vector3, size: Vector2, angles := Vector3.ZERO) -> void:
	var quad := QuadMesh.new()
	quad.size = size
	_add(quad, material, Transform3D(Basis.from_euler(angles), at))


func _text(material: Material, text: String, at: Vector3, height: float, depth := 0.05, angles := Vector3.ZERO) -> void:
	var mesh := TextMesh.new()
	mesh.text = text
	mesh.font_size = 64
	mesh.pixel_size = height / 46.0 # capitals are about 46 of 64 high
	mesh.depth = depth
	_add(mesh, material, Transform3D(Basis.from_euler(angles), at))


## A cable that sags between two points.
func _cable(material: Material, a: Vector3, b: Vector3, sag: float, radius := 0.012, parts := 14) -> void:
	var last := a
	for i in range(1, parts + 1):
		var f := float(i) / parts
		var p := a.lerp(b, f) - Vector3(0, sag * 4.0 * f * (1.0 - f), 0)
		_rod(material, last, p, radius)
		last = p


## Diamond wire mesh in a rectangle that stands along x, with real wires.
func _chain_link(material: Material, corner: Vector3, size: Vector2, pitch: float, radius: float) -> void:
	var c := -size.y
	while c < size.x:
		var x0 := maxf(c, 0.0)
		var x1 := minf(c + size.y, size.x)
		if x1 - x0 > 0.01:
			_rod(material, corner + Vector3(x0, x0 - c, 0), corner + Vector3(x1, x1 - c, 0), radius)
			_rod(material, corner + Vector3(x0, size.y - x0 + c, radius), corner + Vector3(x1, size.y - x1 + c, radius), radius)
		c += pitch


## A solid of revolution around y, the profile is (radius, height) from bottom to top.
func _lathe(profile: PackedVector2Array, segments := 28) -> ArrayMesh:
	var st := SurfaceTool.new()
	st.begin(Mesh.PRIMITIVE_TRIANGLES)
	for i in profile.size() - 1:
		for s in segments:
			for corner: Vector2i in [Vector2i(0, 0), Vector2i(1, 0), Vector2i(1, 1), Vector2i(0, 0), Vector2i(1, 1), Vector2i(0, 1)]:
				var p := profile[i + corner.x]
				var angle := TAU * ((s + corner.y) % segments) / segments
				var v := Vector3(p.x * cos(angle), p.y, p.x * sin(angle))
				st.set_smooth_group(0)
				st.set_uv(Vector2(v.x, v.y))
				st.add_vertex(v)
	st.generate_normals()
	st.generate_tangents()
	st.index() # _add() loses a mesh without an index next to one that has it
	return st.commit()


## A flat outline in xy (counterclockwise), made thick along z.
func _extrude(points: PackedVector2Array, depth: float) -> ArrayMesh:
	var st := SurfaceTool.new()
	st.begin(Mesh.PRIMITIVE_TRIANGLES)
	st.set_smooth_group(-1)
	var h := Vector3(0, 0, depth * 0.5)
	var put := func(p: Vector3) -> void:
		st.set_uv(Vector2(p.x, p.y))
		st.add_vertex(p)
	var order := Geometry2D.triangulate_polygon(points)
	for i in range(0, order.size(), 3):
		var tri: Array[Vector3] = []
		for k in 3:
			tri.append(Vector3(points[order[i + k]].x, points[order[i + k]].y, 0))
		if (tri[1] - tri[0]).cross(tri[2] - tri[0]).z > 0.0: # front faces are clockwise
			tri.reverse()
		for p in tri:
			put.call(p + h)
		for k: int in [2, 1, 0]:
			put.call(tri[k] - h)
	for i in points.size():
		var next := points[(i + 1) % points.size()]
		var a := Vector3(points[i].x, points[i].y, 0)
		var b := Vector3(next.x, next.y, 0)
		for p: Vector3 in [a + h, b + h, b - h, a + h, b - h, a - h]:
			put.call(p)
	st.generate_normals()
	st.generate_tangents()
	st.index() # see _lathe()
	return st.commit()


func _multi(mesh: Mesh, material: Material, transforms: Array[Transform3D], colors: Array[Color], parent: Node3D, layer: int) -> void:
	var multi := MultiMesh.new()
	multi.transform_format = MultiMesh.TRANSFORM_3D
	multi.use_colors = true
	multi.mesh = mesh
	multi.instance_count = transforms.size()
	for i in transforms.size():
		multi.set_instance_transform(i, transforms[i])
		multi.set_instance_color(i, colors[i])
	var instance := MultiMeshInstance3D.new()
	instance.multimesh = multi
	instance.material_override = material
	instance.layers = layer
	parent.add_child(instance)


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


## Bricks, tiles, slabs: cells with a gap between them, noise on top, with normal and roughness maps, mapped in world space.
func _tiled(cells: Vector2i, gap: int, meters: Vector2, colors: Array[Color], joint: Color, shift: bool, rough: Vector2, grain: float, bump := 5.0) -> StandardMaterial3D:
	const N := 512
	var albedo := Image.create_empty(N, N, false, Image.FORMAT_RGB8)
	var height := Image.create_empty(N, N, false, Image.FORMAT_L8)
	albedo.fill(joint)
	var cell := Vector2i(N / cells.x, N / cells.y)
	for y in cells.y:
		var odd := shift and y % 2 == 1
		for x in range(-1 if odd else 0, cells.x):
			var column := posmod(x, cells.x)
			var color := colors[(column * 7 + y * 13 + (column * y) % 5) % colors.size()]
			color = color.lightened(0.12 * absf(sin(column * 12.9 + y * 78.2)))
			var rect := Rect2i(x * cell.x + (cell.x / 2 if odd else 0), y * cell.y, cell.x - gap, cell.y - gap)
			albedo.fill_rect(rect, color)
			height.fill_rect(rect, Color(0.55, 0.55, 0.55))
			height.fill_rect(rect.grow(-2), Color(0.8, 0.8, 0.8))
	var a := albedo.get_data()
	var h := height.get_data()
	var n := noise.get_data()
	var r := PackedByteArray()
	r.resize(N * N)
	for i in N * N:
		var v := n[i] / 255.0
		var k := 1.0 - grain * v
		a[3 * i] = int(a[3 * i] * k)
		a[3 * i + 1] = int(a[3 * i + 1] * k)
		a[3 * i + 2] = int(a[3 * i + 2] * k)
		r[i] = int(255.0 * lerpf(rough.x, rough.y, v if h[i] > 100 else 1.0))
		h[i] = int(h[i] * (1.0 - 0.25 * grain * v))
	var normal := Image.create_from_data(N, N, false, Image.FORMAT_L8, h)
	normal.convert(Image.FORMAT_RGBA8)
	normal.bump_map_to_normal_map(bump)
	var m := _plain(Color.WHITE, 1.0)
	m.albedo_texture = _texture(Image.create_from_data(N, N, false, Image.FORMAT_RGB8, a))
	m.roughness_texture = _texture(Image.create_from_data(N, N, false, Image.FORMAT_L8, r))
	m.normal_enabled = true
	m.normal_texture = _texture(normal)
	m.uv1_triplanar = true
	m.uv1_world_triplanar = true
	m.uv1_triplanar_sharpness = 8.0
	m.uv1_scale = Vector3(1.0 / meters.x, 1.0 / meters.y, 1.0 / meters.x)
	m.texture_filter = BaseMaterial3D.TEXTURE_FILTER_LINEAR_WITH_MIPMAPS_ANISOTROPIC
	return m


func _write(image: Image, text: String, at: Vector2i, size: int, color: Color) -> void:
	for i in text.length():
		var rows: String = FONT.get(text[i], "00000")
		for y in 5:
			for x in 3:
				if (rows.unicode_at(y) - 48) & (4 >> x):
					image.fill_rect(Rect2i(at.x + (i * 4 + x) * size, at.y + y * size, size, size), color)


## A printed sheet: a title, then small lines of text.
func _print(size: Vector2i, paper: Color, ink: Color, title: String, title_size: int, glow := 0.0) -> StandardMaterial3D:
	var image := Image.create_empty(size.x, size.y, false, Image.FORMAT_RGB8)
	image.fill(paper)
	image.fill_rect(Rect2i(0, 0, size.x, title_size * 5 + 24), ink)
	_write(image, title, Vector2i(12, 12), title_size, paper)
	var y := title_size * 5 + 36
	while y < size.y - 12:
		var x := 12
		while x < size.x - 60:
			var word: String = WORDS[rng.randi() % WORDS.size()]
			_write(image, word, Vector2i(x, y), 2, ink)
			x += word.length() * 8 + 8
		y += 16
		if rng.randf() < 0.15:
			image.fill_rect(Rect2i(12, y, size.x - 24, 2), ink)
			y += 8
	var m := _plain(Color.WHITE, 0.35)
	m.albedo_texture = _texture(image)
	m.texture_filter = BaseMaterial3D.TEXTURE_FILTER_LINEAR_WITH_MIPMAPS_ANISOTROPIC
	if glow > 0.0:
		m.emission_enabled = true
		m.emission_texture = m.albedo_texture
		m.emission_energy_multiplier = glow
	return m


## Rows of coloured cells, for the vending machine and for windows of far houses.
func _cells(size: Vector2i, cell: Vector2i, inner: Rect2i, back: Color, colors: Array[Color]) -> Image:
	var image := Image.create_empty(size.x, size.y, false, Image.FORMAT_RGB8)
	image.fill(back)
	for y in size.y / cell.y:
		for x in size.x / cell.x:
			image.fill_rect(Rect2i(Vector2i(x, y) * cell + inner.position, inner.size), colors[rng.randi() % colors.size()])
	return image


func _make_materials() -> void:
	var generator := FastNoiseLite.new()
	generator.seed = 3
	generator.frequency = 0.02
	generator.fractal_octaves = 5
	noise = generator.get_seamless_image(512, 512)
	noise.convert(Image.FORMAT_L8)

	mats.brick = _tiled(Vector2i(8, 16), 4, Vector2(1.9, 1.3), [Color(0.56, 0.25, 0.17), Color(0.47, 0.2, 0.14), Color(0.62, 0.32, 0.22), Color(0.4, 0.19, 0.15)], Color(0.42, 0.39, 0.36), true, Vector2(0.55, 0.95), 0.5)
	mats.tile = _tiled(Vector2i(8, 8), 4, Vector2(1.6, 1.6), [Color(0.12, 0.38, 0.4), Color(0.16, 0.45, 0.45), Color(0.1, 0.32, 0.37)], Color(0.55, 0.55, 0.5), false, Vector2(0.08, 0.35), 0.35)
	mats.white_tile = _tiled(Vector2i(8, 16), 3, Vector2(1.6, 1.6), [Color(0.85, 0.83, 0.76), Color(0.8, 0.79, 0.73)], Color(0.35, 0.33, 0.3), true, Vector2(0.1, 0.3), 0.15)
	mats.pavement = _tiled(Vector2i(4, 4), 5, Vector2(2.0, 2.0), [Color(0.4, 0.39, 0.4), Color(0.34, 0.34, 0.36), Color(0.45, 0.43, 0.42)], Color(0.14, 0.14, 0.15), true, Vector2(0.15, 0.7), 0.5)
	mats.asphalt = _tiled(Vector2i(1, 1), 0, Vector2(3.0, 3.0), [Color(0.17, 0.175, 0.19)], Color.BLACK, false, Vector2(0.1, 0.62), 0.6, 9.0)
	mats.concrete = _tiled(Vector2i(2, 2), 3, Vector2(4.0, 4.0), [Color(0.47, 0.46, 0.45), Color(0.43, 0.43, 0.43)], Color(0.2, 0.2, 0.2), false, Vector2(0.6, 0.95), 0.45)
	mats.shutter = _tiled(Vector2i(1, 32), 5, Vector2(2.0, 3.2), [Color(0.5, 0.55, 0.6)], Color(0.12, 0.13, 0.15), false, Vector2(0.25, 0.6), 0.4)
	mats.shutter.metallic = 0.7

	mats.dark = _plain(Color(0.05, 0.055, 0.065), 0.45, 0.3)
	mats.steel = _plain(Color(0.62, 0.64, 0.67), 0.28, 1.0)
	mats.chrome = _plain(Color(0.9, 0.9, 0.92), 0.06, 1.0)
	mats.wire = _plain(Color(0.7, 0.72, 0.74), 0.4, 0.6)
	mats.wood = _plain(Color(0.3, 0.19, 0.12), 0.55)
	mats.red = _plain(Color(0.7, 0.07, 0.06), 0.3)
	mats.cream = _plain(Color(0.88, 0.82, 0.68), 0.5)
	mats.green = _plain(Color(0.08, 0.24, 0.17), 0.35, 0.2)
	mats.yellow = _plain(Color(0.9, 0.62, 0.08), 0.35)
	mats.rubber = _plain(Color(0.03, 0.03, 0.03), 0.85)
	mats.paint = _plain(Color(0.86, 0.87, 0.88), 0.25, 0.1)
	mats.stripe = _plain(Color(0.75, 0.75, 0.72), 0.5)
	mats.black_glass = _plain(Color(0.02, 0.025, 0.035), 0.05, 0.2)
	mats.neon_pink = _glow(Color(1.0, 0.04, 0.3), 1.9)
	mats.neon_cyan = _glow(Color(0.03, 0.7, 1.0), 1.6)
	mats.neon_green = _glow(Color(0.06, 1.0, 0.2), 1.5)
	mats.neon_orange = _glow(Color(1.0, 0.3, 0.02), 2.0)
	mats.lamp = _glow(Color(1.0, 0.8, 0.5), 6.0)
	mats.tube = _glow(Color(0.85, 0.95, 1.0), 4.0)
	mats.tail = _glow(Color(1.0, 0.05, 0.03), 2.5)


# --- The opaque world -------------------------------------------------------------------------------------------------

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
	var sky := ShaderMaterial.new()
	sky.shader = Shader.new()
	sky.shader.code = SKY
	sky.set_shader_parameter(&"noise", _texture(noise.duplicate()))
	environment.sky = Sky.new()
	environment.sky.sky_material = sky
	environment.sky.process_mode = Sky.PROCESS_MODE_QUALITY
	environment.background_mode = Environment.BG_SKY
	environment.ambient_light_source = Environment.AMBIENT_SOURCE_SKY
	environment.ambient_light_energy = 0.9
	environment.tonemap_mode = Environment.TONE_MAPPER_ACES
	environment.tonemap_exposure = 1.15
	environment.tonemap_white = 5.0
	environment.ssao_enabled = true
	environment.ssao_radius = 0.6
	environment.ssao_intensity = 1.6
	environment.fog_enabled = true
	environment.fog_light_color = Color(0.5, 0.36, 0.45)
	environment.fog_density = 0.006
	environment.fog_sky_affect = 0.0
	var world := WorldEnvironment.new()
	world.environment = environment
	add_child(world)

	var sun := DirectionalLight3D.new() # the last light of the evening, from behind the camera
	sun.rotation_degrees = Vector3(-34, 38, 0)
	sun.directional_shadow_max_distance = 45.0
	sun.directional_shadow_mode = DirectionalLight3D.SHADOW_PARALLEL_2_SPLITS
	add_child(_light(sun, Vector3.ZERO, Color(1.0, 0.74, 0.6), 0.55, 0.0, true))
	add_child(_light(OmniLight3D.new(), Vector3(-3.2, 2.45, -1.7), Color(1.0, 0.75, 0.45), 3.0, 7.0, true))
	add_child(_light(OmniLight3D.new(), Vector3(1.0, 2.45, -1.9), Color(1.0, 0.75, 0.45), 2.5, 6.0))
	add_child(_light(OmniLight3D.new(), Vector3(-3.3, 3.9, 1.0), Color(1.0, 0.15, 0.45), 2.0, 6.5))
	add_child(_light(OmniLight3D.new(), Vector3(0.9, 4.6, 1.6), Color(0.15, 0.8, 1.0), 1.6, 5.0)) # below the hologram
	add_child(_light(OmniLight3D.new(), Vector3(-10.2, 3.6, 1.6), Color(0.3, 1.0, 0.4), 2.0, 6.0))
	add_child(_light(OmniLight3D.new(), Vector3(13.0, 2.7, -1.6), Color(0.85, 0.93, 1.0), 3.5, 8.0, true))
	for x: float in [-6.6, 8.2]:
		var lamp := SpotLight3D.new()
		lamp.rotation_degrees.x = -90
		lamp.spot_angle = 62.0
		lamp.spot_attenuation = 0.7
		add_child(_light(lamp, Vector3(x, 4.95, 3.3), Color(1.0, 0.78, 0.5), 9.0, 9.0, x < 0.0))

	var probe := ReflectionProbe.new()
	probe.size = Vector3(44, 14, 16)
	probe.position = Vector3(1, 4, 4.5)
	probe.origin_offset = Vector3(0, -2.2, 0)
	probe.box_projection = true
	probe.cull_mask = LAYER_STATIC
	probe.update_mode = ReflectionProbe.UPDATE_ONCE
	probe.ambient_mode = ReflectionProbe.AMBIENT_DISABLED
	add_child(probe)
	_take_again(probe)


## The first frames are drawn with stand-in shaders that round differently until the final ones are compiled,
## and the probe would keep that. So take it once more, with the final ones.
func _take_again(probe: ReflectionProbe) -> void:
	for i in 40:
		await RenderingServer.frame_post_draw
	probe.update_mode = ReflectionProbe.UPDATE_ONCE


func _build_ground() -> void:
	_span(mats.asphalt, Vector3(-40, -0.2, 2.5), Vector3(40, 0, 7.2))
	_span(mats.pavement, Vector3(-40, -0.2, -14), Vector3(40, 0.15, 2.38))
	_span(mats.concrete, Vector3(-40, -0.2, 2.38), Vector3(40, 0.16, 2.5))
	_span(mats.pavement, Vector3(-40, -0.2, 7.2), Vector3(40, 0.15, 14))
	_span(mats.asphalt, Vector3(-90, -0.3, -90), Vector3(90, 0.0, -14))
	for i in 14:
		_span(mats.stripe, Vector3(-20 + 3.0 * i, 0, 4.9), Vector3(-18.6 + 3.0 * i, 0.004, 5.02))
	for i in 7: # zebra crossing
		_span(mats.stripe, Vector3(6.3 + 0.75 * i, 0, 2.7), Vector3(6.7 + 0.75 * i, 0.004, 7.0))
	_ring(mats.steel, Vector3(-1.4, 0.004, 5.6), 0.34, 0.02, Vector3.ZERO) # manhole
	for i in 7:
		_span(mats.dark, Vector3(-1.68, 0, 5.36 + 0.08 * i), Vector3(-1.12, 0.006, 5.39 + 0.08 * i))


func _build_shop() -> void:
	var brick: Material = mats.brick
	# The wall with openings for the window (-5.5..1.5), the door (2..3.1) and the shutter (3.8..6.6).
	for pier: Vector2 in [Vector2(-7, -5.5), Vector2(1.5, 2.0), Vector2(3.1, 3.8), Vector2(6.6, 7)]:
		_span(brick, Vector3(pier.x, 0, -0.3), Vector3(pier.y, 3, 0))
	_span(brick, Vector3(-5.5, 0, -0.3), Vector3(1.5, 0.62, 0))
	_span(mats.wood, Vector3(-5.55, 0.62, -0.35), Vector3(1.55, 0.68, 0.08))
	_span(brick, Vector3(-7, 3, -0.3), Vector3(7, 7, 0))
	_span(brick, Vector3(-7, 0, -9), Vector3(-6.7, 7, -0.3))
	_span(brick, Vector3(6.7, 0, -9), Vector3(7, 7, -0.3))
	_span(mats.concrete, Vector3(-7.1, 7, -9), Vector3(7.1, 7.18, 0.12))
	_span(mats.concrete, Vector3(-7.05, 3.02, 0), Vector3(7.05, 3.16, 0.1))
	_span(mats.shutter, Vector3(3.8, 0.1, -0.2), Vector3(6.6, 3, -0.12))
	for x: float in [-5.5, -3.17, -0.83, 1.5]: # window frame
		_span(mats.dark, Vector3(x - 0.04, 0.68, -0.14), Vector3(x + 0.04, 3, -0.02))
	_span(mats.dark, Vector3(-5.5, 2.42, -0.12), Vector3(1.5, 2.47, -0.04))
	for x: float in [2.0, 3.1]:
		_span(mats.dark, Vector3(x - 0.05, 0.1, -0.16), Vector3(x + 0.05, 3, 0.0))
	_span(mats.dark, Vector3(2, 0.15, -0.12), Vector3(3.1, 0.4, -0.06))
	_rod(mats.chrome, Vector3(2.2, 0.9, 0.05), Vector3(2.2, 1.7, 0.05), 0.02)

	# The room.
	_span(mats.white_tile, Vector3(-6, 0, -4.6), Vector3(3.8, 3.1, -4.4))
	_span(mats.white_tile, Vector3(-5.8, 0, -4.4), Vector3(-5.5, 3.1, -0.3))
	_span(mats.white_tile, Vector3(3.3, 0, -4.4), Vector3(3.6, 3.1, -0.3))
	_span(mats.cream, Vector3(-5.8, 2.95, -4.4), Vector3(3.6, 3.0, -0.3))
	for i in 24: # chequered floor
		for j in 11:
			_span(mats.red if (i + j) % 2 else mats.cream, Vector3(-5.6 + 0.38 * i, 0.15, -4.4 + 0.38 * j), Vector3(-5.22 + 0.38 * i, 0.17, -4.02 + 0.38 * j))
	_span(mats.wood, Vector3(-5.0, 0.17, -2.7), Vector3(1.6, 1.12, -2.3))
	_span(mats.black_glass, Vector3(-5.1, 1.12, -2.8), Vector3(1.7, 1.17, -2.1))
	for i in 8:
		var x := -4.6 + 0.8 * i
		_rod(mats.chrome, Vector3(x, 0.17, -1.6), Vector3(x, 0.8, -1.6), 0.025)
		_rod(mats.red, Vector3(x, 0.8, -1.6), Vector3(x, 0.88, -1.6), 0.18)
		_rod(mats.dark, Vector3(x + 0.1, 3, -2.3), Vector3(x + 0.1, 2.3, -2.3), 0.008)
		_ball(mats.lamp, Vector3(x + 0.1, 2.2, -2.3), 0.09)
		_rod(mats.green, Vector3(x + 0.1, 2.24, -2.3), Vector3(x + 0.1, 2.34, -2.3), 0.16)
	var bowl := _lathe(PackedVector2Array([Vector2(0.05, 0), Vector2(0.06, 0.02), Vector2(0.12, 0.05), Vector2(0.15, 0.11), Vector2(0.14, 0.11), Vector2(0.1, 0.05), Vector2(0, 0.04)]))
	for shelf in 3:
		var y := 1.35 + 0.48 * shelf
		_span(mats.wood, Vector3(-5.3, y, -4.4), Vector3(-1.4, y + 0.04, -4.1))
		for i in 18:
			var at := Vector3(-5.1 + 0.21 * i, y + 0.04, -4.25)
			if rng.randf() < 0.5:
				_add(bowl, [mats.red, mats.cream, mats.steel][rng.randi() % 3], Transform3D(Basis(), at))
			else:
				var h := rng.randf_range(0.16, 0.32)
				_rod([mats.green, mats.yellow, mats.dark, mats.red][rng.randi() % 4], at, at + Vector3(0, h, 0), rng.randf_range(0.03, 0.06))
	for i in 5:
		_add(bowl, mats.cream if i % 2 else mats.red, Transform3D(Basis(), Vector3(-4.4 + 1.3 * i, 1.17, -2.3)))
	for i in 3: # menu boards
		_quad(_print(Vector2i(256, 256), Color(0.06, 0.07, 0.08), Color(0.95, 0.85, 0.6), ["MENU", "SOUPS", "DRINKS"][i], 8, 0.9), Vector3(-0.6 + 1.35 * i, 2.1, -4.38), Vector2(1.2, 1.2))
	for i in 9: # noren, the short curtain in the door
		_box(mats.red if i % 3 else mats.cream, Vector3(2.12 + 0.11 * i, 2.62, -0.2), Vector3(0.1, 0.6, 0.01), Vector3(0, 0.25 * sin(i * 2.0), 0))

	# The awning, its stripes run down.
	for i in 24:
		_box(mats.red if i % 2 else mats.cream, Vector3(-5.6 + 0.31 * i, 2.98, 0.6), Vector3(0.31, 0.03, 1.3), Vector3(0.3, 0, 0))
		_box(mats.red if i % 2 else mats.cream, Vector3(-5.6 + 0.31 * i, 2.7, 1.215), Vector3(0.31, 0.2, 0.015))
	# Neon.
	_text(mats.neon_pink, "NOODLE BAR", Vector3(-3.3, 3.75, 0.2), 0.62)
	for y: float in [3.32, 4.18]:
		_rod(mats.neon_cyan, Vector3(-6.1, y, 0.15), Vector3(-0.5, y, 0.15), 0.022)
	for x: float in [-6.1, -0.5]:
		_rod(mats.neon_cyan, Vector3(x, 3.32, 0.15), Vector3(x, 4.18, 0.15), 0.022)
	_text(mats.neon_orange, "OPEN", Vector3(2.55, 3.45, 0.08), 0.26, 0.03)
	_ring(mats.neon_green, Vector3(5.2, 3.75, 0.1), 0.42, 0.02)
	_ring(mats.neon_orange, Vector3(5.2, 3.75, 0.1), 0.34, 0.012)
	_text(mats.neon_green, "24H", Vector3(5.2, 3.75, 0.1), 0.24, 0.03)
	_text(mats.dark, "GARAGE No. 7", Vector3(5.2, 2.0, -0.11), 0.2, 0.01)


func _build_upper_floor() -> void:
	var blinds := _tiled(Vector2i(1, 32), 6, Vector2(1.0, 1.1), [Color(0.95, 0.8, 0.55)], Color(0.35, 0.22, 0.1), false, Vector2(0.6, 0.9), 0.2)
	blinds.emission_enabled = true
	blinds.emission_texture = blinds.albedo_texture
	blinds.emission_energy_multiplier = 0.9
	var rooms: Array[Material] = [blinds, _glow(Color(1.0, 0.72, 0.4), 0.9), mats.black_glass, blinds, mats.black_glass]
	var at_x: Array[float] = [-6.2, -4.5, -2.8, -1.1, 0.7]
	for i in 5:
		var x := at_x[i]
		_span(rooms[i], Vector3(x - 0.5, 4.7, -0.01), Vector3(x + 0.5, 6.2, 0.02))
		for dx: float in [-0.52, 0.0, 0.52]:
			_span(mats.cream, Vector3(x + dx - 0.03, 4.65, 0), Vector3(x + dx + 0.03, 6.25, 0.07))
		for y: float in [4.66, 5.45, 6.24]:
			_span(mats.cream, Vector3(x - 0.55, y - 0.03, 0), Vector3(x + 0.55, y + 0.03, 0.07))
		_span(mats.concrete, Vector3(x - 0.65, 4.5, 0), Vector3(x + 0.65, 4.62, 0.2))
	# The large ventilator: ring, guard wires, its blades are a mover.
	_ring(mats.steel, Vector3(2.7, 5.4, 0.2), 0.78, 0.06)
	for i in 4:
		_ring(mats.wire, Vector3(2.7, 5.4, 0.34), 0.18 + 0.17 * i, 0.007)
	for i in 6:
		var d := Vector3(cos(i * PI / 6), sin(i * PI / 6), 0) * 0.78
		_rod(mats.wire, Vector3(2.7, 5.4, 0.34) - d, Vector3(2.7, 5.4, 0.34) + d, 0.007)
	_rod(mats.rubber, Vector3(2.7, 5.4, -0.02), Vector3(2.7, 5.4, 0.03), 0.76)
	# Fire escape.
	for z: float in [0.15, 0.55, 0.95]:
		_rod(mats.dark, Vector3(3.8, 4.45, z), Vector3(6.8, 4.45, z), 0.025)
	for i in 31:
		_rod(mats.dark, Vector3(3.8 + 0.1 * i, 4.46, 0.02), Vector3(3.8 + 0.1 * i, 4.46, 1.0), 0.01)
		_rod(mats.dark, Vector3(3.8 + 0.1 * i, 4.45, 1.0), Vector3(3.8 + 0.1 * i, 5.4, 1.0), 0.009)
	_rod(mats.dark, Vector3(3.8, 5.4, 1.0), Vector3(6.8, 5.4, 1.0), 0.022)
	for x: float in [4.4, 4.8]:
		_rod(mats.dark, Vector3(x, 4.45, 0.75), Vector3(x + 1.6, 7.3, 0.25), 0.02)
	for i in 12:
		var p := Vector3(4.4, 4.45, 0.75).lerp(Vector3(6.0, 7.3, 0.25), i / 11.0)
		_rod(mats.dark, p, p + Vector3(0.4, 0, 0), 0.012)
	_span(mats.green, Vector3(5.6, 4.5, -0.02), Vector3(6.5, 6.4, 0.04))
	# Pipes and air conditioners.
	for x: float in [-6.85, 1.75, 3.45]:
		_rod(mats.green, Vector3(x, 0.15, 0.08), Vector3(x, 7.0, 0.08), 0.05)
	for p: Vector3 in [Vector3(-3.65, 5.0, 0.25), Vector3(1.6, 6.3, 0.25)]:
		_box(mats.cream, p, Vector3(0.75, 0.5, 0.4))
		for i in 9:
			_box(mats.dark, p + Vector3(0, -0.2 + 0.05 * i, 0.2), Vector3(0.62, 0.014, 0.02))
	# Roof: water tank, antennas, railing.
	_rod(mats.wood, Vector3(-4.6, 7.9, -3), Vector3(-4.6, 9.5, -3), 0.85)
	for i in 4:
		_ring(mats.dark, Vector3(-4.6, 8.1 + 0.4 * i, -3), 0.86, 0.02, Vector3.ZERO)
		_rod(mats.dark, Vector3(-5.1 + i % 2, 7.1, -3.5 + i / 2), Vector3(-5.1 + i % 2, 7.9, -3.5 + i / 2), 0.04)
	for x: float in [-1.8, 0.4, 4.9]:
		_rod(mats.wire, Vector3(x, 7.1, -1), Vector3(x, 10.0, -1), 0.02)
		for i in 7:
			_rod(mats.wire, Vector3(x - 0.55 + 0.04 * i, 8.4 + 0.22 * i, -1), Vector3(x + 0.55 - 0.04 * i, 8.4 + 0.22 * i, -1), 0.01)
	for i in 29:
		_rod(mats.wire, Vector3(-7 + 0.5 * i, 7.18, 0), Vector3(-7 + 0.5 * i, 7.75, 0), 0.012)
	for y: float in [7.45, 7.75]:
		_rod(mats.wire, Vector3(-7, y, 0), Vector3(7, y, 0), 0.014)


func _build_neighbours() -> void:
	# Left: a hotel with glossy tiles.
	_span(mats.tile, Vector3(-24, 0, -9), Vector3(-10, 9.5, -0.5))
	_span(mats.concrete, Vector3(-24.1, 9.5, -9), Vector3(-9.9, 9.75, -0.3))
	var warm := _glow(Color(1.0, 0.7, 0.4), 0.8)
	for i in 6:
		for floor_y: float in [1.2, 4.2, 6.9]:
			var x := -11.9 - 1.9 * i
			_span(warm if rng.randf() < 0.45 else mats.black_glass, Vector3(x - 0.55, floor_y, -0.5), Vector3(x + 0.55, floor_y + 1.6, -0.47))
			for dx: float in [-0.57, 0.0, 0.57]:
				_span(mats.cream, Vector3(x + dx - 0.03, floor_y, -0.5), Vector3(x + dx + 0.03, floor_y + 1.6, -0.42))
			_span(mats.concrete, Vector3(x - 0.7, floor_y - 0.12, -0.5), Vector3(x + 0.7, floor_y, -0.3))
	_box(mats.dark, Vector3(-10.35, 4.3, 0.15), Vector3(0.16, 3.7, 0.85))
	for i in 5:
		_text(mats.neon_green, "HOTEL"[i], Vector3(-10.25, 5.65 - 0.68 * i, 0.15), 0.46, 0.05, Vector3(0, PI / 2, 0))
	# Right: concrete, with an open workshop on the ground floor (10.5..15.5) and a scaffold.
	_span(mats.concrete, Vector3(10, 0, -0.5), Vector3(10.5, 3.2, 0))
	_span(mats.concrete, Vector3(15.5, 0, -0.5), Vector3(26, 3.2, 0))
	_span(mats.concrete, Vector3(10, 3.2, -9), Vector3(26, 10.5, 0))
	_span(mats.white_tile, Vector3(10.2, 0, -5), Vector3(15.8, 3.2, -4.8))
	_span(mats.concrete, Vector3(10, 0, -5), Vector3(10.4, 3.2, -0.5))
	_span(mats.concrete, Vector3(15.6, 0, -5), Vector3(16, 3.2, -0.5))
	for x: float in [11.7, 14.2]:
		_box(mats.tube, Vector3(x, 3.1, -1.8), Vector3(0.08, 0.06, 2.2))
	_span(mats.wood, Vector3(11.0, 0.95, -1.3), Vector3(13.0, 1.05, -0.5))
	for x: float in [11.1, 12.9]:
		_span(mats.dark, Vector3(x - 0.05, 0.15, -1.2), Vector3(x + 0.05, 0.95, -0.6))
	for i in 4:
		_ring(mats.rubber, Vector3(14.6, 0.28 + 0.24 * i, -1.2), 0.32, 0.12, Vector3(0, 0, 0.04 * i))
	for i in 26: # tools on the wall
		_box([mats.red, mats.steel, mats.yellow, mats.steel][i % 4], Vector3(10.9 + 0.17 * i, 1.7 + 0.6 * (i % 2), -4.75), Vector3(0.05, rng.randf_range(0.2, 0.45), 0.04))
	for i in 5:
		for floor_y: float in [4.2, 7.2]:
			_span(warm if rng.randf() < 0.3 else mats.black_glass, Vector3(10.7 + 1.8 * i, floor_y, 0), Vector3(11.9 + 1.8 * i, floor_y + 1.7, 0.03))
	_quad(_print(Vector2i(512, 256), Color(0.93, 0.9, 0.82), Color(0.1, 0.12, 0.3), "FRESH EVERY DAY", 8, 0.55), Vector3(13, 6.65, 1.35), Vector2(5.0, 2.5))
	_box(mats.dark, Vector3(13, 6.65, 1.3), Vector3(5.2, 2.7, 0.06))
	for x in 5:
		for z: float in [0.25, 1.2]:
			_rod(mats.wire, Vector3(10.2 + 1.8 * x, 0.15, z), Vector3(10.2 + 1.8 * x, 9.5, z), 0.024)
		for y in 4:
			_rod(mats.wire, Vector3(10.2 + 1.8 * x, 3.2 + 2.0 * y, 0.25), Vector3(10.2 + 1.8 * x, 3.2 + 2.0 * y, 1.2), 0.02)
			if x < 4:
				_rod(mats.wire, Vector3(10.2 + 1.8 * x, 3.2 + 2.0 * y, 1.2), Vector3(12.0 + 1.8 * x, 3.2 + 2.0 * y, 1.2), 0.02)
				_rod(mats.wire, Vector3(10.2 + 1.8 * x, 4.2 + 2.0 * y, 1.2), Vector3(12.0 + 1.8 * x, 4.2 + 2.0 * y, 1.2), 0.016)
				_box(mats.wood, Vector3(11.1 + 1.8 * x, 3.24 + 2.0 * y, 0.72), Vector3(1.76, 0.04, 0.8))
				if (x + y) % 2 == 0:
					_rod(mats.wire, Vector3(10.2 + 1.8 * x, 3.2 + 2.0 * y, 1.22), Vector3(12.0 + 1.8 * x, 5.2 + 2.0 * y, 1.22), 0.016)
	# The two alleys: wire mesh gates, things behind them, small lamps.
	for x0: float in [-10.0, 7.0]:
		_chain_link(mats.wire, Vector3(x0, 0.2, -0.4), Vector2(3.0, 2.5), 0.13, 0.006)
		for x: float in [0.03, 1.5, 2.97]:
			_rod(mats.steel, Vector3(x0 + x, 0.1, -0.4), Vector3(x0 + x, 2.8, -0.4), 0.03)
		for y: float in [0.2, 2.7]:
			_rod(mats.steel, Vector3(x0, y, -0.4), Vector3(x0 + 3, y, -0.4), 0.025)
		for i in 5:
			_box([mats.yellow, mats.wood, mats.green][i % 3], Vector3(x0 + 0.6 + 0.45 * i, 0.5 + 0.3 * (i % 2), -2.5 - 0.7 * i), Vector3(0.6, 0.7 + 0.6 * (i % 2), 0.6), Vector3(0, 0.4 * i, 0))
		_box(mats.lamp, Vector3(x0 + 0.25, 3.1, -4), Vector3(0.12, 0.2, 0.25))
	# The city behind.
	var lit: Array[Color] = [Color(0.02, 0.025, 0.04), Color(0.02, 0.025, 0.04), Color(0.03, 0.03, 0.05), Color(1.0, 0.75, 0.42), Color(0.75, 0.85, 1.0), Color(1.0, 0.6, 0.3)]
	var tower := _plain(Color(0.2, 0.19, 0.25), 0.6)
	tower.emission_enabled = true
	tower.emission_texture = _texture(_cells(Vector2i(256, 256), Vector2i(16, 16), Rect2i(4, 3, 8, 9), Color(0.005, 0.005, 0.01), lit))
	tower.emission_energy_multiplier = 1.1
	tower.uv1_triplanar = true
	tower.uv1_world_triplanar = true
	tower.uv1_scale = Vector3.ONE / 32.0
	tower.texture_filter = BaseMaterial3D.TEXTURE_FILTER_LINEAR_WITH_MIPMAPS_ANISOTROPIC
	for i in 22:
		var h := rng.randf_range(16, 46)
		var at := Vector3(-78 + 7.4 * i, h * 0.5 - 0.3, rng.randf_range(-75, -42))
		_box(tower, at, Vector3(rng.randf_range(6, 11), h, 9))
		if i % 3 == 0:
			_rod(mats.dark, at + Vector3(0, h * 0.5, 0), at + Vector3(0, h * 0.5 + 6, 0), 0.12)
			_ball(mats.tail, at + Vector3(0, h * 0.5 + 6, 0), 0.25)


func _build_street_furniture() -> void:
	for x: float in [-6.6, 8.2]: # street lamps
		_rod(mats.green, Vector3(x, 0.15, 2.1), Vector3(x, 5.2, 2.1), 0.06)
		_rod(mats.green, Vector3(x, 0.15, 2.1), Vector3(x, 0.8, 2.1), 0.1)
		_rod(mats.green, Vector3(x, 5.2, 2.1), Vector3(x, 5.2, 3.4), 0.035)
		_rod(mats.green, Vector3(x, 5.05, 3.3), Vector3(x, 5.2, 3.3), 0.24)
		_ball(mats.lamp, Vector3(x, 5.05, 3.3), 0.14)
	for i in 4: # cables over the street and along the houses
		_cable(mats.rubber, Vector3(-10, 7.6 + 0.35 * i, -0.4), Vector3(-6.6, 6.0 + 0.3 * i, 0.1), 0.5)
		_cable(mats.rubber, Vector3(-6.6, 5.2 + 0.1 * i, 2.1), Vector3(8.2, 5.2 + 0.1 * i, 2.1), 0.5 + 0.12 * i, 0.011, 26)
		_cable(mats.rubber, Vector3(7, 6.4 + 0.3 * i, 0), Vector3(10.2, 7.4 + 0.3 * i, 1.2), 0.6)
	# Vending machine.
	_box(mats.red, Vector3(-6.25, 1.1, 0.42), Vector3(1.0, 1.9, 0.75))
	var cans := _plain(Color.WHITE, 0.2)
	cans.albedo_texture = _texture(_cells(Vector2i(256, 256), Vector2i(26, 52), Rect2i(6, 10, 14, 34), Color(0.9, 0.95, 1.0), [Color(0.8, 0.1, 0.1), Color(0.1, 0.4, 0.8), Color(0.1, 0.6, 0.25), Color(0.95, 0.7, 0.1), Color(0.3, 0.12, 0.05)]))
	cans.emission_enabled = true
	cans.emission_texture = cans.albedo_texture
	cans.emission_energy_multiplier = 1.0
	_quad(cans, Vector3(-6.25, 1.42, 0.8), Vector2(0.84, 1.05))
	_box(mats.dark, Vector3(-6.25, 0.45, 0.8), Vector3(0.7, 0.22, 0.02))
	# Posters on the piers and the shutter.
	for i in 3:
		_quad(_print(Vector2i(256, 384), [Color(0.95, 0.85, 0.3), Color(0.9, 0.9, 0.88), Color(0.2, 0.55, 0.6)][i], [Color(0.5, 0.05, 0.1), Color(0.08, 0.08, 0.1), Color(0.95, 0.95, 0.85)][i], ["CIRCUS", "LOST CAT", "JAZZ"][i], 7),
				[Vector3(3.45, 1.7, 0.14), Vector3(6.8, 1.6, 0.01), Vector3(4.4, 1.25, -0.11)][i], [Vector2(0.55, 0.82), Vector2(0.36, 0.54), Vector2(0.6, 0.9)][i], Vector3(0, 0, [0.0, 0.03, -0.05][i]))
	# A menu stand, crates, a table with two chairs.
	_box(mats.wood, Vector3(0.9, 0.72, 1.7), Vector3(0.75, 1.15, 0.05), Vector3(-0.18, 0, 0))
	_quad(_print(Vector2i(256, 384), Color(0.07, 0.09, 0.08), Color(0.95, 0.95, 0.9), "TODAY", 10), Vector3(0.9, 0.73, 1.735), Vector2(0.65, 1.0), Vector3(-0.18, 0, 0))
	for i in 6:
		var at := Vector3(4.3 + 0.62 * (i % 3), 0.32 + 0.34 * (i / 3), 0.6)
		for k in 4:
			_box(mats.wood, at + Vector3(0, -0.12 + 0.08 * k, 0.2), Vector3(0.56, 0.055, 0.02))
			_box(mats.wood, at + Vector3(0, -0.12 + 0.08 * k, -0.2), Vector3(0.56, 0.055, 0.02))
		for dx: float in [-0.27, 0.27]:
			_box(mats.wood, at + Vector3(dx, 0, 0), Vector3(0.03, 0.3, 0.4))
		_ball([mats.red, mats.yellow, mats.green][i % 3], at + Vector3(0.05, 0.05, 0), 0.13)
	_rod(mats.steel, Vector3(-1.9, 0.86, 1.5), Vector3(-1.9, 0.89, 1.5), 0.42)
	_rod(mats.dark, Vector3(-1.9, 0.15, 1.5), Vector3(-1.9, 0.86, 1.5), 0.03)
	for x: float in [-2.7, -1.1]:
		_box(mats.yellow, Vector3(x, 0.6, 1.5), Vector3(0.4, 0.03, 0.4))
		_box(mats.yellow, Vector3(x + 0.2 * signf(x + 1.9), 0.95, 1.5), Vector3(0.03, 0.3, 0.4))
		for k in 4:
			var leg := Vector3(x - 0.17 + 0.34 * (k % 2), 0.15, 1.33 + 0.34 * (k / 2))
			_rod(mats.steel, leg, leg + Vector3(0, 0.45, 0), 0.012)
	_bicycle(Vector3(6.0, 0.5, 1.5))
	# Projector of the hologram, on a bracket.
	_rod(mats.dark, Vector3(0.9, 4.0, 0), Vector3(0.9, 4.0, 1.4), 0.03)
	_rod(mats.steel, Vector3(0.9, 4.0, 1.4), Vector3(0.9, 4.15, 1.4), 0.3)
	_ring(mats.neon_cyan, Vector3(0.9, 4.15, 1.4), 0.26, 0.02, Vector3.ZERO)


func _bicycle(at: Vector3) -> void:
	for x: float in [-0.52, 0.52]:
		var hub := at + Vector3(x, 0, 0)
		_ring(mats.rubber, hub, 0.33, 0.018)
		_ring(mats.chrome, hub, 0.305, 0.009)
		for i in 18:
			_rod(mats.chrome, hub, hub + Vector3(cos(i * TAU / 18), sin(i * TAU / 18), 0) * 0.3, 0.0025)
	var points: Array[Vector3] = [Vector3(-0.52, 0, 0), Vector3(-0.05, -0.02, 0), Vector3(-0.2, 0.42, 0), Vector3(0.36, 0.45, 0), Vector3(0.52, 0, 0), Vector3(0.33, 0.6, 0), Vector3(-0.23, 0.55, 0)]
	for pair: Vector2i in [Vector2i(0, 1), Vector2i(0, 2), Vector2i(1, 2), Vector2i(1, 3), Vector2i(2, 3), Vector2i(3, 4), Vector2i(3, 5), Vector2i(2, 6)]:
		_rod(mats.yellow, at + points[pair.x], at + points[pair.y], 0.016)
	_rod(mats.chrome, at + Vector3(0.33, 0.6, -0.25), at + Vector3(0.33, 0.6, 0.25), 0.012)
	_box(mats.rubber, at + Vector3(-0.24, 0.58, 0), Vector3(0.24, 0.05, 0.12))
	_ring(mats.steel, at + Vector3(-0.05, -0.02, 0.05), 0.09, 0.008)


## A steel arcade on the camera's side of the street: pillars, a wire fence, railings, a chain of bulbs.
func _build_foreground() -> void:
	for x: float in [-5.9, -2.3, 4.9]:
		for dz: float in [-0.13, 0.13]:
			_box(mats.green, Vector3(x, 1.6, 7.6 + dz), Vector3(0.28, 3.2, 0.025))
		_box(mats.green, Vector3(x, 1.6, 7.6), Vector3(0.03, 3.2, 0.26))
		for i in 26:
			for dx: float in [-0.1, 0.1]:
				_ball(mats.green, Vector3(x + dx, 0.25 + 0.115 * i, 7.745), 0.014)
	# The third support is a wide advertising column.
	_rod(mats.green, Vector3(1.3, 0.1, 7.5), Vector3(1.3, 0.5, 7.5), 0.44)
	_rod(mats.green, Vector3(1.3, 2.6, 7.5), Vector3(1.3, 3.2, 7.5), 0.44)
	_rod(mats.concrete, Vector3(1.3, 0.5, 7.5), Vector3(1.3, 2.6, 7.5), 0.38)
	for i in 5:
		var angle := -1.2 + 0.6 * i
		_quad(_print(Vector2i(160, 512), [Color(0.92, 0.9, 0.8), Color(0.75, 0.15, 0.12), Color(0.12, 0.3, 0.45), Color(0.95, 0.75, 0.2), Color(0.9, 0.9, 0.9)][i], [Color(0.1, 0.1, 0.15), Color(0.95, 0.9, 0.7), Color(0.9, 0.95, 1.0), Color(0.25, 0.08, 0.05), Color(0.6, 0.05, 0.25)][i], ["OPERA", "FILM", "NIGHT", "MARKET", "CHESS"][i], 6),
				Vector3(1.3 + 0.385 * sin(angle), 1.55, 7.5 + 0.385 * cos(angle)), Vector2(0.225, 1.44), Vector3(0, angle, 0))
	for z: float in [7.45, 7.75]:
		_rod(mats.green, Vector3(-14, 3.12, z), Vector3(14, 3.12, z), 0.05)
	for i in 94:
		_rod(mats.green, Vector3(-14 + 0.3 * i, 3.12, 7.45), Vector3(-13.85 + 0.3 * i, 3.12, 7.75), 0.012)
	# Wire mesh between two of them, thin cables between the next two.
	_chain_link(mats.wire, Vector3(-2.15, 0.2, 7.6), Vector2(3.05, 1.05), 0.075, 0.0022)
	for y: float in [0.2, 1.25]:
		_rod(mats.steel, Vector3(-2.15, y, 7.6), Vector3(0.9, y, 7.6), 0.018)
	for i in 6:
		_rod(mats.chrome, Vector3(1.6, 0.3 + 0.16 * i, 7.6), Vector3(4.8, 0.3 + 0.16 * i, 7.6), 0.004)
	_rod(mats.wood, Vector3(1.6, 1.25, 7.6), Vector3(4.8, 1.25, 7.6), 0.028)
	for x: float in [2.5, 3.5]:
		_rod(mats.steel, Vector3(x, 0.15, 7.6), Vector3(x, 1.25, 7.6), 0.014)
	for i in 8:
		var a := Vector3(-13.1 + 3.6 * i, 3.08, 7.6)
		_cable(mats.rubber, a, a + Vector3(3.6, 0, 0), 0.32, 0.005, 12)
		for k in range(1, 8):
			var f := k / 8.0
			var p := a + Vector3(3.6 * f, -0.32 * 4.0 * f * (1.0 - f) - 0.045, 0)
			_ball([mats.lamp, mats.neon_orange, mats.neon_cyan, mats.lamp][k % 4], p, 0.024)
			_rod(mats.rubber, p + Vector3(0, 0.02, 0), p + Vector3(0, 0.05, 0), 0.01)
	# Two bollards, they carry the refracting globes.
	for x: float in [-3.75, 3.1]:
		_rod(mats.dark, Vector3(x, 0.0, 6.95), Vector3(x, 0.72, 6.95), 0.07)
		_rod(mats.chrome, Vector3(x, 0.72, 6.95), Vector3(x, 0.77, 6.95), 0.13)


func _leaf_material(color: Color) -> StandardMaterial3D:
	var m := _plain(color, 0.55)
	m.vertex_color_use_as_albedo = true
	m.cull_mode = BaseMaterial3D.CULL_DISABLED
	m.backlight_enabled = true
	m.backlight = Color(0.25, 0.3, 0.08)
	return m


func _leaf_color() -> Color:
	return Color(0.35, 0.6, 0.16).lerp(Color(0.85, 0.55, 0.14), rng.randf() * rng.randf()) * rng.randf_range(0.7, 1.25)


func _triangles(points: Array[Vector3]) -> ArrayMesh:
	var st := SurfaceTool.new()
	st.begin(Mesh.PRIMITIVE_TRIANGLES)
	for p in points:
		st.add_vertex(p)
	st.generate_normals()
	return st.commit()


func _build_plants() -> void:
	# Leaves of the tree and blades of grass are real triangles.
	var leaf := _triangles([Vector3(0, 0, 0), Vector3(-0.4, 0.5, 0.12), Vector3(0, 1, 0), Vector3(0, 0, 0), Vector3(0, 1, 0), Vector3(0.4, 0.5, 0.12)])
	var blade := _triangles([Vector3(-0.03, 0, 0), Vector3(-0.02, 0.55, 0.06), Vector3(0.03, 0, 0), Vector3(0.03, 0, 0), Vector3(-0.02, 0.55, 0.06), Vector3(0.02, 0.55, 0.06), Vector3(-0.02, 0.55, 0.06), Vector3(0, 1, 0.25), Vector3(0.02, 0.55, 0.06)])

	# The tree: the trunk stands, the crown sways as one body.
	var foot := Vector3(7.6, 0.15, 1.5)
	_rod(mats.wood, foot, foot + Vector3(0.05, 2.3, 0), 0.09)
	_flush(self, LAYER_STATIC)
	crown.position = foot + Vector3(0.05, 2.25, 0)
	add_child(crown)
	var leaves: Array[Transform3D] = []
	var colors: Array[Color] = []
	_branch(Vector3.ZERO, Vector3(0, 1, 0), 0.85, 0.07, 5, leaves, colors)
	_flush(crown, LAYER_MOVING)
	_multi(leaf, _leaf_material(Color.WHITE), leaves, colors, crown, LAYER_MOVING)

	# Grass in the joint in front of the arcade and around the tree.
	var grass: Array[Transform3D] = []
	colors = []
	for i in 5200:
		var at := Vector3(rng.randf_range(-13, 13), 0.1, 7.32 + 0.13 * rng.randfn())
		if noise.get_pixel(int((at.x + 13) * 19), 40).r < 0.42 and rng.randf() < 0.85:
			continue
		if i % 9 == 0:
			at = foot + Vector3(0.3 * rng.randfn(), -0.02, 0.25 * rng.randfn())
		grass.append(Transform3D(Basis.from_euler(Vector3(rng.randf_range(-0.3, 0.3), rng.randf() * TAU, rng.randf_range(-0.3, 0.3))) * Basis.from_scale(Vector3(0.22, rng.randf_range(0.14, 0.4), 0.3)), at))
		colors.append(Color(0.3, 0.5, 0.12).lerp(Color(0.7, 0.62, 0.25), rng.randf() * 0.7))
	_multi(blade, _leaf_material(Color.WHITE), grass, colors, self, LAYER_STATIC)

	# Ivy with cut-out leaves (alpha scissor), on the hotel's corner and hanging from the arcade.
	var image := Image.create_empty(128, 128, false, Image.FORMAT_RGBA8)
	image.fill(Color(0.8, 0.9, 0.7, 0.0))
	for y in 128:
		for x in 128:
			for c: Vector3 in [Vector3(34, 34, 0.4), Vector3(92, 30, 2.0), Vector3(64, 66, 1.1), Vector3(30, 96, 2.7), Vector3(98, 94, 0.1)]:
				var d := Vector2(x - c.x, y - c.y).rotated(c.z)
				var reach := 13.0 + 13.0 * absf(cos(1.5 * d.angle())) # three lobes
				if d.length() < reach:
					var shade := 0.65 + 0.35 * minf(absf(d.y) / 5.0, 1.0)
					image.set_pixel(x, y, Color(shade, shade, shade, 1.0))
	var cut := _leaf_material(Color.WHITE)
	cut.albedo_texture = _texture(image)
	cut.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA_SCISSOR
	cut.alpha_scissor_threshold = 0.5
	var ivy: Array[Transform3D] = []
	colors = []
	for i in 1500:
		var size := rng.randf_range(0.2, 0.36)
		var at := Vector3(-10.6 - 3.4 * rng.randf() * rng.randf(), 0, -0.42 + 0.1 * rng.randf())
		at.y = 0.2 + 7.5 * rng.randf() * (1.0 + (at.x + 10.6) / 3.8)
		if i % 3 == 0:
			var strand := rng.randi() % 26
			at = Vector3(-13.0 + 1.02 * strand + 0.05 * rng.randfn(), 3.2 - (0.2 + 0.55 * absf(sin(strand * 5.1))) * rng.randf(), 7.45 + 0.06 * rng.randfn())
			size *= 0.38
		ivy.append(Transform3D(Basis.from_euler(Vector3(rng.randf_range(-0.6, 0.6), rng.randf_range(-0.7, 0.7), rng.randf() * TAU)) * Basis.from_scale(Vector3.ONE * size), at))
		colors.append(_leaf_color() * 0.9)
	_multi(QuadMesh.new(), cut, ivy, colors, self, LAYER_STATIC)


func _branch(from: Vector3, direction: Vector3, length: float, radius: float, depth: int, leaves: Array[Transform3D], colors: Array[Color]) -> void:
	var to := from + direction * length
	_rod(mats.wood, from, to, radius)
	if depth <= 2:
		for i in 14:
			var at := from.lerp(to, rng.randf()) + Vector3(rng.randfn(), rng.randfn(), rng.randfn()) * 0.12
			leaves.append(Transform3D(Basis.from_euler(Vector3(rng.randf() * TAU, rng.randf() * TAU, rng.randf() * TAU)) * Basis.from_scale(Vector3.ONE * rng.randf_range(0.07, 0.13)), at))
			colors.append(_leaf_color())
	if depth == 0:
		return
	for i in 3:
		var turned := direction.rotated(direction.cross(Vector3(0.3, 0.1, 1)).normalized(), rng.randf_range(0.35, 0.8)).rotated(direction, TAU * (i + rng.randf() * 0.6) / 3.0)
		_branch(to, turned.normalized(), length * rng.randf_range(0.66, 0.82), radius * 0.62, depth - 1, leaves, colors)


# --- Moving opaque things ---------------------------------------------------------------------------------------------

func _build_movers() -> void:
	for node: Node3D in [van, cart, drone, fan, shop_fan, sign_board]:
		add_child(node)
	# Delivery van, it drives to +x.
	_add(_extrude(PackedVector2Array([Vector2(-2.2, 0.35), Vector2(2.2, 0.35), Vector2(2.28, 0.6), Vector2(2.2, 1.0), Vector2(1.6, 1.15), Vector2(1.05, 1.95), Vector2(0.9, 2.05), Vector2(-2.1, 2.1), Vector2(-2.22, 1.95)]), 1.85), mats.paint, Transform3D())
	_add(_extrude(PackedVector2Array([Vector2(0.45, 1.15), Vector2(1.45, 1.15), Vector2(0.98, 1.82), Vector2(0.45, 1.82)]), 1.88), mats.black_glass, Transform3D())
	_box(mats.black_glass, Vector3(1.345, 1.56, 0), Vector3(0.02, 0.85, 1.6), Vector3(0, 0, 0.6))
	for side: float in [-1.0, 1.0]:
		var turn := Vector3(0, 0.0 if side > 0 else PI, 0)
		_box(mats.red, Vector3(-0.1, 0.72, 0.93 * side), Vector3(4.2, 0.12, 0.012))
		_box(mats.yellow, Vector3(-0.1, 0.6, 0.93 * side), Vector3(4.2, 0.03, 0.012))
		_box(mats.dark, Vector3(0.38, 1.2, 0.93 * side), Vector3(0.012, 1.55, 0.012))
		_text(mats.red, "HOT & FRESH", Vector3(-0.95, 1.5, 0.93 * side), 0.26, 0.01, turn)
		_text(mats.dark, "delivery day and night - call 555 0137", Vector3(-0.95, 1.1, 0.93 * side), 0.085, 0.01, turn)
		_box(mats.lamp, Vector3(2.22, 0.78, 0.7 * side), Vector3(0.08, 0.14, 0.26))
		_box(mats.tail, Vector3(-2.2, 0.9, 0.78 * side), Vector3(0.05, 0.3, 0.12))
	_box(mats.dark, Vector3(0, 0.36, 0), Vector3(4.5, 0.12, 1.88))
	for i in 5:
		_rod(mats.steel, Vector3(-1.9 + 0.65 * i, 2.18, -0.8), Vector3(-1.9 + 0.65 * i, 2.18, 0.8), 0.014)
	_flush(van, LAYER_MOVING)
	for x: float in [-1.4, 1.45]:
		for z: float in [-0.86, 0.86]:
			var wheel := Node3D.new()
			wheel.position = Vector3(x, 0.36, z)
			van.add_child(wheel)
			wheels.append(wheel)
			_rod(mats.rubber, Vector3(0, 0, -0.1), Vector3(0, 0, 0.1), 0.36)
			for k in 5:
				_box(mats.chrome, Vector3(cos(k * TAU / 5), sin(k * TAU / 5), 0) * 0.13, Vector3(0.2, 0.05, 0.225), Vector3(0, 0, k * TAU / 5))
			_flush(wheel, LAYER_MOVING)
	var head := SpotLight3D.new()
	head.rotation = Vector3(-0.12, -PI / 2, 0)
	head.spot_angle = 28.0
	van.add_child(_light(head, Vector3(2.35, 0.8, 0), Color(1.0, 0.92, 0.75), 5.0, 9.0))

	# A glazier's robot cart, it carries the tinted pane (see _build_transparents).
	_box(mats.yellow, Vector3(0, 0.3, 0), Vector3(1.5, 0.14, 0.46))
	_box(mats.dark, Vector3(0, 0.21, 0), Vector3(1.6, 0.05, 0.5))
	for x: float in [-0.55, 0.55]:
		for z: float in [-0.2, 0.2]:
			_rod(mats.rubber, Vector3(x, 0.1, z - 0.04), Vector3(x, 0.1, z + 0.04), 0.1)
		_rod(mats.steel, Vector3(x, 0.35, -0.12), Vector3(x, 1.55, -0.05), 0.018)
	_rod(mats.steel, Vector3(-0.55, 1.5, -0.05), Vector3(0.55, 1.5, -0.05), 0.014)
	_ball(mats.neon_orange, Vector3(0.68, 0.42, 0.12), 0.05)
	_flush(cart, LAYER_MOVING)

	# Drone.
	_ball(mats.paint, Vector3.ZERO, 0.11)
	_box(mats.dark, Vector3(0, -0.02, 0), Vector3(0.3, 0.06, 0.16))
	_box(mats.neon_cyan, Vector3(0, 0.0, 0.1), Vector3(0.12, 0.02, 0.02))
	for i in 4:
		var tip := Vector3(0.32 if i % 2 else -0.32, 0.05, 0.24 if i < 2 else -0.24)
		_rod(mats.dark, Vector3.ZERO, tip, 0.014)
		_ring(mats.wire, tip + Vector3(0, 0.04, 0), 0.2, 0.007, Vector3.ZERO)
		_ball(mats.neon_green if i < 2 else mats.tail, tip - Vector3(0, 0.03, 0), 0.02)
	_rod(mats.wire, Vector3(-0.15, -0.2, 0.1), Vector3(0.15, -0.2, 0.1), 0.008)
	_rod(mats.wire, Vector3(-0.1, 0, 0), Vector3(-0.15, -0.2, 0.1), 0.007)
	_rod(mats.wire, Vector3(0.1, 0, 0), Vector3(0.15, -0.2, 0.1), 0.007)
	_flush(drone, LAYER_MOVING)
	for i in 4:
		var rotor := Node3D.new()
		rotor.position = Vector3(0.32 if i % 2 else -0.32, 0.09, 0.24 if i < 2 else -0.24)
		drone.add_child(rotor)
		rotors.append(rotor)
		_box(mats.cream, Vector3(0.09, 0, 0), Vector3(0.18, 0.006, 0.025), Vector3(0.3, 0, 0))
		_box(mats.cream, Vector3(-0.09, 0, 0), Vector3(0.18, 0.006, 0.025), Vector3(-0.3, 0, 0))
		_flush(rotor, LAYER_MOVING)

	# Blades of the ventilator and of the ceiling fan in the shop.
	fan.position = Vector3(2.7, 5.4, 0.18)
	for i in 5:
		_box(mats.steel, Vector3(cos(i * TAU / 5), sin(i * TAU / 5), 0) * 0.4, Vector3(0.6, 0.24, 0.02), Vector3(0, 0, i * TAU / 5))
	_box(mats.yellow, Vector3(0.62, 0, 0.012), Vector3(0.08, 0.2, 0.01)) # shows the turning
	_rod(mats.red, Vector3(0, 0, -0.04), Vector3(0, 0, 0.08), 0.12)
	_flush(fan, LAYER_MOVING)
	shop_fan.position = Vector3(-1.9, 2.7, -1.3)
	for i in 4:
		_box(mats.wood, Vector3(cos(i * TAU / 4), 0, sin(i * TAU / 4)) * 0.45, Vector3(0.7, 0.015, 0.14), Vector3(0, -i * TAU / 4, 0))
	_rod(mats.chrome, Vector3(0, -0.05, 0), Vector3(0, 0.25, 0), 0.05)
	_flush(shop_fan, LAYER_MOVING)

	# The sign that swings from the wall.
	_rod(mats.dark, Vector3(1.75, 3.9, 0), Vector3(1.75, 3.9, 0.9), 0.02)
	_flush(self, LAYER_STATIC)
	sign_board.position = Vector3(1.75, 3.9, 0.85)
	for x: float in [-0.25, 0.25]:
		_rod(mats.wire, Vector3(0, 0, 0), Vector3(x, -0.35, 0), 0.007)
	_box(mats.yellow, Vector3(0, -0.65, 0), Vector3(0.75, 0.6, 0.04))
	_box(mats.dark, Vector3(0, -0.65, 0), Vector3(0.69, 0.54, 0.05))
	_text(mats.yellow, "TEA", Vector3(0, -0.56, 0.028), 0.2, 0.01)
	_text(mats.cream, "since 1987 - 2nd floor", Vector3(0, -0.8, 0.028), 0.045, 0.01)
	_flush(sign_board, LAYER_MOVING)


## Displays with text that runs in all directions. The engine has no motion vectors for it, as only a texture coordinate
## changes, and unlike transparent things it is in no mask either: an upscaler has to notice by itself that the old picture
## does not fit any more, or the letters smear.
func _build_displays() -> void:
	const AMBER := Color(1.0, 0.62, 0.12)
	const CYAN := Color(0.25, 0.85, 1.0)
	const PINK := Color(1.0, 0.3, 0.5)
	const GREEN := Color(0.35, 1.0, 0.45)
	const WHITE := Color(0.95, 0.95, 1.0)
	# Above the left alley: bands to the left and to the right, columns up and down.
	_box(mats.dark, Vector3(-8.5, 4.4, 0.24), Vector3(2.9, 3.1, 0.1))
	_display(["Welcome to Noodle Street   +++   open day and night   +++   "], 0.42, AMBER, Vector3(-8.5, 5.68, 0.3), Vector2(2.8, 0.42), Vector2(-0.016, 0))
	_display(["Bus 42 to the harbour leaves in 7 minutes  -  mind the puddles  -  "], 0.24, CYAN, Vector3(-8.5, 5.32, 0.3), Vector2(2.8, 0.26), Vector2(0.011, 0))
	_display(["Miso ramen  8.20", "Udon  7.50", "Dumplings  5.90", "Fried rice  6.80", "Green tea  2.40", "Spicy soup  7.10", "Egg noodles  6.50", ""],
			0.2, WHITE, Vector3(-9.21, 4.24, 0.3), Vector2(1.38, 1.84), Vector2(0, 0.007))
	_display(["18:04 Airport", "18:11 Old Town", "18:15 Museum", "18:23 Harbour", "18:30 Stadium", "18:42 North Hill", ""],
			0.2, GREEN, Vector3(-7.79, 4.24, 0.3), Vector2(1.38, 1.84), Vector2(0, -0.01))
	_display(["News: heavy rain until midnight, trains are running late, umbrellas are sold out  ***  "], 0.34, PINK, Vector3(-8.5, 3.1, 0.3), Vector2(2.8, 0.38), Vector2(-0.034, 0))
	# Above the right alley: a page that rolls up, and words that run diagonally.
	_box(mats.dark, Vector3(8.5, 4.4, 0.24), Vector3(2.9, 3.1, 0.1))
	_display(["The night market opens", "at eight. Forty kitchens", "cook under one roof,", "from grilled fish to", "sweet bean cake. Take", "the stairs behind the", "garage and follow the", "red lanterns.", ""],
			0.22, WHITE, Vector3(8.5, 4.96, 0.3), Vector2(2.8, 1.86), Vector2(0, 0.006))
	_display(["SALE today   ", "   fresh tea"], 0.42, AMBER, Vector3(8.5, 3.43, 0.3), Vector2(2.8, 1.04), Vector2(-0.013, 0.009))
	# A thin line above the shop's name, and one on the van, which moves by itself.
	_box(mats.dark, Vector3(-2.4, 4.34, 0.07), Vector3(7.6, 0.27, 0.1))
	_display(["Today only: two bowls for the price of one  -  ask for the chef's secret broth  -  no reservations, no hurry, no phones  -  "],
			0.22, GREEN, Vector3(-2.4, 4.34, 0.125), Vector2(7.5, 0.23), Vector2(-0.02, 0))
	_flush(self, LAYER_STATIC)
	_display(["Hot soup in ten minutes or your money back   >>>   "], 0.2, AMBER, Vector3(-0.85, 1.83, 0.95), Vector2(2.3, 0.21), Vector2(0.015, 0), van)


## [param line]: height of a line in metres. [param motion]: how far the text runs in one frame, in metres to the right and up.
func _display(lines: Array[String], line: float, color: Color, at: Vector3, size: Vector2, motion: Vector2, parent: Node3D = self) -> void:
	var page := _page(lines, size.x / line if motion.x == 0.0 else 0.0) # what only goes up or down is not repeated sideways
	var meters := Vector2(page.get_width(), page.get_height()) * line * lines.size() / page.get_height()
	var quad := QuadMesh.new()
	quad.size = size
	var instance := MeshInstance3D.new()
	instance.mesh = quad
	instance.material_override = _shader_material(DISPLAY, {&"page": _texture(page), &"color": Vector3(color.r, color.g, color.b) * 1.5,
			&"shown": size / meters, &"motion": Vector2(-motion.x, motion.y) / meters}, true)
	instance.position = at
	instance.layers = LAYER_MOVING
	instance.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	parent.add_child(instance)


## Lines of text in the engine's own font, white with the shape in alpha. [param least_width] is in lines.
func _page(lines: Array[String], least_width: float) -> Image:
	const SIZE := 48
	const LINE := 64
	var server := TextServerManager.get_primary_interface()
	var font: RID = ThemeDB.fallback_font.get_rids()[0]
	var pixels := Vector2i(SIZE, 0)
	var widths := PackedInt32Array()
	for text in lines:
		var width := 0.0
		for i in text.length():
			width += server.font_get_glyph_advance(font, SIZE, server.font_get_glyph_index(font, SIZE, text.unicode_at(i), 0)).x
		widths.append(ceili(width))
	var page := Image.create_empty(maxi(Array(widths).max() + (0 if lines.size() == 1 else 16), ceili(least_width * LINE)), LINE * lines.size(), false, Image.FORMAT_LA8)
	page.fill(Color(1, 1, 1, 0))
	server.font_render_range(font, pixels, 32, 126)
	var sheets := {} # number of the font's texture -> Image
	for row in lines.size():
		var x := 0.0 if lines.size() == 1 else 8.0
		for i in lines[row].length():
			var glyph := server.font_get_glyph_index(font, SIZE, lines[row].unicode_at(i), 0)
			var sheet := server.font_get_glyph_texture_idx(font, pixels, glyph)
			if sheet >= 0:
				if not sheets.has(sheet):
					sheets[sheet] = server.font_get_texture_image(font, pixels, sheet)
				var corner := Vector2(x, row * LINE + 48) + server.font_get_glyph_offset(font, pixels, glyph)
				page.blend_rect(sheets[sheet], Rect2i(server.font_get_glyph_uv_rect(font, pixels, glyph)), Vector2i(corner.round()))
			x += server.font_get_glyph_advance(font, SIZE, glyph).x
	return page


# --- Transparent things -----------------------------------------------------------------------------------------------

func _shader_material(code: String, parameters := {}, moving := false) -> ShaderMaterial:
	var m := ShaderMaterial.new()
	m.shader = Shader.new()
	m.shader.code = code
	for key: StringName in parameters:
		m.set_shader_parameter(key, parameters[key])
	if moving:
		time_materials.append(m)
	return m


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


func _pane(size: Vector3) -> BoxMesh:
	var mesh := BoxMesh.new()
	mesh.size = size
	return mesh


func _build_transparents() -> void:
	var random := RandomNumberGenerator.new()
	random.seed = 11
	var glass := Shader.new()
	glass.code = GLASS
	var tinted := func(tint: Color) -> ShaderMaterial:
		var m := ShaderMaterial.new()
		m.shader = glass
		m.set_shader_parameter(&"tint", tint)
		return m

	# Shop window (three panes), door, lettering on the glass.
	var clear: ShaderMaterial = tinted.call(Color(0.55, 0.75, 0.78, 0.16))
	for x: float in [-4.335, -2.0, 0.335]:
		_clear(_pane(Vector3(2.25, 2.3, 0.012)), clear, Vector3(x, 1.84, -0.08))
	_clear(_pane(Vector3(1.0, 2.55, 0.012)), clear, Vector3(2.55, 1.7, -0.09))
	var letters := TextMesh.new()
	letters.text = "hand made noodles"
	letters.font_size = 48
	letters.pixel_size = 0.006
	letters.depth = 0.0
	var white := _plain(Color(1.0, 0.95, 0.8, 0.7))
	white.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	white.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	white.render_priority = 1
	_clear(letters, white, Vector3(-2.0, 1.05, -0.06))
	# The moving pane.
	_clear(_pane(Vector3(1.75, 1.45, 0.02)), tinted.call(Color(0.95, 0.5, 0.12, 0.42)), Vector3(0, 1.1, 0.05), cart, Vector3(-0.06, 0, 0))
	# Bottles and spheres on the window sill and on the table.
	var bottle := _lathe(PackedVector2Array([Vector2(0, 0), Vector2(0.055, 0), Vector2(0.06, 0.02), Vector2(0.06, 0.2), Vector2(0.045, 0.25), Vector2(0.02, 0.29), Vector2(0.02, 0.36), Vector2(0.026, 0.37)]), 20)
	var tints: Array[Color] = [Color(0.1, 0.65, 0.3, 0.55), Color(0.15, 0.35, 0.95, 0.55), Color(0.95, 0.35, 0.08, 0.55), Color(0.8, 0.1, 0.45, 0.5), Color(0.75, 0.9, 0.95, 0.35)]
	for i in 14:
		_clear(bottle, tinted.call(tints[i % 5]), Vector3(-5.2 + 0.47 * i, 0.68, -0.22)).scale = Vector3.ONE * random.randf_range(0.9, 1.5)
	for i in 3:
		_clear(bottle, tinted.call(tints[i]), Vector3(-2.1 + 0.2 * i, 0.89, 1.45 + 0.1 * (i % 2)))
	for i in 4:
		_clear(ball, tinted.call(tints[(i + 2) % 5]), Vector3(-4.95 + 1.8 * i, 2.15 - 0.12 * (i % 2), -0.45)).scale = Vector3.ONE * 0.16
	# Refracting globes on the bollards.
	var lens := _shader_material(REFRACT)
	for x: float in [-3.75, 3.1]:
		_clear(ball, lens, Vector3(x, 1.12, 6.95)).scale = Vector3.ONE * 0.36
	# Water on the street.
	var plane := PlaneMesh.new()
	plane.size = Vector2(26, 4.6)
	var water := _shader_material(WATER, {&"noise": _texture(noise.duplicate())}, true)
	water.render_priority = -1 # nothing transparent is below it; sorted by distance it would cover the steam
	_clear(plane, water, Vector3(0, 0.012, 4.85))
	# The hologram: a bowl of noodles with chopsticks.
	hologram = Node3D.new()
	hologram.position = Vector3(0.9, 4.95, 1.4)
	add_child(hologram)
	var light := _shader_material(HOLOGRAM, {}, true)
	_clear(_lathe(PackedVector2Array([Vector2(0.3, -0.5), Vector2(0.32, -0.42), Vector2(0.62, -0.25), Vector2(0.82, 0.02), Vector2(0.86, 0.2), Vector2(0.8, 0.2)]), 40), light, Vector3.ZERO, hologram)
	for i in 5:
		var noodle := TorusMesh.new()
		noodle.outer_radius = 0.72 - 0.11 * i
		noodle.inner_radius = noodle.outer_radius - 0.07
		_clear(noodle, light, Vector3(0.04 * sin(i * 2.0), 0.2 + 0.035 * i, 0.04 * cos(i * 3.0)), hologram, Vector3(0.12 * sin(i * 1.7), 0, 0.12 * cos(i * 2.3)))
	for z: float in [-0.08, 0.08]:
		var stick := CylinderMesh.new()
		stick.top_radius = 0.03
		stick.bottom_radius = 0.018
		stick.height = 1.5
		_clear(stick, light, Vector3(0.45, 0.62, z), hologram, Vector3(0, 0, -0.75))
	var beam := CylinderMesh.new()
	beam.top_radius = 0.75
	beam.bottom_radius = 0.2
	beam.height = 0.75
	beam.cap_top = false
	beam.cap_bottom = false
	_clear(beam, light, Vector3(0.9, 4.5, 1.4))

	_build_particles()
	for i in emitters.size():
		emitters[i].seed = 1000 + i # use_fixed_seed alone keeps a seed that is random in each run


func _build_particles() -> void:
	# Sparks: at a broken cable over the door, and from the grinder in the workshop.
	var spark := _particle_material(Color(1.0, 0.62, 0.22), true)
	for at: Vector3 in [Vector3(2.0, 4.15, 0.45), Vector3(12.4, 1.25, -0.4)]:
		var m: ParticleProcessMaterial = _emitter(at, 260, 0.9, Vector2(0.014, 0.17), spark, true).process_material
		m.direction = Vector3(-0.5, 0.35, 0.8)
		m.spread = 38.0
		m.initial_velocity_min = 1.5
		m.initial_velocity_max = 5.0
		m.gravity = Vector3(0, -9.0, 0)
		m.scale_min = 0.5
		m.scale_max = 1.3
		m.color_ramp = _ramp([Color(3, 2.6, 2, 1), Color(2.5, 1.2, 0.4, 1), Color(1, 0.2, 0.02, 0)])
	# Steam: from the manhole and from the kitchen's vent.
	var puff := Image.create_empty(128, 128, false, Image.FORMAT_RGBA8)
	for y in 128:
		for x in 128:
			var a := clampf(1.0 - Vector2(x - 63.5, y - 63.5).length() / 63.5, 0.0, 1.0)
			puff.set_pixel(x, y, Color(1, 1, 1, clampf(a * a * (3.0 - 2.0 * a) * (0.25 + 1.3 * noise.get_pixel(x * 2, y * 2).r), 0.0, 1.0)))
	var smoke := _particle_material(Color(0.74, 0.72, 0.78, 0.22), false)
	smoke.albedo_texture = _texture(puff)
	smoke.proximity_fade_enabled = true
	smoke.proximity_fade_distance = 0.5
	for at: Vector3 in [Vector3(-1.4, 0.15, 5.6), Vector3(-6.0, 3.3, 0.7)]:
		var m: ParticleProcessMaterial = _emitter(at, 70, 4.0, Vector2(1.1, 1.1), smoke, false).process_material
		m.direction = Vector3(0.25, 1, 0)
		m.spread = 14.0
		m.initial_velocity_min = 0.45
		m.initial_velocity_max = 0.9
		m.gravity = Vector3(0.1, 0.02, 0)
		m.angle_min = -180.0
		m.angle_max = 180.0
		m.angular_velocity_min = -20.0
		m.angular_velocity_max = 20.0
		var grow := Curve.new()
		grow.add_point(Vector2(0, 0.25))
		grow.add_point(Vector2(1, 1.0))
		var curve := CurveTexture.new()
		curve.curve = grow
		m.scale_curve = curve
		m.scale_min = 0.8
		m.scale_max = 1.5
		m.color_ramp = _ramp([Color(1, 1, 1, 0), Color(1, 1, 1, 1), Color(1, 1, 1, 0.6), Color(1, 1, 1, 0)])
	# Rain.
	var drop := _particle_material(Color(0.75, 0.82, 0.95, 0.3), false)
	var fall: ParticleProcessMaterial = _emitter(Vector3(0, 8.5, 4.2), 2600, 0.95, Vector2(0.011, 0.36), drop, true).process_material
	fall.emission_shape = ParticleProcessMaterial.EMISSION_SHAPE_BOX
	fall.emission_box_extents = Vector3(16, 0.5, 3.7)
	fall.direction = Vector3(0.1, -1, 0)
	fall.spread = 1.5
	fall.initial_velocity_min = 8.0
	fall.initial_velocity_max = 10.0
	fall.gravity = Vector3.ZERO


func _particle_material(color: Color, additive: bool) -> StandardMaterial3D:
	var m := _plain(color)
	m.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	m.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	m.vertex_color_use_as_albedo = true
	m.cull_mode = BaseMaterial3D.CULL_DISABLED
	if additive:
		m.blend_mode = BaseMaterial3D.BLEND_MODE_ADD
	return m


func _ramp(colors: Array[Color]) -> GradientTexture1D:
	var gradient := Gradient.new()
	var offsets := PackedFloat32Array()
	for i in colors.size():
		offsets.append(i / (colors.size() - 1.0))
	gradient.offsets = offsets
	gradient.colors = PackedColorArray(colors)
	var texture := GradientTexture1D.new()
	texture.gradient = gradient
	texture.use_hdr = true
	texture.width = 64
	return texture


## Starts filled (preprocess) and gives the same picture again N frames after a restart.
func _emitter(at: Vector3, amount: int, lifetime: float, size: Vector2, material: StandardMaterial3D, streak: bool) -> GPUParticles3D:
	var p := GPUParticles3D.new()
	p.amount = amount
	p.lifetime = lifetime
	p.preprocess = lifetime
	p.use_fixed_seed = true
	p.fixed_fps = 60
	p.interpolate = false
	p.position = at
	p.layers = LAYER_TRANSPARENT
	p.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	p.process_material = ParticleProcessMaterial.new()
	p.visibility_aabb = AABB(Vector3(-20, -12, -8), Vector3(40, 20, 16))
	var quad := QuadMesh.new()
	quad.size = size
	quad.material = material
	p.draw_pass_1 = quad
	if streak:
		p.transform_align = GPUParticles3D.TRANSFORM_ALIGN_Z_BILLBOARD_Y_TO_VELOCITY
	else:
		material.billboard_mode = BaseMaterial3D.BILLBOARD_PARTICLES
	add_child(p)
	emitters.append(p)
	return p


# --- Shaders ----------------------------------------------------------------------------------------------------------

const SKY := "shader_type sky;
uniform sampler2D noise : repeat_enable, filter_linear_mipmap;

void sky() {
	float up = max(EYEDIR.y, 0.0);
	vec3 color = mix(vec3(1.0, 0.42, 0.2), vec3(0.42, 0.24, 0.42), smoothstep(0.0, 0.3, up));
	color = mix(color, vec3(0.07, 0.11, 0.28), smoothstep(0.2, 0.75, up));
	vec2 p = EYEDIR.xz / (up + 0.12);
	float cloud = smoothstep(0.45, 0.75, textureLod(noise, p * 0.09, 0.0).r * 0.7 + textureLod(noise, p * 0.31, 0.0).r * 0.3);
	color = mix(color, mix(vec3(0.95, 0.35, 0.28), vec3(0.16, 0.14, 0.26), smoothstep(0.05, 0.6, up)), cloud * smoothstep(0.0, 0.15, up) * 0.8);
	COLOR = EYEDIR.y > 0.0 ? color : vec3(0.12, 0.09, 0.1);
}
"

const GLASS := "shader_type spatial;
render_mode depth_draw_never;
uniform vec4 tint : source_color;

void fragment() {
	float rim = pow(1.0 - abs(dot(NORMAL, VIEW)), 3.0);
	ALBEDO = tint.rgb;
	ROUGHNESS = 0.05;
	SPECULAR = 0.8;
	ALPHA = mix(tint.a, 0.9, rim);
}
"

const REFRACT := "shader_type spatial;
render_mode depth_draw_never;
uniform sampler2D screen : hint_screen_texture, repeat_disable, filter_linear;

void fragment() {
	float rim = pow(1.0 - clamp(dot(NORMAL, VIEW), 0.0, 1.0), 3.0);
	vec2 bend = vec2(-NORMAL.x * VIEWPORT_SIZE.y / VIEWPORT_SIZE.x, NORMAL.y) * (0.16 + 0.3 * rim);
	vec3 seen;
	seen.r = texture(screen, SCREEN_UV + bend * 0.97).r;
	seen.g = texture(screen, SCREEN_UV + bend).g;
	seen.b = texture(screen, SCREEN_UV + bend * 1.03).b;
	ALBEDO = vec3(0.02);
	ROUGHNESS = 0.03;
	SPECULAR = 0.9;
	EMISSION = seen * vec3(0.86, 0.95, 0.97) * (1.0 - 0.7 * rim);
}
"

const HOLOGRAM := "shader_type spatial;
render_mode unshaded, blend_add, cull_disabled, depth_draw_never;
uniform float t;
varying vec3 world;

void vertex() {
	world = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
	// Now and then a band jumps to the side.
	float band = floor(world.y * 9.0 - t * 0.12);
	VERTEX.x += 0.09 * step(0.93, fract(sin(band * 91.7 + floor(t / 7.0) * 13.1) * 4375.5));
}

void fragment() {
	float rim = pow(1.0 - abs(dot(normalize(NORMAL), VIEW)), 1.5);
	float lines = 0.5 + 0.5 * sin(world.y * 110.0 - t * 0.35);
	float sweep = pow(fract(world.y * 0.6 - t * 0.008), 8.0);
	ALBEDO = mix(vec3(0.05, 0.55, 0.9), vec3(0.4, 0.95, 1.0), rim) * (0.3 + 0.9 * rim) * (0.35 + 0.65 * lines) + vec3(0.3, 0.7, 0.8) * sweep;
	ALPHA = 0.6;
}
"

## A page of text that runs across a display and repeats.
const DISPLAY := "shader_type spatial;
render_mode unshaded;
uniform sampler2D page : repeat_enable, filter_linear_mipmap_anisotropic;
uniform vec3 color;
uniform vec2 shown; // part of the page the display shows
uniform vec2 motion; // in pages per frame
uniform float t;

void fragment() {
	ALBEDO = mix(vec3(0.008, 0.01, 0.014), color, texture(page, UV * shown + motion * t).a);
}
"

## Puddles with ripples, the reflection is searched in the depth buffer.
const WATER := "shader_type spatial;
render_mode unshaded, depth_draw_never;
uniform sampler2D screen : hint_screen_texture, repeat_disable, filter_linear;
uniform sampler2D depths : hint_depth_texture, repeat_disable, filter_nearest;
uniform sampler2D noise : repeat_enable, filter_linear_mipmap;
uniform float t;
varying vec3 world;

void vertex() {
	world = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
}

vec2 hash(vec2 p) {
	return fract(sin(vec2(dot(p, vec2(127.1, 311.7)), dot(p, vec2(269.5, 183.3)))) * 43758.5);
}

// Rings of rain drops: one per cell, at a new place each time.
vec2 rings(vec2 p, float offset) {
	vec2 cell = floor(p);
	float phase = t / 45.0 + hash(cell + offset).x;
	vec2 center = 0.3 + 0.4 * hash(cell + offset + floor(phase) * 7.0);
	vec2 d = fract(p) - center;
	float r = length(d);
	float age = fract(phase);
	float wave = sin((r - age * 0.3) * 70.0) * smoothstep(0.05, 0.0, abs(r - age * 0.3)) * (1.0 - age);
	return d / max(r, 0.001) * wave;
}

void fragment() {
	float cover = smoothstep(0.47, 0.51, texture(noise, world.xz * vec2(0.06, 0.1) + vec2(0.13, 0.32)).r);
	if (cover < 0.01) {
		discard;
	}
	vec2 slope = (vec2(textureLod(noise, world.xz * 0.35 + t * vec2(0.0011, 0.0004), 3.0).r, textureLod(noise, world.zx * 0.35 - t * vec2(0.0005, 0.0012), 3.0).r) - 0.5) * 0.1;
	slope += (rings(world.xz * 1.9, 0.0) + rings(world.xz * 2.7 + 0.5, 5.0)) * 0.25 / -VERTEX.z; // calmer far away
	vec3 normal = normalize((VIEW_MATRIX * vec4(slope.x, 1.0, slope.y, 0.0)).xyz);
	vec3 ray_world = (INV_VIEW_MATRIX * vec4(reflect(-VIEW, normal), 0.0)).xyz;
	ray_world.y = abs(ray_world.y) + 0.03; // never into the street
	vec3 ray = (VIEW_MATRIX * vec4(normalize(ray_world), 0.0)).xyz;
	vec3 color = mix(vec3(0.75, 0.33, 0.24), vec3(0.12, 0.14, 0.3), smoothstep(0.0, 0.7, ray_world.y)); // the sky
	vec3 at = VERTEX;
	float stride = 0.12;
	for (int i = 0; i < 26; i++) {
		at += ray * stride;
		vec4 clip = PROJECTION_MATRIX * vec4(at, 1.0);
		vec2 uv = clip.xy / clip.w * 0.5 + 0.5;
		if (uv.x < 0.0 || uv.x > 1.0 || uv.y < 0.0 || uv.y > 1.0) {
			break;
		}
		vec4 there = INV_PROJECTION_MATRIX * vec4(uv * 2.0 - 1.0, textureLod(depths, uv, 0.0).r, 1.0);
		float behind = there.z / there.w - at.z;
		if (behind > 0.02 && behind < stride * 2.0 + 0.1) {
			color = textureLod(screen, uv, 0.0).rgb;
			break;
		}
		stride *= 1.14;
	}
	float fresnel = 0.12 + 0.88 * pow(1.0 - clamp(dot(normal, VIEW), 0.0, 1.0), 4.0);
	vec3 below = texture(screen, SCREEN_UV + slope * 0.08).rgb * vec3(0.5, 0.56, 0.6);
	ALBEDO = mix(below, color, clamp(fresnel * 1.5, 0.0, 1.0));
	ALPHA = cover;
}
"
