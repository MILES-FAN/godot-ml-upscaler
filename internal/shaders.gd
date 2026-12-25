# SPDX-License-Identifier: MIT
extends RefCounted
## The compute shaders. As text and not as .glsl files, which do not load before the editor has imported them.
## Bindings: first what a shader reads, then what it writes, see _run in passes.gd.

const PREPARE := """
#version 450
layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;
layout(set = 0, binding = 0) uniform sampler2D depth_buffer;
layout(set = 0, binding = 1) uniform sampler2D velocity_buffer;
layout(r32f, set = 0, binding = 2) uniform restrict writeonly image2D out_depth;
layout(rg16f, set = 0, binding = 3) uniform restrict writeonly image2D out_motion;
layout(push_constant, std430) uniform Params {
	mat4 reproject; // clip space of this frame to that of the last one, both without jitter
	vec2 size;
	vec2 pad;
} params;

void main() {
	ivec2 px = ivec2(gl_GlobalInvocationID.xy);
	if (any(greaterThanEqual(vec2(px), params.size))) {
		return;
	}
	float depth = texelFetch(depth_buffer, px, 0).r;
	vec2 motion = texelFetch(velocity_buffer, px, 0).rg;
	if (depth <= 0.0 || all(lessThanEqual(motion, vec2(-1.0)))) { // nothing drawn here: the camera's own motion
		vec2 uv = (vec2(px) + 0.5) / params.size;
		vec4 before = params.reproject * vec4(uv * 2.0 - 1.0, depth, 1.0);
		motion = before.xy / before.w * 0.5 + 0.5 - uv;
	}
	imageStore(out_depth, px, vec4(depth));
	imageStore(out_motion, px, vec4(motion, 0.0, 0.0));
}
"""

const COPY := """
#version 450
layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;
layout(set = 0, binding = 0) uniform sampler2D from;
layout(rgba16f, set = 0, binding = 1) uniform restrict writeonly image2D to;

void main() {
	ivec2 px = ivec2(gl_GlobalInvocationID.xy);
	if (all(lessThan(px, imageSize(to)))) {
		imageStore(to, px, texelFetch(from, px, 0));
	}
}
"""

## The camera's auto exposure, see Passes.restore. As the engine measures it: the average brightness of 8x8 blocks, again and
## again until one pixel is left; what does not fill a block at the right and lower edge is left out.
const AVERAGE := """
#version 450
layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;
layout(set = 0, binding = 0) uniform sampler2D from;
layout(r32f, set = 0, binding = 1) uniform restrict writeonly image2D to;
layout(push_constant, std430) uniform Params {
	ivec2 size; // of from
	int colors; // 1 = from is a picture, 0 = it is brightness already
	int pad;
} params;

void main() {
	ivec2 px = ivec2(gl_GlobalInvocationID.xy);
	if (any(greaterThanEqual(px, imageSize(to)))) {
		return;
	}
	ivec2 block = min(params.size - px * 8, ivec2(8));
	float sum = 0.0;
	for (int y = 0; y < block.y; y++) {
		for (int x = 0; x < block.x; x++) {
			vec3 c = texelFetch(from, px * 8 + ivec2(x, y), 0).rgb;
			sum += params.colors == 1 ? max(c.r, max(c.g, c.b)) : c.r;
		}
	}
	imageStore(to, px, vec4(sum / float(block.x * block.y)));
}
"""

const ADAPT := """
#version 450
layout(local_size_x = 1, local_size_y = 1, local_size_z = 1) in;
layout(set = 0, binding = 0) uniform sampler2D average;
layout(r32f, set = 0, binding = 1) uniform restrict image2D adapted; // the brightness the camera has got used to
layout(push_constant, std430) uniform Params {
	float low;
	float high;
	float share; // of the way to the new brightness, in one frame
	float first; // 1 = there is no last frame
} params;

void main() {
	float now = texelFetch(average, ivec2(0), 0).r;
	float last = params.first > 0.5 ? now : imageLoad(adapted, ivec2(0)).r;
	imageStore(adapted, ivec2(0), vec4(max(clamp(last + (now - last) * params.share, params.low, params.high), 1e-6)));
}
"""

