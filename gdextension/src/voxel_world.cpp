#include "voxel_world.h"

#include "parallel.h"

#include <godot_cpp/classes/config_file.hpp>
#include <godot_cpp/classes/dir_access.hpp>
#include <godot_cpp/classes/file_access.hpp>
#include <godot_cpp/classes/project_settings.hpp>
#include <godot_cpp/variant/packed_byte_array.hpp>
#include <godot_cpp/variant/packed_string_array.hpp>

#include <algorithm>
#include <cstring>

using namespace godot;

const char *const godot::MATERIAL_NAMES[MATERIAL_COUNT] = {
	"grass", "dirt", "stone", "sand", "wood", "cobblestone", "cloth", "sponge", "star", "sky", "chiggin", "flesh",
	"crystal", "heated_crystal", "superheated_crystal", "checkerboard", "white_bricks", "black_bricks", "log", "leaves",
	"coal", "raw_iron", "raw_gold", "slime"
};

namespace {

constexpr uint32_t REGION_MAGIC_1 = 0x31524357; // "WCR1": densities only
constexpr uint32_t REGION_MAGIC_2 = 0x32524357; // "WCR2": densities, then 4-bit materials packed two per byte
constexpr uint32_t REGION_MAGIC_3 = 0x33524357; // "WCR3": densities, then 16-bit materials (little-endian), with water
constexpr uint32_t REGION_MAGIC_4 = 0x34524357; // "WCR4": densities, then 16-bit materials (little-endian)
constexpr uint32_t REGION_MAGIC_5 = 0x35524357; // "WCR5": the same, the mips' materials by the surface round them (update_mips())
constexpr uint32_t REGION_MAGIC = 0x36524357; // "WCR6": the same, thin shapes kept in the mips (update_mips())
constexpr int SETTINGS_FORMAT = 4; // wrapping worlds; 2 and 3 were endless
constexpr FileAccess::CompressionMode COMPRESSION = FileAccess::COMPRESSION_ZSTD;
// Terrain version 2: how deep the sea basins sink, in terrain heights.

void put_u32(PackedByteArray &r_out, uint32_t p_value) {
	for (int i = 0; i < 4; i++) {
		r_out.push_back((uint8_t)(p_value >> (8 * i)));
	}
}

// Version 2 materials: 4 bits each, two per byte, low nibble first.
void unpack_nibbles(const uint8_t *p_in, size_t p_count, MaterialId *r_out) {
	for (size_t i = 0; i < p_count; i++) {
		r_out[i] = (p_in[i / 2] >> ((i & 1) * 4)) & 0x0F;
	}
}

void unpack_materials(const uint8_t *p_in, size_t p_count, MaterialId *r_out) {
	for (size_t i = 0; i < p_count; i++) {
		r_out[i] = (MaterialId)(p_in[2 * i] | p_in[2 * i + 1] << 8);
	}
}

// A chunk's (or mip set's) densities followed by its materials, 2 bytes each.
PackedByteArray chunk_bytes(const int8_t *p_density, const MaterialId *p_materials, size_t p_count) {
	PackedByteArray bytes;
	bytes.resize((int64_t)(p_count * 3));
	uint8_t *out = bytes.ptrw();
	std::memcpy(out, p_density, p_count);
	for (size_t i = 0; i < p_count; i++) {
		out[p_count + 2 * i] = (uint8_t)(p_materials[i] & 0xFF);
		out[p_count + 2 * i + 1] = (uint8_t)(p_materials[i] >> 8);
	}
	return bytes;
}

// Bytes of p_count points as region version p_version stores them.
size_t chunk_bytes_size(size_t p_count, int p_version) {
	return p_version >= 3 ? p_count * 3 : (p_version == 2 ? p_count + (p_count + 1) / 2 : p_count);
}

// Versions 2 and 3 had a water material (id 4, the blocks after it one
// higher) and, in 3, water in open space (ids 0xFFF0 and up): stone, the
// same blocks renumbered, and dry ground (sand, as it was the sea floor).
MaterialId upgrade_material(MaterialId p_old) {
	if (p_old >= 0xFFF0) {
		return MAT_SAND;
	}
	if (p_old == 4) {
		return MAT_STONE;
	}
	return p_old > 4 && p_old < 9 ? p_old - 1 : p_old;
}

// Materials of p_count points stored after their densities in p_data.
void read_stored_materials(const uint8_t *p_data, size_t p_count, int p_version, MaterialId *r_out) {
	if (p_version >= 3) {
		unpack_materials(p_data + p_count, p_count, r_out);
	} else {
		unpack_nibbles(p_data + p_count, p_count, r_out);
	}
	if (p_version < 4) {
		for (size_t i = 0; i < p_count; i++) {
			r_out[i] = upgrade_material(r_out[i]);
		}
	}
}

uint32_t get_u32(const uint8_t *p_data) {
	return (uint32_t)p_data[0] | (uint32_t)p_data[1] << 8 | (uint32_t)p_data[2] << 16 | (uint32_t)p_data[3] << 24;
}

// Chebyshev distance from a point to a box.
float box_distance(const Vector3 &p_point, const Vector3 &p_lo, const Vector3 &p_hi) {
	float d = 0.0f;
	for (int a = 0; a < 3; a++) {
		d = std::max({ d, p_lo[a] - p_point[a], p_point[a] - p_hi[a] });
	}
	return d;
}

} // namespace

Vector3i VoxelWorld::chunk_of(int x, int y, int z) {
	return Vector3i(floor_div(x, CHUNK), floor_div(y, CHUNK), floor_div(z, CHUNK));
}

Vector3i VoxelWorld::region_of(const Vector3i &p_chunk) {
	return Vector3i(floor_div(p_chunk.x, REGION), floor_div(p_chunk.y, REGION), floor_div(p_chunk.z, REGION));
}

int VoxelWorld::mip_offset(int p_mip) {
	int offset = 0;
	for (int m = 1; m < p_mip; m++) {
		const int n = CHUNK >> m;
		offset += n * n * n;
	}
	return offset;
}

// --- Generation --------------------------------------------------------------

namespace {

uint64_t mix64(uint64_t &r_state) {
	uint64_t z = (r_state += 0x9E3779B97F4A7C15ull);
	z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9ull;
	z = (z ^ (z >> 27)) * 0x94D049BB133111EBull;
	return z ^ (z >> 31);
}

} // namespace

void VoxelWorld::configure(const IslandSettings &p_settings) {
	settings = p_settings;
	IslandSettings &s = settings;
	// Powers of two (wrapping is a mask, and island cells and noise
	// periods have to divide the world), whole chunks tall.
	auto power_of_two = [](int p_value, int p_lo, int p_hi) {
		int v = p_lo;
		while (v * 2 <= std::min(p_value, p_hi)) {
			v *= 2;
		}
		return v;
	};
	s.world_size = power_of_two(s.world_size, 256, 16384);
	s.world_height = std::clamp(s.world_height / CHUNK * CHUNK, 2 * CHUNK, 4096);
	s.octaves = std::clamp(s.octaves, 0, 8);
	s.cell_size = power_of_two(s.cell_size, 32, std::min(s.world_size, s.world_height));
	s.detail = std::max(s.detail, 0.0f);
	s.island_chance = std::clamp(s.island_chance, 0.0f, 1.0f);
	margin = s.detail + 4.0f;
	// An island (with its rocky detail) must fit inside its cell, margin included.
	const float room = s.cell_size * 0.5f - margin - s.detail - 1.0f;
	s.max_radius = std::clamp(s.max_radius, 1.0f, std::max(room, 1.0f));
	s.min_radius = std::clamp(s.min_radius, 1.0f, s.max_radius);
	s.world_type = std::clamp(s.world_type, (int)WORLD_ISLANDS, (int)WORLD_CAVES);
	const float half = s.world_height * 0.5f;
	// Where the ground sits (ground worlds): the room above and below it.
	s.ground_level = std::clamp(s.ground_level, -0.8f, 0.8f);
	const float offset = s.world_type == WORLD_TERRAIN ? std::round(s.ground_level * half) : 0.0f;
	const float room_up = half - offset, room_down = half + offset;
	s.ground_offset = 0.0f;
	s.overhang = std::clamp(s.overhang, 0.0f, 40.0f);
	s.overhang_size = std::clamp(s.overhang_size, 4.0f, 256.0f);
	s.cave_width = std::clamp(s.cave_width, 0.005f, 0.6f);
	s.cave_size = std::clamp(s.cave_size, 8.0f, 400.0f);
	s.cave_entrances = std::clamp(s.cave_entrances, 0.0f, 1.0f);
	s.cave_depth = std::clamp(s.cave_depth, 10.0f, std::max(room_down - 60.0f, 10.0f));
	s.terrace_height = std::clamp(s.terrace_height, 0.0f, 200.0f);
	s.terrace_sharpness = std::clamp(s.terrace_sharpness, 0.0f, 0.8f);
	s.warp_amount = std::clamp(s.warp_amount, 0.0f, 400.0f);
	s.warp_size = std::clamp(s.warp_size, 16.0f, 4096.0f);
	// No more than its size: stronger, the ground folds over within a voxel or
	// two, finer than its slope (and so its distance) can follow.
	s.warp_amount = std::min(s.warp_amount, s.warp_size);
	s.cloud_layers = std::clamp(s.cloud_layers, s.world_type == WORLD_CLOUDS ? 1 : 0, 4);
	s.cloud_thickness = std::clamp(s.cloud_thickness, 2.0f, 200.0f);
	s.cloud_size = std::clamp(s.cloud_size, 32.0f, 4096.0f);
	s.cloud_coverage = std::clamp(s.cloud_coverage, 0.0f, 1.0f);
	s.cloud_flatness = std::clamp(s.cloud_flatness, 0.0f, 1.0f);
	s.cloud_puffiness = std::clamp(s.cloud_puffiness, 0.0f, 40.0f);
	s.cloud_puff_size = std::clamp(s.cloud_puff_size, 4.0f, 200.0f);
	s.cloud_layer_gap = std::clamp(s.cloud_layer_gap, 16.0f, 1000.0f);
	s.cloud_altitude = std::clamp(s.cloud_altitude, -half + 32.0f, half - 32.0f);
	s.cavern_size = std::clamp(s.cavern_size, 16.0f, 1000.0f);
	s.cavern_openness = std::clamp(s.cavern_openness, 0.0f, 1.0f);
	s.cavern_stretch = std::clamp(s.cavern_stretch, 0.2f, 4.0f);
	s.cloud_block_on = s.cloud_block_on != 0 ? 1 : 0;
	s.support_amount = std::clamp(s.support_amount, 0.0f, 1.0f);
	s.support_width = std::clamp(s.support_width, 1.0f, 200.0f);
	s.support_spacing = std::clamp(s.support_spacing, 32.0f, 4096.0f);
	s.support_flare = std::clamp(s.support_flare, 0.0f, 3.0f);
	s.depth_fill = std::clamp(s.depth_fill, 0.0f, 1.0f);
	s.depth_stretch = std::clamp(s.depth_stretch, 0.0f, 4.0f);
	s.depth_melt = std::clamp(s.depth_melt, 0.0f, 1.0f);
	s.depth_blocks_on = s.depth_blocks_on != 0 ? 1 : 0;
	s.ores_on = s.ores_on != 0 ? 1 : 0;
	for (float *size : { &s.coal_size, &s.iron_size, &s.gold_size }) {
		*size = std::clamp(*size, 0.5f, 8.0f);
	}
	for (float *amount : { &s.coal_amount, &s.iron_amount, &s.gold_amount }) {
		*amount = std::clamp(*amount, 0.0f, 1.0f);
	}
	for (float *spacing : { &s.coal_spacing, &s.iron_spacing, &s.gold_spacing }) {
		*spacing = std::clamp(*spacing, 4.0f, 256.0f);
	}
	s.floor_on = s.floor_on != 0 ? 1 : 0;
	s.floor_bump_size = std::clamp(s.floor_bump_size, 8.0f, 2000.0f);
	s.floor_bumps = std::clamp(s.floor_bumps, 0.0f, 400.0f);
	s.floor_height = std::clamp(s.floor_height, 0.0f, half);
	s.monolith_amount = std::clamp(s.monolith_amount, 0.0f, 1.0f);
	s.monolith_spacing = std::clamp(s.monolith_spacing, 32.0f, 4096.0f);
	s.monolith_width = std::clamp(s.monolith_width, 2.0f, 1000.0f);
	s.monolith_height = std::clamp(s.monolith_height, 1.0f, 2000.0f);
	s.maze_amount = std::clamp(s.maze_amount, 0.0f, 1.0f);
	s.maze_spacing = std::clamp(s.maze_spacing, 16.0f, 4096.0f);
	s.maze_thickness = std::clamp(s.maze_thickness, 1.0f, 200.0f);
	s.maze_height = std::clamp(s.maze_height, 1.0f, 2000.0f);
	s.maze_patchiness = std::clamp(s.maze_patchiness, 0.0f, 1.0f);
	s.structure_follow = std::clamp(s.structure_follow, 0.0f, 1.0f);
	s.structure_variety = std::clamp(s.structure_variety, 0.0f, 1.0f);
	s.pit_amount = std::clamp(s.pit_amount, 0.0f, 1.0f);
	s.pit_spacing = std::clamp(s.pit_spacing, 32.0f, 4096.0f);
	s.pit_width = std::clamp(s.pit_width, 2.0f, 1000.0f);
	s.pit_length = std::clamp(s.pit_length, 2.0f, 4000.0f);
	s.pit_depth = std::clamp(s.pit_depth, 1.0f, 4000.0f);
	s.structure_block_on = s.structure_block_on != 0 ? 1 : 0;
	s.room_amount = std::clamp(s.room_amount, 0.0f, 1.0f);
	s.room_spacing = std::clamp(s.room_spacing, 32.0f, 4096.0f);
	s.room_size = std::clamp(s.room_size, 8.0f, 4000.0f);
	s.room_height = std::clamp(s.room_height, 4.0f, 1000.0f);
	s.room_levels = std::clamp(s.room_levels, 1, IslandSettings::MAX_ROOM_LEVELS);
	s.room_level_gap = std::clamp(s.room_level_gap, 8.0f, 2000.0f);
	s.room_depth = std::clamp(s.room_depth, 0.0f, 2000.0f);
	s.room_wall = std::clamp(s.room_wall, 0.0f, 100.0f);
	s.biome_mode = std::clamp(s.biome_mode, 0, 1);
	s.biome_size = std::clamp(s.biome_size, 64.0f, 8192.0f);
	s.biome_blend = std::clamp(s.biome_blend, 4.0f, 1000.0f);
	s.biome_warp = std::clamp(s.biome_warp, 0.0f, 0.5f);
	s.biome_climate_size = std::clamp(s.biome_climate_size, 128.0f, 16384.0f);
	s.biome_weight = std::clamp(s.biome_weight, 0.0f, 100.0f);
	s.biome_heat = std::clamp(s.biome_heat, 0.0f, 1.0f);
	s.biome_wet = std::clamp(s.biome_wet, 0.0f, 1.0f);
	s.hall_amount = std::clamp(s.hall_amount, 0.0f, 1.0f);
	s.hall_width = std::clamp(s.hall_width, 2.0f, 1000.0f);
	s.hall_height = std::clamp(s.hall_height, 2.0f, 1000.0f);
	s.room_block_on = s.room_block_on != 0 ? 1 : 0;
	// Terrain must fit between the limits: its top is ~2.9 heights above 6,
	// its deepest tunnels ~1.4 heights + cave_depth + 4 below.
	s.terrain_version = std::clamp(s.terrain_version, 1, 2);
	const float depth_factor = s.terrain_version >= 2 ? s.shape_dip() + s.sea_depth : s.shape_dip(); // see terrain_bottom()
	s.terrain_height = std::clamp(s.terrain_height, 1.0f, std::max(std::min((room_up - 16.0f) / 2.9f, (room_down - s.cave_depth - 10.0f) / depth_factor), 1.0f));
	s.terrain_scale = std::clamp(s.terrain_scale, 16.0f, 8192.0f);
	s.world_scale = std::clamp(s.world_scale, 0.25f, 16.0f);
	base_settings = s;
	if (s.world_scale != 1.0f) {
		// Every length times the scale, then what depends on them (fitting
		// in the cells, the height limits) again.
		const float k = s.world_scale;
		for (float *length : { &s.terrain_height, &s.terrain_scale, &s.sea_level, &s.min_radius, &s.max_radius, &s.detail,
					 &s.soil_depth, &s.shore_height, &s.band_height, &s.cave_depth, &s.cave_size, &s.overhang, &s.overhang_size,
					 &s.terrace_height, &s.warp_amount, &s.warp_size, &s.cloud_altitude, &s.cloud_layer_gap, &s.cloud_thickness,
					 &s.cloud_size, &s.cloud_puffiness, &s.cloud_puff_size, &s.cavern_size, &s.support_width, &s.support_spacing,
					 &s.floor_height, &s.floor_bumps, &s.floor_bump_size, &s.monolith_spacing, &s.monolith_width, &s.monolith_height,
					 &s.maze_spacing, &s.maze_thickness, &s.maze_height, &s.pit_spacing, &s.pit_width, &s.pit_length, &s.pit_depth,
					 &s.room_spacing, &s.room_size, &s.room_height, &s.room_level_gap, &s.room_depth, &s.room_wall, &s.hall_width, &s.hall_height, &s.biome_size, &s.biome_blend, &s.biome_climate_size }) {
			*length *= k;
		}
		s.detail_frequency /= k;
		s.cell_size = power_of_two((int)std::lround(s.cell_size * k), 32, std::min(s.world_size, s.world_height));
		margin = s.detail + 4.0f;
		const float scaled_room = s.cell_size * 0.5f - margin - s.detail - 1.0f;
		s.max_radius = std::clamp(s.max_radius, 1.0f, std::max(scaled_room, 1.0f));
		s.min_radius = std::clamp(s.min_radius, 1.0f, s.max_radius);
		s.cave_depth = std::clamp(s.cave_depth, 10.0f, std::max(room_down - 60.0f, 10.0f));
		s.cloud_altitude = std::clamp(s.cloud_altitude, -half + 32.0f, half - 32.0f);
		const float scaled_depth = s.terrain_version >= 2 ? s.shape_dip() + s.sea_depth : s.shape_dip();
		s.terrain_height = std::clamp(s.terrain_height, 1.0f, std::max(std::min((room_up - 16.0f) / 2.9f, (room_down - s.cave_depth - 10.0f) / scaled_depth), 1.0f));
	}
	// The ground moved (and its sea, and the clouds over it, with it).
	if (offset != 0.0f) {
		s.ground_offset = offset;
		s.sea_level += offset;
		s.cloud_altitude = std::clamp(s.cloud_altitude + offset, -half + 32.0f, half - 32.0f);
	}
	// Supports: squares dividing the world, each wide enough for one.
	s.support_cells = std::max(1, (int)std::lround((float)s.world_size / s.support_spacing));
	s.support_cell = (float)s.world_size / (float)s.support_cells;
	s.support_width = std::min(s.support_width, std::max(1.0f, (s.support_cell * 0.5f - 4.0f) / (1.0f + s.support_flare)));
	s.support_floor = s.world_type == WORLD_TERRAIN ? terrain_bottom() : (float)y_min();
	s.floor_height = std::min(s.floor_height, half);
	// Structures: squares dividing the world, each big enough for its one.
	{
		const float spacings[4] = { s.monolith_spacing, s.maze_spacing, s.pit_spacing, s.room_spacing };
		for (int k = 0; k < 4; k++) {
			s.structure_cells[k] = std::max(1, (int)std::lround((float)s.world_size / spacings[k]));
			s.structure_cell[k] = (float)s.world_size / (float)s.structure_cells[k];
		}
		s.monolith_width = std::min(s.monolith_width, std::max(2.0f, s.structure_cell[0] - 8.0f));
		s.maze_thickness = std::min(s.maze_thickness, std::max(1.0f, 0.5f * s.structure_cell[1]));
		s.pit_width = std::min(s.pit_width, std::max(2.0f, s.structure_cell[2] - 8.0f));
		s.pit_length = std::min(s.pit_length, std::max(2.0f, s.structure_cell[2] - 8.0f));
		// Rooms: at least 8 off their square's sides; hallways fit in them
		// (a doorway's no wider or taller than the room); levels apart.
		s.room_size = std::min(s.room_size, std::max(8.0f, s.structure_cell[3] - 16.0f));
		s.hall_width = std::min(s.hall_width, 0.5f * s.room_size);
		s.hall_height = std::min(s.hall_height, s.room_height);
		s.room_level_gap = std::max(s.room_level_gap, s.room_height + 8.0f);
		// Walls inside the margin around the rooms (where the nearest box is
		// surely among the 3x3 squares looked at) and between levels.
		s.room_wall = std::min({ s.room_wall, std::max(s.room_margin() - 1.0f, 0.0f), 0.5f * (s.room_level_gap - s.room_height) });
		s.room_base = 6.0f + s.ground_offset - s.room_depth - s.room_height;
	}
	s.floor_base = (float)y_min() + s.floor_height;
	if (s.floor_on && s.world_type != WORLD_TERRAIN) {
		// (Supports stand on it.)
		s.support_floor = std::max(s.support_floor, s.floor_base - s.floor_bumps);
	}
	noise.set_seed((uint64_t)s.seed);
	perlin.set_seed((uint64_t)s.seed);
	perlin_caves.set_seed((uint64_t)s.seed * 0x2545F4914F6CDD1Dull + 7);
	settings_version = next_settings_version();
	configure_biomes(p_settings);
	std::unique_lock<std::shared_mutex> lock(feature_lock);
	feature_regions.clear(); // (planned from the old settings)
	update_feature_reach();
}

bool VoxelWorld::island_in_cell(const Vector3i &p_cell, Island &r_island) const {
	// Cells wrap with the world (the island is placed relative to the
	// unwrapped cell asked for); none reach past the y limits.
	const int C = settings.cell_size;
	if (p_cell.y * C < y_min() || (p_cell.y + 1) * C > y_max()) {
		return false;
	}
	const int cells = settings.world_size / C;
	const int wx = ((p_cell.x % cells) + cells) % cells, wz = ((p_cell.z % cells) + cells) % cells;
	uint64_t state = (uint64_t)settings.seed * 0xD6E8FEB86659FD93ull ^ (uint64_t)(uint32_t)wx * 0x9E3779B97F4A7C15ull ^
			(uint64_t)(uint32_t)p_cell.y * 0xC2B2AE3D27D4EB4Full ^ (uint64_t)(uint32_t)wz * 0x165667B19E3779F9ull;
	auto random = [&state]() { return (float)(mix64(state) >> 40) / (float)(1 << 24); };
	if (random() >= settings.island_chance) {
		return false;
	}
	const float Cf = (float)C;
	const float R = settings.min_radius + (settings.max_radius - settings.min_radius) * random();
	const float edge = margin + settings.detail; // room kept clear around the island
	const float depth = std::min(R * (1.0f + 0.8f * random()), Cf - 2.0f * edge - 2.0f);
	auto place = [&](float p_lo, float p_hi) { // a random spot in [lo, hi] of the cell
		return p_lo <= p_hi ? p_lo + (p_hi - p_lo) * random() : (p_lo + p_hi) * 0.5f;
	};
	const Vector3 corner = Vector3(p_cell) * Cf;
	r_island.radius = R;
	r_island.depth = depth;
	r_island.centre = corner + Vector3(place(edge + R, Cf - edge - R), place(edge + depth, Cf - edge), place(edge + R, Cf - edge - R));
	return true;
}

float VoxelWorld::generate(int x, int y, int z, int p_octaves, float p_accuracy, int p_spacing, MaterialId *r_material) const {
	x = wrap_xz(x);
	z = wrap_xz(z);
	const float d = generate_ground(x, y, z, p_octaves, p_accuracy, p_spacing, r_material);
	if (feature_defs.empty() || p_spacing > FEATURE_MAX_SPACING) {
		return d;
	}
	return add_features(x, y, z, d, std::min(p_accuracy, DENSITY_CLAMP * (float)p_spacing), r_material, p_spacing);
}

float VoxelWorld::generate_ground(int x, int y, int z, int p_octaves, float p_accuracy, int p_spacing, MaterialId *r_material) const {
	if (biomes_on()) {
		return generate_biomes(x, y, z, p_octaves, p_accuracy, p_spacing, r_material);
	}
	return generate_ground_self(x, y, z, p_octaves, p_accuracy, p_spacing, r_material);
}

float VoxelWorld::generate_ground_self(int x, int y, int z, int p_octaves, float p_accuracy, int p_spacing, MaterialId *r_material) const {
	x = wrap_xz(x);
	z = wrap_xz(z);
	if (y < y_min() || y >= y_max()) {
		// Beyond the limits, continue from the edge of the world, so the
		// field stays a distance there: past the top, open air (whatever
		// reaches the top ends half a voxel above it); past the bottom, more
		// of whatever the bottom is. (A plain "this far past the limit"
		// would put a sheet of near-surface values right at it, which rays
		// draw.)
		if (y >= y_max()) {
			const float edge = generate_ground_self(x, y_max() - 1, z, p_octaves, p_accuracy, p_spacing, r_material);
			return std::min(edge, 0.5f) - (float)(y - (y_max() - 1));
		}
		const float edge = generate_ground_self(x, y_min(), z, p_octaves, p_accuracy, p_spacing, r_material);
		const float beyond = (float)(y_min() - y);
		return edge > 0.0f ? edge + beyond : edge - beyond;
	}
	float d;
	switch (settings.world_type) {
		case WORLD_TERRAIN:
			d = add_clouds(x, y, z, generate_terrain(x, y, z, p_accuracy, p_spacing, r_material), p_accuracy, p_spacing, r_material);
			if (settings.structure_follow > 0.0f && (settings.monoliths_on() || settings.maze_on())) {
				TerrainColumn column; // (the tops follow the land)
				terrain_column(x, z, column);
				d = add_structures(x, y, z, d, p_accuracy, r_material, column.height, column.slope);
			} else {
				d = add_structures(x, y, z, d, p_accuracy, r_material);
			}
			break;
		case WORLD_CLOUDS:
			d = generate_clouds(x, y, z, p_accuracy, p_spacing, r_material);
			break;
		case WORLD_CAVES:
			d = generate_caves(x, y, z, p_accuracy, p_spacing, r_material);
			break;
		default:
			d = generate_islands(x, y, z, p_octaves, p_accuracy, p_spacing, r_material);
			break;
	}
	if (r_material != nullptr && settings.depth_blocks_on) {
		*r_material = depth_block(x, y, z, *r_material);
	}
	if (r_material != nullptr) {
		*r_material = add_ores(x, y, z, *r_material);
	}
	return add_floor(x, y, z, d, r_material);
}

