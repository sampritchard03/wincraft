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
#include "res://shaders/glow_lights.gdshaderinc"

// Blocks drawn their own way (voxel_world.h's BlockMaterial).
const int MAT_STAR = 8; // glows (and lights what's round it: glow_lights.gdshaderinc)
const int MAT_SKY = 9; // shows the sky, as if the world weren't there
const int MAT_LEAVES = 19; // see-through where its texture is (leaf_resolve())
const float STAR_SELF = 1.3; // how bright star shows by itself

// The march pass's results (see terrain_prepass.gdshader, decode_hit()).
uniform sampler2D prepass_texture : filter_nearest;
// The body pass's (terrain_bodies.gdshader, decode_body_hit()).
uniform sampler2D body_texture : filter_nearest;
#ifdef VR_STEREO
// In VR the passes are per eye: the right eye's (the left's are the above).
uniform sampler2D prepass_texture_right : filter_nearest;
uniform sampler2D body_texture_right : filter_nearest;
#endif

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
// The sky's light (its colours times this), and how much sunlight reaches
// into shadow (1: no shadows at all; world settings, Sky).
uniform float ambient_strength : hint_range(0.0, 1.0) = 0.45;
uniform float shade_light : hint_range(0.0, 1.0) = 0.0;
// Day and night (day_cycle.gd). Off (sky_bodies_on false): the sun's glow
// at sun_direction, as always. On: up to MAX_SKY_BODIES things in the sky
// (sky_body_count: the phases blending, or the orbits' bodies), each xyz
// its direction and w its radius (radians), its color (rgb) and how much of
// it shows (a), its shape (day_cycle.gd: 1 sun, 2 moon, 3 black disc, 4
// ring, 5 square, 6 four-point star; 0 none), and for a moon, where its
// light comes from (xyz, towards the sun; w 1: lit from there, a sphere
// with phases; 0: evenly).
const int MAX_SKY_BODIES = 8;
uniform bool sky_bodies_on = false;
uniform int sky_body_count = 0;
uniform vec4 sky_bodies[MAX_SKY_BODIES];
uniform vec4 sky_body_colors[MAX_SKY_BODIES];
uniform int sky_body_shapes[MAX_SKY_BODIES];
uniform vec4 sky_body_lit[MAX_SKY_BODIES];
// Stars (0: none), turning with the sky: round sky_axis by sky_spin.
uniform float star_amount = 0.0;
// Inside a cloud in space (day_cycle.gd, sky_clouds.gd): the haze nearer
// (0 .. 1: the ground fades out that much sooner), and its patchiness
// across the sky round you, in its color.
uniform float cloud_fog = 0.0;
uniform float cloud_wisps = 0.0;
uniform vec3 cloud_wisp_color : source_color = vec3(1.0);
uniform vec3 sky_axis = vec3(1.0, 0.0, 0.0);
uniform float sky_spin = 0.0;
// How lit the water is by itself (1: by day; less by night).
uniform float water_light = 1.0;
// How each block looks beyond its texture (world.gd's BLOCK_LOOKS, by
// texture layer): x shine (0..1), y how tight the highlight (its power),
// z facets (0: smooth; > 0: gem-cut facets about this many voxels across;
// < 0: square facets on a grid this big), w how bright it glows by itself.
uniform vec4 block_looks[24];
// Off (J in the game, for painting): no sun shadows or ambient occlusion,
// so colours read as they are.
uniform bool shadows_on = true;
// The graphics settings' (N, Graphics; world.gd): each of them on its own
// (shadows_on, J, turns all of them off).
uniform bool sun_shadows_on = true;
uniform bool ao_on = true;
uniform bool star_shadows_on = true;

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