## The picture made brighter or darker, so that its average is what the camera has got used to.
const EXPOSE := """
#version 450
layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;
layout(set = 0, binding = 0) uniform sampler2D from;
layout(set = 0, binding = 1) uniform sampler2D average;
layout(set = 0, binding = 2) uniform sampler2D adapted;
layout(rgba16f, set = 0, binding = 3) uniform restrict writeonly image2D to;

void main() {
	ivec2 px = ivec2(gl_GlobalInvocationID.xy);
	if (any(greaterThanEqual(px, imageSize(to)))) {
		return;
	}
	vec4 color = texelFetch(from, px, 0);
	float now = texelFetch(average, ivec2(0), 0).r;
	float wanted = texelFetch(adapted, ivec2(0), 0).r;
	color.rgb = now > 1e-5 ? color.rgb * (wanted / now) : color.rgb + wanted; // all black: nothing to scale
	imageStore(to, px, vec4(min(color.rgb, vec3(65000.0)), color.a));
}
"""

## Draws depth into a depth buffer, which no compute shader can write.
const DEPTH_VERTEX := """
#version 450
void main() {
	gl_Position = vec4(gl_VertexIndex == 1 ? 3.0 : -1.0, gl_VertexIndex == 2 ? 3.0 : -1.0, 0.0, 1.0); // covers the screen
}
"""

const DEPTH_FRAGMENT := """
#version 450
layout(set = 0, binding = 0) uniform sampler2D from;

void main() {
	gl_FragDepth = texelFetch(from, ivec2(gl_FragCoord.xy), 0).r;
}
"""

## The engine's debanding, see Passes.dither: less than one step of an 8-bit picture, in the engine's own fixed pattern. The engine adds
## it after tonemapping. Here comes before that, so the step is as large as it would be for a picture shown as it is.
const DITHER := """
#version 450
layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;
layout(rgba16f, set = 0, binding = 0) uniform restrict image2D picture;

void main() {
	ivec2 px = ivec2(gl_GlobalInvocationID.xy);
	if (any(greaterThanEqual(px, imageSize(picture)))) {
		return;
	}
	vec4 color = imageLoad(picture, px);
	vec3 noise = fract(vec3(dot(vec2(171.0, 231.0), vec2(px) + 0.5)) / vec3(103.0, 71.0, 97.0)) - 0.5;
	vec3 step_size = max(2.2749 * pow(max(color.rgb, vec3(0.0)), vec3(0.58333)), vec3(1.0 / 12.92)) / 255.0; // of sRGB, in linear light
	imageStore(picture, px, vec4(max(color.rgb + noise * step_size, vec3(0.0)), color.a));
}
"""

