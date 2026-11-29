// The sun's shadows, for terrain.gdshader (and any mesh that should match
// it): the terrain itself, through the clipmap (terrain_common.gdshaderinc),
// plus the physics bodies, so they cast shadows too.

const int SHADOW_STEPS = 96;
// (300 cost ~1.7 ms a frame more on an Intel HD 4400, for shadows longer
// than most scenes have.)
const float SHADOW_DISTANCE = 150.0;

// The drawn physics bodies (DensityBody3D with `drawn`), nearest the camera
// first; SculptTerrain sends them every frame. terrain.gdshader draws them;
// here they cast shadows and darken what is near them. Two kinds:
//
// Sphere clusters (bodies without a shape), drawn as exact spheres.
const int MAX_BODY_SPHERES = 32; // SculptTerrain::MAX_BODY_SPHERES
uniform vec4 body_spheres[MAX_BODY_SPHERES]; // xyz centre, w radius
uniform vec4 body_colors[MAX_BODY_SPHERES]; // rgb, w: block texture layer, or -1 for the plain colour
uniform int body_sphere_count = 0;

// Density grids (bodies with a DensityShape), marched like the terrain. A
// body is one grid or a model of several, its parts (each where its joint
// has it now), joined by a smooth union (smooth_union(), as DensityBody3D
// does: density_smooth_union()). body_atlas's layers are 128x128, each four
// 64x64 cells (2 x 2); each part's grid is a run of whole layers from its
// slot (its first), its z slices four to a layer: slice z in layer
// slot + floor(z / 4), cell z % 4 (cell c at (c % 2, c / 2) * 64). Texels
// like the clipmap's (R density in 1/16 voxels + 128, G B material).
const int MAX_GRID_BODIES = 48; // SculptTerrain::MAX_GRID_BODIES
const int MAX_GRID_PARTS = 96; // SculptTerrain::MAX_GRID_PARTS
const float GRID_SLOT = 64.0; // DensityShape::MAX_SIZE
const float ATLAS_SIDE = 128.0; // SculptTerrain::ATLAS_SIDE
uniform sampler2DArray body_atlas : filter_linear;
// Each part: world point -> grid point (in voxels of the grid): dot(row, vec4(p, 1)).
uniform vec4 grid_rows0[MAX_GRID_PARTS];
uniform vec4 grid_rows1[MAX_GRID_PARTS];
uniform vec4 grid_rows2[MAX_GRID_PARTS];
// Each part: x its last grid point packed (x + 64 y + 4096 z), y its atlas
// slot, z the world size of a voxel of it (the least, if it's stretched), w
// 1 if it's highlighted (a selected body, or the object editor's part).
uniform vec4 grid_part[MAX_GRID_PARTS];
// Each part: a sphere round its solid (world centre, radius; < 0: none).
uniform vec4 grid_part_sphere[MAX_GRID_PARTS];
// Each body: its bounding sphere (centre, radius), and x its first part,
// y how many, z how far their smooth union reaches (world units).
uniform vec4 grid_bound[MAX_GRID_BODIES];
uniform vec4 grid_body[MAX_GRID_BODIES];
uniform int grid_count = 0; // bodies
vec3 grid_point(int j, vec3 p) {
	vec4 p4 = vec4(p, 1.0);
	return vec3(dot(grid_rows0[j], p4), dot(grid_rows1[j], p4), dot(grid_rows2[j], p4));
}

// Part j's last grid point (its size less one).
vec3 part_last(int j) {
	float v = grid_part[j].x;
	float z = floor(v / 4096.0);
	v -= z * 4096.0;
	float y = floor(v / 64.0);
	return vec3(v - y * 64.0, y, z);
}

// Where slice z of the grid at `slot` is: its cell's corner (texels) and its layer.
vec3 atlas_slice(float slot, float z) {
	float layer = floor(z * 0.25);
	float cell = z - layer * 4.0;
	float row = floor(cell * 0.5);
	return vec3(vec2(cell - row * 2.0, row) * GRID_SLOT, slot + layer);
}

