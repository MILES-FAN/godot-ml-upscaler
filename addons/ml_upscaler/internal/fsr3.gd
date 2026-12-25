# SPDX-License-Identifier: MIT
extends RefCounted
## AMD's FSR 3.1 without a library: the compute shaders of fsr3.glsl on Godot's own rendering device, for wherever AMD's
## library does not exist or cannot run. One object is one size and its history. Render thread only.
## The order of the passes and the numbers they get come from AMD's ffx_fsr3upscaler.cpp, MIT, notice in fsr3.glsl.

const Bridge := preload("bridge.gd")

const NAME := "FSR 3.1.4"
const MAX_RATIO := 3 # the output is at most so many times as large in each direction, as in AMD's own quality modes
const MIN_SIZE := 64 # of the longer side at render size: fewer pixels have fewer than the six mipmaps
const MIPS := 6

enum Size { RENDER, HALF, OUTPUT, ONE }

const USAGE := RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT | RenderingDevice.TEXTURE_USAGE_STORAGE_BIT | RenderingDevice.TEXTURE_USAGE_CAN_COPY_TO_BIT
const TEXTURES := {
	&"dilated_motion": [RenderingDevice.DATA_FORMAT_R16G16_SFLOAT, Size.RENDER],
	&"dilated_depth": [RenderingDevice.DATA_FORMAT_R32_SFLOAT, Size.RENDER],
	&"last_depth": [RenderingDevice.DATA_FORMAT_R32_UINT, Size.RENDER], # this frame's depth where it was in the last one
	&"scratch": [RenderingDevice.DATA_FORMAT_R16_SFLOAT, Size.RENDER], # farthest depth, later how unstable the brightness is
	&"reactive": [RenderingDevice.DATA_FORMAT_R8G8B8A8_UNORM, Size.RENDER],
	&"shading_change": [RenderingDevice.DATA_FORMAT_R8_UNORM, Size.HALF],
	&"farthest_depth": [RenderingDevice.DATA_FORMAT_R16_SFLOAT, Size.HALF],
	&"mips": [RenderingDevice.DATA_FORMAT_R16G16_SFLOAT, Size.HALF],
	&"new_locks": [RenderingDevice.DATA_FORMAT_R8_UNORM, Size.OUTPUT],
	&"counter": [RenderingDevice.DATA_FORMAT_R32_UINT, Size.ONE],
	&"frame_info": [RenderingDevice.DATA_FORMAT_R32G32B32A32_SFLOAT, Size.ONE],
	&"nothing": [RenderingDevice.DATA_FORMAT_R8_UNORM, Size.ONE], # an empty mask; as exposure it means 1
}
const ATOMIC: Array[StringName] = [&"last_depth", &"counter"]
## Two of each, which change places every frame.
const HISTORY := {
	&"luma": [RenderingDevice.DATA_FORMAT_R16_SFLOAT, Size.RENDER],
	&"accumulation": [RenderingDevice.DATA_FORMAT_R8_UNORM, Size.RENDER],
	&"luma_history": [RenderingDevice.DATA_FORMAT_R16G16B16A16_SFLOAT, Size.RENDER],
	&"upscaled": [RenderingDevice.DATA_FORMAT_R16G16B16A16_SFLOAT, Size.OUTPUT],
}
## What each pass reads, writes and gets as numbers, in the order of the bindings.
const PASSES := {
	&"prepare_inputs": [[&"motion", &"depth", &"color"],
			[&"dilated_motion", &"dilated_depth", &"last_depth", &"scratch", &"new_luma"], [&"constants"]],
	&"luma_pyramid": [[&"new_luma", &"scratch"],
			[&"counter", &"frame_info", &"mip0", &"mip1", &"mip2", &"mip3", &"mip4", &"mip5", &"farthest_depth"], [&"constants", &"pyramid"]],
	&"shading_change_pyramid": [[&"new_luma", &"old_luma", &"dilated_motion", &"exposure"],
			[&"counter", &"mip0", &"mip1", &"mip2", &"mip3", &"mip4", &"mip5"], [&"constants", &"pyramid"]],
	&"shading_change": [[&"mips"], [&"shading_change"], [&"constants"]],
	&"prepare_reactivity": [[&"last_depth", &"dilated_motion", &"dilated_depth", &"mask", &"nothing", &"old_accumulation", &"shading_change",
			&"new_luma", &"exposure"], [&"reactive", &"new_locks", &"new_accumulation"], [&"constants"]],
	&"luma_instability": [[&"exposure", &"reactive", &"dilated_motion", &"frame_info", &"old_luma_history", &"farthest_depth", &"new_luma"],
			[&"new_luma_history", &"scratch"], [&"constants"]],
	&"accumulate": [[&"exposure", &"reactive", &"dilated_motion", &"old_upscaled", &"nothing", &"farthest_depth", &"new_luma", &"scratch", &"color"],
			[&"new_upscaled", &"output", &"new_locks"], [&"constants"]], # binding 4 is not used by this variant of the shader
	&"accumulate_before_rcas": [[&"exposure", &"reactive", &"dilated_motion", &"old_upscaled", &"nothing", &"farthest_depth", &"new_luma", &"scratch",
			&"color"], [&"new_upscaled", &"output", &"new_locks"], [&"constants"]],
	&"rcas": [[&"exposure", &"new_upscaled"], [&"output"], [&"constants", &"sharpness"]],
}
const BUFFER_SIZES := {&"constants": 160, &"pyramid": 32, &"sharpness": 16}
const POINT_SAMPLER := 100 # bindings that all passes have
const LINEAR_SAMPLER := 101

