#pragma once

#include "voxel_world.h"

#include <godot_cpp/classes/image.hpp>
#include <godot_cpp/classes/image_texture.hpp>
#include <godot_cpp/classes/shader_material.hpp>

#include <chrono>
#include <vector>

namespace godot {

// Where generated water may be, far off (drawing: terrain.gdshader's
// generated_water()). Generated water (VoxelWorld::has_generated_water())
// fills to sea_level what's open to the sky as generated: Water tags it
// exactly in the chunks it tracks; everywhere else the terrain shader asks
// this. A map round the view, CELL voxels a texel, N texels a side (the
// whole world if it's smaller), of how low and how high the generated
// ground's top can be in each cell: below the low, a point's under the
// ground (dry); above the high, nothing generated is over it (water, if
// it's air and below sea_level); between, the shader looks straight up.
//
// Texels: (low, high, the cell's x, its z): a texel holds the cell its
// last two say (a cell's texel is its coordinates modulo N), so the map
// can follow the view without moving anything. Filled nearest the view
// first, a little each frame.
class GroundTops {
public:
	static constexpr int N = 256;
	static constexpr int CELL = 16;

	void open(const VoxelWorld *p_world);
	void close();
	// Cells near p_camera not done yet, until p_deadline.
	void update(const Vector3 &p_camera, std::chrono::steady_clock::time_point p_deadline);
	// Up to the terrain material (the texture once, then what changed,
	// now and then).
	void bind(const Ref<ShaderMaterial> &p_material, bool p_all);
	bool is_on() const { return world != nullptr; }
	int get_done() const { return done; }

private:
	const VoxelWorld *world = nullptr;
	int size = N; // texels a side (N, or fewer for a small world)
	int world_cells = 0; // cells across the world
	float slack = 0.0f;
	std::vector<float> data; // size * size * 4
	Ref<Image> image;
	Ref<ImageTexture> texture;
	bool bound = false;
	bool dirty = false;
	std::chrono::steady_clock::time_point uploaded_at;
	int center_x = INT32_MIN, center_z = INT32_MIN;
	int ring = 0;
	int done = 0; // (cells worked out: stats)

	int wrap_cell(int p_c) const { return ((p_c % world_cells) + world_cells) % world_cells; }
	bool holds(int p_cx, int p_cz) const;
	void work_out(int p_cx, int p_cz);
};

} // namespace godot
