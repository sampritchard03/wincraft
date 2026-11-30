shader_type spatial;
render_mode unshaded, cull_disabled, depth_draw_always, shadows_disabled;

// Raymarches the SculptTerrain density clipmap. Drawn on a quad that covers
// the screen; each pixel steps along its view ray through the finest clipmap
// level that contains the current point, then shades the hit with a sun
// shadow ray and ambient occlusion through the same data. The physics
// bodies' spheres (DensityBody3D) are drawn here too, lit the same way.
// Writes depth so ordinary meshes (the brush preview) sit in the scene.
//
// Where each pixel's ray hits the terrain comes from terrain_prepass.gdshader
// (the march pass), which marches them all first, in a pass of its own (see
// there why); this shader shades what it found.

#include "res://shaders/terrain_common.gdshaderinc"
#include "res://shaders/terrain_shadow.gdshaderinc"

// The march pass's results (see terrain_prepass.gdshader, decode_hit()).
uniform sampler2D prepass_texture : filter_nearest;
// The body pass's (terrain_bodies.gdshader, decode_body_hit()).
uniform sampler2D body_texture : filter_nearest;

uniform vec3 sun_direction = vec3(0.45, 0.75, 0.35);
uniform vec3 sun_color : source_color = vec3(1.0, 0.94, 0.82);
uniform vec3 sky_color : source_color = vec3(0.45, 0.62, 0.88);
uniform vec3 horizon_color : source_color = vec3(0.78, 0.84, 0.9);
// Block textures, one layer per material (SculptTerrain.get_material_names()
// order), 16 texels per voxel. Set by world.gd.
uniform sampler2DArray block_textures : source_color, filter_nearest_mipmap, repeat_enable;

// The sea (terrain worlds): still water at sea_level wherever open air
// there has nothing solid straight above it (so caves and overhangs stay
// dry, while a pit dug below sea level in the open fills).
uniform bool has_sea = false;
uniform float sea_level = 0.0;
uniform vec3 water_tint : source_color = vec3(0.24, 0.42, 0.86);
// Light through water falls to 1/e over this many voxels: how far down the
// sea floor shows, and how far you can see underwater.
uniform float water_clarity = 7.0;
// Ripples on the surface (res://assets/block/water.png, set by world.gd).
uniform sampler2D water_texture : filter_nearest_mipmap, repeat_enable;
uniform float ambient_strength : hint_range(0.0, 1.0) = 0.45;
// Off (J in the game, for painting): no sun shadows or ambient occlusion,
// so colours read as they are.
uniform bool shadows_on = true;

// The selection (SculptTerrain.select_*()): a mask over its bounding box,
// a texel per selection_cell points from selection_origin, layer = z.
uniform bool selection_on = false;
uniform sampler2DArray selection_mask : filter_nearest;
uniform vec3 selection_origin;
uniform float selection_cell = 1.0;
uniform vec3 selection_dims;
uniform vec3 selection_tint : source_color = vec3(1.0, 0.55, 0.12);

// Whether the terrain at p (normal n) is selected: the lattice point just
// inside the surface.
bool selected_at(vec3 p, vec3 n) {
	vec3 q = floor((floor(p - n * 0.6 + 0.5) - selection_origin) / selection_cell);
	if (any(lessThan(q, vec3(0.0))) || any(greaterThanEqual(q, selection_dims))) {
		return false;
	}
	return texelFetch(selection_mask, ivec3(q), 0).r > 0.5;
}

// Edited chunks store open air as at most DENSITY_CLAMP (127/16) voxels from
// a surface, at every level, though it may be much farther. To shadows and
// ambient occlusion that would look like a surface just out of reach all
// over an edited chunk, darkening it once coarse levels (whose samples reach
// farther than that) are used there. So distances approaching that limit
// count less and less as a nearby surface.
const float EDITED_AIR = 127.0 / 16.0;
float nearby(float d) {
	return 1.0 - smoothstep(EDITED_AIR - 2.0, EDITED_AIR - 0.05, -d);
}