## The shaders, shared by all viewports. Compiling them takes a second or two, on a worker thread.
class Shaders:
	static var reason := "?" # why they cannot run, "" = they can, "?" = not looked yet
	var pipelines := {} # name -> RID
	var shaders := {} # name -> RID
	var point_sampler: RID
	var linear_sampler: RID
	var _rd: RenderingDevice
	var _task := -1
	var _ready := false

	## True once they are there. The first call starts the work.
	func ready(rd: RenderingDevice) -> bool:
		if _rd == null:
			_rd = rd
			point_sampler = rd.sampler_create(RDSamplerState.new())
			var state := RDSamplerState.new()
			state.min_filter = RenderingDevice.SAMPLER_FILTER_LINEAR
			state.mag_filter = RenderingDevice.SAMPLER_FILTER_LINEAR
			state.mip_filter = RenderingDevice.SAMPLER_FILTER_LINEAR
			linear_sampler = rd.sampler_create(state)
			_task = WorkerThreadPool.add_task(_compile.bind(load(path())), false, "FSR 3.1 shaders")
		if _task >= 0 and WorkerThreadPool.is_task_completed(_task):
			_finish()
		return _ready

	static func path() -> String:
		return (Bridge as Script).resource_path.get_base_dir().path_join("fsr3.glsl")

	func _compile(file: RDShaderFile) -> void:
		if file == null:
			return
		for name: StringName in PASSES:
			var spirv := file.get_spirv(name)
			if spirv == null or spirv.compile_error_compute != "":
				return
			var shader := _rd.shader_create_from_spirv(spirv, "FSR 3.1 " + name)
			if not shader.is_valid():
				return
			shaders[name] = shader
			pipelines[name] = _rd.compute_pipeline_create(shader)

	func _finish() -> void:
		WorkerThreadPool.wait_for_task_completion(_task)
		_task = -1
		_ready = pipelines.size() == PASSES.size() and pipelines.values().all(func(p: RID) -> bool: return p.is_valid())
		if not _ready: # until the program starts again
			reason = "the shaders of FSR 3.1 do not compile here"
			push_warning("ML upscaler: %s. The engine's FSR 2 takes over." % reason)

	func release() -> void:
		if _task >= 0:
			_finish()
		_ready = false
		for rid: RID in shaders.values() + [point_sampler, linear_sampler]: # pipelines go with their shaders
			if rid.is_valid():
				_rd.free_rid(rid)
		shaders.clear()
		pipelines.clear()


