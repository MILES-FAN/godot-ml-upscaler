# SPDX-License-Identifier: MIT
extends CompositorEffect
## Keeps a copy of the picture from just before the transparent things are drawn. See MLUpscaler.transparency_mask.

const Passes := preload("passes.gd")
const View := preload("view.gd")

var passes: Passes
var copied := false # in this frame, for the viewport being drawn


func _init() -> void:
	effect_callback_type = EFFECT_CALLBACK_TYPE_PRE_TRANSPARENT
	access_resolved_color = true


func _render_callback(_type: int, data: RenderData) -> void:
	var keep := self # see MLUpscaler._render_callback
	if keep == null:
		return
	var buffers := data.get_render_scene_buffers() as RenderSceneBuffersRD
	# Our textures are there from the first frame we draw on, and never when MetalFX itself uses this mode.
	copied = passes.ready and buffers != null and buffers.get_scaling_3d_mode() == View.MODE_OURS \
			and buffers.has_texture(Passes.CONTEXT, &"depth")
	if copied:
		passes.copy_before(buffers)
