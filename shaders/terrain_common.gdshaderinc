// Shared by terrain.gdshader and terrain_prepass.gdshader: reading the
// SculptTerrain density clipmap (gdextension/src/clipmap.h) and marching rays
// through it.

// Set by SculptTerrain. Level l has 2^l voxels per texel (see Clipmap). Each
// texel (RGBA8):
// R is the density in 1/16ths of the level's texel size + 128, so a level
// holds distances up to CLAMP of its own texels; G the same for the texel
// one slice up (so one read gives both slices a point lies between); B and
// A the material (see material_at): B under 128 is a block's texture layer,
// otherwise the point is a plain color whose 15 bits (5 red, 5 green, 5
// blue, red highest) are B's low 7 bits and A. Storage wraps around: world
// texel w (= position / 2^l) is at storage texel w mod clip_size.
//
// Storage is cut into PAGE^3 pages, and only pages with surface are on the
// GPU, each a layer of clip_pool (every level's, one texture): its PAGE z
// slices as tiles of (PAGE + 1)^2 texels, PAGE_TILES across (the extra row
// and column hold the next page's first, so filtering never leaves a tile).
// clip_pages says, per level and page, which layer (+ 2), or 0: only far
// air, 1: only far rock (no layer: their densities are -CLAMP / +CLAMP).
// Few samplers, because a phone's GPU may have only 16 texture units and
// Godot binds its own textures (the sky, shadow atlases, the screen) to the
// top ones: with a sampler a level, the bodies' and blocks' samplers landed
// on those and read the engine's textures instead (Mali: invisible objects,
// white ground). Keep this shader's samplers few (they're given units in
// the order declared).
uniform sampler2DArray clip_pool : filter_linear;
uniform sampler2D clip_pages : filter_nearest;
const float PAGE = 32.0; // Clipmap::PAGE
const float PAGE_TILES = 8.0; // SculptTerrain::PAGE_TILES
const vec2 POOL_SIZE = vec2(PAGE_TILES * (PAGE + 1.0), PAGE / PAGE_TILES * (PAGE + 1.0));
// Brick distances of every level (see far_distance): layer l * bricks + z is
// slice z of level l's bricks, which wrap around like the texels. A brick's
// byte also holds the pyramid above it (Clipmap::EMPTY_32 / EMPTY_128).
uniform sampler2DArray clip_bricks : filter_nearest, repeat_enable;
uniform float clip_brick_count = 32.0; // bricks per level side
uniform int clip_count = 0;
// Never set: 0. Small loops count to N + keep_loops rather than N, so the
// compiler can't unroll them. Unrolled, each copy of the body inlined a whole
// density lookup (a body's is up to 4 blended frames), and the terrain
// shader grew too big to compile without spilling registers on an Intel HD
// 4400; one copy does the same work.
uniform int keep_loops = 0;

// The 4 directions of a tetrahedral gradient (one sample each): k = 0..3.
vec3 tetra_direction(int k) {
	return vec3(k == 0 || k == 3 ? 1.0 : -1.0, k >= 2 ? 1.0 : -1.0, k == 1 || k == 3 ? 1.0 : -1.0);
}
uniform vec3 clip_origin[8]; // world position of each level's first texel
// Texels from clip_origin each level holds right: its size, or less while a
// move is uploading (only where the old and new boxes overlap; see
// SculptTerrain::bind_material()).
uniform vec3 clip_extent[8];
uniform float clip_size = 256.0;
// Level l is used within clip_reach * 2^l voxels of the camera (largest of
// |dx|, |dy|, |dz|); Clipmap::reach(). Its box always reaches 3 texels beyond.
uniform float clip_reach = 109.0;
uniform vec3 view_position; // the camera position the clipmap was last centred on
uniform float view_distance_limit = 3488.0; // SculptTerrain.view_distance

const float CLAMP = 127.0 / 16.0; // DENSITY_CLAMP, in texels of the level
const float BRICK = 8.0; // Clipmap::BRICK
const float STEP_CONE = 1.5; // smallest step, in pixel widths
const float BLEND = 16.0; // texels over which a level hands over to the next
const int MAX_STEPS = 160;
// The most a drawn ray may pass from a surface and still count as hitting it,
// in voxels, however wide a pixel is out there. It must stay under the
// smallest distance open air can be stored as: an edited chunk's air (clamped
// at CLAMP voxels, ~7.9) and the generator's bound near island cell faces
// (its margin, 9). Far away, where a pixel is wider than that, rays would
// otherwise "hit" that air, drawing a grid of cell faces and boxes around
// edited chunks.
const float HIT_LIMIT = 4.0;