// --- Depth and the floor -------------------------------------------------------

float VoxelWorld::depth_at(float p_y) const {
	return std::clamp(((float)y_max() - p_y) / (float)settings.world_height, 0.0f, 1.0f);
}

float VoxelWorld::cavern_y(float p_y) const {
	// Read at a height that runs slower the deeper (1 / (1 + b t) a voxel, t
	// the depth): the blobs there that much taller. Its integral.
	const float b = settings.depth_stretch;
	if (b <= 0.0f) {
		return p_y;
	}
	const float H = (float)settings.world_height;
	return (float)y_max() - H / b * std::log(1.0f + b * depth_at(p_y));
}

float VoxelWorld::cavern_threshold_at(float p_y) const {
	return settings.cavern_threshold() + settings.depth_fill * depth_at(p_y);
}

float VoxelWorld::add_floor(int x, int y, int z, float p_density, MaterialId *r_material) const {
	const IslandSettings &s = settings;
	if (!s.floor_on || s.world_type == WORLD_TERRAIN) {
		return p_density; // (ground worlds: deep in their rock)
	}
	const float lipschitz = s.floor_lipschitz(), fy = (float)y;
	if ((s.floor_top() - fy) / lipschitz <= p_density) {
		return p_density; // can't reach past what's there
	}
	const float bump = tiled_noise(perlin_caves, (float)x, fy, (float)z, s.floor_bump_size, 1.0f);
	const float f = (s.floor_base + s.floor_bumps * bump - fy) / lipschitz;
	if (f <= p_density) {
		return p_density;
	}
	if (r_material != nullptr) {
		*r_material = (MaterialId)s.floor_material;
	}
	return f;
}

MaterialId VoxelWorld::depth_block(int x, int y, int z, MaterialId p_material) const {
	const IslandSettings &s = settings;
	if (s.cloud_block_on && s.clouds_on() && p_material == (MaterialId)s.cloud_material) {
		return p_material;
	}
	const float bottom = s.floor_on && s.world_type != WORLD_TERRAIN ? s.floor_base : (float)y_min();
	const float fy = (float)y;
	const float jitter = tiled_noise(perlin, (float)x, fy, (float)z, s.depth_jitter_size(), 1.0f);
	const float t = ((float)y_max() - fy) / std::max((float)y_max() - bottom, 1.0f) + IslandSettings::DEPTH_JITTER * jitter;
	return t > 2.0f / 3.0f ? (MaterialId)s.depth_deep_material : (t > 1.0f / 3.0f ? (MaterialId)s.depth_middle_material : p_material);
}

// --- Ores ------------------------------------------------------------------------------
//
// Veins of coal, raw iron and raw gold in the stone: each ore has a grid
// of cells (its spacing), and a hash of a cell (and the seed) picks whether
// it has a vein (its amount), and where in it its three little lumps are
// (its size each; kept inside the cell, so a point needs only its own
// cell's): chunks of it scattered in the rock. Integer hashes and the same
// float steps as the GPU's (clip_generate.cpp add_ores()): both make the
// same veins.

namespace {

const int ORE_OFFSET = 1 << 20; // (coordinates made positive for the cells)

inline uint32_t ore_hash(uint32_t a, uint32_t b, uint32_t c, uint32_t d) {
	uint32_t h = a * 0x8da6b343u ^ b * 0xd8163841u ^ c * 0xcb1ab31fu ^ d * 0x165667b1u;
	h ^= h >> 15;
	h *= 0x2c1b3c6du;
	h ^= h >> 12;
	h *= 0x297a2d39u;
	h ^= h >> 15;
	return h;
}

} // namespace

MaterialId VoxelWorld::add_ores(int x, int y, int z, MaterialId p_material) const {
	if (!settings.ores_on || p_material != MAT_STONE) {
		return p_material;
	}
	const uint32_t seed = (uint32_t)settings.seed;
	const int ux = x + ORE_OFFSET, uy = y + ORE_OFFSET, uz = z + ORE_OFFSET;
	for (int k = 0; k < 3; k++) {
		uint32_t chance;
		int C;
		float r;
		settings.ore_numbers(k, chance, C, r);
		const int cx = ux / C, cy = uy / C, cz = uz / C;
		const uint32_t h = ore_hash((uint32_t)cx, (uint32_t)cy, (uint32_t)cz, seed * 3u + (uint32_t)k);
		if ((h & 255u) >= chance) {
			continue;
		}
		const uint32_t h2 = ore_hash(h, 0x51u, (uint32_t)k, seed);
		const float room = (float)C - 6.0f * r;
		const float spread = 1.8f * r;
		const float ax = 3.0f * r + room * (float)((h >> 8) & 63u) / 63.0f;
		const float ay = 3.0f * r + room * (float)((h >> 14) & 63u) / 63.0f;
		const float az = 3.0f * r + room * (float)((h >> 20) & 63u) / 63.0f;
		const float bx = ax + spread * ((float)(h2 & 63u) / 31.5f - 1.0f);
		const float by = ay + spread * ((float)((h2 >> 6) & 63u) / 31.5f - 1.0f);
		const float bz = az + spread * ((float)((h2 >> 12) & 63u) / 31.5f - 1.0f);
		const float qx = ax + spread * ((float)((h2 >> 18) & 63u) / 31.5f - 1.0f);
		const float qy = ay + spread * ((float)((h2 >> 24) & 63u) / 31.5f - 1.0f);
		const float qz = az + spread * ((float)((h >> 26) & 63u) / 31.5f - 1.0f);
		const float lx = (float)(ux - cx * C), ly = (float)(uy - cy * C), lz = (float)(uz - cz * C);
		const float da = (lx - ax) * (lx - ax) + (ly - ay) * (ly - ay) + (lz - az) * (lz - az);
		const float db = (lx - bx) * (lx - bx) + (ly - by) * (ly - by) + (lz - bz) * (lz - bz);
		const float dq = (lx - qx) * (lx - qx) + (ly - qy) * (ly - qy) + (lz - qz) * (lz - qz);
		if (da < r * r || db < r * r * 0.7f || dq < r * r * 0.5f) {
			return (MaterialId)(MAT_COAL + k);
		}
	}
	return p_material;
}

// --- Structures --------------------------------------------------------------------
//
// Monoliths, maze walls and pitfalls (ground worlds): boxes square to the
// world, each kind in squares of its own (structure_cell), at most one
// monolith or pit to a square, kept off its sides, and maze walls along
// the sides. A point looks at the 3 x 3 squares round its own (the rest are
// at least structure_far() away). Their exact box distances are unioned
// into the ground (cut out of it, for the pits). Each square's boxes come
// from the seed and the ground's height at a few spots (so they stand on
// it, buried a little, and the pits go down from it). The GPU gets the
// boxes as tables (clip_generate.cpp).

namespace {

uint32_t support_hash(uint32_t p_a, uint32_t p_b, uint32_t p_c); // (below, with the supports)
float support_random(uint32_t p_h);
float smooth01(float a, float b, float x); // (with the terrain)

// Signed distance to a box (< 0 inside).
float box_sdf(const Vector3 &p, const Vector3 &lo, const Vector3 &hi) {
	const float qx = std::max(lo.x - p.x, p.x - hi.x), qy = std::max(lo.y - p.y, p.y - hi.y), qz = std::max(lo.z - p.z, p.z - hi.z);
	const float ox = std::max(qx, 0.0f), oy = std::max(qy, 0.0f), oz = std::max(qz, 0.0f);
	return std::sqrt(ox * ox + oy * oy + oz * oz) + std::min(std::max(qx, std::max(qy, qz)), 0.0f);
}

// A monolith's or wall's distance: a box, or with structure_follow, one
// whose top is the land under it raised (p_ground, p_slope: the column's;
// the top is taken as rising that steeply towards the box, for a point
// beside it).
float raised_box_sdf(const Vector3 &p, const Vector3 &lo, const Vector3 &hi, float p_follow_base, float p_follow, float p_ground, float p_slope, float &r_top) {
	r_top = hi.y;
	if (p_follow <= 0.0f) {
		return box_sdf(p, lo, hi);
	}
	const float qx = std::max(lo.x - p.x, p.x - hi.x), qz = std::max(lo.z - p.z, p.z - hi.z);
	const float ox = std::max(qx, 0.0f), oz = std::max(qz, 0.0f);
	const float steep = p_follow * p_slope;
	const float top = std::min(hi.y, p_follow_base + p_follow * p_ground + steep * std::sqrt(ox * ox + oz * oz));
	r_top = top;
	const float qy = std::max(lo.y - p.y, (p.y - top) / std::sqrt(1.0f + steep * steep));
	const float oy = std::max(qy, 0.0f);
	return std::sqrt(ox * ox + oy * oy + oz * oz) + std::min(std::max(qx, std::max(qy, qz)), 0.0f);
}

} // namespace

bool VoxelWorld::owns_structure(float p_x, float p_z) const {
	const VoxelWorld &top = biome_parent != nullptr ? *biome_parent : *this;
	if (!top.biomes_on()) {
		return true;
	}
	const float ws = (float)top.settings.world_size;
	const float x = std::fmod(std::fmod(p_x, ws) + ws, ws), z = std::fmod(std::fmod(p_z, ws) + ws, ws);
	return top.biome_at(std::floor(x), std::floor(z)) == biome_index;
}

float VoxelWorld::structure_ground(float p_x, float p_z) const {
	const float x = std::floor(p_x + 0.5f), z = std::floor(p_z + 0.5f);
	const VoxelWorld &top = biome_parent != nullptr ? *biome_parent : *this;
	if (top.biomes_on()) {
		float raw, terraced;
		top.blended_heights(x, z, raw, terraced);
		return terraced;
	}
	return terrain_base_height(x, z);
}

void VoxelWorld::structure_cell(int p_kind, int p_cx, int p_cz, StructureCell &r_cell) const {
	r_cell = structure_cell_ref(p_kind, p_cx, p_cz);
}

const VoxelWorld::StructureCell &VoxelWorld::structure_cell_ref(int p_kind, int p_cx, int p_cz) const {
	// A table per kind, a slot per square of a 16 x 16 window: the 3 x 3
	// squares a point asks about never push each other out (working one
	// out samples the ground: slow). (Valid until the same slot's asked
	// for another square.)
	struct Entry {
		const VoxelWorld *world = nullptr;
		uint32_t version = 0;
		int cx = 0, cz = 0;
		StructureCell cell;
	};
	constexpr int SIDE = 16;
	thread_local Entry cache[4][SIDE * SIDE];
	Entry &e = cache[p_kind & 3][(p_cx & (SIDE - 1)) | ((p_cz & (SIDE - 1)) * SIDE)];
	if (e.world == this && e.version == settings_version && e.cx == p_cx && e.cz == p_cz) {
		return e.cell;
	}
	const IslandSettings &s = settings;
	StructureCell &c = e.cell;
	c = StructureCell();
	const int N = s.structure_cells[p_kind];
	const float C = s.structure_cell[p_kind];
	const uint32_t wx = (uint32_t)(((p_cx % N) + N) % N), wz = (uint32_t)(((p_cz % N) + N) % N);
	const uint32_t h = support_hash(wx, wz, (uint32_t)s.seed ^ (0x9E3779B9u * (uint32_t)(p_kind + 1)));
	auto random = [&](uint32_t p_n) { return support_random(support_hash(h, p_n, 7u)); };
	auto ground = [&](float p_x, float p_z) { return structure_ground(p_x, p_z); };
	const float bury = s.overhang + 8.0f;
	const float follow = s.structure_follow, variety = s.structure_variety;
	// (Random sizes about 1/2 to 2 times, with variety; none drawn without.)
	auto vary = [&](uint32_t p_n) { return variety > 0.0f ? std::exp2(variety * (2.0f * random(p_n) - 1.0f)) : 1.0f; };
	// The top: flat at the centre's ground + rise, or the land's raised,
	// capped a little over its highest spots.
	auto set_top = [&](StructureBox &r_box, float p_centre, float p_highest, float p_rise) {
		r_box.hi.y = p_centre + p_rise;
		if (follow > 0.0f) {
			r_box.follow_base = (1.0f - follow) * p_centre + p_rise;
			r_box.hi.y = r_box.follow_base + follow * (p_highest + 0.15f * p_rise);
		}
	};
	const float x0 = (float)p_cx * C, z0 = (float)p_cz * C;
	if (p_kind == 0) {
		if (support_random(h) < s.monolith_amount) {
			const float half = std::min(0.5f * s.monolith_width * vary(10), 0.5f * C - 4.0f);
			const float hx = half * (0.55f + 0.45f * random(1)), hz = half * (0.55f + 0.45f * random(2));
			const float m = half + 2.0f, room = std::max(C - 2.0f * m, 0.0f);
			const float x = x0 + m + room * random(3), z = z0 + m + room * random(4);
			const float g = ground(x, z);
			const float corners[4] = { ground(x - hx, z - hz), ground(x + hx, z - hz), ground(x - hx, z + hz), ground(x + hx, z + hz) };
			const float low = std::min({ g, corners[0], corners[1], corners[2], corners[3] });
			const float high = std::max({ g, corners[0], corners[1], corners[2], corners[3] });
			StructureBox &b = c.box[0];
			b.exists = owns_structure(x, z);
			b.lo = Vector3(x - hx, low - bury, z - hz);
			b.hi = Vector3(x + hx, 0.0f, z + hz);
			set_top(b, g, high, s.monolith_height * (0.6f + 0.8f * random(5)) * vary(11));
		}
	} else if (p_kind == 1) {
		const float t = 0.5f * s.maze_thickness;
		// Patchy: only where a wide field (16 squares across) is high enough.
		float amount = s.maze_amount;
		if (s.maze_patchiness > 0.0f) {
			const float field = 0.5f + 0.5f * tiled_fbm(x0 + 0.5f * C, z0 + 0.5f * C, 16.0f * C, 3, 977.0f);
			amount *= smooth01(s.maze_patchiness - 0.08f, s.maze_patchiness + 0.08f, field);
		}
		for (int side = 0; side < 2; side++) {
			if (random(1 + (uint32_t)side) >= amount) {
				continue;
			}
			const float wt = variety > 0.0f ? t * (1.0f + 0.75f * variety * (2.0f * random(10u + (uint32_t)side) - 1.0f)) : t;
			// Along the square's +x side (side 0: x fixed), or its +z side.
			Vector3 a, b; // its ends' middles
			if (side == 0) {
				a = Vector3(x0 + C, 0.0f, z0);
				b = Vector3(x0 + C, 0.0f, z0 + C);
			} else {
				a = Vector3(x0, 0.0f, z0 + C);
				b = Vector3(x0 + C, 0.0f, z0 + C);
			}
			const float mx = 0.5f * (a.x + b.x), mz = 0.5f * (a.z + b.z);
			const float mid = ground(mx, mz);
			const float ga = ground(a.x, a.z), gb = ground(b.x, b.z);
			const float low = std::min({ mid, ga, gb });
			float high = std::max({ mid, ga, gb });
			if (follow > 0.0f) {
				high = std::max({ high, ground(0.5f * (a.x + mx), 0.5f * (a.z + mz)), ground(0.5f * (b.x + mx), 0.5f * (b.z + mz)) });
			}
			StructureBox &w = c.box[side];
			w.exists = owns_structure(mx, mz);
			w.lo = Vector3(std::min(a.x, b.x) - wt, low - bury, std::min(a.z, b.z) - wt);
			w.hi = Vector3(std::max(a.x, b.x) + wt, 0.0f, std::max(a.z, b.z) + wt);
			set_top(w, mid, high, s.maze_height * (variety > 0.0f ? 1.0f + 0.8f * variety * (2.0f * random(12u + (uint32_t)side) - 1.0f) : 1.0f));
		}
	} else if (p_kind == 3) {
		// Rooms on each level that has one, and hallways to the next squares'
		// rooms (+x and +z) on the same level, where they face each other.
		RoomPlan a, bx, bz;
		room_plan(p_cx, p_cz, a);
		room_plan(p_cx + 1, p_cz, bx);
		room_plan(p_cx, p_cz + 1, bz);
		const float hw = 0.5f * s.hall_width;
		for (int l = 0; l < s.room_levels; l++) {
			if (!(a.levels & (1u << l))) {
				continue;
			}
			const float y0 = s.room_floor(l);
			StructureBox &room = c.box[IslandSettings::ROOM_BOXES * l];
			room.exists = true;
			room.lo = Vector3(a.x0, y0, a.z0);
			room.hi = Vector3(a.x1, y0 + s.room_height, a.z1);
			for (int side = 0; side < 2; side++) {
				const RoomPlan &b = side == 0 ? bx : bz;
				if (!(b.levels & (1u << l)) || random(100u + 4u * (uint32_t)l + (uint32_t)side) >= s.hall_amount) {
					continue;
				}
				// Across: somewhere both rooms' walls are, a doorway's width in from their ends.
				const float lo = side == 0 ? std::max(a.z0, b.z0) + hw : std::max(a.x0, b.x0) + hw;
				const float hi = side == 0 ? std::min(a.z1, b.z1) - hw : std::min(a.x1, b.x1) - hw;
				if (lo > hi) {
					continue;
				}
				const float mid = lo + (hi - lo) * random(200u + 4u * (uint32_t)l + (uint32_t)side);
				StructureBox &hall = c.box[IslandSettings::ROOM_BOXES * l + 1 + side];
				hall.exists = true;
				if (side == 0) {
					hall.lo = Vector3(a.x1 - 1.0f, y0, mid - hw);
					hall.hi = Vector3(b.x0 + 1.0f, y0 + s.hall_height, mid + hw);
				} else {
					hall.lo = Vector3(mid - hw, y0, a.z1 - 1.0f);
					hall.hi = Vector3(mid + hw, y0 + s.hall_height, b.z0 + 1.0f);
				}
			}
		}
	} else if (support_random(h) < s.pit_amount) {
		const bool along_x = random(1) < 0.5f;
		const float hl = 0.5f * s.pit_length, hw = 0.5f * s.pit_width;
		const float hx = along_x ? hl : hw, hz = along_x ? hw : hl;
		const float x = x0 + hx + 2.0f + std::max(C - 2.0f * hx - 4.0f, 0.0f) * random(2);
		const float z = z0 + hz + 2.0f + std::max(C - 2.0f * hz - 4.0f, 0.0f) * random(3);
		const float g = ground(x, z);
		StructureBox &b = c.box[0];
		b.exists = owns_structure(x, z);
		b.lo = Vector3(x - hx, std::max(g - s.pit_depth, (float)y_min() + 16.0f), z - hz);
		b.hi = Vector3(x + hx, (float)y_max() + 64.0f, z + hz);
	}
	e.world = this;
	e.version = settings_version;
	e.cx = p_cx;
	e.cz = p_cz;
	return c;
}

void VoxelWorld::room_plan(int p_cx, int p_cz, RoomPlan &r_plan) const {
	const IslandSettings &s = settings;
	const int N = s.structure_cells[3];
	const float C = s.structure_cell[3];
	const uint32_t wx = (uint32_t)(((p_cx % N) + N) % N), wz = (uint32_t)(((p_cz % N) + N) % N);
	const uint32_t h = support_hash(wx, wz, (uint32_t)s.seed ^ (0x9E3779B9u * 4u));
	auto random = [&](uint32_t p_n) { return support_random(support_hash(h, p_n, 7u)); };
	const float half = 0.5f * s.room_size, m = s.room_margin();
	const float hx = half * (0.6f + 0.4f * random(1)), hz = half * (0.6f + 0.4f * random(2));
	const float x = (float)p_cx * C + m + hx + 2.0f * (half - hx) * random(3);
	const float z = (float)p_cz * C + m + hz + 2.0f * (half - hz) * random(4);
	r_plan.x0 = x - hx;
	r_plan.x1 = x + hx;
	r_plan.z0 = z - hz;
	r_plan.z1 = z + hz;
	r_plan.levels = 0;
	if (!owns_structure(x, z)) {
		return; // (another biome's square)
	}
	auto ground = [&](float p_x, float p_z) { return structure_ground(p_x, p_z); };
	// Under the ground all over it (with room for the overhangs and a roof).
	const float cover = std::min({ ground(x, z), ground(r_plan.x0, r_plan.z0), ground(r_plan.x1, r_plan.z0), ground(r_plan.x0, r_plan.z1), ground(r_plan.x1, r_plan.z1) }) - s.overhang - 8.0f;
	for (int l = 0; l < s.room_levels; l++) {
		const float y0 = s.room_floor(l);
		if (random(20u + (uint32_t)l) < s.room_amount && y0 >= (float)y_min() + 16.0f + s.room_wall && y0 + s.room_height + s.room_wall <= cover) {
			r_plan.levels |= 1u << l;
		}
	}
}

MaterialId VoxelWorld::room_block(const Vector3 &p, const StructureBox &p_box) const {
	const float below = std::abs(p.y - p_box.lo.y), above = std::abs(p.y - p_box.hi.y);
	const float side = std::min({ std::abs(p.x - p_box.lo.x), std::abs(p.x - p_box.hi.x), std::abs(p.z - p_box.lo.z), std::abs(p.z - p_box.hi.z) });
	if (below <= above && below <= side) {
		return (MaterialId)settings.room_floor_material;
	}
	return above <= side ? (MaterialId)settings.room_ceiling_material : (MaterialId)settings.room_wall_material;
}

float VoxelWorld::add_structures(int x, int y, int z, float p_density, float p_accuracy, MaterialId *r_material, float p_ground, float p_slope) const {
	const IslandSettings &s = settings;
	if (!s.structures_on()) {
		return p_density;
	}
	const Vector3 p((float)x, (float)y, (float)z);
	float d = p_density;
	// Monoliths and walls (nothing to add where it's surely solid).
	if ((s.monoliths_on() || s.maze_on()) && d < p_accuracy) {
		float best = -1e30f, best_top = 0.0f;
		for (int kind = 0; kind < 2; kind++) {
			if (kind == 0 ? !s.monoliths_on() : !s.maze_on()) {
				continue;
			}
			const float C = s.structure_cell[kind];
			const int cx = (int)std::floor(p.x / C), cz = (int)std::floor(p.z / C);
			best = std::max(best, -s.structure_far(kind));
			for (int j = -1; j <= 1; j++) {
				for (int i = -1; i <= 1; i++) {
					const StructureCell &c = structure_cell_ref(kind, cx + i, cz + j);
					for (int k = 0; k < 2; k++) {
						if (c.box[k].exists) {
							float top;
							const float v = -raised_box_sdf(p, c.box[k].lo, c.box[k].hi, c.box[k].follow_base, s.structure_follow, p_ground, p_slope, top);
							if (v > best) {
								best = v;
								best_top = top;
							}
						}
					}
				}
			}
		}
		if (best > d) {
			d = best;
			if (r_material != nullptr) {
				MaterialId m = s.structure_block_on ? (MaterialId)s.structure_material : (MaterialId)s.rock_at(p.y);
				if (!s.structure_block_on && s.structure_follow > 0.0f) {
					// Raised land: its top's blocks as the ground's (by depth under it).
					const float spacing = std::max(1.0f, std::round(p_accuracy / DENSITY_CLAMP)), under = best_top - p.y;
					if (under < std::max(1.2f, spacing)) {
						m = (MaterialId)s.surface_material;
					} else if (under < std::max(s.soil_depth, 2.0f * spacing)) {
						m = (MaterialId)s.soil_material;
					}
				}
				*r_material = m;
			}
		}
	}
	// Rooms and hallways (only the levels near enough): the nearest box, then
	// walls room_wall thick around them all (tunnels stop at them, and are
	// carved before this; pitfalls still break in), then the rooms carved.
	float room = 1e30f;
	StructureBox won;
	if (s.rooms_on() && (d > -p_accuracy || s.room_wall > 0.0f)) {
		const float C = s.structure_cell[3], far = s.structure_far(3);
		const int cx = (int)std::floor(p.x / C), cz = (int)std::floor(p.z / C);
		room = far;
		for (int l = 0; l < s.room_levels; l++) {
			const float y0 = s.room_floor(l);
			if (p.y < y0 - far || p.y > y0 + s.room_height + far) {
				continue;
			}
			for (int j = -1; j <= 1; j++) {
				for (int i = -1; i <= 1; i++) {
					const StructureCell &c = structure_cell_ref(3, cx + i, cz + j);
					for (int k = 0; k < IslandSettings::ROOM_BOXES; k++) {
						const StructureBox &b = c.box[IslandSettings::ROOM_BOXES * l + k];
						if (b.exists) {
							const float v = box_sdf(p, b.lo, b.hi);
							if (v < room) {
								room = v;
								won = b;
							}
						}
					}
				}
			}
		}
		const float wall = std::min(s.room_wall - room, room);
		if (s.room_wall > 0.0f && wall > d) {
			d = wall;
			if (r_material != nullptr) {
				*r_material = s.room_block_on ? room_block(p, won) : (MaterialId)s.rock_at(p.y);
			}
		}
	}
	// Pits.
	if (s.pits_on() && d > -p_accuracy) {
		const float C = s.structure_cell[2];
		const int cx = (int)std::floor(p.x / C), cz = (int)std::floor(p.z / C);
		float best = s.structure_far(2);
		for (int j = -1; j <= 1; j++) {
			for (int i = -1; i <= 1; i++) {
				const StructureCell &c = structure_cell_ref(2, cx + i, cz + j);
				if (c.box[0].exists) {
					best = std::min(best, box_sdf(p, c.box[0].lo, c.box[0].hi));
				}
			}
		}
		if (best < d) {
			d = best;
		}
	}
	if (won.exists) {
		// Room blocks cover the room's skin even where something else (a
		// pitfall, a tunnel just behind a wall) is the nearer surface, or
		// that shows through as streaks of rock on the walls.
		if (r_material != nullptr && s.room_block_on && (room < d || room < IslandSettings::ROOM_SKIN)) {
			*r_material = room_block(p, won);
		}
		d = std::min(d, room);
	}
	return d;
}

