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
	float e[4]; // terrain bottom, terrain version, overhang, overhang lipschitz
	int32_t m[4]; // surface, soil, rock, shore materials
	int32_t m2[4]; // cliff, band materials, cloud layers, -
	float f[4]; // continent, hills, mountain amounts, mountain dip
	float g[4]; // soil depth, shore height, cliff slope (< 0: none), band height
	float h[4]; // sea depth, cave width, cave depth, terrace height
	float t[4]; // terrace sharpness, warp amount, tunnels' distance per unit, cloud thickness
	float k[4]; // cloud altitude, amplitude, threshold, flatness
	float l[4]; // cloud puffiness, layer gap, cave entrances (0: none), top
	float q[4]; // cloud bottom, cavern threshold, cavern change per voxel, cavern y scale
	float su[4]; // supports: amount, radius, square's side, flare
	float sw[4]; // supports' floor, the ground's offset, structure_follow, -
	int32_t sn[4]; // supports' squares across, the clouds' block (-1: the ground's), the seed, ores on
	float dp[4]; // depth: fill, stretch, melt, the caverns' change per voxel with them
	float fl[4]; // floor: middle height, bumps, lipschitz, the depth blocks' bottom
	int32_t dn[4]; // depth blocks on, middle block, deep block, the floor's block (-1: no floor)
	float sc[4]; // structures' squares' sides: monolith, maze, pit, room
	float sf[4]; // how far other squares' are at least (structure_far())
	int32_t so[4]; // on: monoliths, maze, pits; their block (-1: the rock)
	float rl[4]; // rooms: the top level's floor, the gap between levels, their height, walls
	int32_t rm[4]; // rooms: levels (0: none), floor, wall, ceiling blocks (floor -1: the ground's)
	int32_t oc[4]; // ores (coal, iron, gold): chance a cell (of 256), -
	int32_t ocl[4]; // their cells' sides, -
	float os[4]; // their lumps' radii, -
	// tiled_fbm(): continent, hills, mountains, ridge, warp, clouds, -, -
	int32_t fbm_repeats[8];
	int32_t fbm_octaves[8];
	float fbm_k[8];
	// tiled_noise(): overhang, tunnels, caverns, caverns (finer), cloud puffs, cave entrances, floor bumps, depth jitter
	int32_t noise_repeats[8];
	float noise_k[8];
	float noise_wavelength[8];
};
struct GpuBiomeLayout {
	int32_t la[4]; // count, mode, squares across, salt
	float lb[4]; // square's side, blend, lipschitz, warp
	float lc[4]; // gradient, far out, structures' reach, the biomes with structures (bits)
	float cum[12];
	float heat[12];
	float wet[12];
};
struct GpuGenBlock {
	int32_t storage[4]; // first texel in storage; w: level
	int32_t world[4]; // first world texel; w: mixed
	int32_t cell_lo[4]; // first cell of its island table; w: where the table starts
	int32_t cell_n[4]; // cells a side; w: its first feature (in the lists)
	int32_t misc[4]; // x: features, y: its columns (in the column buffer)
	int32_t st[4][4]; // structure tables (monolith, maze, pit, room squares round it): first square x, z, squares across x, where it starts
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
#ifdef READ_IMAGE
layout(set = 0, binding = 0, rgba8) uniform restrict image3D level_images[5];
#define LEVEL_FETCH(l, c) imageLoad(level_images[l], c)
#else
layout(set = 0, binding = 0, rgba8) uniform restrict writeonly image3D level_images[5];
layout(set = 0, binding = 1) uniform sampler3D level_textures[5];
#define LEVEL_FETCH(l, c) texelFetch(level_textures[l], c, 0)
#endif
// A biome's settings (the world's own: biome 0). S is the one being
// generated (gb), so every function below reads its biome's.
struct Biome {
	ivec4 a, b;
	vec4 c, d, e;
	ivec4 m, m2;
	vec4 f, g, h, t, k, l, q;
	vec4 su, sw;
	ivec4 sn;
	vec4 dp, fl;
	ivec4 dn;
	vec4 sc, sf;
	ivec4 so;
	vec4 rl;
	ivec4 rm;
	ivec4 oc, ocl;
	vec4 os;
	int fbm_repeats[8];
	int fbm_octaves[8];
	float fbm_k[8];
	int noise_repeats[8];
	float noise_k[8];
	float noise_wavelength[8];
};
layout(set = 0, binding = 2, std430) restrict readonly buffer Settings {
	ivec4 la; // biomes: count (1: none), mode, squares across, salt
	vec4 lb; // square's side, blend, lipschitz, warp
	vec4 lc; // gradient, far out, structures' reach, the biomes with structures (bits, as a float)
	float cum[12]; // how common, summed
	float heat[12];
	float wet[12];
	uint perm[1536]; // simplex, Perlin, Perlin caves: 512 each
	Biome bs[];
} SS;
int gb = 0; // the biome being generated
#define S SS.bs[gb]
struct GenBlock {
	ivec4 storage, world, cell_lo, cell_n, misc;
	ivec4 st0, st1, st2, st3;
};
layout(set = 0, binding = 3, std430) restrict readonly buffer Blocks { GenBlock blocks[]; };
struct Cell {
	vec4 centre, depth;
};
layout(set = 0, binding = 4, std430) restrict readonly buffer Cells { Cell cells[]; };
layout(set = 0, binding = 5, std430) restrict buffer Columns { vec4 columns[]; }; // VoxelWorld::TerrainColumn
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
const uint MAT_GRASS = 0u, MAT_DIRT = 1u, MAT_STONE = 2u, MAT_SAND = 3u, MAT_COAL = 20u, MATERIAL_COUNT = 24u;
const int PERLIN = 512, CAVES = 1024;
// voxel_world.cpp's terrain constants.
// (The rest are per world: the settings.)

int P(int base, int i) {
	return int(SS.perm[base + i]);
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

// v modulo period, 0 .. period - 1. Only ever `%` of non-negative numbers:
// a negative one gives the wrong answer on some GPUs (computed as unsigned:
// NVIDIA, Vulkan and D3D12 alike), which moved the ground wherever a noise
// lattice coordinate went negative (the continents' finer octaves).
int wrap_period(int v, int period) {
	return v >= 0 ? v % period : period - 1 - (-1 - v) % period;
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
// IslandSettings::rock_at(): rock, or in bands of rock and the band material.
uint rock_at(float y) {
	return uint(S.g.w > 0.0 && (int(floor(y / S.g.w)) & 1) != 0 ? S.m2.y : S.m.z);
}
// tiled_fbm(): which (0..5: continent, hills, mountains, ridge, warp, clouds) with its offset.
float tiled_fbm(float x, float z, int which, float offset) {
	float k = S.fbm_k[which];
	return perlin2_fbm_periodic(x * k + offset, z * k + offset * 0.7, S.fbm_octaves[which], S.fbm_repeats[which]);
}
// VoxelWorld::terrace().
float terrace(float h) {
	float T = S.h.w;
	if (T <= 0.0) {
		return h;
	}
	float u = h / T;
	float i = floor(u);
	float sharp = S.t.x;
	float r = clamp((u - i - sharp) / (1.0 - sharp), 0.0, 1.0);
	r = r * r * (3.0 - 2.0 * r);
	return (i + r) * T;
}
// VoxelWorld::terrace_steepest(), terrace_safety().
float terrace_steepest(vec4 column, float down, float up) {
	float T = S.h.w;
	float sharp = S.t.x;
	float u0 = (column.z - down) / T, u1 = (column.z + up) / T;
	float peak = 1.5 / (1.0 - sharp);
	float p = floor(u0) + sharp + 0.5 * (1.0 - sharp);
	float most;
	if (u1 - u0 >= 1.0 || (p >= u0 && p <= u1) || (p + 1.0 >= u0 && p + 1.0 <= u1)) {
		most = peak;
	} else {
		float t0 = clamp((u0 - floor(u0) - sharp) / (1.0 - sharp), 0.0, 1.0);
		float t1 = clamp((u1 - floor(u1) - sharp) / (1.0 - sharp), 0.0, 1.0);
		most = max(6.0 * t0 * (1.0 - t0), 6.0 * t1 * (1.0 - t1)) / (1.0 - sharp);
	}
	return max(column.y, column.w * most);
}
float terrace_safety(vec4 column, float base, float reach) {
	float e = abs(base);
	if (e <= 0.0) {
		return 1.0;
	}
	bool air = base < 0.0;
	float T = S.h.w, sharp = S.t.x;
	float w = reach * column.w + 1.0;
	float steepest = terrace_steepest(column, air ? 0.0 : w, air ? w : 0.0);
	float bound = e * sqrt(1.0 + column.y * column.y) / sqrt(1.0 + steepest * steepest);
	float u = column.z / T, i = floor(u), f = u - i;
	if (f < sharp) {
		float gap = (air ? i + sharp - u : f) * T;
		bound = max(bound, gap / (column.w * 1.25 + 0.05));
	}
	return min(1.0, bound / e);
}
// VoxelWorld::terrain_raw_height() (terrain_base_height(): terraced).
float terrain_raw_height(float fx, float fz) {
	float H = S.d.y;
	if (S.t.y > 0.0) {
		float wx = tiled_fbm(fx, fz, 4, 211.0) * S.t.y;
		float wz = tiled_fbm(fx, fz, 4, -157.0) * S.t.y;
		fx += wx;
		fz += wz;
	}
	float continent = tiled_fbm(fx, fz, 0, 0.0);
	float hills = tiled_fbm(fx, fz, 1, 101.0);
	float mountains = smooth01(-0.1, 0.35, tiled_fbm(fx, fz, 2, -63.0));
	float ridge = 1.0 - abs(tiled_fbm(fx, fz, 3, 5.0));
	float h = 6.0 + S.sw.y + H * (S.f.x * continent + S.f.y * hills + mountains * (S.f.z * ridge * ridge - S.f.w));
	if (S.b.w >= 2) {
		h -= H * S.h.x * smooth01(-0.05, -0.35, continent);
	}
	return h;
}
// tiled_noise(): which (0..7: overhang, tunnels, caverns, finer caverns, puffs, cave entrances, floor bumps, depth jitter).
float tiled_noise(int base, int which, float x, float y, float z, float y_scale) {
	return perlin3_periodic(base, x * S.noise_k[which], y / S.noise_wavelength[which] * y_scale, z * S.noise_k[which], S.noise_repeats[which]);
}
// VoxelWorld::detail_kept().
float detail_kept(float wavelength, int spacing) {
	if (spacing <= 1) {
		return 1.0;
	}
	float t = clamp((float(spacing) / wavelength - 0.2) / 0.3, 0.0, 1.0);
	return 1.0 - t * t * (3.0 - 2.0 * t);
}
float terrain_at(int x, int y, int z, vec4 column, float accuracy, int spacing, out uint material) {
	float h = column.x, slope = column.y;
	float fy = float(y);
	float vertical = h - fy;
	float ground = vertical / sqrt(1.0 + slope * slope);
	float overhang_amount = S.e.z * detail_kept(S.noise_wavelength[0], spacing);
	float overhang = overhang_amount;
	if (S.h.w > 0.0) {
		overhang *= sqrt(1.0 + column.w * column.w) / sqrt(1.0 + slope * slope);
	}
	float divisor = max(1.0, (1.0 + overhang_amount * 2.2 / S.noise_wavelength[0]) / 1.5); // (VoxelWorld::overhang_divisor())
	float safety = S.h.w > 0.0 ? terrace_safety(column, vertical / sqrt(1.0 + slope * slope), min(accuracy, abs(vertical) + 1.0)) : 1.0;
	// (The noise wherever it can matter, the tunnels' sealing too: as
	// generate_terrain_at().)
	float per_unit = S.t.z;
	float radius = S.h.y * per_unit;
	float needed = S.b.z != 0 && ground > 0.0 ? max(accuracy, radius + max(12.0, max(6.0, 1.5 * float(spacing)))) : accuracy; // (cave_open_reach())
	if ((abs(ground) - overhang) * safety < needed * divisor) {
		ground += overhang * tiled_noise(PERLIN, 0, float(x), float(y), float(z), 1.0);
	} else {
		ground += ground > 0.0 ? -overhang : overhang;
	}
	ground /= divisor;
	float surface = ground;
	ground *= safety;
	bool in_cave_rock = false;
	float cave_depth = S.h.z;
	bool coarse_caves = spacing > 4 && float(spacing) <= radius; // (as generate_terrain_at())
	if (S.b.z != 0 && (spacing <= 4 || coarse_caves) && ground > -accuracy) {
		// (IslandSettings::cave_narrowing(): closing up smoothly near the
		// surface and the bottom of their band, except where they open.)
		float shell = max(6.0, 1.5 * float(spacing)); // (cave_shell())
		float open = 0.0;
		if (S.l.z > 0.0 && (coarse_caves || ground < radius + max(12.0, shell))) { // (cave_open_reach())
			float n = tiled_noise(CAVES, 5, float(x), 0.37 * S.noise_wavelength[5], float(z), 1.0);
			float t = clamp((n - (0.55 - 1.1 * S.l.z)) / 0.25, 0.0, 1.0); // (cave_open())
			open = t * t * (3.0 - 2.0 * t);
		}
		float seal = max(0.0, radius + shell - ground);
		float widen = 0.5 * max(0.0, 12.0 - max(ground, 0.0));
		float narrowing = seal + (-widen - seal) * open + max(0.0, vertical - (cave_depth - radius));
		float least = min(ground, accuracy);
		bool here = spacing <= 4 || float(spacing) <= radius; // (caves_at())
		float a = here && narrowing - radius < least ? tiled_noise(PERLIN, 1, float(x), float(y), float(z), 1.5) : 1.0;
		if ((abs(a) - S.h.y) * per_unit + narrowing < least) {
			float b = tiled_noise(CAVES, 1, float(x), float(y), float(z), 1.5);
			float cave = (sqrt(a * a + b * b) - S.h.y) * per_unit + narrowing;
			if (cave < ground) {
				ground = cave;
				in_cave_rock = true;
			}
		}
	}
	float sp = float(spacing);
	bool low = h < S.d.z + S.g.y;
	bool steep = S.g.z >= 0.0 && slope > S.g.z;
	uint shore = uint(S.m.w);
	uint top_material = uint(steep ? S.m2.x : S.m.x);
	uint soil_material = uint(steep ? S.m2.x : S.m.y);
	if (in_cave_rock) {
		material = rock_at(fy);
	} else if (surface < max(1.2, sp)) {
		material = low ? shore : top_material;
	} else if (surface < max(S.g.x, 2.0 * sp)) {
		material = low ? shore : soil_material;
	} else {
		material = rock_at(fy);
	}
	return ground;
}
bool g_shortcuts = true; // terrain(): far above and below, a plain distance (where it's the one biome)
float terrain(int x, int y, int z, float accuracy, int spacing, vec4 column, out uint material) {
	float fy = float(y);
	float top = S.d.w;
	if (g_shortcuts && fy > top + accuracy) {
		material = uint(S.m.x);
		return -(fy - top);
	}
	float floor_y = S.e.x - S.h.z;
	if (g_shortcuts && fy < floor_y - accuracy) {
		material = rock_at(fy);
		return floor_y - fy;
	}
	return terrain_at(x, y, z, column, accuracy, spacing, material);
}

// --- Cloud lands (VoxelWorld::generate_clouds()) ---

struct CloudColumn {
	float height[4];
	float slope[4];
};
float cloud_cover(float x, float z, int layer) {
	return tiled_fbm(x, z, 5, 37.0 + 53.0 * float(layer));
}
// IslandSettings::cloud_height().
float cloud_height(float cover) {
	float c = cover - S.k.z;
	return c > 0.0 ? S.t.w * (sqrt(c / 0.3 + 0.25) - 0.5) : S.k.y * c;
}
CloudColumn cloud_column(int x, int z) {
	CloudColumn c;
	float fx = float(x), fz = float(z);
	for (int l = 0; l < 4; l++) {
		c.height[l] = 0.0;
		c.slope[l] = 0.0;
		if (l < S.m2.z) {
			c.height[l] = cloud_height(cloud_cover(fx, fz, l));
			float gx = (cloud_height(cloud_cover(fx + 1.0, fz, l)) - cloud_height(cloud_cover(fx - 1.0, fz, l))) * 0.5;
			float gz = (cloud_height(cloud_cover(fx, fz + 1.0, l)) - cloud_height(cloud_cover(fx, fz - 1.0, l))) * 0.5;
			c.slope[l] = sqrt(gx * gx + gz * gz);
		}
	}
	return c;
}
// VoxelWorld::supports(): pillars from the clouds down into the ground.
uint support_hash(uint a, uint b, uint c) {
	uint h = a * 0x8da6b343u ^ b * 0xd8163841u ^ c * 0xcb1ab31fu;
	h ^= h >> 16;
	h *= 0x7feb352du;
	h ^= h >> 15;
	h *= 0x846ca68bu;
	h ^= h >> 16;
	return h;
}
float support_random(uint h) {
	return float(h >> 8) * (1.0 / 16777216.0);
}
float supports(int x, int y, int z, float far_away) {
	float C = S.su.z, W = S.su.y, flare = S.su.w;
	int N = S.sn.x;
	float reach = W * (1.0 + flare), margin = reach + 2.0;
	float fx = float(x), fy = float(y), fz = float(z);
	int cx = int(floor(fx / C)), cz = int(floor(fz / C));
	float lx = fx - float(cx) * C, lz = fz - float(cz) * C;
	float edge = min(min(lx, C - lx), min(lz, C - lz));
	float best = -min(edge + margin - reach, far_away);
	uint h = support_hash(uint(((cx % N) + N) % N), uint(((cz % N) + N) % N), uint(S.sn.z));
	if (support_random(h) >= S.su.x) {
		return best;
	}
	float room = max(C - 2.0 * margin, 0.0);
	float px = float(cx) * C + margin + room * support_random(support_hash(h, 1u, 0u));
	float pz = float(cz) * C + margin + room * support_random(support_hash(h, 2u, 0u));
	float across = length(vec2(fx - px, fz - pz));
	if (across - reach >= -best) {
		return best;
	}
	bool exists = false;
	float underside = 0.0, top = 0.0, ground = 0.0, bottom = 0.0;
	for (int l = 0; l < S.m2.z; l++) {
		float c = cloud_height(cloud_cover(px, pz, l));
		float thickness = c * (2.0 - S.k.w);
		if (thickness < 2.0 * W) {
			continue;
		}
		float base = S.k.x + float(l) * S.l.y;
		underside = base - c * (1.0 - S.k.w);
		top = underside + min(W + S.l.x, thickness * 0.5);
		if (S.a.x == 1) {
			ground = terrace(terrain_raw_height(floor(px + 0.5), floor(pz + 0.5)));
			bottom = ground - reach - S.e.z;
		} else {
			ground = S.sw.x;
			bottom = S.sw.x;
		}
		exists = bottom < underside - W;
		break;
	}
	if (!exists) {
		return best;
	}
	float L = 3.0 * W;
	float u_top = clamp(1.0 - (underside - fy) / L, 0.0, 1.0);
	float u_ground = clamp(1.0 - (fy - ground) / L, 0.0, 1.0);
	float radius = W * (1.0 + flare * (u_top * u_top + u_ground * u_ground));
	float k = flare * 2.0 / 3.0;
	float d = min((radius - across) / sqrt(1.0 + k * k), min(top - fy, fy - bottom));
	return max(best, d);
}
float clouds(int x, int y, int z, float accuracy, int spacing, CloudColumn column, out uint material) {
	float fy = float(y);
	float top = S.l.w, bottom = S.q.x;
	if (fy > top + accuracy || fy < bottom - accuracy) {
		material = uint(S.m.x);
		return fy > top ? -(fy - top) : -(bottom - fy);
	}
	float puff = S.l.x * detail_kept(S.noise_wavelength[4], spacing);
	float flat_under = S.k.w, lipschitz = max(1.0, (1.0 + puff * (2.2 / S.noise_wavelength[4] + S.k.w * 0.125)) / 1.5); // (VoxelWorld::cloud_divisor())
	float best = -1e30;
	bool best_under = false;
	for (int l = 0; l < S.m2.z; l++) {
		float base = S.k.x + float(l) * S.l.y;
		float h = column.height[l];
		float slope = column.slope[l], under_slope = slope * (1.0 - flat_under);
		float d_top = (base + h - fy) / sqrt(1.0 + slope * slope);
		float d_under = (fy - (base - h * (1.0 - flat_under))) / sqrt(1.0 + under_slope * under_slope);
		float d = min(d_top, d_under);
		if (puff > 0.0) {
			if (abs(d) - puff < accuracy * lipschitz) { // (as generate_clouds())
				float under = clamp((fy - base) * 0.125 + 0.5, 0.0, 1.0);
				float weight = 1.0 + (under - 1.0) * flat_under;
				d += puff * weight * tiled_noise(CAVES, 4, float(x), float(y), float(z), 1.0);
			} else {
				d += d > 0.0 ? -puff : puff;
			}
		}
		d /= lipschitz;
		if (d > best) {
			best = d;
			best_under = d_under < d_top;
		}
	}
	bool support = false;
	if (S.su.x > 0.0) {
		float d = supports(x, y, z, max(accuracy, -best));
		if (d > best) {
			best = d;
			support = true;
		}
	}
	best = min(best, min(top - fy, fy - bottom));
	float sp = float(spacing);
	if (S.sn.y >= 0) {
		material = uint(S.sn.y);
	} else if (support || best_under) {
		material = rock_at(fy);
	} else if (best < max(1.2, sp)) {
		material = uint(S.m.x);
	} else if (best < max(S.g.x, 2.0 * sp)) {
		material = uint(S.m.y);
	} else {
		material = rock_at(fy);
	}
	return best;
}
// VoxelWorld::add_clouds().
float add_clouds(int x, int y, int z, float density, float accuracy, int spacing, CloudColumn column, inout uint material) {
	if (S.m2.z <= 0 || density >= accuracy) {
		return density;
	}
	uint m;
	float c = clouds(x, y, z, accuracy, spacing, column, m);
	if (c > density) {
		material = m;
		return c;
	}
	return density;
}

// --- Caves world (VoxelWorld::generate_caves()) ---

// Depth (VoxelWorld::depth_at(), cavern_y(), cavern_threshold_at()).
float depth_at(float y) {
	return clamp((float(S.a.w) - y) / float(S.a.w - S.a.z), 0.0, 1.0);
}
float cavern_y(float y) {
	float b = S.dp.y;
	if (b <= 0.0) {
		return y;
	}
	float H = float(S.a.w - S.a.z);
	return float(S.a.w) - H / b * log(1.0 + b * depth_at(y));
}
bool depth_shape_on() {
	return S.dp.x > 0.0 || S.dp.y > 0.0 || S.dp.z > 0.0;
}
float cavern_field(int x, int y, int z) {
	float stretch = S.q.w;
	if (!depth_shape_on()) {
		return (tiled_noise(PERLIN, 2, float(x), float(y), float(z), stretch) + 0.5 * tiled_noise(CAVES, 3, float(x), float(y), float(z), stretch)) * (1.0 / 1.5);
	}
	float fy = cavern_y(float(y));
	float fine = 0.5 * (1.0 - S.dp.z * depth_at(float(y)));
	return (tiled_noise(PERLIN, 2, float(x), fy, float(z), stretch) + fine * tiled_noise(CAVES, 3, float(x), fy, float(z), stretch)) * (1.0 / 1.5);
}
float cavern(int x, int y, int z) {
	return (S.q.y + S.dp.x * depth_at(float(y)) - cavern_field(x, y, z)) / S.dp.w;
}
float tunnels(int x, int y, int z, float far_away) {
	float per_unit = S.t.z;
	float a = tiled_noise(PERLIN, 1, float(x), float(y), float(z), 1.5);
	if ((abs(a) - S.h.y) * per_unit >= far_away) {
		return far_away;
	}
	float b = tiled_noise(CAVES, 1, float(x), float(y), float(z), 1.5);
	return min((sqrt(a * a + b * b) - S.h.y) * per_unit, far_away);
}
float caves(int x, int y, int z, float accuracy, int spacing, out uint material) {
	float d = cavern(x, y, z);
	bool tunnel = false;
	if (S.b.z != 0 && spacing <= 4 && d > -accuracy) {
		float t = tunnels(x, y, z, min(d, accuracy));
		if (t < d) {
			d = t;
			tunnel = true;
		}
	}
	float sp = float(spacing);
	float soil = max(S.g.x, 2.0 * sp);
	material = rock_at(float(y));
	if (!tunnel && d < soil && d > -soil) {
		int up = int(ceil(soil)) + 1;
		if (cavern(x, y + up, z) < 0.0 && cavern(x, y - 2, z) > 0.0) {
			material = d < max(1.2, sp) ? uint(S.m.x) : uint(S.m.y);
		}
	}
	return d;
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
		float skin = max(1.5, 0.9 * sp), soil = max(S.g.x * 1.125, 1.8 * sp);
		uint rock = rock_at(float(y));
		material = !top ? rock : (best < skin ? uint(S.m.x) : (best < soil ? uint(S.m.y) : rock));
		return best;
	}
	material = rock_at(float(y));
	return best;
}

// --- The generator (VoxelWorld::generate()) ---

// --- Structures (VoxelWorld::add_structures(): the boxes from tables) ---

float box_sdf(vec3 p, vec3 lo, vec3 hi) {
	float qx = max(lo.x - p.x, p.x - hi.x), qy = max(lo.y - p.y, p.y - hi.y), qz = max(lo.z - p.z, p.z - hi.z);
	float ox = max(qx, 0.0), oy = max(qy, 0.0), oz = max(qz, 0.0);
	return sqrt(ox * ox + oy * oy + oz * oz) + min(max(qx, max(qy, qz)), 0.0);
}
// The k-th box (0, 1) of a square, and whether it's there.
bool structure_box(ivec4 t, int stride, int cx, int cz, int k, out vec3 lo, out vec3 hi) {
	Cell c = cells[t.w + ((cz - t.y) * t.z + (cx - t.x)) * stride + k];
	lo = c.centre.xyz;
	hi = vec3(c.centre.w, c.depth.x, c.depth.y);
	return c.depth.z > 0.5;
}
// Its follow_base (VoxelWorld::StructureBox).
float structure_follow_base(ivec4 t, int stride, int cx, int cz, int k) {
	return cells[t.w + ((cz - t.y) * t.z + (cx - t.x)) * stride + k].depth.w;
}
// raised_box_sdf() (voxel_world.cpp).
float raised_box_sdf(vec3 p, vec3 lo, vec3 hi, float follow_base, float follow, float ground_h, float slope, out float top_y) {
	top_y = hi.y;
	if (follow <= 0.0) {
		return box_sdf(p, lo, hi);
	}
	float qx = max(lo.x - p.x, p.x - hi.x), qz = max(lo.z - p.z, p.z - hi.z);
	float ox = max(qx, 0.0), oz = max(qz, 0.0);
	float steep = follow * slope;
	float top = min(hi.y, follow_base + follow * ground_h + steep * sqrt(ox * ox + oz * oz));
	top_y = top;
	float qy = max(lo.y - p.y, (p.y - top) / sqrt(1.0 + steep * steep));
	float oy = max(qy, 0.0);
	return sqrt(ox * ox + oy * oy + oz * oz) + min(max(qx, max(qy, qz)), 0.0);
}
// VoxelWorld::room_block(): the floor, ceiling or wall block, by the nearest face.
uint room_block(vec3 p, vec3 lo, vec3 hi) {
	float below = abs(p.y - lo.y), above = abs(p.y - hi.y);
	float side = min(min(abs(p.x - lo.x), abs(p.x - hi.x)), min(abs(p.z - lo.z), abs(p.z - hi.z)));
	return below <= above && below <= side ? uint(S.rm.y) : (above <= side ? uint(S.rm.w) : uint(S.rm.z));
}

float add_structures(GenBlock g, int x, int y, int z, float density, float accuracy, inout uint material, float ground_h, float slope) {
	if (S.so.x == 0 && S.so.y == 0 && S.so.z == 0 && S.rm.x == 0) {
		return density;
	}
	vec3 p = vec3(float(x), float(y), float(z));
	float d = density;
	if ((S.so.x != 0 || S.so.y != 0) && d < accuracy) {
		float best = -1e30, best_top = 0.0;
		for (int kind = 0; kind < 2; kind++) {
			if ((kind == 0 ? S.so.x : S.so.y) == 0) {
				continue;
			}
			ivec4 t = kind == 0 ? g.st0 : g.st1;
			float C = S.sc[kind];
			int cx = int(floor(p.x / C)), cz = int(floor(p.z / C));
			best = max(best, -S.sf[kind]);
			for (int j = -1; j <= 1; j++) {
				for (int i = -1; i <= 1; i++) {
					for (int k = 0; k < 2; k++) {
						vec3 lo, hi;
						if (structure_box(t, 2, cx + i, cz + j, k, lo, hi)) {
							float top_y;
							float v = -raised_box_sdf(p, lo, hi, structure_follow_base(t, 2, cx + i, cz + j, k), S.sw.z, ground_h, slope, top_y);
							if (v > best) {
								best = v;
								best_top = top_y;
							}
						}
					}
				}
			}
		}
		if (best > d) {
			d = best;
			material = S.so.w >= 0 ? uint(S.so.w) : rock_at(p.y);
			if (S.so.w < 0 && S.sw.z > 0.0) {
				float sp = max(1.0, round(accuracy / DENSITY_CLAMP)), under = best_top - p.y;
				if (under < max(1.2, sp)) {
					material = uint(S.m.x);
				} else if (under < max(S.g.x, 2.0 * sp)) {
					material = uint(S.m.y);
				}
			}
		}
	}
	// Rooms (VoxelWorld::add_structures(), room_block()): the nearest box,
	// walls around them, pitfalls, then the carve.
	float room = 1e30;
	vec3 won_lo = vec3(0.0), won_hi = vec3(0.0);
	bool won = false;
	if (S.rm.x > 0 && (d > -accuracy || S.rl.w > 0.0)) {
		float C = S.sc.w, far_away = S.sf.w;
		int cx = int(floor(p.x / C)), cz = int(floor(p.z / C));
		room = far_away;
		for (int l = 0; l < S.rm.x; l++) {
			float y0 = S.rl.x - float(l) * S.rl.y;
			if (p.y < y0 - far_away || p.y > y0 + S.rl.z + far_away) {
				continue;
			}
			for (int j = -1; j <= 1; j++) {
				for (int i = -1; i <= 1; i++) {
					for (int k = 0; k < 3; k++) {
						vec3 lo, hi;
						if (structure_box(g.st3, 12, cx + i, cz + j, 3 * l + k, lo, hi)) {
							float v = box_sdf(p, lo, hi);
							if (v < room) {
								room = v;
								won_lo = lo;
								won_hi = hi;
								won = true;
							}
						}
					}
				}
			}
		}
		float wall = min(S.rl.w - room, room);
		if (S.rl.w > 0.0 && wall > d) {
			d = wall;
			material = S.rm.y >= 0 ? room_block(p, won_lo, won_hi) : rock_at(p.y);
		}
	}
	if (S.so.z != 0 && d > -accuracy) {
		float C = S.sc[2];
		int cx = int(floor(p.x / C)), cz = int(floor(p.z / C));
		float best = S.sf[2];
		for (int j = -1; j <= 1; j++) {
			for (int i = -1; i <= 1; i++) {
				vec3 lo, hi;
				if (structure_box(g.st2, 2, cx + i, cz + j, 0, lo, hi)) {
					best = min(best, box_sdf(p, lo, hi));
				}
			}
		}
		if (best < d) {
			d = best;
		}
	}
	if (won) {
		if (S.rm.y >= 0 && (room < d || room < 3.0)) { // (IslandSettings::ROOM_SKIN)
			material = room_block(p, won_lo, won_hi);
		}
		d = min(d, room);
	}
	return d;
}

// A biome's ground for the blend (the texel pass): structures and depth
// blocks come after it (VoxelWorld::generate_biomes()).
bool g_biome_ground = false;
float ground_kind(GenBlock g, int x, int y, int z, int octaves, float accuracy, int spacing, vec4 column, CloudColumn cloud, out uint material) {
	if (S.a.x == 1) {
		float d = terrain(x, y, z, accuracy, spacing, column, material);
		d = add_clouds(x, y, z, d, accuracy, spacing, cloud, material);
		return g_biome_ground ? d : add_structures(g, x, y, z, d, accuracy, material, column.x, column.y);
	}
	if (S.a.x == 2) {
		return clouds(x, y, z, accuracy, spacing, cloud, material);
	}
	if (S.a.x == 3) {
		return caves(x, y, z, accuracy, spacing, material);
	}
	return islands(g, x, y, z, octaves, accuracy, spacing, material);
}
// VoxelWorld::depth_block(), add_floor().
uint depth_block(int x, int y, int z, uint m) {
	if (S.sn.y >= 0 && m == uint(S.sn.y)) {
		return m; // (the clouds' own block)
	}
	float fy = float(y);
	float jitter = tiled_noise(PERLIN, 7, float(x), fy, float(z), 1.0);
	float t = (float(S.a.w) - fy) / max(float(S.a.w) - S.fl.w, 1.0) + 0.03 * jitter;
	return t > 2.0 / 3.0 ? uint(S.dn.z) : (t > 1.0 / 3.0 ? uint(S.dn.y) : m);
}
float add_floor(int x, int y, int z, float density, inout uint material) {
	if (S.dn.w < 0) {
		return density;
	}
	float fy = float(y);
	if ((S.fl.x + S.fl.y - fy) / S.fl.z <= density) {
		return density;
	}
	float bump = tiled_noise(CAVES, 6, float(x), fy, float(z), 1.0);
	float f = (S.fl.x + S.fl.y * bump - fy) / S.fl.z;
	if (f <= density) {
		return density;
	}
	material = uint(S.dn.w);
	return f;
}
float ground_within(GenBlock g, int x, int y, int z, int octaves, float accuracy, int spacing, vec4 column, CloudColumn cloud, out uint material) {
	float d = ground_kind(g, x, y, z, octaves, accuracy, spacing, column, cloud, material);
	if (S.dn.x != 0 && !(g_biome_ground && S.a.x == 1)) {
		material = depth_block(x, y, z, material);
	}
	return add_floor(x, y, z, d, material);
}
float ground(GenBlock g, int x, int y, int z, int octaves, float accuracy, int spacing, vec4 column, CloudColumn cloud, out uint material) {
	int y_min = S.a.z, y_max = S.a.w;
	if (y >= y_max) {
		float edge = ground_within(g, x, y_max - 1, z, octaves, accuracy, spacing, column, cloud, material);
		return min(edge, 0.5) - float(y - (y_max - 1));
	}
	if (y < y_min) {
		float edge = ground_within(g, x, y_min, z, octaves, accuracy, spacing, column, cloud, material);
		float beyond = float(y_min - y);
		return edge > 0.0 ? edge + beyond : edge - beyond;
	}
	return ground_within(g, x, y, z, octaves, accuracy, spacing, column, cloud, material);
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
float add_feature_values(GenBlock g, int x, int y, int z, float d, float accuracy, int spacing, inout uint material) {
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
float generate(GenBlock g, int x, int y, int z, int octaves, float accuracy, int spacing, vec4 column, CloudColumn cloud, out uint material) {
	float d = ground(g, x, y, z, octaves, accuracy, spacing, column, cloud, material);
	return add_feature_values(g, x, y, z, d, accuracy, spacing, material);
}

// --- Biomes (biomes.cpp: scan_biomes(), biome_mix(), biome_combine(), blended_heights()) ---
const float BIOME_RING = DENSITY_CLAMP + 1.0;
struct BiomeMix {
	int n;
	int id[4];
	float w[4];
	float out_d;
	int st; // VoxelWorld::BiomeMix::structures
};
float smooth_weight(float p_t) {
	float t = clamp(p_t, 0.0, 1.0);
	return t * t * (3.0 - 2.0 * t);
}
// The nearest biome at a place, and every biome's distance to its border with it.
int scan_biomes(float px, float pz, out float e[9]) {
	int count = SS.la.x;
	for (int i = 0; i < 9; i++) {
		e[i] = 1e30;
	}
	int saved = gb;
	gb = 0; // (the layout's noise: the world's)
	int nearest_biome = 0;
	if (SS.la.y == 0) {
		float cell = SS.lb.x, warp = SS.lb.w;
		float wx = px + warp * tiled_fbm(px, pz, 6, 31.7);
		float wz = pz + warp * tiled_fbm(px, pz, 6, 57.3);
		int gx = int(floor(wx / cell)), gz = int(floor(wz / cell));
		float qx[25], qz[25], d2[25];
		int bio[25];
		int nearest = 0;
		for (int j = 0; j < 5; j++) {
			for (int i = 0; i < 5; i++) {
				int k = j * 5 + i;
				int cx = gx + i - 2, cz = gz + j - 2;
				uint h = support_hash(uint(wrap_period(cx, SS.la.z)), uint(wrap_period(cz, SS.la.z)), uint(SS.la.w));
				qx[k] = (float(cx) + 0.25 + 0.5 * support_random(support_hash(h, 1u, 0u))) * cell;
				qz[k] = (float(cz) + 0.25 + 0.5 * support_random(support_hash(h, 2u, 0u))) * cell;
				float pick = support_random(support_hash(h, 3u, 0u));
				int b = count - 1;
				for (int q = 0; q < count; q++) {
					if (pick < SS.cum[q]) {
						b = q;
						break;
					}
				}
				bio[k] = b;
				float dx = qx[k] - wx, dz = qz[k] - wz;
				d2[k] = dx * dx + dz * dz;
				if (d2[k] < d2[nearest]) {
					nearest = k;
				}
			}
		}
		nearest_biome = bio[nearest];
		float d_near = sqrt(d2[nearest]);
		for (int k = 0; k < 25; k++) {
			float v = 0.5 * (sqrt(d2[k]) - d_near);
			e[bio[k]] = min(e[bio[k]], v);
		}
	} else {
		float heat = tiled_fbm(px, pz, 7, 13.1);
		float wet = tiled_fbm(px, pz, 7, 71.9);
		float d2[9];
		int nearest = 0;
		for (int i = 0; i < count; i++) {
			float dx = SS.heat[i] - heat, dz = SS.wet[i] - wet;
			d2[i] = dx * dx + dz * dz;
			if (d2[i] < d2[nearest]) {
				nearest = i;
			}
		}
		nearest_biome = nearest;
		float d_near = sqrt(d2[nearest]);
		for (int i = 0; i < count; i++) {
			e[i] = 0.5 * (sqrt(d2[i]) - d_near);
		}
	}
	gb = saved;
	return nearest_biome;
}
BiomeMix biome_mix(float px, float pz) {
	float e[9];
	int nearest = scan_biomes(px, pz, e);
	int count = SS.la.x;
	float blend = SS.lb.y, lip = SS.lb.z;
	float raw[9];
	bool inmix[9];
	int n = 0;
	for (int i = 0; i < 9; i++) {
		raw[i] = 0.0;
		inmix[i] = false;
	}
	for (int i = 0; i < count; i++) {
		raw[i] = i == nearest ? 1.0 : (e[i] < blend ? smooth_weight(1.0 - e[i] / blend) : 0.0);
		inmix[i] = raw[i] > 0.0 || e[i] < blend + BIOME_RING * lip;
		n += inmix[i] ? 1 : 0;
	}
	while (n > 4) {
		int drop = -1;
		for (int i = 0; i < count; i++) {
			if (!inmix[i] || i == nearest) {
				continue;
			}
			if (drop < 0 || (raw[i] == 0.0 && (raw[drop] > 0.0 || e[i] > e[drop])) || (raw[drop] > 0.0 && raw[i] > 0.0 && raw[i] < raw[drop])) {
				drop = i;
			}
		}
		inmix[drop] = false;
		raw[drop] = 0.0;
		n--;
	}
	float out_d = (SS.lc.y - blend) / lip;
	float total = 0.0;
	for (int i = 0; i < count; i++) {
		if (!inmix[i] && e[i] < 1e29) {
			out_d = min(out_d, (e[i] - blend) / lip);
		}
		total += raw[i];
	}
	BiomeMix mix;
	mix.n = 0;
	for (int i = 0; i < 4; i++) {
		mix.id[i] = 0;
		mix.w[i] = 0.0;
	}
	for (int i = 0; i < count; i++) {
		if (inmix[i] && mix.n < 4) {
			mix.id[mix.n] = i;
			mix.w[mix.n] = raw[i] / total;
			mix.n++;
		}
	}
	mix.out_d = max(out_d, 0.0);
	mix.st = 0;
	int with_structures = int(SS.lc.w);
	for (int i = 0; i < count; i++) {
		if ((with_structures & (1 << i)) != 0 && (i == nearest || e[i] < blend + (BIOME_RING + SS.lc.z) * lip)) {
			mix.st |= 1 << i;
		}
	}
	return mix;
}
float biome_combine(BiomeMix mix, float ds[4], uint ms[4], int x, int y, int z, out uint material, out int pick_id) {
	float f = 0.0, lo = 1e30, hi = -1e30, nearest = 1e30;
	bool solid = true, air = true;
	for (int i = 0; i < mix.n; i++) {
		float d = ds[i];
		float c = clamp(d, -DENSITY_CLAMP, DENSITY_CLAMP);
		f = i == 0 ? mix.w[i] * c : f + mix.w[i] * c;
		lo = min(lo, c);
		hi = max(hi, c);
		solid = solid && d > 0.0;
		air = air && d < 0.0;
		nearest = min(nearest, abs(d));
	}
	float af = abs(f);
	float est = af / (1.0 + SS.lc.x * ((hi - lo) + 3.0 * af) / 1.5);
	if (solid || air) {
		est = max(est, min(nearest, mix.out_d));
	}
	int pick = 0;
	if (mix.n > 1) {
		float h = support_random(support_hash(uint(x >> 1), uint(y >> 1), uint(z >> 1) ^ uint(SS.la.w)));
		float sum = 0.0;
		bool picked = false;
		for (int i = 0; i < mix.n; i++) {
			if (mix.w[i] <= 0.0) {
				continue;
			}
			sum += mix.w[i];
			if (!picked) {
				pick = i;
			}
			if (!picked && h < sum) {
				picked = true;
			}
		}
	}
	material = ms[pick];
	pick_id = mix.id[pick];
	return f >= 0.0 ? est : -est;
}
// Blended raw and terraced ground heights (x: raw, y: terraced).
vec2 blended_heights(float fx, float fz) {
	BiomeMix mix = biome_mix(fx, fz);
	int saved = gb;
	float r = 0.0, t = 0.0;
	for (int i = 0; i < mix.n; i++) {
		gb = mix.id[i];
		float raw = terrain_raw_height(fx, fz);
		float terraced = terrace(raw);
		r = i == 0 ? mix.w[i] * raw : r + mix.w[i] * raw;
		t = i == 0 ? mix.w[i] * terraced : t + mix.w[i] * terraced;
	}
	gb = saved;
	return vec2(r, t);
}
// render_bytes(): G and B of a material.
uvec2 render_bytes(uint m) {
	if ((m & 0x8000u) != 0u) {
		return uvec2(0x80u | ((m >> 8) & 0x7Fu), m & 0xFFu);
	}
	return uvec2(m < MATERIAL_COUNT && m < 24u ? m : MAT_STONE, 0u);
}
// VoxelWorld::add_ores() (the same steps: the same veins).
uint ore_hash(uint a, uint b, uint c, uint d) {
	uint h = a * 0x8da6b343u ^ b * 0xd8163841u ^ c * 0xcb1ab31fu ^ d * 0x165667b1u;
	h ^= h >> 15u;
	h *= 0x2c1b3c6du;
	h ^= h >> 12u;
	h *= 0x297a2d39u;
	h ^= h >> 15u;
	return h;
}
uint add_ores(int x, int y, int z, uint m) {
	if (S.sn.w == 0 || m != MAT_STONE) {
		return m;
	}
	uint seed = uint(S.sn.z);
	int ux = x + (1 << 20), uy = y + (1 << 20), uz = z + (1 << 20);
	for (int k = 0; k < 3; k++) {
		int C = S.ocl[k];
		int cx = ux / C, cy = uy / C, cz = uz / C;
		uint h = ore_hash(uint(cx), uint(cy), uint(cz), seed * 3u + uint(k));
		if ((h & 255u) >= uint(S.oc[k])) {
			continue;
		}
		uint h2 = ore_hash(h, 0x51u, uint(k), seed);
		float r = S.os[k];
		float room = float(C) - 6.0 * r;
		float spread = 1.8 * r;
		float ax = 3.0 * r + room * float((h >> 8u) & 63u) / 63.0;
		float ay = 3.0 * r + room * float((h >> 14u) & 63u) / 63.0;
		float az = 3.0 * r + room * float((h >> 20u) & 63u) / 63.0;
		float bx = ax + spread * (float(h2 & 63u) / 31.5 - 1.0);
		float by = ay + spread * (float((h2 >> 6u) & 63u) / 31.5 - 1.0);
		float bz = az + spread * (float((h2 >> 12u) & 63u) / 31.5 - 1.0);
		float qx = ax + spread * (float((h2 >> 18u) & 63u) / 31.5 - 1.0);
		float qy = ay + spread * (float((h2 >> 24u) & 63u) / 31.5 - 1.0);
		float qz = az + spread * (float((h >> 26u) & 63u) / 31.5 - 1.0);
		float lx = float(ux - cx * C), ly = float(uy - cy * C), lz = float(uz - cz * C);
		float da = (lx - ax) * (lx - ax) + (ly - ay) * (ly - ay) + (lz - az) * (lz - az);
		float db = (lx - bx) * (lx - bx) + (ly - by) * (ly - by) + (lz - bz) * (lz - bz);
		float dq = (lx - qx) * (lx - qx) + (ly - qy) * (ly - qy) + (lz - qz) * (lz - qz);
		if (da < r * r || db < r * r * 0.7 || dq < r * r * 0.5) {
			return MAT_COAL + uint(k);
		}
	}
	return m;
}

// A column's ground height and slope, and the same before the terraces
// (VoxelWorld::terrain_column()).
vec4 column_at(int x, int z) {
	float fx = float(x), fz = float(z);
	float r0 = terrain_raw_height(fx, fz);
	float rx1 = terrain_raw_height(fx + 1.0, fz), rx0 = terrain_raw_height(fx - 1.0, fz);
	float rz1 = terrain_raw_height(fx, fz + 1.0), rz0 = terrain_raw_height(fx, fz - 1.0);
	float gx = (terrace(rx1) - terrace(rx0)) * 0.5;
	float gz = (terrace(rz1) - terrace(rz0)) * 0.5;
	float rgx = (rx1 - rx0) * 0.5, rgz = (rz1 - rz0) * 0.5;
	return vec4(terrace(r0), sqrt(gx * gx + gz * gz), r0, sqrt(rgx * rgx + rgz * rgz));
}

// column_at() of the blended heights (VoxelWorld::biome_point()).
vec4 column_blended(int x, int z) {
	float fx = float(x), fz = float(z);
	vec2 h0 = blended_heights(fx, fz);
	vec2 hx1 = blended_heights(fx + 1.0, fz), hx0 = blended_heights(fx - 1.0, fz);
	vec2 hz1 = blended_heights(fx, fz + 1.0), hz0 = blended_heights(fx, fz - 1.0);
	float gx = (hx1.y - hx0.y) * 0.5;
	float gz = (hz1.y - hz0.y) * 0.5;
	float rgx = (hx1.x - hx0.x) * 0.5, rgz = (hz1.x - hz0.x) * 0.5;
	return vec4(h0.y, sqrt(gx * gx + gz * gz), h0.x, sqrt(rgx * rgx + rgz * rgz));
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
		int x = wrap_period((g.world.x + (i % 16)) * s, ws);
		int z = wrap_period((g.world.z + ((i / 16) % 16)) * s, ws);
		columns[g.misc.y + i % 256] = SS.la.x > 1 ? column_blended(x, z) : column_at(x, z);
		return;
	}
	// GEN_TEXELS: a thread a column of a block, its 16 texels bottom up.
	GenBlock g = blocks[i / 256];
	int column = i % 256;
	int level = g.storage.w, s = 1 << level;
	int ws = S.a.y;
	ivec2 lxz = ivec2(column % 16, column / 16);
	int x = wrap_period((g.world.x + lxz.x) * s, ws), z = wrap_period((g.world.z + lxz.y) * s, ws);
	vec4 col = S.a.x == 1 ? columns[g.misc.y + lxz.y * 16 + lxz.x] : vec4(0.0);
	// Biomes: each one's density there (its block's tables: the block's own
	// entries after the blocks, misc.z of them from misc.w), blended.
	BiomeMix mix;
	int sub[4];
	CloudColumn clouds[4];
	if (SS.la.x > 1) {
		mix = biome_mix(float(x), float(z));
		for (int k = 0; k < mix.n; k++) {
			sub[k] = -1;
			for (int j = g.misc.z; j < g.misc.z + g.misc.w; j++) {
				if (blocks[j].misc.z == mix.id[k]) {
					sub[k] = j;
				}
			}
			gb = mix.id[k];
			for (int l = 0; l < 4; l++) {
				clouds[k].height[l] = 0.0;
				clouds[k].slope[l] = 0.0;
			}
			if (S.m2.z > 0) {
				clouds[k] = cloud_column(x, z);
			}
		}
		gb = 0;
		g_shortcuts = mix.n == 1;
	}
	CloudColumn cloud;
	if (S.m2.z > 0) {
		cloud = cloud_column(x, z);
	} else {
		for (int l = 0; l < 4; l++) {
			cloud.height[l] = 0.0;
			cloud.slope[l] = 0.0;
		}
	}
	for (int ly = 0; ly < 16; ly++) {
		ivec3 storage = g.storage.xyz + ivec3(lxz.x, ly, lxz.y);
		if (g.world.w != 0) {
			// (Each level's own texture: a constant index each.)
			vec4 old = level == 0 ? LEVEL_FETCH(0, storage) : (level == 1 ? LEVEL_FETCH(1, storage) : (level == 2 ? LEVEL_FETCH(2, storage) : (level == 3 ? LEVEL_FETCH(3, storage) : LEVEL_FETCH(4, storage))));
			if (int(round(old.a * 255.0)) != 2) {
				continue; // sent: not the generator's
			}
		}
		uint material = MAT_STONE;
		float d;
		if (SS.la.x > 1) {
			int wy = (g.world.y + ly) * s;
			float ds[4];
			uint ms[4];
			for (int k = 0; k < 4; k++) {
				ds[k] = 0.0;
				ms[k] = MAT_STONE;
			}
			g_biome_ground = true;
			for (int k = 0; k < mix.n; k++) {
				gb = mix.id[k];
				if (sub[k] >= 0) {
					ds[k] = ground(blocks[sub[k]], x, wy, z, S.b.y, DENSITY_CLAMP * float(s), s, col, clouds[k], ms[k]);
				}
			}
			g_biome_ground = false;
			gb = 0;
			int pick = mix.id[0];
			d = biome_combine(mix, ds, ms, x, wy, z, material, pick);
			if (SS.bs[0].a.x == 1) {
				// Structures, each biome's that may reach (the block's tables
				// for it), then the depth blocks of the biome whose block it is.
				for (int j = g.misc.z; j < g.misc.z + g.misc.w; j++) {
					int b = blocks[j].misc.z;
					if ((mix.st & (1 << b)) != 0) {
						gb = b;
						uint sm = material;
						d = add_structures(blocks[j], x, wy, z, d, DENSITY_CLAMP * float(s), sm, col.x, col.y);
						if (sm != material) {
							material = sm;
							pick = b;
						}
					}
				}
				gb = pick;
				if (S.dn.x != 0) {
					material = depth_block(x, wy, z, material);
				}
				gb = 0;
			}
			d = add_feature_values(g, x, wy, z, d, DENSITY_CLAMP * float(s), s, material);
		} else {
			d = generate(g, x, (g.world.y + ly) * s, z, S.b.y, DENSITY_CLAMP * float(s), s, col, cloud, material);
		}
		material = add_ores(x, (g.world.y + ly) * s, z, material);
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
		source->set_stage_source(RenderingDevice::SHADER_STAGE_COMPUTE, vformat("#version 450\n#define PASS %d\n", pass) + read_define() + GEN_SHADER);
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
		const VoxelWorld::BiomeLayout &bl = world.get_biome_layout();
		auto fill = [&](const VoxelWorld &world, GpuSettings &gs) {
		const IslandSettings &st = world.settings;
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
		gs.e[2] = st.overhang;
		gs.e[3] = st.overhang_divisor();
		gs.m[0] = st.surface_material;
		gs.m[1] = st.soil_material;
		gs.m[2] = st.rock_material;
		gs.m[3] = st.shore_material;
		gs.m2[0] = st.cliff_material;
		gs.m2[1] = st.band_material;
		gs.m2[2] = st.clouds_on() ? st.cloud_layers : 0;
		gs.f[0] = st.continent_amount;
		gs.f[1] = st.hills_amount;
		gs.f[2] = st.mountain_amount;
		gs.f[3] = st.mountain_dip();
		gs.g[0] = st.soil_depth;
		gs.g[1] = st.shore_height;
		gs.g[2] = st.cliff_slope();
		gs.g[3] = st.band_height;
		gs.h[0] = st.sea_depth;
		gs.h[1] = st.cave_width;
		gs.h[2] = st.cave_depth;
		gs.h[3] = st.terrace_height;
		gs.t[0] = st.terrace_sharpness;
		gs.t[1] = st.warp_amount;
		gs.t[2] = 1.0f / (2.2f * 1.5f * st.cave_frequency()); // (as generate_terrain_at(), tunnels())
		gs.t[3] = st.cloud_dome();
		gs.k[0] = st.cloud_altitude;
		gs.k[1] = st.cloud_amplitude();
		gs.k[2] = st.cloud_threshold();
		gs.k[3] = st.cloud_flatness;
		gs.l[0] = st.cloud_puffiness;
		gs.l[1] = st.cloud_layer_gap;
		gs.l[2] = st.caves ? st.cave_entrances : 0.0f; // (the clouds' divisor is worked out per level now)
		gs.l[3] = st.clouds_top();
		gs.q[0] = st.clouds_bottom();
		gs.q[1] = st.cavern_threshold();
		gs.q[2] = (2.2f + 2.2f) / 1.5f * std::max(1.0f, 1.0f / st.cavern_stretch) / st.cavern_size; // (as generate_caves())
		gs.q[3] = 1.0f / st.cavern_stretch;
		gs.su[0] = st.supports_on() ? st.support_amount : 0.0f;
		gs.su[1] = st.support_width;
		gs.su[2] = st.support_cell;
		gs.su[3] = st.support_flare;
		gs.sw[0] = st.support_floor;
		gs.sw[1] = st.ground_offset;
		gs.sw[2] = st.structure_follow;
		gs.sn[0] = st.support_cells;
		gs.sn[1] = st.cloud_block_on ? st.cloud_material : -1;
		gs.sn[2] = (int32_t)(uint32_t)st.seed;
		gs.sn[3] = st.ores_on;
		for (int k = 0; k < 3; k++) {
			uint32_t chance;
			st.ore_numbers(k, chance, gs.ocl[k], gs.os[k]);
			gs.oc[k] = (int32_t)chance;
		}
		gs.oc[3] = gs.ocl[3] = 0;
		gs.os[3] = 0.0f;
		if (!st.clouds_on()) {
			gs.sn[1] = -1;
		}
		const bool floor_on = st.floor_on && st.world_type != WORLD_TERRAIN;
		gs.dp[0] = st.depth_fill;
		gs.dp[1] = st.depth_stretch;
		gs.dp[2] = st.depth_melt;
		gs.dp[3] = gs.q[2] + (st.depth_fill + 0.5f * st.depth_melt / 1.5f) / (float)st.world_height; // (as generate_caves())
		gs.fl[0] = st.floor_base;
		gs.fl[1] = st.floor_bumps;
		gs.fl[2] = st.floor_lipschitz();
		gs.fl[3] = floor_on ? st.floor_base : (float)world.y_min();
		gs.dn[0] = st.depth_blocks_on;
		gs.dn[1] = st.depth_middle_material;
		gs.dn[2] = st.depth_deep_material;
		gs.dn[3] = floor_on ? st.floor_material : -1;
		for (int k = 0; k < 4; k++) {
			gs.sc[k] = st.structure_cell[k];
			gs.sf[k] = st.structure_far(k);
		}
		gs.so[0] = st.monoliths_on() ? 1 : 0;
		gs.so[1] = st.maze_on() ? 1 : 0;
		gs.so[2] = st.pits_on() ? 1 : 0;
		gs.so[3] = st.structure_block_on ? st.structure_material : -1;
		gs.rl[0] = st.room_base;
		gs.rl[1] = st.room_level_gap;
		gs.rl[2] = st.room_height;
		gs.rl[3] = st.room_wall;
		gs.rm[0] = st.rooms_on() ? st.room_levels : 0;
		gs.rm[1] = st.room_block_on ? st.room_floor_material : -1;
		gs.rm[2] = st.room_wall_material;
		gs.rm[3] = st.room_ceiling_material;
		// tiled_fbm()'s calls (terrain_base_height(), cloud_cover()) and tiled_noise()'s.
		const float S = st.terrain_scale;
		const float wavelengths[6] = { S * st.continent_size, S * st.hills_size, S * st.mountain_size, S * st.ridge_size, st.warp_size, st.cloud_size };
		const int octaves[6] = { 3, 5, 2, 4, 3, 4 };
		for (int k = 0; k < 6; k++) {
			const int repeats = std::clamp((int)std::lround(st.world_size / wavelengths[k]), 1, 256);
			int o = octaves[k];
			while (o > 1 && repeats << (o - 1) > 256) {
				o--;
			}
			gs.fbm_repeats[k] = repeats;
			gs.fbm_octaves[k] = o;
			gs.fbm_k[k] = (float)repeats / (float)st.world_size;
		}
		// (Each exactly the wavelength the CPU's calls pass.)
		const float noise_wavelengths[8] = { 1.0f / st.overhang_frequency(), 1.0f / st.cave_frequency(), st.cavern_size, st.cavern_size * 0.5f, st.cloud_puff_size, st.cave_entrance_size(),
			st.floor_bump_size, st.depth_jitter_size() };
		for (int k = 0; k < 8; k++) {
			const int repeats = std::clamp((int)std::lround(st.world_size / noise_wavelengths[k]), 1, 256);
			gs.noise_repeats[k] = repeats;
			gs.noise_k[k] = (float)repeats / (float)st.world_size;
			gs.noise_wavelength[k] = noise_wavelengths[k];
		}
		// The biomes' layout noise (biomes.cpp's tiled_fbm() calls): warp, climate.
		const float layout_wavelengths[2] = { bl.warp_wavelength, bl.climate_wavelength };
		for (int k = 0; k < 2; k++) {
			const int repeats = std::clamp((int)std::lround(st.world_size / layout_wavelengths[k]), 1, 256);
			int o = 2;
			while (o > 1 && repeats << (o - 1) > 256) {
				o--;
			}
			gs.fbm_repeats[6 + k] = repeats;
			gs.fbm_octaves[6 + k] = o;
			gs.fbm_k[6 + k] = (float)repeats / (float)st.world_size;
		}
		};
		std::vector<GpuSettings> biome_settings((size_t)bl.count);
		for (int bi = 0; bi < bl.count; bi++) {
			fill(world.biome_world(bi), biome_settings[(size_t)bi]);
		}
		GpuBiomeLayout lay;
		memset(&lay, 0, sizeof(lay));
		lay.la[0] = bl.count;
		lay.la[1] = bl.mode;
		lay.la[2] = bl.cells;
		lay.la[3] = (int32_t)bl.salt;
		lay.lb[0] = bl.cell;
		lay.lb[1] = bl.blend;
		lay.lb[2] = bl.lipschitz;
		lay.lb[3] = bl.warp;
		lay.lc[0] = bl.gradient;
		lay.lc[1] = bl.far_out;
		lay.lc[2] = bl.reach;
		lay.lc[3] = (float)bl.structure_biomes;
		for (int bi = 0; bi < bl.count; bi++) {
			lay.cum[bi] = bl.cumulative[bi];
			lay.heat[bi] = bl.heat[bi];
			lay.wet[bi] = bl.wet[bi];
		}
		std::vector<uint8_t> settings_bytes(sizeof(lay) + 1536 * 4 + sizeof(GpuSettings) * biome_settings.size());
		memcpy(settings_bytes.data(), &lay, sizeof(lay));
		memcpy(settings_bytes.data() + sizeof(lay) + 1536 * 4, biome_settings.data(), sizeof(GpuSettings) * biome_settings.size());
		uint32_t *perm = (uint32_t *)(settings_bytes.data() + sizeof(lay));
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

	std::vector<GpuGenBlock> subs; // the blocks' biomes' tables (after the blocks)
	// A biome's tables for a block (its islands, its structures).
	auto tables = [&](const VoxelWorld &bw, GpuGenBlock &g, const Vector3i &lo, const Vector3i &hi) {
		const IslandSettings &bst = bw.settings;
		const int C = bst.cell_size;
		if (bst.world_type == WORLD_ISLANDS) {
			Vector3i c0, c1;
			// (Past the y limits the generator looks at the limit: clamped.)
			Vector3i clo = lo, chi = hi;
			clo.y = std::clamp(clo.y, bw.y_min(), bw.y_max() - 1);
			chi.y = std::clamp(chi.y, bw.y_min(), bw.y_max() - 1);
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
						if (bw.island_in_cell(Vector3i(x, y, z), island)) {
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
		// Structures: each kind's squares round the block, two boxes each
		// (as VoxelWorld::structure_cell() has them).
		if (bst.structures_on()) {
			for (int kind = 0; kind < 4; kind++) {
				const bool on = kind == 0 ? bst.monoliths_on() : (kind == 1 ? bst.maze_on() : (kind == 2 ? bst.pits_on() : bst.rooms_on()));
				if (!on) {
					continue;
				}
				const float SC = bst.structure_cell[kind];
				const int cx0 = (int)std::floor((float)lo.x / SC) - 1, cx1 = (int)std::floor((float)hi.x / SC) + 1;
				const int cz0 = (int)std::floor((float)lo.z / SC) - 1, cz1 = (int)std::floor((float)hi.z / SC) + 1;
				g.st[kind][0] = cx0;
				g.st[kind][1] = cz0;
				g.st[kind][2] = cx1 - cx0 + 1;
				g.st[kind][3] = (int32_t)cells.size();
				for (int cz = cz0; cz <= cz1; cz++) {
					for (int cx = cx0; cx <= cx1; cx++) {
						VoxelWorld::StructureCell sc;
						bw.structure_cell(kind, cx, cz, sc);
						for (int bi = 0; bi < IslandSettings::structure_boxes(kind); bi++) {
							const VoxelWorld::StructureBox &b = sc.box[bi];
							GpuCell cell;
							memset(&cell, 0, sizeof(cell));
							cell.centre[0] = b.lo.x;
							cell.centre[1] = b.lo.y;
							cell.centre[2] = b.lo.z;
							cell.centre[3] = b.hi.x;
							cell.depth[0] = b.hi.y;
							cell.depth[1] = b.hi.z;
							cell.depth[2] = b.exists ? 1.0f : 0.0f;
							cell.depth[3] = b.follow_base;
							cells.push_back(cell);
						}
					}
				}
			}
		}
	};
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
		if (!world.biomes_on()) {
			tables(world, g, lo, hi);
		} else {
			// Each biome that has any weight in it: its own tables, after the blocks.
			int single = -1;
			const uint32_t mask = world.biomes_near((float)lo.x, (float)lo.z, (float)hi.x, (float)hi.z, 0.0f, single);
			g.misc[2] = (int32_t)(blocks.size() + subs.size());
			g.misc[3] = 0;
			for (int bi = 0; bi < world.biome_count(); bi++) {
				if ((mask & (1u << bi)) == 0) {
					continue;
				}
				GpuGenBlock sb;
				memset(&sb, 0, sizeof(sb));
				memcpy(sb.storage, g.storage, sizeof(sb.storage));
				memcpy(sb.world, g.world, sizeof(sb.world));
				tables(world.biome_world(bi), sb, lo, hi);
				sb.misc[2] = bi;
				sb.misc[3] = -1;
				subs.push_back(sb);
				g.misc[3]++;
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
				it.lo[3] = (float)world.feature_shape_index(p_instance.shape, s); // (its copy for this level)
				it.hi[0] = p_instance.hi.x;
				it.hi[1] = p_instance.hi.y;
				it.hi[2] = p_instance.hi.z;
				lists.push_back((int32_t)instances.size());
				instances.push_back(it);
			}
		}
		g.misc[0] = (int32_t)lists.size() - g.cell_n[3];
	}
	blocks.insert(blocks.end(), subs.begin(), subs.end());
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
	grow(gen_column_buffer, gen_column_capacity, std::max<int64_t>((int64_t)column_owners.size(), 1) * 256 * 16);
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
		if (!read_image) {
			uniforms.push_back(samplers);
		}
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
