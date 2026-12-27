# SPDX-License-Identifier: MIT
extends RefCounted
## The work on the graphics card: prepares what the upscalers need and sends the dispatch that the native part replaces.
## FSR 3.1 without the native part is in fsr3.gd.
## Render thread only.

const Bridge := preload("bridge.gd")
const Fsr3 := preload("fsr3.gd")
const MetalFX := preload("metalfx.gd")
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
	&"color": RenderingDevice.DATA_FORMAT_R16G16B16A16_SFLOAT, # only on Apple systems: the scene before the upscaler
	&"output": RenderingDevice.DATA_FORMAT_R16G16B16A16_SFLOAT, # only in kept, and of the output size
	&"adapted": RenderingDevice.DATA_FORMAT_R32_SFLOAT, # only in kept, one pixel: the brightness the camera has got used to
}
## What the engine's SSR and SSIL read of the last frame, by the engine's own names.
const HISTORY_CONTEXT := &"rb_sslf"
const HISTORY := &"last_frame"
const USAGE := RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT | RenderingDevice.TEXTURE_USAGE_STORAGE_BIT | RenderingDevice.TEXTURE_USAGE_CAN_COPY_TO_BIT

var rd: RenderingDevice # null before set_up
var ready := false
var kept := {} # render buffers' instance id -> { name: texture } of ours that must outlive a rebuild of these buffers
var fsr3_shaders := Fsr3.Shaders.new() # loaded once they are needed

var _sampler: RID
var _shaders := {} # source -> RID
var _pipelines := {} # source -> RID
var _depth_shader: RID
var _depth_pipelines := {} # framebuffer format -> RID


func set_up() -> void:
	rd = RenderingServer.get_rendering_device()
	var state := RDSamplerState.new()
	state.min_filter = RenderingDevice.SAMPLER_FILTER_LINEAR
	state.mag_filter = RenderingDevice.SAMPLER_FILTER_LINEAR
	_sampler = rd.sampler_create(state)
	for source: String in [Shaders.PREPARE, Shaders.COPY, Shaders.MASK, Shaders.UPSCALE, Shaders.DITHER]:
		if not _compile(source):
			return
	if MetalFX.engine_has_it(): # the last one for MetalFX itself, the others for View.swap
		for source: String in [Shaders.AVERAGE, Shaders.ADAPT, Shaders.EXPOSE, Shaders.METALFX_INPUT]:
			if not _compile(source):
				return
		if not _compile_depth():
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


func _compile_depth() -> bool:
	var text := RDShaderSource.new()
	text.source_vertex = Shaders.DEPTH_VERTEX
	text.source_fragment = Shaders.DEPTH_FRAGMENT
	var spirv := rd.shader_compile_spirv_from_source(text)
	var error := spirv.compile_error_vertex + spirv.compile_error_fragment
	if error != "":
		push_error("ML upscaler: " + error)
		return false
	_depth_shader = rd.shader_create_from_spirv(spirv)
	return _depth_shader.is_valid()


func release() -> void:
	ready = false
	fsr3_shaders.release()
	for shader: RID in _shaders.values():
		rd.free_rid(shader) # pipelines go with their shaders
	_shaders.clear()
	_pipelines.clear()
	if _depth_shader.is_valid():
		rd.free_rid(_depth_shader)
		_depth_shader = RID()
	_depth_pipelines.clear()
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


## For MetalFX, which the engine runs next: changes what it is going to read. Needs [method prepare] and a mask.
func improve_metalfx_input(buffers: RenderSceneBuffersRD, reset: bool) -> void:
	const STRONGEST := 0.8 # more makes single bright pixels flicker, as MetalFX comes after the sharpening
	var size := buffers.get_internal_size()
	var sharpness := clampf(1.0 - buffers.get_fsr_sharpness() * 0.5, 0.0, 1.0) * STRONGEST
	_run(Shaders.COPY, [buffers.get_color_layer(0)], [_texture(buffers, &"color")], PackedByteArray(), size)
	_run(Shaders.METALFX_INPUT, [_texture(buffers, &"color"), _texture(buffers, &"motion"), _texture(buffers, &"mask")],
			[buffers.get_color_layer(0), buffers.get_velocity_layer(0)],
			PackedFloat32Array([size.x, size.y, sharpness, 1.0 if reset else 0.0]).to_byte_array(), size)