void VoxelWorld::structures_span(float p_x0, float p_z0, float p_x1, float p_z1, float &r_low, float &r_high) const {
	const IslandSettings &s = settings;
	r_low = 1e30f;
	r_high = -1e30f;
	for (int kind = 0; kind < 4; kind++) {
		if (kind == 0 ? !s.monoliths_on() : (kind == 1 ? !s.maze_on() : (kind == 2 ? !s.pits_on() : !s.rooms_on()))) {
			continue;
		}
		const float C = s.structure_cell[kind], pad = DENSITY_CLAMP + 2.0f;
		const int cx0 = (int)std::floor((p_x0 - pad) / C) - 1, cx1 = (int)std::floor((p_x1 + pad) / C) + 1;
		const int cz0 = (int)std::floor((p_z0 - pad) / C) - 1, cz1 = (int)std::floor((p_z1 + pad) / C) + 1;
		for (int cz = cz0; cz <= cz1; cz++) {
			for (int cx = cx0; cx <= cx1; cx++) {
				const StructureCell &c = structure_cell_ref(kind, cx, cz);
				for (const StructureBox &b : c.box) {
					if (!b.exists || b.hi.x < p_x0 - pad || b.lo.x > p_x1 + pad || b.hi.z < p_z0 - pad || b.lo.z > p_z1 + pad) {
						continue;
					}
					if (kind >= 2) {
						r_low = std::min(r_low, b.lo.y); // (cutting the sky changes nothing: no top)
						if (kind == 3) {
							r_high = std::max(r_high, b.hi.y + s.room_wall); // (walls: under the ground)
						}
					} else {
						r_high = std::max(r_high, b.hi.y);
					}
				}
			}
		}
	}
}

float VoxelWorld::generate_islands(int x, int y, int z, int p_octaves, float p_accuracy, int p_spacing, MaterialId *r_material) const {
	const int C = settings.cell_size;
	const Vector3i cell(floor_div(x, C), floor_div(y, C), floor_div(z, C));
	const Vector3 p((float)x, (float)y, (float)z);
	// How far islands in other cells are, at least. Only the cells on the
	// near side of each axis (the 2x2x2 block around p's octant of its cell)
	// can be closer than half a cell plus the margin every island keeps from
	// its cell's faces. For those, a lower bound on the distance to the
	// island itself, skipping cells whose face alone is farther than what we
	// have. (Just the distance to the cell's face, plus the margin, would
	// make open sky along every face look a few voxels from a surface: rays
	// creep along such faces in small steps, and rays running nearly parallel
	// to one ran out of steps and drew it as a sheet of ground.)
	Vector3i side;
	Vector3 face; // distance to the nearer face, per axis
	for (int a = 0; a < 3; a++) {
		const float local = p[a] - (float)(cell[a] * C);
		side[a] = local < 0.5f * C ? -1 : 1;
		face[a] = side[a] < 0 ? local : (float)C - local;
	}
	// Fattening for points p_spacing apart: every point lies within 0.87
	// spacings of one of them, and an island holds a ball of about half its
	// radius, so growing it by the difference keeps a solid sample.
	auto fatten = [&](float p_radius) { return std::max(0.87f * (float)p_spacing - 0.5f * p_radius, 0.0f); };
	const float most_fattening = fatten(settings.min_radius);
	// Distances past p_accuracy are only ever stored clamped to it.
	float far = std::max(std::min(0.5f * C + margin - most_fattening, std::max(p_accuracy, margin)), 0.0f);
	// Consecutive points nearly always share the cell and octant: keep the
	// islands of the cell and those neighbours (per thread, as generate()
	// runs on several).
	struct IslandCache {
		const VoxelWorld *world = nullptr;
		uint32_t version = 0;
		Vector3i cell, side;
		uint8_t has = 0; // bit k: cell k (as below; 0 = p's own) has an island
		Island islands[8];
	};
	thread_local IslandCache cache;
	if (cache.world != this || cache.version != settings_version || cache.cell != cell || cache.side != side) {
		cache.world = this;
		cache.version = settings_version;
		cache.cell = cell;
		cache.side = side;
		cache.has = 0;
		for (int k = 0; k < 8; k++) {
			Vector3i neighbour = cell;
			for (int a = 0; a < 3; a++) {
				if (k & (1 << a)) {
					neighbour[a] += side[a];
				}
			}
			if (island_in_cell(neighbour, cache.islands[k])) {
				cache.has |= 1 << k;
			}
		}
	}
	for (int k = 1; k < 8; k++) {
		if (!(cache.has & (1 << k))) {
			continue;
		}
		Vector3 gap; // from p to the neighbour cell, per axis
		for (int a = 0; a < 3; a++) {
			if (k & (1 << a)) {
				gap[a] = face[a];
			}
		}
		const float reach_limit = far - margin + most_fattening; // islands are at least gap + this far
		if (reach_limit <= 0.0f || gap.length_squared() >= reach_limit * reach_limit) {
			continue;
		}
		// Outside the island's shape before its rocky detail (as below): no
		// farther than the true distance, less the detail.
		const Island &other = cache.islands[k];
		const Vector3 q = p - other.centre;
		const float r = std::sqrt(q.x * q.x + q.z * q.z);
		const float slope = other.radius / other.depth;
		const float cone = ((q.y + other.depth) * slope - r) / std::sqrt(1.0f + slope * slope);
		far = std::min(far, std::max(-std::min(-q.y, cone) - settings.detail - fatten(other.radius), 0.0f));
	}
	float best = -far;

	if (cache.has & 1) {
		const Island &island = cache.islands[0];
		// A flat top over a cone narrowing to a tip `depth` below it.
		const Vector3 q = p - island.centre;
		const float r = std::sqrt(q.x * q.x + q.z * q.z);
		const float k = island.radius / island.depth;
		const float cone = ((q.y + island.depth) * k - r) / std::sqrt(1.0f + k * k);
		float d = std::min(-q.y, cone);
		// Rocky noise, gentler on the top than underneath.
		const float reach = settings.detail + p_accuracy;
		if (d > -reach && d < reach && p_octaves > 0 && settings.detail > 0.0f) {
			const float underneath = std::clamp(0.5f - q.y / 16.0f, 0.0f, 1.0f);
			const float weight = 0.3f + 0.7f * underneath;
			const float f = settings.detail_frequency;
			d += settings.detail * weight * noise.fbm(x * f, y * f, z * f, p_octaves);
		} else {
			// Too far for the noise to matter: the nearest it could bring the surface.
			d += d > 0.0f ? -settings.detail : settings.detail;
		}
		best = std::max(best, d + fatten(island.radius));
		if (r_material != nullptr) {
			// Grass over a few voxels of dirt on the top; stone below and on
			// the cone. Air takes the material of the surface it faces.
			const float spacing = (float)p_spacing;
			const bool top = q.y > -(settings.detail + 3.0f + spacing);
			const float skin = std::max(1.5f, 0.9f * spacing), soil = std::max(settings.soil_depth * 1.125f, 1.8f * spacing);
			const MaterialId rock = (MaterialId)settings.rock_at((float)y);
			*r_material = !top ? rock : (best < skin ? (MaterialId)settings.surface_material : (best < soil ? (MaterialId)settings.soil_material : rock));
		}
		return best;
	}
	if (r_material != nullptr) {
		*r_material = (MaterialId)settings.rock_at((float)y);
	}
	return best;
}

// --- Terrain ---------------------------------------------------------------------
//
// Ground height from 2D Perlin noise: wide continents and basins, hills
// over them, and steep ridged mountains where a third, wide field is high.
// 3D Perlin noise near the surface adds overhangs, and two more 3D fields
// carve winding tunnels where both are near zero. Grass over a few voxels of
// dirt over stone; sand in the low basins.
//
// The density is the vertical height difference turned into an estimate of
// the distance to the surface (divided by sqrt(1 + slope^2)), scaled down by
// how fast the 3D noise can change, so it stays a safe step for rays.

namespace {

// (The overhang and tunnels are tuned per world: IslandSettings overhang,
// overhang_size, cave_size, cave_width, cave_depth. The 3D noise changes up
// to ~2.2 per lattice unit; dividing by overhang_lipschitz() keeps the
// density from changing faster than distance.)

float smooth01(float a, float b, float x) {
	const float t = std::clamp((x - a) / (b - a), 0.0f, 1.0f);
	return t * t * (3.0f - 2.0f * t);
}

} // namespace

float VoxelWorld::tiled_fbm(float p_x, float p_z, float p_wavelength, int p_octaves, float p_offset) const {
	// A whole number of repeats across the world, and no more octaves than
	// keep the finest one's period within the noise's 256.
	const int repeats = std::clamp((int)std::lround(settings.world_size / p_wavelength), 1, 256);
	int octaves = p_octaves;
	while (octaves > 1 && repeats << (octaves - 1) > 256) {
		octaves--;
	}
	const float k = (float)repeats / (float)settings.world_size;
	return perlin.fbm_periodic(p_x * k + p_offset, p_z * k + p_offset * 0.7f, octaves, repeats);
}

float VoxelWorld::tiled_noise(const PerlinNoise &p_noise, float p_x, float p_y, float p_z, float p_wavelength, float p_y_scale) const {
	const int repeats = std::clamp((int)std::lround(settings.world_size / p_wavelength), 1, 256);
	const float k = (float)repeats / (float)settings.world_size;
	return p_noise.noise_periodic(p_x * k, p_y / p_wavelength * p_y_scale, p_z * k, repeats);
}

float VoxelWorld::terrain_top() const {
	return 6.0f + settings.ground_offset + settings.terrain_height * settings.shape_peak() + settings.overhang + settings.terrace_height;
}

float VoxelWorld::terrain_bottom() const {
	return 6.0f + settings.ground_offset - settings.terrain_height * (settings.terrain_version >= 2 ? settings.shape_dip() + settings.sea_depth : settings.shape_dip()) - settings.overhang - settings.terrace_height;
}

float VoxelWorld::terrace(float p_height) const {
	const float T = settings.terrace_height;
	if (T <= 0.0f) {
		return p_height;
	}
	// Flat for terrace_sharpness of each step, then a smooth rise to the next.
	const float u = p_height / T;
	const float i = std::floor(u);
	const float sharp = settings.terrace_sharpness;
	float r = std::clamp((u - i - sharp) / (1.0f - sharp), 0.0f, 1.0f);
	r = r * r * (3.0f - 2.0f * r);
	return (i + r) * T;
}

float VoxelWorld::terrain_base_height(float fx, float fz) const {
	return terrace(terrain_raw_height(fx, fz));
}

float VoxelWorld::terrace_steepest(const TerrainColumn &p_column, float p_down, float p_up) const {
	const float T = settings.terrace_height;
	const float sharp = settings.terrace_sharpness;
	// terrace()'s slope for its input: 0 on the flats, up to 1.5 / (1 - sharp)
	// mid-riser; times the raw height's own slope. The most over raw heights
	// from p_down below the column's to p_up above it.
	const float u0 = (p_column.raw - p_down) / T, u1 = (p_column.raw + p_up) / T;
	const float peak = 1.5f / (1.0f - sharp);
	const float p = std::floor(u0) + sharp + 0.5f * (1.0f - sharp); // a riser's middle
	float most;
	if (u1 - u0 >= 1.0f || (p >= u0 && p <= u1) || (p + 1.0f >= u0 && p + 1.0f <= u1)) {
		most = peak;
	} else {
		// No riser's middle in reach: the most is at an end.
		const float t0 = std::clamp((u0 - std::floor(u0) - sharp) / (1.0f - sharp), 0.0f, 1.0f);
		const float t1 = std::clamp((u1 - std::floor(u1) - sharp) / (1.0f - sharp), 0.0f, 1.0f);
		most = std::max(6.0f * t0 * (1.0f - t0), 6.0f * t1 * (1.0f - t1)) / (1.0f - sharp);
	}
	return std::max(p_column.slope, p_column.raw_slope * most);
}

float VoxelWorld::terrace_safety(const TerrainColumn &p_column, float p_base, float p_reach) const {
	// p_base: the column's distance estimate (its height difference over
	// sqrt(1 + slope^2)), < 0 in the air. Only ground higher than the
	// column's can be nearer than that to a point in the air (lower ground,
	// to one inside it), and on the terraces that's up (down) the next riser.
	const float e = std::abs(p_base);
	if (e <= 0.0f) {
		return 1.0f;
	}
	const bool air = p_base < 0.0f;
	const float T = settings.terrace_height, sharp = settings.terrace_sharpness;
	// At least: the column's height difference over the steepest the ground
	// gets that way within reach (the raw height moves ~raw_slope a voxel).
	const float w = p_reach * p_column.raw_slope + 1.0f;
	const float S = terrace_steepest(p_column, air ? 0.0f : w, air ? w : 0.0f);
	float bound = e * std::sqrt(1.0f + p_column.slope * p_column.slope) / std::sqrt(1.0f + S * S);
	const float u = p_column.raw / T, i = std::floor(u), f = u - i;
	if (f < sharp) {
		// On a flat: the next riser that way is at least this far sideways.
		const float gap = (air ? i + sharp - u : f) * T; // in raw height
		bound = std::max(bound, gap / (p_column.raw_slope * 1.25f + 0.05f));
	}
	return std::min(1.0f, bound / e);
}

float VoxelWorld::terrain_raw_height(float fx, float fz) const {
	const float S = settings.terrain_scale, H = settings.terrain_height;
	const IslandSettings &s = settings;
	if (s.warp_amount > 0.0f) {
		// Swirled sideways: the ground of a nearby spot.
		const float wx = tiled_fbm(fx, fz, s.warp_size, 3, 211.0f) * s.warp_amount;
		const float wz = tiled_fbm(fx, fz, s.warp_size, 3, -157.0f) * s.warp_amount;
		fx += wx;
		fz += wz;
	}
	const float continent = tiled_fbm(fx, fz, S * s.continent_size, 3, 0.0f);
	const float hills = tiled_fbm(fx, fz, S * s.hills_size, 5, 101.0f);
	const float mountains = smooth01(-0.1f, 0.35f, tiled_fbm(fx, fz, S * s.mountain_size, 2, -63.0f));
	const float ridge = 1.0f - std::abs(tiled_fbm(fx, fz, S * s.ridge_size, 4, 5.0f));
	float h = 6.0f + s.ground_offset + H * (s.continent_amount * continent + s.hills_amount * hills + mountains * (s.mountain_amount * ridge * ridge - s.mountain_dip()));
	if (settings.terrain_version >= 2) {
		// Where the continents dip, the ground sinks into deep basins: the
		// seas (filled to sea_level by the renderer).
		h -= H * s.sea_depth * smooth01(-0.05f, -0.35f, continent);
	}
	return h;
}

void VoxelWorld::terrain_column(int x, int z, TerrainColumn &r_column) const {
	// Columns repeat for every y: cache them (per thread), direct-mapped.
	struct Entry {
		const VoxelWorld *world = nullptr;
		uint32_t version = 0;
		int x = 0, z = 0;
		TerrainColumn column;
	};
	constexpr int SLOTS = 4096;
	thread_local Entry cache[SLOTS];
	Entry &e = cache[((uint32_t)x * 73856093u ^ (uint32_t)z * 83492791u) & (SLOTS - 1)];
	if (e.world == this && e.version == settings_version && e.x == x && e.z == z) {
		r_column = e.column;
		return;
	}
	const float fx = (float)x, fz = (float)z;
	const float r0 = terrain_raw_height(fx, fz);
	const float rx1 = terrain_raw_height(fx + 1.0f, fz), rx0 = terrain_raw_height(fx - 1.0f, fz);
	const float rz1 = terrain_raw_height(fx, fz + 1.0f), rz0 = terrain_raw_height(fx, fz - 1.0f);
	TerrainColumn &c = e.column;
	c.height = terrace(r0);
	const float gx = (terrace(rx1) - terrace(rx0)) * 0.5f;
	const float gz = (terrace(rz1) - terrace(rz0)) * 0.5f;
	c.slope = std::sqrt(gx * gx + gz * gz);
	c.raw = r0;
	const float rgx = (rx1 - rx0) * 0.5f, rgz = (rz1 - rz0) * 0.5f;
	c.raw_slope = std::sqrt(rgx * rgx + rgz * rgz);
	e.world = this;
	e.version = settings_version;
	e.x = x;
	e.z = z;
	r_column = c;
}

void VoxelWorld::terrain_height(int x, int z, float &r_height, float &r_slope) const {
	TerrainColumn c;
	terrain_column(x, z, c);
	r_height = c.height;
	r_slope = c.slope;
}

float VoxelWorld::generate_terrain(int x, int y, int z, float p_accuracy, int p_spacing, MaterialId *r_material) const {
	const float fy = (float)y;
	// Far above every mountain: sky.
	const float top = terrain_top();
	if (fy > top + p_accuracy) {
		if (r_material != nullptr) {
			*r_material = (MaterialId)settings.surface_material;
		}
		return -(fy - top);
	}
	// Far below the deepest tunnel: rock.
	const float floor_y = terrain_bottom() - settings.cave_depth;
	if (fy < floor_y - p_accuracy) {
		if (r_material != nullptr) {
			*r_material = (MaterialId)settings.rock_at(fy);
		}
		return floor_y - fy;
	}
	TerrainColumn column;
	terrain_column(x, z, column);
	return generate_terrain_at(x, y, z, column, p_accuracy, p_spacing, r_material);
}

float VoxelWorld::generate_terrain_at(int x, int y, int z, const TerrainColumn &p_column, float p_accuracy, int p_spacing, MaterialId *r_material) const {
	const float h = p_column.height, slope = p_column.slope;
	const float fy = (float)y;
	const float vertical = h - fy; // > 0 below the ground
	float ground = vertical / std::sqrt(1.0f + slope * slope);
	// (Faded out where too fine for the spacing: see detail_kept().)
	const float overhang_amount = settings.overhang * detail_kept(settings.overhang_size, p_spacing);
	float overhang = overhang_amount;
	if (settings.terrace_height > 0.0f) {
		// Bumps as big (up and down) as on the ground before its terraces:
		// over the terraced slope they'd jump in size where a flat meets a
		// riser (4x and more within a voxel or two), leaving thin shelves and
		// fins sticking out of every step. So the risers stay clean walls.
		overhang *= std::sqrt(1.0f + p_column.raw_slope * p_column.raw_slope) / std::sqrt(1.0f + slope * slope);
	}
	const float divisor = settings.overhang_divisor(overhang_amount);
	// The same surface, but no farther than a riser within reach allows.
	// (Risers only as far off as the point is from the ground: nearer it, the
	// distance is its own, so the surface isn't drawn as if out at the
	// nearest riser's distance.)
	const float safety = settings.terrace_height > 0.0f ? terrace_safety(p_column, vertical / std::sqrt(1.0f + slope * slope), std::min(p_accuracy, std::abs(vertical) + 1.0f)) : 1.0f;
	// The noise only where it can matter: past where even the nearest it
	// could bring the surface is stored as just "far" (p_accuracy, after the
	// divisor and the terraces' safety), that is taken instead. (Not merely
	// past p_accuracy before them: then that bound, well within what's
	// stored, jumped to the noise's value at the edge, and the jump drew as
	// streaks and slivers in mid-air that came and went with the level.)
	// Under the ground, the tunnels' sealing near the surface (and where they
	// open) goes by the ground's density out to cave_open_reach(): there it
	// has to be the true one too. (The nearest bound, taken for it, made the
	// tunnels seal where it began and stay open a voxel above it: a jump from
	// deep inside a tunnel to solid rock, drawn as walls and floors that came
	// and went, and moved off as you walked up to them.)
	const float f = settings.cave_frequency();
	// Distance-like: the fields change up to ~2.2 * 1.5 * f per voxel.
	const float per_unit = 1.0f / (2.2f * 1.5f * f);
	const float needed = settings.caves && ground > 0.0f ? std::max(p_accuracy, settings.cave_open_reach(per_unit, p_spacing)) : p_accuracy;
	if ((std::abs(ground) - overhang) * safety < needed * divisor) {
		ground += overhang * tiled_noise(perlin, (float)x, (float)y, (float)z, 1.0f / settings.overhang_frequency(), 1.0f);
	} else {
		ground += ground > 0.0f ? -overhang : overhang; // the nearest it could bring the surface
	}
	ground /= divisor;
	const float surface = ground; // (for the materials)
	ground *= safety;
	// Tunnels: only under the ground, and only where they can show
	// (caves_at()).
	bool in_cave_rock = false;
	const bool coarse_caves = p_spacing > 4 && (float)p_spacing <= settings.cave_width * per_unit;
	if (settings.caves && (p_spacing <= 4 || coarse_caves) && ground > -p_accuracy) {
		// Narrowing to nothing within CAVE_SHELL of the surface (measured by
		// the ground's own density, so the overhangs' bumps and the terraces
		// count) and towards the bottom of their band. Smoothly: a cut-off
		// (tunnels only so far below the column's height, as before) left a
		// jump in the density there, which drew as shredded lids, holes that
		// came and went with the detail level, and slivers in mid-air, and
		// made the ground jitter underfoot. Except where they open out
		// (cave_entrances).
		float open = 0.0f;
		if (settings.cave_entrances > 0.0f && (coarse_caves || ground < settings.cave_open_reach(per_unit, p_spacing))) {
			const float size = settings.cave_entrance_size();
			open = settings.cave_open(tiled_noise(perlin_caves, (float)x, 0.37f * size, (float)z, size, 1.0f));
		}
		const float narrowing = settings.cave_narrowing(ground, vertical, per_unit, open, p_spacing);
		// The tunnel is at least this far (whatever the fields), so when that
		// keeps it from mattering (farther than the ground's surface, or than
		// anything stored), skip them.
		const float least = std::min(ground, p_accuracy);
		const float a = settings.caves_at(p_spacing, per_unit, open) && -settings.cave_width * per_unit + narrowing < least ? tiled_noise(perlin, (float)x, (float)y, (float)z, 1.0f / f, 1.5f) : 1.0f;
		if ((std::abs(a) - settings.cave_width) * per_unit + narrowing < least) {
			const float b = tiled_noise(perlin_caves, (float)x, (float)y, (float)z, 1.0f / f, 1.5f);
			const float cave = (std::sqrt(a * a + b * b) - settings.cave_width) * per_unit + narrowing;
			if (cave < ground) {
				ground = cave;
				in_cave_rock = true;
			}
		}
	}
	const float density = ground;
	if (r_material != nullptr) {
		const float spacing = (float)p_spacing;
		const bool low = h < settings.sea_level + settings.shore_height;
		const float cliff = settings.cliff_slope();
		const bool steep = cliff >= 0.0f && slope > cliff;
		const MaterialId shore = (MaterialId)settings.shore_material;
		const MaterialId top_material = steep ? (MaterialId)settings.cliff_material : (MaterialId)settings.surface_material;
		const MaterialId soil_material = steep ? (MaterialId)settings.cliff_material : (MaterialId)settings.soil_material;
		MaterialId m;
		if (in_cave_rock) {
			m = (MaterialId)settings.rock_at(fy); // tunnel walls
		} else if (surface < std::max(1.2f, spacing)) {
			// The top (and the air above it). Measured from the surface
			// itself, which the overhang noise moves away from `h`.
			m = low ? shore : top_material;
		} else if (surface < std::max(settings.soil_depth, 2.0f * spacing)) {
			m = low ? shore : soil_material;
		} else {
			m = (MaterialId)settings.rock_at(fy);
		}
		*r_material = m;
	}
	return density;
}

// --- Cloud lands -----------------------------------------------------------------
//
// Each layer: a 2D cover field; where it passes the threshold a cloud rises
// above the layer's base (cloud_amplitude() per unit of cover past it) and,
// less, hangs below it (cloud_flatness: flat undersides). 3D noise near the
// surface billows it (less underneath, as flatness has it). Distance-like
// as the terrain is: the vertical distance to the top (underside) over
// sqrt(1 + slope^2) of the top's (underside's) slope, the puffs allowed for
// by cloud_lipschitz(), and nothing past clouds_top() / clouds_bottom().
// Grass over soil on the tops, rock underneath; the layers are unioned.

float VoxelWorld::cloud_cover(float p_x, float p_z, int p_layer) const {
	return tiled_fbm(p_x, p_z, settings.cloud_size, 4, 37.0f + 53.0f * (float)p_layer);
}

void VoxelWorld::cloud_column(int x, int z, CloudColumn &r_column) const {
	struct Entry {
		const VoxelWorld *world = nullptr;
		uint32_t version = 0;
		int x = 0, z = 0;
		CloudColumn column;
	};
	constexpr int SLOTS = 1024;
	thread_local Entry cache[SLOTS];
	Entry &e = cache[((uint32_t)x * 73856093u ^ (uint32_t)z * 83492791u) & (SLOTS - 1)];
	if (e.world == this && e.version == settings_version && e.x == x && e.z == z) {
		r_column = e.column;
		return;
	}
	const float fx = (float)x, fz = (float)z;
	const IslandSettings &st = settings;
	for (int l = 0; l < st.cloud_layers; l++) {
		e.column.height[l] = st.cloud_height(cloud_cover(fx, fz, l));
		const float gx = (st.cloud_height(cloud_cover(fx + 1.0f, fz, l)) - st.cloud_height(cloud_cover(fx - 1.0f, fz, l))) * 0.5f;
		const float gz = (st.cloud_height(cloud_cover(fx, fz + 1.0f, l)) - st.cloud_height(cloud_cover(fx, fz - 1.0f, l))) * 0.5f;
		e.column.slope[l] = std::sqrt(gx * gx + gz * gz);
	}
	e.world = this;
	e.version = settings_version;
	e.x = x;
	e.z = z;
	r_column = e.column;
}