const MASK := """
#version 450
layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;
layout(set = 0, binding = 0) uniform sampler2D after_buffer;
layout(set = 0, binding = 1) uniform sampler2D before_buffer;
layout(set = 0, binding = 2) uniform sampler2D depth_buffer; // larger = closer
layout(set = 0, binding = 3) uniform sampler2D motion_buffer;
layout(set = 0, binding = 4) uniform sampler2D last_layer;
layout(rgba16f, set = 0, binding = 5) uniform restrict writeonly image2D out_layer;
layout(r8, set = 0, binding = 6) uniform restrict writeonly image2D out_mask;
layout(push_constant, std430) uniform Params {
	vec2 size;
	float known; // 1 = last_layer is that of the last frame
	float pad;
} params;

shared vec4 near[100]; // this group and a rim of one pixel: rgb = what the transparent things add or take away, a = brightness
shared float depths[100];

float brightest(vec3 c) {
	return max(c.r, max(c.g, c.b));
}
ivec2 inside(ivec2 px) {
	return clamp(px, ivec2(0), ivec2(params.size) - 1);
}

void main() {
	ivec2 px = ivec2(gl_GlobalInvocationID.xy);
	ivec2 local = ivec2(gl_LocalInvocationID.xy);
	ivec2 corner = px - local - 1;
	for (int i = int(gl_LocalInvocationIndex); i < 100; i += 64) {
		ivec2 at = inside(corner + ivec2(i % 10, i / 10));
		vec3 after = texelFetch(after_buffer, at, 0).rgb;
		vec3 before = texelFetch(before_buffer, at, 0).rgb;
		depths[i] = texelFetch(depth_buffer, at, 0).r;
		near[i] = vec4(after - before, max(max(brightest(after), brightest(before)), 1e-4));
	}
	barrier();
	if (any(greaterThanEqual(vec2(px), params.size))) {
		return;
	}
	vec3 own = near[local.x + 1 + 10 * (local.y + 1)].rgb;
	imageStore(out_layer, px, vec4(own, any(notEqual(own, vec3(0.0))) ? 1.0 : 0.0));
	// The upscalers follow the motion of what is behind, along edges that of the closest thing around. There the layer
	// must have looked like it does now: true for a pane in front of a wall, wrong for a particle that arrives and for
	// the place it has just left.
	float mask = 0.0;
	ivec2 closest = ivec2(1);
	for (int i = 0; i < 9; i++) {
		ivec2 at = ivec2(i % 3, i / 3);
		if (depths[local.x + at.x + 10 * (local.y + at.y)] > depths[local.x + closest.x + 10 * (local.y + closest.y)]) {
			closest = at;
		}
	}
	ivec2 from = px + ivec2(round(texelFetch(motion_buffer, inside(px + closest - 1), 0).rg * params.size));
	if (params.known > 0.0 && from == inside(from)) {
		// Most of a picture has nothing transparent, now or then. Nine filtered reads tell for the 25 pixels needed.
		float found = 0.0;
		for (int i = 0; i < 9; i++) {
			vec4 c = near[local.x + i % 3 + 10 * (local.y + i / 3)];
			found += dot(abs(c.rgb), vec3(1.0));
			vec2 at = vec2(from) + 0.5 + vec2(i % 3, i / 3) * 2.0 - 1.5; // between two pixels, twice, then one beyond
			found += textureLod(last_layer, at / vec2(textureSize(last_layer, 0)), 0.0).a;
		}
		if (found > 0.0) {
			vec3 last[25];
			for (int i = 0; i < 25; i++) {
				last[i] = texelFetch(last_layer, inside(from + ivec2(i % 5, i / 5) - 2), 0).rgb;
			}
			// Each pixel may match any neighbour, as the jitter samples another spot in each frame. That misses the
			// outermost pixel of an edge, so the answer is the worst one of the nine around.
			for (int n = 0; n < 9; n++) {
				ivec2 at = ivec2(n % 3, n / 3);
				vec4 layer = near[local.x + at.x + 10 * (local.y + at.y)];
				vec3 low = vec3(1e9);
				vec3 high = vec3(-1e9);
				for (int i = 0; i < 9; i++) {
					vec3 c = last[at.x + i % 3 + 5 * (at.y + i / 3)];
					low = min(low, c);
					high = max(high, c);
				}
				float change = brightest(max(max(low - layer.rgb, layer.rgb - high), vec3(0.0)));
				mask = max(mask, smoothstep(0.02, 0.2, change / layer.a));
			}
		}
	}
	imageStore(out_mask, px, vec4(mask));
}
"""