bool inside(vec3 q, vec3 extent) {
	// Keep a texel of margin for interpolation and the normal's samples.
	return all(greaterThanEqual(q, vec3(1.0))) && all(lessThanEqual(q, extent - 2.0));
}

// How many texels q is inside that box (Chebyshev, like the reach).
float box_left(vec3 q, vec3 extent) {
	vec3 left = min(q - 1.0, extent - 2.0 - q);
	return min(min(left.x, left.y), left.z);
}

// Whether a density read from a level with `scale` voxels per texel is an
// actual distance (true near the surface) rather than the clamped "at least
// CLAMP texels away".
bool near_surface(float d, float scale) {
	return d > (0.01 - CLAMP) * scale;
}

// How far a ray at world texel w of level L, CLAMP or more texels from the
// surface, can safely jump, in voxels. The brick holding w is k bricks
// (Chebyshev) from one with surface, so the surface is at least k - 1 bricks
// of texels away (2 fewer for interpolation). Along a known direction rd
// (zero: unknown), the pyramid can do better: if the brick's group of 4^3
// bricks (32^3 texels), or of 16^3 (128^3), holds no surface at all, the ray
// crosses the rest of it in one step (to 2 texels short of its far side,
// for interpolation). Surface beyond this level's reach is the next level's
// business (and unknown to this one), so the jump stops just past it:
// reach_left is how far that is, in texels (or to the edge of what the level
// holds right, if nearer: while a move uploads). Normally both depend only on
// the camera and the world, not on where the level's box sits.
float far_distance(vec3 w, vec3 rd, float level, float reach_left, float scale) {
	vec3 brick = floor(w / BRICK);
	float layer = level * clip_brick_count + mod(brick.z, clip_brick_count);
	int v = int(textureLod(clip_bricks, vec3((brick.xy + 0.5) / clip_brick_count, layer), 0.0).r * 255.0 + 0.5);
	float k = float(v & 15);
	float jump = (k - 1.0) * BRICK - 2.0;
	if ((v & 48) != 0 && dot(rd, rd) > 0.0) {
		float group = (v & 32) != 0 ? 128.0 : 32.0;
		vec3 lo = floor(w / group) * group;
		vec3 ahead = mix(w - lo, lo + group - w, step(0.0, rd));
		vec3 along = ahead / max(abs(rd), vec3(1e-6));
		jump = max(jump, min(min(along.x, along.y), along.z) - 2.0);
	}
	jump = min(jump, reach_left + 2.0);
	// Beyond the bricks' reach, the clamped density itself says the surface is
	// at least ~CLAMP texels away; take the same 0.6 safety factor as near it.
	return max(jump, 0.6 * CLAMP) * scale;
}

// Which level a point uses (see density()): the finest whose reach (a cube
// round the camera, clip_reach * 2^l) holds it and whose box holds it right.
// r_reach_left: texels from p to where that stops (the reach, or the edge of
// what the level holds right, if nearer: while a move uploads). Returns false
// if no level holds p. The choice is a chain of constant-indexed tests (a
// variable index into the uniform arrays is several times slower on Intel
// GPUs); the sampling after it is one piece of code for every level. (It
// was one per level, and every call site inlined all eight: the terrain
// shader came to ~20,000 instructions, spilling registers.)
#define PICK_LEVEL(L, SCALE) \
if (clip_count > L && reach <= clip_reach * SCALE) { \
	vec3 q = (p - clip_origin[L]) / SCALE; \
	if (inside(q, clip_extent[L])) { \
		r_level = float(L); \
		r_scale = SCALE; \
		r_reach_left = min(clip_reach - reach / SCALE, box_left(q, clip_extent[L])); \
		return true; \
	} \
}
bool pick_level(vec3 p, out float r_level, out float r_scale, out float r_reach_left) {
	vec3 rel = abs(p - view_position);
	float reach = max(max(rel.x, rel.y), rel.z);
	PICK_LEVEL(0, 1.0)
	PICK_LEVEL(1, 2.0)
	PICK_LEVEL(2, 4.0)
	PICK_LEVEL(3, 8.0)
	PICK_LEVEL(4, 16.0)
	PICK_LEVEL(5, 32.0)
	PICK_LEVEL(6, 64.0)
	PICK_LEVEL(7, 128.0)
	r_level = -1.0;
	r_scale = exp2(float(max(clip_count - 1, 0)));
	r_reach_left = 0.0;
	return false;
}