float VoxelWorld::generate_clouds(int x, int y, int z, float p_accuracy, int p_spacing, MaterialId *r_material) const {
	const IslandSettings &s = settings;
	const float fy = (float)y;
	const float top = s.clouds_top(), bottom = s.clouds_bottom();
	if (fy > top + p_accuracy || fy < bottom - p_accuracy) {
		if (r_material != nullptr) {
			*r_material = (MaterialId)s.surface_material;
		}
		return fy > top ? -(fy - top) : -(bottom - fy);
	}
	CloudColumn column;
	cloud_column(x, z, column);
	// (The puffs faded out where too fine for the spacing: see detail_kept().)
	const float puff = s.cloud_puffiness * detail_kept(s.cloud_puff_size, p_spacing);
	const float flat = s.cloud_flatness, lipschitz = s.cloud_divisor(puff);
	float best = -1e30f;
	bool best_under = false; // nearer its underside than its top
	for (int l = 0; l < s.cloud_layers; l++) {
		const float base = s.cloud_altitude + (float)l * s.cloud_layer_gap;
		const float h = column.height[l];
		// The top and the underside, each over its own slope (the underside's
		// is the top's times 1 - flatness: over the top's, noise on a flat
		// underside would hang down in long spikes wherever the top is steep).
		const float slope = column.slope[l], under_slope = slope * (1.0f - flat);
		const float d_top = (base + h - fy) / std::sqrt(1.0f + slope * slope);
		const float d_under = (fy - (base - h * (1.0f - flat))) / std::sqrt(1.0f + under_slope * under_slope);
		float d = std::min(d_top, d_under);
		if (puff > 0.0f) {
			// (The noise wherever it can matter after the divisor: as the
			// overhangs in generate_terrain_at(), so there's no jump.)
			if (std::abs(d) - puff < p_accuracy * lipschitz) {
				const float under = std::clamp((fy - base) * 0.125f + 0.5f, 0.0f, 1.0f);
				const float weight = 1.0f + (under - 1.0f) * flat;
				d += puff * weight * tiled_noise(perlin_caves, (float)x, (float)y, (float)z, s.cloud_puff_size, 1.0f);
			} else {
				d += d > 0.0f ? -puff : puff;
			}
		}
		d /= lipschitz;
		if (d > best) {
			best = d;
			best_under = d_under < d_top;
		}
	}
	// The supports holding them up.
	bool support = false;
	if (s.supports_on()) {
		MaterialId support_material;
		const float d = supports(x, y, z, std::max(p_accuracy, -best), r_material != nullptr ? &support_material : nullptr);
		if (d > best) {
			best = d;
			support = true;
		}
	}
	// Nothing past the layers' bounds (as the shortcut above has it, and the
	// chunks it leaves out), so nothing's cut off where they start.
	best = std::min(best, std::min(top - fy, fy - bottom));
	if (r_material != nullptr) {
		const float spacing = (float)p_spacing;
		MaterialId m;
		if (s.cloud_block_on) {
			m = (MaterialId)s.cloud_material; // all of it its own block
		} else if (support) {
			m = (MaterialId)s.rock_at(fy);
		} else if (best_under) {
			m = (MaterialId)s.rock_at(fy); // the underside
		} else if (best < std::max(1.2f, spacing)) {
			m = (MaterialId)s.surface_material;
		} else if (best < std::max(s.soil_depth, 2.0f * spacing)) {
			m = (MaterialId)s.soil_material;
		} else {
			m = (MaterialId)s.rock_at(fy);
		}
		*r_material = m;
	}
	return best;
}

float VoxelWorld::add_clouds(int x, int y, int z, float p_density, float p_accuracy, int p_spacing, MaterialId *r_material) const {
	if (!settings.clouds_on() || p_density >= p_accuracy) {
		return p_density;
	}
	MaterialId m;
	const float c = generate_clouds(x, y, z, p_accuracy, p_spacing, r_material != nullptr ? &m : nullptr);
	if (c > p_density) {
		if (r_material != nullptr) {
			*r_material = m;
		}
		return c;
	}
	return p_density;
}

// --- Supports ----------------------------------------------------------------------
//
// Pillars under the clouds, from a cloud's underside down into the ground,
// widening (support_flare) where they meet each: one may stand in each
// support_cell square (support_amount of them do, where there's cloud
// enough over it), its middle at least support_margin() from the square's
// sides, so a point need only look at its own square's (the others are at
// least as far as the side plus that). clip_generate.cpp's supports() does
// the same on the GPU.

namespace {

uint32_t support_hash(uint32_t p_a, uint32_t p_b, uint32_t p_c) {
	uint32_t h = p_a * 0x8da6b343u ^ p_b * 0xd8163841u ^ p_c * 0xcb1ab31fu;
	h ^= h >> 16;
	h *= 0x7feb352du;
	h ^= h >> 15;
	h *= 0x846ca68bu;
	h ^= h >> 16;
	return h;
}

float support_random(uint32_t p_h) {
	return (float)(p_h >> 8) * (1.0f / 16777216.0f);
}

} // namespace

void VoxelWorld::support_in_cell(int p_cx, int p_cz, Support &r_support) const {
	// (Per thread, direct-mapped: the points of a square ask for its one.)
	struct Entry {
		const VoxelWorld *world = nullptr;
		uint32_t version = 0;
		int cx = 0, cz = 0;
		Support support;
	};
	constexpr int SLOTS = 256;
	thread_local Entry cache[SLOTS];
	Entry &e = cache[((uint32_t)p_cx * 73856093u ^ (uint32_t)p_cz * 83492791u) & (SLOTS - 1)];
	if (e.world == this && e.version == settings_version && e.cx == p_cx && e.cz == p_cz) {
		r_support = e.support;
		return;
	}
	const IslandSettings &s = settings;
	Support &sp = e.support;
	sp = Support();
	const int N = s.support_cells;
	const uint32_t wx = (uint32_t)(((p_cx % N) + N) % N), wz = (uint32_t)(((p_cz % N) + N) % N);
	const uint32_t h = support_hash(wx, wz, (uint32_t)s.seed);
	if (support_random(h) < s.support_amount) {
		const float C = s.support_cell, m = s.support_margin();
		const float room = std::max(C - 2.0f * m, 0.0f);
		sp.x = (float)p_cx * C + m + room * support_random(support_hash(h, 1u, 0u));
		sp.z = (float)p_cz * C + m + room * support_random(support_hash(h, 2u, 0u));
		// From the lowest layer with a cloud thick enough over it.
		for (int l = 0; l < s.cloud_layers; l++) {
			const float c = s.cloud_height(cloud_cover(sp.x, sp.z, l));
			const float thickness = c * (2.0f - s.cloud_flatness);
			if (thickness < 2.0f * s.support_width) {
				continue;
			}
			const float base = s.cloud_altitude + (float)l * s.cloud_layer_gap;
			sp.underside = base - c * (1.0f - s.cloud_flatness);
			sp.top = sp.underside + std::min(s.support_width + s.cloud_puffiness, thickness * 0.5f);
			if (s.world_type == WORLD_TERRAIN) {
				sp.ground = terrain_base_height(std::floor(sp.x + 0.5f), std::floor(sp.z + 0.5f));
				sp.bottom = sp.ground - s.support_reach() - s.overhang;
			} else {
				sp.ground = s.support_floor;
				sp.bottom = s.support_floor;
			}
			sp.exists = sp.bottom < sp.underside - s.support_width;
			break;
		}
	}
	e.world = this;
	e.version = settings_version;
	e.cx = p_cx;
	e.cz = p_cz;
	r_support = sp;
}

float VoxelWorld::supports(int x, int y, int z, float p_far, MaterialId *r_material) const {
	const IslandSettings &s = settings;
	const float C = s.support_cell;
	const float fx = (float)x, fy = (float)y, fz = (float)z;
	const int cx = (int)std::floor(fx / C), cz = (int)std::floor(fz / C);
	const float lx = fx - (float)cx * C, lz = fz - (float)cz * C;
	// The other squares' are at least this far.
	const float edge = std::min(std::min(lx, C - lx), std::min(lz, C - lz));
	float best = -std::min(edge + s.support_margin() - s.support_reach(), p_far);
	if (r_material != nullptr) {
		*r_material = (MaterialId)s.rock_at(fy);
	}
	Support sp;
	support_in_cell(cx, cz, sp);
	if (!sp.exists) {
		return best;
	}
	const float dx = fx - sp.x, dz = fz - sp.z;
	const float across = std::sqrt(dx * dx + dz * dz);
	if (across - s.support_reach() >= -best) {
		return best; // (no nearer than the others)
	}
	// Its radius at this height: flaring out over 3 radii to the cloud and
	// the ground (changing at most `flare * 2 / 3` a voxel up).
	const float W = s.support_width, L = 3.0f * W, flare = s.support_flare;
	auto bump = [&](float p_t) {
		const float u = std::clamp(1.0f - p_t / L, 0.0f, 1.0f);
		return u * u;
	};
	const float radius = W * (1.0f + flare * (bump(sp.underside - fy) + bump(fy - sp.ground)));
	const float k = flare * 2.0f / 3.0f;
	const float d = std::min((radius - across) / std::sqrt(1.0f + k * k), std::min(sp.top - fy, fy - sp.bottom));
	return std::max(best, d);
}

// --- Caves world --------------------------------------------------------------------
//
// Rock everywhere but where a 3D field (two octaves, squashed by
// cavern_stretch) passes cavern_threshold(): caverns, joined by the terrain's
// tunnels. Floors (open above, rock below) get the surface and soil.

float VoxelWorld::cavern_field(int x, int y, int z) const {
	const IslandSettings &s = settings;
	const float stretch = 1.0f / s.cavern_stretch;
	if (!s.depth_shape_on()) {
		return (tiled_noise(perlin, (float)x, (float)y, (float)z, s.cavern_size, stretch) +
					   0.5f * tiled_noise(perlin_caves, (float)x, (float)y, (float)z, s.cavern_size * 0.5f, stretch)) *
				(1.0f / 1.5f);
	}
	// Depth: taller blobs (read at cavern_y()), the finer layer fading.
	const float fy = cavern_y((float)y);
	const float fine = 0.5f * (1.0f - s.depth_melt * depth_at((float)y));
	return (tiled_noise(perlin, (float)x, fy, (float)z, s.cavern_size, stretch) +
				   fine * tiled_noise(perlin_caves, (float)x, fy, (float)z, s.cavern_size * 0.5f, stretch)) *
			(1.0f / 1.5f);
}

float VoxelWorld::tunnels(int x, int y, int z, float p_far) const {
	const float f = settings.cave_frequency();
	const float per_unit = 1.0f / (2.2f * 1.5f * f);
	const float a = tiled_noise(perlin, (float)x, (float)y, (float)z, 1.0f / f, 1.5f);
	if ((std::abs(a) - settings.cave_width) * per_unit >= p_far) {
		return p_far;
	}
	const float b = tiled_noise(perlin_caves, (float)x, (float)y, (float)z, 1.0f / f, 1.5f);
	return std::min((std::sqrt(a * a + b * b) - settings.cave_width) * per_unit, p_far);
}

float VoxelWorld::generate_caves(int x, int y, int z, float p_accuracy, int p_spacing, MaterialId *r_material) const {
	const IslandSettings &s = settings;
	// The field changes up to ~2.2 per lattice unit an octave (the second's
	// lattice twice as fine, half as strong), faster vertically when squashed.
	// (Depth: the threshold and the fading layer change too, slowly.)
	const float per_voxel = (2.2f + 2.2f) / 1.5f * std::max(1.0f, 1.0f / s.cavern_stretch) / s.cavern_size +
			(s.depth_fill + 0.5f * s.depth_melt / 1.5f) / (float)s.world_height;
	auto cavern = [&](int py) { return (cavern_threshold_at((float)py) - cavern_field(x, py, z)) / per_voxel; };
	float d = cavern(y);
	bool tunnel = false;
	if (s.caves && p_spacing <= 4 && d > -p_accuracy) {
		const float t = tunnels(x, y, z, std::min(d, p_accuracy));
		if (t < d) {
			d = t;
			tunnel = true;
		}
	}
	if (r_material != nullptr) {
		const float spacing = (float)p_spacing;
		const float soil = std::max(s.soil_depth, 2.0f * spacing);
		MaterialId m = (MaterialId)s.rock_at((float)y);
		if (!tunnel && d < soil && d > -soil) {
			// A floor: open a little above, rock a little below.
			const int up = (int)std::ceil(soil) + 1;
			if (cavern(y + up) < 0.0f && cavern(y - 2) > 0.0f) {
				m = d < std::max(1.2f, spacing) ? (MaterialId)s.surface_material : (MaterialId)s.soil_material;
			}
		}
		*r_material = m;
	}
	return d;
}

int VoxelWorld::octaves_for_scale(int p_scale) const {
	// All of them, at every scale. Dropping octaves too fine for the spacing
	// makes coarse levels a smoother but different shape, up to `detail`
	// voxels off; shadow rays reaching far-away terrain through those levels
	// then hit (or miss) surface that isn't there in full detail. With every
	// octave, a coarse level's samples are exactly the full-detail values.
	(void)p_scale;
	return settings.octaves;
}

bool VoxelWorld::find_island(const Vector3 &p_near, Vector3 &r_top) const {
	if (settings.world_type == WORLD_CLOUDS) {
		// The nearest good thick cloud of the lowest layer, by columns
		// spiralling out (its top, at the middle of the column).
		const int x0 = (int)std::floor(p_near.x), z0 = (int)std::floor(p_near.z);
		const float want = settings.cloud_thickness * 0.6f;
		for (int ring = 0; ring <= 64; ring++) {
			for (int k = -ring; k <= ring; k++) {
				for (int side = 0; side < 4; side++) {
					const int dx = side == 0 ? k : side == 1 ? ring : side == 2 ? -k : -ring;
					const int dz = side == 0 ? -ring : side == 1 ? k : side == 2 ? ring : -k;
					if (ring > 0 && std::abs(k) == ring && side > 1) {
						continue; // (corners once)
					}
					const int x = x0 + dx * 16, z = z0 + dz * 16;
					CloudColumn column;
					cloud_column(wrap_xz(x), wrap_xz(z), column);
					if (column.height[0] > want) {
						r_top = Vector3((float)x, settings.cloud_altitude + column.height[0], (float)z);
						return true;
					}
				}
			}
		}
		return false;
	}
	if (settings.world_type == WORLD_CAVES) {
		// Open air over a floor, nearest the point first.
		constexpr int CAVE_HEADROOM = 56; // (the game's player is 40 tall)
		const int x0 = (int)std::floor(p_near.x), y0 = (int)std::floor(p_near.y), z0 = (int)std::floor(p_near.z);
		// Failing that (caves too tight, or too open to have floors): the
		// floor with the most air over it.
		int roomiest = 0;
		Vector3 fallback;
		for (int ring = 0; ring <= 24; ring++) {
			if (roomiest > 0 && ring > 6) {
				break;
			}
			for (int dz = -ring; dz <= ring; dz++) {
				for (int dx = -ring; dx <= ring; dx++) {
					if (std::max(std::abs(dx), std::abs(dz)) != ring) {
						continue;
					}
					const int x = wrap_xz(x0 + dx * 12), z = wrap_xz(z0 + dz * 12);
					// Down the column once (400 voxels each way): every floor
					// (open air over rock) with CAVE_HEADROOM open over it,
					// keeping the nearest.
					const int top = std::min(y0 + 400, y_max() - 9), bottom = std::max(y0 - 400, y_min() + 2);
					int open = 0; // air voxels in a row above y
					int found = (1 << 30);
					for (int y = top; y >= bottom; y--) {
						if (generate_ground(x, y, z, settings.octaves, DENSITY_CLAMP, 1) <= 0.0f) {
							open++;
							continue;
						}
						const int f = y + 1; // the floor: the lowest air
						bool room = open > CAVE_HEADROOM;
						for (int h = 8; room && h <= CAVE_HEADROOM - 8; h += 4) {
							room = generate_ground(x, f + h, z, settings.octaves, DENSITY_CLAMP, 1) < -6.0f; // (not just a crack)
						}
						if (room && std::abs(f - y0) < std::abs(found - y0)) {
							found = f;
						}
						if (open > roomiest) {
							roomiest = open;
							fallback = Vector3((float)(x0 + dx * 12), (float)f, (float)(z0 + dz * 12));
						}
						open = 0;
					}
					if (found != (1 << 30)) {
						r_top = Vector3((float)(x0 + dx * 12), (float)found, (float)(z0 + dz * 12));
						return true;
					}
				}
			}
		}
		if (roomiest > 0) {
			r_top = fallback;
			return true;
		}
		return false;
	}
	if (settings.world_type == WORLD_TERRAIN) {
		const int x = (int)std::floor(p_near.x), z = (int)std::floor(p_near.z);
		float h, slope;
		terrain_height(wrap_xz(x), wrap_xz(z), h, slope);
		r_top = Vector3((float)x, h, (float)z);
		return true;
	}
	const int C = settings.cell_size;
	const Vector3i home(floor_div((int)std::floor(p_near.x), C), floor_div((int)std::floor(p_near.y), C), floor_div((int)std::floor(p_near.z), C));
	float nearest = 1e30f;
	for (int z = -3; z <= 3; z++) {
		for (int y = -3; y <= 3; y++) {
			for (int x = -3; x <= 3; x++) {
				Island island;
				if (island_in_cell(home + Vector3i(x, y, z), island) && island.centre.distance_to(p_near) < nearest) {
					nearest = island.centre.distance_to(p_near);
					r_top = island.centre;
				}
			}
		}
	}
	return nearest < 1e30f;
}

int8_t VoxelWorld::encode_texel(float p_voxels, int p_level) {
	const float q = std::nearbyint(p_voxels * 16.0f / (float)(1 << p_level));
	return (int8_t)std::clamp(q, (float)-DENSITY_LIMIT, (float)DENSITY_LIMIT);
}

// --- Chunks ----------------------------------------------------------------------

Vector3i VoxelWorld::wrap_chunk(const Vector3i &p_chunk) const {
	const int n = settings.world_size / CHUNK;
	return Vector3i(p_chunk.x & (n - 1), p_chunk.y, p_chunk.z & (n - 1));
}

bool VoxelWorld::chunk_in_world(const Vector3i &p_chunk) const {
	return p_chunk.y >= y_min() / CHUNK && p_chunk.y < y_max() / CHUNK;
}

const VoxelWorld::Chunk *VoxelWorld::chunk_at(const Vector3i &p_chunk) const {
	if (chunks.empty() || !chunk_in_world(p_chunk)) {
		return nullptr;
	}
	Vector3i w = wrap_chunk(p_chunk);
	w.y -= y_min() / CHUNK;
	return &chunks[chunk_index(w)];
}

VoxelWorld::Chunk *VoxelWorld::chunk_at(const Vector3i &p_chunk) {
	return const_cast<Chunk *>(static_cast<const VoxelWorld *>(this)->chunk_at(p_chunk));
}

bool VoxelWorld::uniform_chunk(const Vector3i &p_chunk, int8_t &r_density, MaterialId &r_material, const VoxelWorld *p_owner) const {
	const VoxelWorld &owner = p_owner != nullptr ? *p_owner : *this;
	if (settings.world_type == WORLD_TERRAIN || settings.world_type == WORLD_CAVES) {
		return false; // see generate_terrain_column()
	}
	if (settings.floor_on && (float)(p_chunk.y * CHUNK) <= settings.floor_top() + DENSITY_CLAMP * settings.floor_lipschitz() + 1.0f) {
		return false; // (the floor may reach it)
	}
	if (settings.world_type == WORLD_CLOUDS) {
		// Above or below every cloud: sky.
		const float y0 = (float)(p_chunk.y * CHUNK), y1 = y0 + CHUNK - 1;
		const float pad = DENSITY_CLAMP + 1.0f;
		if ((y0 > settings.clouds_top() + pad || y1 < settings.clouds_bottom() - pad) && !owner.features_touch_chunk(p_chunk, DENSITY_CLAMP + 1.0f)) {
			r_density = -DENSITY_LIMIT;
			r_material = MAT_STONE;
			return true;
		}
		return false;
	}
	// Islands: the generator's distance is a lower bound on the true one
	// (nearly: the rocky noise can reach a little past `detail`), so if the
	// chunk's centre is farther than half its diagonal plus the clamp, with
	// room to spare, from any island, every point is clamped air.
	const Vector3i centre = p_chunk * CHUNK + Vector3i(CHUNK / 2, CHUNK / 2, CHUNK / 2);
	const float d = generate_ground_self(centre.x, centre.y, centre.z, settings.octaves, 1e6f, 1, nullptr);
	if (d < -(CHUNK * 0.87f + DENSITY_CLAMP + 1.0f + settings.detail) && !owner.features_touch_chunk(p_chunk, DENSITY_CLAMP + 1.0f)) {
		r_density = -DENSITY_LIMIT;
		r_material = MAT_STONE;
		return true;
	}
	return false;
}

void VoxelWorld::store_chunk(const std::vector<int8_t> &p_density, std::vector<MaterialId> &r_materials, Chunk &r_chunk) {
	bool uniform = true;
	for (int i = 0; i < CHUNK_POINTS; i++) {
		// Air this far from any surface never shows its material: make it
		// all alike, so empty chunks fold to one value.
		if (p_density[i] == -DENSITY_LIMIT) {
			r_materials[i] = MAT_STONE;
		}
		uniform &= p_density[i] == p_density[0] && r_materials[i] == r_materials[0];
	}
	r_chunk = Chunk();
	if (uniform) {
		r_chunk.uniform_density = p_density[0];
		r_chunk.uniform_material = r_materials[0];
	} else {
		r_chunk.full = p_density;
		r_chunk.full_materials = r_materials;
	}
}

void VoxelWorld::generate_chunk(const Vector3i &p_chunk, Chunk &r_chunk, const VoxelWorld *p_owner) const {
	r_chunk = Chunk();
	if (!biomes_on() && uniform_chunk(p_chunk, r_chunk.uniform_density, r_chunk.uniform_material, p_owner)) {
		return;
	}
	const VoxelWorld &owner = p_owner != nullptr ? *p_owner : *this;
	thread_local std::vector<int8_t> density;
	thread_local std::vector<MaterialId> materials;
	density.resize(CHUNK_POINTS);
	materials.resize(CHUNK_POINTS);
	const Vector3i o = p_chunk * CHUNK;
	size_t i = 0;
	for (int z = 0; z < CHUNK; z++) {
		for (int y = 0; y < CHUNK; y++) {
			for (int x = 0; x < CHUNK; x++, i++) {
				// (As generate(), with the owner's features.)
				const int wx = wrap_xz(o.x + x), wz = wrap_xz(o.z + z);
				float d = generate_ground(wx, o.y + y, wz, settings.octaves, DENSITY_CLAMP, 1, &materials[i]);
				if (!owner.feature_defs.empty()) {
					d = owner.add_features(wx, o.y + y, wz, d, DENSITY_CLAMP, &materials[i]);
				}
				density[i] = quantize_density(d);
			}
		}
	}
	store_chunk(density, materials, r_chunk);
}

void VoxelWorld::column_info(int p_cx, int p_cz, ColumnInfo &r_info) const {
	// The ground heights of the column's 32 x 32 points and one beyond on
	// each side, evaluated exactly as terrain_height() does (same
	// coordinates, same arithmetic), so what's built from them equals
	// generate().
	constexpr int N = CHUNK + 2;
	const int bx = p_cx * CHUNK, bz = p_cz * CHUNK; // wrapped: 0 .. world_size - 1
	float raws[N * N], grid[N * N];
	for (int j = 0; j < N; j++) {
		for (int i = 0; i < N; i++) {
			// Corners aren't needed.
			raws[j * N + i] = (i == 0 || i == N - 1) && (j == 0 || j == N - 1) ? 0.0f : terrain_raw_height((float)(bx + i - 1), (float)(bz + j - 1));
			grid[j * N + i] = terrace(raws[j * N + i]);
		}
	}
	r_info.columns.resize((size_t)CHUNK * CHUNK);
	r_info.low = 1e30f;
	r_info.high = -1e30f;
	r_info.steepest = 0.0f;
	for (int j = 0; j < CHUNK; j++) {
		for (int i = 0; i < CHUNK; i++) {
			auto g = [&](int di, int dj) { return grid[(j + 1 + dj) * N + (i + 1 + di)]; };
			auto r = [&](int di, int dj) { return raws[(j + 1 + dj) * N + (i + 1 + di)]; };
			const float gx = (g(1, 0) - g(-1, 0)) * 0.5f;
			const float gz = (g(0, 1) - g(0, -1)) * 0.5f;
			const float h = g(0, 0), slope = std::sqrt(gx * gx + gz * gz);
			TerrainColumn &c = r_info.columns[(size_t)j * CHUNK + i];
			c.height = h;
			c.slope = slope;
			c.raw = r(0, 0);
			const float rgx = (r(1, 0) - r(-1, 0)) * 0.5f, rgz = (r(0, 1) - r(0, -1)) * 0.5f;
			c.raw_slope = std::sqrt(rgx * rgx + rgz * rgz);
			// The column's range takes in the neighbours too (edge points
			// look one voxel beyond).
			for (float v : { h, g(1, 0), g(-1, 0), g(0, 1), g(0, -1) }) {
				r_info.low = std::min(r_info.low, v);
				r_info.high = std::max(r_info.high, v);
			}
			// (Distances shrunk by terrace_safety(): as if this steep.)
			r_info.steepest = std::max(r_info.steepest, settings.terrace_height > 0.0f ? terrace_steepest(c, DENSITY_CLAMP * c.raw_slope + 1.0f, DENSITY_CLAMP * c.raw_slope + 1.0f) : slope);
		}
	}
}

float VoxelWorld::generated_column_top(int p_cx, int p_cz) const {
	if (settings.world_type != WORLD_TERRAIN || biomes_on()) {
		return (float)y_max();
	}
	return cached_column_info(p_cx, p_cz).high + settings.overhang + settings.terrace_height + feature_reach + 2.0f;
}

float VoxelWorld::generated_ground_height(int p_x, int p_z) const {
	const float x = (float)wrap_xz(p_x), z = (float)wrap_xz(p_z);
	if (biomes_on()) {
		float raw, terraced;
		blended_heights(x, z, raw, terraced);
		return terraced;
	}
	return terrace(terrain_raw_height(x, z));
}

float VoxelWorld::generated_ground_slack() const {
	float overhang = settings.overhang;
	for (int b = 1; b < biome_layout.count; b++) {
		overhang = std::max(overhang, biome_world(b).settings.overhang);
	}
	return overhang + (biomes_on() ? 6.0f : 3.0f);
}