## Before a rebuild of the buffers: keeps what the engine still needs of them. The depth is kept already, by [method prepare].
## [param history]: also what SSR and SSIL read in the next frame.
func save(buffers: RenderSceneBuffersRD, history: bool) -> void:
	_run(Shaders.COPY, [buffers.get_color_layer(0)], [_texture(buffers, &"color")], PackedByteArray(), buffers.get_internal_size())
	if not history or not buffers.has_texture(HISTORY_CONTEXT, HISTORY):
		return
	var own: Dictionary = kept[buffers.get_instance_id()]
	var format := buffers.get_texture_format(HISTORY_CONTEXT, HISTORY)
	for i in format.mipmaps:
		var size := Vector2i(maxi(format.width >> i, 1), maxi(format.height >> i, 1))
		var to := _kept_texture(own, _numbered(HISTORY, i), format.format, size)
		_run(Shaders.COPY, [buffers.get_texture_slice(HISTORY_CONTEXT, HISTORY, 0, i, 1, 1)], [to], PackedByteArray(), size)
	drop_history(buffers.get_instance_id(), format.mipmaps) # SSIL has more of them than SSR


## After the rebuild, for what the engine does next: glow and auto exposure read the colour, depth of field the depth.
## [param exposure]: see View.Wish. The engine has lost the brightness its auto exposure had got used to and measures the
## picture anew. So it gets a picture that has this brightness. [param first]: there was no such brightness yet.
func restore(buffers: RenderSceneBuffersRD, exposure: PackedFloat32Array, first: bool) -> void:
	var color := _texture(buffers, &"color")
	var size := buffers.get_internal_size()
	if exposure.is_empty():
		_run(Shaders.COPY, [color], [buffers.get_color_layer(0)], PackedByteArray(), size)
	else:
		var average := _average(buffers, color, size)
		var adapted := _texture(buffers, &"adapted", Vector2i.ONE)
		var params := exposure.duplicate()
		params.append(1.0 if first else 0.0)
		_run(Shaders.ADAPT, [average], [adapted], params.to_byte_array(), Vector2i.ONE)
		_run(Shaders.EXPOSE, [color, average, adapted], [buffers.get_color_layer(0)], PackedByteArray(), size)
	_restore_depth(buffers)


## Before the next frame is drawn, in buffers that were rebuilt again.
func restore_history(buffers: RenderSceneBuffersRD) -> void:
	var own: Dictionary = kept[buffers.get_instance_id()]
	if not own.has(_numbered(HISTORY, 0)):
		return
	var mipmaps := 1
	while own.has(_numbered(HISTORY, mipmaps)):
		mipmaps += 1
	var format := rd.texture_get_format(own[_numbered(HISTORY, 0)])
	var to := buffers.create_texture(HISTORY_CONTEXT, HISTORY, format.format, USAGE, RenderingDevice.TEXTURE_SAMPLES_1,
			Vector2i(format.width, format.height), 1, mipmaps, true, false) # the engine takes it if size and mipmaps fit
	for i in mipmaps:
		rd.texture_copy(own[_numbered(HISTORY, i)], to, Vector3.ZERO, Vector3.ZERO,
				Vector3(maxi(format.width >> i, 1), maxi(format.height >> i, 1), 1), 0, i, 0, 0)


## All of it, or the mipmaps from this one on.
func drop_history(buffers_id: int, from := 0) -> void:
	var own: Dictionary = kept.get(buffers_id, {})
	var i := from
	while own.has(_numbered(HISTORY, i)):
		rd.free_rid(own[_numbered(HISTORY, i)])
		own.erase(_numbered(HISTORY, i))
		i += 1


func _average(buffers: RenderSceneBuffersRD, color: RID, size: Vector2i) -> RID:
	var own: Dictionary = kept[buffers.get_instance_id()]
	var from := color
	var i := 0
	while i == 0 or size != Vector2i.ONE:
		var smaller := (size / 8).max(Vector2i.ONE)
		var to := _kept_texture(own, _numbered(&"average", i), RenderingDevice.DATA_FORMAT_R32_SFLOAT, smaller)
		_run(Shaders.AVERAGE, [from], [to], PackedInt32Array([size.x, size.y, 1 if i == 0 else 0, 0]).to_byte_array(), smaller)
		from = to
		size = smaller
		i += 1
	return from