vec3 normal_at(vec3 p, float scale) {
	float e = 0.5 * scale;
	vec3 g = vec3(0.0);
	for (int k = 0; k < 4; k++) {
		vec3 dir = tetra_direction(k);
		g += dir * density_only(p + dir * e);
	}
	// Density grows into the solid. If the samples can't tell (all equal),
	// fall back to facing up rather than a NaN that shades as garbage.
	float len = length(g);
	return len > 1e-6 ? -g / len : vec3(0.0, 1.0, 0.0);
}

float ambient_occlusion(vec3 p, vec3 n, float scale) {
	float occlusion = 0.0;
	float weight = 1.0;
	for (int i = 1; i <= 3; i++) {
		float h = float(i) * 1.5 * scale;
		float d = density_only(p + n * h);
		occlusion += weight * nearby(d) * clamp(h + d, 0.0, h) / h; // how much closer the surface is than h
		weight *= 0.6;
	}
	return clamp(1.0 - 0.35 * occlusion, 0.0, 1.0);
}

// Voxels one repeat of a block texture (and the sea's ripples) covers.
uniform float texture_size = 8.0;

// A block texture projected along the axis the surface faces most (blending
// only where two are close, so the pixel art stays crisp). p_footprint: how
// wide a pixel is there, in voxels, which picks the mip level.
vec3 block_albedo(vec3 p_position, vec3 n, int block, float p_footprint) {
	// One texture (16 texels) across texture_size voxels, wrapped to one
	// repeat here, so the coordinates stay small however far from the origin
	// (kinder to a mobile GPU's texture unit). The mip level is explicit, so
	// the wrap leaves no seam.
	vec3 p = fract(p_position / texture_size);
	float lod = max(log2(p_footprint * 16.0 / texture_size), 0.0);
	vec3 w = pow(abs(n), vec3(8.0));
	w /= w.x + w.y + w.z;
	float layer = float(block);
	vec3 c = vec3(0.0);
	if (w.x > 0.01) {
		c += w.x * textureLod(block_textures, vec3(p.z * sign(n.x), -p.y, layer), lod).rgb;
	}
	if (w.y > 0.01) {
		c += w.y * textureLod(block_textures, vec3(p.x, p.z * sign(n.y), layer), lod).rgb;
	}
	if (w.z > 0.01) {
		c += w.z * textureLod(block_textures, vec3(-p.x * sign(n.z), -p.y, layer), lod).rgb;
	}
	return c;
}

// The topmost ground's height at a column position, interpolated between
// the four columns around it (so shorelines are smooth curves).
// Whether nothing solid is straight above p, as far as the clipmap knows:
// a march straight up until it leaves the terrain (or runs out of steps,
// which counts as open).
const int SKY_STEPS = 48;
bool open_sky(vec3 p) {
	float t = 0.5;
	for (int i = 0; i < SKY_STEPS; i++) {
		float s;
		float far;
		float d = density(p + vec3(0.0, t, 0.0), s, far);
		if (d > 0.0) {
			return false;
		}
		t += max(step_length(d, far, s), 0.5 * s + 0.02 * t);
	}
	return true;
}

// Water at p (on or below sea level): open air with open sky above.
bool in_sea(vec3 p) {
	return density_only(p) < 0.0 && open_sky(p);
}

// How much light gets through p_distance voxels of water, per colour: red
// fades fastest, blue slowest (so shallows look turquoise, depths blue).
vec3 water_transmission(float p_distance) {
	vec3 absorb = vec3(1.6, 0.75, 0.45);
	return exp(-p_distance * absorb / water_clarity);
}

// The sky's colour in a direction, without the sun.
vec3 sky_base(vec3 rd) {
	vec3 c = mix(horizon_color, sky_color, sqrt(clamp(rd.y, 0.0, 1.0)));
	return mix(c, horizon_color * 0.6, clamp(-rd.y * 3.0, 0.0, 1.0));
}

vec3 sky(vec3 rd, vec3 sun) {
	return sky_base(rd) + sun_color * pow(max(dot(rd, sun), 0.0), 400.0) * 2.0;
}