const VoxelWorld::ColumnInfo &VoxelWorld::cached_column_info(int p_cx, int p_cz) const {
	const int key = p_cz * chunk_counts.x + p_cx;
	auto it = column_cache.find(key);
	if (it != column_cache.end()) {
		return it->second;
	}
	if (column_cache.size() >= 1024) {
		column_cache.clear();
	}
	ColumnInfo &info = column_cache[key];
	column_info(p_cx, p_cz, info);
	return info;
}

int8_t VoxelWorld::terrain_point(int x, int y, int z, const TerrainColumn &p_column, MaterialId *r_material) const {
	return quantize_density(terrain_value(x, y, z, p_column, r_material));
}

float VoxelWorld::terrain_value(int x, int y, int z, const TerrainColumn &p_column, MaterialId *r_material) const {
	// As generate_ground() for a point of the world (x and z wrapped, y
	// within the limits) whose column's height is known.
	const float fy = (float)y;
	const float top = terrain_top(), floor_y = terrain_bottom() - settings.cave_depth;
	float d;
	if (fy > top + DENSITY_CLAMP) {
		*r_material = (MaterialId)settings.surface_material;
		d = -(fy - top);
	} else if (fy < floor_y - DENSITY_CLAMP) {
		*r_material = (MaterialId)settings.rock_at(fy);
		d = floor_y - fy;
	} else {
		d = generate_terrain_at(x, y, z, p_column, DENSITY_CLAMP, 1, r_material);
	}
	d = add_clouds(x, y, z, d, DENSITY_CLAMP, 1, r_material);
	d = add_structures(x, y, z, d, DENSITY_CLAMP, r_material, p_column.height, p_column.slope);
	if (settings.depth_blocks_on) {
		*r_material = depth_block(x, y, z, *r_material);
	}
	*r_material = add_ores(x, y, z, *r_material);
	return d;
}

void VoxelWorld::generate_terrain_chunk(const Vector3i &p_chunk, const ColumnInfo &p_info, Chunk &r_chunk, const VoxelWorld *p_owner) const {
	r_chunk = Chunk();
	const VoxelWorld &owner = p_owner != nullptr ? *p_owner : *this;
	// generate_terrain_at(): ((h - y) / sqrt(1 + slope^2) +- overhang) /
	// overhang_lipschitz(), stored clamped to DENSITY_CLAMP: every point of a
	// chunk this far above (below) the ground is clamped sky (rock).
	const float clamped = (DENSITY_CLAMP * settings.overhang_lipschitz() + settings.overhang) * std::sqrt(1.0f + p_info.steepest * p_info.steepest) + 1.0f;
	const float deep = std::max(clamped + 4.0f, settings.caves ? settings.cave_depth + 1.0f : 0.0f);
	const float y0 = (float)(p_chunk.y * CHUNK), y1 = y0 + CHUNK - 1;
	// Features reaching into it: unioned in at each point (as generate()).
	thread_local std::vector<std::pair<const FeatureInstance *, Vector3>> near;
	near.clear();
	if (!owner.feature_defs.empty()) {
		const Vector3 lo = Vector3(wrap_chunk(p_chunk) * CHUNK) - Vector3(1, 1, 1) * DENSITY_CLAMP;
		owner.for_each_feature(lo, lo + Vector3(1, 1, 1) * (CHUNK - 1 + 2 * DENSITY_CLAMP), [&](const FeatureInstance &p_instance, const Vector3 &p_shift) {
			near.emplace_back(&p_instance, p_shift);
		});
	}
	// (Clouds over the ground: the chunk may reach them.)
	const bool clouds = settings.clouds_on() && y1 >= settings.clouds_bottom() - DENSITY_CLAMP - 1.0f && y0 <= settings.clouds_top() + DENSITY_CLAMP + 1.0f;
	// (Structures: none of them past their own span.)
	float structure_low = 1e30f, structure_high = -1e30f;
	if (settings.structures_on()) {
		const Vector3i w = wrap_chunk(p_chunk) * CHUNK;
		structures_span((float)w.x, (float)w.z, (float)(w.x + CHUNK - 1), (float)(w.z + CHUNK - 1), structure_low, structure_high);
	}
	if (y0 > p_info.high + clamped && y0 > structure_high + DENSITY_CLAMP + 1.0f && near.empty() && !clouds) {
		r_chunk.uniform_density = -DENSITY_LIMIT; // sky
		r_chunk.uniform_material = MAT_STONE; // (as store_chunk() makes far air)
		return;
	}
	thread_local std::vector<int8_t> density;
	thread_local std::vector<MaterialId> materials;
	const Vector3i o = wrap_chunk(p_chunk) * CHUNK;
	if (y1 < p_info.low - deep && y1 < structure_low - DENSITY_CLAMP - 1.0f) {
		// Rock below the deepest tunnels: all stone, but for its ores.
		bool ores = false;
		if (settings.ores_on) {
			density.assign(CHUNK_POINTS, (int8_t)DENSITY_LIMIT);
			materials.resize(CHUNK_POINTS);
			size_t n = 0;
			for (int z = 0; z < CHUNK; z++) {
				for (int y = 0; y < CHUNK; y++) {
					for (int x = 0; x < CHUNK; x++, n++) {
						materials[n] = add_ores(o.x + x, o.y + y, o.z + z, MAT_STONE);
						ores = ores || materials[n] != MAT_STONE;
					}
				}
			}
		}
		if (!ores) {
			r_chunk.uniform_density = DENSITY_LIMIT;
			r_chunk.uniform_material = MAT_STONE;
			return;
		}
		store_chunk(density, materials, r_chunk);
		return;
	}
	density.resize(CHUNK_POINTS);
	materials.resize(CHUNK_POINTS);
	size_t n = 0;
	for (int z = 0; z < CHUNK; z++) {
		for (int y = 0; y < CHUNK; y++) {
			for (int x = 0; x < CHUNK; x++, n++) {
				const size_t c = (size_t)z * CHUNK + x;
				float d = terrain_value(o.x + x, o.y + y, o.z + z, p_info.columns[c], &materials[n]);
				if (!near.empty() && d < DENSITY_CLAMP) {
					const Vector3 p((float)(o.x + x), (float)(o.y + y), (float)(o.z + z));
					for (const auto &[instance, shift] : near) {
						MaterialId m;
						const float v = owner.feature_value(*instance, p - shift, &m);
						if (v > d) {
							d = v;
							materials[n] = m;
						}
					}
				}
				density[n] = quantize_density(d);
			}
		}
	}
	store_chunk(density, materials, r_chunk);
}

// --- Features ---------------------------------------------------------------------
//
// Each terrain region (FEATURE_REGION voxels square) or island (its cell)
// gets its features planned once, from the seed: every feature's tries pick
// spots, find the generated ground there (features don't grow on features),
// and keep the ones the feature grows on. generate() then unions the
// planned shapes into the ground wherever they reach.

namespace {

inline int wrap_index(int p_value, int p_count) {
	const int m = p_value % p_count;
	return m < 0 ? m + p_count : m;
}

inline bool boxes_meet(const Vector3 &a_lo, const Vector3 &a_hi, const Vector3 &b_lo, const Vector3 &b_hi) {
	return a_lo.x <= b_hi.x && a_hi.x >= b_lo.x && a_lo.y <= b_hi.y && a_hi.y >= b_lo.y && a_lo.z <= b_hi.z && a_hi.z >= b_lo.z;
}

} // namespace

void VoxelWorld::set_features(std::vector<FeatureShape> &&p_shapes, std::vector<FeatureDef> &&p_defs) {
	std::unique_lock<std::shared_mutex> lock(feature_lock);
	feature_shapes = std::move(p_shapes);
	feature_defs = std::move(p_defs);
	// Each shape's copies for the coarser levels (made once, here).
	feature_base_count = (int)feature_shapes.size();
	std::vector<FeatureShape> coarse(feature_base_count * FEATURE_COARSE_LEVELS);
	WorkerPool::get().run((int)coarse.size(), [&](int i) {
		coarse[i] = coarse_feature_shape(feature_shapes[i / FEATURE_COARSE_LEVELS], 2 << (i % FEATURE_COARSE_LEVELS));
	});
	for (FeatureShape &c : coarse) {
		feature_shapes.push_back(std::move(c));
	}
	feature_regions.clear();
	update_feature_reach();
	settings_version = next_settings_version();
}

// A feature shape as the clipmap level with points p_spacing apart should
// sample it. Sampled every p_spacing voxels, a branch thinner than that
// falls between the samples: the tree showed in pieces from afar, filling
// in as one came closer. As keep_thin() does for edited ground: where the
// shape round a point is thin (nothing within two spacings is THICK
// spacings deep), its value is raised by however much thinner than that
// the solid within a spacing of it is, fattening the thin parts into a
// whole tube the level's interpolation keeps. The grid grows a spacing
// each way for what's fattened past it. (In the shape's grid units, as if
// at its own size: a placement's size only changes how fat.)
FeatureShape VoxelWorld::coarse_feature_shape(const FeatureShape &p_shape, int p_spacing) {
	const float THICK = 0.65f; // as keep_thin()
	const float vs = std::max(p_shape.voxel_size, 1e-3f);
	const int r1 = std::max((int)std::lround(p_spacing / vs), 1); // a spacing, in grid points
	const float want = THICK * p_spacing / vs;
	const int pad = r1 + 1;
	const Vector3i n0 = p_shape.size, n = n0 + Vector3i(2 * pad, 2 * pad, 2 * pad);
	const size_t count = (size_t)n.x * n.y * n.z;
	FeatureShape out = p_shape;
	out.size = n;
	out.origin = p_shape.origin - Vector3(pad, pad, pad) * vs;
	out.density.assign(count, -DENSITY_CLAMP);
	out.materials.assign(count, MAT_STONE);
	auto at = [&](const Vector3i &p_n, int x, int y, int z) { return ((size_t)z * p_n.y + y) * p_n.x + x; };
	// The shape's values on the grown grid (past its edge: as feature_value()).
	for (int z = 0; z < n.z; z++) {
		for (int y = 0; y < n.y; y++) {
			for (int x = 0; x < n.x; x++) {
				const Vector3i g(x - pad, y - pad, z - pad);
				const Vector3i c = g.clamp(Vector3i(), n0 - Vector3i(1, 1, 1));
				const float v = p_shape.density[at(n0, c.x, c.y, c.z)];
				const float o = Vector3(g - c).length();
				out.density[at(n, x, y, z)] = o <= 0.0f ? v : (v > 0.0f ? -o : -std::sqrt(o * o + v * v));
				out.materials[at(n, x, y, z)] = p_shape.materials[at(n0, c.x, c.y, c.z)];
			}
		}
	}
	// Box maxima, one axis at a time: the most solid within p_r points.
	auto box_max = [&](const std::vector<float> &p_in, int p_r) {
		std::vector<float> a = p_in, b(count);
		for (int axis = 0; axis < 3; axis++) {
			const int len = n[axis];
			const size_t stride = axis == 0 ? 1 : (axis == 1 ? (size_t)n.x : (size_t)n.x * n.y);
			for (size_t i = 0; i < count; i++) {
				const int x = (int)(i % n.x), y = (int)(i / n.x % n.y), z = (int)(i / ((size_t)n.x * n.y));
				const int along = axis == 0 ? x : (axis == 1 ? y : z);
				const int lo = std::max(along - p_r, 0), hi = std::min(along + p_r, len - 1);
				float best = -INFINITY;
				const size_t base = i - (size_t)along * stride;
				for (int k = lo; k <= hi; k++) {
					best = std::max(best, a[base + (size_t)k * stride]);
				}
				b[i] = best;
			}
			std::swap(a, b);
		}
		return a;
	};
	const std::vector<float> deep = box_max(out.density, r1);
	const std::vector<float> deeper = box_max(deep, r1); // within two spacings
	// Which points carry a solid's material: solid ones, then (a ring at a
	// time, out to a spacing) the air next to them. A fattened point takes
	// the nearest's: its own, as air, could be anything (stone, often).
	std::vector<uint8_t> has(count, 0);
	for (size_t i = 0; i < count; i++) {
		has[i] = out.density[i] > 0.0f;
	}
	for (size_t i = 0; i < count; i++) {
		if (deep[i] > 0.0f && deep[i] < want && deeper[i] < want) {
			out.density[i] = std::min(out.density[i] + (want - deep[i]), DENSITY_CLAMP);
		}
	}
	const ptrdiff_t steps[6] = { 1, -1, n.x, -n.x, (ptrdiff_t)n.x * n.y, -(ptrdiff_t)n.x * n.y };
	for (int ring = 0; ring <= r1; ring++) {
		std::vector<uint8_t> next = has;
		for (size_t i = 0; i < count; i++) {
			if (has[i]) {
				continue;
			}
			const int x = (int)(i % n.x), y = (int)(i / n.x % n.y), z = (int)(i / ((size_t)n.x * n.y));
			const bool inner[6] = { x + 1 < n.x, x > 0, y + 1 < n.y, y > 0, z + 1 < n.z, z > 0 };
			for (int k = 0; k < 6; k++) {
				if (inner[k] && has[i + steps[k]]) {
					out.materials[i] = out.materials[i + steps[k]];
					next[i] = 1;
					break;
				}
			}
		}
		has.swap(next);
	}
	return out;
}

void VoxelWorld::update_feature_reach() {
	// (Features are as big as the world: world_scale.)
	const float k = settings.world_scale;
	feature_reach = 0.0f;
	feature_reach_xz = 0.0f;
	for (const FeatureDef &def : feature_defs) {
		for (int i : def.shapes) {
			const FeatureShape &shape = feature_shapes[i]; // (its own: the coarse copies only fatten within the margin)
			const float reach = (shape.reach + def.sink) * def.scale_max * k + 1.0f;
			feature_reach = std::max(feature_reach, reach);
			// (Leaning with the ground, its height swings sideways.)
			feature_reach_xz = std::max(feature_reach_xz, def.follow_slope > 0.0f ? reach : shape.reach_xz * def.scale_max * k + 1.0f);
		}
	}
}

const VoxelWorld::FeatureRegion &VoxelWorld::feature_region(const Vector3i &p_key) const {
	// Points next to each other ask for the same few regions: a small
	// per-thread cache in front of the shared map.
	struct Slot {
		const VoxelWorld *world = nullptr;
		uint32_t version = 0;
		Vector3i key;
		const FeatureRegion *region = nullptr;
	};
	constexpr int SLOTS = 256;
	thread_local Slot cache[SLOTS];
	Slot &slot = cache[((uint32_t)p_key.x * 73856093u ^ (uint32_t)p_key.y * 19349663u ^ (uint32_t)p_key.z * 83492791u) & (SLOTS - 1)];
	if (slot.world == this && slot.version == settings_version && slot.key == p_key) {
		return *slot.region;
	}
	const FeatureRegion *found = nullptr;
	{
		std::shared_lock<std::shared_mutex> lock(feature_lock);
		auto it = feature_regions.find(p_key);
		if (it != feature_regions.end()) {
			found = it->second.get();
		}
	}
	if (found == nullptr) {
		// Planned outside the lock (another thread may plan it too: the
		// same, as it's all from the seed; the first one kept).
		std::unique_ptr<FeatureRegion> planned = std::make_unique<FeatureRegion>();
		plan_features(p_key, *planned);
		std::unique_lock<std::shared_mutex> lock(feature_lock);
		std::unique_ptr<FeatureRegion> &entry = feature_regions[p_key];
		if (entry == nullptr) {
			entry = std::move(planned);
		}
		found = entry.get();
	}
	slot.world = this;
	slot.version = settings_version;
	slot.key = p_key;
	slot.region = found;
	return *found;
}

void VoxelWorld::plan_features(const Vector3i &p_key, FeatureRegion &r_region) const {
	// Ground, clouds and caves worlds: square regions over the whole world;
	// islands worlds: each island (its cell).
	const bool terrain = settings.world_type != WORLD_ISLANDS;
	Island island;
	if (!terrain && !island_in_cell(p_key, island)) {
		return;
	}
	const float k = settings.world_scale;
	const float G = (float)FEATURE_REGION;
	const float area = terrain ? G * G : (float)Math_PI * island.radius * island.radius;
	// The heights a column of it reaches (where tries look).
	float top, bottom;
	if (!terrain) {
		top = island.centre.y + settings.detail + 3.0f;
		bottom = island.centre.y - island.depth;
	} else if (settings.world_type == WORLD_CLOUDS) {
		top = settings.clouds_top();
		bottom = settings.clouds_bottom();
	} else if (settings.world_type == WORLD_CAVES) {
		top = (float)y_max() - 2.0f;
		bottom = (float)y_min() + 2.0f;
	} else {
		top = terrain_top();
		bottom = terrain_bottom() - settings.cave_depth;
	}
	auto density = [&](float px, float py, float pz) {
		return generate_ground(wrap_xz((int)std::floor(px)), (int)std::floor(py), wrap_xz((int)std::floor(pz)), settings.octaves, DENSITY_CLAMP, 1, nullptr);
	};
	std::vector<Vector3> taken; // where this region's features stand
	for (const FeatureDef &def : feature_defs) {
		if (!(def.world_types & (1u << settings.world_type)) || def.shapes.empty()) {
			continue;
		}
		const bool open = def.placement == FEATURE_GROUND || def.placement == FEATURE_FLOATING;
		if (open && settings.world_type == WORLD_CAVES) {
			continue; // (no tops to grow on)
		}
		uint64_t state = (uint64_t)settings.seed * 0x9E3779B97F4A7C15ull ^ def.id_hash ^ (uint64_t)(uint32_t)p_key.x * 0xD6E8FEB86659FD93ull ^
				(uint64_t)(uint32_t)p_key.y * 0xC2B2AE3D27D4EB4Full ^ (uint64_t)(uint32_t)p_key.z * 0x165667B19E3779F9ull;
		auto random = [&state]() { return (float)(mix64(state) >> 40) / (float)(1 << 24); };
		// Patches keep about half their tries: more tries, so the count's
		// the same on average.
		const float patchiness = std::clamp(def.patchiness, 0.0f, 1.0f);
		const float expected = def.per_region * area / (G * G * k * k) / (1.0f - 0.5f * patchiness);
		const int tries = (int)expected + (random() < expected - std::floor(expected) ? 1 : 0);
		const float lo_y = std::max(def.min_height * k, bottom), hi_y = std::min(def.max_height * k, top);
		for (int t = 0; t < tries; t++) {
			// (All drawn every time, so one spot failing leaves the rest where they were.)
			const float u = random(), v = random(), turn = random(), size = random(), pick = random();
			// (Only drawn for what uses them: worlds from before keep their features where they were.)
			const float keep = patchiness > 0.0f ? random() : 0.0f;
			const float lift = def.placement == FEATURE_FLOATING ? random() : 0.0f;
			uint64_t search = state ^ 0xA0761D6478BD642Full; // (its own, for the heights tried)
			float x, z;
			if (terrain) {
				x = (p_key.x + u) * G;
				z = (p_key.z + v) * G;
			} else {
				const float r = island.radius * 0.95f * std::sqrt(u), a = v * (float)Math_TAU;
				x = island.centre.x + r * std::cos(a);
				z = island.centre.z + r * std::sin(a);
			}
			if (patchiness > 0.0f) {
				// A noise over the ground (its own for each feature): kept
				// where it's high, more of it the less patchy.
				const float offset = (float)(def.id_hash & 0xffff);
				const float n = tiled_noise(perlin, x + offset * 7.13f, offset, z - offset * 3.71f, std::max(def.patch_size * k, 16.0f), 1.0f);
				const float a = std::clamp((n + 0.2f) / 0.4f, 0.0f, 1.0f);
				if (keep >= 1.0f - patchiness + patchiness * a * a * (3.0f - 2.0f * a)) {
					continue;
				}
			}
			if (def.biome_mask != 0 && ((def.biome_mask >> (biomes_on() ? biome_at(x, z) : 0)) & 1u) == 0) {
				continue; // (not this feature's biome: where it stands)
			}
			Vector3 ground, normal;
			MaterialId material = MAT_STONE;
			bool found = false;
			if (open) {
				found = find_ground(x, z, top, bottom, ground, normal, material);
			} else if (lo_y < hi_y) {
				// Caves: a few heights in the range, the first in the air
				// (and for floors, with something over it).
				for (int attempt = 0; attempt < 6 && !found; attempt++) {
					const float y = lo_y + (hi_y - lo_y) * ((float)(mix64(search) >> 40) / (float)(1 << 24));
					if (def.placement == FEATURE_CEILING) {
						found = find_surface(x, y, z, 1, 160.0f * k, ground, normal, material);
					} else if (find_surface(x, y, z, -1, 160.0f * k, ground, normal, material)) {
						Vector3 roof, roof_normal;
						MaterialId roof_material;
						found = find_surface(x, y, z, 1, 1024.0f, roof, roof_normal, roof_material);
					}
				}
			}
			if (!found || ground.y < def.min_height * k || ground.y > def.max_height * k) {
				continue;
			}
			if ((def.placement == FEATURE_CEILING ? -normal.y : normal.y) < def.min_up) {
				continue;
			}
			if (!def.grows_on.empty() && std::find(def.grows_on.begin(), def.grows_on.end(), material) == def.grows_on.end()) {
				continue;
			}
			if (open && terrain && settings.has_water() && ground.y < settings.sea_level + 1.0f) {
				continue; // (under the sea)
			}
			if (def.placement == FEATURE_FLOATING) {
				ground.y += (def.float_min + (def.float_max - def.float_min) * lift) * k;
				if (ground.y > hi_y + def.float_max * k || density(ground.x, ground.y, ground.z) > -2.0f) {
					continue; // (inside something)
				}
				normal = Vector3(0, 1, 0);
			}
			bool crowded = false;
			for (const Vector3 &other : taken) {
				crowded = crowded || other.distance_to(ground) < def.spacing * k;
			}
			if (crowded) {
				continue;
			}
			FeatureInstance instance;
			instance.shape = def.shapes[std::min((int)(pick * def.shapes.size()), (int)def.shapes.size() - 1)];
			const FeatureShape &shape = feature_shapes[instance.shape];
			instance.scale = (def.scale_min + (def.scale_max - def.scale_min) * size) * k;
			// Its +y away from what it stands on (down from a ceiling).
			const Vector3 straight = def.placement == FEATURE_CEILING ? Vector3(0, -1, 0) : Vector3(0, 1, 0);
			const Vector3 up = straight.slerp(normal, std::clamp(def.follow_slope, 0.0f, 1.0f)).normalized();
			Basis basis;
			if (up.y < -0.999f) {
				basis = Basis(Vector3(1, 0, 0), (float)Math_PI);
			} else if (!up.is_equal_approx(Vector3(0, 1, 0))) {
				basis = Basis(Quaternion(Vector3(0, 1, 0), up));
			}
			if (def.random_turn) {
				basis = basis * Basis(Vector3(0, 1, 0), turn * (float)Math_TAU);
			}
			basis = basis * Basis::from_scale(Vector3(1, 1, 1) * instance.scale);
			instance.origin = ground - (def.placement == FEATURE_FLOATING ? Vector3() : up * def.sink * instance.scale);
			instance.to_local = basis.inverse();
			instance.lo = Vector3(1e30f, 1e30f, 1e30f);
			instance.hi = -instance.lo;
			const Vector3 extent = Vector3(shape.size - Vector3i(1, 1, 1)) * shape.voxel_size;
			for (int c = 0; c < 8; c++) {
				const Vector3 corner = shape.origin + Vector3(c & 1 ? extent.x : 0.0f, c & 2 ? extent.y : 0.0f, c & 4 ? extent.z : 0.0f);
				const Vector3 at = instance.origin + basis.xform(corner);
				instance.lo = instance.lo.min(at);
				instance.hi = instance.hi.max(at);
			}
			r_region.lo = r_region.lo.min(instance.lo);
			r_region.hi = r_region.hi.max(instance.hi);
			r_region.instances.push_back(instance);
			taken.push_back(ground);
		}
	}
}

bool VoxelWorld::find_surface(float p_x, float p_y, float p_z, int p_dir, float p_reach, Vector3 &r_point, Vector3 &r_normal, MaterialId &r_material) const {
	const int x = wrap_xz((int)std::floor(p_x)), z = wrap_xz((int)std::floor(p_z));
	auto density = [&](int py, MaterialId *r_m) {
		return generate_ground(x, py, z, settings.octaves, DENSITY_CLAMP, 1, r_m);
	};
	int y = (int)std::floor(p_y);
	float here = density(y, nullptr);
	if (here > 0.0f) {
		return false;
	}
	const int end = y + p_dir * (int)p_reach;
	while (p_dir > 0 ? y < end : y > end) {
		if (y + p_dir < y_min() || y + p_dir >= y_max()) {
			return false;
		}
		const int step = std::max((int)(-here * 0.9f), 1);
		int next = y + p_dir * step;
		MaterialId m;
		float there = density(next, &m);
		if (there > 0.0f) {
			// Solid: one voxel at a time back from where it was in the air.
			int air = y;
			float air_d = here;
			for (int yy = y + p_dir; p_dir > 0 ? yy <= next : yy >= next; yy += p_dir) {
				const float d = density(yy, &m);
				if (d > 0.0f) {
					next = yy;
					there = d;
					break;
				}
				air = yy;
				air_d = d;
			}
			r_point = Vector3(p_x, (float)next - (float)p_dir * there / (there - air_d), p_z);
			r_material = m;
			const int yy = next;
			const Vector3 grad(generate_ground(wrap_xz(x + 1), yy, z, settings.octaves, DENSITY_CLAMP, 1, nullptr) - generate_ground(wrap_xz(x - 1), yy, z, settings.octaves, DENSITY_CLAMP, 1, nullptr),
					density(yy + 1, nullptr) - density(yy - 1, nullptr),
					generate_ground(x, yy, wrap_xz(z + 1), settings.octaves, DENSITY_CLAMP, 1, nullptr) - generate_ground(x, yy, wrap_xz(z - 1), settings.octaves, DENSITY_CLAMP, 1, nullptr));
			r_normal = grad.length_squared() > 1e-8f ? -grad.normalized() : Vector3(0, (float)-p_dir, 0);
			(void)air;
			return true;
		}
		y = next;
		here = there;
	}
	return false;
}