// Whether the level after `level` holds p right (for blending across the
// hand-over), and its r_reach_left.
#define NEXT_LEVEL(L, SCALE) \
if (level < float(L) + 0.5) { \
	vec3 q = (p - clip_origin[L]) / SCALE; \
	r_reach_left = min(clip_reach - reach / SCALE, box_left(q, clip_extent[L])); \
	return inside(q, clip_extent[L]); \
}
bool next_level_holds(vec3 p, float level, out float r_reach_left) {
	vec3 rel = abs(p - view_position);
	float reach = max(max(rel.x, rel.y), rel.z);
	r_reach_left = 0.0;
	if (float(clip_count) < level + 1.5) {
		return false;
	}
	NEXT_LEVEL(1, 2.0)
	NEXT_LEVEL(2, 4.0)
	NEXT_LEVEL(3, 8.0)
	NEXT_LEVEL(4, 16.0)
	NEXT_LEVEL(5, 32.0)
	NEXT_LEVEL(6, 64.0)
	NEXT_LEVEL(7, 128.0)
	return false;
}

// The pool layer holding page `page` (storage pages) of a level, or -2: only
// far air, -1: only far rock.
float page_layer(float level, vec3 page) {
	float pages = clip_size / PAGE;
	vec2 e = texelFetch(clip_pages, ivec2(int(page.x + page.y * pages), int(page.z + level * pages)), 0).rg;
	return floor(e.r * 255.0 + 0.5) + floor(e.g * 255.0 + 0.5) * 256.0 - 2.0;
}

// Where storage texel `local` (within its page, whole texels) of slice
// local.z is in its pool layer's tile, texels.
vec2 page_tile(vec3 local) {
	float row = floor(local.z / PAGE_TILES);
	return vec2(local.z - row * PAGE_TILES, row) * (PAGE + 1.0) + local.xy;
}

// One level's density at p (and in r_far a safe step there along rd). The
// hardware filters within a slice's tile and the shader blends the two
// slices around the point (both in one texel, R and G). r_page: the last
// page looked up (x: which, level and page; y: its layer), so a march, most
// of whose steps stay in one page, reads the page table only when it moves
// on to another (the read before every step cost ~0.8 ms a frame on an Intel
// HD 4400); start it at vec2(-1.0).
float level_density_paged(vec3 p, vec3 rd, float level, float scale, float reach_left, out float r_far, inout vec2 r_page) {
	vec3 w = p / scale;
	vec3 b = floor(w);
	vec3 st = mod(b, clip_size);
	vec3 page = floor(st / PAGE);
	float pages = clip_size / PAGE;
	float key = ((level * pages + page.z) * pages + page.y) * pages + page.x;
	if (key != r_page.x) {
		r_page = vec2(key, page_layer(level, page));
	}
	float layer = r_page.y;
	float d;
	if (layer < 0.0) {
		d = (layer < -1.5 ? -CLAMP : CLAMP) * scale;
	} else {
		vec2 uv = (page_tile(st - page * PAGE) + (w.xy - b.xy) + 0.5) / POOL_SIZE;
		vec2 slices = textureLod(clip_pool, vec3(uv, layer), 0.0).rg;
		d = (mix(slices.x, slices.y, w.z - b.z) * 255.0 - 128.0) / 16.0 * scale;
	}
	r_far = near_surface(d, scale) ? -d : far_distance(w, rd, level, reach_left, scale);
	return d;
}

float level_density(vec3 p, vec3 rd, float level, float scale, float reach_left, out float r_far) {
	vec2 page = vec2(-1.0);
	return level_density_paged(p, rd, level, scale, reach_left, r_far, page);
}