// What a ray sees, given what it hits otherwise (t_ground, -1 for sky, and
// its colour), once the sea is added. From above: the surface (where the
// ray meets sea_level, exactly), reflecting the sky over the ground below,
// which fades into the water's colour with depth. From underwater: fog up to
// the ground or the surface. r_t_seen: distance for the haze (-1 = none).
vec3 sea_view(vec3 ro, vec3 rd, float t_ground, vec3 ground_color, vec3 sun, float cone, inout float r_t_seen) {
	vec3 scatter = water_tint * (0.22 + 0.3 * max(sun.y, 0.0)); // light the water itself sends back
	if (ro.y < sea_level) {
		if (!in_sea(ro)) {
			return ground_color; // below sea level but dry (a cave)
		}
		float t_surface = rd.y > 0.0 ? (sea_level - ro.y) / rd.y : 1e6;
		bool ground_first = t_ground >= 0.0 && t_ground <= t_surface;
		r_t_seen = -1.0;
		vec3 beyond = ground_first ? ground_color : scatter * 2.0; // the surface from below: bright
		return mix(scatter, beyond, water_transmission(ground_first ? t_ground : t_surface));
	}
	if (rd.y >= 0.0) {
		return ground_color;
	}
	float t_sea = (sea_level - ro.y) / rd.y;
	if (t_ground >= 0.0 && t_ground <= t_sea) {
		// The ray hit ground before reaching the surface. Ground hits are
		// only as close as about a pixel's width, so over shallow water a
		// ray can "hit" the sea floor just short of the surface. If the
		// ray then carries on to the surface through air, that's what
		// happened; ground in between means land in front of the water.
		if (t_sea - t_ground > 4.0 * HIT_LIMIT) {
			return ground_color;
		}
		for (int k = 1; k <= 3; k++) {
			if (density_only(ro + rd * mix(t_ground, t_sea, float(k) / 4.0)) > 0.0) {
				return ground_color;
			}
		}
	}
	vec3 q = ro + rd * t_sea;
	float scale;
	float unused;
	float d = density(q, scale, unused);
	if (d >= 0.0 || !open_sky(q)) {
		return ground_color; // the ground rises through sea level here, or the sea is roofed over
	}
	// How much water the ray crosses: as far as it goes to the ground below,
	// and at least what the distance from q down to the nearest ground
	// (the density there) says, followed along the view as if the bottom
	// were level. The second is smooth where hits are rough (far away).
	float through = t_ground < 0.0 ? 1e3 : max(t_ground - t_sea, -d / max(-rd.y, 0.15));
	vec3 below = mix(scatter, ground_color, water_transmission(through));
	// The water texture as ripples, at the blocks' scale (see texture_size).
	float lod = max(log2(cone * t_sea * 16.0 / texture_size), 0.0);
	float ripple = textureLod(water_texture, fract(q.xz / texture_size), lod).r;  // (wrapped: see block_albedo())
	below *= 0.7 + 0.7 * ripple;
	float fresnel = 0.02 + 0.98 * pow(1.0 - abs(rd.y), 5.0);
	r_t_seen = t_sea;
	return mix(below, sky(reflect(rd, vec3(0.0, 1.0, 0.0)), sun), fresnel);
}

// --- Water (SculptTerrain's water simulation, gdextension/src/water.h) ---
// Every point of the world has a tag: whose water it may hold. A 3D table
// with an entry per 32^3 chunk of the whole world (wrapping in x and z like
// the world): 0, untracked (the sea's open-sky rule above, as before); under
// 256 one tag for all of the chunk; else 256 + a page of water_atlas, a
// byte per point. Tags: 1 dry; 2 the sea; 3..127 a lake (its level in
// water_levels); 128 and up flowing water, (tag - 128) / 126 of the point's
// cube full from the bottom. A point is under water if it's air and below
// its body's level.
uniform bool water_on = false;
// Debugging: paints cyan where the open-sky rule (the sea before the water
// simulation) draws sea and the water doesn't.
uniform bool water_debug = false;
// (R16 float, whole numbers; R8: whole bytes. Read with texelFetch.)
uniform sampler3D water_table : filter_nearest;
uniform sampler3D water_atlas : filter_nearest;
uniform ivec3 water_chunks = ivec3(1, 1, 1); // the table's size (x and z powers of 2)
uniform int water_chunk_y0 = 0; // the chunk y of its first layer
uniform int water_atlas_pages = 8; // pages per side of the atlas
uniform float water_levels[128];
// The lakes nearest the camera (Water::MAX_DRAWN_BODIES): their boxes (in
// the camera's repeat of the world); lo.w the tag, hi.w the level.
uniform int water_body_count = 0;
uniform vec4 water_body_lo[16];
uniform vec4 water_body_hi[16];
// Boxes round the flowing water (Water::MAX_DRAWN_FLOWS).
uniform int water_flow_count = 0;
uniform vec4 water_flow_lo[8];
uniform vec4 water_flow_hi[8];