bool VoxelWorld::find_ground(float p_x, float p_z, float p_top, float p_bottom, Vector3 &r_point, Vector3 &r_normal, MaterialId &r_material) const {
	const int x = wrap_xz((int)std::floor(p_x)), z = wrap_xz((int)std::floor(p_z));
	if (settings.world_type == WORLD_TERRAIN) {
		// The surface is within the overhang noise's reach of the column's height.
		float h, slope;
		terrain_height(x, z, h, slope);
		const float reach = settings.overhang * std::sqrt(1.0f + slope * slope) + 3.0f;
		p_top = std::min(p_top, h + reach);
		p_bottom = std::max(p_bottom, h - reach);
	}
	auto density = [&](int px, int py, int pz, MaterialId *r_m) {
		return generate_ground(px, py, pz, settings.octaves, DENSITY_CLAMP, 1, r_m);
	};
	int y = (int)std::ceil(p_top);
	float above = density(x, y, z, nullptr);
	if (above > 0.0f) {
		return false; // (buried: no top in range)
	}
	while (y > p_bottom) {
		const int step = std::max((int)(-above * 0.9f), 1);
		const int below_y = y - step;
		MaterialId m;
		const float below = density(x, below_y, z, &m);
		if (below > 0.0f) {
			// Solid: back to one voxel steps for the crossing.
			if (step > 1) {
				for (int yy = y - 1; yy >= below_y; yy--) {
					const float d = density(x, yy, z, &m);
					if (d > 0.0f) {
						const float upper = density(x, yy + 1, z, nullptr);
						r_point = Vector3(p_x, (float)yy + d / (d - upper), p_z);
						y = yy;
						break;
					}
				}
			} else {
				r_point = Vector3(p_x, (float)below_y + below / (below - above), p_z);
				y = below_y;
			}
			r_material = m;
			const Vector3 grad(density(x + 1, y, z, nullptr) - density(x - 1, y, z, nullptr),
					density(x, y + 1, z, nullptr) - density(x, y - 1, z, nullptr),
					density(x, y, z + 1, nullptr) - density(x, y, z - 1, nullptr));
			r_normal = grad.length_squared() > 1e-8f ? -grad.normalized() : Vector3(0, 1, 0);
			return true;
		}
		y = below_y;
		above = below;
	}
	return false;
}

template <typename F>
void VoxelWorld::for_each_feature(const Vector3 &p_lo, const Vector3 &p_hi, F p_visit) const {
	if (feature_defs.empty()) {
		return;
	}
	const bool terrain = settings.world_type != WORLD_ISLANDS;
	const int G = terrain ? FEATURE_REGION : settings.cell_size;
	const int n = std::max(settings.world_size / G, 1);
	const float r = terrain ? feature_reach_xz : feature_reach;
	const int x0 = floor_div((int)std::floor(p_lo.x - r), G), x1 = floor_div((int)std::floor(p_hi.x + r), G);
	const int z0 = floor_div((int)std::floor(p_lo.z - r), G), z1 = floor_div((int)std::floor(p_hi.z + r), G);
	const int y0 = terrain ? 0 : floor_div((int)std::floor(p_lo.y - r), G), y1 = terrain ? 0 : floor_div((int)std::floor(p_hi.y + r), G);
	for (int cz = z0; cz <= z1; cz++) {
		for (int cy = y0; cy <= y1; cy++) {
			for (int cx = x0; cx <= x1; cx++) {
				const Vector3i key(wrap_index(cx, n), cy, wrap_index(cz, n));
				const FeatureRegion &region = feature_region(key);
				if (region.instances.empty()) {
					continue;
				}
				const Vector3 shift((float)((cx - key.x) * G), 0.0f, (float)((cz - key.z) * G));
				const Vector3 lo = p_lo - shift, hi = p_hi - shift;
				if (!boxes_meet(lo, hi, region.lo, region.hi)) {
					continue;
				}
				for (const FeatureInstance &instance : region.instances) {
					if (boxes_meet(lo, hi, instance.lo, instance.hi)) {
						p_visit(instance, shift);
					}
				}
			}
		}
	}
}

void VoxelWorld::features_in(const Vector3 &p_lo, const Vector3 &p_hi, std::vector<std::pair<const FeatureInstance *, Vector3>> &r_out) const {
	for_each_feature(p_lo, p_hi, [&](const FeatureInstance &p_instance, const Vector3 &p_shift) {
		r_out.emplace_back(&p_instance, p_shift);
	});
}

float VoxelWorld::feature_value(const FeatureInstance &p_instance, const Vector3 &p, MaterialId *r_material, int p_spacing) const {
	const FeatureShape &shape = feature_shapes[feature_shape_index(p_instance.shape, p_spacing)];
	const Vector3 g = (p_instance.to_local.xform(p - p_instance.origin) - shape.origin) / shape.voxel_size;
	const Vector3 last = Vector3(shape.size - Vector3i(1, 1, 1));
	const Vector3 c = g.clamp(Vector3(), last);
	const int x0 = std::min((int)c.x, shape.size.x - 2), y0 = std::min((int)c.y, shape.size.y - 2), z0 = std::min((int)c.z, shape.size.z - 2);
	const float tx = c.x - x0, ty = c.y - y0, tz = c.z - z0;
	const int sx = shape.size.x, sxy = shape.size.x * shape.size.y;
	const float *d = shape.density.data() + ((size_t)z0 * shape.size.y + y0) * sx + x0;
	auto lerp = [](float a, float b, float t) { return a + (b - a) * t; };
	const float v = lerp(lerp(lerp(d[0], d[1], tx), lerp(d[sx], d[sx + 1], tx), ty),
			lerp(lerp(d[sxy], d[sxy + 1], tx), lerp(d[sxy + sx], d[sxy + sx + 1], tx), ty), tz);
	if (r_material != nullptr) {
		*r_material = shape.materials[((size_t)std::lround(c.z) * shape.size.y + std::lround(c.y)) * sx + std::lround(c.x)];
	}
	const float k = shape.voxel_size * p_instance.scale;
	const float inside = v * k;
	const float out = (g - c).length() * k;
	if (out <= 0.0f) {
		return inside;
	}
	// Outside its grid: no nearer than the grid's edge, nor than the
	// surface is from that edge point (the solid is all inside the box).
	return inside > 0.0f ? -out : -std::sqrt(out * out + inside * inside);
}

float VoxelWorld::add_features(int x, int y, int z, float p_density, float p_accuracy, MaterialId *r_material, int p_spacing) const {
	if (p_density >= p_accuracy) {
		return p_density; // (solid past what's stored: nothing to add)
	}
	// The features near a block of points (16 apart, at the points' spacing)
	// are found once and kept (per thread): nearly every point's block has
	// none, and the points around it come next.
	struct Block {
		const VoxelWorld *world = nullptr;
		uint32_t version = 0;
		Vector3i key;
		float accuracy = -1.0f;
		std::vector<std::pair<const FeatureInstance *, Vector3>> near;
	};
	constexpr int SLOTS = 64;
	thread_local Block blocks[SLOTS];
	const int B = std::max((int)std::ceil(p_accuracy / DENSITY_CLAMP), 1) * 16;
	const Vector3i key(floor_div(x, B), floor_div(y, B), floor_div(z, B));
	Block &block = blocks[((uint32_t)key.x * 73856093u ^ (uint32_t)key.y * 19349663u ^ (uint32_t)key.z * 83492791u ^ (uint32_t)B * 2654435761u) & (SLOTS - 1)];
	if (block.world != this || block.version != settings_version || block.key != key || block.accuracy != p_accuracy) {
		block.world = this;
		block.version = settings_version;
		block.key = key;
		block.accuracy = p_accuracy;
		block.near.clear();
		const Vector3 lo = Vector3(key * B) - Vector3(1, 1, 1) * p_accuracy;
		for_each_feature(lo, lo + Vector3(1, 1, 1) * (B + 2.0f * p_accuracy), [&](const FeatureInstance &p_instance, const Vector3 &p_shift) {
			block.near.emplace_back(&p_instance, p_shift);
		});
	}
	if (block.near.empty()) {
		return p_density;
	}
	const Vector3 p((float)x, (float)y, (float)z);
	float best = p_density;
	MaterialId material = MAT_STONE;
	bool won = false;
	for (const auto &[instance, shift] : block.near) {
		const Vector3 q = p - shift;
		if (q.x < instance->lo.x - p_accuracy || q.x > instance->hi.x + p_accuracy || q.y < instance->lo.y - p_accuracy ||
				q.y > instance->hi.y + p_accuracy || q.z < instance->lo.z - p_accuracy || q.z > instance->hi.z + p_accuracy) {
			continue;
		}
		MaterialId m;
		const float v = feature_value(*instance, q, &m, p_spacing);
		if (v > best) {
			best = v;
			material = m;
			won = true;
		}
	}
	if (won && r_material != nullptr) {
		*r_material = material;
	}
	return best;
}

bool VoxelWorld::features_touch_chunk(const Vector3i &p_chunk, float p_margin) const {
	const Vector3 lo = Vector3(p_chunk * CHUNK) - Vector3(1, 1, 1) * p_margin;
	bool touched = false;
	for_each_feature(lo, lo + Vector3(1, 1, 1) * (CHUNK - 1 + 2.0f * p_margin), [&](const FeatureInstance &, const Vector3 &) {
		touched = true;
	});
	return touched;
}

// --- Loading -------------------------------------------------------------------

namespace {

// Points of a chunk from its every-other-point samples (16^3, as mip 1 holds
// them; p_get(x, y, z) for x, y, z in 0..15), interpolated trilinearly in
// between (held flat past the last sample).
template <typename F>
void upsample_half(F p_get, int8_t *r_out) {
	constexpr int C = VoxelWorld::CHUNK, H = C / 2;
	for (int z = 0; z < C; z++) {
		for (int y = 0; y < C; y++) {
			for (int x = 0; x < C; x++) {
				const int x0 = x >> 1, y0 = y >> 1, z0 = z >> 1;
				const int x1 = std::min(x0 + (x & 1), H - 1), y1 = std::min(y0 + (y & 1), H - 1), z1 = std::min(z0 + (z & 1), H - 1);
				const float v = (p_get(x0, y0, z0) + p_get(x1, y0, z0) + p_get(x0, y1, z0) + p_get(x1, y1, z0) +
										p_get(x0, y0, z1) + p_get(x1, y0, z1) + p_get(x0, y1, z1) + p_get(x1, y1, z1)) /
						8.0f;
				r_out[((size_t)z * C + y) * C + x] = (int8_t)std::clamp((int)std::lround(v), -DENSITY_LIMIT, DENSITY_LIMIT);
			}
		}
	}
}

} // namespace

void VoxelWorld::load_chunk(const Vector3i &p_chunk, Chunk &r_chunk) const {
	// Edited: its points from the save (its mips are already in memory);
	// otherwise generated.
	if (r_chunk.edited) {
		if (!load_full(p_chunk, r_chunk)) {
			// Unreadable: rebuild it from its mips as well as possible (mip
			// 1, interpolated) rather than leave a hole.
			r_chunk.full.resize(CHUNK_POINTS);
			r_chunk.full_materials.resize(CHUNK_POINTS);
			const int n = CHUNK >> 1;
			upsample_half([&](int x, int y, int z) { return (float)r_chunk.mips[((size_t)z * n + y) * n + x]; }, r_chunk.full.data());
			for (int z = 0; z < CHUNK; z++) {
				for (int y = 0; y < CHUNK; y++) {
					for (int x = 0; x < CHUNK; x++) {
						r_chunk.full_materials[((size_t)z * CHUNK + y) * CHUNK + x] = r_chunk.mip_materials[((z >> 1) * n + (y >> 1)) * n + (x >> 1)];
					}
				}
			}
		}
		r_chunk.loaded = true;
		note_loaded(p_chunk);
		return;
	}
	Chunk made;
	if (settings.world_type == WORLD_TERRAIN && !biomes_on()) {
		const Vector3i w = wrap_chunk(p_chunk);
		generate_terrain_chunk(p_chunk, cached_column_info(w.x, w.z), made);
	} else {
		generated_chunk(p_chunk, nullptr, made);
	}
	r_chunk.uniform_density = made.uniform_density;
	r_chunk.uniform_material = made.uniform_material;
	r_chunk.full = std::move(made.full);
	r_chunk.full_materials = std::move(made.full_materials);
	r_chunk.loaded = true;
	note_loaded(p_chunk);
}

bool VoxelWorld::generated_densities(const Vector3i &p_chunk, std::vector<int8_t> &r_density, int8_t &r_uniform) const {
	Chunk made;
	if (settings.world_type == WORLD_TERRAIN && !biomes_on()) {
		const Vector3i w = wrap_chunk(p_chunk);
		generate_terrain_chunk(p_chunk, cached_column_info(w.x, w.z), made);
	} else {
		generated_chunk(p_chunk, nullptr, made);
	}
	if (made.uniform()) {
		r_uniform = made.uniform_density;
		return false;
	}
	r_density = std::move(made.full);
	return true;
}

void VoxelWorld::note_loaded(const Vector3i &p_chunk) const {
	std::lock_guard<std::mutex> lock(loaded_lock);
	loaded_set.insert(wrap_chunk(p_chunk));
}

const VoxelWorld::Chunk *VoxelWorld::loaded_chunk(const Vector3i &p_chunk) const {
	const Chunk *chunk = chunk_at(p_chunk);
	if (chunk != nullptr && !chunk->loaded) {
		load_chunk(p_chunk, *const_cast<Chunk *>(chunk));
	}
	return chunk;
}

int8_t VoxelWorld::generated_point(int x, int y, int z, MaterialId *r_material) const {
	MaterialId m;
	const int8_t d = quantize_density(generate(x, y, z, settings.octaves, DENSITY_CLAMP, 1, &m));
	if (r_material != nullptr) {
		// As store_chunk() keeps far air.
		*r_material = d == -DENSITY_LIMIT ? (MaterialId)MAT_STONE : m;
	}
	return d;
}

namespace {

// Chebyshev distance between a chunk's centre and a position, the shorter
// way round the wrapping world in x and z.
float wrapped_distance(const Vector3i &p_chunk, const Vector3 &p_position, int p_world_size) {
	const float half = VoxelWorld::CHUNK * 0.5f, W = (float)p_world_size;
	float d = std::abs(p_chunk.y * VoxelWorld::CHUNK + half - p_position.y);
	for (int a : { 0, 2 }) {
		float delta = std::fmod(p_chunk[a] * VoxelWorld::CHUNK + half - p_position[a], W);
		if (delta < 0.0f) {
			delta += W;
		}
		d = std::max(d, std::min(delta, W - delta));
	}
	return d;
}

} // namespace

int VoxelWorld::load_near(const Vector3 &p_center, float p_radius, double p_budget_ms) {
	if (chunks.empty()) {
		return 0;
	}
	const auto start = std::chrono::steady_clock::now();
	// The unloaded chunks within the radius, nearest first.
	const int r = (int)std::ceil(p_radius / CHUNK) + 1;
	const Vector3i centre = chunk_of((int)std::floor(p_center.x), (int)std::floor(p_center.y), (int)std::floor(p_center.z));
	std::vector<std::pair<float, Vector3i>> wanted;
	for (int z = -r; z <= r; z++) {
		for (int y = -r; y <= r; y++) {
			for (int x = -r; x <= r; x++) {
				const Vector3i c = centre + Vector3i(x, y, z);
				const Chunk *chunk = chunk_at(c);
				if (chunk == nullptr || chunk->loaded) {
					continue;
				}
				const float d = wrapped_distance(wrap_chunk(c), p_center, settings.world_size);
				if (d <= p_radius) {
					wanted.push_back({ d, c });
				}
			}
		}
	}
	std::sort(wanted.begin(), wanted.end(), [](const auto &a, const auto &b) { return a.first < b.first; });
	int loaded = 0;
	// A finished background batch: take in what still wants it (a chunk may
	// have been loaded on demand, or edited, meanwhile).
	if (load_batch && load_batch->finished) {
		load_batch->thread.join();
		LoadBatch &batch = *load_batch;
		for (size_t i = 0; i < batch.chunks.size(); i++) {
			Chunk *chunk = chunk_at(batch.chunks[i]);
			// Loaded on demand meanwhile, or edited since it was generated.
			if (chunk == nullptr || chunk->loaded || (bool)chunk->edited != (bool)batch.edited[i]) {
				continue;
			}
			if (batch.edited[i]) {
				if (!batch.read_ok[i]) {
					loaded_chunk(batch.chunks[i]); // here, with its error and fallback
					loaded++;
					continue;
				}
				chunk->full = std::move(batch.made[i].full);
				chunk->full_materials = std::move(batch.made[i].full_materials);
				repair_doubled(*chunk);
			} else {
				chunk->uniform_density = batch.made[i].uniform_density;
				chunk->uniform_material = batch.made[i].uniform_material;
				chunk->full = std::move(batch.made[i].full);
				chunk->full_materials = std::move(batch.made[i].full_materials);
			}
			chunk->loaded = true;
			note_loaded(batch.chunks[i]);
			loaded++;
		}
		load_batch.reset();
	}
	// The next unloaded chunks, nearest first, go to a new batch if none is
	// running: generated or (edited) read from the save, all on its thread,
	// so neither the noise nor a slow disk holds up a frame.
	if (!load_batch && !wanted.empty()) {
		std::unique_ptr<LoadBatch> batch = std::make_unique<LoadBatch>();
		const bool terrain = settings.world_type == WORLD_TERRAIN;
		for (const auto &entry : wanted) {
			if ((int)batch->chunks.size() >= LOAD_BATCH) {
				break;
			}
			const Vector3i c = entry.second;
			const bool edited = chunk_at(c)->edited;
			batch->chunks.push_back(c);
			batch->edited.push_back(edited);
			int column = -1;
			if (terrain && !edited) {
				const Vector3i w = wrap_chunk(c);
				const Vector3i key(w.x, 0, w.z);
				for (size_t k = 0; k < batch->columns.size() && column < 0; k++) {
					if (batch->columns[k] == key) {
						column = (int)k;
					}
				}
				if (column < 0) {
					column = (int)batch->columns.size();
					batch->columns.push_back(key);
				}
			}
			batch->column_of.push_back(column);
		}
		const size_t count = batch->chunks.size();
		batch->made.resize(count);
		batch->read_ok.assign(count, 0);
		batch->infos.resize(batch->columns.size());
		LoadBatch *raw = batch.get();
		raw->thread = std::thread([this, raw, terrain]() {
			const int threads = std::clamp((int)std::thread::hardware_concurrency() / 2, 1, 4);
			if (!biomes_on()) {
				parallel_for((int)raw->columns.size(), threads, [&](int k) {
					column_info(raw->columns[k].x, raw->columns[k].z, raw->infos[k]);
				});
			}
			parallel_for((int)raw->chunks.size(), threads, [&](int i) {
				Chunk &made = raw->made[i];
				if (raw->edited[i]) {
					raw->read_ok[i] = read_full(raw->chunks[i], made.full, made.full_materials);
				} else if (terrain && !biomes_on()) {
					generate_terrain_chunk(raw->chunks[i], raw->infos[raw->column_of[i]], made);
				} else {
					generated_chunk(raw->chunks[i], nullptr, made);
				}
			});
			raw->finished = true;
		});
		load_batch = std::move(batch);
	}
	(void)p_budget_ms;
	return loaded;
}

void VoxelWorld::unload_far(const Vector3 &p_center, float p_radius) {
	// Edits farther out are saved before their points are let go (their
	// mips stay, for distant views). Only chunks known to be loaded are
	// looked at: going through every chunk of the world (256 x 64 x 256 by
	// default) every second was a hitch of its own.
	std::vector<Vector3i> loaded;
	{
		std::lock_guard<std::mutex> lock(loaded_lock);
		loaded.assign(loaded_set.begin(), loaded_set.end());
	}
	std::unordered_set<Vector3i, Vector3iHash> to_save;
	std::vector<Vector3i> far, stale;
	for (const Vector3i &c : loaded) {
		const Chunk *chunk = chunk_at(c);
		if (chunk == nullptr || !chunk->loaded) {
			stale.push_back(c);
			continue;
		}
		if (wrapped_distance(c, p_center, settings.world_size) <= p_radius) {
			continue;
		}
		far.push_back(c);
		if (chunk->dirty) {
			to_save.insert(region_of(c));
		}
	}
	{
		std::lock_guard<std::mutex> lock(loaded_lock);
		for (const Vector3i &c : stale) {
			loaded_set.erase(c);
		}
	}
	// Written in the background; a chunk's points are let go once its
	// region's write is done (a later call), so reading it back never finds
	// the old file.
	poll_writes();
	for (const Vector3i &region : to_save) {
		queue_region_write(region);
	}
	for (const Vector3i &c : far) {
		Chunk &chunk = *chunk_at(c);
		if (chunk.dirty || pending_writes.count(region_of(c))) {
			continue;
		}
		chunk.full = std::vector<int8_t>();
		chunk.full_materials = std::vector<MaterialId>();
		chunk.loaded = false;
		std::lock_guard<std::mutex> lock(loaded_lock);
		loaded_set.erase(c);
	}
}

// --- Reading -----------------------------------------------------------------

int8_t VoxelWorld::lod_texel(int x, int y, int z, int p_level, MaterialId &r_material) const {
	const Vector3i c = chunk_of(x, y, z);
	const Chunk *chunk = chunk_at(c);
	// Level 0 reads what's stored (loading edited chunks: their points are
	// only in the save); coarser levels read the mips of edited chunks.
	// Everything else is generated (the same values; coarse levels with
	// distances beyond a stored byte).
	if (chunk != nullptr && p_level == 0 && chunk->edited) {
		chunk = loaded_chunk(c);
	}
	if (chunk != nullptr && ((p_level == 0 && chunk->loaded) || (p_level > 0 && chunk->edited))) {
		const int lx = x - c.x * CHUNK, ly = y - c.y * CHUNK, lz = z - c.z * CHUNK;
		if (p_level == 0) {
			const size_t i = ((size_t)lz * CHUNK + ly) * CHUNK + lx;
			r_material = chunk_material(*chunk, i);
			return chunk_density(*chunk, i);
		}
		const int m = std::clamp(p_level, 1, MIP_LEVELS);
		const int n = CHUNK >> m;
		const size_t i = mip_offset(m) + ((lz >> m) * n + (ly >> m)) * n + (lx >> m);
		r_material = chunk->mip_materials[i];
		return encode_texel(chunk->mips[i] * DENSITY_STEP, p_level);
	}
	const int s = 1 << p_level;
	return encode_texel(generate(x, y, z, octaves_for_scale(s), DENSITY_CLAMP * s, s, &r_material), p_level);
}

void VoxelWorld::edited_chunks_in(const Vector3i &p_min, const Vector3i &p_max, std::vector<Vector3i> &r_chunks) const {
	r_chunks.clear();
	// Each edited chunk, in every repeat of the world the box reaches.
	const int W = settings.world_size;
	auto ceil_div = [](int a, int b) { return -floor_div(-a, b); };
	for (const Vector3i &c : edited_list) {
		if (c.y * CHUNK > p_max.y || c.y * CHUNK + CHUNK - 1 < p_min.y) {
			continue;
		}
		const int kx0 = ceil_div(p_min.x - c.x * CHUNK - (CHUNK - 1), W), kx1 = floor_div(p_max.x - c.x * CHUNK, W);
		const int kz0 = ceil_div(p_min.z - c.z * CHUNK - (CHUNK - 1), W), kz1 = floor_div(p_max.z - c.z * CHUNK, W);
		for (int kz = kz0; kz <= kz1; kz++) {
			for (int kx = kx0; kx <= kx1; kx++) {
				r_chunks.push_back(Vector3i(c.x + kx * (W / CHUNK), c.y, c.z + kz * (W / CHUNK)));
			}
		}
	}
}

const int8_t *VoxelWorld::chunk_densities(const Vector3i &p_chunk, int8_t &r_uniform) const {
	const Chunk *chunk = loaded_chunk(p_chunk);
	if (chunk == nullptr) {
		// Beyond the y limits: as point() continues the field there.
		r_uniform = point(p_chunk.x * CHUNK, p_chunk.y * CHUNK + CHUNK / 2, p_chunk.z * CHUNK) > 0 ? DENSITY_LIMIT : -DENSITY_LIMIT;
		return nullptr;
	}
	if (chunk->uniform()) {
		r_uniform = chunk->uniform_density;
		return nullptr;
	}
	r_uniform = 0;
	return chunk->full.data();
}

int8_t VoxelWorld::point(int x, int y, int z) const {
	const Vector3i c = chunk_of(x, y, z);
	const Chunk *chunk = chunk_at(c);
	if (chunk != nullptr && !chunk->loaded) {
		// Generated points are computed where they're needed (a ray may
		// cross hundreds of chunks); only edits have to be loaded.
		if (!chunk->edited) {
			return generated_point(x, y, z, nullptr);
		}
		chunk = loaded_chunk(c);
	}
	if (chunk == nullptr) {
		// As generate() continues the field past the limits.
		const int steps = 16;
		if (y >= y_max()) {
			const int edge = std::min<int>(point(x, y_max() - 1, z), steps / 2);
			return (int8_t)std::max(edge - steps * (y - (y_max() - 1)), -DENSITY_LIMIT);
		}
		const int edge = point(x, y_min(), z), beyond = steps * (y_min() - y);
		return (int8_t)std::clamp(edge > 0 ? edge + beyond : edge - beyond, -DENSITY_LIMIT, DENSITY_LIMIT);
	}
	return chunk_density(*chunk, ((size_t)(z - c.z * CHUNK) * CHUNK + (y - c.y * CHUNK)) * CHUNK + (x - c.x * CHUNK));
}

MaterialId VoxelWorld::point_material(int x, int y, int z) const {
	const Vector3i c = chunk_of(x, y, z);
	const Chunk *chunk = chunk_at(c);
	if (chunk == nullptr) {
		return MAT_STONE;
	}
	if (!chunk->loaded) {
		if (!chunk->edited) {
			MaterialId m;
			generated_point(x, y, z, &m);
			return m;
		}
		chunk = loaded_chunk(c);
	}
	return chunk_material(*chunk, ((size_t)(z - c.z * CHUNK) * CHUNK + (y - c.y * CHUNK)) * CHUNK + (x - c.x * CHUNK));
}