// One grid's density at grid point c (inside the grid), grid voxels.
float grid_slot_density(vec3 c, float slot, float z_last) {
	float z0 = floor(c.z);
	// (c is within the grid, so a sample never reaches the next cell.)
	vec3 at0 = atlas_slice(slot, z0);
	vec3 at1 = atlas_slice(slot, min(z0 + 1.0, z_last));
	float below = textureLod(body_atlas, vec3((c.xy + at0.xy + 0.5) / ATLAS_SIDE, at0.z), 0.0).r;
	float above = textureLod(body_atlas, vec3((c.xy + at1.xy + 0.5) / ATLAS_SIDE, at1.z), 0.0).r;
	return (mix(below, above, c.z - z0) * 255.0 - 128.0) / 16.0;
}

// Part j's density at world point p (> 0 inside), in world units: beyond
// its grid, the edge's value less how far out; well beyond (farther than
// densities tell), just how far, with no lookup (what it holds is all
// inside its grid, so that's no farther than its surface).
float part_density(int j, vec3 p) {
	vec3 q = grid_point(j, p);
	vec3 last = part_last(j);
	vec3 c = clamp(q, vec3(0.0), last);
	float out_by = length(q - c);
	float d = out_by > 9.0 ? -out_by : grid_slot_density(c, grid_part[j].y, last.z) - out_by;
	return d * grid_part[j].z;
}

// The smooth union of two densities (> 0 inside): their max, rounded off
// within k of where they meet (DensityShape: density_smooth_union()).
float smooth_union(float a, float b, float k) {
	float h = clamp(0.5 + 0.5 * (a - b) / max(k, 1e-4), 0.0, 1.0);
	return mix(b, a, h) + k * h * (1.0 - h);
}

// Body i's density at world point p (> 0 inside), world units: the smooth
// union of its parts in p_mask (a bit each, from its first; see
// grid_ray_parts()). Each part is looked up only where it can count:
// outside the sphere round its solid by e, its density is at most -e (or
// its clamp), which below d - k adds nothing. Clear of every part's sphere
// (by more than a couple of voxels), no lookup at all: how far it is from
// the nearest sphere is a safe step (nothing solid is nearer).
float grid_density_of(int i, vec3 p, int p_mask) {
	int first = int(grid_body[i].x + 0.5);
	int count = int(grid_body[i].y + 0.5);
	float k = grid_body[i].z;
	float clear = 1e9;
	for (int n = 0; n < count; n++) {
		vec4 sphere = grid_part_sphere[first + n];
		if (((p_mask >> n) & 1) == 1 && sphere.w >= 0.0) {
			clear = min(clear, length(p - sphere.xyz) - sphere.w);
		}
	}
	float d = -clear;
	if (clear <= 2.0 * grid_part[first].z + k) {
		d = -1e9;
		for (int n = 0; n < count; n++) {
			int j = first + n;
			vec4 sphere = grid_part_sphere[j];
			float most = max(-max(length(p - sphere.xyz) - sphere.w, 0.0), -8.0 * grid_part[j].z);
			if (((p_mask >> n) & 1) == 1 && sphere.w >= 0.0 && most + k > d) {
				float dj = part_density(j, p);
				d = d < -1e8 ? dj : smooth_union(d, dj, k);
			}
		}
	}
	return d;
}

// The same, all its parts.
float grid_density(int i, vec3 p) {
	return grid_density_of(i, p, 0xFFFF);
}

// Which of body i's parts the ray ro + rd * t passes near between r_t0 and
// r_t1 (a bit each: their solid's spheres, grown by how far the union
// reaches and a couple of voxels), with r_t0 and r_t1 narrowed to where it
// does; 0 if none (the ray misses the body).
int grid_ray_parts(int i, vec3 ro, vec3 rd, inout float r_t0, inout float r_t1) {
	int first = int(grid_body[i].x + 0.5);
	int count = int(grid_body[i].y + 0.5);
	float grow = grid_body[i].z + 2.0 * grid_part[first].z;
	int mask = 0;
	float lo = 1e9;
	float hi = -1e9;
	for (int n = 0; n < count; n++) {
		vec4 sphere = grid_part_sphere[first + n];
		vec3 oc = ro - sphere.xyz;
		float r = sphere.w + grow;
		float b = dot(oc, rd);
		float h = b * b - (dot(oc, oc) - r * r);
		if (sphere.w >= 0.0 && h >= 0.0) {
			h = sqrt(h);
			float a = -b - h;
			float e = -b + h;
			if (e > r_t0 && a < r_t1) {
				mask |= 1 << n;
				lo = min(lo, a);
				hi = max(hi, e);
			}
		}
	}
	r_t0 = max(r_t0, lo);
	r_t1 = min(r_t1, hi);
	return mask;
}