const uint TAG_UNTRACKED = 0u;
const uint TAG_DRY = 1u;
const uint TAG_SEA = 2u;
const uint FLOW_BASE = 128u; // Water::FLOW_BASE
const float FLOW_SCALE = 126.0; // Water::FLOW_SCALE

uint water_tag_at(ivec3 v) {
	ivec3 c = v >> 5;
	c.y -= water_chunk_y0;
	if (c.y < 0 || c.y >= water_chunks.y) {
		return TAG_DRY;
	}
	c.x = c.x & (water_chunks.x - 1);
	c.z = c.z & (water_chunks.z - 1);
	uint e = uint(texelFetch(water_table, c, 0).r + 0.5);
	if (e < 256u) {
		return e;
	}
	int page = int(e) - 256;
	int n = water_atlas_pages;
	ivec3 o = ivec3(page % n, (page / n) % n, page / (n * n)) * 32;
	return uint(texelFetch(water_atlas, o + (v & ivec3(31)), 0).r * 255.0 + 0.5);
}

uint water_tag(vec3 p) {
	return water_tag_at(ivec3(floor(p + 0.5)));
}

float water_tag_level(uint t) {
	if (t == TAG_SEA) {
		return has_sea ? sea_level : -1e9;
	}
	if (t >= 3u && t < FLOW_BASE) {
		return water_levels[int(t)];
	}
	return -1e9;
}

// The top of the water p is in (or -1e9: it isn't in water).
float water_above(vec3 p) {
	ivec3 v = ivec3(floor(p + 0.5));
	uint t = water_tag_at(v);
	if (t >= FLOW_BASE) {
		float top = float(v.y) - 0.5 + float(t - FLOW_BASE) / FLOW_SCALE;
		return p.y < top ? top : -1e9;
	}
	if (t == TAG_UNTRACKED) {
		return has_sea && p.y < sea_level && in_sea(p) ? sea_level : -1e9;
	}
	float level = water_tag_level(t);
	return p.y < level && density_only(p) < 0.0 ? level : -1e9;
}

// Whether a water surface at q (on body p_tag's level) is really there: q
// is in its region (the sea, in untracked chunks: under open sky) and in air.
bool water_surface_at(vec3 q, uint p_tag) {
	uint t = water_tag(q - vec3(0.0, 0.25, 0.0));
	if (p_tag == TAG_SEA && t == TAG_UNTRACKED) {
		return density_only(q) < 0.0 && open_sky(q);
	}
	return t == p_tag && density_only(q) < 0.0;
}

// Whether water t_w along the ray is in front of the ground the ray hit
// (t_ground): as sea_view() tells shallow water from land in front of it.
bool water_before_ground(vec3 ro, vec3 rd, float t_w, float t_ground) {
	if (t_ground < 0.0 || t_ground > t_w) {
		return true;
	}
	if (t_w - t_ground > 4.0 * HIT_LIMIT) {
		return false;
	}
	for (int k = 1; k <= 3; k++) {
		if (density_only(ro + rd * mix(t_ground, t_w, float(k) / 4.0)) > 0.0) {
			return false;
		}
	}
	return true;
}

// Whether chunk c (of 32^3 points: point v's cube is v +- 0.5) has a page:
// only those can hold flowing water.
bool water_chunk_paged(ivec3 c) {
	c.y -= water_chunk_y0;
	if (c.y < 0 || c.y >= water_chunks.y) {
		return false;
	}
	c.x = c.x & (water_chunks.x - 1);
	c.z = c.z & (water_chunks.z - 1);
	return texelFetch(water_table, c, 0).r > 255.5; // (entries of 256 and up)
}

