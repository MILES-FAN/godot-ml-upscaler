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


## Godot for Apple systems runs MetalFX right after our effect on buffers in the mode that every other build of it ignores,
## and writes over what we drew. See View.swap.
static func engine_has_it() -> bool:
	return OS.has_feature("macos") or OS.has_feature("ios")


## Whether this viewport uses something that View.swap breaks: it reads the scene's colour or depth after the upscaler, or
## what the last frame left in the render buffers.
static func forbids_swap(viewport: Viewport) -> bool:
	var camera := viewport.get_camera_3d()
	var world := viewport.find_world_3d()
	if camera == null or world == null:
		return false
	var attributes := camera.attributes if camera.attributes else world.camera_attributes
	if attributes and attributes.auto_exposure_enabled or attributes is CameraAttributesPhysical: # the latter blurs by its lens
		return true
	var practical := attributes as CameraAttributesPractical
	if practical and (practical.dof_blur_far_enabled or practical.dof_blur_near_enabled):
		return true
	var environment := camera.environment if camera.environment else world.environment if world.environment else world.fallback_environment
	return environment != null and (environment.ssr_enabled or environment.ssil_enabled)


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