// Which of body i's parts is most solid at p (its material shows there).
int grid_part_at(int i, vec3 p) {
	int first = int(grid_body[i].x + 0.5);
	int count = int(grid_body[i].y + 0.5);
	int best = first;
	float most = -1e9;
	for (int n = 0; n < count; n++) {
		// (Only parts whose solid is near: the others can't be most solid.)
		vec4 sphere = grid_part_sphere[first + n];
		if (sphere.w >= 0.0 && length(p - sphere.xyz) - sphere.w < 2.0 * grid_part[first + n].z) {
			float d = part_density(first + n, p);
			if (d > most) {
				most = d;
				best = first + n;
			}
		}
	}
	return best;
}

// The world size of body i's voxels (its first part's).
float grid_voxel(int i) {
	return grid_part[int(grid_body[i].x + 0.5)].z;
}

vec3 grid_normal(int i, vec3 p) {
	float e = 0.5 * grid_voxel(i);
	vec3 g = vec3(0.0);
	for (int k = 0; k < 4 + keep_loops; k++) {
		vec3 dir = tetra_direction(k);
		g += dir * grid_density(i, p + dir * e);
	}
	float len = length(g);
	return len > 1e-6 ? -g / len : vec3(0.0, 1.0, 0.0);
}

// The material of part j at its grid point q_point (grid_point()), as
// material_at() gives the terrain's (and the same way: the 8 points round
// it vote by trilinear weight, solid ones counting more, so boundaries are
// smooth curves rather than cubes): x a block's texture layer, or -1 and
// the colour in yzw.
vec4 grid_material(int j, vec3 q_point) {
	vec3 last = part_last(j);
	vec3 q = clamp(q_point, vec3(0.0), last);
	vec3 b = floor(q);
	vec3 f = q - b;
	float slot = grid_part[j].y;
	// The votes summed per kind as they come (block kinds 0-15, four to a
	// vec4, as material_at()), not kept per corner in arrays: arrays here
	// spilled the terrain shader's registers.
	vec4 kinds0 = vec4(0.0);
	vec4 kinds1 = vec4(0.0);
	vec4 kinds2 = vec4(0.0);
	vec4 kinds3 = vec4(0.0);
	float painted = 0.0;
	vec3 nearest = vec3(0.0);
	float nearest_vote = -1.0;
	for (int k = 0; k < 8; k++) {
		vec3 o = vec3(float(k & 1), float((k >> 1) & 1), float((k >> 2) & 1));
		vec3 c = min(b + o, last);
		vec3 at = atlas_slice(slot, c.z);
		vec3 texel = texelFetch(body_atlas, ivec3(int(c.x + at.x), int(c.y + at.y), int(at.z)), 0).rgb;
		vec3 tw = mix(1.0 - f, f, o);
		float solid = texel.r * 255.0 > 128.5 ? 1.0 : 0.15;
		float vote = tw.x * tw.y * tw.z * solid;
		int g = int(texel.g * 255.0 + 0.5);
		if (g < 128) {
			vec4 kind = vec4(float(g));
			kinds0 += vote * step(abs(kind - vec4(0.0, 1.0, 2.0, 3.0)), vec4(0.5));
			kinds1 += vote * step(abs(kind - vec4(4.0, 5.0, 6.0, 7.0)), vec4(0.5));
			kinds2 += vote * step(abs(kind - vec4(8.0, 9.0, 10.0, 11.0)), vec4(0.5));
			kinds3 += vote * step(abs(kind - vec4(12.0, 13.0, 14.0, 15.0)), vec4(0.5));
		} else {
			painted += vote;
			if (vote > nearest_vote) {
				nearest_vote = vote;
				int bits = (g & 127) * 256 + int(texel.b * 255.0 + 0.5);
				nearest = vec3(float((bits >> 10) & 31), float((bits >> 5) & 31), float(bits & 31)) / 31.0;
			}
		}
	}
	float best = -1.0;
	float best_votes = painted > 0.0 ? painted : -1.0;
	heaviest_kind(kinds0, 0.0, best, best_votes);
	heaviest_kind(kinds1, 4.0, best, best_votes);
	heaviest_kind(kinds2, 8.0, best, best_votes);
	heaviest_kind(kinds3, 12.0, best, best_votes);
	return best >= 0.0 ? vec4(best, 0.0, 0.0, 0.0) : vec4(-1.0, nearest);
}