// Facets (block_looks z): the surface split into patches that each take one
// normal, so it shades as flat cut faces. Each patch is the part nearest a
// point (gem: a jittered point per cell, so the patches are uneven polygons;
// grid: the cell's middle, square patches); its normal is the smooth one
// where that point, pulled onto the surface, lands. The same for every pixel
// of the patch, whatever the view. Only the shading: outlines stay smooth.
uvec3 facet_hash(uvec3 v) {
	v = v * 1664525u + 1013904223u;
	v.x += v.y * v.z;
	v.y += v.z * v.x;
	v.z += v.x * v.y;
	v ^= v >> 16u;
	v.x += v.y * v.z;
	v.y += v.z * v.x;
	v.z += v.x * v.y;
	return v;
}
// Point c pulled onto the surface: its normal there, if it got there and it
// faces about as n does (not some other face: a thin edge, the far side).
bool facet_land(vec3 c, vec3 n, float scale, out vec3 r_normal) {
	float d = 0.0;
	for (int i = 0; i < 4; i++) {
		d = density_only(c);
		if (abs(d) < 0.05 * scale) {
			break;
		}
		c += normal_at(c, scale) * d;
	}
	r_normal = normal_at(c, scale);
	return abs(density_only(c)) < 0.5 * scale && dot(r_normal, n) > 0.35;
}
vec3 facet_normal(vec3 p, vec3 n, float scale, float size) {
	float s = abs(size);
	vec3 c;
	if (size < 0.0) {
		c = (floor(p / s) + 0.5) * s;
	} else {
		vec3 g = floor(p / s);
		float best = 1e30;
		for (int k = 0; k < 27; k++) {
			vec3 cell = g + vec3(float(k % 3 - 1), float(k / 3 % 3 - 1), float(k / 9 - 1));
			vec3 j = vec3(facet_hash(uvec3(ivec3(cell) + 32768))) * (1.0 / 4294967296.0);
			vec3 f = (cell + 0.15 + 0.7 * j) * s;
			float d = dot(p - f, p - f);
			if (d < best) {
				best = d;
				c = f;
			}
		}
	}
	// Onto the surface (density grows into the solid, the normal points out).
	vec3 f;
	if (facet_land(c, n, scale, f)) {
		return f;
	}
	// Big patches on something thin (a pillar narrower than them): the
	// point may be far off, past where the density says how far, or nearer
	// another face. Again from it laid flat onto this pixel's tangent plane:
	// every pixel of the patch lands about the same spot, so it still shades
	// flat (rather than smooth, as falling back to n does).
	if (facet_land(c - n * dot(c - p, n), n, scale, f)) {
		return f;
	}
	return n;
}

