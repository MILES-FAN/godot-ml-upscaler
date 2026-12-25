# SPDX-License-Identifier: MIT
extends RefCounted
## The work on the graphics card: prepares what the upscalers need and sends the dispatch that the native part replaces.
## FSR 3.1 without the native part is in fsr3.gd.
## Render thread only.

const Bridge := preload("bridge.gd")
const Fsr3 := preload("fsr3.gd")
const Shaders := preload("shaders.gd")

const MARKER: Array[int] = [0x584d4c55, 0x9e3779b9, 0x7f4a7c15, 0xc2b2ae35] # also in ml_upscaler.h
const CONTEXT := &"ml_upscaler" # our corner of the render buffers
## Our textures there, all of the render size.
const FORMATS := {
	&"before": RenderingDevice.DATA_FORMAT_R16G16B16A16_SFLOAT, # the picture without the transparent things
	&"depth": RenderingDevice.DATA_FORMAT_R32_SFLOAT,
	&"motion": RenderingDevice.DATA_FORMAT_R16G16_SFLOAT,
	&"mask": RenderingDevice.DATA_FORMAT_R8_UNORM, # 1 = the history is of no use here
	&"layer0": RenderingDevice.DATA_FORMAT_R16G16B16A16_SFLOAT, # what the transparent things add, of this frame and the last in turns
	&"layer1": RenderingDevice.DATA_FORMAT_R16G16B16A16_SFLOAT,
	&"color": RenderingDevice.DATA_FORMAT_R16G16B16A16_SFLOAT, # only in kept: the scene before the upscaler
	&"output": RenderingDevice.DATA_FORMAT_R16G16B16A16_SFLOAT, # only in kept, and of the output size
}
const USAGE := RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT | RenderingDevice.TEXTURE_USAGE_STORAGE_BIT | RenderingDevice.TEXTURE_USAGE_CAN_COPY_TO_BIT

var rd: RenderingDevice # null before set_up
var ready := false
var kept := {} # render buffers' instance id -> { name: texture } of ours that must outlive a rebuild of these buffers
var fsr3_shaders := Fsr3.Shaders.new() # loaded once they are needed

var _sampler: RID
var _shaders := {} # source -> RID
var _pipelines := {} # source -> RID


func set_up() -> void:
	rd = RenderingServer.get_rendering_device()
	var state := RDSamplerState.new()
	state.min_filter = RenderingDevice.SAMPLER_FILTER_LINEAR
	state.mag_filter = RenderingDevice.SAMPLER_FILTER_LINEAR
	_sampler = rd.sampler_create(state)
	for source: String in [Shaders.PREPARE, Shaders.COPY, Shaders.MASK, Shaders.UPSCALE]:
		if not _compile(source):
			return
	ready = true


func _compile(source: String) -> bool:
	var text := RDShaderSource.new()
	text.source_compute = source
	var spirv := rd.shader_compile_spirv_from_source(text)
	if spirv.compile_error_compute != "":
		push_error("ML upscaler: " + spirv.compile_error_compute)
		return false
	var shader := rd.shader_create_from_spirv(spirv)
	if not shader.is_valid():
		return false
	_shaders[source] = shader
	_pipelines[source] = rd.compute_pipeline_create(shader)
	return true


func release() -> void:
	ready = false
	fsr3_shaders.release()
	for shader: RID in _shaders.values():
		rd.free_rid(shader) # pipelines go with their shaders
	_shaders.clear()
	_pipelines.clear()
	if _sampler.is_valid():
		rd.free_rid(_sampler)
		_sampler = RID()


# --- the passes, in the order of a frame ---

## Keeps the picture as it is now. By a shader, the engine does not allow a plain copy of this texture.
func copy_before(buffers: RenderSceneBuffersRD) -> void:
	_run(Shaders.COPY, [buffers.get_color_layer(0)], [_texture(buffers, &"before")], PackedByteArray(), buffers.get_internal_size())


## Depth without its stencil half, and motion for the sky, which the engine leaves out. [param reproject] leads from the
## clip space of this frame to that of the last one, both without jitter.
func prepare(buffers: RenderSceneBuffersRD, reproject: Projection) -> void:
	var size := buffers.get_internal_size()
	var params := PackedFloat32Array()
	for i in 4:
		params.append_array([reproject[i].x, reproject[i].y, reproject[i].z, reproject[i].w])
	params.append_array([size.x, size.y, 0.0, 0.0])
	_run(Shaders.PREPARE, [buffers.get_depth_layer(0), buffers.get_velocity_layer(0)], [_texture(buffers, &"depth"), _texture(buffers, &"motion")],
			params.to_byte_array(), size)


## Where the transparent layer differs from what the upscaler's history shows there, the history is of no use.
## [param known]: the layer of the last frame is there to compare with.
func find_transparent(buffers: RenderSceneBuffersRD, frame: int, known: bool) -> void:
	var size := buffers.get_internal_size()
	var layers: Array[RID] = [_texture(buffers, &"layer0"), _texture(buffers, &"layer1")]
	var last_layer := layers[(frame + 1) % 2]
	var params := PackedFloat32Array([size.x, size.y, 1.0 if known else 0.0, 0.0])
	_run(Shaders.MASK, [buffers.get_color_layer(0), _texture(buffers, &"before"), _texture(buffers, &"depth"), _texture(buffers, &"motion"), last_layer],
			[layers[frame % 2], _texture(buffers, &"mask")], params.to_byte_array(), size)