// The material at p, from the finest level that covers it (as density()
// picks them): x is a block's texture layer, or -1 for a plain color, which
// is then yzw. Points hold one material each, 1 level texel apart, so taking
// the nearest one would draw material boundaries as texel-sized cubes.
// Instead each of the 8 points around p votes with its trilinear weight
// (solid points count more: the surface belongs to them) for its kind of
// material, a block or "colored", and the kind with the most weight wins.
// The boundary then runs where the votes balance, a smooth curve between
// the points. A colored result's color is not blended: the colored point
// with the most weight gives it (nearest filtering), so paint stays crisp.
// The votes are summed per kind (block kinds 0-15, four to a vec4), rather
// than kept per point and compared pairwise: no local arrays, and 8 reads
// and sums instead of 64 comparisons.
// material_at()'s tally: the kind (p_first .. p_first + 3) with the most
// votes, if it has more than r_best_votes.
void heaviest_kind(vec4 p_votes, float p_first, inout float r_best, inout float r_best_votes) {
	if (p_votes.x > r_best_votes) { r_best_votes = p_votes.x; r_best = p_first; }
	if (p_votes.y > r_best_votes) { r_best_votes = p_votes.y; r_best = p_first + 1.0; }
	if (p_votes.z > r_best_votes) { r_best_votes = p_votes.z; r_best = p_first + 2.0; }
	if (p_votes.w > r_best_votes) { r_best_votes = p_votes.w; r_best = p_first + 3.0; }
}