// Where the ray ro + rd * t is inside grid body i's bounding sphere: false
// if nowhere ahead.
bool grid_span(int i, vec3 ro, vec3 rd, out float r_t0, out float r_t1) {
	vec3 oc = ro - grid_bound[i].xyz;
	float r = grid_bound[i].w;
	float b = dot(oc, rd);
	float h = b * b - (dot(oc, oc) - r * r);
	if (h < 0.0) {
		return false;
	}
	h = sqrt(h);
	r_t0 = max(-b - h, 0.0);
	r_t1 = -b + h;
	return r_t1 > 0.0;
}

// The nearest grid body the ray hits before r_t: its index (or -1), and
// r_t set to where.
int trace_grids(vec3 ro, vec3 rd, inout float r_t) {
	// (The loops over the bodies here and below take their count in the
	// condition and use no continue / early break: Mali's compiler got
	// those wrong, drawing no bodies and darkening everything.)
	int hit = -1;
	int count = min(grid_count, MAX_GRID_BODIES);
	for (int i = 0; i < count; i++) {
		float t, t1;
		if (grid_span(i, ro, rd, t, t1) && t < r_t) {
			t1 = min(t1, r_t);
			int parts = grid_ray_parts(i, ro, rd, t, t1);
			float voxel = grid_voxel(i);
			float t_prev = t;
			bool found = parts == 0;
			for (int j = 0; j < 128 && !found && t <= t1; j++) {
				float d = grid_density_of(i, ro + rd * t, parts);
				if (d > 0.0) {
					// Back to the surface between the last point outside and this one.
					float a = t_prev, b = t;
					for (int k = 0; k < 5 + keep_loops; k++) {
						float m = 0.5 * (a + b);
						if (grid_density_of(i, ro + rd * m, parts) > 0.0) {
							b = m;
						} else {
							a = m;
						}
					}
					r_t = b;
					hit = i;
					found = true;
				} else {
					t_prev = t;
					t += max(-d * 0.8, 0.1 * voxel);
				}
			}
		}
	}
	return hit;
}

// Whether the ray from p towards the sun passes through a grid body.
bool grid_shadow(vec3 p, vec3 sun) {
	bool shadowed = false;
	int count = min(grid_count, MAX_GRID_BODIES);
	for (int i = 0; i < count && !shadowed; i++) {
		float t, t1;
		if (grid_span(i, p, sun, t, t1)) {
			int parts = grid_ray_parts(i, p, sun, t, t1);
			float voxel = grid_voxel(i);
			for (int j = 0; j < 32 && parts != 0 && !shadowed && t <= t1; j++) {
				float d = grid_density_of(i, p + sun * t, parts);
				shadowed = d > 0.0;
				t += max(-d * 0.9, 0.3 * voxel);
			}
		}
	}
	return shadowed;
}

// Whether the ray from p towards the sun passes through a sphere. A point
// on a sphere's own lit side starts outside it heading away, so a sphere
// doesn't shadow itself.
bool sphere_shadow(vec3 p, vec3 sun) {
	bool shadowed = false;
	int count = min(body_sphere_count, MAX_BODY_SPHERES);
	for (int i = 0; i < count; i++) {
		vec3 oc = p - body_spheres[i].xyz;
		float r = body_spheres[i].w;
		float b = dot(oc, sun);
		float c = dot(oc, oc) - r * r;
		shadowed = shadowed || (c > 0.0 && b < 0.0 && b * b > c);
	}
	return shadowed;
}