// The top of flowing water at point v (tag t: its amount): that much water
// over the ground in its cube (the ground runs between the points, not on
// the cube's floor: else thin water would hide under the ground drawn), or
// over the cube's floor with water or air below.
float flow_top(ivec3 v, uint t) {
	float a = float(t - FLOW_BASE) / FLOW_SCALE;
	float floor_y = float(v.y) - 0.5;
	float d_below = density_only(vec3(v) - vec3(0.0, 1.0, 0.0));
	if (d_below > 0.0) {
		float d_here = min(density_only(vec3(v)), -1e-3);
		floor_y = max(floor_y, float(v.y) - 1.0 + d_below / (d_below - d_here));
	}
	return min(floor_y + a, float(v.y) + 0.5);
}

// The top of the water around flowing water at point v (whose top is
// p_own): a neighbour's water top, its own height where it's solid (a wall
// doesn't pull the surface), or the floor where it's dry (the water's edge).
float flow_side_top(ivec3 n, float p_own) {
	uint t = water_tag_at(n);
	if (t >= FLOW_BASE) {
		return flow_top(n, t);
	}
	float level = water_tag_level(t);
	if (level > float(n.y) - 0.5) {
		return min(level, float(n.y) + 0.5);
	}
	if (density_only(vec3(n)) > 0.0) {
		return p_own;
	}
	return float(n.y) - 0.5;
}

// The nearest flowing water along the ray between t_a and t_b, point by
// point: its distance (or -1) and the surface's normal. A point's water is
// its cube up to a plane through its own height at the middle, sloped
// towards its neighbours' (so streams and puddles look smooth, not stepped),
// or the whole cube with water above it.
const int FLOW_STEPS = 112; // (a chunk's worth of points, corner to corner)
float flow_cells(vec3 ro, vec3 inv, ivec3 stp, float t_a, float t_b, out vec3 r_n) {
	vec3 rd = 1.0 / inv;
	vec3 delta = abs(inv);
	ivec3 v = ivec3(floor(ro + (t_a + 1e-3) / inv + 0.5));
	vec3 next = (vec3(v) + 0.5 * vec3(stp) - ro) * inv;
	for (int i = 0; i < FLOW_STEPS; i++) {
		uint t = water_tag_at(v);
		if (t >= FLOW_BASE) {
			float own = flow_top(v, t);
			vec2 slope = vec2(0.0);
			if (water_tag_at(v + ivec3(0, 1, 0)) >= FLOW_BASE) {
				own = float(v.y) + 0.5; // (full: water above)
			} else {
				slope.x = flow_side_top(v + ivec3(1, 0, 0), own) - flow_side_top(v - ivec3(1, 0, 0), own);
				slope.y = flow_side_top(v + ivec3(0, 0, 1), own) - flow_side_top(v - ivec3(0, 0, 1), own);
				slope = clamp(slope * 0.5, vec2(-1.0), vec2(1.0));
			}
			vec3 ca = (vec3(v) - 0.5 - ro) * inv;
			vec3 cb = (vec3(v) + 0.5 - ro) * inv;
			vec3 cmin = min(ca, cb);
			vec3 cmax = max(ca, cb);
			float e0 = max(max(cmin.x, cmin.y), cmin.z);
			float e1 = min(min(cmax.x, cmax.y), cmax.z);
			// Below the plane y = own + slope . (xz - v.xz): dot(N, p) <= d.
			vec3 pn = vec3(-slope.x, 1.0, -slope.y);
			float d = own - slope.x * float(v.x) - slope.y * float(v.z);
			float denom = dot(pn, rd);
			float num = d - dot(pn, ro);
			bool top_face = false;
			if (abs(denom) < 1e-6) {
				if (num < 0.0) {
					e1 = -1.0;
				}
			} else if (denom < 0.0) {
				float tp = num / denom;
				if (tp >= e0) {
					e0 = tp;
					top_face = true;
				}
			} else {
				e1 = min(e1, num / denom);
			}
			if (e0 <= e1 && e1 > 0.0) {
				if (e0 > t_b) {
					return -1.0;
				}
				if (top_face) {
					r_n = normalize(pn);
				} else if (cmin.x >= cmin.y && cmin.x >= cmin.z) {
					r_n = vec3(-float(stp.x), 0.0, 0.0);
				} else if (cmin.y >= cmin.z) {
					r_n = vec3(0.0, -float(stp.y), 0.0);
				} else {
					r_n = vec3(0.0, 0.0, -float(stp.z));
				}
				if (!top_face && r_n.y == 0.0) {
					// A cube's side: mostly the surface's way up, so a stream's
					// steps don't glint like mirrors.
					r_n = normalize(r_n * 0.4 + normalize(pn));
				}
				return max(e0, 0.0);
			}
		}
		float tn = min(min(next.x, next.y), next.z);
		if (tn > t_b) {
			return -1.0;
		}
		if (next.x <= next.y && next.x <= next.z) {
			v.x += stp.x;
			next.x += delta.x;
		} else if (next.y <= next.z) {
			v.y += stp.y;
			next.y += delta.y;
		} else {
			v.z += stp.z;
			next.z += delta.z;
		}
	}
	return -1.0;
}