var sizes: Vector4i # render and output size
var _rd: RenderingDevice
var _shaders: Shaders
var _fixed_exposure: bool
var _textures := {} # name -> RID, or for HISTORY an array of two
var _buffers := {} # name -> RID
var _sets: Array[Dictionary] = [{}, {}] # pass -> RID, for even and odd frames
var _inputs: Array[RID] = [] # what the sets were made for
var _odd := 0
var _frame := 0
var _last_jitter := Vector2.ZERO
var _new := true


# --- can it run ---

## Any thread.
static func unavailable_reason() -> String:
	if Shaders.reason == "?":
		Shaders.reason = _find_reason()
	return Shaders.reason


static func _find_reason() -> String:
	var rd := RenderingServer.get_rendering_device() # null with the Compatibility renderer
	if rd == null or RenderingServer.get_current_rendering_method() != "forward_plus":
		return "needs the Forward+ renderer"
	if Bridge.switched_off():
		return "switched off"
	if not rd.has_feature(RenderingDevice.SUPPORTS_IMAGE_ATOMIC_32_BIT):
		return "FSR 3.1 needs atomic operations on images, which this device does not offer"
	for textures: Dictionary in [TEXTURES, HISTORY]:
		for name: StringName in textures:
			if not rd.texture_is_format_supported_for_usage(textures[name][0], _usage(name)):
				return "FSR 3.1 needs a texture format that this device does not offer"
	if not ResourceLoader.exists(Shaders.path()):
		return "%s is not imported: open the project once in the editor" % Shaders.path()
	return ""


static func takes(wanted: Vector4i) -> bool:
	return wanted.x <= wanted.z and wanted.y <= wanted.w and wanted.x * MAX_RATIO >= wanted.z and wanted.y * MAX_RATIO >= wanted.w \
			and maxi(wanted.x, wanted.y) >= MIN_SIZE and mini(wanted.x, wanted.y) >= 2


static func _usage(name: StringName) -> int:
	return USAGE | (RenderingDevice.TEXTURE_USAGE_STORAGE_ATOMIC_BIT if name in ATOMIC else 0)


# --- one size ---

func _init(rd: RenderingDevice, shaders: Shaders, new_sizes: Vector4i, fixed_exposure: bool) -> void:
	_rd = rd
	_shaders = shaders
	sizes = new_sizes
	_fixed_exposure = fixed_exposure
	for name: StringName in TEXTURES:
		_textures[name] = _create_texture(name, TEXTURES[name][0], TEXTURES[name][1])
	for name: StringName in HISTORY:
		_textures[name] = [_create_texture(name, HISTORY[name][0], HISTORY[name][1]), _create_texture(name, HISTORY[name][0], HISTORY[name][1])]
	for i in MIPS:
		_textures[StringName("mip%d" % i)] = rd.texture_create_shared_from_slice(RDTextureView.new(), _textures[&"mips"], 0, i)
	for name: StringName in BUFFER_SIZES:
		_buffers[name] = rd.uniform_buffer_create(BUFFER_SIZES[name])


func _create_texture(name: StringName, format: RenderingDevice.DataFormat, size: Size) -> RID:
	var f := RDTextureFormat.new()
	f.format = format
	f.usage_bits = _usage(name)
	match size:
		Size.RENDER:
			f.width = sizes.x
			f.height = sizes.y
		Size.HALF:
			f.width = maxi(sizes.x / 2, 1)
			f.height = maxi(sizes.y / 2, 1)
		Size.OUTPUT:
			f.width = sizes.z
			f.height = sizes.w
	if name == &"mips":
		f.mipmaps = _mip_count()
	var texture := _rd.texture_create(f, RDTextureView.new())
	_rd.set_resource_name(texture, "FSR 3.1 " + name)
	_rd.texture_clear(texture, Color(0, 0, 0, 0), 0, f.mipmaps, 0, 1)
	return texture


