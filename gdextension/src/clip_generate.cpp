#include "clip_gpu.h"

#include "voxel_world.h"

#include <godot_cpp/classes/rd_shader_source.hpp>
#include <godot_cpp/classes/rd_shader_spirv.hpp>
#include <godot_cpp/classes/rd_uniform.hpp>
#include <godot_cpp/core/error_macros.hpp>
#include <godot_cpp/variant/typed_array.hpp>

#include <algorithm>
#include <cmath>
#include <cstring>
#include <unordered_map>

// The world generator on the GPU: VoxelWorld::generate() (islands or
// terrain, with the features) ported to GLSL, run for the clipmap's texels
// of unedited ground, so moving around doesn't work out millions of noise
// samples on the CPU and send them up. It follows the C++ step by step
// (the same noise tables, the same order of operations), so it gives the
// same values but for float rounding: read voxel_world.cpp for the why of
// each rule. What needs 64-bit hashing or planning (which cells have
// islands, where features stand) is looked up on the CPU for the blocks
// being generated and passed in.

using namespace godot;

namespace {

enum GenPass {
	GEN_COLUMNS, // terrain: each generated block's columns' ground height and slope
	GEN_TEXELS, // the texels
	GEN_COUNT,
};

// std430 copies.
struct GpuSettings {
	int32_t a[4]; // world type, world size, y min, y max
	int32_t b[4]; // cell size, octaves, caves, has features (at this spacing: per level below)
	float c[4]; // detail, detail frequency, min radius, margin
	float d[4]; // terrain scale, terrain height, sea level, terrain top
	float e[4]; // terrain bottom, terrain version, -, -
	int32_t fbm_repeats[4];
	int32_t fbm_octaves[4];
	float fbm_k[4];
	int32_t noise_repeats[4]; // overhang, caves
	float noise_k[4];
};
struct GpuGenBlock {
	int32_t storage[4]; // first texel in storage; w: level
	int32_t world[4]; // first world texel; w: mixed
	int32_t cell_lo[4]; // first cell of its island table; w: where the table starts
	int32_t cell_n[4]; // cells a side; w: its first feature (in the lists)
	int32_t misc[4]; // x: features, y: its columns (in the column buffer)
};
struct GpuCell {
	float centre[4]; // w: radius
	float depth[4]; // x: depth, y: 1 if the cell has an island
};
struct GpuInstance {
	float shift[4]; // w: its shape
	float origin[4]; // w: scale
	float rows[3][4]; // to_local
	float lo[4];
	float hi[4];
};
struct GpuShape {
	int32_t size[4]; // w: first density / material
	float origin[4]; // w: voxel size
};

const char *GEN_SHADER = R"(
layout(local_size_x = 128, local_size_y = 1, local_size_z = 1) in;
layout(set = 0, binding = 0, rgba8) uniform restrict writeonly image3D level_images[5];
layout(set = 0, binding = 1) uniform sampler3D level_textures[5];
layout(set = 0, binding = 2, std430) restrict readonly buffer Settings {
	ivec4 a, b;
	vec4 c, d, e;
	ivec4 fbm_repeats, fbm_octaves;
	vec4 fbm_k;
	ivec4 noise_repeats;
	vec4 noise_k;
	uint perm[1536]; // simplex, Perlin, Perlin caves: 512 each
} S;
struct GenBlock {
	ivec4 storage, world, cell_lo, cell_n, misc;
};
layout(set = 0, binding = 3, std430) restrict readonly buffer Blocks { GenBlock blocks[]; };
struct Cell {
	vec4 centre, depth;
};
layout(set = 0, binding = 4, std430) restrict readonly buffer Cells { Cell cells[]; };
layout(set = 0, binding = 5, std430) restrict buffer Columns { vec2 columns[]; };
struct Instance {
	vec4 shift, origin, row0, row1, row2, lo, hi;
};
layout(set = 0, binding = 6, std430) restrict readonly buffer Instances { Instance instances[]; };
layout(set = 0, binding = 7, std430) restrict readonly buffer Lists { int lists[]; };
struct Shape {
	ivec4 size;
	vec4 origin;
};
layout(set = 0, binding = 8, std430) restrict readonly buffer Shapes { Shape shapes[]; };
layout(set = 0, binding = 9, std430) restrict readonly buffer Densities { float densities[]; };
layout(set = 0, binding = 10, std430) restrict readonly buffer Materials { uint materials[]; };
layout(set = 0, binding = 11, std430) restrict readonly buffer Owners { int owners[]; }; // per column set: a block it's for
layout(push_constant, std430) uniform Params {
	ivec4 a; // pass, threads, -, -
} p;

const float DENSITY_CLAMP = 127.0 / 16.0;
const uint MAT_GRASS = 0u, MAT_DIRT = 1u, MAT_STONE = 2u, MAT_SAND = 3u, MATERIAL_COUNT = 8u;
const int PERLIN = 512, CAVES = 1024;
// voxel_world.cpp's terrain constants.
const float OVERHANG = 4.0;
const float OVERHANG_FREQUENCY = 1.0 / 24.0;
const float OVERHANG_LIPSCHITZ = 1.0 + OVERHANG * OVERHANG_FREQUENCY * 2.2;
const float CAVE_FREQUENCY = 1.0 / 40.0;
const float CAVE_WIDTH = 0.085;
const float CAVE_DEPTH = 90.0;
const float SAND_BELOW = 2.0;
const float SEA_BASIN = 0.5;

int P(int base, int i) {
	return int(S.perm[base + i]);
}

// --- Noise (noise.cpp) ---

float grad3(int hash, float x, float y, float z) {
	int h = hash & 15;
	float u = h < 8 ? x : y;
	float v = h < 4 ? y : (h == 12 || h == 14 ? x : z);
	return ((h & 1) != 0 ? -u : u) + ((h & 2) != 0 ? -v : v);
}
float grad2(int hash, float x, float y) {
	int h = hash & 7;
	if (h == 0) return x + y;
	if (h == 1) return -x + y;
	if (h == 2) return x - y;
	if (h == 3) return -x - y;
	if (h == 4) return x;
	if (h == 5) return -x;
	if (h == 6) return y;
	return -y;
}
float fade(float t) {
	return t * t * t * (t * (t * 6.0 - 15.0) + 10.0);
}

float simplex(float x, float y, float z) {
	const float F3 = 1.0 / 3.0;
	const float G3 = 1.0 / 6.0;
	float s = (x + y + z) * F3;
	int i = int(floor(x + s)), j = int(floor(y + s)), k = int(floor(z + s));
	float t = float(i + j + k) * G3;
	float x0 = x - (float(i) - t), y0 = y - (float(j) - t), z0 = z - (float(k) - t);
	int i1, j1, k1, i2, j2, k2;
	if (x0 >= y0) {
		if (y0 >= z0) {
			i1 = 1; j1 = 0; k1 = 0; i2 = 1; j2 = 1; k2 = 0;
		} else if (x0 >= z0) {
			i1 = 1; j1 = 0; k1 = 0; i2 = 1; j2 = 0; k2 = 1;
		} else {
			i1 = 0; j1 = 0; k1 = 1; i2 = 1; j2 = 0; k2 = 1;
		}
	} else {
		if (y0 < z0) {
			i1 = 0; j1 = 0; k1 = 1; i2 = 0; j2 = 1; k2 = 1;
		} else if (x0 < z0) {
			i1 = 0; j1 = 1; k1 = 0; i2 = 0; j2 = 1; k2 = 1;
		} else {
			i1 = 0; j1 = 1; k1 = 0; i2 = 1; j2 = 1; k2 = 0;
		}
	}
	float x1 = x0 - float(i1) + G3, y1 = y0 - float(j1) + G3, z1 = z0 - float(k1) + G3;
	float x2 = x0 - float(i2) + 2.0 * G3, y2 = y0 - float(j2) + 2.0 * G3, z2 = z0 - float(k2) + 2.0 * G3;
	float x3 = x0 - 1.0 + 3.0 * G3, y3 = y0 - 1.0 + 3.0 * G3, z3 = z0 - 1.0 + 3.0 * G3;
	int ii = i & 255, jj = j & 255, kk = k & 255;
	float n = 0.0;
	float t0 = 0.6 - x0 * x0 - y0 * y0 - z0 * z0;
	if (t0 > 0.0) {
		t0 *= t0;
		n += t0 * t0 * grad3(P(0, ii + P(0, jj + P(0, kk))), x0, y0, z0);
	}
	float t1 = 0.6 - x1 * x1 - y1 * y1 - z1 * z1;
	if (t1 > 0.0) {
		t1 *= t1;
		n += t1 * t1 * grad3(P(0, ii + i1 + P(0, jj + j1 + P(0, kk + k1))), x1, y1, z1);
	}
	float t2 = 0.6 - x2 * x2 - y2 * y2 - z2 * z2;
	if (t2 > 0.0) {
		t2 *= t2;
		n += t2 * t2 * grad3(P(0, ii + i2 + P(0, jj + j2 + P(0, kk + k2))), x2, y2, z2);
	}
	float t3 = 0.6 - x3 * x3 - y3 * y3 - z3 * z3;
	if (t3 > 0.0) {
		t3 *= t3;
		n += t3 * t3 * grad3(P(0, ii + 1 + P(0, jj + 1 + P(0, kk + 1))), x3, y3, z3);
	}
	return 32.0 * n;
}
float simplex_fbm(float x, float y, float z, int octaves) {
	float sum = 0.0, amplitude = 1.0, total = 0.0;
	for (int o = 0; o < octaves; o++) {
		sum += amplitude * simplex(x, y, z);
		total += amplitude;
		amplitude *= 0.5;
		x = x * 2.0 + 17.3;
		y = y * 2.0 + 5.1;
		z = z * 2.0 + 11.7;
	}
	return total > 0.0 ? sum / total : 0.0;
}

int wrap_period(int v, int period) {
	int m = v % period;
	return m < 0 ? m + period : m;
}
int hash2(int base, int x, int y) {
	return P(base, (P(base, x & 255) + y) & 255);
}
int hash3(int base, int x, int y, int z) {
	return P(base, (P(base, (P(base, x & 255) + y) & 255) + z) & 255);
}
float perlin2_periodic(float px, float py, int period) {
	int xi = int(floor(px)), yi = int(floor(py));
	float x = px - float(xi), y = py - float(yi);
	int x0 = wrap_period(xi, period), x1 = wrap_period(xi + 1, period);
	int y0 = wrap_period(yi, period), y1 = wrap_period(yi + 1, period);
	float u = fade(x), v = fade(y);
	return mix(mix(grad2(hash2(PERLIN, x0, y0), x, y), grad2(hash2(PERLIN, x1, y0), x - 1.0, y), u),
				   mix(grad2(hash2(PERLIN, x0, y1), x, y - 1.0), grad2(hash2(PERLIN, x1, y1), x - 1.0, y - 1.0), u), v) *
			0.7071;
}
float perlin3_periodic(int base, float px, float py, float pz, int period) {
	int xi = int(floor(px)), yi = int(floor(py)), zi = int(floor(pz));
	float x = px - float(xi), y = py - float(yi), z = pz - float(zi);
	int x0 = wrap_period(xi, period), x1 = wrap_period(xi + 1, period);
	int y0 = yi & 255, y1 = (yi + 1) & 255;
	int z0 = wrap_period(zi, period), z1 = wrap_period(zi + 1, period);
	float u = fade(x), v = fade(y), w = fade(z);
	return mix(mix(mix(grad3(hash3(base, x0, y0, z0), x, y, z), grad3(hash3(base, x1, y0, z0), x - 1.0, y, z), u),
					   mix(grad3(hash3(base, x0, y1, z0), x, y - 1.0, z), grad3(hash3(base, x1, y1, z0), x - 1.0, y - 1.0, z), u), v),
			mix(mix(grad3(hash3(base, x0, y0, z1), x, y, z - 1.0), grad3(hash3(base, x1, y0, z1), x - 1.0, y, z - 1.0), u),
					mix(grad3(hash3(base, x0, y1, z1), x, y - 1.0, z - 1.0), grad3(hash3(base, x1, y1, z1), x - 1.0, y - 1.0, z - 1.0), u), v),
			w);
}
float perlin2_fbm_periodic(float px, float py, int octaves, int period) {
	float sum = 0.0, amplitude = 1.0, total = 0.0, f = 1.0;
	for (int o = 0; o < octaves; o++) {
		sum += amplitude * perlin2_periodic(px * f + 17.0 * float(o), py * f - 9.0 * float(o), min(period, 256));
		total += amplitude;
		amplitude *= 0.5;
		f *= 2.0;
		period *= 2;
	}
	return total > 0.0 ? sum / total : 0.0;
}

// --- Terrain ---

float smooth01(float a, float b, float x) {
	float t = clamp((x - a) / (b - a), 0.0, 1.0);
	return t * t * (3.0 - 2.0 * t);
}
// tiled_fbm(): which (0..3: continent, hills, mountains, ridge) with its offset.
float tiled_fbm(float x, float z, int which, float offset) {
	float k = S.fbm_k[which];
	return perlin2_fbm_periodic(x * k + offset, z * k + offset * 0.7, S.fbm_octaves[which], S.fbm_repeats[which]);
}
float terrain_base_height(float fx, float fz) {
	float H = S.d.y;
	float continent = tiled_fbm(fx, fz, 0, 0.0);
	float hills = tiled_fbm(fx, fz, 1, 101.0);
	float mountains = smooth01(-0.1, 0.35, tiled_fbm(fx, fz, 2, -63.0));
	float ridge = 1.0 - abs(tiled_fbm(fx, fz, 3, 5.0));
	float h = 6.0 + H * (0.6 * continent + 0.45 * hills + mountains * (1.8 * ridge * ridge - 0.3));
	if (S.b.w >= 2) {
		h -= H * SEA_BASIN * smooth01(-0.05, -0.35, continent);
	}
	return h;
}
float tiled_noise(int base, int which, float x, float y, float z, float wavelength, float y_scale) {
	return perlin3_periodic(base, x * S.noise_k[which], y / wavelength * y_scale, z * S.noise_k[which], S.noise_repeats[which]);
}
float terrain_at(int x, int y, int z, float h, float slope, float accuracy, int spacing, out uint material) {
	float fy = float(y);
	float vertical = h - fy;
	float ground = vertical / sqrt(1.0 + slope * slope);
	if (abs(ground) < accuracy + OVERHANG) {
		ground += OVERHANG * tiled_noise(PERLIN, 0, float(x), float(y), float(z), 1.0 / OVERHANG_FREQUENCY, 1.0);
	} else {
		ground += ground > 0.0 ? -OVERHANG : OVERHANG;
	}
	ground /= OVERHANG_LIPSCHITZ;
	bool in_cave_rock = false;
	if (S.b.z != 0 && spacing <= 4 && vertical > 3.0 && vertical < CAVE_DEPTH && ground > -accuracy) {
		const float f = CAVE_FREQUENCY;
		float per_unit = 1.0 / (2.2 * 1.5 * f);
		float narrowing = max(0.0, 8.0 - (vertical - 3.0)) + max(0.0, 8.0 - (CAVE_DEPTH - vertical));
		float a = tiled_noise(PERLIN, 1, float(x), float(y), float(z), 1.0 / f, 1.5);
		if ((abs(a) - CAVE_WIDTH) * per_unit + narrowing < min(ground, accuracy)) {
			float b = tiled_noise(CAVES, 1, float(x), float(y), float(z), 1.0 / f, 1.5);
			float cave = (sqrt(a * a + b * b) - CAVE_WIDTH) * per_unit + narrowing;
			if (cave < ground) {
				ground = cave;
				in_cave_rock = true;
			}
		}
	}
	float sp = float(spacing);
	bool low = h < S.d.z + SAND_BELOW;
	if (in_cave_rock) {
		material = MAT_STONE;
	} else if (ground < max(1.2, sp)) {
		material = low ? MAT_SAND : MAT_GRASS;
	} else if (ground < max(4.0, 2.0 * sp)) {
		material = low ? MAT_SAND : MAT_DIRT;
	} else {
		material = MAT_STONE;
	}
	return ground;
}
float terrain(int x, int y, int z, float accuracy, int spacing, vec2 column, out uint material) {
	float fy = float(y);
	float top = S.d.w;
	if (fy > top + accuracy) {
		material = MAT_GRASS;
		return -(fy - top);
	}
	float floor_y = S.e.x - CAVE_DEPTH;
	if (fy < floor_y - accuracy) {
		material = MAT_STONE;
		return floor_y - fy;
	}
	return terrain_at(x, y, z, column.x, column.y, accuracy, spacing, material);
}

// --- Islands ---

float fatten(float radius, int spacing) {
	return max(0.87 * float(spacing) - 0.5 * radius, 0.0);
}
// The cell's island (from the block's table): centre, radius, depth; false if none.
bool island(GenBlock g, ivec3 cell, out vec3 centre, out float radius, out float depth) {
	ivec3 at = cell - g.cell_lo.xyz;
	if (any(lessThan(at, ivec3(0))) || any(greaterThanEqual(at, g.cell_n.xyz))) {
		centre = vec3(0.0);
		radius = depth = 1.0;
		return false; // (never: the table covers the block's cells and those round them)
	}
	Cell c = cells[g.cell_lo.w + (at.z * g.cell_n.y + at.y) * g.cell_n.x + at.x];
	centre = c.centre.xyz;
	radius = c.centre.w;
	depth = c.depth.x;
	return c.depth.y > 0.5;
}
float islands(GenBlock g, int x, int y, int z, int octaves, float accuracy, int spacing, out uint material) {
	int C = S.b.x;
	float detail = S.c.x, margin = S.c.w;
	ivec3 cell = ivec3(floor(vec3(x, y, z) / float(C)));
	vec3 p = vec3(x, y, z);
	ivec3 side;
	vec3 face;
	// (A vector indexed by a variable isn't supported on every driver.)
	vec3 local = p - vec3(cell * C);
	side = ivec3(local.x < 0.5 * float(C) ? -1 : 1, local.y < 0.5 * float(C) ? -1 : 1, local.z < 0.5 * float(C) ? -1 : 1);
	face = vec3(side.x < 0 ? local.x : float(C) - local.x, side.y < 0 ? local.y : float(C) - local.y, side.z < 0 ? local.z : float(C) - local.z);
	float most_fattening = fatten(S.c.z, spacing);
	float far_ = max(min(0.5 * float(C) + margin - most_fattening, max(accuracy, margin)), 0.0);
	for (int k = 1; k < 8; k++) {
		ivec3 bits = ivec3(k & 1, (k >> 1) & 1, (k >> 2) & 1);
		vec3 centre;
		float radius, depth;
		if (!island(g, cell + bits * side, centre, radius, depth)) {
			continue;
		}
		vec3 gap = vec3(bits) * face;
		float reach_limit = far_ - margin + most_fattening;
		if (reach_limit <= 0.0 || dot(gap, gap) >= reach_limit * reach_limit) {
			continue;
		}
		vec3 q = p - centre;
		float r = sqrt(q.x * q.x + q.z * q.z);
		float slope = radius / depth;
		float cone = ((q.y + depth) * slope - r) / sqrt(1.0 + slope * slope);
		far_ = min(far_, max(-min(-q.y, cone) - detail - fatten(radius, spacing), 0.0));
	}
	float best = -far_;
	vec3 centre;
	float radius, depth;
	if (island(g, cell, centre, radius, depth)) {
		vec3 q = p - centre;
		float r = sqrt(q.x * q.x + q.z * q.z);
		float k = radius / depth;
		float cone = ((q.y + depth) * k - r) / sqrt(1.0 + k * k);
		float d = min(-q.y, cone);
		float reach = detail + accuracy;
		if (d > -reach && d < reach && octaves > 0 && detail > 0.0) {
			float underneath = clamp(0.5 - q.y / 16.0, 0.0, 1.0);
			float weight = 0.3 + 0.7 * underneath;
			float f = S.c.y;
			d += detail * weight * simplex_fbm(float(x) * f, float(y) * f, float(z) * f, octaves);
		} else {
			d += d > 0.0 ? -detail : detail;
		}
		best = max(best, d + fatten(radius, spacing));
		float sp = float(spacing);
		bool top = q.y > -(detail + 3.0 + sp);
		float skin = max(1.5, 0.9 * sp), soil = max(4.5, 1.8 * sp);
		material = !top ? MAT_STONE : (best < skin ? MAT_GRASS : (best < soil ? MAT_DIRT : MAT_STONE));
		return best;
	}
	material = MAT_STONE;
	return best;
}

// --- The generator (VoxelWorld::generate()) ---

float ground_within(GenBlock g, int x, int y, int z, int octaves, float accuracy, int spacing, vec2 column, out uint material) {
	if (S.a.x == 1) {
		return terrain(x, y, z, accuracy, spacing, column, material);
	}
	return islands(g, x, y, z, octaves, accuracy, spacing, material);
}
float ground(GenBlock g, int x, int y, int z, int octaves, float accuracy, int spacing, vec2 column, out uint material) {
	int y_min = S.a.z, y_max = S.a.w;
	if (y >= y_max) {
		float edge = ground_within(g, x, y_max - 1, z, octaves, accuracy, spacing, column, material);
		return min(edge, 0.5) - float(y - (y_max - 1));
	}
	if (y < y_min) {
		float edge = ground_within(g, x, y_min, z, octaves, accuracy, spacing, column, material);
		float beyond = float(y_min - y);
		return edge > 0.0 ? edge + beyond : edge - beyond;
	}
	return ground_within(g, x, y, z, octaves, accuracy, spacing, column, material);
}
float feature_value(Instance it, vec3 q, out uint material) {
	Shape shape = shapes[int(it.lo.w)];
	vec3 rel = q - it.origin.xyz;
	vec3 local = vec3(dot(it.row0.xyz, rel), dot(it.row1.xyz, rel), dot(it.row2.xyz, rel));
	vec3 gp = (local - shape.origin.xyz) / shape.origin.w;
	vec3 last = vec3(shape.size.xyz - 1);
	vec3 c = clamp(gp, vec3(0.0), last);
	int x0 = min(int(c.x), shape.size.x - 2), y0 = min(int(c.y), shape.size.y - 2), z0 = min(int(c.z), shape.size.z - 2);
	float tx = c.x - float(x0), ty = c.y - float(y0), tz = c.z - float(z0);
	int sx = shape.size.x, sxy = shape.size.x * shape.size.y;
	int d = shape.size.w + (z0 * shape.size.y + y0) * sx + x0;
	float v = mix(mix(mix(densities[d], densities[d + 1], tx), mix(densities[d + sx], densities[d + sx + 1], tx), ty),
			mix(mix(densities[d + sxy], densities[d + sxy + 1], tx), mix(densities[d + sxy + sx], densities[d + sxy + sx + 1], tx), ty), tz);
	ivec3 nearest = ivec3(floor(c + 0.5));
	material = materials[shape.size.w + (nearest.z * shape.size.y + nearest.y) * sx + nearest.x];
	float k = shape.origin.w * it.origin.w;
	float inside = v * k;
	float out_dist = length(gp - c) * k;
	if (out_dist <= 0.0) {
		return inside;
	}
	return inside > 0.0 ? -out_dist : -sqrt(out_dist * out_dist + inside * inside);
}
float generate(GenBlock g, int x, int y, int z, int octaves, float accuracy, int spacing, vec2 column, out uint material) {
	float d = ground(g, x, y, z, octaves, accuracy, spacing, column, material);
	if (g.misc.x == 0) {
		return d;
	}
	float acc = min(accuracy, DENSITY_CLAMP * float(spacing));
	if (d >= acc) {
		return d;
	}
	vec3 pnt = vec3(x, y, z);
	float best = d;
	for (int i = 0; i < g.misc.x; i++) {
		Instance it = instances[lists[g.cell_n.w + i]];
		vec3 q = pnt - it.shift.xyz;
		if (any(lessThan(q, it.lo.xyz - acc)) || any(greaterThan(q, it.hi.xyz + acc))) {
			continue;
		}
		uint m;
		float v = feature_value(it, q, m);
		if (v > best) {
			best = v;
			material = m;
		}
	}
	return best;
}
// render_bytes(): G and B of a material.
uvec2 render_bytes(uint m) {
	if ((m & 0x8000u) != 0u) {
		return uvec2(0x80u | ((m >> 8) & 0x7Fu), m & 0xFFu);
	}
	return uvec2(m < MATERIAL_COUNT && m < 128u ? m : MAT_STONE, 0u);
}

void main() {
	int i = int((gl_WorkGroupID.y * gl_NumWorkGroups.x + gl_WorkGroupID.x) * 128u + gl_LocalInvocationID.x);
	if (i >= p.a.y) {
		return;
	}
	if (PASS == 0) { // GEN_COLUMNS: a block column's 16 x 16 columns
		GenBlock g = blocks[owners[i / 256]];
		int level = g.storage.w, s = 1 << level;
		int ws = S.a.y;
		int x = (((g.world.x + (i % 16)) * s) % ws + ws) % ws;
		int z = (((g.world.z + ((i / 16) % 16)) * s) % ws + ws) % ws;
		float fx = float(x), fz = float(z);
		float h = terrain_base_height(fx, fz);
		float gx = (terrain_base_height(fx + 1.0, fz) - terrain_base_height(fx - 1.0, fz)) * 0.5;
		float gz = (terrain_base_height(fx, fz + 1.0) - terrain_base_height(fx, fz - 1.0)) * 0.5;
		columns[g.misc.y + i % 256] = vec2(h, sqrt(gx * gx + gz * gz));
		return;
	}
	// GEN_TEXELS: a thread a column of a block, its 16 texels bottom up.
	GenBlock g = blocks[i / 256];
	int column = i % 256;
	int level = g.storage.w, s = 1 << level;
	int ws = S.a.y;
	ivec2 lxz = ivec2(column % 16, column / 16);
	int x = (((g.world.x + lxz.x) * s) % ws + ws) % ws, z = (((g.world.z + lxz.y) * s) % ws + ws) % ws;
	vec2 col = S.a.x == 1 ? columns[g.misc.y + lxz.y * 16 + lxz.x] : vec2(0.0);
	for (int ly = 0; ly < 16; ly++) {
		ivec3 storage = g.storage.xyz + ivec3(lxz.x, ly, lxz.y);
		if (g.world.w != 0) {
			// (Each level's own texture: a constant index each.)
			vec4 old = level == 0 ? texelFetch(level_textures[0], storage, 0) : (level == 1 ? texelFetch(level_textures[1], storage, 0) : (level == 2 ? texelFetch(level_textures[2], storage, 0) : (level == 3 ? texelFetch(level_textures[3], storage, 0) : texelFetch(level_textures[4], storage, 0))));
			if (int(round(old.a * 255.0)) != 2) {
				continue; // sent: not the generator's
			}
		}
		uint material = MAT_STONE;
		float d = generate(g, x, (g.world.y + ly) * s, z, S.b.y, DENSITY_CLAMP * float(s), s, col, material);
		int q = int(clamp(roundEven(d * 16.0 / float(s)), -127.0, 127.0));
		uvec2 bytes = render_bytes(material);
		vec4 texel = vec4(float(q + 128), float(bytes.x), float(bytes.y), 0.0) / 255.0;
		if (level == 0) {
			imageStore(level_images[0], storage, texel);
		} else if (level == 1) {
			imageStore(level_images[1], storage, texel);
		} else if (level == 2) {
			imageStore(level_images[2], storage, texel);
		} else if (level == 3) {
			imageStore(level_images[3], storage, texel);
		} else {
			imageStore(level_images[4], storage, texel);
		}
	}
}
)";