// The nearest flowing water along the ray inside box [lo, hi], up to
// t_max: its distance (or -1) and the face's normal. Steps chunk by chunk,
// and point by point only through chunks with a page.
const int FLOW_CHUNK_STEPS = 48;
float flow_hit(vec3 ro, vec3 rd, vec3 lo, vec3 hi, float t_max, out vec3 r_n) {
	r_n = vec3(0.0, 1.0, 0.0);
	vec3 rs = vec3(abs(rd.x) < 1e-6 ? 1e-6 : rd.x, abs(rd.y) < 1e-6 ? 1e-6 : rd.y, abs(rd.z) < 1e-6 ? 1e-6 : rd.z);
	vec3 inv = 1.0 / rs;
	vec3 ta = (lo - ro) * inv;
	vec3 tb = (hi - ro) * inv;
	vec3 tmin = min(ta, tb);
	vec3 tmax = max(ta, tb);
	float t0 = max(max(max(tmin.x, tmin.y), tmin.z), 0.0);
	float t1 = min(min(min(tmax.x, tmax.y), tmax.z), t_max);
	if (t0 >= t1) {
		return -1.0;
	}
	ivec3 stp = ivec3(sign(rs));
	ivec3 c = ivec3(floor((ro + rs * (t0 + 1e-3) + 0.5) / 32.0));
	vec3 cdelta = abs(inv) * 32.0;
	vec3 cnext = (vec3(c * 32) - 0.5 + 32.0 * max(vec3(stp), vec3(0.0)) - ro) * inv;
	float tc = t0;
	for (int k = 0; k < FLOW_CHUNK_STEPS; k++) {
		float tc_end = min(min(min(cnext.x, cnext.y), cnext.z), t1);
		if (water_chunk_paged(c)) {
			float t = flow_cells(ro, inv, stp, tc, tc_end, r_n);
			if (t >= 0.0) {
				return t;
			}
		}
		if (tc_end >= t1) {
			return -1.0;
		}
		tc = tc_end;
		if (cnext.x <= cnext.y && cnext.x <= cnext.z) {
			c.x += stp.x;
			cnext.x += cdelta.x;
		} else if (cnext.y <= cnext.z) {
			c.y += stp.y;
			cnext.y += cdelta.y;
		} else {
			c.z += stp.z;
			cnext.z += cdelta.z;
		}
	}
	return -1.0;
}

