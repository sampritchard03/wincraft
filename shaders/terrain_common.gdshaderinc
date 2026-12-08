// Shared by terrain.gdshader and terrain_prepass.gdshader: reading the
// SculptTerrain density clipmap (gdextension/src/clipmap.h) and marching rays
// through it.

// Set by SculptTerrain. Level l has 2^l voxels per texel (see Clipmap,
// ClipGpu): clip_level<l>, a 3D texture of its storage, sampled with
// wrapping (world texel w, = position / 2^l, is at w mod clip_size) and
// trilinear filtering. Each texel (RGBA8): R the density in 1/16ths of the
// level's texel size + 128, so a level holds distances up to CLAMP of its
// own texels; G and B the material (see material_at): G under 128 is a
// block's texture layer, otherwise the point is a plain color whose 15 bits
// (5 red, 5 green, 5 blue, red highest) are G's low 7 bits and B. Levels
// past the ones in use are bound to level 0's (never read).
uniform sampler3D clip_level0 : filter_linear, repeat_enable;
uniform sampler3D clip_level1 : filter_linear, repeat_enable;
uniform sampler3D clip_level2 : filter_linear, repeat_enable;
uniform sampler3D clip_level3 : filter_linear, repeat_enable;
uniform sampler3D clip_level4 : filter_linear, repeat_enable;
uniform sampler3D clip_level5 : filter_linear, repeat_enable;
uniform sampler3D clip_level6 : filter_linear, repeat_enable;
uniform sampler3D clip_level7 : filter_linear, repeat_enable;
// Brick distances of every level (see far_distance), worked out on the GPU
// (ClipGpu): layer l * bricks + z is slice z of level l's bricks, which wrap
// around like the texels.
uniform sampler2DArray clip_bricks : filter_nearest, repeat_enable;
uniform float clip_brick_count = 32.0; // bricks per level side
uniform int clip_count = 0;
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
// Leaves (VoxelWorld's MAT_LEAVES) let some sunlight through: what's left
// after each voxel of them, exp(-LEAF_ABSORB): a soft shade under a tree.
const float LEAF_MATERIAL = 19.0;
const float LEAF_ABSORB = 0.2;
const float STEP_CONE = 1.5; // smallest step, in pixel widths
const float BLEND = 16.0; // texels over which a level hands over to the next
// Rays skimming low over bumpy ground or past cloud edges need hundreds of
// steps to reach what's behind (Gewgel: up to ~400); at 200 that land was left
// out as a band of sky behind every near silhouette. Only those rays take
// the extra steps, so it costs next to nothing in frame time.
const int MAX_STEPS = 512;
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
// of texels away (2 fewer for interpolation). Surface beyond this level's
// reach is the next level's business (and unknown to this one), so the jump
// stops just past it: reach_left is how far that is, in texels (or to the
// edge of what the level holds right, if nearer: while a move uploads).
float far_distance(vec3 w, float level, float reach_left, float scale) {
	vec3 brick = floor(w / BRICK);
	float layer = level * clip_brick_count + mod(brick.z, clip_brick_count);
	float k = floor(textureLod(clip_bricks, vec3((brick.xy + 0.5) / clip_brick_count, layer), 0.0).r * 255.0 + 0.5);
	float jump = min((k - 1.0) * BRICK - 2.0, reach_left + 2.0);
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

// Level `level`'s texel at storage coordinate uvw (0..1 = the whole
// storage, wrapping), filtered; texel_at() the same unfiltered, whole texels.
// (A chain of constant-indexed samplers: the level varies per pixel.)
vec4 level_sample(float level, vec3 uvw) {
	if (level < 0.5) return textureLod(clip_level0, uvw, 0.0);
	if (level < 1.5) return textureLod(clip_level1, uvw, 0.0);
	if (level < 2.5) return textureLod(clip_level2, uvw, 0.0);
	if (level < 3.5) return textureLod(clip_level3, uvw, 0.0);
	if (level < 4.5) return textureLod(clip_level4, uvw, 0.0);
	if (level < 5.5) return textureLod(clip_level5, uvw, 0.0);
	if (level < 6.5) return textureLod(clip_level6, uvw, 0.0);
	return textureLod(clip_level7, uvw, 0.0);
}
vec4 texel_at(float level, ivec3 at) {
	if (level < 0.5) return texelFetch(clip_level0, at, 0);
	if (level < 1.5) return texelFetch(clip_level1, at, 0);
	if (level < 2.5) return texelFetch(clip_level2, at, 0);
	if (level < 3.5) return texelFetch(clip_level3, at, 0);
	if (level < 4.5) return texelFetch(clip_level4, at, 0);
	if (level < 5.5) return texelFetch(clip_level5, at, 0);
	if (level < 6.5) return texelFetch(clip_level6, at, 0);
	return texelFetch(clip_level7, at, 0);
}

// One level's density at p (and in r_far a safe step there).
float level_density(vec3 p, float level, float scale, float reach_left, out float r_far) {
	vec3 w = p / scale;
	float d = (level_sample(level, (w + 0.5) / clip_size).r * 255.0 - 128.0) / 16.0 * scale;
	r_far = near_surface(d, scale) ? -d : far_distance(w, level, reach_left, scale);
	return d;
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
	vec4 kinds4 = vec4(0.0); // (16 .. 19)
	vec4 kinds5 = vec4(0.0); // (20 .. 23)
	float painted = 0.0;
	vec3 nearest = vec3(0.0);
	float nearest_vote = -1.0;
	// Painted air is a coat over the ground it faces (survival's brush,
	// SculptTerrain's brush_paint_layer): any of it round p covers the
	// ground, whatever's under it. (Outvoting the ground instead left the
	// ground showing in rings where it sat low between grid points.)
	float coat = 0.0;
	vec3 coat_color = vec3(0.0);
	for (int k = 0; k < 8; k++) {
		vec3 o = vec3(float(k & 1), float((k >> 1) & 1), float((k >> 2) & 1));
		vec4 texel = texel_at(level, ivec3(mod(b + o, clip_size)));
		vec3 tw = mix(1.0 - f, f, o);
		bool is_solid = texel.r * 255.0 > 128.5;
		float solid = is_solid ? 1.0 : 0.15;
		int g = int(texel.g * 255.0 + 0.5);
		float weight = tw.x * tw.y * tw.z;
		float vote = weight * solid;
		if (g >= 128 && !is_solid && weight > coat) {
			coat = weight;
			int coat_bits = (g & 127) * 256 + int(texel.b * 255.0 + 0.5);
			coat_color = vec3(float((coat_bits >> 10) & 31), float((coat_bits >> 5) & 31), float(coat_bits & 31)) / 31.0;
		}
		if (g < 128) {
			vec4 kind = vec4(float(g));
			kinds0 += vote * step(abs(kind - vec4(0.0, 1.0, 2.0, 3.0)), vec4(0.5));
			kinds1 += vote * step(abs(kind - vec4(4.0, 5.0, 6.0, 7.0)), vec4(0.5));
			kinds2 += vote * step(abs(kind - vec4(8.0, 9.0, 10.0, 11.0)), vec4(0.5));
			kinds3 += vote * step(abs(kind - vec4(12.0, 13.0, 14.0, 15.0)), vec4(0.5));
			kinds4 += vote * step(abs(kind - vec4(16.0, 17.0, 18.0, 19.0)), vec4(0.5));
			kinds5 += vote * step(abs(kind - vec4(20.0, 21.0, 22.0, 23.0)), vec4(0.5));
		} else {
			painted += vote;
			if (vote > nearest_vote) {
				nearest_vote = vote;
				int bits = (g & 127) * 256 + int(texel.b * 255.0 + 0.5);
				nearest = vec3(float((bits >> 10) & 31), float((bits >> 5) & 31), float(bits & 31)) / 31.0;
			}
		}
	}
	if (coat > 0.01) {
		return vec4(-1.0, coat_color);
	}
	float best = -1.0;
	float best_votes = painted > 0.0 ? painted : -1.0;
	heaviest_kind(kinds0, 0.0, best, best_votes);
	heaviest_kind(kinds1, 4.0, best, best_votes);
	heaviest_kind(kinds2, 8.0, best, best_votes);
	heaviest_kind(kinds3, 12.0, best, best_votes);
	heaviest_kind(kinds4, 16.0, best, best_votes);
	heaviest_kind(kinds5, 20.0, best, best_votes);
	return best >= 0.0 ? vec4(best, 0.0, 0.0, 0.0) : vec4(-1.0, nearest);
}

bool is_leaves(vec3 q) {
	return abs(material_at(q).x - LEAF_MATERIAL) < 0.5;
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
// (density()): a step is a safe distance either way, and sampling two
// levels on every step of every ray cost ~1.7 ms a frame on an Intel HD 4400.

// Density at p (> 0 = solid; outside every level: air), from the one level
// used there (for stepping along rays). r_far: in air, a distance that is
// safe to step any way; r_scale: voxels per texel of the finest level used.
float density(vec3 p, out float r_scale, out float r_far) {
	float level;
	float reach_left;
	if (!pick_level(p, level, r_scale, reach_left)) {
		r_far = CLAMP * r_scale;
		return -CLAMP * r_scale;
	}
	return level_density(p, level, r_scale, reach_left, r_far);
}

// The same, blended across level hand-overs (for what is drawn).
float density_blended(vec3 p, out float r_scale, out float r_far) {
	float level;
	float reach_left;
	if (!pick_level(p, level, r_scale, reach_left)) {
		r_far = CLAMP * r_scale;
		return -CLAMP * r_scale;
	}
	float d = level_density(p, level, r_scale, reach_left, r_far);
	vec3 rel = abs(p - view_position);
	float reach = max(max(rel.x, rel.y), rel.z);
	float w = clamp((clip_reach * r_scale - reach) / (BLEND * r_scale), 0.0, 1.0);
	float reach_next;
	if (w < 1.0 && next_level_holds(p, level, reach_next)) {
		float far_next;
		d = mix(level_density(p, level + 1.0, r_scale * 2.0, reach_next, far_next), d, w);
		r_far = near_surface(d, r_scale) ? -d : min(r_far, far_next);
	}
	return d;
}

float density_only(vec3 p) {
	float s;
	float f;
	return density_blended(p, s, f);
}

// How far from a surface a point the density says is d (< 0) away really
// is, about: d over how fast the density changes there. The generator's
// densities are only safe bounds on the distance (divided by how fast its
// noise could change, or held low near terrace risers and where it doesn't
// look closer), so a reading of a few voxels can be open air a dozen or more
// voxels from anything: taken as "within a pixel of a surface" from afar,
// that drew ground in mid-air. scale: the level's voxels per texel.
float surface_distance(vec3 p, float d, float scale) {
	float e = 0.5 * scale;
	vec3 g = vec3(0.0);
	for (int k = 0; k < 4; k++) {
		vec3 dir = tetra_direction(k);
		g += dir * density_only(p + dir * e);
	}
	// tetra_direction()s are (+-1, +-1, +-1), not unit: the 4 directions' sum
	// of d d^T is 4 (not 4/3), so g is 4 e times the gradient.
	float slope = length(g) / (e * 4.0);
	return -d / max(slope, 0.1);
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

// VR (scripts/world/vr.gd), in the copies of these shaders it makes with
// VR_STEREO defined (flat play compiles none of this): each eye's rays come
// from these instead of the camera's built-ins, in every pass. The march
// and body passes are plain viewports (one per eye), the full image is
// multiview, and all of them must shoot exactly the same ray through a
// pixel (the full image uses the passes' hits as they are); the built-ins
// differ between them (the multiview ones are the centre camera's, plus
// EYE_OFFSET) and come from the headset's pose at different moments. Per
// eye (0 left, 1 right): its position, its axes (x right, y up, z back,
// world space) and the tangents of its view's edges (left, right, bottom,
// top; asymmetric in a headset).
#ifdef VR_STEREO
uniform vec3 vr_eye_position[2];
uniform vec3 vr_eye_x[2];
uniform vec3 vr_eye_y[2];
uniform vec3 vr_eye_z[2];
uniform vec4 vr_eye_tangents[2];
// The eye a march or body pass renders (its quad's; the full image's is
// VIEW_INDEX).
instance uniform int vr_pass_eye = 0;
#endif

// Which eye this pixel is for (0 without VR).
int vr_eye(int view_index) {
#ifdef VR_STEREO
	return clamp(view_index + vr_pass_eye, 0, 1);
#else
	return 0;
#endif
}

// The ray through the pixel at screen_uv: the camera's, or in VR the eye's.
void camera_ray(vec2 screen_uv, int eye, mat4 inv_projection, mat4 inv_view, vec3 camera_position, out vec3 r_origin, out vec3 r_direction) {
#ifdef VR_STEREO
	vec4 tan_edges = vr_eye_tangents[eye];
	// screen_uv (0, 0) is the top left.
	float x = mix(tan_edges.x, tan_edges.y, screen_uv.x);
	float y = mix(tan_edges.w, tan_edges.z, screen_uv.y);
	r_origin = vr_eye_position[eye];
	r_direction = normalize(vr_eye_x[eye] * x + vr_eye_y[eye] * y - vr_eye_z[eye]);
#else
	r_origin = camera_position;
	r_direction = view_ray(screen_uv, inv_projection, inv_view);
#endif
}

// How wide a pixel is, as an angle (radians, near enough): 2 / ([1][1] *
// height) for a camera (abs(): the projection can be flipped vertically
// when rendering into a texture), the eye's view height / pixels in VR.
float pixel_cone(int eye, mat4 projection, float viewport_height) {
#ifdef VR_STEREO
	return (vr_eye_tangents[eye].w - vr_eye_tangents[eye].z) / viewport_height;
#else
	return 2.0 / (abs(projection[1][1]) * viewport_height);
#endif
}

// A pass's pixel for the pixel being drawn. Flat: the same one (the passes
// are the same size). VR: the multiview image may be a pixel off the passes'
// size (scaled), so by position.
ivec2 pass_pixel(vec2 frag_coord, vec2 screen_uv, ivec2 pass_size) {
#ifdef VR_STEREO
	return clamp(ivec2(screen_uv * vec2(pass_size)), ivec2(0), pass_size - 1);
#else
	return ivec2(frag_coord);
#endif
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
	for (int i = 0; i < MAX_STEPS; i++) {
		if (r_t > t_end) {
			return MARCH_LEFT_VIEW;
		}
		float far;
		r_d = density(ro + rd * r_t, r_scale, far);
		float within = min(p_hit_cone * r_t, p_hit_limit);
		if (r_d > -within) {
			if (r_d > 0.0) {
				return MARCH_HIT;
			}
			// Near by the density: a hit only if the surface really is (see
			// surface_distance()); otherwise on, by about that distance.
			float really = surface_distance(ro + rd * r_t, r_d, r_scale);
			if (really <= within) {
				return MARCH_HIT;
			}
			r_t_prev = r_t;
			r_d_prev = r_d;
			r_t += max(min(0.5 * really, CLAMP * r_scale), p_step_cone * r_t);
			continue;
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
		// if one is within a pixel and a half of a surface (or a few voxels,
		// near), drawing that beats leaving a hole. (Really within: see
		// surface_distance(). Open air can be stored as only a few voxels
		// from a surface, and a ray running along it would draw it as ground.)
		float near = 1.5 * max(HIT_LIMIT, p_cone * t);
		hit = d > -near && surface_distance(ro + rd * t, min(d, 0.0), scale) < near ? t : -1.0;
	} else if (result == MARCH_HIT) {
		if (d <= 0.0) {
			hit = t; // grazing within a pixel
		} else {
			// The density is close to linear across one step: two secant
			// steps between the last point in air and this one in solid.
			float a = t_prev, da = d_prev, b = t, db = d;
			for (int j = 0; j < 2; j++) {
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