constexpr int GEN_LEVELS = 5; // texture array bindings (unused ones bound to level 0)

} // namespace

bool ClipGpu::init_generator() {
	if (gen_pipelines[0].is_valid()) {
		return true;
	}
	for (int pass = 0; pass < GEN_COUNT; pass++) {
		Ref<RDShaderSource> source;
		source.instantiate();
		source->set_stage_source(RenderingDevice::SHADER_STAGE_COMPUTE, vformat("#version 450\n#define PASS %d\n", pass) + GEN_SHADER);
		const Ref<RDShaderSPIRV> spirv = rd->shader_compile_spirv_from_source(source);
		const String error = spirv.is_valid() ? spirv->get_stage_compile_error(RenderingDevice::SHADER_STAGE_COMPUTE) : String("no SPIR-V");
		if (!error.is_empty()) {
			release_generator();
			ERR_FAIL_V_MSG(false, "ClipGpu generator: " + error);
		}
		gen_shaders[pass] = rd->shader_create_from_spirv(spirv);
		gen_pipelines[pass] = rd->compute_pipeline_create(gen_shaders[pass]);
	}
	return true;
}

void ClipGpu::release_generator() {
	if (rd == nullptr) {
		return;
	}
	if (gen_set.is_valid() && rd->uniform_set_is_valid(gen_set)) {
		rd->free_rid(gen_set);
	}
	gen_set = RID();
	for (RID *rid : { &gen_settings_buffer, &gen_block_buffer, &gen_cell_buffer, &gen_column_buffer, &gen_instance_buffer, &gen_list_buffer, &gen_shape_buffer,
				 &gen_density_buffer, &gen_material_buffer, &gen_owner_buffer }) {
		if (rid->is_valid()) {
			rd->free_rid(*rid);
			*rid = RID();
		}
	}
	for (int pass = GEN_COUNT - 1; pass >= 0; pass--) {
		for (RID *rid : { &gen_pipelines[pass], &gen_shaders[pass] }) {
			if (rid->is_valid()) {
				rd->free_rid(*rid);
				*rid = RID();
			}
		}
	}
	gen_owner_capacity = 0;
	gen_block_capacity = gen_cell_capacity = gen_column_capacity = gen_instance_capacity = gen_list_capacity = gen_shape_capacity = gen_density_capacity = gen_material_capacity = 0;
	gen_blocks.clear();
	generator = nullptr;
	generator_version = ~0u;
	gen_set_stale = true;
}