// sea_view() for the water simulation: the nearest surface of the sea, a
// lake or flowing water in front of the ground, or the fog when under one.
vec3 water_view(vec3 ro, vec3 rd, float t_ground, vec3 ground_color, vec3 sun, float cone, inout float r_t_seen) {
	vec3 scatter = water_tint * (0.22 + 0.3 * max(sun.y, 0.0));
	float above = water_above(ro);
	if (above > -1e8) {
		float t_surface = rd.y > 0.0 ? (above - ro.y) / rd.y : 1e6;
		bool ground_first = t_ground >= 0.0 && t_ground <= t_surface;
		r_t_seen = -1.0;
		vec3 beyond = ground_first ? ground_color : scatter * 2.0;
		return mix(scatter, beyond, water_transmission(ground_first ? t_ground : t_surface));
	}
	float t_end = t_ground >= 0.0 ? t_ground + 4.0 * HIT_LIMIT : view_distance();
	float best = 1e9;
	vec3 n = vec3(0.0, 1.0, 0.0);
	bool flowing = false;
	if (has_sea && rd.y < 0.0 && ro.y > sea_level) {
		float t = (sea_level - ro.y) / rd.y;
		if (water_debug && t < t_end) {
			vec3 q = ro + rd * t;
			bool old_rule = density_only(q) < 0.0 && open_sky(q) && water_before_ground(ro, rd, t, t_ground);
			bool new_rule = water_surface_at(q, TAG_SEA) && water_before_ground(ro, rd, t, t_ground);
			if (old_rule && !new_rule) {
				return vec3(0.0, 1.0, 1.0);
			}
		}
		if (t < t_end && water_surface_at(ro + rd * t, TAG_SEA) && water_before_ground(ro, rd, t, t_ground)) {
			best = t;
		}
	}
	for (int i = 0; i < water_body_count; i++) {
		vec4 lo = water_body_lo[i];
		vec4 hi = water_body_hi[i];
		float level = hi.w;
		if (rd.y >= 0.0 || ro.y <= level) {
			continue;
		}
		float t = (level - ro.y) / rd.y;
		if (t >= best || t >= t_end) {
			continue;
		}
		vec3 q = ro + rd * t;
		if (q.x < lo.x || q.z < lo.z || q.x > hi.x || q.z > hi.z) {
			continue;
		}
		if (water_surface_at(q, uint(lo.w + 0.5)) && water_before_ground(ro, rd, t, t_ground)) {
			best = t;
		}
	}
	float t_flow_end = min(best, t_ground >= 0.0 ? t_ground + 0.25 : view_distance());
	for (int i = 0; i < water_flow_count; i++) {
		vec3 fn;
		float t = flow_hit(ro, rd, water_flow_lo[i].xyz, water_flow_hi[i].xyz, t_flow_end, fn);
		if (t >= 0.0 && t < best) {
			best = t;
			t_flow_end = t;
			n = fn;
			flowing = true;
		}
	}
	if (best > 1e8) {
		return ground_color;
	}
	vec3 q = ro + rd * best;
	float scale;
	float unused;
	float d = density(q, scale, unused);
	float through = t_ground < 0.0 ? 1e3 : max(t_ground - best, -d / max(-rd.y, 0.15));
	if (flowing) {
		through = max(through, 2.5); // (a stream's thin: still show it)
	}
	vec3 below = mix(scatter, ground_color, water_transmission(through));
	if (n.y > 0.5) {
		float lod = max(log2(cone * best * 16.0 / texture_size), 0.0);
		float ripple = textureLod(water_texture, fract(q.xz / texture_size), lod).r;
		below *= 0.7 + 0.7 * ripple;
	} else {
		below *= 0.85 + 0.3 * sun_color * max(dot(n, sun), 0.0);
	}
	float fresnel = 0.02 + 0.98 * pow(1.0 - abs(dot(rd, n)), 5.0);
	r_t_seen = best;
	return mix(below, sky(reflect(rd, n), sun), fresnel);
}

void vertex() {
	// The quad (2x2) covers the screen whatever the camera does.
	POSITION = vec4(VERTEX.xy, 0.0, 1.0);
}

vec3 srgb_to_linear(vec3 c) {
	return mix(c / 12.92, pow((c + 0.055) / 1.055, vec3(2.4)), step(vec3(0.04045), c));
}