func _mip_count() -> int:
	return floori(log(maxi(sizes.x, sizes.y) / 2) / log(2.0) + 1e-6) + 1


func release() -> void:
	for name: StringName in TEXTURES: # what hangs on them goes too: the single mipmaps and the uniform sets
		_rd.free_rid(_textures[name])
	for name: StringName in HISTORY:
		for texture: RID in _textures[name]:
			_rd.free_rid(texture)
	for buffer: RID in _buffers.values():
		_rd.free_rid(buffer)
	_textures.clear()
	_buffers.clear()


# --- one frame ---

func upscale(job: Bridge.Job) -> void:
	_bind(job)
	var reset := job.reset or _new
	_frame = 0 if reset else _frame + 1
	if reset:
		_clear(_textures[&"accumulation"][_odd])
		_clear(_textures[&"frame_info"], Color(-1.0, 1.0, 0.0, 0.0))
	_clear(_textures[&"last_depth"]) # 0 = far away
	_clear(_textures[&"counter"])
	_rd.texture_clear(_textures[&"mips"], Color(0, 0, 0, 0), 0, _mip_count(), 0, 1)
	var sharpen := job.sharpness > 0.0
	_write_constants(job)
	if sharpen:
		_write_sharpness(job.sharpness)
	var render := Vector2i(sizes.x, sizes.y)
	var output := Vector2i(sizes.z, sizes.w)
	_run(&"prepare_inputs", render, 8)
	_run(&"luma_pyramid", render, 64)
	_run(&"shading_change_pyramid", render, 64)
	_run(&"shading_change", render / 2, 8)
	_run(&"prepare_reactivity", render, 8)
	_run(&"luma_instability", render, 8)
	if sharpen:
		_run(&"accumulate_before_rcas", output, 8)
		_run(&"rcas", output, 16)
	else:
		_run(&"accumulate", output, 8)
	_odd = 1 - _odd
	_last_jitter = job.jitter
	_new = false


func _clear(texture: RID, color := Color(0, 0, 0, 0)) -> void:
	_rd.texture_clear(texture, color, 0, 1, 0, 1)


func _run(name: StringName, size: Vector2i, group: int) -> void:
	var list := _rd.compute_list_begin()
	_rd.compute_list_bind_compute_pipeline(list, _shaders.pipelines[name])
	_rd.compute_list_bind_uniform_set(list, _sets[_odd][name], 0)
	_rd.compute_list_dispatch(list, ceili(float(size.x) / group), ceili(float(size.y) / group), 1)
	_rd.compute_list_end()


## The render buffers may have new textures at the same size.
func _bind(job: Bridge.Job) -> void:
	var inputs: Array[RID] = [job.color, job.depth, job.motion, job.mask, job.output]
	if inputs == _inputs:
		return
	_inputs = inputs
	for odd in 2:
		for old: RID in _sets[odd].values():
			if _rd.uniform_set_is_valid(old):
				_rd.free_rid(old)
		var all := _textures.duplicate()
		all.merge({&"color": job.color, &"depth": job.depth, &"motion": job.motion, &"mask": job.mask, &"output": job.output,
				&"exposure": _textures[&"nothing"] if _fixed_exposure else _textures[&"frame_info"],
				&"new_luma": _textures[&"luma"][odd], &"old_luma": _textures[&"luma"][1 - odd]})
		for name: StringName in [&"accumulation", &"luma_history", &"upscaled"]:
			all[StringName("old_" + name)] = _textures[name][odd]
			all[StringName("new_" + name)] = _textures[name][1 - odd]
		for name: StringName in PASSES:
			_sets[odd][name] = _create_set(name, all)