// How much sky light reaches p (normal n) past the bodies, 1 = all: each
// blocks about its solid angle (a grid body counted as a ball a little
// smaller than its bounding sphere), weighted by how much it faces n.
// p_skip_sphere / p_skip_grid: the body p is on (-1 for none).
float body_occlusion(vec3 p, vec3 n, int p_skip_sphere, int p_skip_grid) {
	float occlusion = 0.0;
	int spheres = min(body_sphere_count, MAX_BODY_SPHERES);
	for (int i = 0; i < spheres; i++) {
		if (i != p_skip_sphere) {
			vec3 to = body_spheres[i].xyz - p;
			float l2 = max(dot(to, to), 1e-4);
			float r = body_spheres[i].w;
			occlusion += clamp(dot(n, to) * inversesqrt(l2), 0.0, 1.0) * min(r * r / l2, 1.0);
		}
	}
	int grids = min(grid_count, MAX_GRID_BODIES);
	for (int i = 0; i < grids; i++) {
		vec3 to = grid_bound[i].xyz - p;
		float l2 = max(dot(to, to), 1e-4);
		float r = grid_bound[i].w * 0.6;
		// (Within it, as much as at its edge: once, ground inside it was left
		// out altogether, a bright disc under every body ringed by the
		// darkening just outside it.)
		if (i != p_skip_grid) {
			occlusion += clamp(dot(n, to) * inversesqrt(l2), 0.0, 1.0) * min(r * r / l2, 1.0);
		}
	}
	return clamp(1.0 - occlusion, 0.0, 1.0);
}

// The first sphere the ray ro + rd * t enters, in front of the camera:
// returns its index (or -1) and sets r_t.
int trace_spheres(vec3 ro, vec3 rd, out float r_t) {
	int hit = -1;
	r_t = 1e30;
	int count = min(body_sphere_count, MAX_BODY_SPHERES);
	for (int i = 0; i < count; i++) {
		vec3 oc = ro - body_spheres[i].xyz;
		float r = body_spheres[i].w;
		float b = dot(oc, rd);
		float h = b * b - (dot(oc, oc) - r * r);
		if (h >= 0.0) {
			float t = -b - sqrt(h);
			if (t > 0.0 && t < r_t) {
				r_t = t;
				hit = i;
			}
		}
	}
	return hit;
}

// Sun shadow maps (sun_shadows.gd, terrain_sun_map.gdshader): for each texel
// of a square facing the sun, how far its ray from sun_map_origin went before
// meeting the ground (/ sun_map_depth). Map 0 is fine and near the camera, map
// 1 coarse and wide. Off (sun_map_on false) until both have been drawn.
uniform bool sun_map_on = false;
uniform sampler2D sun_map0 : filter_nearest;
uniform sampler2D sun_map1 : filter_nearest;
uniform vec3 sun_map_origin0;
uniform vec3 sun_map_origin1;
uniform float sun_map_extent0 = 256.0;
uniform float sun_map_extent1 = 1536.0;
uniform float sun_map_depth0 = 512.0;
uniform float sun_map_depth1 = 1500.0;
uniform vec3 sun_map_right;
uniform vec3 sun_map_up;
uniform float sun_map_size = 512.0;

// A map texel's depth (0..1 of its map's depth): 16 bits, the high byte in
// red and the low in green (terrain_sun_map.gdshader).
float sun_map_depth(vec4 p_texel) {
	return (floor(p_texel.r * 255.0 + 0.5) * 256.0 + floor(p_texel.g * 255.0 + 0.5)) / 65535.0;
}

