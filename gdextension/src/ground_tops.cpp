#include "ground_tops.h"

#include <godot_cpp/variant/packed_byte_array.hpp>

#include <algorithm>
#include <cmath>
#include <cstring>

using namespace godot;

void GroundTops::open(const VoxelWorld *p_world) {
	close();
	if (p_world == nullptr || !p_world->has_generated_water()) {
		return;
	}
	world = p_world;
	world_cells = std::max(1, world->world_size() / CELL);
	size = std::min(N, world_cells);
	slack = world->generated_ground_slack();
	data.assign((size_t)size * size * 4, 0.0f);
	for (size_t i = 0; i < data.size(); i += 4) {
		data[i + 2] = -1.0f; // (holds no cell yet)
		data[i + 3] = -1.0f;
	}
	center_x = center_z = INT32_MIN;
	ring = 0;
	done = 0;
	dirty = true;
}

void GroundTops::close() {
	world = nullptr;
	data.clear();
	bound = false;
	dirty = false;
}

bool GroundTops::holds(int p_cx, int p_cz) const {
	const size_t i = ((size_t)(p_cz % size) * size + (size_t)(p_cx % size)) * 4;
	return (int)data[i + 2] == p_cx && (int)data[i + 3] == p_cz;
}

void GroundTops::work_out(int p_cx, int p_cz) {
	// The ground's height at 3 x 3 points over the cell (its corners, edge
	// middles, middle); between them it can be higher or lower by up to
	// half the steepest step between neighbours.
	constexpr int K = 3;
	constexpr int STEP = CELL / (K - 1);
	float h[K][K];
	const int x0 = p_cx * CELL, z0 = p_cz * CELL;
	float low = 1e30f, high = -1e30f;
	for (int j = 0; j < K; j++) {
		for (int i = 0; i < K; i++) {
			h[j][i] = world->generated_ground_height(x0 + i * STEP, z0 + j * STEP);
			low = std::min(low, h[j][i]);
			high = std::max(high, h[j][i]);
		}
	}
	float steep = 0.0f;
	for (int j = 0; j < K; j++) {
		for (int i = 0; i + 1 < K; i++) {
			steep = std::max(steep, std::abs(h[j][i + 1] - h[j][i]));
			steep = std::max(steep, std::abs(h[i + 1][j] - h[i][j]));
		}
	}
	const float margin = slack + steep * 0.5f;
	const size_t at = ((size_t)(p_cz % size) * size + (size_t)(p_cx % size)) * 4;
	data[at + 0] = low - margin;
	data[at + 1] = high + margin;
	data[at + 2] = (float)p_cx;
	data[at + 3] = (float)p_cz;
	dirty = true;
	done++;
}

void GroundTops::update(const Vector3 &p_camera, std::chrono::steady_clock::time_point p_deadline) {
	if (world == nullptr) {
		return;
	}
	const int cx = wrap_cell((int)std::floor(p_camera.x / CELL));
	const int cz = wrap_cell((int)std::floor(p_camera.z / CELL));
	if (cx != center_x || cz != center_z) {
		center_x = cx;
		center_z = cz;
		ring = 0; // (from the middle again: done ones are passed over)
	}
	const int reach = size >= world_cells ? (size + 1) / 2 : size / 2 - 1;
	int checked = 0;
	while (ring <= reach) {
		const int r = ring;
		bool cut = false;
		for (int dz = -r; dz <= r && !cut; dz++) {
			const bool edge_row = dz == -r || dz == r;
			for (int dx = -r; dx <= r; dx += (edge_row || r == 0) ? 1 : 2 * r) {
				const int x = wrap_cell(cx + dx), z = wrap_cell(cz + dz);
				if (!holds(x, z)) {
					work_out(x, z);
				}
				if ((++checked & 15) == 0 && std::chrono::steady_clock::now() >= p_deadline) {
					cut = true;
					break;
				}
			}
		}
		if (cut) {
			return; // (this ring again next time: what's done is passed over)
		}
		ring++;
	}
}

void GroundTops::bind(const Ref<ShaderMaterial> &p_material, bool p_all) {
	if (p_material.is_null()) {
		return;
	}
	if (world == nullptr) {
		if (p_all) {
			p_material->set_shader_parameter("ground_tops_on", false);
		}
		return;
	}
	const auto now = std::chrono::steady_clock::now();
	if (dirty && (texture.is_null() || now - uploaded_at > std::chrono::milliseconds(150))) {
		PackedByteArray bytes;
		bytes.resize((int64_t)(data.size() * sizeof(float)));
		std::memcpy(bytes.ptrw(), data.data(), data.size() * sizeof(float));
		if (image.is_null() || image->get_width() != size) {
			image = Image::create_from_data(size, size, false, Image::FORMAT_RGBAF, bytes);
			texture = ImageTexture::create_from_image(image);
			bound = false;
		} else {
			image->set_data(size, size, false, Image::FORMAT_RGBAF, bytes);
			texture->update(image);
		}
		dirty = false;
		uploaded_at = now;
	}
	if ((p_all || !bound) && texture.is_valid()) {
		p_material->set_shader_parameter("ground_tops_on", true);
		p_material->set_shader_parameter("ground_tops", texture);
		p_material->set_shader_parameter("ground_tops_size", size);
		p_material->set_shader_parameter("ground_tops_cell", (float)CELL);
		p_material->set_shader_parameter("ground_tops_world", world_cells);
		bound = true;
	}
}
