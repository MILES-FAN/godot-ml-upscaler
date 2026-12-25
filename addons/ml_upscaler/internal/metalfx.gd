# SPDX-License-Identifier: MIT
extends RefCounted
## Apple systems: XeSS and AMD's libraries do not exist there, but the engine has MetalFX. It takes the place of the
## other upscalers wherever the graphics card and the render scale allow. Main thread only.

const FSR2 := RenderingServer.VIEWPORT_SCALING_3D_MODE_FSR2
const METALFX := RenderingServer.VIEWPORT_SCALING_3D_MODE_METALFX_TEMPORAL


static func supported() -> bool:
	var rd := RenderingServer.get_rendering_device() # null with the Compatibility renderer
	return rd != null and RenderingServer.get_current_rendering_method() == "forward_plus" \
			and rd.has_feature(RenderingDevice.SUPPORTS_METALFX_TEMPORAL)


## Whether it can draw this viewport as it is set now.
static func fits(viewport: Viewport) -> bool:
	if not supported() or viewport.scaling_3d_mode != Viewport.SCALING_3D_MODE_FSR2:
		return false
	var rd := RenderingServer.get_rendering_device()
	var scale := viewport.scaling_3d_scale # the limits are in millionths; outside of them the engine would warn
	return scale >= rd.limit_get(RenderingDevice.LIMIT_METALFX_TEMPORAL_SCALER_MIN_SCALE) / 1e6 \
			and scale <= rd.limit_get(RenderingDevice.LIMIT_METALFX_TEMPORAL_SCALER_MAX_SCALE) / 1e6


## Only the rendering server is told, the viewport's own property stays at FSR 2. Every frame, as a change of that
## property would undo it; without a change the server does nothing.
static func choose(viewport: Viewport, wanted: bool) -> void:
	if viewport.scaling_3d_mode == Viewport.SCALING_3D_MODE_FSR2:
		RenderingServer.viewport_set_scaling_3d_mode(viewport.get_viewport_rid(), METALFX if wanted and fits(viewport) else FSR2)