void fragment() {
	vec3 rd = view_ray(SCREEN_UV, INV_PROJECTION_MATRIX, INV_VIEW_MATRIX);
	vec3 ro = CAMERA_POSITION_WORLD;
	vec3 sun = normalize(sun_direction);

	// Projection [1][1] = 1 / tan(fov / 2): a pixel spans 2 / ([1][1] * height).
	// abs(): the projection can be flipped vertically when rendering into a texture.
	float cone = 2.0 / (abs(PROJECTION_MATRIX[1][1]) * VIEWPORT_SIZE.y);
	// Where the ray hits the terrain (-1: it doesn't): the march pass's answer.
	float t = decode_hit(texelFetch(prepass_texture, ivec2(FRAGCOORD.xy), 0).rgb);
	// The physics bodies (DensityBody3D, drawn): the nearest the body pass
	// found (terrain_bodies.gdshader), if nearer than the ground.
	float body_id;
	float t_body = decode_body_hit(texelFetch(body_texture, ivec2(FRAGCOORD.xy), 0).rgb, body_id);
	int sphere = -1;
	int grid = -1;
	if (t_body >= 0.0 && (t < 0.0 || t_body < t)) {
		t = t_body;
		if (body_id >= BODY_GRID_IDS) {
			grid = int(body_id - BODY_GRID_IDS + 0.5);
		} else {
			sphere = int(body_id + 0.5);
		}
	}

	vec3 color; // what the ray sees, before haze
	float t_seen = t; // how far that is, for the haze (-1: none)
	if (t < 0.0) {
		color = sky(rd, sun);
		DEPTH = 0.0; // the far plane (depth is reversed)
	} else {
		vec3 p = ro + rd * t;
		float scale;
		float unused;
		density(p, scale, unused);
		vec3 n;
		vec3 albedo;
		vec4 material;
		vec3 texture_position = p; // where block textures are projected from
		int part = -1; // the grid body's part it's on
		if (sphere >= 0) {
			n = (p - body_spheres[sphere].xyz) / body_spheres[sphere].w;
			vec4 look = body_colors[sphere];
			material = look.w >= 0.0 ? vec4(look.w, 0.0, 0.0, 0.0) : vec4(-1.0, look.rgb);
		} else if (grid >= 0) {
			n = grid_normal(grid, p);
			// A little inside, so the solid side decides; the part most
			// solid there gives the material.
			vec3 inside = p - n * 0.1 * grid_voxel(grid);
			part = grid_part_at(grid, inside);
			vec3 q = grid_point(part, inside);
			material = grid_material(part, q);
			// In the part's own frame, so its textures turn with it.
			texture_position = q * grid_part[part].z;
		} else {
			n = normal_at(p, scale);
			// A little inside the surface, so the solid side decides.
			material = material_at(p - n * 0.1 * scale);
		}
		if (material.x >= 0.0) {
			vec3 texture_normal = n;
			if (part >= 0) {
				texture_normal = normalize(vec3(dot(grid_rows0[part].xyz, n), dot(grid_rows1[part].xyz, n), dot(grid_rows2[part].xyz, n)));
			}
			albedo = block_albedo(texture_position, texture_normal, int(material.x + 0.5), cone * t);
		} else {
			// A painted color (in the same space as the textures' texels, so
			// paint over a block matches its average).
			albedo = srgb_to_linear(material.yzw); // (block textures arrive linear: source_color)
		}

		if ((selection_on && grid < 0 && sphere < 0 && selected_at(p, n)) || (part >= 0 && grid_part[part].w > 0.5)) {
			// Tinted, with a slow pulse so it reads as a selection, not paint.
			albedo = mix(albedo, selection_tint, 0.45 + 0.12 * sin(TIME * 4.0));
		}
		float diffuse = max(dot(n, sun), 0.0);
		// Sun shadows fade out far away: there islands are only a few coarse
		// texels across, and their self-shadowing is noise (haze is taking
		// over by then anyway), and past the fade no shadow ray is cast. In
		// voxels: tied to clip_reach, the fade moved past the view distance
		// when the clipmap grew, and every pixel paid for a shadow ray.
		float shadow_fade = smoothstep(300.0, 700.0, t);
		float shadow = 0.0;
		if (!shadows_on) {
			shadow = 1.0;
		} else if (diffuse > 0.0) {
			shadow = shadow_fade < 1.0 ? mix(sun_map_on ? sun_map_shadow(p, n, sun, scale) : sun_shadow(p, n, sun, scale), 1.0, shadow_fade) : 1.0;
		}
		float ao = shadows_on ? ambient_occlusion(p, n, scale) * body_occlusion(p, n, sphere, grid) : 1.0;
		vec3 sky_light = mix(horizon_color * 0.5, sky_color, 0.5 + 0.5 * n.y) * ambient_strength;
		color = albedo * (sun_color * diffuse * shadow + sky_light * ao);

		vec4 clip = PROJECTION_MATRIX * VIEW_MATRIX * vec4(p, 1.0);
		DEPTH = clip.z / clip.w;
	}
	if (water_on) {
		color = water_view(ro, rd, t, color, sun, cone, t_seen);
	} else if (has_sea) {
		color = sea_view(ro, rd, t, color, sun, cone, t_seen);
	}
	// Haze towards the sky behind, fully opaque at the view distance.
	float far_view = view_distance();
	ALBEDO = t_seen < 0.0 ? color : mix(color, sky_base(rd), smoothstep(0.5 * far_view, far_view, t_seen));
}