## For MetalFX, which the engine gives no mask and which does not sharpen: takes the mask through the motion and sharpens what
## goes in. The sharpening is that of AMD's RCAS (MIT, see licenses/), on colours squeezed into 0 to 1.
const METALFX_INPUT := """
#version 450
layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;
layout(set = 0, binding = 0) uniform sampler2D color_buffer;
layout(set = 0, binding = 1) uniform sampler2D motion_buffer;
layout(set = 0, binding = 2) uniform sampler2D mask_buffer;
layout(rgba16f, set = 0, binding = 3) uniform restrict writeonly image2D out_color;
layout(rg16f, set = 0, binding = 4) uniform restrict writeonly image2D out_motion;
layout(push_constant, std430) uniform Params {
	vec2 size;
	float sharpness; // 0 = none
	float reset; // 1 = no history anywhere
} params;

const vec2 NOWHERE = vec2(4.0); // far outside of the last picture: MetalFX finds no history there and takes this frame alone

float brightest(vec3 c) {
	return max(c.r, max(c.g, c.b));
}
vec3 squeezed(ivec2 px) {
	vec3 c = max(texelFetch(color_buffer, clamp(px, ivec2(0), ivec2(params.size) - 1), 0).rgb, vec3(0.0));
	return c / (1.0 + brightest(c));
}

void main() {
	ivec2 px = ivec2(gl_GlobalInvocationID.xy);
	if (any(greaterThanEqual(vec2(px), params.size))) {
		return;
	}
	vec4 color = texelFetch(color_buffer, px, 0);
	float mask = texelFetch(mask_buffer, px, 0).r;
	if (params.sharpness > 0.0) {
		vec3 up = squeezed(px + ivec2(0, -1));
		vec3 left = squeezed(px + ivec2(-1, 0));
		vec3 own = squeezed(px);
		vec3 right = squeezed(px + ivec2(1, 0));
		vec3 down = squeezed(px + ivec2(0, 1));
		vec3 low = min(min(up, left), min(right, down));
		vec3 high = max(max(up, left), max(right, down));
		// As strong as it can be without leaving 0 to 1.
		vec3 to_black = min(low, own) / max(4.0 * high, vec3(1e-5));
		vec3 to_white = (1.0 - max(high, own)) / min(4.0 * low - 4.0, vec3(-1e-5));
		float lobe = clamp(brightest(max(-to_black, to_white)), -0.1875, 0.0) * params.sharpness;
		vec3 c = (lobe * (up + left + right + down) + own) / (4.0 * lobe + 1.0);
		// Brighter than all around only by half, and rain and sparks not at all: they would flicker, and the camera's auto
		// exposure, for which the brightest pixels count most, would darken the picture.
		vec3 top = max(high, own);
		c = clamp(min(c, mix(mix(c, top, 0.5), top, mask)), vec3(0.0), vec3(0.99998));
		color.rgb = c / (1.0 - brightest(c));
	}
	bool useless = params.reset > 0.5 || mask > 0.3;
	imageStore(out_color, px, color);
	imageStore(out_motion, px, vec4(useless ? NOWHERE : texelFetch(motion_buffer, px, 0).rg, 0.0, 0.0));
}
"""

const UPSCALE := """
#version 450
layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;
layout(set = 0, binding = 0) uniform sampler2D color_buffer;
layout(set = 0, binding = 1) uniform sampler2D depth_buffer;
layout(set = 0, binding = 2) uniform sampler2D motion_buffer;
layout(set = 0, binding = 3) uniform sampler2D mask_buffer;
layout(rgba16f, set = 0, binding = 4) uniform restrict writeonly image2D out_color;
layout(push_constant, std430) uniform Params {
	uint marker[4]; // the native part looks for these, then takes its job
	uint job;
	float width;
	float height;
	float pad;
} params;

void main() {
	vec2 size = vec2(params.width, params.height);
	vec2 px = vec2(gl_GlobalInvocationID.xy);
	if (any(greaterThanEqual(px, size))) {
		return;
	}
	vec2 uv = (px + 0.5) / size;
	vec3 color = textureLod(color_buffer, uv, 0.0).rgb;
	if (params.pad > 0.0) { // never: keeps all bindings in the shader
		color += textureLod(depth_buffer, uv, 0.0).r + textureLod(motion_buffer, uv, 0.0).rgr + textureLod(mask_buffer, uv, 0.0).r;
	}
	imageStore(out_color, ivec2(px), vec4(color, 1.0));
}
"""