float ambient_occlusion(vec3 p, vec3 n, float scale) {
	float occlusion = 0.0;
	float weight = 1.0;
	for (int i = 1; i <= 3; i++) {
		float h = float(i) * 1.5 * scale;
		float d = density_only(p + n * h);
		if (d > 0.0 && abs(material_at(p + n * h).x - float(MAT_SKY)) < 0.5) {
			d = -h; // sky lets the sky's light through
		}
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

// Leaves: see-through where their texture is (alpha under a half), like
// leaf blocks. The ground is one solid, so a leafy lump is cut into blocks
// texture_size across (one texture each, as block_albedo() lays them): a ray
// through a hole in its skin goes on inside, from block face to block face,
// until one is leafy where it crosses (or it's another block: a trunk), or
// it comes out the far side and goes on to whatever is there.
const int LEAF_FACES = 24; // block faces looked at inside a lump, at most
const int LEAF_LUMPS = 3; // leafy skins gone through, at most

// The leaf texture's alpha at p on a face across axis p_axis, facing p_side
// (+-1), as block_albedo() projects it.
float leaf_alpha(vec3 p_position, int p_axis, float p_side, float p_lod) {
	vec3 p = fract(p_position / texture_size);
	vec2 uv = p_axis == 0 ? vec2(p.z * p_side, -p.y) : (p_axis == 1 ? vec2(p.x, p.z * p_side) : vec2(-p.x * p_side, -p.y));
	return textureLod(block_textures, vec3(uv, float(MAT_LEAVES)), p_lod).a;
}

// Where the ray ro + rd * t, t its hit on the ground, is really seen.
// 0: there (r_t may have moved on, through leaves, to another hit; -1: past
// everything, the sky); 1: a block face inside a leafy lump at r_t, facing
// r_normal, lit r_light (less the deeper in: its own shade).
int leaf_resolve(vec3 ro, vec3 rd, float cone, inout float r_t, out vec3 r_normal, out float r_light) {
	r_normal = vec3(0.0, 1.0, 0.0);
	r_light = 1.0;
	float S = texture_size;
	for (int lump = 0; lump < LEAF_LUMPS; lump++) {
		vec3 p = ro + rd * r_t;
		float scale;
		float far;
		density(p, scale, far);
		vec3 n = normal_at(p, scale);
		vec4 m = material_at(p - n * 0.1 * scale);
		if (m.x < 0.0 || int(m.x + 0.5) != MAT_LEAVES) {
			return 0;
		}
		float lod = max(log2(cone * r_t * 16.0 / S), 0.0);
		vec3 an = abs(n);
		int axis = an.x > an.y && an.x > an.z ? 0 : (an.y > an.z ? 1 : 2);
		if (leaf_alpha(p, axis, sign(n[axis]), lod) >= 0.5) {
			return 0; // leafy here
		}
		// Through: the block faces it crosses next, each axis's.
		vec3 next;
		vec3 step_t;
		for (int a = 0; a < 3; a++) {
			float d = rd[a];
			step_t[a] = abs(d) > 1e-6 ? S / abs(d) : 1e30;
			float plane = d > 0.0 ? (floor(p[a] / S) + 1.0) * S : (ceil(p[a] / S) - 1.0) * S;
			next[a] = abs(d) > 1e-6 ? (plane - ro[a]) / d : 1e30;
		}
		float t_in = r_t;
		bool out_again = false;
		for (int k = 0; k < LEAF_FACES; k++) {
			int a = next.x < next.y && next.x < next.z ? 0 : (next.y < next.z ? 1 : 2);
			float tc = next[a];
			next[a] += step_t[a];
			vec3 q = ro + rd * tc;
			float qs;
			float qf;
			if (density(q, qs, qf) <= 0.0) {
				// Out the far side: on to whatever's past it.
				r_t = march(ro, rd, tc, cone);
				if (r_t < 0.0) {
					return 0;
				}
				out_again = true;
				break;
			}
			vec4 qm = material_at(q);
			float side = -sign(rd[a]);
			if (qm.x < 0.0 || int(qm.x + 0.5) != MAT_LEAVES || leaf_alpha(q, a, side, lod) >= 0.5 || k == LEAF_FACES - 1) {
				r_t = tc;
				r_normal = vec3(0.0);
				r_normal[a] = side;
				r_light = exp(-(tc - t_in) / (2.0 * S));
				return 1;
			}
		}
		if (!out_again) {
			return 0;
		}
	}
	return 0;
}

// How much of star light i reaches p (1 all .. 0 none): a ray to the light
// through the terrain, soft at the edges of what's in the way (how near the
// ray passes to it, over how far along it is). Star and sky let the light
// through; it stops short of the light's own lump (its radius, w of its
// colour).
const int STAR_SHADOW_STEPS = 32;
float star_visibility(vec3 p, int i, float scale) {
	vec3 to = glow_lights[i].xyz - p;
	float length_to = length(to);
	vec3 dir = to / max(length_to, 0.001);
	float end = length_to - glow_light_colors[i].w - 1.0;
	float lit = 1.0;
	float t = 1.5 * scale;
	for (int k = 0; k < STAR_SHADOW_STEPS && t < end; k++) {
		vec3 q = p + dir * t;
		float s;
		float far;
		float d = density(q, s, far);
		if (d > 0.0) {
			float m = material_at(q).x;
			if (abs(m - float(MAT_STAR)) >= 0.5 && abs(m - float(MAT_SKY)) >= 0.5) {
				return 0.0;
			}
			t += max(d * 0.6, 0.5 * s);
			continue;
		}
		if (t >= 3.0 * scale) {
			lit = min(lit, 6.0 * -d / t);
		}
		t += max(step_length(d, far, s), 0.25 * s + 0.02 * t);
	}
	return clamp(lit, 0.0, 1.0);
}

// The star light on a surface at p facing n, with shadows.
vec3 glow_light_shadowed(vec3 p, vec3 n, float scale) {
	vec3 sum = flashlight_at(p, n);
	vec3 start = p + n * 0.5 * scale;
	for (int i = 0; i < glow_light_count; i++) {
		vec3 light = glow_light_one(i, p, n);
		if (max(light.r, max(light.g, light.b)) > 0.003) {
			sum += light * star_visibility(start, i, scale);
		}
	}
	return sum;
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

vec3 star_hash(vec3 p) {
	p = fract(p * vec3(0.1031, 0.1030, 0.0973));
	p += dot(p, p.yxz + 33.33);
	return fract((p.xxy + p.yxx) * p.zyx);
}

// Stars in direction rd (fixed to the turning sky).
vec3 stars(vec3 rd) {
	float c = cos(sky_spin);
	float s = sin(sky_spin);
	vec3 d = rd * c + cross(sky_axis, rd) * s + sky_axis * dot(sky_axis, rd) * (1.0 - c);
	vec3 p = d * 220.0;
	vec3 cell = floor(p);
	vec3 h = star_hash(cell);
	if (h.x < 0.97) {
		return vec3(0.0);
	}
	float glint = smoothstep(0.45, 0.0, length(p - cell - star_hash(cell + 17.0)));
	vec3 tint = mix(vec3(0.75, 0.85, 1.0), vec3(1.0, 0.9, 0.75), h.z);
	return tint * glint * (0.25 + 1.5 * h.y * h.y * h.y) * star_amount;
}

// Smooth noise (0 .. 1) for clouds' patches.
float cloud_noise(vec3 p) {
	vec3 i = floor(p);
	vec3 f = fract(p);
	f = f * f * (3.0 - 2.0 * f);
	float n000 = star_hash(i).x, n100 = star_hash(i + vec3(1, 0, 0)).x, n010 = star_hash(i + vec3(0, 1, 0)).x, n110 = star_hash(i + vec3(1, 1, 0)).x;
	float n001 = star_hash(i + vec3(0, 0, 1)).x, n101 = star_hash(i + vec3(1, 0, 1)).x, n011 = star_hash(i + vec3(0, 1, 1)).x, n111 = star_hash(i + vec3(1, 1, 1)).x;
	return mix(mix(mix(n000, n100, f.x), mix(n010, n110, f.x), f.y), mix(mix(n001, n101, f.x), mix(n011, n111, f.x), f.y), f.z);
}

float cloud_fbm(vec3 p) {
	return cloud_noise(p) * 0.55 + cloud_noise(p * 2.1 + 7.3) * 0.3 + cloud_noise(p * 4.3 + 3.1) * 0.15;
}

// Thing i in the sky (sky_bodies) over color c, seen in direction rd.
vec3 sky_body(int i, vec3 rd, vec3 c) {
	vec4 b = sky_bodies[i];
	vec4 col = sky_body_colors[i];
	int shape = sky_body_shapes[i];
	float facing = dot(rd, b.xyz);
	if (shape == 0 || col.a <= 0.0 || facing <= 0.0) {
		return c;
	}
	vec3 tx = abs(b.y) < 0.99 ? normalize(cross(b.xyz, vec3(0.0, 1.0, 0.0))) : vec3(1.0, 0.0, 0.0);
	vec3 ty = cross(tx, b.xyz);
	vec2 uv = vec2(dot(rd, tx), dot(rd, ty)) / max(b.w, 1e-4);
	float r = length(uv);
	float glow = pow(facing, 400.0 / max(b.w / 0.012, 0.2)); // (the old sun's glow at size 1)
	if (shape == 1) { // sun: a bright disc in its glow
		float disc = 1.0 - smoothstep(0.85, 1.0, r);
		return c + col.rgb * (disc * 3.0 + glow * 2.0) * col.a;
	} else if (shape == 2) { // moon: a pale, mottled disc (lit from one side: a sphere, with phases)
		float disc = 1.0 - smoothstep(0.9, 1.0, r);
		float mottle = 0.86 + 0.14 * sin(uv.x * 5.3 + 1.7) * sin(uv.y * 4.1 - 0.6) - 0.1 * smoothstep(0.25, 0.0, length(uv - vec2(0.3, -0.2)));
		vec4 lit = sky_body_lit[i];
		if (lit.w > 0.5) {
			vec2 q = uv / max(r, 1.0);
			vec3 n = tx * q.x + ty * q.y - b.xyz * sqrt(max(1.0 - dot(q, q), 0.0));
			float sunlit = max(dot(n, lit.xyz), 0.0);
			return mix(c, col.rgb * mottle * (0.03 + sunlit), disc * col.a);
		}
		return mix(c + col.rgb * glow * 0.25 * col.a, col.rgb * mottle, disc * col.a);
	} else if (shape == 3) { // black disc: the sky blotted out, a faint rim round it
		float disc = 1.0 - smoothstep(0.92, 1.0, r);
		float rim = smoothstep(0.9, 1.0, r) * (1.0 - smoothstep(1.0, 1.25, r));
		return mix(c, col.rgb * 0.02, disc * col.a) + col.rgb * rim * 0.6 * col.a;
	} else if (shape == 4) { // ring
		float band = smoothstep(0.6, 0.68, r) * (1.0 - smoothstep(0.9, 1.0, r));
		return c + col.rgb * (band * 1.6 + glow * 0.5) * col.a;
	} else if (shape == 7) { // a cloud's haze seen from outside (lit: wisps, edge, seed)
		vec4 h = sky_body_lit[i];
		float soft = mix(0.98, 0.25, h.y);
		float body = 1.0 - smoothstep(soft * 0.6, 1.0, r);
		float patches = cloud_fbm(vec3(uv * 2.2, h.z * 3.7));
		body *= mix(1.0, smoothstep(0.25, 0.75, patches + 0.25 * (1.0 - r)), h.x);
		return c + col.rgb * body * col.a;
	} else if (shape == 5) { // square
		float box = 1.0 - smoothstep(0.72, 0.8, max(abs(uv.x), abs(uv.y)));
		return mix(c + col.rgb * glow * 0.4 * col.a, col.rgb, box * col.a);
	} else { // four-point star
		float star = smoothstep(0.0, 0.1, 1.0 - sqrt(abs(uv.x)) - sqrt(abs(uv.y)));
		return c + col.rgb * (star * 2.0 + glow) * col.a;
	}
}

vec3 sky(vec3 rd, vec3 sun) {
	if (!sky_bodies_on) {
		return sky_base(rd) + sun_color * pow(max(dot(rd, sun), 0.0), 400.0) * 2.0;
	}
	vec3 c = sky_base(rd);
	if (star_amount > 0.0) {
		c += stars(rd);
	}
	for (int i = 0; i < MAX_SKY_BODIES; i++) {
		if (i >= sky_body_count) {
			break;
		}
		c = sky_body(i, rd, c);
	}
	if (cloud_wisps > 0.0) {
		// Inside a cloud: its patches all round (turning with the sky).
		float cs = cos(sky_spin), sn = sin(sky_spin);
		vec3 d = rd * cs + cross(sky_axis, rd) * sn + sky_axis * dot(sky_axis, rd) * (1.0 - cs);
		float w = smoothstep(0.35, 0.85, cloud_fbm(d * 3.0 + 11.0));
		c = mix(c, cloud_wisp_color * (0.6 + 0.8 * w), w * 0.55 * cloud_wisps);
	}
	return c;
}

// What a ray sees, given what it hits otherwise (t_ground, -1 for sky, and
// its colour), once the sea is added. From above: the surface (where the
// ray meets sea_level, exactly), reflecting the sky over the ground below,
// which fades into the water's colour with depth. From underwater: fog up to
// the ground or the surface. r_t_seen: distance for the haze (-1 = none).
vec3 sea_view(vec3 ro, vec3 rd, float t_ground, vec3 ground_color, vec3 sun, float cone, inout float r_t_seen) {
	vec3 scatter = water_tint * (0.22 + 0.3 * max(sun.y, 0.0)) * water_light; // light the water itself sends back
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

void vertex() {
	// The quad (2x2) covers the screen whatever the camera does.
	POSITION = vec4(VERTEX.xy, 0.0, 1.0);
}

vec3 srgb_to_linear(vec3 c) {
	return mix(c / 12.92, pow((c + 0.055) / 1.055, vec3(2.4)), step(vec3(0.04045), c));
}

void fragment() {
	// In VR (multiview) VIEW_INDEX is the eye: its rays (see camera_ray()).
	int eye = vr_eye(int(VIEW_INDEX));
	vec3 ro;
	vec3 rd;
	camera_ray(SCREEN_UV, eye, INV_PROJECTION_MATRIX, INV_VIEW_MATRIX, CAMERA_POSITION_WORLD, ro, rd);
	vec3 sun = normalize(sun_direction);

	// Projection [1][1] = 1 / tan(fov / 2): a pixel spans 2 / ([1][1] * height).
	float cone = pixel_cone(eye, PROJECTION_MATRIX, VIEWPORT_SIZE.y);
	// Where the ray hits the terrain (-1: it doesn't): the march pass's answer.
	// The physics bodies (DensityBody3D, drawn): the nearest the body pass
	// found (terrain_bodies.gdshader), if nearer than the ground.
#ifdef VR_STEREO
	vec3 hit;
	vec3 body_hit;
	if (eye == 0) {
		ivec2 at = pass_pixel(FRAGCOORD.xy, SCREEN_UV, textureSize(prepass_texture, 0));
		hit = texelFetch(prepass_texture, at, 0).rgb;
		body_hit = texelFetch(body_texture, at, 0).rgb;
	} else {
		ivec2 at = pass_pixel(FRAGCOORD.xy, SCREEN_UV, textureSize(prepass_texture_right, 0));
		hit = texelFetch(prepass_texture_right, at, 0).rgb;
		body_hit = texelFetch(body_texture_right, at, 0).rgb;
	}
#else
	vec3 hit = texelFetch(prepass_texture, ivec2(FRAGCOORD.xy), 0).rgb;
	vec3 body_hit = texelFetch(body_texture, ivec2(FRAGCOORD.xy), 0).rgb;
#endif
	float t = decode_hit(hit);
	float body_id;
	float t_body = decode_body_hit(body_hit, body_id);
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

	// Leaves: maybe seen through, to a face inside or what's past them.
	int leaf_face = 0;
	vec3 leaf_normal = vec3(0.0, 1.0, 0.0);
	float leaf_light = 1.0;
	if (t >= 0.0 && sphere < 0 && grid < 0) {
		leaf_face = leaf_resolve(ro, rd, cone, t, leaf_normal, leaf_light);
	}

	vec3 color; // what the ray sees, before haze
	vec3 emitted = vec3(0.0); // the part of it star gives off (seen through haze farther)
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
			n = leaf_face == 1 ? leaf_normal : normal_at(p, scale);
			// A little inside the surface, so the solid side decides.
			material = material_at(p - n * 0.1 * scale);
		}
		// What the block looks like beyond its texture (none for paint).
		vec4 look = material.x >= 0.0 ? block_looks[clamp(int(material.x + 0.5), 0, 19)] : vec4(0.0);
		vec3 n_smooth = n; // (shadows and occlusion start off the true surface)
		if (look.z != 0.0 && sphere < 0 && grid < 0) {
			n = facet_normal(p, n, scale, look.z);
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

		int block = material.x >= 0.0 ? int(material.x + 0.5) : -1;
		bool selected = (selection_on && grid < 0 && sphere < 0 && selected_at(p, n)) || (part >= 0 && grid_part[part].w > 0.5);
		if (selected) {
			// Tinted, with a slow pulse so it reads as a selection, not paint.
			albedo = mix(albedo, selection_tint, 0.45 + 0.12 * sin(TIME * 4.0));
		}
		if (block == MAT_SKY) {
			// A window on the sky: what's past it is never seen, and no haze
			// (the sky has none).
			color = sky(rd, sun);
			if (selected) {
				color = mix(color, selection_tint, 0.45 + 0.12 * sin(TIME * 4.0));
			}
			t_seen = -1.0;
		} else {
		float diffuse = max(dot(n, sun), 0.0);
		// Sun shadows fade out far away: there islands are only a few coarse
		// texels across, and their self-shadowing is noise (haze is taking
		// over by then anyway), and past the fade no shadow ray is cast. In
		// voxels: tied to clip_reach, the fade moved past the view distance
		// when the clipmap grew, and every pixel paid for a shadow ray.
		float shadow_fade = smoothstep(300.0, 700.0, t);
		float shadow = 0.0;
		if (leaf_face == 1) {
			shadow = leaf_light; // (inside the lump: a shadow ray would start in the solid)
		} else if (!shadows_on || !sun_shadows_on) {
			shadow = 1.0;
		} else if (diffuse > 0.0) {
			shadow = shadow_fade < 1.0 ? mix(sun_map_on ? sun_map_shadow(p, n_smooth, sun, scale, block != MAT_LEAVES) : sun_shadow(p, n_smooth, sun, scale, block != MAT_LEAVES), 1.0, shadow_fade) : 1.0;
		}
		float ao = leaf_face == 1 ? leaf_light : (shadows_on && ao_on ? ambient_occlusion(p, n_smooth, scale) * body_occlusion(p, n_smooth, sphere, grid) : 1.0);
		// Light in the shade: sunlight let into shadow, and the occlusion
		// lifted as much.
		shadow = mix(shadow, 1.0, shade_light);
		ao = mix(ao, 1.0, shade_light);
		vec3 sky_light = mix(horizon_color * 0.5, sky_color, 0.5 + 0.5 * n.y) * ambient_strength;
		vec3 flash = flashlight_at(p, n);
		vec3 glow_light = glow_light_count > 0 ? (shadows_on && star_shadows_on ? glow_light_shadowed(p, n, scale) : glow_light_at(p, n)) : flash;
		color = albedo * (sun_color * diffuse * shadow + sky_light * ao + glow_light);
		if (look.x > 0.0) {
			// Shine: the sun's highlight (and the flashlight's, from the
			// eye), and the sky caught at a glancing angle.
			vec3 v = -rd;
			float facing = max(dot(n, v), 0.0);
			float sun_spot = diffuse > 0.0 ? pow(max(dot(n, normalize(sun + v)), 0.0), look.y) * diffuse * shadow : 0.0;
			float glance = pow(1.0 - facing, 4.0);
			color += look.x * (sun_color * sun_spot + flash * pow(facing, look.y * 0.5) + sky_light * ao * glance * 1.5);
		}
		if (block == MAT_STAR) {
			emitted = albedo * STAR_SELF; // lit by itself, in shade or by night
			color += emitted;
		} else if (look.w > 0.0) {
			emitted = albedo * look.w; // (heated crystal: glowing by itself)
			color += emitted;
		}
		}

		// (Multiview: VIEW_MATRIX is the centre camera's, and each eye's
		// PROJECTION_MATRIX takes it from there.)
		vec4 clip = PROJECTION_MATRIX * VIEW_MATRIX * vec4(p, 1.0);
		DEPTH = clip.z / clip.w;
	}
	if (has_sea) {
		color = sea_view(ro, rd, t, color, sun, cone, t_seen);
	}
	// Haze towards the sky behind, fully opaque at the view distance.
	float far_view = view_distance() * (1.0 - 0.85 * cloud_fog); // (inside a cloud: nearer)
	// Glowing star shows through it, out to nearly the view distance (a
	// light in the dark is seen from far off).
	ALBEDO = t_seen < 0.0 ? color : mix(color - emitted, sky_base(rd), smoothstep(0.5 * far_view, far_view, t_seen)) + emitted * (1.0 - smoothstep(0.85 * far_view, far_view, t_seen));
}