bool ClipGpu::set_generator(const VoxelWorld *p_world) {
	if (rd == nullptr) {
		generator = nullptr;
		return false;
	}
	if (p_world != nullptr && !init_generator()) {
		generator = nullptr;
		return false;
	}
	generator = p_world;
	generator_version = ~0u;
	return true;
}

namespace {
template <typename T>
PackedByteArray bytes_of(const std::vector<T> &p_items) {
	PackedByteArray bytes;
	bytes.resize(std::max<int64_t>((int64_t)(p_items.size() * sizeof(T)), 16));
	if (!p_items.empty()) {
		memcpy(bytes.ptrw(), p_items.data(), p_items.size() * sizeof(T));
	}
	return bytes;
}
} // namespace

bool ClipGpu::prepare_generation() {
	if (gen_blocks.empty() || generator == nullptr) {
		gen_blocks.clear();
		return false;
	}
	const VoxelWorld &world = *generator;
	const IslandSettings &st = world.settings;
	const bool terrain = st.world_type == WORLD_TERRAIN;
	// The settings and noise tables, and the feature shapes, again whenever
	// the world's change.
	if (generator_version != world.settings_version || !gen_settings_buffer.is_valid()) {
		generator_version = world.settings_version;
		GpuSettings gs;
		memset(&gs, 0, sizeof(gs));
		gs.a[0] = st.world_type;
		gs.a[1] = st.world_size;
		gs.a[2] = world.y_min();
		gs.a[3] = world.y_max();
		gs.b[0] = st.cell_size;
		gs.b[1] = world.octaves_for_scale(1);
		gs.b[2] = st.caves ? 1 : 0;
		gs.b[3] = st.terrain_version;
		gs.c[0] = st.detail;
		gs.c[1] = st.detail_frequency;
		gs.c[2] = st.min_radius;
		gs.c[3] = world.margin;
		gs.d[0] = st.terrain_scale;
		gs.d[1] = st.terrain_height;
		gs.d[2] = st.sea_level;
		gs.d[3] = world.terrain_top();
		gs.e[0] = world.terrain_bottom();
		gs.e[1] = (float)st.terrain_version;
		// tiled_fbm()'s calls (terrain_base_height()) and tiled_noise()'s.
		const float S = st.terrain_scale;
		const float wavelengths[4] = { S * 4.0f, S, S * 2.0f, S * 0.75f };
		const int octaves[4] = { 3, 5, 2, 4 };
		for (int k = 0; k < 4; k++) {
			const int repeats = std::clamp((int)std::lround(st.world_size / wavelengths[k]), 1, 256);
			int o = octaves[k];
			while (o > 1 && repeats << (o - 1) > 256) {
				o--;
			}
			gs.fbm_repeats[k] = repeats;
			gs.fbm_octaves[k] = o;
			gs.fbm_k[k] = (float)repeats / (float)st.world_size;
		}
		const float noise_wavelengths[2] = { 24.0f, 40.0f }; // 1 / OVERHANG_FREQUENCY, 1 / CAVE_FREQUENCY
		for (int k = 0; k < 2; k++) {
			const int repeats = std::clamp((int)std::lround(st.world_size / noise_wavelengths[k]), 1, 256);
			gs.noise_repeats[k] = repeats;
			gs.noise_k[k] = (float)repeats / (float)st.world_size;
		}
		std::vector<uint8_t> settings_bytes(sizeof(gs) + 1536 * 4);
		memcpy(settings_bytes.data(), &gs, sizeof(gs));
		uint32_t *perm = (uint32_t *)(settings_bytes.data() + sizeof(gs));
		for (int i = 0; i < 512; i++) {
			perm[i] = world.noise.get_perm()[i];
			perm[512 + i] = world.perlin.get_perm()[i];
			perm[1024 + i] = world.perlin_caves.get_perm()[i];
		}
		if (gen_settings_buffer.is_valid()) {
			rd->free_rid(gen_settings_buffer);
		}
		PackedByteArray b;
		b.resize((int64_t)settings_bytes.size());
		memcpy(b.ptrw(), settings_bytes.data(), settings_bytes.size());
		gen_settings_buffer = rd->storage_buffer_create((uint32_t)b.size(), b);
		// The feature shapes.
		std::vector<GpuShape> shapes;
		std::vector<float> densities;
		std::vector<uint32_t> materials;
		for (const FeatureShape &shape : world.feature_shapes) {
			GpuShape g;
			memset(&g, 0, sizeof(g));
			g.size[0] = shape.size.x;
			g.size[1] = shape.size.y;
			g.size[2] = shape.size.z;
			g.size[3] = (int32_t)densities.size();
			g.origin[0] = shape.origin.x;
			g.origin[1] = shape.origin.y;
			g.origin[2] = shape.origin.z;
			g.origin[3] = shape.voxel_size;
			shapes.push_back(g);
			densities.insert(densities.end(), shape.density.begin(), shape.density.end());
			for (MaterialId m : shape.materials) {
				materials.push_back(m);
			}
		}
		for (RID *rid : { &gen_shape_buffer, &gen_density_buffer, &gen_material_buffer }) {
			if (rid->is_valid()) {
				rd->free_rid(*rid);
			}
		}
		const PackedByteArray sb = bytes_of(shapes), db = bytes_of(densities), mb = bytes_of(materials);
		gen_shape_buffer = rd->storage_buffer_create((uint32_t)sb.size(), sb);
		gen_density_buffer = rd->storage_buffer_create((uint32_t)db.size(), db);
		gen_material_buffer = rd->storage_buffer_create((uint32_t)mb.size(), mb);
		gen_set_stale = true;
	}
	// Per block: its islands (cells round it), its features, its columns.
	std::vector<GpuGenBlock> blocks(gen_blocks.size());
	std::vector<GpuCell> cells;
	std::vector<GpuInstance> instances;
	std::vector<int32_t> lists;
	const int C = st.cell_size, ws = st.world_size;
	std::vector<std::pair<const VoxelWorld::FeatureInstance *, Vector3>> found;
	// Terrain columns: one set per block column (blocks stacked in y share it).
	std::unordered_map<Vector3i, int32_t, Vector3iHash> column_slots;
	std::vector<int32_t> column_owners; // per column set: a block whose x and z it has

	auto wrap = [ws](int v) { return ((v % ws) + ws) % ws; };
	for (size_t k = 0; k < gen_blocks.size(); k++) {
		const GenBlock &gb = gen_blocks[k];
		const int s = 1 << gb.level;
		GpuGenBlock &g = blocks[k];
		memset(&g, 0, sizeof(g));
		g.storage[0] = gb.block.x * BLOCK;
		g.storage[1] = gb.block.y * BLOCK;
		g.storage[2] = gb.block.z * BLOCK;
		g.storage[3] = gb.level;
		g.world[0] = gb.world.x;
		g.world[1] = gb.world.y;
		g.world[2] = gb.world.z;
		g.world[3] = gb.mixed ? 1 : 0;
		if (terrain) {
			auto [it, made] = column_slots.try_emplace(Vector3i(gb.world.x, gb.level, gb.world.z), (int32_t)column_owners.size());
			if (made) {
				column_owners.push_back((int32_t)k);
			}
			g.misc[1] = it->second * 256;
		}
		// Its voxels, x and z wrapped as generate() has them (a block never
		// straddles the wrap: world sizes are multiples of its extent).
		const Vector3i lo(wrap(gb.world.x * s), gb.world.y * s, wrap(gb.world.z * s));
		const Vector3i hi = lo + Vector3i(BLOCK * s - 1, BLOCK * s - 1, BLOCK * s - 1);
		if (!terrain) {
			Vector3i c0, c1;
			// (Past the y limits the generator looks at the limit: clamped.)
			Vector3i clo = lo, chi = hi;
			clo.y = std::clamp(clo.y, world.y_min(), world.y_max() - 1);
			chi.y = std::clamp(chi.y, world.y_min(), world.y_max() - 1);
			for (int a = 0; a < 3; a++) {
				c0[a] = (int)std::floor((double)clo[a] / C) - 1;
				c1[a] = (int)std::floor((double)chi[a] / C) + 1;
			}
			const Vector3i cn = c1 - c0 + Vector3i(1, 1, 1);
			g.cell_lo[0] = c0.x;
			g.cell_lo[1] = c0.y;
			g.cell_lo[2] = c0.z;
			g.cell_lo[3] = (int32_t)cells.size();
			g.cell_n[0] = cn.x;
			g.cell_n[1] = cn.y;
			g.cell_n[2] = cn.z;
			for (int z = c0.z; z <= c1.z; z++) {
				for (int y = c0.y; y <= c1.y; y++) {
					for (int x = c0.x; x <= c1.x; x++) {
						VoxelWorld::Island island;
						GpuCell cell;
						memset(&cell, 0, sizeof(cell));
						if (world.island_in_cell(Vector3i(x, y, z), island)) {
							cell.centre[0] = island.centre.x;
							cell.centre[1] = island.centre.y;
							cell.centre[2] = island.centre.z;
							cell.centre[3] = island.radius;
							cell.depth[0] = island.depth;
							cell.depth[1] = 1.0f;
						}
						cells.push_back(cell);
					}
				}
			}
		}
		// Features (spacings they show at), within what's stored of them.
		g.cell_n[3] = (int32_t)lists.size();
		if (world.has_features() && s <= VoxelWorld::FEATURE_MAX_SPACING) {
			const float accuracy = DENSITY_CLAMP * s;
			const Vector3 flo = Vector3(lo) - Vector3(1, 1, 1) * accuracy, fhi = Vector3(hi) + Vector3(1, 1, 1) * accuracy;
			found.clear();
			world.features_in(flo, fhi, found);
			for (const auto &[instance, p_shift] : found) {
				const VoxelWorld::FeatureInstance &p_instance = *instance;
				GpuInstance it;
				memset(&it, 0, sizeof(it));
				it.shift[0] = p_shift.x;
				it.shift[1] = p_shift.y;
				it.shift[2] = p_shift.z;
				it.origin[0] = p_instance.origin.x;
				it.origin[1] = p_instance.origin.y;
				it.origin[2] = p_instance.origin.z;
				it.origin[3] = p_instance.scale;
				for (int r = 0; r < 3; r++) {
					it.rows[r][0] = p_instance.to_local.rows[r].x;
					it.rows[r][1] = p_instance.to_local.rows[r].y;
					it.rows[r][2] = p_instance.to_local.rows[r].z;
				}
				it.lo[0] = p_instance.lo.x;
				it.lo[1] = p_instance.lo.y;
				it.lo[2] = p_instance.lo.z;
				it.lo[3] = (float)p_instance.shape;
				it.hi[0] = p_instance.hi.x;
				it.hi[1] = p_instance.hi.y;
				it.hi[2] = p_instance.hi.z;
				lists.push_back((int32_t)instances.size());
				instances.push_back(it);
			}
		}
		g.misc[0] = (int32_t)lists.size() - g.cell_n[3];
	}
	auto upload = [&](RID &r_buffer, int &r_capacity, const PackedByteArray &p_bytes) {
		grow(r_buffer, r_capacity, p_bytes.size());
		rd->buffer_update(r_buffer, 0, (uint32_t)p_bytes.size(), p_bytes);
	};
	upload(gen_block_buffer, gen_block_capacity, bytes_of(blocks));
	gen_column_owners = column_owners;
	if (!column_owners.empty()) {
		// (Owners after the blocks, for the column pass.)
		upload(gen_owner_buffer, gen_owner_capacity, bytes_of(column_owners));
	}
	upload(gen_cell_buffer, gen_cell_capacity, bytes_of(cells));
	upload(gen_instance_buffer, gen_instance_capacity, bytes_of(instances));
	upload(gen_list_buffer, gen_list_capacity, bytes_of(lists));
	grow(gen_column_buffer, gen_column_capacity, std::max<int64_t>((int64_t)column_owners.size(), 1) * 256 * 8);
	grow(gen_owner_buffer, gen_owner_capacity, 16);
	if (sets_stale || gen_set_stale || !gen_set.is_valid() || !rd->uniform_set_is_valid(gen_set)) {
		if (gen_set.is_valid() && rd->uniform_set_is_valid(gen_set)) {
			rd->free_rid(gen_set);
		}
		TypedArray<RDUniform> uniforms;
		Ref<RDUniform> images, samplers;
		images.instantiate();
		images->set_uniform_type(RenderingDevice::UNIFORM_TYPE_IMAGE);
		images->set_binding(0);
		samplers.instantiate();
		samplers->set_uniform_type(RenderingDevice::UNIFORM_TYPE_SAMPLER_WITH_TEXTURE);
		samplers->set_binding(1);
		for (int l = 0; l < GEN_LEVELS; l++) {
			const RID texture = texture_rids[l < (int)texture_rids.size() ? l : 0];
			images->add_id(texture);
			samplers->add_id(sampler);
			samplers->add_id(texture);
		}
		uniforms.push_back(images);
		uniforms.push_back(samplers);
		const RID buffers[] = { gen_settings_buffer, gen_block_buffer, gen_cell_buffer, gen_column_buffer, gen_instance_buffer, gen_list_buffer, gen_shape_buffer,
			gen_density_buffer, gen_material_buffer, gen_owner_buffer };
		for (int b = 0; b < 10; b++) {
			Ref<RDUniform> u;
			u.instantiate();
			u->set_uniform_type(RenderingDevice::UNIFORM_TYPE_STORAGE_BUFFER);
			u->set_binding(2 + b);
			u->add_id(buffers[b]);
			uniforms.push_back(u);
		}
		gen_set = rd->uniform_set_create(uniforms, gen_shaders[GEN_TEXELS], 0);
		gen_set_stale = false;
	}
	return true;
}