float VoxelWorld::sample(const Vector3 &p) const {
	const float fx = std::floor(p.x), fy = std::floor(p.y), fz = std::floor(p.z);
	const int x = (int)fx, y = (int)fy, z = (int)fz;
	const float tx = p.x - fx, ty = p.y - fy, tz = p.z - fz;
	float c[8];
	for (int k = 0; k < 8; k++) {
		c[k] = point(x + (k & 1), y + ((k >> 1) & 1), z + ((k >> 2) & 1)) * DENSITY_STEP;
	}
	auto lerp = [](float a, float b, float t) { return a + (b - a) * t; };
	return lerp(lerp(lerp(c[0], c[1], tx), lerp(c[2], c[3], tx), ty),
			lerp(lerp(c[4], c[5], tx), lerp(c[6], c[7], tx), ty), tz);
}

bool VoxelWorld::edited_data(const Vector3i &p_chunk, int p_level, const int8_t *&r_data, const MaterialId *&r_materials, int &r_side) const {
	const Chunk *chunk = chunk_at(p_chunk);
	if (chunk == nullptr) {
		return false;
	}
	if (p_level == 0) {
		if (chunk->edited) {
			chunk = loaded_chunk(p_chunk);
		}
		if (!chunk->loaded || chunk->uniform()) {
			return false;
		}
		r_data = chunk->full.data();
		r_materials = chunk->full_materials.data();
		r_side = CHUNK;
		return true;
	}
	if (!chunk->edited) {
		return false;
	}
	const int m = std::clamp(p_level, 1, MIP_LEVELS);
	r_data = chunk->mips.data() + mip_offset(m);
	r_materials = chunk->mip_materials.data() + mip_offset(m);
	r_side = CHUNK >> m;
	return true;
}

bool VoxelWorld::edited_unloaded(const Vector3i &p_chunk, const int8_t *&r_mip1, const MaterialId *&r_mip1_materials) const {
	const Chunk *chunk = chunk_at(p_chunk);
	if (chunk == nullptr || !chunk->edited || chunk->loaded || chunk->mips.size() < (size_t)MIP_BYTES) {
		return false;
	}
	r_mip1 = chunk->mips.data() + mip_offset(1);
	r_mip1_materials = chunk->mip_materials.data() + mip_offset(1);
	return true;
}

void VoxelWorld::generate_materials(const Vector3i &p_chunk, MaterialId *r_full) const {
	const Vector3i o = p_chunk * CHUNK;
	size_t i = 0;
	for (int z = 0; z < CHUNK; z++) {
		for (int y = 0; y < CHUNK; y++) {
			for (int x = 0; x < CHUNK; x++, i++) {
				generate(o.x + x, o.y + y, o.z + z, settings.octaves, DENSITY_CLAMP, 1, &r_full[i]);
			}
		}
	}
}

void VoxelWorld::load_chunks(const Vector3i &p_c0, const Vector3i &p_c1, int p_threads) const {
	// The unedited ones not loaded yet (edited ones are read from the save
	// as loaded_chunk() does, one at a time).
	std::vector<Vector3i> todo;
	for (int cz = p_c0.z; cz <= p_c1.z; cz++) {
		for (int cy = p_c0.y; cy <= p_c1.y; cy++) {
			for (int cx = p_c0.x; cx <= p_c1.x; cx++) {
				const Chunk *chunk = chunk_at(Vector3i(cx, cy, cz));
				if (chunk != nullptr && !chunk->loaded && !chunk->edited) {
					todo.push_back(Vector3i(cx, cy, cz));
				}
			}
		}
	}
	if (todo.size() < 2 || p_threads < 2) {
		return; // (loaded_chunk() does it)
	}
	// Plain terrain: its columns first, here (the column cache is this
	// thread's to touch), copied (the cache may let one go meanwhile).
	const bool plain = settings.world_type == WORLD_TERRAIN && !biomes_on();
	std::vector<Vector3i> columns;
	std::vector<int> column_of(todo.size(), -1);
	std::vector<ColumnInfo> infos;
	if (plain) {
		for (size_t i = 0; i < todo.size(); i++) {
			const Vector3i w = wrap_chunk(todo[i]);
			const Vector3i key(w.x, 0, w.z);
			for (size_t k = 0; k < columns.size() && column_of[i] < 0; k++) {
				if (columns[k] == key) {
					column_of[i] = (int)k;
				}
			}
			if (column_of[i] < 0) {
				column_of[i] = (int)columns.size();
				columns.push_back(key);
				infos.push_back(cached_column_info(key.x, key.z));
			}
		}
	}
	std::vector<Chunk> made(todo.size());
	parallel_for((int)todo.size(), p_threads, [&](int i) {
		if (plain) {
			generate_terrain_chunk(todo[i], infos[column_of[i]], made[i]);
		} else {
			generated_chunk(todo[i], nullptr, made[i]);
		}
	});
	for (size_t i = 0; i < todo.size(); i++) {
		Chunk *chunk = const_cast<Chunk *>(chunk_at(todo[i]));
		if (chunk->loaded || chunk->edited) {
			continue;
		}
		chunk->uniform_density = made[i].uniform_density;
		chunk->uniform_material = made[i].uniform_material;
		chunk->full = std::move(made[i].full);
		chunk->full_materials = std::move(made[i].full_materials);
		chunk->loaded = true;
		note_loaded(todo[i]);
	}
}

void VoxelWorld::read_points(const Vector3i &p_min, const Vector3i &p_max, float *r_out, int p_threads, MaterialId *r_materials) const {
	const Vector3i n = p_max - p_min + Vector3i(1, 1, 1);
	const Vector3i c0 = chunk_of(p_min.x, p_min.y, p_min.z), c1 = chunk_of(p_max.x, p_max.y, p_max.z);
	// Chunks not loaded yet (a stroke where they haven't come in): made on
	// p_threads at once rather than one by one.
	load_chunks(c0, c1, p_threads);
	for (int cz = c0.z; cz <= c1.z; cz++) {
		for (int cy = c0.y; cy <= c1.y; cy++) {
			for (int cx = c0.x; cx <= c1.x; cx++) {
				const Vector3i c(cx, cy, cz);
				const Chunk *chunk = loaded_chunk(c);
				Vector3i lo, hi; // the part of the chunk inside the box
				for (int a = 0; a < 3; a++) {
					lo[a] = std::max(c[a] * CHUNK, p_min[a]);
					hi[a] = std::min(c[a] * CHUNK + CHUNK - 1, p_max[a]);
				}
				for (int z = lo.z; z <= hi.z; z++) {
					for (int y = lo.y; y <= hi.y; y++) {
						const size_t out = ((size_t)(z - p_min.z) * n.y + (y - p_min.y)) * n.x + (lo.x - p_min.x);
						const int count = hi.x - lo.x + 1;
						if (chunk == nullptr) {
							// Past the limits (see point()).
							for (int k = 0; k < count; k++) {
								r_out[out + k] = point(lo.x + k, y, z) * DENSITY_STEP;
							}
							if (r_materials != nullptr) {
								std::fill(r_materials + out, r_materials + out + count, (MaterialId)MAT_STONE);
							}
							continue;
						}
						if (chunk->uniform()) {
							const float d = chunk->uniform_density * DENSITY_STEP;
							const MaterialId m = chunk->uniform_material;
							std::fill(r_out + out, r_out + out + count, d);
							if (r_materials != nullptr) {
								std::fill(r_materials + out, r_materials + out + count, m);
							}
							continue;
						}
						const size_t in = ((size_t)(z - c.z * CHUNK) * CHUNK + (y - c.y * CHUNK)) * CHUNK + (lo.x - c.x * CHUNK);
						for (int k = 0; k < count; k++) {
							r_out[out + k] = chunk->full[in + k] * DENSITY_STEP;
						}
						if (r_materials != nullptr) {
							std::memcpy(r_materials + out, chunk->full_materials.data() + in, count * sizeof(MaterialId));
						}
					}
				}
			}
		}
	}
}

// --- Editing -----------------------------------------------------------------

VoxelWorld::ChunkData VoxelWorld::edit_chunk(const Vector3i &p_chunk) {
	Chunk *chunk = const_cast<Chunk *>(loaded_chunk(p_chunk));
	if (chunk == nullptr) {
		return { nullptr, nullptr };
	}
	if (edit_hook != nullptr) {
		edit_hook(edit_hook_data, p_chunk);
	}
	if (track_changes && !suppress_changes) {
		const Vector3i key = wrap_chunk(p_chunk);
		if (changes.find(key) == changes.end()) {
			ChangedChunk &before = changes[key];
			before.chunk = key;
			before.density.resize(CHUNK_POINTS);
			before.materials.resize(CHUNK_POINTS);
			for (size_t i = 0; i < (size_t)CHUNK_POINTS; i++) {
				before.density[i] = chunk_density(*chunk, i);
				before.materials[i] = chunk_material(*chunk, i);
			}
		}
	}
	if (chunk->uniform()) {
		chunk->full.assign(CHUNK_POINTS, chunk->uniform_density);
		chunk->full_materials.assign(CHUNK_POINTS, chunk->uniform_material);
	}
	if (!chunk->edited) {
		chunk->edited = true;
		edited_list.push_back(wrap_chunk(p_chunk));
		chunk->mips.resize(MIP_BYTES);
		chunk->mip_materials.resize(MIP_BYTES);
	}
	chunk->dirty = true;
	return { chunk->full.data(), chunk->full_materials.data() };
}

void VoxelWorld::take_updated(std::vector<Vector3i> &r_chunks) {
	std::lock_guard<std::mutex> lock(updated_lock);
	r_chunks.swap(updated_chunks);
	updated_chunks.clear();
}

// How deep under the surface star still counts as showing (stored density:
// DENSITY_LIMIT is DENSITY_CLAMP voxels): a voxel and a half.
static constexpr int STAR_SKIN = (int)(1.5f * DENSITY_LIMIT / DENSITY_CLAMP);
// The surface's skin for a mip point's material (update_mips()): as deep.
static constexpr int MIP_SKIN = STAR_SKIN;

void VoxelWorld::update_mips(const Vector3i &p_chunk) {
	Chunk *chunk = chunk_at(p_chunk);
	if (chunk == nullptr || !chunk->edited || !chunk->loaded) {
		return;
	}
	{
		std::lock_guard<std::mutex> lock(updated_lock);
		updated_chunks.push_back(wrap_chunk(p_chunk));
	}
	if (!chunk->uniform()) {
		// Fold back to one value if the edit left it all alike.
		bool uniform = true;
		for (int i = 1; i < CHUNK_POINTS && uniform; i++) {
			uniform = chunk->full[i] == chunk->full[0] && chunk->full_materials[i] == chunk->full_materials[0];
		}
		if (uniform) {
			chunk->uniform_density = chunk->full[0];
			chunk->uniform_material = chunk->full_materials[0];
			chunk->full = std::vector<int8_t>();
			chunk->full_materials = std::vector<MaterialId>();
		}
	}
	if (chunk->uniform()) {
		std::fill(chunk->mips.begin(), chunk->mips.end(), chunk->uniform_density);
		std::fill(chunk->mip_materials.begin(), chunk->mip_materials.end(), chunk->uniform_material);
		return;
	}
	// Densities: point-sampled. Materials: what shows at a distance, so what
	// most of the surface round each mip point is made of: the solid points
	// within MIP_SKIN of the surface within a mip spacing of it either way
	// (within this chunk), by count. (A full spacing: the shader colours a
	// surface point from the mip points round it, up to a spacing away; with
	// half, those just inside a painted shape found no surface and gave
	// what's under the paint.) Not the one point nearest the surface: in a block
	// reaching one way only that was often from inside something (under
	// paint, the ground a shape was built over, the dirt of a light crease
	// rather than the grass all round), showing from far off. With no
	// surface in the block: the solid point nearest one, or the point's own.
	std::vector<int8_t> deepest; // per mip point: the most solid point round it (keep_thin())
	for (int m = 1; m <= MIP_LEVELS; m++) {
		const int n = CHUNK >> m, s = 1 << m;
		deepest.assign((size_t)n * n * n, (int8_t)-DENSITY_LIMIT);
		int8_t *mip = &chunk->mips[mip_offset(m)];
		MaterialId *mip_materials = &chunk->mip_materials[mip_offset(m)];
		for (int z = 0; z < n; z++) {
			for (int y = 0; y < n; y++) {
				for (int x = 0; x < n; x++) {
					const size_t corner = ((size_t)(z << m) * CHUNK + (y << m)) * CHUNK + (x << m);
					mip[(z * n + y) * n + x] = chunk->full[corner];
					MaterialId material = chunk->full_materials[corner];
					int nearest = DENSITY_LIMIT + 1;
					bool star = false;
					MaterialId coat = 0; // (a coat of paint on the air over it: brush_options().paint_layer)
					bool coated = false;
					// The skin's materials and how many points of each.
					constexpr int KINDS = 8;
					MaterialId kinds[KINDS];
					int counts[KINDS];
					int kind_count = 0;
					const int x0 = std::max((x << m) - s, 0), x1 = std::min((x << m) + s + 1, CHUNK);
					const int y0 = std::max((y << m) - s, 0), y1 = std::min((y << m) + s + 1, CHUNK);
					const int z0 = std::max((z << m) - s, 0), z1 = std::min((z << m) + s + 1, CHUNK);
					for (int bz = z0; bz < z1; bz++) {
						for (int by = y0; by < y1; by++) {
							const size_t row = ((size_t)bz * CHUNK + by) * CHUNK;
							for (int bx = x0; bx < x1; bx++) {
								const int v = chunk->full[row + bx];
								if (v < 0) {
									const MaterialId am = chunk->full_materials[row + bx];
									if (!coated && v >= -MIP_SKIN && is_color_material(am)) {
										coat = am;
										coated = true;
									}
									continue;
								}
								const MaterialId pm = chunk->full_materials[row + bx];
								int8_t &deep = deepest[((size_t)z * n + y) * n + x];
								deep = std::max<int8_t>(deep, (int8_t)v);
								if (v < nearest) {
									nearest = v;
									material = pm;
								}
								if (v <= MIP_SKIN) {
									int k = 0;
									while (k < kind_count && kinds[k] != pm) {
										k++;
									}
									if (k < kind_count) {
										counts[k]++;
									} else if (kind_count < KINDS) {
										kinds[kind_count] = pm;
										counts[kind_count++] = 1;
									}
								}
								// (Star at the surface: it glows, so it's what shows
								// from far off, even a speck of it.)
								star = star || (v <= STAR_SKIN && pm == MAT_STAR);
							}
						}
					}
					int most = 0;
					for (int k = 0; k < kind_count; k++) {
						if (counts[k] > most) {
							most = counts[k];
							material = kinds[k];
						}
					}
					if (coated && !is_color_material(material)) {
						material = coat; // (painted over: the paint shows from far off)
					}
					mip_materials[(z * n + y) * n + x] = star ? (MaterialId)MAT_STAR : material;
				}
			}
		}
		keep_thin(*chunk, p_chunk, m, deepest, mip);
	}
}

// A point of the world next to a chunk, for keep_thin(): stored (loaded),
// from an edited chunk's mips (its first: every even point), or generated.
int VoxelWorld::nearby_point(int x, int y, int z) const {
	const Vector3i c = chunk_of(x, y, z);
	const Chunk *chunk = chunk_at(c);
	const int lx = x - c.x * CHUNK, ly = y - c.y * CHUNK, lz = z - c.z * CHUNK;
	if (chunk != nullptr && chunk->loaded) {
		return chunk_density(*chunk, ((size_t)lz * CHUNK + ly) * CHUNK + lx);
	}
	if (chunk != nullptr && chunk->edited && chunk->mips.size() == (size_t)MIP_BYTES) {
		const int n = CHUNK >> 1;
		return chunk->mips[mip_offset(1) + ((lz >> 1) * n + (ly >> 1)) * n + (lx >> 1)];
	}
	return generated_point(x, y, z, nullptr);
}

// Point-sampled mips lose whatever is thinner than their spacing: a branch
// passing between the samples leaves them all in the air (or most), and
// the distant view (which interpolates between them) shows it in pieces,
// or not at all. Where the ground round a mip point is thin (nothing solid
// within two spacings of it is THICK spacings deep, as broad ground always
// is), its value is raised by however much thinner than that the solid
// round it is (p_deepest: the most solid point within a spacing): the
// distances of the shape fattened to THICK spacings across, a tube a texel
// of that level wide or so, which the interpolation keeps whole. Ground
// with depth to it is left exactly as sampled.
void VoxelWorld::keep_thin(const Chunk &p_chunk, const Vector3i &p_chunk_pos, int m, const std::vector<int8_t> &p_deepest, int8_t *r_mip) const {
	// (More is sturdier and chunkier: at 0.6 branches stayed whole; at 0.85
	// they looked swollen.)
	const float THICK = 0.65f;
	const int n = CHUNK >> m, s = 1 << m;
	// The thickness wanted, in stored steps (a stored value is at most
	// DENSITY_LIMIT: past that it can't be told from deep ground).
	const int want = std::min((int)std::lround(THICK * s / DENSITY_STEP), DENSITY_LIMIT - 8);
	const Vector3i origin = p_chunk_pos * CHUNK;
	auto value = [&](int x, int y, int z) -> int {
		if (x >= 0 && y >= 0 && z >= 0 && x < CHUNK && y < CHUNK && z < CHUNK) {
			return p_chunk.full[((size_t)z * CHUNK + y) * CHUNK + x];
		}
		return nearby_point(origin.x + x, origin.y + y, origin.z + z);
	};
	for (int z = 0; z < n; z++) {
		for (int y = 0; y < n; y++) {
			for (int x = 0; x < n; x++) {
				const size_t i = ((size_t)z * n + y) * n + x;
				const int deep = p_deepest[i];
				if (deep <= 0 || deep >= want) {
					continue; // no ground near, or thick enough already
				}
				const int cx = x << m, cy = y << m, cz = z << m;
				bool thick = false;
				for (int k = 0; k < 125 && !thick; k++) {
					thick = value(cx + (k % 5 - 2) * s, cy + (k / 5 % 5 - 2) * s, cz + (k / 25 - 2) * s) >= want;
				}
				if (!thick) {
					r_mip[i] = (int8_t)std::clamp(r_mip[i] + (want - deep), -DENSITY_LIMIT, (int)DENSITY_LIMIT);
				}
			}
		}
	}
}

// --- Disk ----------------------------------------------------------------------

String VoxelWorld::region_path(const Vector3i &p_region) const {
	return dir.path_join(vformat("r.%d.%d.%d.bin", p_region.x, p_region.y, p_region.z));
}

// The tuning (IslandSettings after terrain_version) in its own section, keys
// as get_world_settings()'s; a key that isn't there keeps the default.
namespace {
template <typename F>
void for_each_tuning(F p_visit) {
	p_visit("surface_material", &IslandSettings::surface_material);
	p_visit("soil_material", &IslandSettings::soil_material);
	p_visit("rock_material", &IslandSettings::rock_material);
	p_visit("shore_material", &IslandSettings::shore_material);
	p_visit("cliff_material", &IslandSettings::cliff_material);
	p_visit("band_material", &IslandSettings::band_material);
	p_visit("water", &IslandSettings::water);
	p_visit("cloud_layers", &IslandSettings::cloud_layers);
	p_visit("cloud_block_on", &IslandSettings::cloud_block_on);
	p_visit("cloud_material", &IslandSettings::cloud_material);
	p_visit("depth_blocks_on", &IslandSettings::depth_blocks_on);
	p_visit("depth_middle_material", &IslandSettings::depth_middle_material);
	p_visit("depth_deep_material", &IslandSettings::depth_deep_material);
	p_visit("ores_on", &IslandSettings::ores_on);
	p_visit("floor_on", &IslandSettings::floor_on);
	p_visit("floor_material", &IslandSettings::floor_material);
	p_visit("structure_block_on", &IslandSettings::structure_block_on);
	p_visit("structure_material", &IslandSettings::structure_material);
	p_visit("room_levels", &IslandSettings::room_levels);
	p_visit("room_block_on", &IslandSettings::room_block_on);
	p_visit("room_floor_material", &IslandSettings::room_floor_material);
	p_visit("room_wall_material", &IslandSettings::room_wall_material);
	p_visit("room_ceiling_material", &IslandSettings::room_ceiling_material);
	p_visit("biome_mode", &IslandSettings::biome_mode);
}
template <typename F>
void for_each_tuning_float(F p_visit) {
	p_visit("soil_depth", &IslandSettings::soil_depth);
	p_visit("shore_height", &IslandSettings::shore_height);
	p_visit("cliff_angle", &IslandSettings::cliff_angle);
	p_visit("band_height", &IslandSettings::band_height);
	p_visit("continent_amount", &IslandSettings::continent_amount);
	p_visit("hills_amount", &IslandSettings::hills_amount);
	p_visit("mountain_amount", &IslandSettings::mountain_amount);
	p_visit("continent_size", &IslandSettings::continent_size);
	p_visit("hills_size", &IslandSettings::hills_size);
	p_visit("mountain_size", &IslandSettings::mountain_size);
	p_visit("ridge_size", &IslandSettings::ridge_size);
	p_visit("sea_depth", &IslandSettings::sea_depth);
	p_visit("cave_width", &IslandSettings::cave_width);
	p_visit("cave_depth", &IslandSettings::cave_depth);
	p_visit("cave_size", &IslandSettings::cave_size);
	p_visit("cave_entrances", &IslandSettings::cave_entrances);
	p_visit("overhang", &IslandSettings::overhang);
	p_visit("overhang_size", &IslandSettings::overhang_size);
	p_visit("terrace_height", &IslandSettings::terrace_height);
	p_visit("terrace_sharpness", &IslandSettings::terrace_sharpness);
	p_visit("warp_amount", &IslandSettings::warp_amount);
	p_visit("warp_size", &IslandSettings::warp_size);
	p_visit("cloud_altitude", &IslandSettings::cloud_altitude);
	p_visit("cloud_layer_gap", &IslandSettings::cloud_layer_gap);
	p_visit("cloud_thickness", &IslandSettings::cloud_thickness);
	p_visit("cloud_size", &IslandSettings::cloud_size);
	p_visit("cloud_coverage", &IslandSettings::cloud_coverage);
	p_visit("cloud_flatness", &IslandSettings::cloud_flatness);
	p_visit("cloud_puffiness", &IslandSettings::cloud_puffiness);
	p_visit("cloud_puff_size", &IslandSettings::cloud_puff_size);
	p_visit("cavern_size", &IslandSettings::cavern_size);
	p_visit("cavern_openness", &IslandSettings::cavern_openness);
	p_visit("cavern_stretch", &IslandSettings::cavern_stretch);
	p_visit("world_scale", &IslandSettings::world_scale);
	p_visit("support_amount", &IslandSettings::support_amount);
	p_visit("support_width", &IslandSettings::support_width);
	p_visit("support_spacing", &IslandSettings::support_spacing);
	p_visit("support_flare", &IslandSettings::support_flare);
	p_visit("ground_level", &IslandSettings::ground_level);
	p_visit("depth_fill", &IslandSettings::depth_fill);
	p_visit("depth_stretch", &IslandSettings::depth_stretch);
	p_visit("depth_melt", &IslandSettings::depth_melt);
	p_visit("floor_height", &IslandSettings::floor_height);
	p_visit("floor_bumps", &IslandSettings::floor_bumps);
	p_visit("coal_amount", &IslandSettings::coal_amount);
	p_visit("coal_size", &IslandSettings::coal_size);
	p_visit("coal_spacing", &IslandSettings::coal_spacing);
	p_visit("iron_amount", &IslandSettings::iron_amount);
	p_visit("iron_size", &IslandSettings::iron_size);
	p_visit("iron_spacing", &IslandSettings::iron_spacing);
	p_visit("gold_amount", &IslandSettings::gold_amount);
	p_visit("gold_size", &IslandSettings::gold_size);
	p_visit("gold_spacing", &IslandSettings::gold_spacing);
	p_visit("floor_bump_size", &IslandSettings::floor_bump_size);
	p_visit("monolith_amount", &IslandSettings::monolith_amount);
	p_visit("monolith_spacing", &IslandSettings::monolith_spacing);
	p_visit("monolith_width", &IslandSettings::monolith_width);
	p_visit("monolith_height", &IslandSettings::monolith_height);
	p_visit("maze_amount", &IslandSettings::maze_amount);
	p_visit("maze_spacing", &IslandSettings::maze_spacing);
	p_visit("maze_thickness", &IslandSettings::maze_thickness);
	p_visit("maze_height", &IslandSettings::maze_height);
	p_visit("maze_patchiness", &IslandSettings::maze_patchiness);
	p_visit("structure_follow", &IslandSettings::structure_follow);
	p_visit("structure_variety", &IslandSettings::structure_variety);
	p_visit("pit_amount", &IslandSettings::pit_amount);
	p_visit("pit_spacing", &IslandSettings::pit_spacing);
	p_visit("pit_width", &IslandSettings::pit_width);
	p_visit("pit_length", &IslandSettings::pit_length);
	p_visit("pit_depth", &IslandSettings::pit_depth);
	p_visit("room_amount", &IslandSettings::room_amount);
	p_visit("room_spacing", &IslandSettings::room_spacing);
	p_visit("room_size", &IslandSettings::room_size);
	p_visit("room_height", &IslandSettings::room_height);
	p_visit("room_level_gap", &IslandSettings::room_level_gap);
	p_visit("room_depth", &IslandSettings::room_depth);
	p_visit("room_wall", &IslandSettings::room_wall);
	p_visit("hall_amount", &IslandSettings::hall_amount);
	p_visit("hall_width", &IslandSettings::hall_width);
	p_visit("hall_height", &IslandSettings::hall_height);
	p_visit("biome_size", &IslandSettings::biome_size);
	p_visit("biome_blend", &IslandSettings::biome_blend);
	p_visit("biome_warp", &IslandSettings::biome_warp);
	p_visit("biome_climate_size", &IslandSettings::biome_climate_size);
	p_visit("biome_weight", &IslandSettings::biome_weight);
	p_visit("biome_heat", &IslandSettings::biome_heat);
	p_visit("biome_wet", &IslandSettings::biome_wet);
}
} // namespace