func _restore_depth(buffers: RenderSceneBuffersRD) -> void:
	var from := _texture(buffers, &"depth")
	var to := buffers.get_depth_layer(0)
	if buffers.get_msaa_3d() != RenderingServer.VIEWPORT_MSAA_DISABLED: # then it is an ordinary texture
		var size := buffers.get_internal_size()
		rd.texture_copy(from, to, Vector3.ZERO, Vector3.ZERO, Vector3(size.x, size.y, 1), 0, 0, 0, 0)
		return
	var framebuffer := FramebufferCacheRD.get_cache_multipass([to], [], 1)
	var format := rd.framebuffer_get_format(framebuffer)
	if not _depth_pipelines.has(format):
		var state := RDPipelineDepthStencilState.new()
		state.enable_depth_test = true
		state.enable_depth_write = true
		state.depth_compare_operator = RenderingDevice.COMPARE_OP_ALWAYS
		_depth_pipelines[format] = rd.render_pipeline_create(_depth_shader, format, RenderingDevice.INVALID_FORMAT_ID,
				RenderingDevice.RENDER_PRIMITIVE_TRIANGLES, RDPipelineRasterizationState.new(), RDPipelineMultisampleState.new(), state,
				RDPipelineColorBlendState.new())
	var uniform := RDUniform.new()
	uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_SAMPLER_WITH_TEXTURE
	uniform.add_id(_sampler)
	uniform.add_id(from)
	var list := rd.draw_list_begin(framebuffer, RenderingDevice.DRAW_CLEAR_DEPTH, PackedColorArray(), 0.0)
	rd.draw_list_bind_render_pipeline(list, _depth_pipelines[format])
	rd.draw_list_bind_uniform_set(list, UniformSetCacheRD.get_cache(_depth_shader, 0, [uniform]), 0)
	rd.draw_list_draw(list, false, 1, 3)
	rd.draw_list_end()


## Both the final copy and debanding must write to the texture the renderer will tonemap.
static func _destination(buffers: RenderSceneBuffersRD) -> RID:
	if buffers.get_scaling_3d_mode() == RenderingServer.VIEWPORT_SCALING_3D_MODE_BILINEAR:
		return buffers.get_color_layer(0)
	return buffers.get_texture(&"render_buffers", &"color_upscaled")


## Puts the finished picture where the engine looks for it.
func hand_over(buffers: RenderSceneBuffersRD) -> void:
	var size := buffers.get_target_size()
	_run(Shaders.COPY, [_texture(buffers, &"output", size)], [_destination(buffers)], PackedByteArray(), size)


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


## Debanding, which the engine leaves out for buffers that were set up from a script: their configuration has no property for it.
## Last of all, on the finished picture where the engine looks for it.
func dither(buffers: RenderSceneBuffersRD) -> void:
	_run(Shaders.DITHER, [], [_destination(buffers)], PackedByteArray(), buffers.get_target_size())


# --- helpers ---

func _texture(buffers: RenderSceneBuffersRD, name: StringName, size := buffers.get_internal_size()) -> RID:
	var own: Variant = kept.get(buffers.get_instance_id())
	if own != null:
		return _kept_texture(own, name, FORMATS[name], size)
	if buffers.has_texture(CONTEXT, name):
		return buffers.get_texture(CONTEXT, name)
	return buffers.create_texture(CONTEXT, name, FORMATS[name], USAGE, RenderingDevice.TEXTURE_SAMPLES_1, size, 1, 1, true, false)


func _kept_texture(own: Dictionary, name: StringName, format: RenderingDevice.DataFormat, size: Vector2i) -> RID:
	if own.has(name):
		var is_now := rd.texture_get_format(own[name])
		if is_now.width == size.x and is_now.height == size.y:
			return own[name]
		rd.free_rid(own[name])
	var f := RDTextureFormat.new()
	f.format = format
	f.width = size.x
	f.height = size.y
	f.usage_bits = USAGE | RenderingDevice.TEXTURE_USAGE_CAN_COPY_FROM_BIT
	own[name] = rd.texture_create(f, RDTextureView.new())
	return own[name]


static func _numbered(name: StringName, i: int) -> StringName:
	return StringName("%s%d" % [name, i])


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