// One map's verdict at p (1 lit, 0 shadow, between at an edge): four texels
// around it compared and blended (so edges are smooth, not texel squares).
// r_covered: whether p is inside the map at all.
// (p_map picks sun_map0 or sun_map1 here, rather than the sampler being
// passed in: Mali's compiler got the sampler argument wrong, darkening
// everything.)
float sun_map_lookup(int p_map, vec3 p_origin, float p_extent, float p_depth, vec3 p, vec3 sun, float p_bias, out bool r_covered) {
	vec3 rel = p - p_origin;
	vec2 uv = vec2(dot(rel, sun_map_right), dot(rel, sun_map_up)) / p_extent + 0.5;
	float t = -dot(rel, sun); // how far along its texel's ray p is
	r_covered = all(greaterThan(uv, vec2(0.01))) && all(lessThan(uv, vec2(0.99))) && t > 0.0 && t < p_depth;
	if (!r_covered) {
		return 1.0;
	}
	vec2 texel = uv * sun_map_size - 0.5;
	vec2 b = floor(texel);
	vec2 f = texel - b;
	ivec2 c = ivec2(b);
	int last = int(sun_map_size) - 1;
	float lit[4];
	for (int k = 0; k < 4; k++) {
		ivec2 q = clamp(c + ivec2(k & 1, k >> 1), ivec2(0), ivec2(last));
		vec4 texel = p_map == 0 ? texelFetch(sun_map0, q, 0) : texelFetch(sun_map1, q, 0);
		lit[k] = t - p_bias <= sun_map_depth(texel) * p_depth ? 1.0 : 0.0;
	}
	return mix(mix(lit[0], lit[1], f.x), mix(lit[2], lit[3], f.x), f.y);
}

// The sun shadow from the maps (the bodies' own shadows as sun_shadow()).
float sun_map_shadow(vec3 p, vec3 n, vec3 sun, float scale) {
	vec3 start = p + n * 0.5 * scale;
	if (sphere_shadow(start, sun) || grid_shadow(start, sun)) {
		return 0.0;
	}
	// A texel's ray sees its whole square as one depth: on a slope, part of
	// the square is nearer the sun than its middle. Allow for that.
	float ndl = max(dot(n, sun), 0.05);
	float slope = min(sqrt(1.0 - ndl * ndl) / ndl, 4.0);
	bool covered;
	float texel0 = sun_map_extent0 / sun_map_size;
	float lit = sun_map_lookup(0, sun_map_origin0, sun_map_extent0, sun_map_depth0, p, sun, texel0 * (1.0 + slope) + 0.5 * scale, covered);
	if (covered) {
		return lit;
	}
	float texel1 = sun_map_extent1 / sun_map_size;
	return sun_map_lookup(1, sun_map_origin1, sun_map_extent1, sun_map_depth1, p, sun, texel1 * (1.0 + slope) + 0.5 * scale, covered);
}

// 1 = sunlit, 0 = shadowed: hard shadows. A ray is in shadow only once a
// sample lands inside solid; passing close to a surface doesn't count
// (scoring near misses gave soft edges, but they depend on where samples
// happen to fall and showed as streaks along the sun's direction). p is on
// the surface and `scale` the texel size of the level there.
//
// Coarse levels describe a surface only to within about a texel, so a ray
// starting close to it can hit the surface it is leaving: black speckles that
// shift as you move. The ray starts 1.5 texels out (plus half along the
// normal) and ignores everything within the first 3 texels.
float sun_shadow(vec3 p, vec3 n, vec3 sun, float scale) {
	vec3 start = p + n * 0.5 * scale;
	if (sphere_shadow(start, sun) || grid_shadow(start, sun)) {
		return 0.0;
	}
	float t = 1.5 * scale;
	vec2 page = vec2(-1.0); // (see level_density_paged())
	for (int i = 0; i < SHADOW_STEPS; i++) {
		if (t > SHADOW_DISTANCE) {
			break;
		}
		float s;
		float far;
		float d = density_ray_paged(start + sun * t, sun, s, far, page);
		if (d > 0.0 && t >= 3.0 * scale) {
			return 0.0; // inside an occluder
		}
		// A minimum step growing with distance keeps rays from creeping along
		// a surface until they run out of steps.
		t += max(step_length(d, far, s), 0.1 * s + 0.01 * t);
	}
	return 1.0;
}