## Whether [method prepare] has run for these buffers, so that there is something to compare with.
func has_prepared(buffers: RenderSceneBuffersRD) -> bool:
	var own: Variant = kept.get(buffers.get_instance_id())
	return own.has(&"depth") if own != null else buffers.has_texture(CONTEXT, &"depth")


func clear_mask(buffers: RenderSceneBuffersRD) -> void:
	rd.texture_clear(_texture(buffers, &"mask"), Color.BLACK, 0, 1, 0, 1)


## What this frame's upscaler gets, whichever it is.
func make_job(buffers: RenderSceneBuffersRD, projection: Projection, jitter: Vector2, delta: float, reset: bool) -> Bridge.Job:
	var job := Bridge.Job.new()
	job.color = buffers.get_color_layer(0)
	job.depth = _texture(buffers, &"depth")
	job.motion = _texture(buffers, &"motion")
	job.mask = _texture(buffers, &"mask")
	if kept.has(buffers.get_instance_id()):
		job.output = _texture(buffers, &"output", buffers.get_target_size())
	else:
		job.output = buffers.get_texture(&"render_buffers", &"color_upscaled")
	job.render_size = buffers.get_internal_size()
	job.output_size = buffers.get_target_size()
	job.jitter = jitter
	job.reset = reset
	job.sharpness = clampf(1.0 - buffers.get_fsr_sharpness() * 0.5, 0.0, 1.0) # as the engine does for its FSR 2
	job.delta_ms = maxf(delta * 1000.0, 1.0)
	# The projection gives depth 1 at the near plane and 0 at the far one: depth = w.z / distance - z.z
	job.near = projection.w.z / (1.0 + projection.z.z)
	job.far = projection.w.z / maxf(projection.z.z, 1e-9)
	job.fov_y = 2.0 * atan(1.0 / absf(projection.y.y))
	return job


## The scene as it was before the upscaler. The engine makes its glow from it, so it must outlive a rebuild of the buffers.
func save_color(buffers: RenderSceneBuffersRD) -> void:
	_run(Shaders.COPY, [buffers.get_color_layer(0)], [_texture(buffers, &"color")], PackedByteArray(), buffers.get_internal_size())


func restore_color(buffers: RenderSceneBuffersRD) -> void:
	_run(Shaders.COPY, [_texture(buffers, &"color")], [buffers.get_color_layer(0)], PackedByteArray(), buffers.get_internal_size())


## Puts the finished picture where the engine looks for it.
func hand_over(buffers: RenderSceneBuffersRD) -> void:
	var size := buffers.get_target_size()
	_run(Shaders.COPY, [_texture(buffers, &"output", size)], [buffers.get_texture(&"render_buffers", &"color_upscaled")], PackedByteArray(), size)


## True when the library does it. Otherwise the same dispatch is a plain upscale.
func upscale_with_library(context: int, job: Bridge.Job) -> bool:
	var number := Bridge.queue_upscale(context, job, rd)
	var params := StreamPeerBuffer.new()
	for word in MARKER:
		params.put_u32(word if number != 0 else 0)
	params.put_u32(number)
	params.put_float(job.output_size.x)
	params.put_float(job.output_size.y)
	params.put_float(0.0)
	# Binding the images makes the engine put them into the layouts the libraries expect.
	_run(Shaders.UPSCALE, [job.color, job.depth, job.motion, job.mask], [job.output], params.data_array, job.output_size)
	return number != 0


# --- helpers ---

func _texture(buffers: RenderSceneBuffersRD, name: StringName, size := buffers.get_internal_size()) -> RID:
	var own: Variant = kept.get(buffers.get_instance_id())
	if own != null:
		if not own.has(name):
			var f := RDTextureFormat.new()
			f.format = FORMATS[name]
			f.width = size.x
			f.height = size.y
			f.usage_bits = USAGE
			own[name] = rd.texture_create(f, RDTextureView.new())
		return own[name]
	if buffers.has_texture(CONTEXT, name):
		return buffers.get_texture(CONTEXT, name)
	return buffers.create_texture(CONTEXT, name, FORMATS[name], USAGE, RenderingDevice.TEXTURE_SAMPLES_1, size, 1, 1, true, false)


## From now on our textures for these buffers are not part of them.
func keep(buffers_id: int) -> void:
	drop(buffers_id)
	kept[buffers_id] = {}


func drop(buffers_id: int) -> void:
	for texture: RID in kept.get(buffers_id, {}).values():
		rd.free_rid(texture)
	kept.erase(buffers_id)


## The shaders number their bindings in this order: first what they read, then what they write.
func _run(source: String, read: Array[RID], written: Array[RID], params: PackedByteArray, size: Vector2i) -> void:
	var uniforms: Array[RDUniform] = []
	for texture: RID in read + written:
		var uniform := RDUniform.new()
		uniform.binding = uniforms.size()
		if uniform.binding < read.size():
			uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_SAMPLER_WITH_TEXTURE
			uniform.add_id(_sampler)
		else:
			uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_IMAGE
		uniform.add_id(texture)
		uniforms.append(uniform)
	var list := rd.compute_list_begin()
	rd.compute_list_bind_compute_pipeline(list, _pipelines[source])
	rd.compute_list_bind_uniform_set(list, UniformSetCacheRD.get_cache(_shaders[source], 0, uniforms), 0)
	if not params.is_empty():
		rd.compute_list_set_push_constant(list, params, params.size())
	rd.compute_list_dispatch(list, ceili(size.x / 8.0), ceili(size.y / 8.0), 1)
	rd.compute_list_end()