vec4 material_at(vec3 p) {
	float level;
	float scale;
	float reach_left;
	if (!pick_level(p, level, scale, reach_left)) {
		return vec4(2.0, 0.0, 0.0, 0.0); // stone
	}
	vec3 w = p / scale;
	vec3 b = floor(w);
	vec3 f = w - b;
	vec4 kinds0 = vec4(0.0);
	vec4 kinds1 = vec4(0.0);
	vec4 kinds2 = vec4(0.0);
	vec4 kinds3 = vec4(0.0);
	float painted = 0.0;
	vec3 nearest = vec3(0.0);
	float nearest_vote = -1.0;
	for (int k = 0; k < 8; k++) {
		vec3 o = vec3(float(k & 1), float((k >> 1) & 1), float((k >> 2) & 1));
		vec3 st = mod(b + o, clip_size);
		vec3 page = floor(st / PAGE);
		float layer = page_layer(level, page);
		// (A page of only far air or rock: its points are that, stone.)
		vec4 texel = layer < 0.0 ? vec4(layer < -1.5 ? 1.0 / 255.0 : 1.0, 0.0, 2.0 / 255.0, 0.0)
				: texelFetch(clip_pool, ivec3(ivec2(page_tile(st - page * PAGE)), int(layer)), 0);
		vec3 tw = mix(1.0 - f, f, o);
		float solid = texel.r * 255.0 > 128.5 ? 1.0 : 0.15;
		float vote = tw.x * tw.y * tw.z * solid;
		int g = int(texel.b * 255.0 + 0.5);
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
				int bits = (g & 127) * 256 + int(texel.a * 255.0 + 0.5);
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

// Which level a point uses depends only on its distance from the camera:
// level l covers up to clip_reach * 2^l, handing over to level l + 1 across
// the last BLEND * 2^l. Because the choice doesn't depend on where a level's
// box happens to be, the image doesn't change when one moves, and the edge
// of a box (where a move's new layers may still be uploading) is never read.
//
// density_blended() mixes the next level in across the hand-over zone
// (sampling both), which is what makes it seamless. Only what is seen needs
// that: the hit itself, its normal and its occlusion (density_only()). Steps
// along a ray (march_core(), shadows, open_sky()) take the one level
// (density_ray()): a step is a safe distance either way, and sampling two
// levels on every step of every ray cost ~1.7 ms a frame on an Intel HD 4400.

// Density at p (> 0 = solid; outside every level: air), from the one level
// used there (for stepping along rays). r_far: in air, a distance that is
// safe to step along rd (a unit vector; zero: any way); r_scale: voxels per
// texel of the finest level used.
float density_ray_paged(vec3 p, vec3 rd, out float r_scale, out float r_far, inout vec2 r_page) {
	float level;
	float reach_left;
	if (!pick_level(p, level, r_scale, reach_left)) {
		r_far = CLAMP * r_scale;
		return -CLAMP * r_scale;
	}
	return level_density_paged(p, rd, level, r_scale, reach_left, r_far, r_page);
}

float density_ray(vec3 p, vec3 rd, out float r_scale, out float r_far) {
	vec2 page = vec2(-1.0);
	return density_ray_paged(p, rd, r_scale, r_far, page);
}

float density(vec3 p, out float r_scale, out float r_far) {
	return density_ray(p, vec3(0.0), r_scale, r_far);
}

// The same, blended across level hand-overs (for what is drawn).
float density_blended(vec3 p, out float r_scale, out float r_far) {
	float level;
	float reach_left;
	if (!pick_level(p, level, r_scale, reach_left)) {
		r_far = CLAMP * r_scale;
		return -CLAMP * r_scale;
	}
	float d = level_density(p, vec3(0.0), level, r_scale, reach_left, r_far);
	vec3 rel = abs(p - view_position);
	float reach = max(max(rel.x, rel.y), rel.z);
	float w = clamp((clip_reach * r_scale - reach) / (BLEND * r_scale), 0.0, 1.0);
	float reach_next;
	if (w < 1.0 && next_level_holds(p, level, reach_next)) {
		float far_next;
		d = mix(level_density(p, vec3(0.0), level + 1.0, r_scale * 2.0, reach_next, far_next), d, w);
		r_far = near_surface(d, r_scale) ? -d : min(r_far, far_next);
	}
	return d;
}

float density_only(vec3 p) {
	float s;
	float f;
	return density_blended(p, s, f);
}

// How far the clipmap reaches along a ray, at most.
float view_distance() {
	// The last level ends at its reach (a cube around the camera); fade out
	// before that.
	return min(view_distance_limit, clip_reach * exp2(float(max(clip_count - 1, 0))));
}

// Near the surface the density is an estimate that can change by up to ~1.7
// per voxel, so only part of it is safe to step; far away r_far is safe as is.
float step_length(float d, float far, float scale) {
	return near_surface(d, scale) ? max(-d * 0.6, 0.1 * scale) : far;
}

// A ray through the screen pixel at SCREEN_UV, in world space.
vec3 view_ray(vec2 screen_uv, mat4 inv_projection, mat4 inv_view) {
	vec4 far_point = inv_projection * vec4(screen_uv * 2.0 - 1.0, 1.0, 1.0);
	return normalize((inv_view * vec4(far_point.xyz / far_point.w, 0.0)).xyz);
}

// How the march pass (terrain_prepass.gdshader) hands terrain.gdshader each
// pixel's hit. Its float target doesn't give back exactly what was written:
// on an Intel HD 4400 (Godot 4.7, Compatibility) anything under ~0.03 came
// back as 0, up to ~0.2 too low, over 1 too high, and 0.2 - 1 as written (to
// a half float's rounding). So every value stays within 0.25 - 1: the
// distance as a step number (HIT_STEP voxels each, 256 of them, far enough
// apart to survive) and the rest of a step (to ~0.07 voxels), and "no hit"
// as 1 against 0.25.
const float HIT_STEP = 64.0;

vec3 encode_hit(float t) {
	if (t < 0.0) {
		return vec3(0.25, 1.0, 0.25);
	}
	float step_number = min(floor(t / HIT_STEP), 255.0);
	float rest = clamp(t / HIT_STEP - step_number, 0.0, 1.0);
	return vec3(0.25 + (step_number + 0.5) / 256.0 * 0.75, 0.25, 0.25 + rest * 0.75);
}

// The hit encode_hit() wrote (voxels along the ray), or -1 for none.
float decode_hit(vec3 c) {
	if (c.g > 0.625) {
		return -1.0;
	}
	float step_number = floor((c.r - 0.25) / 0.75 * 256.0);
	return (step_number + clamp((c.b - 0.25) / 0.75, 0.0, 1.0)) * HIT_STEP;
}

// The same for a hit on a drawn body (terrain_bodies.gdshader, the body
// pass): the distance as encode_hit() keeps it, and in G which body (0 -
// 127: spheres, then grids from BODY_GRID_IDS), 1 for none.
const float BODY_GRID_IDS = 32.0; // MAX_BODY_SPHERES

vec3 encode_body_hit(float t, float id) {
	vec3 c = encode_hit(max(t, 0.0));
	c.g = t < 0.0 ? 1.0 : 0.25 + (id + 0.5) / 128.0 * 0.7;
	return c;
}

// The hit encode_body_hit() wrote (or -1), and in r_id which body.
float decode_body_hit(vec3 c, out float r_id) {
	if (c.g > 0.975) {
		r_id = -1.0;
		return -1.0;
	}
	r_id = floor((c.g - 0.25) / 0.7 * 128.0);
	return decode_hit(vec3(c.r, 0.25, c.b));
}

const int MARCH_HIT = 0;
const int MARCH_LEFT_VIEW = 1;
const int MARCH_OUT_OF_STEPS = 2;

// Marches from r_t until the ray comes within p_hit_cone * t (at most
// p_hit_limit) of a surface
// (MARCH_HIT; r_d > 0 means it is inside the solid, r_t_prev / r_d_prev the
// last point before), leaves the view, or runs out of steps. It never steps
// less than p_step_cone * t: rays skimming past a surface would otherwise
// creep along it in tiny steps (and a GPU runs a group of pixels as slowly
// as its slowest one). The cones are angles: a pixel's width per unit of
// distance, times however many pixels.
int march_core(vec3 ro, vec3 rd, float p_hit_cone, float p_hit_limit, float p_step_cone, inout float r_t,
		out float r_t_prev, out float r_d_prev, out float r_d, out float r_scale) {
	float t_end = view_distance();
	r_t_prev = r_t;
	r_d_prev = -CLAMP;
	r_d = -CLAMP;
	r_scale = 1.0;
	vec2 page = vec2(-1.0); // (see level_density_paged())
	for (int i = 0; i < MAX_STEPS; i++) {
		if (r_t > t_end) {
			return MARCH_LEFT_VIEW;
		}
		float far;
		r_d = density_ray_paged(ro + rd * r_t, rd, r_scale, far, page);
		if (r_d > -min(p_hit_cone * r_t, p_hit_limit)) {
			return MARCH_HIT;
		}
		r_t_prev = r_t;
		r_d_prev = r_d;
		// Within a pixel of a surface but outside p_hit_limit: a step as long
		// as the usual minimum (1.5 pixels, tens of voxels far away) could
		// jump right over a thin island, so take shorter ones until the ray
		// either hits or moves away.
		float min_step = p_step_cone * r_t;
		if (r_d > -p_hit_cone * r_t) {
			min_step = min(min_step, 1.5 * p_hit_limit);
		}
		r_t += max(step_length(r_d, far, r_scale), min_step);
	}
	return MARCH_OUT_OF_STEPS;
}

// Distance along the ray to the terrain, or -1 (terrain_prepass.gdshader,
// the march pass, for terrain.gdshader). p_cone: how wide a pixel is
// per unit of distance; a ray that passes within one pixel of a surface
// counts as a hit, and steps are at least 1.5 pixels.
float march(vec3 ro, vec3 rd, float t_start, float p_cone) {
	float t = t_start;
	float t_prev, d_prev, d, scale;
	int result = march_core(ro, rd, p_cone, HIT_LIMIT, STEP_CONE * p_cone, t, t_prev, d_prev, d, scale);
	float hit = -1.0;
	if (result == MARCH_OUT_OF_STEPS) {
		// That happens to rays skimming low over the ground for a long way;
		// if one is within a few voxels of a surface, drawing that beats
		// leaving a hole. (Not just "near" one as the clipmap sees it: open
		// air can be stored a few voxels from a surface, e.g. in edited
		// chunks, and a ray running along it would draw it as ground.)
		hit = d > -1.5 * HIT_LIMIT ? t : -1.0;
	} else if (result == MARCH_HIT) {
		if (d <= 0.0) {
			hit = t; // grazing within a pixel
		} else {
			// The density is close to linear across one step: two secant
			// steps between the last point in air and this one in solid.
			float a = t_prev, da = d_prev, b = t, db = d;
			for (int j = 0; j < 2 + keep_loops; j++) {
				float m = a + (b - a) * clamp(-da / (db - da), 0.05, 0.95);
				float dm = density_only(ro + rd * m);
				if (dm > 0.0) {
					b = m;
					db = dm;
				} else {
					a = m;
					da = dm;
				}
			}
			hit = a + (b - a) * clamp(-da / (db - da), 0.0, 1.0);
		}
	}
	return hit;
}