void ClipGpu::run_generation(int64_t p_list) {
	if (gen_blocks.empty()) {
		return;
	}
	auto run = [&](int p_pass, int64_t p_threads) {
		PackedByteArray bytes;
		bytes.resize(16);
		int32_t *out = (int32_t *)bytes.ptrw();
		out[0] = p_pass;
		out[1] = (int32_t)p_threads;
		out[2] = out[3] = 0;
		rd->compute_list_bind_compute_pipeline(p_list, gen_pipelines[p_pass]);
		rd->compute_list_bind_uniform_set(p_list, gen_set, 0);
		rd->compute_list_set_push_constant(p_list, bytes, (uint32_t)bytes.size());
		const int64_t groups = (p_threads + 127) / 128;
		const int64_t x = std::min<int64_t>(groups, 1024);
		rd->compute_list_dispatch(p_list, (uint32_t)x, (uint32_t)((groups + x - 1) / x), 1);
		rd->compute_list_add_barrier(p_list);
	};
	if (generator->settings.world_type == WORLD_TERRAIN) {
		run(GEN_COLUMNS, (int64_t)gen_column_owners.size() * 256);
	}
	run(GEN_TEXELS, (int64_t)gen_blocks.size() * BLOCK * BLOCK);
	gen_blocks.clear();
}
