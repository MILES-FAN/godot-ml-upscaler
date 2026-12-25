# SPDX-License-Identifier: MIT
extends RefCounted
## Apple systems: MetalFX Temporal, which the engine has built in and draws itself. Main thread only.

const NAME := "MetalFX Temporal"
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


## Whether SSR or SSIL is on, which read the last frame.
static func needs_history(viewport: Viewport) -> bool:
	var camera := viewport.get_camera_3d()
	var world := viewport.find_world_3d()
	if camera == null or world == null:
		return false
	var environment := camera.environment if camera.environment else world.environment if world.environment else world.fallback_environment
	return environment != null and (environment.ssr_enabled or environment.ssil_enabled)


## The camera's auto exposure for View.Wish. Also makes the engine take the brightness of this frame as it is: it blends it with
## that of the last frame, which it loses with View.swap, except in the first frame after auto exposure was turned on.
static func take_exposure(viewport: Viewport, delta: float) -> PackedFloat32Array:
	var camera := viewport.get_camera_3d()
	var world := viewport.find_world_3d()
	if camera == null or world == null:
		return PackedFloat32Array()
	var attributes := camera.attributes if camera.attributes else world.camera_attributes
	if attributes == null or not attributes.auto_exposure_enabled:
		return PackedFloat32Array()
	# As the engine turns its settings into brightness.
	var low := 0.0
	var high := 0.0
	var physical := attributes as CameraAttributesPhysical
	var practical := attributes as CameraAttributesPractical
	if physical:
		low = pow(2.0, physical.auto_exposure_min_exposure_value) * 12.5 / physical.exposure_sensitivity
		high = pow(2.0, physical.auto_exposure_max_exposure_value) * 12.5 / physical.exposure_sensitivity
	elif practical:
		low = practical.auto_exposure_min_sensitivity * 0.125 / practical.exposure_sensitivity
		high = practical.auto_exposure_max_sensitivity * 0.125 / practical.exposure_sensitivity
	for on: bool in [false, true]:
		RenderingServer.camera_attributes_set_auto_exposure(attributes.get_rid(), on, low, high, attributes.auto_exposure_speed, attributes.auto_exposure_scale)
	return PackedFloat32Array([low, high, minf(attributes.auto_exposure_speed * delta, 1.0)])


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
		RenderingServer.viewport_set_scaling_3d_mode(viewport.get_viewport_rid(), METALFX if wanted else FSR2)
