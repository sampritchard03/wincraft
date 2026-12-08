#include "voxel_world.h"

#include <algorithm>
#include <cmath>

// Biomes: regions of the world generated with settings of their own (each a
// VoxelWorld of its own, configured but never opened: a generator), blended
// across their borders. clip_generate.cpp follows this step by step on the
// GPU (biome_mix(), blended_heights(), biome_combine()): keep them alike.
//
// Where they meet, the terrain biomes share one ground height (their raw
// and terraced heights, weighted), so the ground slopes from one to the
// other rather than stepping where their weights cross; each then adds its
// own overhangs, tunnels, structures and blocks onto it, and those
// densities are weighted together. Other kinds of world weight their
// densities alone (their shapes fade into each other).
//
// The weighted density's distance: clamped to DENSITY_CLAMP before
// weighting (the same at every level), divided by how fast it can change
// (each density's 1.5, plus the weights' own change times how far apart the
// densities are), or where they all agree (all solid or all air), the
// nearest of their own distances, as far as no other biome comes in.

namespace godot {

namespace {

// (support_hash(), support_random(): the same as voxel_world.cpp's, and the GPU's.)
uint32_t biome_hash(uint32_t p_a, uint32_t p_b, uint32_t p_c) {
	uint32_t h = p_a * 0x8da6b343u ^ p_b * 0xd8163841u ^ p_c * 0xcb1ab31fu;
	h ^= h >> 16;
	h *= 0x7feb352du;
	h ^= h >> 15;
	h *= 0x846ca68bu;
	h ^= h >> 16;
	return h;
}

float biome_random(uint32_t p_h) {
	return (float)(p_h >> 8) * (1.0f / 16777216.0f);
}

float smooth_weight(float p_t) {
	const float t = std::clamp(p_t, 0.0f, 1.0f);
	return t * t * (3.0f - 2.0f * t);
}

// Per place: the nearest biome, and every biome's distance (in the
// layout's space) to the nearest border with the nearest's region.
struct BiomeScan {
	int nearest = 0;
	float e[VoxelWorld::MAX_BIOMES];
};

constexpr float WARP_OFFSET_X = 31.7f, WARP_OFFSET_Z = 57.3f, HEAT_OFFSET = 13.1f, WET_OFFSET = 71.9f;
constexpr int BIOME_OCTAVES = 2;
constexpr float BIOME_RING = DENSITY_CLAMP + 1.0f;

} // namespace

void VoxelWorld::configure_biomes(const IslandSettings &p_given) {
	biome_layout = BiomeLayout();
	const int n = std::min((int)biome_specs.size(), MAX_BIOMES - 1);
	if (n <= 0) {
		return;
	}
	while ((int)biome_subs.size() < n) {
		biome_subs.push_back(std::make_unique<VoxelWorld>());
	}
	for (int k = 0; k < n; k++) {
		IslandSettings b = p_given;
		settings_from_dict(biome_specs[k], b);
		IslandSettings::copy_world_wide(p_given, b);
		VoxelWorld &sub = *biome_subs[k];
		sub.biome_specs.clear();
		sub.biome_parent = this;
		sub.biome_index = k + 1;
		sub.configure(b);
		sub.chunk_counts = Vector3i(sub.settings.world_size / CHUNK, sub.settings.world_height / CHUNK, sub.settings.world_size / CHUNK);
		sub.column_cache.clear();
	}
	const IslandSettings &s = settings;
	BiomeLayout &l = biome_layout;
	l.count = n + 1;
	l.mode = s.biome_mode;
	// How common: summed, the last exactly 1.
	float total = 0.0f;
	for (int i = 0; i < l.count; i++) {
		total += biome_world(i).settings.biome_weight;
	}
	float sum = 0.0f;
	for (int i = 0; i < l.count; i++) {
		sum += total > 0.0f ? biome_world(i).settings.biome_weight : 1.0f;
		l.cumulative[i] = sum / (total > 0.0f ? total : (float)l.count);
		l.heat[i] = (biome_world(i).settings.biome_heat - 0.5f) * 1.2f;
		l.wet[i] = (biome_world(i).settings.biome_wet - 0.5f) * 1.2f;
	}
	l.cumulative[l.count - 1] = 1.0f;
	l.salt = (uint32_t)s.seed ^ 0xB10E5u;
	// (A 2-octave fbm changes at most about 2.5 per wavelength, both together.)
	if (l.mode == 0) {
		l.cells = std::max(1, (int)std::lround((float)s.world_size / s.biome_size));
		l.cell = (float)s.world_size / (float)l.cells;
		l.warp = s.biome_warp * l.cell;
		l.warp_wavelength = 0.5f * l.cell;
		l.lipschitz = 1.0f + l.warp * 2.5f / l.warp_wavelength;
		l.blend = std::min(s.biome_blend, 0.25f * l.cell);
		// (Squares two or more away from the 5 x 5 looked at: their borders
		// with the nearest at least this far.)
		l.far_out = 0.6f * l.cell;
	} else {
		l.climate_wavelength = s.biome_climate_size;
		l.lipschitz = 2.5f / l.climate_wavelength;
		l.blend = s.biome_blend / l.climate_wavelength;
		l.far_out = 1e30f;
	}
	// The weights: the nearest's 1, each other's smooth_weight(1 - e / blend)
	// (slope at most 1.5 / blend per unit of e), normalised (at most twice
	// the sum), with up to MAX_MIX - 1 others.
	l.gradient = 2.0f * (float)(MAX_MIX - 1) * 1.5f * l.lipschitz / l.blend;
	// Structures: each wholly its centre's biome's, added after the
	// blending, from every biome with them whose structures may reach.
	l.reach = 0.0f;
	l.structure_biomes = 0;
	for (int i = 0; i < l.count; i++) {
		const IslandSettings &bs = biome_world(i).settings;
		if (bs.structures_on()) {
			l.structure_biomes |= 1u << i;
			l.reach = std::max(l.reach, bs.structure_reach() + DENSITY_CLAMP + 1.0f);
		}
	}
}

namespace {

// The layout's scan at a place (x and z wrapped or not: the noise and the
// squares tile).
template <typename Fbm>
void scan_biomes(const VoxelWorld::BiomeLayout &l, float p_x, float p_z, Fbm p_fbm, BiomeScan &r_scan) {
	for (int i = 0; i < l.count; i++) {
		r_scan.e[i] = 1e30f;
	}
	if (l.mode == 0) {
		const float wx = p_x + l.warp * p_fbm(p_x, p_z, l.warp_wavelength, WARP_OFFSET_X);
		const float wz = p_z + l.warp * p_fbm(p_x, p_z, l.warp_wavelength, WARP_OFFSET_Z);
		const int gx = (int)std::floor(wx / l.cell), gz = (int)std::floor(wz / l.cell);
		float px[25], pz[25], d2[25];
		int biome[25];
		int nearest = 0;
		for (int j = 0; j < 5; j++) {
			for (int i = 0; i < 5; i++) {
				const int k = j * 5 + i;
				const int cx = gx + i - 2, cz = gz + j - 2;
				const uint32_t h = biome_hash((uint32_t)(((cx % l.cells) + l.cells) % l.cells), (uint32_t)(((cz % l.cells) + l.cells) % l.cells), l.salt);
				px[k] = ((float)cx + 0.25f + 0.5f * biome_random(biome_hash(h, 1u, 0u))) * l.cell;
				pz[k] = ((float)cz + 0.25f + 0.5f * biome_random(biome_hash(h, 2u, 0u))) * l.cell;
				const float pick = biome_random(biome_hash(h, 3u, 0u));
				int b = l.count - 1;
				for (int q = 0; q < l.count; q++) {
					if (pick < l.cumulative[q]) {
						b = q;
						break;
					}
				}
				biome[k] = b;
				const float dx = px[k] - wx, dz = pz[k] - wz;
				d2[k] = dx * dx + dz * dz;
				if (d2[k] < d2[nearest]) {
					nearest = k;
				}
			}
		}
		// e: half of how much farther the biome's nearest point is than the
		// nearest of all (continuous, and changing at most 1 a unit: about the
		// distance to the border).
		r_scan.nearest = biome[nearest];
		const float d_near = std::sqrt(d2[nearest]);
		for (int k = 0; k < 25; k++) {
			const float e = 0.5f * (std::sqrt(d2[k]) - d_near);
			r_scan.e[biome[k]] = std::min(r_scan.e[biome[k]], e);
		}
	} else {
		const float heat = p_fbm(p_x, p_z, l.climate_wavelength, HEAT_OFFSET);
		const float wet = p_fbm(p_x, p_z, l.climate_wavelength, WET_OFFSET);
		float d2[VoxelWorld::MAX_BIOMES];
		int nearest = 0;
		for (int i = 0; i < l.count; i++) {
			const float dx = l.heat[i] - heat, dz = l.wet[i] - wet;
			d2[i] = dx * dx + dz * dz;
			if (d2[i] < d2[nearest]) {
				nearest = i;
			}
		}
		r_scan.nearest = nearest;
		const float d_near = std::sqrt(d2[nearest]);
		for (int i = 0; i < l.count; i++) {
			r_scan.e[i] = 0.5f * (std::sqrt(d2[i]) - d_near);
		}
	}
}

} // namespace

void VoxelWorld::biome_mix(float p_x, float p_z, BiomeMix &r_mix) const {
	const BiomeLayout &l = biome_layout;
	r_mix = BiomeMix();
	if (l.count <= 1) {
		return;
	}
	BiomeScan scan;
	scan_biomes(l, p_x, p_z, [this](float x, float z, float wavelength, float offset) { return tiled_fbm(x, z, wavelength, BIOME_OCTAVES, offset); }, scan);
	// In the mix: those with weight, and (weightless) those within
	// BIOME_RING voxels of having some, so the distances beside them know
	// their ground before it counts (not jumping as they come in).
	float raw[MAX_BIOMES];
	bool in[MAX_BIOMES];
	int count = 0;
	for (int i = 0; i < l.count; i++) {
		raw[i] = i == scan.nearest ? 1.0f : (scan.e[i] < l.blend ? smooth_weight(1.0f - scan.e[i] / l.blend) : 0.0f);
		in[i] = raw[i] > 0.0f || scan.e[i] < l.blend + BIOME_RING * l.lipschitz;
		count += in[i] ? 1 : 0;
	}
	// (More than MAX_MIX: the farthest weightless ones dropped, then the least.)
	while (count > MAX_MIX) {
		int drop = -1;
		for (int i = 0; i < l.count; i++) {
			if (!in[i] || i == scan.nearest) {
				continue;
			}
			if (drop < 0 || (raw[i] == 0.0f && (raw[drop] > 0.0f || scan.e[i] > scan.e[drop])) || (raw[drop] > 0.0f && raw[i] > 0.0f && raw[i] < raw[drop])) {
				drop = i;
			}
		}
		in[drop] = false;
		raw[drop] = 0.0f;
		count--;
	}
	float out = (l.far_out - l.blend) / l.lipschitz;
	float total = 0.0f;
	for (int i = 0; i < l.count; i++) {
		if (!in[i] && scan.e[i] < 1e29f) {
			out = std::min(out, (scan.e[i] - l.blend) / l.lipschitz);
		}
		total += raw[i];
	}
	r_mix.n = 0;
	for (int i = 0; i < l.count; i++) {
		if (in[i]) {
			r_mix.id[r_mix.n] = i;
			r_mix.w[r_mix.n] = raw[i] / total;
			r_mix.n++;
		}
	}
	r_mix.out = std::max(out, 0.0f);
	r_mix.structures = 0;
	for (int i = 0; i < l.count; i++) {
		if ((l.structure_biomes & (1u << i)) && (i == scan.nearest || scan.e[i] < l.blend + (BIOME_RING + l.reach) * l.lipschitz)) {
			r_mix.structures |= 1u << i;
		}
	}
}

int VoxelWorld::biome_at(float p_x, float p_z) const {
	BiomeMix mix;
	biome_mix(p_x, p_z, mix);
	int best = 0;
	for (int i = 1; i < mix.n; i++) {
		if (mix.w[i] > mix.w[best]) {
			best = i;
		}
	}
	return mix.id[best];
}

uint32_t VoxelWorld::biomes_near(float p_x0, float p_z0, float p_x1, float p_z1, float p_margin, int &r_single) const {
	const BiomeLayout &l = biome_layout;
	r_single = -1;
	if (l.count <= 1) {
		r_single = 0;
		return 1u;
	}
	// Samples at most 16 apart; anything between is within r of one (and a
	// voxel more: the columns' slopes look one beyond).
	const int nx = std::max(1, (int)std::ceil((p_x1 - p_x0) / 16.0f)), nz = std::max(1, (int)std::ceil((p_z1 - p_z0) / 16.0f));
	const float sx = (p_x1 - p_x0) / (float)nx, sz = (p_z1 - p_z0) / (float)nz;
	const float r = 0.5f * std::sqrt(sx * sx + sz * sz) + 1.5f;
	uint32_t mask = 0;
	int single = -2;
	for (int j = 0; j <= nz; j++) {
		for (int i = 0; i <= nx; i++) {
			BiomeScan scan;
			scan_biomes(l, p_x0 + sx * (float)i, p_z0 + sz * (float)j, [this](float x, float z, float wavelength, float offset) { return tiled_fbm(x, z, wavelength, BIOME_OCTAVES, offset); }, scan);
			mask |= 1u << scan.nearest;
			float out = (l.far_out - l.blend) / l.lipschitz;
			for (int b = 0; b < l.count; b++) {
				if (b == scan.nearest) {
					continue;
				}
				// (Its border's e moves at most lipschitz a voxel; twice that,
				// as the nearest square may change on the way.)
				const float reach = (l.structure_biomes & (1u << b)) ? l.reach : 0.0f;
				if (scan.e[b] < l.blend + (BIOME_RING + reach) * l.lipschitz + 2.0f * l.lipschitz * r) {
					mask |= 1u << b;
				}
				out = std::min(out, (scan.e[b] - l.blend) / l.lipschitz);
			}
			if (single == -2) {
				single = scan.nearest;
			}
			if (single != scan.nearest || out < p_margin + 2.0f * r) {
				single = -1;
			}
		}
	}
	r_single = single;
	return mask;
}

float VoxelWorld::biome_combine(const BiomeMix &p_mix, const float *p_density, const MaterialId *p_materials, int x, int y, int z, MaterialId *r_material, int *r_pick) const {
	const BiomeLayout &l = biome_layout;
	float f = 0.0f, lo = 1e30f, hi = -1e30f, nearest = 1e30f;
	bool solid = true, air = true;
	for (int i = 0; i < p_mix.n; i++) {
		const float d = p_density[i];
		const float c = std::clamp(d, -DENSITY_CLAMP, DENSITY_CLAMP);
		f = i == 0 ? p_mix.w[i] * c : f + p_mix.w[i] * c;
		lo = std::min(lo, c);
		hi = std::max(hi, c);
		solid = solid && d > 0.0f;
		air = air && d < 0.0f;
		nearest = std::min(nearest, std::abs(d));
	}
	const float af = std::abs(f);
	float est = af / (1.0f + l.gradient * ((hi - lo) + 3.0f * af) / 1.5f);
	if (solid || air) {
		est = std::max(est, std::min(nearest, p_mix.out));
	}
	if (r_material != nullptr) {
		int pick = 0;
		if (p_mix.n > 1) {
			// Raggedly between: a biome's block in proportion to its weight.
			const float h = biome_random(biome_hash((uint32_t)(x >> 1), (uint32_t)(y >> 1), (uint32_t)(z >> 1) ^ l.salt));
			float sum = 0.0f;
			bool picked = false;
			for (int i = 0; i < p_mix.n; i++) {
				if (p_mix.w[i] <= 0.0f) {
					continue;
				}
				sum += p_mix.w[i];
				if (!picked) {
					pick = i; // (the last with weight, if rounding leaves h past the sum)
				}
				if (!picked && h < sum) {
					picked = true;
				}
			}
		}
		*r_material = p_materials[pick];
		if (r_pick != nullptr) {
			*r_pick = p_mix.id[pick];
		}
	}
	return f >= 0.0f ? est : -est;
}

void VoxelWorld::blended_heights(float p_x, float p_z, float &r_raw, float &r_terraced) const {
	BiomeMix mix;
	biome_mix(p_x, p_z, mix);
	for (int i = 0; i < mix.n; i++) {
		const VoxelWorld &g = biome_world(mix.id[i]);
		const float raw = g.terrain_raw_height(p_x, p_z);
		const float terraced = g.terrace(raw);
		r_raw = i == 0 ? mix.w[i] * raw : r_raw + mix.w[i] * raw;
		r_terraced = i == 0 ? mix.w[i] * terraced : r_terraced + mix.w[i] * terraced;
	}
}

void VoxelWorld::biome_point(int x, int z, BiomeMix &r_mix, TerrainColumn *r_column) const {
	struct Entry {
		const VoxelWorld *world = nullptr;
		uint32_t version = 0;
		int x = 0, z = 0;
		BiomeMix mix;
		TerrainColumn column;
	};
	constexpr int SLOTS = 4096;
	thread_local Entry cache[SLOTS];
	Entry &e = cache[((uint32_t)x * 73856093u ^ (uint32_t)z * 83492791u ^ 0x5bd1e995u) & (SLOTS - 1)];
	if (!(e.world == this && e.version == settings_version && e.x == x && e.z == z)) {
		const float fx = (float)x, fz = (float)z;
		biome_mix(fx, fz, e.mix);
		if (settings.world_type == WORLD_TERRAIN) {
			// As terrain_column(), of the blended heights.
			float r0, t0, rx1, tx1, rx0, tx0, rz1, tz1, rz0, tz0;
			blended_heights(fx, fz, r0, t0);
			blended_heights(fx + 1.0f, fz, rx1, tx1);
			blended_heights(fx - 1.0f, fz, rx0, tx0);
			blended_heights(fx, fz + 1.0f, rz1, tz1);
			blended_heights(fx, fz - 1.0f, rz0, tz0);
			TerrainColumn &c = e.column;
			c.height = t0;
			const float gx = (tx1 - tx0) * 0.5f;
			const float gz = (tz1 - tz0) * 0.5f;
			c.slope = std::sqrt(gx * gx + gz * gz);
			c.raw = r0;
			const float rgx = (rx1 - rx0) * 0.5f, rgz = (rz1 - rz0) * 0.5f;
			c.raw_slope = std::sqrt(rgx * rgx + rgz * rgz);
		}
		e.world = this;
		e.version = settings_version;
		e.x = x;
		e.z = z;
	}
	r_mix = e.mix;
	if (r_column != nullptr) {
		*r_column = e.column;
	}
}

float VoxelWorld::terrain_ground(int x, int y, int z, const TerrainColumn &p_column, float p_accuracy, int p_spacing, MaterialId *r_material, bool p_shortcuts) const {
	// As generate_ground_self() (a terrain world), with the column given.
	if (y >= y_max()) {
		const float edge = terrain_ground(x, y_max() - 1, z, p_column, p_accuracy, p_spacing, r_material, p_shortcuts);
		return std::min(edge, 0.5f) - (float)(y - (y_max() - 1));
	}
	if (y < y_min()) {
		const float edge = terrain_ground(x, y_min(), z, p_column, p_accuracy, p_spacing, r_material, p_shortcuts);
		const float beyond = (float)(y_min() - y);
		return edge > 0.0f ? edge + beyond : edge - beyond;
	}
	const float fy = (float)y;
	float d;
	const float top = terrain_top(), floor_y = terrain_bottom() - settings.cave_depth;
	if (p_shortcuts && fy > top + p_accuracy) {
		*r_material = (MaterialId)settings.surface_material;
		d = -(fy - top);
	} else if (p_shortcuts && fy < floor_y - p_accuracy) {
		*r_material = (MaterialId)settings.rock_at(fy);
		d = floor_y - fy;
	} else {
		d = generate_terrain_at(x, y, z, p_column, p_accuracy, p_spacing, r_material);
	}
	d = add_clouds(x, y, z, d, p_accuracy, p_spacing, r_material);
	// (Structures, then the depth blocks: generate_biomes(), after the blend.)
	return add_floor(x, y, z, d, r_material);
}

float VoxelWorld::generate_biomes(int x, int y, int z, int p_octaves, float p_accuracy, int p_spacing, MaterialId *r_material) const {
	(void)p_octaves;
	x = wrap_xz(x);
	z = wrap_xz(z);
	const bool terrain = settings.world_type == WORLD_TERRAIN;
	BiomeMix mix;
	TerrainColumn column;
	biome_point(x, z, mix, terrain ? &column : nullptr);
	float d[MAX_MIX];
	MaterialId m[MAX_MIX];
	for (int i = 0; i < mix.n; i++) {
		const VoxelWorld &g = biome_world(mix.id[i]);
		m[i] = MAT_STONE;
		d[i] = terrain ? g.terrain_ground(x, y, z, column, p_accuracy, p_spacing, &m[i], mix.n == 1)
					   : g.generate_ground_self(x, y, z, g.settings.octaves, p_accuracy, p_spacing, &m[i]);
	}
	if (!terrain) {
		return biome_combine(mix, d, m, x, y, z, r_material);
	}
	MaterialId material = MAT_STONE;
	int pick = mix.id[0];
	float f = biome_combine(mix, d, m, x, y, z, &material, &pick);
	// Each biome's structures that may reach (each wholly its centre's
	// biome's: not blended); then the depth blocks, of the biome whose
	// block it is.
	for (int b = 0; b < biome_layout.count; b++) {
		if (mix.structures & (1u << b)) {
			MaterialId sm = material;
			f = biome_world(b).add_structures(x, y, z, f, p_accuracy, &sm, column.height, column.slope);
			if (sm != material) {
				material = sm;
				pick = b;
			}
		}
	}
	const VoxelWorld &owner = biome_world(pick);
	if (owner.settings.depth_blocks_on) {
		material = owner.depth_block(x, y, z, material);
	}
	material = owner.add_ores(x, y, z, material);
	if (r_material != nullptr) {
		*r_material = material;
	}
	return f;
}

void VoxelWorld::generated_chunk(const Vector3i &p_chunk, const ColumnInfo *p_info, Chunk &r_made) const {
	(void)p_info;
	if (!biomes_on()) {
		generate_chunk(p_chunk, r_made);
		return;
	}
	const Vector3i w = wrap_chunk(p_chunk) * CHUNK;
	int single = -1;
	biomes_near((float)w.x, (float)w.z, (float)(w.x + CHUNK - 1), (float)(w.z + CHUNK - 1), DENSITY_CLAMP + 1.0f + biome_layout.reach, single);
	if (single >= 0) {
		// All one biome, far enough from any other: as it generates alone
		// (but for this world's features).
		const VoxelWorld &g = biome_world(single);
		if (settings.world_type == WORLD_TERRAIN) {
			// (Its columns' info, per thread: workers make chunks side by side.)
			struct Slot {
				const VoxelWorld *world = nullptr;
				uint32_t version = 0;
				int cx = 0, cz = 0;
				ColumnInfo info;
			};
			thread_local Slot slots[8];
			const int cx = w.x / CHUNK, cz = w.z / CHUNK;
			Slot &slot = slots[((uint32_t)cx * 31u + (uint32_t)cz) & 7u];
			if (!(slot.world == &g && slot.version == g.settings_version && slot.cx == cx && slot.cz == cz)) {
				g.column_info(cx, cz, slot.info);
				slot.world = &g;
				slot.version = g.settings_version;
				slot.cx = cx;
				slot.cz = cz;
			}
			g.generate_terrain_chunk(p_chunk, slot.info, r_made, this);
		} else {
			g.generate_chunk(p_chunk, r_made, this);
		}
		return;
	}
	// Where they blend: every point.
	generate_chunk(p_chunk, r_made);
}

} // namespace godot
