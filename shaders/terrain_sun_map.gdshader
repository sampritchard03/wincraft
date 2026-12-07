shader_type canvas_item;
render_mode unshaded, blend_disabled;

// One sun shadow map (sun_shadows.gd): a square of the plane facing the sun,
// map_extent voxels across, centred on map_origin (which sits above the
// area it covers, towards the sun). Each texel marches a ray from there in
// the sun's light direction through the clipmap and stores how far it got
// before meeting solid ground (map_depth if it didn't), over map_depth, as
// 12 bits in red and green's high half; green's low half: how much light
// leaves it went through on the way let by (0..15; leaves are no ground,
// LEAF_ABSORB). A surface point is in shadow if it lies farther
// along its texel's ray than that (sun_map.gdshaderinc, sun_map_lit()).
//
// Drawn only when the map moves or the terrain changes, a strip at a time,
// rather than one ray to the sun for every pixel of every frame.
//
// Sky lets the sun in: a ray carries on through sky blocks, and after its
// first hit it looks on through the ground (SKY_REACH voxels of it) for
// where it comes out of a sky surface (a ceiling painted with sky, the
// underside of a sky block): from there it's lit again, like the open
// surface, until it next meets the ground. Blue: where it came out (rounded
// down), alpha: where it next met ground (rounded up), both 8 bits; none:
// blue 1, alpha 0. (The rounding puts any error inside the ground.)
//
// A ray that runs out of steps stores where it got to: what's beyond is
// shadowed. (Stored as reaching the bottom, lit, it left holes in the
// shadows that moved each time the map was drawn again: the far map's rays
// nearly all ran out.)

#include "res://shaders/terrain_common.gdshaderinc"

uniform vec3 map_origin;
uniform vec3 map_right; // the plane's axes (UV x, y)
uniform vec3 map_up;
uniform vec3 sun_dir; // towards the sun
uniform float map_extent = 256.0;
uniform float map_depth = 512.0;
// The rows drawn this time (UV y): a map is drawn a strip a frame, the rest
// kept (the viewport isn't cleared), so no one frame pays for all of it.
uniform float band_lo = 0.0;
uniform float band_hi = 1.0;
uniform int max_steps = 160;
const float MAT_SKY = 9.0; // VoxelWorld's
const float SKY_REACH = 160.0;

bool is_sky(vec3 q) {
	return abs(material_at(q).x - MAT_SKY) < 0.5;
}

void fragment() {
	if (UV.y < band_lo || UV.y >= band_hi) {
		discard;
	}
	vec2 ab = (UV - 0.5) * map_extent;
	vec3 start = map_origin + map_right * ab.x + map_up * ab.y;
	vec3 ray = -sun_dir;
	float t = 0.0;
	float t_prev = 0.0;
	float d_prev = -CLAMP;
	float hit = -1.0; // the first ground
	float relit = -1.0; // where it came out of a sky ceiling
	float hit2 = -1.0; // and the ground after that
	// 0: in the light; 1: past the first hit, looking for a sky ceiling; 2:
	// let in again by one.
	int phase = 0;
	float leaf_light = 1.0; // what got through leaves before the first ground
	for (int i = 0; i < max_steps; i++) {
		if (t > map_depth || (phase == 1 && t > hit + SKY_REACH)) {
			break;
		}
		float s;
		float far;
		vec3 q = start + ray * t;
		float d = density(q, s, far);
		if (phase == 1) {
			if (d > 0.0) {
				t_prev = t;
				d_prev = d;
				t += max(d * 0.8, 0.5 * s);
				continue;
			}
			if (d_prev > 0.0) {
				// Out of the ground, between t_prev and t: find where, and
				// whether what it came out of is sky.
				float a = t_prev;
				float b = t;
				for (int k = 0; k < 5; k++) {
					float m = 0.5 * (a + b);
					float sm;
					float fm;
					if (density(start + ray * m, sm, fm) > 0.0) {
						a = m;
					} else {
						b = m;
					}
				}
				if (is_sky(start + ray * (a - 0.3 * s))) {
					relit = b;
					phase = 2;
				}
			}
			t_prev = t;
			d_prev = d;
			t += max(step_length(d, far, s), 0.05 * s + 0.004 * t);
			continue;
		}
		if (d > 0.0 && is_leaves(q)) {
			// Leaves: on through them, losing some light (only before the
			// ground: past a sky ceiling, let in again whole).
			float through = max(d * 0.6, 0.5 * s);
			if (phase == 0) {
				leaf_light *= exp(-LEAF_ABSORB * through);
			}
			t_prev = t;
			d_prev = -0.01;
			t += through;
			continue;
		}
		if (d > 0.0) {
			if (is_sky(q)) {
				// Sky: the light goes on through it.
				t_prev = t;
				d_prev = -0.01;
				t += max(d * 0.6, 0.5 * s);
				continue;
			}
			// Where it crossed, between the last point in air and this one.
			float crossing = mix(t_prev, t, clamp(-d_prev / (d - d_prev), 0.0, 1.0));
			if (phase == 2) {
				hit2 = crossing;
				break;
			}
			hit = crossing;
			phase = 1;
			t_prev = t;
			d_prev = d;
			t += max(d * 0.8, 0.5 * s);
			continue;
		}
		t_prev = t;
		d_prev = d;
		t += max(step_length(d, far, s), 0.05 * s + 0.004 * t);
	}
	if (hit < 0.0) {
		hit = t; // (out of steps)
	}
	if (relit >= 0.0 && hit2 < 0.0) {
		hit2 = t >= map_depth ? map_depth : t;
	}
	// 12 bits over red (high 8) and green (low 4), and the leaves' light in
	// green's other 4: exact in an 8-bit target, so it's the same on every
	// GPU (sun_map_depth(), sun_map_leaf_light() read them back).
	float x = floor(clamp(hit / map_depth, 0.0, 1.0) * 4095.0 + 0.5);
	float high = floor(x / 16.0);
	float leaves = floor(clamp(leaf_light, 0.0, 1.0) * 15.0 + 0.5);
	float lit_from = relit >= 0.0 ? floor(clamp(relit / map_depth, 0.0, 1.0) * 255.0) / 255.0 : 1.0;
	float lit_to = relit >= 0.0 ? ceil(clamp(hit2 / map_depth, 0.0, 1.0) * 255.0) / 255.0 : 0.0;
	COLOR = vec4(high / 255.0, ((x - high * 16.0) * 16.0 + leaves) / 255.0, lit_from, lit_to);
}