void VoxelWorld::write_tuning(const Ref<ConfigFile> &p_config) const {
	for_each_tuning([&](const char *p_key, int IslandSettings::*p_field) {
		p_config->set_value("generation", p_key, base_settings.*p_field);
	});
	for_each_tuning_float([&](const char *p_key, float IslandSettings::*p_field) {
		p_config->set_value("generation", p_key, base_settings.*p_field);
	});
}

void VoxelWorld::read_tuning(const Ref<ConfigFile> &p_config, IslandSettings &r_settings) {
	for_each_tuning([&](const char *p_key, int IslandSettings::*p_field) {
		r_settings.*p_field = (int)p_config->get_value("generation", p_key, r_settings.*p_field);
	});
	for_each_tuning_float([&](const char *p_key, float IslandSettings::*p_field) {
		r_settings.*p_field = (float)(double)p_config->get_value("generation", p_key, r_settings.*p_field);
	});
}

Dictionary VoxelWorld::tuning_dict(const IslandSettings &p_settings) {
	Dictionary d;
	for_each_tuning([&](const char *p_key, int IslandSettings::*p_field) { d[p_key] = p_settings.*p_field; });
	for_each_tuning_float([&](const char *p_key, float IslandSettings::*p_field) { d[p_key] = p_settings.*p_field; });
	return d;
}

void VoxelWorld::settings_from_dict(const Dictionary &p_settings, IslandSettings &s) {
	s.world_type = p_settings.get("world_type", s.world_type);
	s.seed = p_settings.get("seed", s.seed);
	s.world_size = p_settings.get("world_size", s.world_size);
	s.world_height = p_settings.get("world_height", s.world_height);
	s.cell_size = p_settings.get("cell_size", s.cell_size);
	s.island_chance = (float)(double)p_settings.get("island_chance", s.island_chance);
	s.min_radius = (float)(double)p_settings.get("min_radius", s.min_radius);
	s.max_radius = (float)(double)p_settings.get("max_radius", s.max_radius);
	s.detail = (float)(double)p_settings.get("detail", s.detail);
	s.detail_frequency = (float)(double)p_settings.get("detail_frequency", s.detail_frequency);
	s.octaves = p_settings.get("octaves", s.octaves);
	s.terrain_height = (float)(double)p_settings.get("terrain_height", s.terrain_height);
	s.terrain_scale = (float)(double)p_settings.get("terrain_scale", s.terrain_scale);
	s.caves = p_settings.get("caves", s.caves);
	s.sea_level = (float)(double)p_settings.get("sea_level", s.sea_level);
	s.terrain_version = p_settings.get("terrain_version", s.terrain_version);
	tuning_from_dict(p_settings, s);
}

void VoxelWorld::tuning_from_dict(const Dictionary &p_dict, IslandSettings &r_settings) {
	for_each_tuning([&](const char *p_key, int IslandSettings::*p_field) {
		r_settings.*p_field = (int)p_dict.get(p_key, r_settings.*p_field);
	});
	for_each_tuning_float([&](const char *p_key, float IslandSettings::*p_field) {
		r_settings.*p_field = (float)(double)p_dict.get(p_key, r_settings.*p_field);
	});
}

bool VoxelWorld::write_settings() {
	Ref<ConfigFile> config;
	config.instantiate();
	config->set_value("world", "format", SETTINGS_FORMAT);
	static const char *TYPE_NAMES[] = { "islands", "terrain", "clouds", "caves" };
	config->set_value("world", "type", TYPE_NAMES[std::clamp(base_settings.world_type, 0, 3)]);
	config->set_value("world", "seed", base_settings.seed);
	config->set_value("world", "size", base_settings.world_size);
	config->set_value("world", "height", base_settings.world_height);
	config->set_value("terrain", "height", base_settings.terrain_height);
	config->set_value("terrain", "scale", base_settings.terrain_scale);
	config->set_value("terrain", "caves", base_settings.caves);
	config->set_value("terrain", "sea_level", base_settings.sea_level);
	config->set_value("terrain", "version", base_settings.terrain_version);
	config->set_value("islands", "cell_size", base_settings.cell_size);
	config->set_value("islands", "island_chance", base_settings.island_chance);
	config->set_value("islands", "min_radius", base_settings.min_radius);
	config->set_value("islands", "max_radius", base_settings.max_radius);
	config->set_value("islands", "detail", base_settings.detail);
	config->set_value("islands", "detail_frequency", base_settings.detail_frequency);
	config->set_value("islands", "octaves", base_settings.octaves);
	write_tuning(config);
	const String path = dir.path_join("world.cfg");
	if (config->save(path + String(".tmp")) != OK || DirAccess::rename_absolute(path + String(".tmp"), path) != OK) {
		last_error = "Could not write " + path;
		return false;
	}
	return true;
}

bool VoxelWorld::read_settings() {
	Ref<ConfigFile> config;
	config.instantiate();
	const String path = dir.path_join("world.cfg");
	if (config->load(path) != OK) {
		return false;
	}
	if ((int)config->get_value("world", "format", 0) != SETTINGS_FORMAT) {
		last_error = path + String(" is an older, endless world, which can't be opened as a wrapping one (start a new world)");
		return false;
	}
	IslandSettings s;
	const String type = config->get_value("world", "type", "islands");
	s.world_type = type == "terrain" ? WORLD_TERRAIN : type == "clouds" ? WORLD_CLOUDS : type == "caves" ? WORLD_CAVES : WORLD_ISLANDS;
	s.seed = config->get_value("world", "seed", s.seed);
	s.world_size = config->get_value("world", "size", s.world_size);
	s.world_height = config->get_value("world", "height", s.world_height);
	s.terrain_height = (float)(double)config->get_value("terrain", "height", s.terrain_height);
	s.terrain_scale = (float)(double)config->get_value("terrain", "scale", s.terrain_scale);
	s.caves = config->get_value("terrain", "caves", s.caves);
	s.sea_level = (float)(double)config->get_value("terrain", "sea_level", 0.0);
	s.terrain_version = config->get_value("terrain", "version", 1); // worlds from before versions were 1
	s.cell_size = config->get_value("islands", "cell_size", s.cell_size);
	s.island_chance = (float)(double)config->get_value("islands", "island_chance", s.island_chance);
	s.min_radius = (float)(double)config->get_value("islands", "min_radius", s.min_radius);
	s.max_radius = (float)(double)config->get_value("islands", "max_radius", s.max_radius);
	s.detail = (float)(double)config->get_value("islands", "detail", s.detail);
	s.detail_frequency = (float)(double)config->get_value("islands", "detail_frequency", s.detail_frequency);
	s.octaves = config->get_value("islands", "octaves", s.octaves);
	read_tuning(config, s);
	configure(s);
	return true;
}

bool VoxelWorld::adopt_dir(const String &p_dir) {
	if (!dir.is_empty() || p_dir.is_empty()) {
		last_error = "adopt_dir: this world already saves somewhere (or no directory given)";
		return false;
	}
	const String target = ProjectSettings::get_singleton()->globalize_path(p_dir);
	if (DirAccess::make_dir_recursive_absolute(target) != OK) {
		last_error = "Could not create " + target;
		return false;
	}
	// An older save there (of an earlier session) goes: this copy replaces it.
	const PackedStringArray files = DirAccess::get_files_at(target);
	for (int64_t i = 0; i < files.size(); i++) {
		const String name = files[i];
		if ((name.begins_with("r.") && name.ends_with(".bin")) || name == "world.cfg" || name.ends_with(".tmp")) {
			DirAccess::remove_absolute(target.path_join(name));
		}
	}
	stop_writer(); // (writes for the old directory, if any)
	dir = target;
	{
		std::lock_guard<std::mutex> lock(region_lock);
		region_files.clear();
	}
	if (!write_settings()) {
		dir = String();
		return false;
	}
	for (Chunk &chunk : chunks) {
		if (chunk.edited) {
			chunk.dirty = true;
		}
	}
	return true;
}

bool VoxelWorld::open(const String &p_dir, int p_threads) {
	close();
	bool ok = true;
	if (!p_dir.is_empty()) {
		dir = ProjectSettings::get_singleton()->globalize_path(p_dir);
		if (DirAccess::make_dir_recursive_absolute(dir) != OK) {
			last_error = "Could not create " + dir;
			ok = false;
		} else {
			const bool existing = FileAccess::file_exists(dir.path_join("world.cfg"));
			if (existing ? !read_settings() : !write_settings()) {
				if (last_error.is_empty()) {
					last_error = "Could not read " + dir.path_join("world.cfg");
				}
				ok = false;
			}
		}
		if (!ok) {
			dir = String();
		}
	}
	(void)p_threads;
	// A slot for every chunk of the world, none loaded yet (see load_near()).
	chunk_counts = Vector3i(settings.world_size / CHUNK, settings.world_height / CHUNK, settings.world_size / CHUNK);
	chunks.assign((size_t)chunk_counts.x * chunk_counts.y * chunk_counts.z, Chunk());
	{
		std::lock_guard<std::mutex> lock(loaded_lock);
		loaded_set.clear();
	}
	edited_list.clear();
	column_cache.clear();
	// Which chunks are edited, and their mips (their points stay on disk
	// until needed).
	if (!dir.is_empty()) {
		const PackedStringArray files = DirAccess::get_files_at(dir);
		for (int64_t i = 0; i < files.size(); i++) {
			const String name = files[i];
			if (name.ends_with(".tmp")) {
				DirAccess::remove_absolute(dir.path_join(name)); // an interrupted save
				continue;
			}
			const PackedStringArray parts = name.split(".");
			if (parts.size() == 5 && parts[0] == "r" && parts[4] == "bin") {
				const Vector3i r(parts[1].to_int(), parts[2].to_int(), parts[3].to_int());
				region_files.insert(r);
				load_region(r);
			}
		}
	}
	return ok;
}

void VoxelWorld::wait_load_batch() {
	if (load_batch && load_batch->thread.joinable()) {
		load_batch->thread.join();
	}
	load_batch.reset();
}

VoxelWorld::~VoxelWorld() {
	wait_load_batch();
	stop_writer();
}

void VoxelWorld::close() {
	wait_load_batch();
	stop_writer();
	pending_writes.clear();
	chunks.clear();
	{
		std::lock_guard<std::mutex> lock(loaded_lock);
		loaded_set.clear();
	}
	edited_list.clear();
	column_cache.clear();
	region_index.clear();
	region_files.clear();
	dir = String();
	last_error = String();
}

bool VoxelWorld::read_region_index(const String &p_path, std::vector<RegionEntry> &r_entries, int *r_version) const {
	r_entries.clear();
	Ref<FileAccess> file = FileAccess::open(p_path, FileAccess::READ);
	if (file.is_null()) {
		return false;
	}
	uint8_t head[8];
	const uint32_t magic = file->get_buffer(head, 8) == 8 ? get_u32(head) : 0;
	if (magic != REGION_MAGIC && magic != REGION_MAGIC_5 && magic != REGION_MAGIC_4 && magic != REGION_MAGIC_3 && magic != REGION_MAGIC_2 && magic != REGION_MAGIC_1) {
		return false;
	}
	if (r_version != nullptr) {
		*r_version = magic == REGION_MAGIC ? 6 : magic == REGION_MAGIC_5 ? 5 : (magic == REGION_MAGIC_4 ? 4 : (magic == REGION_MAGIC_3 ? 3 : (magic == REGION_MAGIC_2 ? 2 : 1)));
	}
	const uint32_t count = get_u32(head + 4);
	if (count > (uint32_t)(REGION * REGION * REGION)) {
		return false;
	}
	std::vector<uint8_t> table(count * 12);
	if (file->get_buffer(table.data(), table.size()) != table.size()) {
		return false;
	}
	uint64_t offset = 8 + table.size();
	for (uint32_t i = 0; i < count; i++) {
		RegionEntry e;
		e.local = table[i * 12] | table[i * 12 + 1] << 8;
		e.full_size = get_u32(&table[i * 12 + 4]);
		e.mips_size = get_u32(&table[i * 12 + 8]);
		e.full_offset = offset;
		e.mips_offset = offset + e.full_size;
		offset += (uint64_t)e.full_size + e.mips_size;
		r_entries.push_back(e);
	}
	return offset <= file->get_length();
}

const VoxelWorld::RegionIndex *VoxelWorld::cached_region_index(const Vector3i &p_region) const {
	auto it = region_index.find(p_region);
	if (it != region_index.end()) {
		return &it->second;
	}
	RegionIndex index;
	if (!region_files.count(p_region) || !read_region_index(region_path(p_region), index.entries, &index.version)) {
		return nullptr;
	}
	return &(region_index[p_region] = std::move(index));
}

void VoxelWorld::repair_doubled(Chunk &r_chunk) const {
	// A bug once loaded edited chunks reached past the world's wrap from the
	// wrong file, rebuilt them from mip 1 by repeating each of its points
	// twice along every axis (2-voxel terraces), and saved them so. Such a
	// chunk has every point equal to the even point at or below it; real
	// terrain never does (unless it's all one value). Interpolate those
	// points instead, and save it so.
	const int8_t *d = r_chunk.full.data();
	bool doubled = true, varied = false;
	for (int z = 0; z < CHUNK && doubled; z++) {
		for (int y = 0; y < CHUNK && doubled; y++) {
			for (int x = 0; x < CHUNK; x++) {
				const int8_t v = d[((size_t)z * CHUNK + y) * CHUNK + x];
				if (v != d[((size_t)(z & ~1) * CHUNK + (y & ~1)) * CHUNK + (x & ~1)]) {
					doubled = false;
					break;
				}
				varied |= v != d[0];
			}
		}
	}
	if (!doubled || !varied) {
		return;
	}
	std::vector<int8_t> even = r_chunk.full;
	upsample_half([&](int x, int y, int z) { return (float)even[((size_t)(2 * z) * CHUNK + 2 * y) * CHUNK + 2 * x]; }, r_chunk.full.data());
	r_chunk.dirty = true;
	repaired_chunks++;
}

bool VoxelWorld::read_full(const Vector3i &p_unwrapped_chunk, std::vector<int8_t> &r_full, std::vector<MaterialId> &r_materials) const {
	// Saved by the chunk's own coordinates, whichever repeat of the world it
	// was reached in.
	const Vector3i p_chunk = wrap_chunk(p_unwrapped_chunk);
	const Vector3i r = region_of(p_chunk);
	const Vector3i l = p_chunk - r * REGION;
	const int local = (l.z * REGION + l.y) * REGION + l.x;
	PackedByteArray compressed;
	int version = 0;
	{
		// The index and the read together: a save replaces the file and
		// forgets its index under the same lock.
		std::lock_guard<std::mutex> lock(region_lock);
		const RegionIndex *index = cached_region_index(r);
		if (index == nullptr) {
			return false;
		}
		for (const RegionEntry &e : index->entries) {
			if (e.local != local) {
				continue;
			}
			Ref<FileAccess> file = FileAccess::open(region_path(r), FileAccess::READ);
			if (file.is_null()) {
				return false;
			}
			file->seek(e.full_offset);
			compressed = file->get_buffer(e.full_size);
			version = index->version;
			break;
		}
	}
	if (version == 0) {
		return false;
	}
	const int64_t expected = (int64_t)chunk_bytes_size(CHUNK_POINTS, version);
	const PackedByteArray full = compressed.decompress(expected, COMPRESSION);
	if (full.size() != expected) {
		return false;
	}
	r_full.resize(CHUNK_POINTS);
	r_materials.resize(CHUNK_POINTS);
	std::memcpy(r_full.data(), full.ptr(), CHUNK_POINTS);
	if (version >= 2) {
		read_stored_materials(full.ptr(), CHUNK_POINTS, version, r_materials.data());
	} else {
		generate_materials(p_chunk, r_materials.data());
	}
	return true;
}

bool VoxelWorld::load_full(const Vector3i &p_unwrapped_chunk, Chunk &r_chunk) const {
	if (!read_full(p_unwrapped_chunk, r_chunk.full, r_chunk.full_materials)) {
		last_error = "Could not read chunk in " + region_path(region_of(wrap_chunk(p_unwrapped_chunk)));
		return false;
	}
	repair_doubled(r_chunk);
	return true;
}

void VoxelWorld::load_region(const Vector3i &p_region) {
	const String path = region_path(p_region);
	const RegionIndex *index = cached_region_index(p_region);
	Ref<FileAccess> file = FileAccess::open(path, FileAccess::READ);
	if (file.is_null() || index == nullptr) {
		last_error = "Could not read " + path;
		return;
	}
	const int64_t expected = (int64_t)chunk_bytes_size(MIP_BYTES, index->version);
	for (const RegionEntry &e : index->entries) {
		const Vector3i c = p_region * REGION + Vector3i(e.local % REGION, e.local / REGION % REGION, e.local / (REGION * REGION));
		Chunk *chunk = chunk_at(c);
		if (chunk == nullptr || wrap_chunk(c) != c) {
			last_error = "Chunk outside the world in " + path;
			continue;
		}
		if (!chunk->edited) {
			edited_list.push_back(c);
		}
		chunk->edited = true;
		chunk->dirty = false;
		chunk->loaded = false;
		chunk->mips.resize(MIP_BYTES);
		chunk->mip_materials.resize(MIP_BYTES);
		file->seek(e.mips_offset);
		const PackedByteArray mips = file->get_buffer(e.mips_size).decompress(expected, COMPRESSION);
		if (index->version >= 6 && mips.size() == expected) {
			std::memcpy(chunk->mips.data(), mips.ptr(), MIP_BYTES);
			read_stored_materials(mips.ptr(), MIP_BYTES, index->version, chunk->mip_materials.data());
		} else {
			// Older (before 6: materials picked another way, thin shapes
			// lost) or unreadable
			// mips: from the points.
			load_chunk(c, *chunk);
			update_mips(c);
			chunk->full = std::vector<int8_t>();
			chunk->full_materials = std::vector<MaterialId>();
			chunk->loaded = false;
		}
	}
}

void VoxelWorld::queue_region_write(const Vector3i &p_region) {
	if (dir.is_empty()) {
		return;
	}
	RegionWrite job;
	job.region = p_region;
	job.path = region_path(p_region);
	for (int local = 0; local < REGION * REGION * REGION; local++) {
		const Vector3i c = p_region * REGION + Vector3i(local % REGION, local / REGION % REGION, local / (REGION * REGION));
		Chunk *chunk = chunk_at(c);
		if (chunk == nullptr || !chunk->edited || wrap_chunk(c) != c) {
			continue;
		}
		RegionWrite::Entry e;
		e.chunk = c;
		e.local = local;
		e.mips = chunk->mips;
		e.mip_materials = chunk->mip_materials;
		if (!chunk->loaded) {
			e.from_file = true; // never dirty: what's in the file is current
		} else if (chunk->uniform()) {
			e.full.assign(CHUNK_POINTS, chunk->uniform_density);
			e.full_materials.assign(CHUNK_POINTS, chunk->uniform_material);
		} else {
			e.full = chunk->full;
			e.full_materials = chunk->full_materials;
		}
		chunk->dirty = false; // dirty again if the write fails (poll_writes())
		job.entries.push_back(std::move(e));
	}
	if (job.entries.empty()) {
		return;
	}
	pending_writes[p_region]++;
	{
		std::lock_guard<std::mutex> lock(write_mutex);
		write_queue.push_back(std::move(job));
		if (!writer.joinable()) {
			writer_stopping = false;
			writer = std::thread([this]() { writer_loop(); });
		}
	}
	write_wake.notify_one();
}

void VoxelWorld::writer_loop() {
	std::unique_lock<std::mutex> lock(write_mutex);
	while (true) {
		write_wake.wait(lock, [&] { return writer_stopping || !write_queue.empty(); });
		if (write_queue.empty()) {
			return; // stopping, and nothing left
		}
		RegionWrite job = std::move(write_queue.front());
		write_queue.pop_front();
		writer_busy = true;
		lock.unlock();
		const bool ok = write_region_now(job);
		lock.lock();
		writer_busy = false;
		if (!ok) {
			failed_writes.push_back({ job.region, "Could not write " + job.path });
		}
		finished_writes.push_back(job.region);
		write_done.notify_all();
	}
}

bool VoxelWorld::write_region_now(RegionWrite &r_write) {
	PackedByteArray table, blobs;
	uint32_t count = 0;
	for (RegionWrite::Entry &e : r_write.entries) {
		if (e.from_file && !read_full(e.chunk, e.full, e.full_materials)) {
			return false; // rather than drop the chunk from the region
		}
		const PackedByteArray full = chunk_bytes(e.full.data(), e.full_materials.data(), CHUNK_POINTS).compress(COMPRESSION);
		const PackedByteArray mips = chunk_bytes(e.mips.data(), e.mip_materials.data(), MIP_BYTES).compress(COMPRESSION);
		table.push_back((uint8_t)(e.local & 0xFF));
		table.push_back((uint8_t)(e.local >> 8));
		table.push_back(0);
		table.push_back(0);
		put_u32(table, (uint32_t)full.size());
		put_u32(table, (uint32_t)mips.size());
		blobs.append_array(full);
		blobs.append_array(mips);
		count++;
	}
	PackedByteArray out;
	put_u32(out, REGION_MAGIC);
	put_u32(out, count);
	out.append_array(table);
	out.append_array(blobs);
	// Write a temporary file, then rename it over the old one: a crash leaves
	// either the old region or the new one, never half of each. Under
	// region_lock: a background read mustn't use the old index on the new file.
	std::lock_guard<std::mutex> lock(region_lock);
	const String tmp = r_write.path + String(".tmp");
	{
		Ref<FileAccess> file = FileAccess::open(tmp, FileAccess::WRITE);
		if (file.is_null() || !file->store_buffer(out)) {
			return false;
		}
		file->flush();
	}
	if (DirAccess::rename_absolute(tmp, r_write.path) != OK) {
		return false;
	}
	region_files.insert(r_write.region);
	region_index.erase(r_write.region); // the offsets changed
	return true;
}

bool VoxelWorld::poll_writes() {
	std::vector<Vector3i> finished;
	std::vector<std::pair<Vector3i, String>> failed;
	{
		std::lock_guard<std::mutex> lock(write_mutex);
		finished.swap(finished_writes);
		failed.swap(failed_writes);
	}
	for (const Vector3i &r : finished) {
		auto it = pending_writes.find(r);
		if (it != pending_writes.end() && --it->second <= 0) {
			pending_writes.erase(it);
		}
	}
	for (const auto &[region, error] : failed) {
		last_error = error;
		// Its chunks get written again next time.
		for (int local = 0; local < REGION * REGION * REGION; local++) {
			Chunk *chunk = chunk_at(region * REGION + Vector3i(local % REGION, local / REGION % REGION, local / (REGION * REGION)));
			if (chunk != nullptr && chunk->edited) {
				chunk->dirty = true;
			}
		}
	}
	return failed.empty();
}

void VoxelWorld::flush_writes() {
	if (writer.joinable()) {
		std::unique_lock<std::mutex> lock(write_mutex);
		write_done.wait(lock, [&] { return write_queue.empty() && !writer_busy; });
	}
}

void VoxelWorld::stop_writer() {
	if (!writer.joinable()) {
		return;
	}
	{
		std::lock_guard<std::mutex> lock(write_mutex);
		writer_stopping = true;
	}
	write_wake.notify_all();
	writer.join(); // after writing what's queued
	poll_writes();
}

bool VoxelWorld::save(bool p_wait) {
	// Only edited chunks are ever dirty: going through those, not every
	// chunk of the world (4 million by default: a 35 ms hitch each autosave).
	std::unordered_set<Vector3i, Vector3iHash> dirty_regions;
	for (const Vector3i &c : edited_list) {
		const Chunk *chunk = chunk_at(c);
		if (chunk != nullptr && chunk->dirty) {
			dirty_regions.insert(region_of(c));
		}
	}
	for (const Vector3i &r : dirty_regions) {
		queue_region_write(r);
	}
	if (!p_wait) {
		return poll_writes();
	}
	flush_writes();
	return poll_writes();
}

void VoxelWorld::set_change_tracking(bool p_on) {
	track_changes = p_on;
	if (!p_on) {
		changes.clear();
	}
}

void VoxelWorld::take_changes(std::vector<ChangedChunk> &r_changes) {
	r_changes.clear();
	r_changes.reserve(changes.size());
	for (auto &[key, before] : changes) {
		r_changes.push_back(std::move(before));
	}
	changes.clear();
}

void VoxelWorld::edited_chunk_list(std::vector<Vector3i> &r_chunks) const {
	r_chunks = edited_list;
}

bool VoxelWorld::read_chunk(const Vector3i &p_chunk, std::vector<int8_t> &r_density, std::vector<MaterialId> &r_materials) const {
	const Chunk *chunk = loaded_chunk(p_chunk);
	if (chunk == nullptr) {
		return false;
	}
	r_density.resize(CHUNK_POINTS);
	r_materials.resize(CHUNK_POINTS);
	for (size_t i = 0; i < (size_t)CHUNK_POINTS; i++) {
		r_density[i] = chunk_density(*chunk, i);
		r_materials[i] = chunk_material(*chunk, i);
	}
	return true;
}

int VoxelWorld::get_edited_chunk_count() const {
	return (int)edited_list.size();
}

int VoxelWorld::get_full_chunk_count() const {
	int count = 0;
	for (const Chunk &chunk : chunks) {
		count += chunk.loaded && !chunk.uniform();
	}
	return count;
}

int VoxelWorld::get_loaded_chunk_count() const {
	int count = 0;
	for (const Chunk &chunk : chunks) {
		count += chunk.loaded;
	}
	return count;
}

int VoxelWorld::get_dirty_chunk_count() const {
	int count = 0;
	for (const Vector3i &c : edited_list) {
		const Chunk *chunk = chunk_at(c);
		count += chunk != nullptr && chunk->dirty;
	}
	return count;
}

int64_t VoxelWorld::get_memory_bytes() const {
	int64_t bytes = (int64_t)chunks.capacity() * sizeof(Chunk);
	for (const Chunk &chunk : chunks) {
		bytes += (int64_t)chunk.full.capacity() + (int64_t)chunk.full_materials.capacity() * sizeof(MaterialId);
		bytes += (int64_t)chunk.mips.capacity() + (int64_t)chunk.mip_materials.capacity() * sizeof(MaterialId);
	}
	return bytes;
}