func _create_set(name: StringName, textures: Dictionary) -> RID:
	var uniforms: Array[RDUniform] = []
	var types: Array[RenderingDevice.UniformType] = [RenderingDevice.UNIFORM_TYPE_TEXTURE, RenderingDevice.UNIFORM_TYPE_IMAGE, RenderingDevice.UNIFORM_TYPE_UNIFORM_BUFFER]
	for kind in 3:
		for resource: StringName in PASSES[name][kind]:
			uniforms.append(_uniform(types[kind], uniforms.size(), _buffers[resource] if kind == 2 else textures[resource]))
	uniforms.append(_uniform(RenderingDevice.UNIFORM_TYPE_SAMPLER, POINT_SAMPLER, _shaders.point_sampler))
	uniforms.append(_uniform(RenderingDevice.UNIFORM_TYPE_SAMPLER, LINEAR_SAMPLER, _shaders.linear_sampler))
	return _rd.uniform_set_create(uniforms, _shaders.shaders[name], 0)


static func _uniform(type: RenderingDevice.UniformType, binding: int, rid: RID) -> RDUniform:
	var uniform := RDUniform.new()
	uniform.uniform_type = type
	uniform.binding = binding
	uniform.add_id(rid)
	return uniform


# --- the numbers ---

## cbFSR3UPSCALER_t in fsr3.glsl, and cbSPD_t for the two passes that make mipmaps.
func _write_constants(job: Bridge.Job) -> void:
	var render := Vector2(sizes.x, sizes.y)
	var output := Vector2(sizes.z, sizes.w)
	var tan_y := tan(job.fov_y * 0.5)
	var tan_x := tan_y * render.x / render.y
	var q := job.near / (job.far - job.near)
	var c := StreamPeerBuffer.new()
	for size: Vector2 in [render, render, output, output, render, output]: # now, last frame, now, last frame, largest, largest
		c.put_32(int(size.x))
		c.put_32(int(size.y))
	for number: float in [
		-q, q * job.far, tan_x, tan_y, # from a depth in the buffer to a place in front of the camera
		job.jitter.x, job.jitter.y, _last_jitter.x, _last_jitter.y,
		1.0, 1.0, render.x / output.x, render.y / output.y, # scale of the motion, which is in parts of the picture; scale of the picture
		0.0, 0.0, tan_x, floorf(8.0 * pow(output.x / render.x, 2.0)), # the motion has no jitter in it; length of the jitter's sequence
		clampf(job.delta_ms / 1000.0, 0.0, 1.0), 1.0, 1.0, _frame, # change of exposure, metres per unit
		1.0, 1.0, 1.0, 1.0 / 3.0, # weight of motion, of the mask and of shading changes; accumulation per frame
		-1.0 / 3.0, 0.0, 0.0, 0.0, # accumulation where something comes into view; unused
	]:
		c.put_float(number)
	_rd.buffer_update(_buffers[&"constants"], 0, c.data_array.size(), c.data_array)
	var groups := (Vector2i(sizes.x, sizes.y) + Vector2i(63, 63)) / 64
	var pyramid := PackedInt32Array([mini(floori(log(maxi(sizes.x, sizes.y)) / log(2.0) + 1e-6), 12), groups.x * groups.y, 0, 0, sizes.x, sizes.y, 0, 0])
	_rd.buffer_update(_buffers[&"pyramid"], 0, 32, pyramid.to_byte_array())


## cbRCAS_t in fsr3.glsl. [param sharpness]: 0 to 1.
func _write_sharpness(sharpness: float) -> void:
	var linear := pow(2.0, 2.0 * sharpness - 2.0)
	var c := StreamPeerBuffer.new()
	c.put_float(linear)
	c.put_half(linear)
	c.put_half(linear)
	c.put_64(0)
	_rd.buffer_update(_buffers[&"sharpness"], 0, 16, c.data_array)
