#include "sculpt_terrain.h"
#include <unordered_map>

#include <chrono>

#include "density_body.h"
#include "density_shape.h"
#include "parallel.h"

#include <godot_cpp/classes/time.hpp>
#include <godot_cpp/classes/file_access.hpp>
#include <godot_cpp/core/class_db.hpp>
#include <godot_cpp/core/error_macros.hpp>
#include <godot_cpp/classes/engine.hpp>
#include <godot_cpp/variant/aabb.hpp>
#include <godot_cpp/variant/transform3d.hpp>
#include <godot_cpp/variant/packed_byte_array.hpp>
#include <godot_cpp/variant/packed_vector3_array.hpp>
#include <godot_cpp/variant/typed_array.hpp>
#include <godot_cpp/variant/utility_functions.hpp>

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstring>
#include <queue>

using namespace godot;

namespace {

// Replaces a block of densities (x fastest, then y, then z) with the signed
// distance from each point to the surface (where the density crosses 0),
// clamped to DENSITY_CLAMP, keeping each point's side.
//
// Points next to the surface get it from the density itself: along each
// grid edge that crosses it, the crossing's linear position, and the value
// divided by the local slope, whichever is nearer. The rest take the nearest
// of those plus the path to it, over a two-pass 26-neighbour distance
// transform (within ~8% of straight-line distance). Surface outside the
// block is unknown, so only points at least CLAMP inside its edge come out
// right.
//
// Work is skipped in 8^3 tiles with no surface in or next to them: their
// points are at least 8 (> CLAMP) from it, so they just get +-CLAMP.
void redistance(std::vector<float> &r_values, const Vector3i &p_size) {
	const int nx = p_size.x, ny = p_size.y, nz = p_size.z;
	const int T = 8;
	const int tx = (nx + T - 1) / T, ty = (ny + T - 1) / T, tz = (nz + T - 1) / T;
	// Padded copy: a 1-point border of "infinitely far" so the transform's
	// inner loop needs no bounds checks.
	const int px = nx + 2, py = ny + 2, pz = nz + 2;
	const ptrdiff_t psy = px, psz = (ptrdiff_t)px * py;
	const float INF = 1e30f;
	std::vector<float> dist((size_t)px * py * pz, INF);
	auto at = [&](int x, int y, int z) { return (size_t)z * nx * ny + (size_t)y * nx + x; };
	auto pat = [&](int x, int y, int z) { return (z + 1) * psz + (y + 1) * psy + (x + 1); };
	std::vector<uint8_t> crossing((size_t)tx * ty * tz, 0);
	auto tile = [&](int x, int y, int z) { return ((size_t)(z / T) * ty + y / T) * tx + x / T; };

	// Seeds: points next to a crossing. A slice of z per task: it writes its
	// own points and the next slice's, so even slices go first, then odd
	// ones (no two tasks write the same point).
	const size_t step[3] = { 1, (size_t)nx, (size_t)nx * ny };
	const ptrdiff_t pstep[3] = { 1, psy, psz };
	for (int parity = 0; parity < 2; parity++) WorkerPool::get().run((nz - parity + 1) / 2, [&](int k) {
		const int z = k * 2 + parity;
		for (int y = 0; y < ny; y++) {
			for (int x = 0; x < nx; x++) {
				const size_t i = at(x, y, z);
				const ptrdiff_t pi = pat(x, y, z);
				const float v = r_values[i];
				const int pos[3] = { x, y, z };
				const int lim[3] = { nx, ny, nz };
				for (int a = 0; a < 3; a++) {
					if (pos[a] + 1 >= lim[a]) {
						continue;
					}
					const float w = r_values[i + step[a]];
					if ((v > 0.0f) == (w > 0.0f)) {
						continue;
					}
					const float t = v / (v - w); // crossing, from this point
					dist[pi] = std::min(dist[pi], t);
					dist[pi + pstep[a]] = std::min(dist[pi + pstep[a]], 1.0f - t);
				}
			}
		}
	});
	// Tiles with surface: those with a seed (both ends of a crossing are).
	for (int z = 0; z < nz; z++) {
		for (int y = 0; y < ny; y++) {
			const float *row = &dist[pat(0, y, z)];
			for (int x = 0; x < nx; x++) {
				if (row[x] < INF) {
					crossing[tile(x, y, z)] = 1;
				}
			}
		}
	}
	// A tile is worked on if it or a neighbour has surface.
	std::vector<uint8_t> active(crossing.size(), 0);
	for (int z = 0; z < tz; z++) {
		for (int y = 0; y < ty; y++) {
			for (int x = 0; x < tx; x++) {
				bool any = false;
				for (int dz = -1; dz <= 1 && !any; dz++) {
					for (int dy = -1; dy <= 1 && !any; dy++) {
						for (int dx = -1; dx <= 1 && !any; dx++) {
							const int ax = x + dx, ay = y + dy, az = z + dz;
							any = ax >= 0 && ay >= 0 && az >= 0 && ax < tx && ay < ty && az < tz && crossing[((size_t)az * ty + ay) * tx + ax];
						}
					}
				}
				active[((size_t)z * ty + y) * tx + x] = any;
			}
		}
	}
	// Refine the seeds with value / slope, which is closer for surfaces at an
	// angle to the grid (each point on its own: slices side by side).
	WorkerPool::get().run(std::max(nz - 2, 0), [&](int k) {
		const int z = k + 1;
		for (int y = 1; y + 1 < ny; y++) {
			for (int x = 1; x + 1 < nx; x++) {
				const ptrdiff_t pi = pat(x, y, z);
				if (dist[pi] >= INF) {
					continue;
				}
				const size_t i = at(x, y, z);
				const float gx = (r_values[i + step[0]] - r_values[i - step[0]]) * 0.5f;
				const float gy = (r_values[i + step[1]] - r_values[i - step[1]]) * 0.5f;
				const float gz = (r_values[i + step[2]] - r_values[i - step[2]]) * 0.5f;
				const float g = std::sqrt(gx * gx + gy * gy + gz * gz);
				if (g > 1e-3f) {
					dist[pi] = std::min(dist[pi], std::abs(r_values[i]) / g);
				}
			}
		}
	});
	// Two passes over the 13 neighbours before / after each point, in
	// active tiles only (inactive ones stay "infinitely far", which is fine:
	// any path through them is longer than CLAMP).
	ptrdiff_t offset[13];
	float length[13];
	int count = 0;
	for (int dz = -1; dz <= 0; dz++) {
		for (int dy = -1; dy <= 1; dy++) {
			for (int dx = -1; dx <= 1; dx++) {
				if (dz == 0 && (dy > 0 || (dy == 0 && dx >= 0))) {
					continue;
				}
				offset[count] = dz * psz + dy * psy + dx;
				length[count] = std::sqrt((float)(dx * dx + dy * dy + dz * dz));
				count++;
			}
		}
	}
	float *d = dist.data();
	for (int z = 0; z < nz; z++) {
		for (int y = 0; y < ny; y++) {
			for (int t = 0; t < tx; t++) {
				if (!active[((size_t)(z / T) * ty + y / T) * tx + t]) {
					continue;
				}
				for (int x = t * T; x < std::min((t + 1) * T, nx); x++) {
					float *p = d + pat(x, y, z);
					float best = *p;
					for (int k = 0; k < 13; k++) {
						best = std::min(best, p[offset[k]] + length[k]);
					}
					*p = best;
				}
			}
		}
	}
	for (int z = nz - 1; z >= 0; z--) {
		for (int y = ny - 1; y >= 0; y--) {
			for (int t = tx - 1; t >= 0; t--) {
				if (!active[((size_t)(z / T) * ty + y / T) * tx + t]) {
					continue;
				}
				for (int x = std::min((t + 1) * T, nx) - 1; x >= t * T; x--) {
					float *p = d + pat(x, y, z);
					float best = *p;
					for (int k = 0; k < 13; k++) {
						best = std::min(best, p[-offset[k]] + length[k]);
					}
					*p = best;
				}
			}
		}
	}
	WorkerPool::get().run(nz, [&](int z) {
		for (int y = 0; y < ny; y++) {
			for (int x = 0; x < nx; x++) {
				float &v = r_values[at(x, y, z)];
				const float e = std::min(d[pat(x, y, z)], DENSITY_CLAMP);
				v = v > 0.0f ? e : -e;
			}
		}
	});
}

// The material at q, taken from a grid of points (p_value, p_material by
// point, clamped to p_lo..p_hi): of the solid one of the 8 round it nearest
// the surface (the grass on top, not the stone under it). The nearest point
// alone is often air, whose material is whatever it last held (stone, far
// from any ground): tools that move material by sampling it, over and over,
// turned all they stretched to stone.
template <typename V, typename M>
MaterialId solid_material_near(const Vector3 &q, const Vector3i &p_lo, const Vector3i &p_hi, V p_value, M p_material) {
	const int x0 = (int)std::floor(q.x), y0 = (int)std::floor(q.y), z0 = (int)std::floor(q.z);
	float best = INFINITY;
	Vector3i at(std::clamp((int)std::lround(q.x), p_lo.x, p_hi.x), std::clamp((int)std::lround(q.y), p_lo.y, p_hi.y), std::clamp((int)std::lround(q.z), p_lo.z, p_hi.z));
	for (int k = 0; k < 8; k++) {
		const int x = std::clamp(x0 + (k & 1), p_lo.x, p_hi.x), y = std::clamp(y0 + ((k >> 1) & 1), p_lo.y, p_hi.y), z = std::clamp(z0 + ((k >> 2) & 1), p_lo.z, p_hi.z);
		const float v = p_value(x, y, z);
		if (v > 0.0f && v < best) {
			best = v;
			at = Vector3i(x, y, z);
		}
	}
	return p_material(at.x, at.y, at.z);
}

// Points that became solid (p_needs) with no ground next to them to take a
// material from take that of the nearest one that has one, along a path
// through solid points (6 neighbours): a surface pushed out several voxels
// in one go, or a snake's tendril reaching past what it grabbed, keeps the
// material it grew from instead of the one air happens to hold (stone).
void spread_materials(const Vector3i &p_size, const std::vector<float> &p_after, const std::vector<uint8_t> &p_needs, std::vector<MaterialId> &r_materials) {
	const int nx = p_size.x, ny = p_size.y, nz = p_size.z;
	const ptrdiff_t sy = nx, sz = (ptrdiff_t)nx * ny;
	std::vector<uint8_t> done(p_after.size(), 0);
	std::vector<int> queue;
	auto each_neighbour = [&](int i, auto p_function) {
		const int x = i % nx, y = i / nx % ny, z = (int)(i / sz);
		if (x > 0) p_function(i - 1);
		if (x + 1 < nx) p_function(i + 1);
		if (y > 0) p_function(i - (int)sy);
		if (y + 1 < ny) p_function(i + (int)sy);
		if (z > 0) p_function(i - (int)sz);
		if (z + 1 < nz) p_function(i + (int)sz);
	};
	bool any = false;
	for (size_t i = 0; i < p_needs.size() && !any; i++) {
		any = p_needs[i];
	}
	if (!any) {
		return;
	}
	for (int i = 0; i < (int)p_after.size(); i++) {
		if (p_after[i] > 0.0f && !p_needs[i]) {
			done[i] = 1;
			bool next_to_new = false;
			each_neighbour(i, [&](int j) { next_to_new |= p_needs[j] != 0; });
			if (next_to_new) {
				queue.push_back(i);
			}
		}
	}
	for (size_t head = 0; head < queue.size(); head++) {
		const int i = queue[head];
		each_neighbour(i, [&](int j) {
			if (p_needs[j] && !done[j] && p_after[j] > 0.0f) {
				done[j] = 1;
				r_materials[j] = r_materials[i];
				queue.push_back(j);
			}
		});
	}
}

} // namespace

// For DensityShape (density_shape.h), which edits small grids the same way.
void godot::density_redistance(std::vector<float> &r_values, const Vector3i &p_size) {
	redistance(r_values, p_size);
}

void godot::density_spread_materials(const Vector3i &p_size, const std::vector<float> &p_after, const std::vector<uint8_t> &p_needs, std::vector<MaterialId> &r_materials) {
	spread_materials(p_size, p_after, p_needs, r_materials);
}

// --- Settings ------------------------------------------------------------------

void SculptTerrain::set_material(const Ref<ShaderMaterial> &p_material) {
	material = p_material;
	bind_material();
}

void SculptTerrain::set_prepass_material(const Ref<ShaderMaterial> &p_material) {
	prepass_material = p_material;
	bind_material();
}

void SculptTerrain::set_body_material(const Ref<ShaderMaterial> &p_material) {
	body_material = p_material;
	bind_material();
	if (body_material.is_valid() && body_atlas.is_valid()) {
		body_material->set_shader_parameter("body_atlas", body_atlas);
	}
}

void SculptTerrain::set_body_parameter(const StringName &p_name, const Variant &p_value) {
	for (const Ref<ShaderMaterial> &m : { material, body_material }) {
		if (m.is_valid()) {
			m->set_shader_parameter(p_name, p_value);
		}
	}
}

bool SculptTerrain::scan_glow(const Vector3i &p_chunk, std::vector<GlowPatch> &r_patches) const {
	r_patches.clear();
	const int C = VoxelWorld::CHUNK;
	const int8_t *data = nullptr;
	const MaterialId *materials = nullptr;
	int side = 0;
	if (!world.edited_data(p_chunk, 0, data, materials, side)) {
		int8_t d;
		MaterialId m;
		if (!world.loaded_uniform(p_chunk, d, m)) {
			return false;
		}
		if (d > 0 && m == MAT_STAR) { // all star
			r_patches.push_back({ Vector3(C, C, C) * 0.5f, Vector3(), (float)VoxelWorld::CHUNK_POINTS });
		}
		return true;
	}
	if (materials == nullptr || side != C) {
		return true;
	}
	const int CELL = 8, CELLS = C / CELL;
	GlowSum cells[(C / 8) * (C / 8) * (C / 8)];
	size_t i = 0;
	for (int z = 0; z < C; z++) {
		for (int y = 0; y < C; y++) {
			for (int x = 0; x < C; x++, i++) {
				if (materials[i] == MAT_STAR && data[i] > 0) { // a cubic voxel of it
					cells[((z / CELL) * CELLS + y / CELL) * CELLS + x / CELL].add(Vector3((float)x, (float)y, (float)z), Vector3(), 1.0f);
				}
			}
		}
	}
	for (const GlowSum &s : cells) {
		if (s.weight > 0.0f) {
			r_patches.push_back(s.patch());
		}
	}
	return true;
}

void SculptTerrain::join_glow(std::vector<GlowPatch> &p_patches, const std::vector<float> *p_reach, std::vector<GlowPatch> &r_lumps, std::vector<float> &r_reach) {
	// Each joins the first bigger one it touches (within 6 voxels of its
	// rough radius), so a big one is one bright light rather than many
	// overlapping ones.
	std::vector<size_t> order(p_patches.size());
	for (size_t i = 0; i < order.size(); i++) {
		order[i] = i;
	}
	std::sort(order.begin(), order.end(), [&](size_t a, size_t b) { return p_patches[a].weight > p_patches[b].weight; });
	std::vector<GlowSum> lumps;
	r_reach.clear();
	for (size_t i : order) {
		const GlowPatch &g = p_patches[i];
		const float own = p_reach != nullptr ? (*p_reach)[i] : 0.6f * std::cbrt(g.weight);
		bool joined = false;
		for (size_t k = 0; k < lumps.size() && k < 256; k++) {
			const Vector3 middle = lumps[k].position / lumps[k].weight;
			const float d = middle.distance_to(g.position);
			if (d < r_reach[k] + own + 6.0f) {
				lumps[k].add(g.position, Vector3(), g.weight);
				r_reach[k] = std::max(r_reach[k], d + own);
				joined = true;
				break;
			}
		}
		if (!joined) {
			lumps.push_back(GlowSum());
			lumps.back().add(g.position, Vector3(), g.weight);
			r_reach.push_back(own);
		}
	}
	r_lumps.clear();
	for (const GlowSum &l : lumps) {
		r_lumps.push_back(l.patch());
	}
}

void SculptTerrain::bind_glow_lights(const Vector3 &p_camera) {
	if (material.is_null()) {
		return;
	}
	std::vector<Vector3i> updated;
	world.take_updated(updated);
	for (const Vector3i &c : updated) {
		glow_chunks.erase(c);
	}
	const float reach_far = glow_reach();
	// The ground's: looked over again now and then (every edited chunk is
	// checked against the box), or when something was edited; joined into
	// lumps then, not every frame.
	if (!updated.empty() || ++glow_frames >= 15 || glow_ground_camera.distance_to(p_camera) > 32.0f * glow_scale) {
		glow_frames = 0;
		glow_ground_camera = p_camera;
		std::vector<GlowPatch> ground;
		const Vector3 reach(reach_far, reach_far, reach_far);
		const Vector3i lo = Vector3i((p_camera - reach).floor()), hi = Vector3i((p_camera + reach).ceil());
		std::vector<Vector3i> chunks;
		world.edited_chunks_in(lo, hi, chunks);
		const int C = VoxelWorld::CHUNK;
		for (const Vector3i &c : chunks) {
			const Vector3i key = world.wrap_chunk(c);
			auto it = glow_chunks.find(key);
			if (it == glow_chunks.end()) {
				std::vector<GlowPatch> patches;
				if (!scan_glow(key, patches)) {
					continue; // (not in memory yet: next time)
				}
				it = glow_chunks.emplace(key, std::move(patches)).first;
			}
			const Vector3 base((float)(c.x * C), (float)(c.y * C), (float)(c.z * C));
			for (const GlowPatch &g : it->second) {
				ground.push_back({ base + g.position, g.color, g.weight });
			}
		}
		join_glow(ground, nullptr, glow_ground, glow_ground_reach);
	}
	std::vector<GlowPatch> patches = glow_ground;
	std::vector<float> patch_reach = glow_ground_reach;
	for (DensityBody3D *b : DensityBody3D::all()) {
		if (b->is_inside_tree() && b->is_visible_in_tree()) {
			const size_t before = patches.size();
			b->glow_patches(patches);
			for (size_t i = before; i < patches.size(); i++) {
				patch_reach.push_back(0.6f * std::cbrt(patches[i].weight));
			}
		}
	}
	std::vector<GlowPatch> lumps;
	std::vector<float> lump_reach;
	join_glow(patches, &patch_reach, lumps, lump_reach);
	// As lights (at glow_scale 1): some light from even a speck (brightness
	// 0.3, reaching ~8 voxels); a 4 x 4 x 4 lump (64 cubic voxels)
	// brightness 1 (the sun's) out to ~30, enough for a room; up to 1.5,
	// ever farther. The ones lighting the most round the camera. All in the
	// star block's color.
	const Color star = get_material_color(MAT_STAR).srgb_to_linear();
	struct Light {
		Vector3 position, color;
		float intensity, range, score, radius;
	};
	std::vector<Light> lights;
	lights.reserve(lumps.size());
	for (size_t i = 0; i < lumps.size(); i++) {
		const GlowPatch &g = lumps[i];
		const float size = std::sqrt(g.weight / 64.0f);
		const float intensity = std::min(0.3f + 0.7f * size, 1.5f);
		const float range = std::min(8.0f + 22.0f * size, 300.0f) * glow_scale;
		const Vector3 color(star.r, star.g, star.b);
		const float d = g.position.distance_to(p_camera);
		if (d > range + reach_far) {
			continue;
		}
		const float near = std::max(d - range, 0.0f) / range;
		// (Its rough radius: the shaders' shadow rays stop short of it.)
		lights.push_back({ g.position, color, intensity, range, intensity / (1.0f + near * near), lump_reach[i] });
	}
	for (int64_t i = 0; i < std::min(script_lights.size(), script_light_colors.size()); i++) {
		const Vector4 l = script_lights[i];
		const Color col = script_light_colors[i];
		const Vector3 at(l.x, l.y, l.z);
		const float range = std::max(l.w, 1.0f);
		const float intensity = std::max(std::max(col.r, col.g), std::max(col.b, 0.001f));
		const float d = at.distance_to(p_camera);
		if (d > range + reach_far) {
			continue;
		}
		const float near = std::max(d - range, 0.0f) / range;
		lights.push_back({ at, Vector3(col.r, col.g, col.b) / intensity, intensity, range, intensity / (1.0f + near * near), 0.5f });
	}
	const size_t count = std::min<size_t>(lights.size(), MAX_GLOW_LIGHTS);
	std::partial_sort(lights.begin(), lights.begin() + count, lights.end(), [](const Light &a, const Light &b) { return a.score > b.score; });
	PackedVector4Array positions, colors;
	positions.resize(MAX_GLOW_LIGHTS);
	colors.resize(MAX_GLOW_LIGHTS);
	for (size_t k = 0; k < count; k++) {
		const Light &l = lights[k];
		positions.set(k, Vector4(l.position.x, l.position.y, l.position.z, l.range));
		colors.set(k, Vector4(l.color.x * l.intensity, l.color.y * l.intensity, l.color.z * l.intensity, l.radius));
	}
	set_body_parameter("glow_lights", positions);
	set_body_parameter("glow_light_colors", colors);
	set_body_parameter("glow_light_count", (int)count);
}

void SculptTerrain::set_script_lights(const PackedVector4Array &p_lights, const PackedColorArray &p_colors) {
	script_lights = p_lights;
	script_light_colors = p_colors;
}

void SculptTerrain::set_extra_materials(const Array &p_materials) {
	extra_materials = p_materials;
	bind_material();
}

std::vector<Ref<ShaderMaterial>> SculptTerrain::clip_materials() const {
	std::vector<Ref<ShaderMaterial>> list;
	for (const Ref<ShaderMaterial> &m : { material, prepass_material, body_material }) {
		if (m.is_valid()) {
			list.push_back(m);
		}
	}
	for (int64_t i = 0; i < extra_materials.size(); i++) {
		const Ref<ShaderMaterial> m = extra_materials[i];
		if (m.is_valid()) {
			list.push_back(m);
		}
	}
	return list;
}

void SculptTerrain::set_view_distance(double p_value) {
	view_distance = std::max(p_value, 16.0);
	bind_material();
}

Variant SculptTerrain::find_island(const Vector3 &p_near) const {
	Vector3 top;
	return world.find_island(p_near, top) ? Variant(top) : Variant();
}

void SculptTerrain::set_gpu_generation(bool p_on) {
	gpu_generation = p_on;
	if (opened) {
		finish_gpu_edits();
		clipmap.set_gpu_generation(p_on && clip_gpu.set_generator(p_on ? &world : nullptr));
	}
}

void SculptTerrain::set_clip_size(int p_size) {
	ERR_FAIL_COND_MSG(p_size < 2 * Clipmap::BRICK || p_size % Clipmap::BRICK != 0, vformat("SculptTerrain.clip_size must be a multiple of %d.", Clipmap::BRICK));
	clip_size = p_size;
}

void SculptTerrain::set_clip_levels(int p_levels) {
	ERR_FAIL_COND_MSG(p_levels < 1 || p_levels > MAX_CLIP_LEVELS, vformat("SculptTerrain.clip_levels must be 1 to %d.", MAX_CLIP_LEVELS));
	clip_levels = p_levels;
}

int SculptTerrain::worker_count() const {
	return resolve_thread_count(thread_count);
}

void SculptTerrain::report_world_error(const String &p_what) {
	UtilityFunctions::push_error(vformat("SculptTerrain: %s: %s", p_what, world.get_last_error()));
}

// --- World -----------------------------------------------------------------------

bool SculptTerrain::open_world() {
	if (opened) {
		save_world();
	}
	for (GpuBatch &batch : gpu_batches) {
		clip_gpu.free_results(batch.buffer);
	}
	gpu_batches.clear();
	gpu_queued.clear();
	clipmap.cancel_jobs(); // they read the generator settings
	cache_generation++;
	world.configure(island_settings);
	// Generates the whole world (it all stays in memory), then the edits.
	const auto started = std::chrono::steady_clock::now();
	const bool ok = world.open(save_path, worker_count());
	if (!ok) {
		report_world_error("could not open " + save_path + " (the world won't be saved)");
	}
	island_settings = world.get_base_settings(); // a saved world keeps its own
	const int64_t opened_ms = std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now() - started).count();
	clipmap.configure(clip_size, clip_levels);
	// The levels' textures on the GPU (empty until their blocks go up), and
	// unedited ground generated there.
	clip_gpu.init(clip_size, clip_levels);
	clipmap.set_gpu_generation(gpu_generation && clip_gpu.set_generator(&world));
	water.open(&world);
	world.set_edit_hook(&SculptTerrain::water_edit_hook, this);
	water.init_gpu();
	water_clock = std::chrono::steady_clock::now();
	UtilityFunctions::print(vformat("SculptTerrain: %d x %d x %d world opened in %d ms, %d edited chunks",
			world.get_settings().world_size, world.get_settings().world_height, world.get_settings().world_size, opened_ms,
			world.get_edited_chunk_count()));
	opened = true;
	last_save = std::chrono::steady_clock::now();
	return ok;
}

bool SculptTerrain::save_world_as(const String &p_path) {
	if (!opened || !save_path.is_empty()) {
		return false;
	}
	if (!world.adopt_dir(p_path)) {
		report_world_error(world.get_last_error());
		return false;
	}
	save_path = p_path;
	return save_world();
}

bool SculptTerrain::save_world() {
	finish_gpu_edits();
	if (!opened || save_path.is_empty()) {
		return true;
	}
	const bool ok = world.save();
	if (!ok) {
		report_world_error("saving failed");
	}
	last_save = std::chrono::steady_clock::now();
	return ok;
}

void SculptTerrain::_notification(int p_what) {
	switch (p_what) {
		case NOTIFICATION_ENTER_TREE:
			singleton = this;
			break;
		case NOTIFICATION_READY:
			set_physics_process(!Engine::get_singleton()->is_editor_hint());
			break;
		case NOTIFICATION_PHYSICS_PROCESS:
			if (opened && physics_enabled) {
				DensityBody3D::step_all(this, get_physics_process_delta_time(), Vector3(0, -(float)gravity, 0));
			}
			break;
		case NOTIFICATION_EXIT_TREE:
			if (singleton == this) {
				singleton = nullptr;
			}
			save_world(); // (takes in the brush dabs still on the GPU)
			for (GpuBatch &batch : gpu_batches) {
				clip_gpu.free_results(batch.buffer);
			}
			gpu_batches.clear();
			break;
	}
}

// --- Clipmap -------------------------------------------------------------------

void SculptTerrain::update_view(const Vector3 &p_camera_position, bool p_wait) {
	if (!opened) {
		return;
	}
	view_point = p_camera_position;
	has_view_point = true;
	// This frame's brush dabs (applied before this call) into the slowest.
	for (int i = 0; i < BRUSH_PART_COUNT; i++) {
		brush_max_ms[i] = std::max(brush_max_ms[i], brush_frame_ms[i]);
		brush_frame_ms[i] = 0.0;
	}
	brush_max_dabs = std::max(brush_max_dabs, brush_frame_dabs);
	brush_frame_dabs = 0;
	auto t = std::chrono::steady_clock::now();
	auto lap = [&](ViewPart p_part) {
		const auto now = std::chrono::steady_clock::now();
		view_times[p_part] = std::max(view_times[p_part], std::chrono::duration<double, std::milli>(now - t).count());
		t = now;
	};
	// Brush dabs the GPU has done, into the world.
	take_gpu_results(p_wait);
	// Level 0 is built at once the first time, so there is something to see.
	const int moved = clipmap.follow(world, p_camera_position, worker_count(), true, p_wait);
	lap(VIEW_FOLLOW);
	// Upload changed blocks, nearest level first, for about UPLOAD_BUDGET_MS
	// a frame, so a move's blocks go up a few each frame instead of a big
	// lump on one; a level that moved switches to its new origin once all of
	// its changed blocks are up.
	bool changed = moved != 0;
	const auto deadline = p_wait ? std::chrono::steady_clock::time_point::max()
								 : std::chrono::steady_clock::now() + std::chrono::microseconds((int64_t)(UPLOAD_BUDGET_MS * 1000.0));
	bool uploaded = false;
	generated_this_frame = 0;
	std::fill(std::begin(upload_ms), std::end(upload_ms), 0.0);
	// Blocks an edit changed first (every level), then moves'.
	// Generated on the GPU (its budget shared out), moves coarsest first:
	// a coarse level left behind leaves the view's far edge empty, a fine
	// one only shows the next coarser for a moment, and they take fewer
	// blocks. Sent from here, finest first (the CPU's time is the limit,
	// and coarse levels' slabs are generated on workers meanwhile).
	for (int l = 0; l < clipmap.get_level_count(); l++) {
		changed |= upload_level(l, deadline, uploaded, 2);
	}
	const int count = clipmap.get_level_count();
	for (int k = 0; k < count; k++) {
		changed |= upload_level(clipmap.is_gpu_generation() ? count - 1 - k : k, deadline, uploaded, 1);
	}
	// Coarse levels' distance fixes whose blocks are up (all of them if
	// p_wait), then the GPU's work for the frame (ClipGpu::flush()).
	int64_t fix_budget = p_wait ? INT64_MAX : FIX_BUDGET_TEXELS;
	const int nb = clipmap.get_brick_count();
	for (int l = 0; l < clipmap.get_level_count(); l++) {
		const Clipmap::Level &level = clipmap.level(l);
		if (l > 0) {
			const int saturated = std::abs((int)VoxelWorld::encode_texel(DENSITY_CLAMP, l));
			const Vector3i last = level.origin + Vector3i(clip_size - 1, clip_size - 1, clip_size - 1);
			const Vector3i margin(Clipmap::FIX_MARGIN, Clipmap::FIX_MARGIN, Clipmap::FIX_MARGIN);
			for (const auto &[lo, hi] : clipmap.take_ready_fixes(l, fix_budget, p_wait)) {
				clip_gpu.queue_fix(l, lo, hi, (lo - margin).max(level.origin), (hi + margin).min(last), saturated);
			}
		}
		Vector3i first;
		for (int a = 0; a < 3; a++) {
			first[a] = Clipmap::wrap_storage(floor_div(level.origin[a], Clipmap::BRICK), nb);
		}
		clip_gpu.set_first_brick(l, first);
	}
	flush_gpu();
	{
		const auto before = std::chrono::steady_clock::now();
		if (changed) {
			bind_material();
		}
		upload_ms[UPLOAD_BIND] = std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - before).count();
	}
	for (int i = 0; i < UPLOAD_PART_COUNT; i++) {
		upload_ms_max[i] = std::max(upload_ms_max[i], upload_ms[i]);
	}
	for (const Ref<ShaderMaterial> &m : clip_materials()) {
		m->set_shader_parameter("view_position", p_camera_position);
	}
	lap(VIEW_UPLOAD);
	{
		// Water: a step of its simulation, what changed up to the GPU.
		const auto now = std::chrono::steady_clock::now();
		const double delta = std::chrono::duration<double>(now - water_clock).count();
		water_clock = now;
		water.update(delta);
		water.upload();
		water.bind(material, p_camera_position, false);
	}
	lap(VIEW_WATER);
	// Keep the area around the camera in memory (a few milliseconds' worth
	// of loading a frame), and now and then let go of what's far away.
	world.load_near(p_camera_position, (float)simulation_radius, LOAD_BUDGET_MS);
	lap(VIEW_LOAD);
	if (++frames_since_unload >= 60) {
		frames_since_unload = 0;
		world.unload_far(p_camera_position, (float)simulation_radius + 64.0f);
	}
	lap(VIEW_UNLOAD);
	bind_bodies(p_camera_position);
	bind_glow_lights(p_camera_position);
	lap(VIEW_BODIES);
	update_selection_mask();
	lap(VIEW_SELECTION);
	// Autosave.
	if (autosave_interval > 0.0 && opened && !save_path.is_empty() && std::chrono::duration<double>(std::chrono::steady_clock::now() - last_save).count() >= autosave_interval) {
		// In the background (an explicit save_world() waits for it).
		if (!world.save(false)) {
			report_world_error("saving failed");
		}
		last_save = std::chrono::steady_clock::now();
	}
	lap(VIEW_SAVE);
}

bool SculptTerrain::upload_level(int p_level, std::chrono::steady_clock::time_point p_deadline, bool &r_uploaded, uint8_t p_min_priority) {
	Clipmap::Level &level = clipmap.level(p_level);
	if (!level.valid) {
		return false;
	}
	const int n = clipmap.get_size();
	bool changed = false;
	auto t = std::chrono::steady_clock::now();
	auto lap = [&](double &r_ms) {
		const auto now = std::chrono::steady_clock::now();
		r_ms += std::chrono::duration<double, std::milli>(now - t).count();
		t = now;
	};
	const size_t block_count = (size_t)clipmap.get_blocks() * clipmap.get_blocks() * clipmap.get_blocks();
	if (level.block_dirty.size() != block_count) {
		level.block_dirty.assign(block_count, 1);
	}
	// Changed blocks go up a batch at a time: packed side by side on worker
	// threads, then queued for the compute shader that writes them in
	// (ClipGpu::flush(), once a frame), until the frame's time is used up
	// (always at least one batch a frame, so a move gets done). Level 0's
	// first contents go up at once so there is something to see.
	const bool unlimited = p_level == 0 && !level.published;
	std::vector<int> todo;
	for (int i = 0; i < (int)level.block_dirty.size(); i++) {
		if (level.block_dirty[i] >= p_min_priority) {
			todo.push_back(i);
		}
	}
	// Level 0's blocks the world sends over a brush dab's work that it
	// hasn't taken in yet would undo it: take it in first.
	if (p_level == 0 && !todo.empty() && (!gpu_batches.empty() || !gpu_queued.empty())) {
		std::vector<uint8_t> marked(level.block_dirty.size(), 0);
		for (int i : todo) {
			marked[i] = 1;
		}
		if (gpu_dabs_touch(marked)) {
			finish_gpu_edits();
		}
	}
	size_t next = 0;
	while (next < todo.size()) {
		if (!unlimited && r_uploaded && (std::chrono::steady_clock::now() >= p_deadline || generated_this_frame >= GENERATE_BUDGET)) {
			break;
		}
		const int count = (int)std::min<size_t>(UPLOAD_BATCH, todo.size() - next);
		lap(upload_ms[UPLOAD_OTHER]);
		generated_this_frame += queue_level_blocks(p_level, std::vector<int>(todo.begin() + next, todo.begin() + next + count));
		lap(upload_ms[UPLOAD_PACK]);
		next += count;
		r_uploaded = true;
	}
	const bool all_up = std::none_of(level.block_dirty.begin(), level.block_dirty.end(), [](uint8_t d) { return d != 0; });
	if (all_up && (!level.published || level.published_origin != level.origin)) {
		level.published_origin = level.origin;
		level.published = true;
		changed = true;
	}
	return changed;
}

int SculptTerrain::queue_level_blocks(int p_level, const std::vector<int> &p_all) {
	// Packed side by side on worker threads, for the compute shader that
	// writes them in (ClipGpu::flush()); blocks known to be all the
	// generator's aren't even looked at.
	const Clipmap::Level &level = clipmap.level(p_level);
	std::vector<int> p_indices;
	std::vector<Vector3i> generated;
	{
		const int nb = clipmap.get_blocks();
		for (int index : p_all) {
			if (index < (int)level.block_generated.size() && level.block_generated[index]) {
				generated.emplace_back(index % nb, (index / nb) % nb, index / (nb * nb));
			} else {
				p_indices.push_back(index);
			}
		}
	}
	constexpr int B = Clipmap::BLOCK;
	constexpr int TB = Clipmap::TEXEL_BYTES;
	const int n = clipmap.get_size();
	const int blocks = clipmap.get_blocks();
	const int count = (int)p_indices.size();
	std::vector<Vector3i> batch_blocks(count);
	std::vector<uint32_t> batch_texels((size_t)count * ClipGpu::BLOCK_TEXELS);
	const uint8_t *texels = level.texels.data();
	WorkerPool::get().run(count, [&](int i) {
		const int index = p_indices[i];
		const Vector3i block(index % blocks, (index / blocks) % blocks, index / (blocks * blocks));
		batch_blocks[i] = block;
		uint32_t *out = batch_texels.data() + (size_t)i * ClipGpu::BLOCK_TEXELS;
		for (int z = 0; z < B; z++) {
			for (int y = 0; y < B; y++, out += B) {
				// (A texel's 4 bytes are the packed uint, little-endian.)
				std::memcpy(out, texels + (((size_t)(block.z * B + z) * n + block.y * B + y) * n + block.x * B) * TB, B * TB);
			}
		}
	});
	// Blocks all of whose texels are the generator's go up as just that;
	// the rest whole, the generator's texels marked.
	std::vector<uint8_t> generate(count, 0); // 1 some, 2 all
	WorkerPool::get().run(count, [&](int i) {
		const uint32_t *in = batch_texels.data() + (size_t)i * ClipGpu::BLOCK_TEXELS;
		int marked = 0;
		for (int t = 0; t < ClipGpu::BLOCK_TEXELS; t++) {
			marked += (in[t] >> 24) == Clipmap::GENERATE;
		}
		generate[i] = marked == 0 ? 0 : (marked == ClipGpu::BLOCK_TEXELS ? 2 : 1);
	});
	std::vector<Vector3i> sent;
	std::vector<uint32_t> sent_texels;
	std::vector<uint8_t> sent_generate;
	for (int i = 0; i < count; i++) {
		if (generate[i] == 2) {
			generated.push_back(batch_blocks[i]);
			continue;
		}
		sent.push_back(batch_blocks[i]);
		sent_generate.push_back(generate[i]);
		const uint32_t *in = batch_texels.data() + (size_t)i * ClipGpu::BLOCK_TEXELS;
		sent_texels.insert(sent_texels.end(), in, in + ClipGpu::BLOCK_TEXELS);
	}
	clip_gpu.queue_blocks(p_level, sent, sent_texels, sent_generate, level.origin);
	clip_gpu.queue_generated(p_level, generated, level.origin);
	upload_bytes += (int64_t)sent.size() * ClipGpu::BLOCK_TEXELS * 4;
	layers_uploaded += (int64_t)sent.size();
	for (int index : p_all) {
		clipmap.level(p_level).block_dirty[index] = 0;
	}
	int generating = (int)generated.size();
	for (uint8_t g : sent_generate) {
		generating += g != 0;
	}
	return generating;
}

void SculptTerrain::bind_material() {
	// What each level's GPU copy holds right: its box, or while a move is
	// uploading (published_origin, the old box, still drawn; origin the new
	// one) only where the two overlap. Layers go up whole, so some of the old
	// box's storage slots already hold the new box's texels from the far side
	// (storage wraps); they lie beyond the level's reach only while the camera
	// carries on the way it was going. Coming back (landing from a jump,
	// walking to and fro) brought them in reach: terrain from the far side
	// flashed up in front of the camera.
	PackedVector3Array origins;
	PackedVector3Array extents;
	const int n = clipmap.get_size();
	for (int l = 0; l < MAX_CLIP_LEVELS; l++) {
		const bool used = l < clipmap.get_level_count() && clipmap.level(l).published;
		if (!used) {
			origins.push_back(Vector3());
			extents.push_back(Vector3());
			continue;
		}
		const Clipmap::Level &level = clipmap.level(l);
		Vector3i lo = level.published_origin, hi = level.published_origin + Vector3i(n, n, n);
		if (level.origin != level.published_origin) {
			lo = lo.max(level.origin);
			hi = hi.min(level.origin + Vector3i(n, n, n));
		}
		origins.push_back(Vector3(lo * level.scale));
		extents.push_back(Vector3((hi - lo).maxi(0)));
	}
	int count = 0;
	while (count < clipmap.get_level_count() && clipmap.level(count).published && clip_gpu.is_ready()) {
		count++;
	}
	for (const Ref<ShaderMaterial> &m : clip_materials()) {
		for (int l = 0; l < MAX_CLIP_LEVELS; l++) {
			// (Every sampler bound: an unused level's to level 0's.)
			m->set_shader_parameter(vformat("clip_level%d", l), clip_gpu.get_texture(l < clipmap.get_level_count() ? l : 0));
		}
		m->set_shader_parameter("clip_bricks", clip_gpu.get_bricks());
		m->set_shader_parameter("clip_brick_count", (float)clipmap.get_brick_count());
		m->set_shader_parameter("clip_count", count);
		m->set_shader_parameter("clip_origin", origins);
		m->set_shader_parameter("clip_extent", extents);
		m->set_shader_parameter("clip_size", (float)clipmap.get_size());
		m->set_shader_parameter("clip_reach", (float)clipmap.reach());
		m->set_shader_parameter("view_distance_limit", (float)view_distance);
	}
	if (material.is_valid()) {
		// Terrain worlds have a sea (islands don't).
		material->set_shader_parameter("has_sea", world.has_generated_water());
		material->set_shader_parameter("sea_level", world.get_settings().sea_level);
		water.bind(material, view_point, true);
	}
}

int SculptTerrain::pour_water(const Vector3 &p_center, double p_radius, double p_amount) {
	ERR_FAIL_COND_V_MSG(!opened, 0, "SculptTerrain: call open_world() first.");
	return water.pour(p_center, (float)p_radius, (float)p_amount);
}

int SculptTerrain::drain_water(const Vector3 &p_center, double p_radius, double p_amount) {
	ERR_FAIL_COND_V_MSG(!opened, 0, "SculptTerrain: call open_world() first.");
	return water.drain(p_center, (float)p_radius, (float)p_amount);
}

double SculptTerrain::get_water_level(const Vector3 &p_position) {
	return opened ? water.water_level_at(p_position) : -INFINITY;
}

Dictionary SculptTerrain::get_water_stats() {
	return water.get_stats();
}

Dictionary SculptTerrain::take_view_times() {
	static const char *const names[VIEW_PART_COUNT] = { "follow", "upload", "water", "load", "unload", "bodies", "selection", "save" };
	Dictionary times;
	for (int i = 0; i < VIEW_PART_COUNT; i++) {
		times[names[i]] = view_times[i];
		view_times[i] = 0.0;
	}
	for (const auto &[name, ms] : clipmap.take_finish_times()) {
		times[String("finish.") + name.c_str()] = ms;
	}
	static const char *const upload_names[UPLOAD_PART_COUNT] = { "upload.pack", "upload.gpu", "upload.bind", "upload.other" };
	for (int i = 0; i < UPLOAD_PART_COUNT; i++) {
		times[upload_names[i]] = upload_ms_max[i];
		upload_ms_max[i] = 0.0;
	}
	static const char *const brush_names[BRUSH_PART_COUNT] = { "brush.read", "brush.brush", "brush.mask", "brush.redistance", "brush.write", "brush.refresh", "brush.mark" };
	for (int i = 0; i < BRUSH_PART_COUNT; i++) {
		times[brush_names[i]] = brush_max_ms[i];
		brush_max_ms[i] = 0.0;
	}
	times["brush.dabs"] = (double)brush_max_dabs;
	brush_max_dabs = 0;
	times["bodies.upload"] = grid_upload_ms;
	grid_upload_ms = 0.0;
	times["layers"] = layers_uploaded;
	layers_uploaded = 0;
	return times;
}

int64_t SculptTerrain::take_upload_bytes() {
	const int64_t bytes = upload_bytes;
	upload_bytes = 0;
	return bytes;
}

Vector3i SculptTerrain::get_clip_origin(int p_level) const {
	ERR_FAIL_INDEX_V(p_level, clipmap.get_level_count(), Vector3i());
	return clipmap.level(p_level).world_origin();
}

double SculptTerrain::get_lod_density(const Vector3i &p_point, int p_level) {
	world.prepare(p_point, p_point, p_level);
	MaterialId material;
	return world.lod_texel(p_point.x, p_point.y, p_point.z, p_level, material) * DENSITY_STEP * (1 << p_level);
}


// --- Physics -------------------------------------------------------------------

SculptTerrain *SculptTerrain::singleton = nullptr;

void SculptTerrain::shift_origin(const Vector3i &p_offset) {
	finish_gpu_edits();
	const int size = world.world_size();
	ERR_FAIL_COND_MSG(!opened, "SculptTerrain: call open_world() first.");
	ERR_FAIL_COND_MSG(p_offset.y != 0 || p_offset.x % size != 0 || p_offset.z % size != 0,
			"SculptTerrain.shift_origin(): the offset must be whole world sizes in x and z.");
	clipmap.shift(world, p_offset);
	DensityBody3D::shift_all(Vector3(p_offset));
	shift_selection(p_offset);
	bind_material();
}

Dictionary SculptTerrain::get_world_settings() const {
	const IslandSettings &s = island_settings;
	Dictionary d;
	d["world_type"] = s.world_type;
	d["seed"] = s.seed;
	d["world_size"] = s.world_size;
	d["world_height"] = s.world_height;
	d["cell_size"] = s.cell_size;
	d["island_chance"] = s.island_chance;
	d["min_radius"] = s.min_radius;
	d["max_radius"] = s.max_radius;
	d["detail"] = s.detail;
	d["detail_frequency"] = s.detail_frequency;
	d["octaves"] = s.octaves;
	d["terrain_height"] = s.terrain_height;
	d["terrain_scale"] = s.terrain_scale;
	d["caves"] = s.caves;
	d["sea_level"] = s.sea_level;
	d["terrain_version"] = s.terrain_version;
	d.merge(VoxelWorld::tuning_dict(s));
	return d;
}

void SculptTerrain::set_world_settings(const Dictionary &p_settings) {
	VoxelWorld::settings_from_dict(p_settings, island_settings);
}

TypedArray<Vector3i> SculptTerrain::get_edited_chunks() const {
	std::vector<Vector3i> list;
	world.edited_chunk_list(list);
	TypedArray<Vector3i> out;
	out.resize((int64_t)list.size());
	for (size_t i = 0; i < list.size(); i++) {
		out[(int64_t)i] = list[i];
	}
	return out;
}

PackedByteArray SculptTerrain::get_chunk_data(const Vector3i &p_chunk) const {
	const_cast<SculptTerrain *>(this)->finish_gpu_edits();
	std::vector<int8_t> density;
	std::vector<MaterialId> materials;
	if (!world.read_chunk(p_chunk, density, materials)) {
		return PackedByteArray();
	}
	PackedByteArray raw;
	raw.resize((int64_t)VoxelWorld::CHUNK_POINTS * 3);
	uint8_t *w = raw.ptrw();
	std::memcpy(w, density.data(), VoxelWorld::CHUNK_POINTS);
	for (int i = 0; i < VoxelWorld::CHUNK_POINTS; i++) {
		w[VoxelWorld::CHUNK_POINTS + i * 2] = (uint8_t)(materials[i] & 0xff);
		w[VoxelWorld::CHUNK_POINTS + i * 2 + 1] = (uint8_t)(materials[i] >> 8);
	}
	return raw.compress(FileAccess::COMPRESSION_ZSTD);
}

bool SculptTerrain::set_chunk_data(const Vector3i &p_chunk, const PackedByteArray &p_data) {
	finish_gpu_edits();
	const int CH = VoxelWorld::CHUNK;
	const int64_t expected = (int64_t)VoxelWorld::CHUNK_POINTS * 3;
	const PackedByteArray raw = p_data.decompress(expected, FileAccess::COMPRESSION_ZSTD);
	ERR_FAIL_COND_V_MSG(raw.size() != expected, false, "SculptTerrain.set_chunk_data(): not a chunk's data.");
	world.set_changes_suppressed(true);
	const VoxelWorld::ChunkData chunk = world.edit_chunk(p_chunk);
	world.set_changes_suppressed(false);
	if (chunk.density == nullptr) {
		return false;
	}
	const uint8_t *r = raw.ptr();
	std::memcpy(chunk.density, r, VoxelWorld::CHUNK_POINTS);
	for (int i = 0; i < VoxelWorld::CHUNK_POINTS; i++) {
		chunk.material[i] = (MaterialId)(r[VoxelWorld::CHUNK_POINTS + i * 2] | (r[VoxelWorld::CHUNK_POINTS + i * 2 + 1] << 8));
	}
	world.update_mips(p_chunk);
	const Vector3i lo = p_chunk * CH, hi = lo + Vector3i(CH - 1, CH - 1, CH - 1);
	clipmap.refresh(world, lo, hi);
	mark_edited(lo, hi);
	return true;
}

// A change: 4 bytes (little endian) of its size uncompressed, then zstd of:
// kind 0 (some points: a uint32 count, then per point a uint16 index, int8
// density and uint16 material) or kind 1 (the whole chunk: every density,
// then every material).
namespace {
void put_u16(uint8_t *p, uint16_t v) {
	p[0] = (uint8_t)(v & 0xff);
	p[1] = (uint8_t)(v >> 8);
}
uint16_t get_u16(const uint8_t *p) {
	return (uint16_t)(p[0] | (p[1] << 8));
}
} // namespace

Array SculptTerrain::take_changes() {
	std::vector<VoxelWorld::ChangedChunk> changed;
	world.take_changes(changed);
	Array out;
	std::vector<int8_t> density;
	std::vector<MaterialId> materials;
	std::vector<uint16_t> points;
	const int N = VoxelWorld::CHUNK_POINTS;
	for (const VoxelWorld::ChangedChunk &before : changed) {
		if (!world.read_chunk(before.chunk, density, materials)) {
			continue;
		}
		points.clear();
		for (int i = 0; i < N; i++) {
			if (density[i] != before.density[i] || materials[i] != before.materials[i]) {
				points.push_back((uint16_t)i);
			}
		}
		if (points.empty()) {
			continue;
		}
		PackedByteArray raw;
		if (points.size() * 5 + 5 < (size_t)N * 3 + 1) {
			raw.resize((int64_t)(5 + points.size() * 5));
			uint8_t *w = raw.ptrw();
			w[0] = 0;
			const uint32_t count = (uint32_t)points.size();
			std::memcpy(w + 1, &count, 4);
			uint8_t *p = w + 5;
			for (uint16_t i : points) {
				put_u16(p, i);
				p[2] = (uint8_t)density[i];
				put_u16(p + 3, materials[i]);
				p += 5;
			}
		} else {
			raw.resize((int64_t)N * 3 + 1);
			uint8_t *w = raw.ptrw();
			w[0] = 1;
			std::memcpy(w + 1, density.data(), N);
			for (int i = 0; i < N; i++) {
				put_u16(w + 1 + N + i * 2, materials[i]);
			}
		}
		const PackedByteArray packed = raw.compress(FileAccess::COMPRESSION_ZSTD);
		PackedByteArray change;
		change.resize(4 + packed.size());
		const uint32_t size = (uint32_t)raw.size();
		std::memcpy(change.ptrw(), &size, 4);
		std::memcpy(change.ptrw() + 4, packed.ptr(), packed.size());
		out.push_back(before.chunk);
		out.push_back(change);
	}
	return out;
}

bool SculptTerrain::apply_change(const Vector3i &p_chunk, const PackedByteArray &p_change, bool p_remote) {
	finish_gpu_edits();
	const int CH = VoxelWorld::CHUNK;
	const int N = VoxelWorld::CHUNK_POINTS;
	ERR_FAIL_COND_V(p_change.size() < 4, false);
	uint32_t size = 0;
	std::memcpy(&size, p_change.ptr(), 4);
	ERR_FAIL_COND_V(size < 1 || size > (uint32_t)N * 3 + 1, false);
	const PackedByteArray raw = p_change.slice(4).decompress(size, FileAccess::COMPRESSION_ZSTD);
	ERR_FAIL_COND_V_MSG(raw.size() != (int64_t)size, false, "SculptTerrain.apply_change(): damaged change.");
	const uint8_t *r = raw.ptr();
	world.set_changes_suppressed(true);
	const VoxelWorld::ChunkData chunk = world.edit_chunk(p_chunk);
	world.set_changes_suppressed(false);
	if (chunk.density == nullptr) {
		return false;
	}
	// A stroke in progress here: someone else's change counts as there
	// before it (so undoing the stroke leaves it).
	UndoChunk *recorded = nullptr;
	if (p_remote) {
		auto found = recording.index.find(world.wrap_chunk(p_chunk));
		if (found != recording.index.end()) {
			recorded = &recording.chunks[found->second];
		}
	}
	if (r[0] == 0) {
		uint32_t count = 0;
		std::memcpy(&count, r + 1, 4);
		ERR_FAIL_COND_V((int64_t)count * 5 + 5 != raw.size(), false);
		const uint8_t *p = r + 5;
		for (uint32_t k = 0; k < count; k++, p += 5) {
			const uint16_t i = get_u16(p);
			if (i < N) {
				chunk.density[i] = (int8_t)p[2];
				chunk.material[i] = get_u16(p + 3);
				if (recorded != nullptr) {
					recorded->density[i] = chunk.density[i];
					recorded->materials[i] = chunk.material[i];
				}
			}
		}
	} else {
		ERR_FAIL_COND_V(raw.size() != (int64_t)N * 3 + 1, false);
		std::memcpy(chunk.density, r + 1, N);
		for (int i = 0; i < N; i++) {
			chunk.material[i] = get_u16(r + 1 + N + i * 2);
		}
		if (recorded != nullptr) {
			std::memcpy(recorded->density.data(), chunk.density, N);
			std::memcpy(recorded->materials.data(), chunk.material, N * sizeof(MaterialId));
		}
	}
	world.update_mips(p_chunk);
	const Vector3i lo = p_chunk * CH, hi = lo + Vector3i(CH - 1, CH - 1, CH - 1);
	clipmap.refresh(world, lo, hi);
	mark_edited(lo, hi);
	return true;
}

void SculptTerrain::mark_edited(const Vector3i &p_min, const Vector3i &p_max) {
	water.after_edit(p_min, p_max);
	cache_generation++;
	edit_serial++;
	DensityBody3D::wake_near(Vector3(p_min), Vector3(p_max + Vector3i(1, 1, 1)), world.world_size());
}

bool SculptTerrain::grow_atlas() {
	const int layers = atlas_layers == 0 ? MIN_ATLAS_LAYERS : atlas_layers * 2;
	if (layers > MAX_ATLAS_LAYERS) {
		return false;
	}
	PackedByteArray air;
	air.resize((int64_t)ATLAS_SIDE * ATLAS_SIDE * 4);
	for (int64_t i = 0; i < air.size(); i += 4) {
		air.set(i, (uint8_t)(128 - DENSITY_LIMIT));
		air.set(i + 1, (uint8_t)MAT_STONE);
		air.set(i + 2, 0);
		air.set(i + 3, 255);
	}
	const Ref<Image> blank = Image::create_from_data(ATLAS_SIDE, ATLAS_SIDE, false, Image::FORMAT_RGBA8, air);
	TypedArray<Image> images;
	images.resize(layers);
	for (int z = 0; z < layers; z++) {
		images[z] = blank;
	}
	body_atlas.instantiate();
	body_atlas->create_from_images(images);
	atlas_layers = layers;
	// (Nothing kept: every grid goes up again when it's shown.)
	grid_slots.clear();
	set_body_parameter("body_atlas", body_atlas);
	return true;
}

int SculptTerrain::free_run(int p_layers) const {
	// First fit among the slots, in layer order.
	std::vector<std::pair<int, int>> taken; // (base, count)
	for (const GridSlot &s : grid_slots) {
		taken.push_back({ s.base, s.count });
	}
	std::sort(taken.begin(), taken.end());
	int at = 0;
	for (const auto &t : taken) {
		if (t.first - at >= p_layers) {
			return at;
		}
		at = std::max(at, t.first + t.second);
	}
	return atlas_layers - at >= p_layers ? at : -1;
}

int SculptTerrain::grid_slot(const Ref<DensityShape> &p_shape) {
	// Shared by every body drawing this grid (frogs share theirs).
	const uint64_t id = p_shape->get_instance_id();
	const int slices = std::clamp(p_shape->get_size().z, 1, GRID_SLOT);
	const int layers = atlas_layers_for(slices);
	int found = -1;
	for (int i = 0; i < (int)grid_slots.size(); i++) {
		if (grid_slots[i].shape == id) {
			found = i;
			break;
		}
	}
	if (found >= 0 && grid_slots[found].count != layers) {
		grid_slots.erase(grid_slots.begin() + found); // grown: somewhere new
		found = -1;
	}
	bool upload = found < 0 || grid_slots[found].version != p_shape->get_version();
	// A newer look of one it has (it's being sculpted): within this frame's
	// upload budget; past it, it shows the old one a frame longer.
	const uint64_t now_ms = (uint64_t)(std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now().time_since_epoch()).count());
	if (upload && found >= 0 && upload_budget < slices) {
		upload = false;
	}
	if (found < 0) {
		// A free run of layers, else in the atlas grown, else making room by
		// dropping what was used longest ago (not this frame).
		int base = 0;
		while (true) {
			base = free_run(layers);
			if (base >= 0) {
				break;
			}
			if (grow_atlas()) {
				continue; // (the atlas is new and empty)
			}
			int oldest = -1;
			for (int i = 0; i < (int)grid_slots.size(); i++) {
				if (grid_slots[i].used <= frame_clock && (oldest < 0 || grid_slots[i].used < grid_slots[oldest].used)) {
					oldest = i;
				}
			}
			if (oldest < 0) {
				return -1; // all in use this frame
			}
			grid_slots.erase(grid_slots.begin() + oldest);
		}
		GridSlot s;
		s.base = base;
		s.count = layers;
		s.shape = id;
		grid_slots.push_back(s);
		found = (int)grid_slots.size() - 1;
	}
	GridSlot &s = grid_slots[found];
	if (upload) {
		const size_t cell_bytes = (size_t)GRID_SLOT * GRID_SLOT * 4; // RGBA8 (see fill_slices())
		const size_t layer_bytes = (size_t)ATLAS_SIDE * ATLAS_SIDE * 4;
		slice_bytes.resize(cell_bytes * slices);
		p_shape->fill_slices(slices, slice_bytes.data());
		const auto upload_start = std::chrono::steady_clock::now();
		// Each of its layers: four slices, one a cell (a slice past the last: air).
		PackedByteArray bytes;
		bytes.resize((int64_t)layer_bytes);
		Ref<Image> image;
		for (int l = 0; l < layers; l++) {
			uint8_t *layer = bytes.ptrw();
			for (int c = 0; c < ATLAS_CELLS; c++) {
				const int z = l * ATLAS_CELLS + c;
				const int cell_x = (c & 1) * GRID_SLOT, cell_y = (c >> 1) * GRID_SLOT;
				for (int y = 0; y < GRID_SLOT; y++) {
					uint8_t *row = layer + ((size_t)(cell_y + y) * ATLAS_SIDE + cell_x) * 4;
					if (z < slices) {
						memcpy(row, slice_bytes.data() + cell_bytes * z + (size_t)y * GRID_SLOT * 4, (size_t)GRID_SLOT * 4);
					} else {
						for (int x = 0; x < GRID_SLOT; x++) {
							row[x * 4] = (uint8_t)(128 - DENSITY_LIMIT);
							row[x * 4 + 1] = (uint8_t)MAT_STONE;
							row[x * 4 + 2] = 0;
							row[x * 4 + 3] = 255;
						}
					}
				}
			}
			if (image.is_null()) {
				image = Image::create_from_data(ATLAS_SIDE, ATLAS_SIDE, false, Image::FORMAT_RGBA8, bytes);
			} else {
				image->set_data(ATLAS_SIDE, ATLAS_SIDE, false, Image::FORMAT_RGBA8, bytes);
			}
			body_atlas->update_layer(image, s.base + l);
		}
		s.version = p_shape->get_version();
		s.uploaded_ms = now_ms;
		upload_budget -= slices;
		grid_frame_ms += std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - upload_start).count();
	}
	s.used = ++slot_clock;
	return s.slot();
}

void SculptTerrain::bind_bodies(const Vector3 &p_camera) {
	if (material.is_null()) {
		return;
	}
	// Drawn bodies, nearest the camera first: sphere clusters (drawn as
	// exact spheres) and grids (marched through the atlas).
	struct Drawn {
		float distance;
		DensityBody3D *body;
	};
	std::vector<Drawn> sphere_bodies, grid_bodies, mesh_bodies;
	for (DensityBody3D *b : DensityBody3D::all()) {
		if (b->is_inside_tree() && !b->is_drawn() && b->is_mesh_model() && b->is_visible_in_tree()) {
			// Drawn as meshes: only their shadows here.
			mesh_bodies.push_back({ std::max(b->get_global_center_of_mass().distance_to(p_camera) - (float)b->get_bound_radius(), 0.0f), b });
			continue;
		}
		if (!b->is_inside_tree() || !b->is_drawn() || !b->is_visible_in_tree()) {
			continue;
		}
		const float distance = std::max(b->get_global_center_of_mass().distance_to(p_camera) - (float)b->get_bound_radius(), 0.0f);
		if (b->get_shape().is_valid()) {
			grid_bodies.push_back({ distance, b });
		} else {
			sphere_bodies.push_back({ distance, b });
		}
	}
	auto nearest = [](const Drawn &a, const Drawn &b) { return a.distance < b.distance; };
	std::sort(sphere_bodies.begin(), sphere_bodies.end(), nearest);
	std::sort(grid_bodies.begin(), grid_bodies.end(), nearest);
	std::sort(mesh_bodies.begin(), mesh_bodies.end(), nearest);

	// Spheres. The uniforms' full length, so a shrinking list leaves nothing stale.
	PackedVector4Array spheres, colors;
	spheres.resize(MAX_BODY_SPHERES);
	colors.resize(MAX_BODY_SPHERES);
	int sphere_count = 0;
	for (const Drawn &d : sphere_bodies) {
		const Transform3D t = d.body->get_global_transform();
		const float s = t.basis.get_column(0).length();
		const Color c = d.body->get_color();
		const PackedVector4Array list = d.body->get_spheres();
		for (int64_t i = 0; i < list.size() && sphere_count < MAX_BODY_SPHERES; i++) {
			const Vector3 centre = t.xform(Vector3(list[i].x, list[i].y, list[i].z));
			spheres.set(sphere_count, Vector4(centre.x, centre.y, centre.z, list[i].w * s));
			colors.set(sphere_count, Vector4(c.r, c.g, c.b, (float)d.body->get_material()));
			sphere_count++;
		}
	}
	const int drawn_spheres = sphere_count;
	for (const Drawn &d : mesh_bodies) {
		if (sphere_count >= MAX_BODY_SPHERES) {
			break;
		}
		spheres.set(sphere_count, d.body->get_shadow_sphere());
		colors.set(sphere_count, Vector4(1, 1, 1, -1));
		sphere_count++;
	}
	set_body_parameter("body_spheres", spheres);
	set_body_parameter("body_colors", colors);
	set_body_parameter("body_sphere_count", drawn_spheres);
	set_body_parameter("shadow_sphere_count", sphere_count);

	// Grids: each body's parts, each part's grid in a slot of the atlas
	// (uploaded when new or sculpted), where its joint has it now. Bodies
	// far off (or past what the uniforms hold) as their parts merged at rest.
	if (body_atlas.is_null()) {
		grid_slots.clear();
		grow_atlas();
	}
	PackedVector4Array rows0, rows1, rows2, part_info, part_sphere, body_bound, body_info;
	for (PackedVector4Array *a : { &rows0, &rows1, &rows2, &part_info, &part_sphere }) {
		a->resize(MAX_GRID_PARTS);
	}
	body_bound.resize(MAX_GRID_BODIES);
	body_info.resize(MAX_GRID_BODIES);
	frame_clock = slot_clock;
	upload_budget = UPLOAD_LAYERS;
	grid_frame_ms = 0.0;
	int part_count = 0, body_count = 0;
	// One grid (its space -> the world by p_to_world): its rows, size and slot.
	auto add_part = [&](const Ref<DensityShape> &p_grid, const Transform3D &p_to_world, bool p_highlight) {
		const int slot = grid_slot(p_grid);
		if (slot < 0) {
			return false;
		}
		// World point -> grid point: (inverse(p) - origin) / voxel_size, for
		// any transform (a part may be scaled unevenly).
		const Transform3D inverse = p_to_world.affine_inverse();
		const float vs = (float)p_grid->get_voxel_size();
		const Vector3 o = p_grid->get_origin();
		PackedVector4Array *rows[3] = { &rows0, &rows1, &rows2 };
		for (int a = 0; a < 3; a++) {
			const Vector3 row = inverse.basis.rows[a] / vs;
			rows[a]->set(part_count, Vector4(row.x, row.y, row.z, (inverse.origin[a] - o[a]) / vs));
		}
		const Basis &b = p_to_world.basis;
		const float s_min = std::max(std::min({ b.get_column(0).length(), b.get_column(1).length(), b.get_column(2).length() }), 1e-6f);
		const Vector3i last = p_grid->get_size() - Vector3i(1, 1, 1);
		// (Its last point packed: x + 64 y + 4096 z.)
		const float packed = (float)(last.x + 64 * last.y + 4096 * last.z);
		// Densities times the smallest scale are safe world distances to step.
		part_info.set(part_count, Vector4(packed, (float)slot, vs * s_min, p_highlight ? 1.0f : 0.0f));
		// Round its solid (world): the shader skips it where it can't count.
		const Vector4 sphere = p_grid->solid_sphere();
		const float s_max = std::max({ b.get_column(0).length(), b.get_column(1).length(), b.get_column(2).length() });
		const Vector3 c = p_to_world.xform(Vector3(sphere.x, sphere.y, sphere.z));
		part_sphere.set(part_count, Vector4(c.x, c.y, c.z, sphere.w < 0.0f ? -1.0f : sphere.w * s_max));
		part_count++;
		return true;
	};
	for (const Drawn &d : grid_bodies) {
		if (body_count >= MAX_GRID_BODIES || part_count >= MAX_GRID_PARTS) {
			break;
		}
		DensityBody3D *body = d.body;
		const Ref<DensityShape> shape = body->get_shape();
		if (shape.is_null()) {
			continue;
		}
		const Transform3D t = body->get_global_transform();
		const std::vector<Ref<DensityShape>> &grids = body->posed_parts();
		const std::vector<Transform3D> &posed = body->posed_transforms();
		const int first = part_count;
		const int highlighted_part = body->get_highlighted_part();
		const bool whole = body->is_highlighted();
		int wanted = 0;
		for (const Ref<DensityShape> &g : grids) {
			wanted += g.is_valid() && !g->is_empty();
		}
		if (grids.size() > 1 && d.distance < PART_DISTANCE && part_count + wanted <= MAX_GRID_PARTS) {
			for (size_t k = 0; k < grids.size() && k < posed.size(); k++) {
				if (grids[k].is_valid() && (k == 0 || !grids[k]->is_empty())) {
					add_part(grids[k], t * posed[k], whole || (int)k == highlighted_part);
				}
			}
		} else {
			add_part(shape->merged(), t, whole || highlighted_part >= 0);
		}
		if (part_count == first) {
			continue;
		}
		const float s_max = std::max({ t.basis.get_column(0).length(), t.basis.get_column(1).length(), t.basis.get_column(2).length() });
		const float s_first = std::max(t.basis.get_column(0).length(), 1e-6f);
		const Vector3 c = body->get_global_center_of_mass();
		const float vs = (float)shape->get_voxel_size();
		body_bound.set(body_count, Vector4(c.x, c.y, c.z, (float)body->get_bound_radius() * s_max / s_first + vs * s_max * 2.0f));
		// How far the parts' smooth union reaches, world units.
		body_info.set(body_count, Vector4((float)first, (float)(part_count - first), (float)shape->get_blend_radius() * s_max, 0.0f));
		body_count++;
	}
	set_body_parameter("grid_rows0", rows0);
	set_body_parameter("grid_rows1", rows1);
	set_body_parameter("grid_rows2", rows2);
	set_body_parameter("grid_part", part_info);
	set_body_parameter("grid_part_sphere", part_sphere);
	set_body_parameter("grid_bound", body_bound);
	set_body_parameter("grid_body", body_info);
	set_body_parameter("grid_count", body_count);
	grid_upload_ms = std::max(grid_upload_ms, grid_frame_ms);
}

Dictionary SculptTerrain::get_stats() const {
	Dictionary stats;
	stats["edited_chunks"] = world.get_edited_chunk_count();
	stats["memory_mb"] = world.get_memory_bytes() >> 20;
	stats["full_chunks"] = world.get_full_chunk_count();
	stats["loaded_chunks"] = world.get_loaded_chunk_count();
	stats["repaired_chunks"] = world.get_repaired_chunk_count();
	stats["unsaved_chunks"] = world.get_dirty_chunk_count();
	stats["region_files"] = world.get_region_file_count();
	stats["last_error"] = world.get_last_error();
	stats["gpu_dabs"] = gpu_dab_count; // brush dabs done on the GPU
	stats["gpu_late_reads"] = gpu_late_reads; // brush batches whose async read never came: waited for
	stats["cpu_dabs"] = cpu_dab_count; // and here
	return stats;
}

// --- Sculpting -----------------------------------------------------------------

int8_t SculptTerrain::cached_point(int x, int y, int z, int p_level) {
	// Unedited ground is computed from noise wherever it's read, which is
	// slow for physics reading the same points over and over: keep the
	// latest ones in a table (one slot per hash; a newer point takes it
	// over), forgotten all at once by an edit (a new generation).
	if (point_cache.empty()) {
		point_cache.resize(POINT_CACHE_SIZE);
	}
	const uint32_t h = ((uint32_t)x * 73856093u) ^ ((uint32_t)y * 19349663u) ^ ((uint32_t)z * 83492791u) ^ ((uint32_t)p_level * 2654435761u);
	CachedPoint &e = point_cache[(h ^ (h >> 15)) & (POINT_CACHE_SIZE - 1)];
	if (e.generation != cache_generation || e.x != x || e.y != y || e.z != z || e.level != (uint8_t)p_level) {
		e.x = x;
		e.y = y;
		e.z = z;
		e.level = (uint8_t)p_level;
		e.generation = cache_generation;
		if (p_level == 0) {
			e.value = world.point(x, y, z);
		} else {
			MaterialId material;
			e.value = world.lod_texel(x, y, z, p_level, material);
		}
	}
	return e.value;
}

float SculptTerrain::cached_sample(const Vector3 &p) {
	const float fx = std::floor(p.x), fy = std::floor(p.y), fz = std::floor(p.z);
	const int x = (int)fx, y = (int)fy, z = (int)fz;
	const float tx = p.x - fx, ty = p.y - fy, tz = p.z - fz;
	float c[8];
	for (int k = 0; k < 8; k++) {
		c[k] = cached_point(x + (k & 1), y + ((k >> 1) & 1), z + ((k >> 2) & 1)) * DENSITY_STEP;
	}
	auto lerp = [](float a, float b, float t) { return a + (b - a) * t; };
	return lerp(lerp(lerp(c[0], c[1], tx), lerp(c[2], c[3], tx), ty), lerp(lerp(c[4], c[5], tx), lerp(c[6], c[7], tx), ty), tz);
}

double SculptTerrain::get_density(const Vector3 &p_pos) {
	return cached_sample(p_pos);
}

double SculptTerrain::clear_distance(const Vector3 &p_pos, int p_level) {
	if (!opened) {
		return 0.0;
	}
	// The lattice cell holding the position at this level. Each corner's
	// value is a distance in 1/16ths of the level's spacing (as the clipmap
	// stores it); the true distance is 1-Lipschitz, so p is at least a
	// corner's distance less how far p is from it. Stored densities can
	// overstate distances near a surface (by up to ~1.7x, as the raymarcher
	// allows for), hence the 0.6. A solid corner: can't tell.
	const int s = 1 << p_level;
	const int x0 = (int)std::floor(p_pos.x / s) * s, y0 = (int)std::floor(p_pos.y / s) * s, z0 = (int)std::floor(p_pos.z / s) * s;
	double best = 1e30;
	for (int k = 0; k < 8; k++) {
		const int cx = x0 + ((k & 1) ? s : 0), cy = y0 + ((k >> 1) & 1 ? s : 0), cz = z0 + ((k >> 2) & 1 ? s : 0);
		const int8_t v = cached_point(cx, cy, cz, p_level);
		if (v >= 0) {
			return 0.0;
		}
		const double distance = -v * DENSITY_STEP * s * 0.6 - (Vector3((float)cx, (float)cy, (float)cz) - p_pos).length();
		best = std::min(best, distance);
	}
	return std::max(best, 0.0);
}

double SculptTerrain::get_surface_density(const Vector3 &p_pos, double p_within) {
	const double d0 = cached_sample(p_pos);
	// Stored densities overstate the distance by up to ~1.7x (edited
	// chunks): past that, clear by more than p_within.
	if (std::abs(d0) * 0.6 > p_within) {
		return d0;
	}
	// Straight towards the surface (inside: out of it), stepping by the
	// density (no farther than the surface, about), then halving the last
	// step across it. Each such distance is to a point of the surface, so
	// never short of the nearest; the way the density slopes at p_pos only
	// roughly points at the nearest, so once more along the surface's own
	// normal where the first went through it, and the nearer of the two.
	const bool solid = d0 > 0.0;
	auto along = [&](const Vector3 &p_dir, Vector3 &r_at) {
		double t = 0.0, v = d0;
		for (int i = 0; i < 32; i++) {
			const double a = std::abs(v);
			if (a < 0.02) {
				break;
			}
			const double before = t;
			t += std::max(a * 0.9, 0.05);
			if (t > p_within + 1.0) {
				return -1.0; // (none within reach that way)
			}
			v = cached_sample(p_pos + p_dir * (float)t);
			if ((v > 0.0) != solid) {
				double lo = before, hi = t;
				for (int k = 0; k < 8; k++) {
					const double mid = 0.5 * (lo + hi);
					if ((cached_sample(p_pos + p_dir * (float)mid) > 0.0) == solid) {
						lo = mid;
					} else {
						hi = mid;
					}
				}
				t = 0.5 * (lo + hi);
				break;
			}
		}
		r_at = p_pos + p_dir * (float)t;
		return t;
	};
	const Vector3 out = get_normal(p_pos, 1.0);
	Vector3 at;
	double best = along(solid ? out : -out, at);
	if (best > 0.05) {
		const Vector3 there = get_normal(at, 0.5);
		Vector3 unused;
		const double again = along(solid ? there : -there, unused);
		if (again >= 0.0 && (best < 0.0 || again < best)) {
			best = again;
		}
	}
	if (best < 0.0) {
		best = p_within + 1.0; // (at least that far)
	}
	return solid ? best : -best;
}

Vector3 SculptTerrain::get_normal(const Vector3 &p_pos, double p_spread) {
	const float h = (float)std::max(p_spread, 0.25);
	const Vector3 g(cached_sample(p_pos + Vector3(h, 0, 0)) - cached_sample(p_pos - Vector3(h, 0, 0)),
			cached_sample(p_pos + Vector3(0, h, 0)) - cached_sample(p_pos - Vector3(0, h, 0)),
			cached_sample(p_pos + Vector3(0, 0, h)) - cached_sample(p_pos - Vector3(0, 0, h)));
	return g.length_squared() > 1e-12f ? -g.normalized() : Vector3(0, 1, 0);
}

Vector3 SculptTerrain::area_normal(const Vector3 &p_center, double p_radius) {
	const float r = (float)std::max(p_radius, 1.0);
	Vector3 n = get_normal(p_center, std::min(r * 0.25f, 2.0f));
	// Twice: the columns of the second go across the first's answer.
	for (int k = 0; k < 2; k++) {
		Vector3 average;
		surface_average(p_center, r, n, &average);
		if (average.length_squared() < 1e-8f) {
			break;
		}
		n = average.normalized();
	}
	return n;
}

Vector3 SculptTerrain::surface_average(const Vector3 &p_center, float p_radius, const Vector3 &p_normal, Vector3 *r_normal) {
	// Down columns across the brush (along the normal), the first place each
	// enters the ground, weighted by the falloff there.
	const Vector3 u = (std::abs(p_normal.y) < 0.9f ? Vector3(0, 1, 0) : Vector3(1, 0, 0)).cross(p_normal).normalized();
	const Vector3 v = p_normal.cross(u);
	const float step = std::max(p_radius / 12.0f, 0.5f);
	Vector3 sum, normal_sum;
	float weight = 0.0f;
	for (int j = -3; j <= 3; j++) {
		for (int i = -3; i <= 3; i++) {
			const float t = std::sqrt((float)(i * i + j * j)) / 3.5f;
			if (t >= 1.0f) {
				continue;
			}
			const Vector3 column = p_center + (u * (float)i + v * (float)j) * (p_radius / 3.5f);
			float a = p_radius, before = cached_sample(column + p_normal * a);
			if (before > 0.0f) {
				continue; // (buried: no surface along it)
			}
			for (float b = p_radius - step; b >= -p_radius; b -= step) {
				const float now = cached_sample(column + p_normal * b);
				if (now > 0.0f) {
					// Between a (air) and b (ground).
					float lo = b, hi = a;
					for (int k = 0; k < 6; k++) {
						const float m = (lo + hi) * 0.5f;
						(cached_sample(column + p_normal * m) > 0.0f ? lo : hi) = m;
					}
					const float w = brush_falloff(t);
					const Vector3 at = column + p_normal * ((lo + hi) * 0.5f);
					sum += at * w;
					weight += w;
					if (r_normal != nullptr) {
						normal_sum += get_normal(at, 1.0) * w;
					}
					break;
				}
				a = b;
			}
		}
	}
	if (r_normal != nullptr) {
		*r_normal = normal_sum;
	}
	return weight > 0.0f ? sum / weight : p_center;
}

int SculptTerrain::get_block_material(const Vector3 &p_pos) {
	if (!opened) {
		return -1;
	}
	// The most solid corner of the lattice cell holding the position.
	const int x = (int)std::floor(p_pos.x), y = (int)std::floor(p_pos.y), z = (int)std::floor(p_pos.z);
	int best = INT32_MIN;
	Vector3i at;
	for (int k = 0; k < 8; k++) {
		const Vector3i c(x + (k & 1), y + ((k >> 1) & 1), z + ((k >> 2) & 1));
		const int v = world.point(c.x, c.y, c.z);
		if (v > best) {
			best = v;
			at = c;
		}
	}
	if (best * DENSITY_STEP < -1.0f) {
		return -1;
	}
	return world.point_material(at.x, at.y, at.z);
}

// How much solid ground of each material is within p_radius of p_center
// (material id -> voxels): survival mode credits a dig, and charges a
// build, by the change in it across the dab. Each lattice point counts as
// one voxel, solid by how far inside the surface it is (half in at 0).
Dictionary SculptTerrain::measure_solid(const Vector3 &p_center, double p_radius) {
	Dictionary result;
	if (!opened || p_radius <= 0.0) {
		return result;
	}
	finish_gpu_edits();
	const float r = (float)p_radius + 1.0f;
	std::unordered_map<int, double> totals;
	for (int z = (int)std::floor(p_center.z - r); z <= (int)std::ceil(p_center.z + r); z++) {
		for (int y = (int)std::floor(p_center.y - r); y <= (int)std::ceil(p_center.y + r); y++) {
			for (int x = (int)std::floor(p_center.x - r); x <= (int)std::ceil(p_center.x + r); x++) {
				if ((Vector3((float)x, (float)y, (float)z) - p_center).length_squared() > r * r) {
					continue;
				}
				const float solid = std::clamp(world.point(x, y, z) * DENSITY_STEP + 0.5f, 0.0f, 1.0f);
				if (solid > 0.0f) {
					totals[(int)world.point_material(x, y, z)] += solid;
				}
			}
		}
	}
	for (const auto &[material, amount] : totals) {
		result[material] = amount;
	}
	return result;
}

// --- Color painting ----------------------------------------------------------------

void SculptTerrain::set_material_colors(const PackedColorArray &p_colors) {
	material_colors.assign(p_colors.ptr(), p_colors.ptr() + p_colors.size());
}

Color SculptTerrain::get_material_color(int p_material) const {
	const MaterialId m = (MaterialId)p_material;
	if (is_color_material(m)) {
		return plain_material_color(m);
	}
	const uint8_t layer = render_layer(m);
	return layer < material_colors.size() ? material_colors[layer] : Color(0.5f, 0.5f, 0.5f);
}

Color SculptTerrain::plain_material_color(int p_material) {
	const MaterialId m = (MaterialId)p_material;
	if (is_color_material(m)) {
		return Color(((m >> 10) & 31) / 31.0f, ((m >> 5) & 31) / 31.0f, (m & 31) / 31.0f);
	}
	return Color(0.5f, 0.5f, 0.5f);
}

int SculptTerrain::color_to_material(const Color &p_color) {
	auto channel = [](float v) { return std::clamp((int)std::lround(v * 31.0f), 0, 31); };
	return color_material(channel(p_color.r), channel(p_color.g), channel(p_color.b));
}

MaterialId SculptTerrain::stroke_start_material(int x, int y, int z, MaterialId p_now) const {
	const int C = VoxelWorld::CHUNK;
	const Vector3i c = VoxelWorld::chunk_of(x, y, z);
	auto it = recording.index.find(world.wrap_chunk(c));
	if (it == recording.index.end()) {
		return p_now;
	}
	return recording.chunks[it->second].materials[((size_t)(z - c.z * C) * C + (y - c.y * C)) * C + (x - c.x * C)];
}

Color SculptTerrain::scatter_color(const Color &p_color, double p_scatter, int x, int y, int z, int p_seed) {
	const float s = std::clamp((float)p_scatter, 0.0f, 1.0f);
	if (s <= 0.0f) {
		return p_color;
	}
	uint32_t h = (uint32_t)x * 0x8DA6B343u ^ (uint32_t)y * 0xD8163841u ^ (uint32_t)z * 0xCB1AB31Fu ^ (uint32_t)p_seed * 0x9E3779B9u;
	auto next = [&]() { // -1 .. 1
		h ^= h >> 15;
		h *= 0x2C1B3C6Du;
		h ^= h >> 12;
		h *= 0x297A2D39u;
		h ^= h >> 15;
		return (float)(h & 0xFFFFFF) / (float)0x800000 - 1.0f;
	};
	// Mostly lighter or darker, a little of each channel on its own.
	const float shade = next() * 0.3f * s;
	Color out = p_color;
	out.r = std::clamp(p_color.r + shade + next() * 0.08f * s, 0.0f, 1.0f);
	out.g = std::clamp(p_color.g + shade + next() * 0.08f * s, 0.0f, 1.0f);
	out.b = std::clamp(p_color.b + shade + next() * 0.08f * s, 0.0f, 1.0f);
	return out;
}

void SculptTerrain::paint_color(const Vector3 &p_center, double p_radius, const Color &p_color, double p_opacity, double p_hardness, double p_scatter, int p_seed) {
	finish_gpu_edits();
	ERR_FAIL_COND_MSG(!opened, "SculptTerrain: call open_world() first.");
	if (p_radius <= 0.0) {
		return;
	}
	const float r = (float)p_radius;
	const float opacity = std::clamp((float)p_opacity, 0.0f, 1.0f);
	const float hard = std::clamp((float)p_hardness, 0.0f, 0.999f);
	Vector3i lo, hi;
	for (int a = 0; a < 3; a++) {
		lo[a] = (int)std::floor(p_center[a] - r - 1.0f);
		hi[a] = (int)std::ceil(p_center[a] + r + 1.0f);
	}
	const Vector3i n = hi - lo + Vector3i(1, 1, 1);
	std::vector<float> before((size_t)n.x * n.y * n.z);
	std::vector<MaterialId> materials_before(before.size());
	world.read_points(lo, hi, before.data(), worker_count(), materials_before.data());
	std::vector<MaterialId> materials_after = materials_before;
	const int C = VoxelWorld::CHUNK;
	const bool layer = brush_options().paint_layer;
	size_t i = 0;
	bool any = false;
	for (int z = lo.z; z <= hi.z; z++) {
		for (int y = lo.y; y <= hi.y; y++) {
			for (int x = lo.x; x <= hi.x; x++, i++) {
				// The surface skin (both sides) within the radius, as Paint.
				const float dist = brush_distance(Vector3((float)x, (float)y, (float)z) - p_center) / r;
				if (dist > 1.0f || std::abs(before[i]) >= 2.5f) {
					continue;
				}
				// A coat (paint_layer): the ground under it keeps its own,
				// unless it's paint already.
				if (layer && before[i] > 0.0f && !is_color_material(materials_before[i])) {
					continue;
				}
				if (selected_count > 0 && !is_selected(x, y, z) &&
						!(before[i] <= 0.0f && (is_selected(x + 1, y, z) || is_selected(x - 1, y, z) || is_selected(x, y + 1, z) ||
												  is_selected(x, y - 1, z) || is_selected(x, y, z + 1) || is_selected(x, y, z - 1)))) {
					continue; // the selection masks it
				}
				const float coverage = paint_weight(dist, hard); // (the falloff past the hardness)
				const uint8_t want = (uint8_t)std::lround(coverage * 255.0f);
				const Vector3i c = VoxelWorld::chunk_of(x, y, z);
				std::vector<uint8_t> &chunk_coverage = stroke_coverage[world.wrap_chunk(c)];
				if (chunk_coverage.empty()) {
					chunk_coverage.assign(VoxelWorld::CHUNK_POINTS, 0);
				}
				uint8_t &had = chunk_coverage[((size_t)(z - c.z * C) * C + (y - c.y * C)) * C + (x - c.x * C)];
				if (want <= had) {
					continue;
				}
				had = want;
				const Color base = get_material_color(stroke_start_material(x, y, z, materials_before[i]));
				materials_after[i] = (MaterialId)color_to_material(base.lerp(scatter_color(p_color, p_scatter, x, y, z, p_seed), opacity * want / 255.0f));
				any = true;
			}
		}
	}
	if (!any) {
		return;
	}
	const std::vector<uint8_t> brushed(before.size(), 0);
	commit_edit(lo, hi, lo, n, before, before, brushed, true, materials_before, materials_after);
}

int SculptTerrain::paint_fill(const Vector3 &p_from, double p_radius, double p_threshold, int p_material, const Color &p_color, double p_opacity, double p_scatter, int p_seed) {
	finish_gpu_edits();
	ERR_FAIL_COND_V_MSG(!opened, 0, "SculptTerrain: call open_world() first.");
	const int C = VoxelWorld::CHUNK;
	const int R = std::clamp((int)std::ceil(p_radius), 1, 256);
	const float SKIN = 2.5f; // the points that show the surface's material (as paint_color())
	// Points are read a chunk at a time, as the fill reaches them.
	struct Block {
		std::vector<float> density;
		std::vector<MaterialId> materials;
		std::vector<uint8_t> seen;
	};
	std::unordered_map<Vector3i, Block, Vector3iHash> blocks;
	auto block_of = [&](const Vector3i &p) -> std::pair<Block *, size_t> {
		const Vector3i c = VoxelWorld::chunk_of(p.x, p.y, p.z);
		Block &b = blocks[c];
		if (b.density.empty()) {
			b.density.resize((size_t)C * C * C);
			b.materials.resize(b.density.size());
			b.seen.assign(b.density.size(), 0);
			world.read_points(c * C, c * C + Vector3i(C - 1, C - 1, C - 1), b.density.data(), 1, b.materials.data());
		}
		return { &b, ((size_t)(p.z - c.z * C) * C + (p.y - c.y * C)) * C + (p.x - c.x * C) };
	};
	// From the most solid point next to where the ray hit.
	const Vector3i centre((int)std::lround(p_from.x), (int)std::lround(p_from.y), (int)std::lround(p_from.z));
	Vector3i start = centre;
	float best = -1e9f;
	for (int dz = -1; dz <= 1; dz++) {
		for (int dy = -1; dy <= 1; dy++) {
			for (int dx = -1; dx <= 1; dx++) {
				const Vector3i q = centre + Vector3i(dx, dy, dz);
				auto [b, i] = block_of(q);
				if (b->density[i] > best) {
					best = b->density[i];
					start = q;
				}
			}
		}
	}
	if (best <= 0.0f) {
		return 0;
	}
	Color want;
	{
		auto [b, i] = block_of(start);
		want = get_material_color(b->materials[i]);
		b->seen[i] = 1;
	}
	auto accept = [&](const Vector3i &q, Block *b, size_t i) {
		const float d = b->density[i];
		if (d <= 0.0f || d >= SKIN) {
			return false; // only the surface's skin: a fill doesn't spread through the ground inside
		}
		if (selected_count > 0 && !is_selected(q.x, q.y, q.z)) {
			return false;
		}
		const Color c = get_material_color(b->materials[i]);
		const float dr = c.r - want.r, dg = c.g - want.g, db = c.b - want.b;
		return std::sqrt(dr * dr + dg * dg + db * db) <= (float)p_threshold + 1e-4f;
	};
	// Breadth first through the solid skin, within R of the start.
	std::vector<Vector3i> found;
	std::queue<Vector3i> todo;
	todo.push(start);
	const Vector3i steps[6] = { { 1, 0, 0 }, { -1, 0, 0 }, { 0, 1, 0 }, { 0, -1, 0 }, { 0, 0, 1 }, { 0, 0, -1 } };
	const size_t LIMIT = 4u << 20;
	while (!todo.empty() && found.size() < LIMIT) {
		const Vector3i p = todo.front();
		todo.pop();
		found.push_back(p);
		for (const Vector3i &s : steps) {
			const Vector3i q = p + s;
			if ((q - start).length_squared() > R * R) {
				continue;
			}
			auto [b, i] = block_of(q);
			if (!b->seen[i] && accept(q, b, i)) {
				b->seen[i] = 1;
				todo.push(q);
			}
		}
	}
	// And the skin of air just outside it (painted too, as paint_color()
	// does: the surface between shows a mix of both), two steps deep.
	const size_t solid_count = found.size();
	{
		std::vector<std::pair<Vector3i, int>> air;
		for (size_t k = 0; k < solid_count; k++) {
			air.push_back({ found[k], 0 });
		}
		for (size_t k = 0; k < air.size(); k++) {
			const auto [p, depth] = air[k];
			if (depth >= 2) {
				continue;
			}
			for (const Vector3i &s : steps) {
				const Vector3i q = p + s;
				auto [b, i] = block_of(q);
				if (!b->seen[i] && b->density[i] <= 0.0f && b->density[i] > -SKIN) {
					b->seen[i] = 1;
					found.push_back(q);
					air.push_back({ q, depth + 1 });
				}
			}
		}
	}
	if (found.empty()) {
		return 0;
	}
	Vector3i lo = found[0], hi = found[0];
	for (const Vector3i &p : found) {
		lo = Vector3i(std::min(lo.x, p.x), std::min(lo.y, p.y), std::min(lo.z, p.z));
		hi = Vector3i(std::max(hi.x, p.x), std::max(hi.y, p.y), std::max(hi.z, p.z));
	}
	const Vector3i n = hi - lo + Vector3i(1, 1, 1);
	std::vector<float> before((size_t)n.x * n.y * n.z);
	std::vector<MaterialId> materials_before(before.size());
	world.read_points(lo, hi, before.data(), worker_count(), materials_before.data());
	std::vector<MaterialId> materials_after = materials_before;
	const float opacity = std::clamp((float)p_opacity, 0.0f, 1.0f);
	bool any = false;
	for (const Vector3i &p : found) {
		const size_t i = ((size_t)(p.z - lo.z) * n.y + (p.y - lo.y)) * n.x + (p.x - lo.x);
		MaterialId next;
		if (p_material >= 0) {
			next = (MaterialId)p_material;
		} else {
			const Color base = get_material_color(materials_before[i]);
			next = (MaterialId)color_to_material(base.lerp(scatter_color(p_color, p_scatter, p.x, p.y, p.z, p_seed), opacity));
		}
		any |= next != materials_before[i];
		materials_after[i] = next;
	}
	if (!any) {
		return 0;
	}
	const std::vector<uint8_t> brushed(before.size(), 0);
	commit_edit(lo, hi, lo, n, before, before, brushed, true, materials_before, materials_after);
	return (int)found.size();
}

PackedStringArray SculptTerrain::get_material_names() {
	PackedStringArray names;
	for (int i = 0; i < MATERIAL_COUNT; i++) {
		names.push_back(MATERIAL_NAMES[i]);
	}
	return names;
}

void SculptTerrain::apply_brush(const Vector3 &p_center, double p_radius, double p_strength, int p_mode, int p_material) {
	ERR_FAIL_COND_MSG(!opened, "SculptTerrain: call open_world() first.");
	ERR_FAIL_COND(p_mode < BRUSH_ADD || p_mode > BRUSH_CLAY_ROUND);
	ERR_FAIL_COND(p_material > 0xFFFF);
	if (p_radius <= 0.0 || (p_mode == BRUSH_PAINT && p_material < 0)) {
		return;
	}
	const BrushOptions &options = brush_options();
	const float r = (float)p_radius, C = DENSITY_CLAMP;
	float s = (float)p_strength;
	// Scrape / fill (Blender's): Flatten, one way only, to the plane through
	// the surface's average under the brush (so a scrape cuts the bumps down
	// to the general level, and a fill raises the dips up to it), rather
	// than through the brush's middle.
	int flatten_mode = options.flatten_mode;
	bool area_plane = false;
	Vector3 area_point, area_n;
	if (p_mode == BRUSH_SCRAPE || p_mode == BRUSH_FILL) {
		flatten_mode = (p_mode == BRUSH_SCRAPE) == (s >= 0.0f) ? FLATTEN_SCRAPE : FLATTEN_FILL;
		s = std::abs(s);
		area_n = area_normal(p_center, p_radius);
		area_point = surface_average(p_center, r, area_n);
		area_plane = true;
		p_mode = BRUSH_FLATTEN;
	}
	brush_t = std::chrono::steady_clock::now();
	brush_frame_dabs++;
	// Points the brush rewrites ("edit box"): adding or carving a sphere also
	// changes the distances out to CLAMP around it. Clay strips' squares
	// turn with the stroke: their corners reach sqrt(2) radii.
	const bool sphere_mode = p_mode == BRUSH_ADD || p_mode == BRUSH_SUBTRACT;
	const bool clay = p_mode == BRUSH_CLAY || p_mode == BRUSH_CLAY_ROUND;
	const float reach = sphere_mode ? r + C : (p_mode == BRUSH_CLAY ? r * 1.42f + 1.0f : r + 1.0f);
	// Pinch reads from up to half a radius farther out.
	const float pinch_k = p_mode == BRUSH_PINCH ? std::clamp(s / r, -0.3f, 0.3f) : 0.0f;
	Vector3i lo, hi;
	for (int a = 0; a < 3; a++) {
		lo[a] = (int)std::floor(p_center[a] - reach);
		hi[a] = (int)std::ceil(p_center[a] + reach);
	}
	// Distances are recomputed from the surface, which can be up to CLAMP
	// outside the edit box: read that much more around it.
	const int margin = (int)std::ceil(C) + 1;
	const Vector3i rlo = lo - Vector3i(margin, margin, margin), rhi = hi + Vector3i(margin, margin, margin);
	const Vector3i n = rhi - rlo + Vector3i(1, 1, 1);
	Vector3i clone_shift;
	if (p_mode == BRUSH_CLONE) {
		clone_shift = Vector3i((int)std::lround(options.clone_offset.x), (int)std::lround(options.clone_offset.y), (int)std::lround(options.clone_offset.z));
		if (clone_shift == Vector3i()) {
			return; // (copying onto itself)
		}
	}
	const float blend = std::clamp(s / r, 0.0f, 1.0f);
	// Flatten: towards the plane set for the stroke (set_flatten_plane()),
	// or else one through the centre facing the surface there.
	if (p_mode == BRUSH_FLATTEN && !area_plane && !flatten_plane_set) {
		area_n = area_normal(p_center, p_radius);
		area_point = surface_average(p_center, r, area_n);
		area_plane = true;
	}
	const Vector3 plane_point = area_plane ? area_point : flatten_point;
	const Vector3 plane_normal = p_mode != BRUSH_FLATTEN ? Vector3() : (area_plane ? area_n : flatten_normal);
	// Pinch squeezes across the surface, not into it: along the plane
	// facing the surface's general direction at the centre. Clay strips
	// lay along that plane too.
	const Vector3 surface_normal = (p_mode == BRUSH_PINCH || clay) ? area_normal(p_center, p_radius) : Vector3();
	// Clay strips: the plane they fill to, a fifth of the radius out (in,
	// negative: scraping); clay, a tenth.
	const float clay_depth = r * (p_mode == BRUSH_CLAY_ROUND ? 0.1f : 0.2f) * (s < 0.0f ? -1.0f : 1.0f);
	const int spread = smooth_spread(r);
	const float layer = options.layer_height * (s < 0.0f ? -1.0f : 1.0f);
	// The water tracks the chunks this may change before it does (see
	// Water: a pit dug below sea level must know it was dry).
	water.before_edit(lo, hi);
	// On the GPU if it can be (the same steps, see gpu_dab()).
	{
		ClipGpu::Dab dab;
		dab.mode = p_mode;
		dab.center = p_center;
		dab.radius = r;
		dab.strength = s;
		if (p_material >= 0) {
			uint8_t bytes[2];
			render_bytes((MaterialId)p_material, bytes);
			dab.material = bytes[0] | bytes[1] << 8;
		}
		dab.lo = lo;
		dab.hi = hi;
		dab.read_lo = rlo;
		dab.read_hi = rhi;
		dab.falloff = options.falloff;
		dab.shape = options.shape;
		dab.flatten_mode = flatten_mode;
		dab.spread = spread;
		dab.blend = blend;
		dab.layer = layer;
		dab.clay_depth = clay_depth;
		dab.pinch_k = pinch_k;
		dab.plane_point = plane_point;
		dab.plane_normal = plane_normal;
		dab.surface_normal = surface_normal;
		dab.stroke_direction = options.stroke_direction;
		dab.clone_shift = clone_shift;
		dab.redistance = p_mode != BRUSH_PAINT && p_mode != BRUSH_SMOOTH && p_mode != BRUSH_LAYER && !clay;
		dab.lay_flags = (options.shape_with_material ? 1 : 0) | (options.keep_materials ? 2 : 0);
		if (gpu_dab(dab)) {
			return;
		}
	}
	finish_gpu_edits(); // (reading the world below)
	cpu_dab_count++;
	auto index = [&](int x, int y, int z) { return ((size_t)(z - rlo.z) * n.y + (y - rlo.y)) * n.x + (x - rlo.x); };
	std::vector<float> before((size_t)n.x * n.y * n.z);
	std::vector<MaterialId> materials_before(before.size());
	world.read_points(rlo, rhi, before.data(), worker_count(), materials_before.data());
	read_exact(rlo, rhi, n, before); // (this stroke's unrounded values)
	brush_lap(BRUSH_T_READ);
	std::vector<float> after = before;
	std::vector<MaterialId> materials_after = materials_before;
	std::vector<uint8_t> needs_material; // see spread_materials()
	const MaterialId paint = (MaterialId)std::max(p_material, 0);
	// Shaping brushes building with the brush's material, and whether what's
	// laid keeps off ground already there (BrushOptions).
	const bool shape_lays = options.shape_with_material && p_material >= 0 &&
			(p_mode == BRUSH_SMOOTH || p_mode == BRUSH_FLATTEN || p_mode == BRUSH_INFLATE || p_mode == BRUSH_PINCH || p_mode == BRUSH_LAYER);
	const bool keep = options.keep_materials;
	// Whether a point the brush raised from v to a takes the brush's material:
	// what it builds, and the air just outside, which carries the surface's.
	auto lays = [&](float v, float a) { return a > v + 1e-4f && a > -2.0f && (!keep || v <= 0.0f); };
	// Clone: what's there, from the offset (whole voxels: copied, not resampled).
	std::vector<float> source;
	std::vector<MaterialId> source_materials;
	if (p_mode == BRUSH_CLONE) {
		source.resize(before.size());
		source_materials.resize(before.size());
		world.read_points(rlo + clone_shift, rhi + clone_shift, source.data(), worker_count(), source_materials.data());
	}

	// The brushes, in a form that keeps the density a distance field: a
	// blend with a fixed weight between two distance fields is one too.
	//   ADD / SUBTRACT: blend towards the terrain with a sphere (radius r at
	//   the centre; a cube with the cube brush) added / carved. The weight
	//   sets the speed: the surface at the centre moves about `s` voxels.
	//   SMOOTH: blend towards the average of each point's neighbours
	//   (negative: away from it, sharpening).
	//   FLATTEN: blend towards a plane through the centre, facing the surface
	//   there (or the plane set for the stroke).
	//   LAYER: towards the surface as the stroke found it, raised.
	//   CLAY: towards a plane a little above the surface (fill only).
	//   CLONE: towards the ground at the offset.
	// They fade out towards the brush edge (brush_falloff()); the distance
	// repair below puts back what that bends.
	auto sample_before = [&](const Vector3 &q) {
		const Vector3 c = q.clamp(Vector3(rlo), Vector3(rhi) - Vector3(1, 1, 1) * 0.001f);
		const int x0 = (int)std::floor(c.x), y0 = (int)std::floor(c.y), z0 = (int)std::floor(c.z);
		const int x1 = std::min(x0 + 1, rhi.x), y1 = std::min(y0 + 1, rhi.y), z1 = std::min(z0 + 1, rhi.z);
		const float fx = c.x - x0, fy = c.y - y0, fz = c.z - z0;
		auto v = [&](int x, int y, int z) { return before[index(x, y, z)]; };
		auto lerp = [](float a, float b, float t) { return a + (b - a) * t; };
		return lerp(lerp(lerp(v(x0, y0, z0), v(x1, y0, z0), fx), lerp(v(x0, y1, z0), v(x1, y1, z0), fx), fy),
				lerp(lerp(v(x0, y0, z1), v(x1, y0, z1), fx), lerp(v(x0, y1, z1), v(x1, y1, z1), fx), fy), fz);
	};
	for (int z = lo.z; z <= hi.z; z++) {
		for (int y = lo.y; y <= hi.y; y++) {
			for (int x = lo.x; x <= hi.x; x++) {
				const Vector3 p((float)x, (float)y, (float)z);
				const size_t i = index(x, y, z);
				const float v = before[i];
				const float dist = brush_distance(p - p_center);
				switch (p_mode) {
					case BRUSH_ADD:
						after[i] = v + (std::max(v, std::min(r - dist, C)) - v) * blend * sphere_brush_weight(dist / r);
						// What it builds (and the air just outside, which
						// carries the surface's material) is the brush's.
						if (p_material >= 0 && lays(v, after[i])) {
							materials_after[i] = paint;
						}
						break;
					case BRUSH_SUBTRACT:
						after[i] = v + (std::min(v, std::max(dist - r, -C)) - v) * blend * sphere_brush_weight(dist / r);
						break;
					case BRUSH_SMOOTH: {
						const float f = brush_falloff(dist / r);
						const int h = spread, g = smooth_near(spread); // (within the margin read round the box)
						const float avg = (v + before[index(x - h, y, z)] + before[index(x + h, y, z)] + before[index(x, y - h, z)] +
												  before[index(x, y + h, z)] + before[index(x, y, z - h)] + before[index(x, y, z + h)] +
												  before[index(x - g, y, z)] + before[index(x + g, y, z)] + before[index(x, y - g, z)] +
												  before[index(x, y + g, z)] + before[index(x, y, z - g)] + before[index(x, y, z + g)]) /
								13.0f;
						after[i] = std::clamp(v + (avg - v) * std::clamp(s * f, -0.5f, 1.0f), -C, C);
					} break;
					case BRUSH_FLATTEN: {
						const float f = brush_falloff(dist / r);
						const float target = std::clamp(-(p - plane_point).dot(plane_normal), -C, C); // positive below
						const float moved = std::clamp(v + (target - v) * std::clamp(s * f, -0.5f, 1.0f), -C, C);
						after[i] = flatten_mode == FLATTEN_FILL ? std::max(v, moved) : (flatten_mode == FLATTEN_SCRAPE ? std::min(v, moved) : moved);
					} break;
					case BRUSH_INFLATE:
						// Every part of the surface moves along its own normal:
						// the distance field just shifts, by s voxels over the inner
						// half of the brush (inflate_falloff()): it swells evenly,
						// thin parts fatter all round, where Draw builds a dome.
						if (std::abs(v) < C) {
							after[i] = std::clamp(v + s * inflate_falloff(dist / r), -C, C);
						}
						break;
					case BRUSH_PINCH: {
						// Each point takes the value from a little farther out across
						// the surface: material slides in towards the middle line.
						const float f = brush_falloff(dist / r);
						if (f > 0.0f) {
							const Vector3 d = p - p_center;
							const Vector3 along = surface_normal * d.dot(surface_normal);
							const Vector3 q = p_center + along + (d - along) * (1.0f + pinch_k * f);
							after[i] = sample_before(q);
							materials_after[i] = solid_material_near(q, rlo, rhi, [&](int qx, int qy, int qz) { return before[index(qx, qy, qz)]; },
									[&](int qx, int qy, int qz) { return materials_before[index(qx, qy, qz)]; });
						}
					} break;
					case BRUSH_PAINT:
						// The surface skin (both sides) within the radius.
						if (dist <= r && std::abs(v) < 2.5f) {
							materials_after[i] = paint;
						}
						break;
					case BRUSH_LAYER: {
						// Up to `layer` above the surface as it was when the
						// stroke began, however often it's gone over.
						const float f = brush_falloff(dist / r);
						const float start = stroke_start_density(x, y, z, v);
						// A point stored as "at least CLAMP away" (on the side
						// it would move from) has no distance to raise: raised
						// anyway it became a skin of near-zero air hanging
						// over the ground, which rays from afar (counting
						// anything within a few voxels as a hit) drew as
						// specks and sheets.
						const bool unknown = layer > 0.0f ? start <= -C + 0.01f : start >= C - 0.01f;
						if (f > 0.0f && !unknown) {
							const float target = std::clamp(start + layer * f, -C, C);
							const float moved = v + (target - v) * std::min(std::abs(s), 1.0f);
							after[i] = s >= 0.0f ? std::max(v, moved) : std::min(v, moved);
						}
					} break;
					case BRUSH_CLAY: {
						// A square (along the stroke) in the surface's plane,
						// filled up to a plane clay_depth out from the centre;
						// only so deep, so it doesn't reach the far side.
						const Vector3 l = strip_frame(p - p_center, surface_normal, options.stroke_direction);
						const float f = brush_falloff(std::max(std::abs(l.x), std::abs(l.y)) / r);
						if (f > 0.0f && std::abs(l.z) < r) {
							const float target = std::clamp(clay_depth - l.z, -C, C);
							const float moved = v + (target - v) * std::min(std::abs(s) * f, 1.0f);
							after[i] = s >= 0.0f ? std::max(v, moved) : std::min(v, moved);
							if (p_material >= 0 && lays(v, after[i])) {
								materials_after[i] = paint;
							}
						}
					} break;
					case BRUSH_CLAY_ROUND: {
						// Clay (Blender's): round, up to a plane clay_depth
						// out from the surface at the centre.
						const float f = brush_falloff(dist / r);
						if (f > 0.0f) {
							const float target = std::clamp(clay_depth - (p - p_center).dot(surface_normal), -C, C);
							const float moved = v + (target - v) * std::min(std::abs(s) * f, 1.0f);
							after[i] = s >= 0.0f ? std::max(v, moved) : std::min(v, moved);
							if (p_material >= 0 && lays(v, after[i])) {
								materials_after[i] = paint;
							}
						}
					} break;
					case BRUSH_CLONE: {
						const float f = brush_falloff(dist / r);
						if (f > 0.0f) {
							after[i] = v + (source[i] - v) * std::min(std::abs(s) * f, 1.0f);
							if (f > 0.3f && source[i] > -2.5f) {
								materials_after[i] = source_materials[i];
							}
						}
					} break;
				}
				if (shape_lays) {
					if (lays(v, after[i])) {
						materials_after[i] = paint;
					}
					continue;
				}
				// Ground raised where there was air takes the material of
				// the ground next to it nearest the surface (the grass on
				// top, not the stone under it), or, with none next to it,
				// of the nearest ground it grew from (spread_materials()).
				if ((p_mode == BRUSH_SMOOTH || p_mode == BRUSH_FLATTEN || p_mode == BRUSH_INFLATE || p_mode == BRUSH_LAYER ||
							(clay && p_material < 0)) &&
						v <= 0.0f && after[i] > 0.0f) {
					const size_t neighbours[6] = { index(x - 1, y, z), index(x + 1, y, z), index(x, y - 1, z), index(x, y + 1, z), index(x, y, z - 1), index(x, y, z + 1) };
					size_t from = i;
					for (size_t j : neighbours) {
						if (before[j] > 0.0f && (from == i || before[j] < before[from])) {
							from = j;
						}
					}
					if (from != i) {
						materials_after[i] = materials_before[from];
					} else {
						if (needs_material.empty()) {
							needs_material.assign(after.size(), 0);
						}
						needs_material[i] = 1;
					}
				}
			}
		}
	}

	if (!needs_material.empty()) {
		spread_materials(n, after, needs_material, materials_after);
	}
	brush_lap(BRUSH_T_BRUSH);

	// Repair: make every point of the edit box hold its true distance to the
	// surface again (signed, clamped to CLAMP), whatever the brush (or an
	// older edit) did to the values around it. Lighting and ray stepping rely
	// on the density reading as a distance.
	std::vector<Vector3i> grown;
	mask_to_selection(lo, hi, rlo, n, before, after, materials_before, materials_after, false, grown);
	if (blocky_size >= 2 && p_mode != BRUSH_PAINT) {
		snap_to_blocks(lo, hi, rlo, n, before, after, materials_after);
	}
	// Which points the brush itself changed (before the repair).
	std::vector<uint8_t> brushed(after.size(), 0);
	for (size_t i = 0; i < after.size(); i++) {
		brushed[i] = std::abs(after[i] - before[i]) > 1e-5f;
	}
	// Not after smoothing, Layer or Clay strips: each blends towards a field
	// that is (nearly) a distance already (an average of neighbours, the
	// stroke's start raised, a plane), and the repair's own error (up to
	// ~8%), made again every frame, would outweigh a gentle smoothing and
	// wander the surface about, or, for the two that only ever raise it,
	// ratchet it up past where they stop.
	// (Blocks are always repaired: snapping set them apart from what's
	// around them.)
	const bool snapped = blocky_size >= 2 && p_mode != BRUSH_PAINT;
	brush_lap(BRUSH_T_MASK);
	if (snapped || (p_mode != BRUSH_PAINT && p_mode != BRUSH_SMOOTH && p_mode != BRUSH_LAYER && !clay)) {
		redistance(after, n);
	}
	brush_lap(BRUSH_T_REDISTANCE);

	commit_edit(lo, hi, rlo, n, before, after, brushed, true, materials_before, materials_after);
	select_grown(grown);
}

float SculptTerrain::stroke_start_density(int x, int y, int z, float p_now) const {
	const int C = VoxelWorld::CHUNK;
	const Vector3i c = VoxelWorld::chunk_of(x, y, z);
	auto it = recording.index.find(world.wrap_chunk(c));
	if (it == recording.index.end()) {
		return p_now;
	}
	return recording.chunks[it->second].density[((size_t)(z - c.z * C) * C + (y - c.y * C)) * C + (x - c.x * C)] * DENSITY_STEP;
}

void SculptTerrain::read_exact(const Vector3i &p_lo, const Vector3i &p_hi, const Vector3i &p_n, std::vector<float> &r_values) const {
	if (stroke_exact.empty()) {
		return;
	}
	const int CH = VoxelWorld::CHUNK;
	const Vector3i c0 = VoxelWorld::chunk_of(p_lo.x, p_lo.y, p_lo.z), c1 = VoxelWorld::chunk_of(p_hi.x, p_hi.y, p_hi.z);
	for (int cz = c0.z; cz <= c1.z; cz++) {
		for (int cy = c0.y; cy <= c1.y; cy++) {
			for (int cx = c0.x; cx <= c1.x; cx++) {
				const Vector3i c(cx, cy, cz);
				auto it = stroke_exact.find(world.wrap_chunk(c));
				if (it == stroke_exact.end()) {
					continue;
				}
				const std::vector<float> &exact = it->second;
				Vector3i a, b;
				for (int k = 0; k < 3; k++) {
					a[k] = std::max(c[k] * CH, p_lo[k]);
					b[k] = std::min(c[k] * CH + CH - 1, p_hi[k]);
				}
				for (int z = a.z; z <= b.z; z++) {
					for (int y = a.y; y <= b.y; y++) {
						for (int x = a.x; x <= b.x; x++) {
							const float e = exact[((size_t)(z - c.z * CH) * CH + (y - c.y * CH)) * CH + (x - c.x * CH)];
							float &v = r_values[((size_t)(z - p_lo.z) * p_n.y + (y - p_lo.y)) * p_n.x + (x - p_lo.x)];
							// Only while it's still what's stored (nothing else, an
							// undo or another player, has changed it since).
							if (!std::isnan(e) && quantize_density(e) == quantize_density(v)) {
								v = e;
							}
						}
					}
				}
			}
		}
	}
}

void SculptTerrain::select_grown(const std::vector<Vector3i> &p_points) {
	for (const Vector3i &p : p_points) {
		if (world.sample(Vector3(p)) > 0.0f) {
			set_selected(p.x, p.y, p.z, true);
		}
	}
}

void SculptTerrain::snap_to_blocks(const Vector3i &lo, const Vector3i &hi, const Vector3i &rlo, const Vector3i &n,
		const std::vector<float> &before, std::vector<float> &after, std::vector<MaterialId> &materials_after) const {
	auto index = [&](int x, int y, int z) { return ((size_t)(z - rlo.z) * n.y + (y - rlo.y)) * n.x + (x - rlo.x); };
	const int B = blocky_size;
	// Every block (on a grid fixed to the world) the tool changed any point
	// of becomes solid or air whole: solid if the average of its points is
	// (so growth on any of its sides counts the same), with the material of
	// its most solid point. Its points then hold their distance to the
	// block's own faces, which lie half way between its points and the next
	// block's: an exact box, whose density reads as a distance (the repair
	// after this joins it to its neighbours). One value for the whole block,
	// as this used to give, put the faces anywhere in the gap and made flat
	// plateaus with no slope: rays stepped right through thin blocks (seen
	// as flickering ground showing through), and collision, which pushes
	// along the slope, threw bodies about on big blocks.
	// Blocks reaching past the edit box are worked out whole but only
	// written inside it; tools change points well inside it, so that's rare.
	const Vector3i b0(floor_div(lo.x, B), floor_div(lo.y, B), floor_div(lo.z, B));
	const Vector3i b1(floor_div(hi.x, B), floor_div(hi.y, B), floor_div(hi.z, B));
	const Vector3i rhi = rlo + n - Vector3i(1, 1, 1);
	for (int bz = b0.z; bz <= b1.z; bz++) {
		for (int by = b0.y; by <= b1.y; by++) {
			for (int bx = b0.x; bx <= b1.x; bx++) {
				const Vector3i p0(bx * B, by * B, bz * B);
				const Vector3i p1 = p0 + Vector3i(B - 1, B - 1, B - 1);
				if (p0.x < rlo.x || p0.y < rlo.y || p0.z < rlo.z || p1.x > rhi.x || p1.y > rhi.y || p1.z > rhi.z) {
					continue; // not wholly read (only at the very edge of the read box)
				}
				bool changed = false;
				float sum = 0.0f, most_solid = -INFINITY;
				MaterialId material = MAT_STONE;
				for (int z = p0.z; z <= p1.z; z++) {
					for (int y = p0.y; y <= p1.y; y++) {
						for (int x = p0.x; x <= p1.x; x++) {
							const size_t i = index(x, y, z);
							changed |= std::abs(after[i] - before[i]) > 1e-5f;
							sum += after[i];
							if (after[i] > most_solid) {
								most_solid = after[i];
								material = materials_after[i];
							}
						}
					}
				}
				if (!changed) {
					continue;
				}
				const float sign = sum > 0.0f ? 1.0f : -1.0f;
				for (int z = std::max(p0.z, lo.z); z <= std::min(p1.z, hi.z); z++) {
					for (int y = std::max(p0.y, lo.y); y <= std::min(p1.y, hi.y); y++) {
						for (int x = std::max(p0.x, lo.x); x <= std::min(p1.x, hi.x); x++) {
							const size_t i = index(x, y, z);
							const int face = std::min({ x - p0.x, p1.x - x, y - p0.y, p1.y - y, z - p0.z, p1.z - z });
							after[i] = sign * std::min(face + 0.5f, DENSITY_CLAMP);
							materials_after[i] = material;
						}
					}
				}
			}
		}
	}
}

void SculptTerrain::commit_edit(const Vector3i &lo, const Vector3i &hi, const Vector3i &rlo, const Vector3i &n,
		const std::vector<float> &before, const std::vector<float> &after, const std::vector<uint8_t> &brushed, bool p_dither,
		const std::vector<MaterialId> &materials_before, const std::vector<MaterialId> &materials_after) {
	brush_t = std::chrono::steady_clock::now(); // (timing: other tools call this too)
	auto index = [&](int x, int y, int z) { return ((size_t)(z - rlo.z) * n.y + (y - rlo.y)) * n.x + (x - rlo.x); };
	// Quantize to 1/16-voxel steps and find what changed: only chunks with
	// changes are written (and so become edited chunks), and the clipmap is
	// refreshed only around them.
	//   Points the brush changed: rounded, their exact values kept for the
	//   rest of the stroke (if p_dither: stroke_exact), so small changes add
	//   up instead of rounding away.
	//   Points it didn't: left alone unless the repair found the surface
	//   nearer than they say (by more than REPAIR_TOLERANCE: the edit
	//   brought it closer, or an older edit left them wrong) or on their
	//   other side, and then rounded plainly. Re-rounding them with a dither
	//   every stroke would make them drift at random, roughening the
	//   surface around the brush. A value lower than the true distance is
	//   left as it is: it's safe (rays just step more carefully), and the
	//   terrain generator gives those everywhere on purpose; rewriting them
	//   across the whole edit box would leave a crease along its edges.
	const float REPAIR_TOLERANCE = 2.0f * DENSITY_STEP;
	//   One exception: a point that was near a surface the edit took away
	//   (it says the surface is within GHOST_BAND, and the repair finds it
	//   much farther) takes the repaired value. Left alone, the old
	//   surface's skin of near-zero air stays where the ground was, and rays
	//   (which count anything within a few voxels as a hit from afar, see
	//   HIT_LIMIT in terrain_common.gdshaderinc) draw it as specks and
	//   streaks: round a lifted selection, in a box cut, an inset. The
	//   generator's own small underestimates are well inside the margin.
	const float GHOST_BAND = 4.5f;
	auto ghost = [&](float p_before, float p_after) {
		return (p_after > 0.0f) == (p_before > 0.0f) && std::abs(p_before) < GHOST_BAND && std::abs(p_after) > std::abs(p_before) * 1.5f + 0.25f;
	};
	// Only points within reach of what the brush changed (the distances it
	// can affect: up to DENSITY_CLAMP away) may be repaired at all: farther
	// out the repair can only be "correcting" the generator's own estimates,
	// and doing that within the edit box but not beyond it leaves a crease
	// along the box's edges. (A box-shaped dilation of the brushed points.)
	std::vector<uint8_t> reachable = brushed;
	{
		const int R = (int)std::ceil(DENSITY_CLAMP) + 1;
		const int sizes[3] = { n.x, n.y, n.z };
		const size_t strides[3] = { 1, (size_t)n.x, (size_t)n.x * n.y };
		for (int a = 0; a < 3; a++) {
			std::vector<uint8_t> next(reachable.size(), 0);
			const int len = sizes[a];
			const int b = (a + 1) % 3, c = (a + 2) % 3;
			// Every line on its own: the planes of lines side by side.
			WorkerPool::get().run(sizes[c], [&](int j) {
				std::vector<uint8_t> line(len, 0);
				for (int i = 0; i < sizes[b]; i++) {
					const size_t base = (size_t)i * strides[b] + (size_t)j * strides[c];
					// Distance to the nearest marked point along this line, both ways.
					int last = -1000000;
					for (int k = 0; k < len; k++) {
						if (reachable[base + k * strides[a]]) {
							last = k;
						}
						line[k] = k - last <= R;
					}
					last = 1000000;
					for (int k = len - 1; k >= 0; k--) {
						if (reachable[base + k * strides[a]]) {
							last = k;
						}
						next[base + k * strides[a]] = line[k] || last - k <= R;
					}
				}
			});
			reachable.swap(next);
		}
	}
	const Vector3i c0 = VoxelWorld::chunk_of(lo.x, lo.y, lo.z), c1 = VoxelWorld::chunk_of(hi.x, hi.y, hi.z);
	const Vector3i cn = c1 - c0 + Vector3i(1, 1, 1);
	auto chunk_slot = [&](const Vector3i &c) { return ((size_t)(c.z - c0.z) * cn.y + (c.y - c0.y)) * cn.x + (c.x - c0.x); };
	std::vector<uint8_t> chunk_changed((size_t)cn.x * cn.y * cn.z, 0);
	std::vector<int8_t> quantized((size_t)n.x * n.y * n.z);
	Vector3i changed_lo = hi, changed_hi = lo;
	// Brushes (p_dither) keep their exact values for the rest of the stroke
	// (stroke_exact, read back by read_exact()) and round plainly: what a
	// dab leaves short of a whole step the next one carries on from.
	const int CHE = VoxelWorld::CHUNK;
	// The stroke's exact values of each chunk with brushed points, made
	// here first so the loop below can run on worker threads.
	std::vector<std::vector<float> *> exact_of(chunk_changed.size(), nullptr);
	if (p_dither) {
		for (int cz = c0.z; cz <= c1.z; cz++) {
			for (int cy = c0.y; cy <= c1.y; cy++) {
				for (int cx = c0.x; cx <= c1.x; cx++) {
					const Vector3i c(cx, cy, cz);
					bool any = false;
					for (int z = std::max(c.z * CHE, lo.z); z <= std::min(c.z * CHE + CHE - 1, hi.z) && !any; z++) {
						for (int y = std::max(c.y * CHE, lo.y); y <= std::min(c.y * CHE + CHE - 1, hi.y) && !any; y++) {
							for (int x = std::max(c.x * CHE, lo.x); x <= std::min(c.x * CHE + CHE - 1, hi.x) && !any; x++) {
								any = brushed[index(x, y, z)] != 0;
							}
						}
					}
					if (!any) {
						continue;
					}
					auto [it, made] = stroke_exact.try_emplace(world.wrap_chunk(c));
					if (made) {
						it->second.assign(VoxelWorld::CHUNK_POINTS, NAN);
					}
					exact_of[chunk_slot(c)] = &it->second;
				}
			}
		}
	}
	// A slice of z per task, each with its own changed chunks and box.
	const int slices = hi.z - lo.z + 1;
	std::vector<std::vector<uint8_t>> slice_changed(slices);
	std::vector<std::pair<Vector3i, Vector3i>> slice_box(slices, { hi, lo });
	WorkerPool::get().run(slices, [&](int k) {
		const int z = lo.z + k;
		std::vector<uint8_t> &changed = slice_changed[k];
		changed.assign(chunk_changed.size(), 0);
		Vector3i &box_lo = slice_box[k].first, &box_hi = slice_box[k].second;
		for (int y = lo.y; y <= hi.y; y++) {
			for (int x = lo.x; x <= hi.x; x++) {
				const size_t i = index(x, y, z);
				float steps;
				if (brushed[i]) {
					steps = std::nearbyint(after[i] * 16.0f);
					if (p_dither) {
						const Vector3i c = VoxelWorld::chunk_of(x, y, z);
						std::vector<float> &exact = *exact_of[chunk_slot(c)];
						exact[((size_t)(z - c.z * CHE) * CHE + (y - c.y * CHE)) * CHE + (x - c.x * CHE)] = std::clamp(after[i], -DENSITY_CLAMP, DENSITY_CLAMP);
					}
				} else if (reachable[i] && ((after[i] > 0.0f) != (before[i] > 0.0f) || std::abs(after[i]) < std::abs(before[i]) - REPAIR_TOLERANCE || ghost(before[i], after[i]))) {
					steps = std::nearbyint(after[i] * 16.0f);
				} else {
					steps = std::nearbyint(before[i] * 16.0f);
				}
				const int8_t q = (int8_t)std::clamp(steps, (float)-DENSITY_LIMIT, (float)DENSITY_LIMIT);
				quantized[i] = q;
				if (q != (int8_t)std::lround(before[i] * 16.0f) || materials_after[i] != materials_before[i]) {
					changed[chunk_slot(VoxelWorld::chunk_of(x, y, z))] = 1;
					box_lo = Vector3i(std::min(box_lo.x, x), std::min(box_lo.y, y), std::min(box_lo.z, z));
					box_hi = Vector3i(std::max(box_hi.x, x), std::max(box_hi.y, y), std::max(box_hi.z, z));
				}
			}
		}
	});
	for (int k = 0; k < slices; k++) {
		for (size_t c = 0; c < chunk_changed.size(); c++) {
			chunk_changed[c] |= slice_changed[k][c];
		}
		const auto &[box_lo, box_hi] = slice_box[k];
		if (box_lo.x <= box_hi.x) {
			changed_lo = Vector3i(std::min(changed_lo.x, box_lo.x), std::min(changed_lo.y, box_lo.y), std::min(changed_lo.z, box_lo.z));
			changed_hi = Vector3i(std::max(changed_hi.x, box_hi.x), std::max(changed_hi.y, box_hi.y), std::max(changed_hi.z, box_hi.z));
		}
	}
	brush_strokes++;
	if (changed_lo.x > changed_hi.x) {
		return; // nothing moved by a whole step
	}
	const int CH = VoxelWorld::CHUNK;
	std::vector<Vector3i> created;
	std::vector<Vector3i> mip_chunks;
	for (int cz = c0.z; cz <= c1.z; cz++) {
		for (int cy = c0.y; cy <= c1.y; cy++) {
			for (int cx = c0.x; cx <= c1.x; cx++) {
				const Vector3i c(cx, cy, cz);
				if (!chunk_changed[chunk_slot(c)]) {
					continue;
				}
				const bool was_edited = world.chunk_edited(c);
				const VoxelWorld::ChunkData data = world.edit_chunk(c);
				if (data.density == nullptr) {
					continue; // beyond the world's top or bottom
				}
				if (!was_edited) {
					created.push_back(c);
				}
				record_chunk(c, data);
				Vector3i a, b;
				for (int k = 0; k < 3; k++) {
					a[k] = std::max(c[k] * CH, lo[k]);
					b[k] = std::min(c[k] * CH + CH - 1, hi[k]);
				}
				for (int z = a.z; z <= b.z; z++) {
					for (int y = a.y; y <= b.y; y++) {
						for (int x = a.x; x <= b.x; x++) {
							const size_t at = ((size_t)(z - c.z * CH) * CH + (y - c.y * CH)) * CH + (x - c.x * CH);
							data.density[at] = quantized[index(x, y, z)];
							data.material[at] = materials_after[index(x, y, z)];
						}
					}
				}
				mip_chunks.push_back(c);
			}
		}
	}
	// Each chunk's mips from its own points only: side by side.
	WorkerPool::get().run((int)mip_chunks.size(), [&](int i) {
		world.update_mips(mip_chunks[i]);
	});
	brush_lap(BRUSH_T_WRITE);
	clipmap.refresh(world, changed_lo, changed_hi);
	brush_lap(BRUSH_T_REFRESH);
	mark_edited(changed_lo, changed_hi);
	brush_lap(BRUSH_T_MARK);
	// A newly edited chunk's coarse levels now come from its mips rather
	// than the generator: refresh it whole, once.
	const int CHUNK_LAST = VoxelWorld::CHUNK - 1;
	for (const Vector3i &c : created) {
		clipmap.refresh(world, c * VoxelWorld::CHUNK, c * VoxelWorld::CHUNK + Vector3i(CHUNK_LAST, CHUNK_LAST, CHUNK_LAST));
	}
	brush_lap(BRUSH_T_REFRESH);
}

// --- Brush dabs on the GPU ---------------------------------------------------------

bool SculptTerrain::gpu_dab(const ClipGpu::Dab &p_dab) {
	// Not with a selection or blocks (done here: see mask_to_selection(),
	// snap_to_blocks()), and only where level 0 holds all it reads.
	if (!gpu_brushes || !clip_gpu.is_ready() || has_selection() || blocky_size >= 2 || clipmap.get_level_count() == 0) {
		return false;
	}
	const Vector3i rn = p_dab.read_hi - p_dab.read_lo + Vector3i(1, 1, 1);
	if (rn.x > ClipGpu::MAX_DAB_SIDE || rn.y > ClipGpu::MAX_DAB_SIDE || rn.z > ClipGpu::MAX_DAB_SIDE || !clipmap.holds(0, p_dab.read_lo, p_dab.read_hi) ||
			(p_dab.mode == BRUSH_CLONE && !clipmap.holds(0, p_dab.read_lo + p_dab.clone_shift, p_dab.read_hi + p_dab.clone_shift))) {
		return false;
	}
	// What it reads must be up on the GPU.
	upload_finest_now(p_dab.read_lo, p_dab.read_hi);
	if (p_dab.mode == BRUSH_CLONE) {
		upload_finest_now(p_dab.read_lo + p_dab.clone_shift, p_dab.read_hi + p_dab.clone_shift);
	}
	if (!clip_gpu.queue_dab(p_dab)) {
		return false;
	}
	gpu_queued.emplace_back(p_dab.lo, p_dab.hi);
	gpu_dab_count++;
	brush_lap(BRUSH_T_BRUSH);
	return true;
}

void SculptTerrain::upload_finest_now(const Vector3i &p_lo, const Vector3i &p_hi) {
	Clipmap::Level &level = clipmap.level(0);
	const int nb = clipmap.get_blocks(), B = Clipmap::BLOCK;
	if (level.block_dirty.size() != (size_t)nb * nb * nb) {
		return;
	}
	std::vector<int> marked;
	for (int z = floor_div(p_lo.z, B); z <= floor_div(p_hi.z, B); z++) {
		for (int y = floor_div(p_lo.y, B); y <= floor_div(p_hi.y, B); y++) {
			for (int x = floor_div(p_lo.x, B); x <= floor_div(p_hi.x, B); x++) {
				const int index = (int)clipmap.block_index(Vector3i(Clipmap::wrap_storage(x, nb), Clipmap::wrap_storage(y, nb), Clipmap::wrap_storage(z, nb)));
				if (level.block_dirty[index] != 0) {
					marked.push_back(index);
				}
			}
		}
	}
	if (marked.empty()) {
		return;
	}
	// (Over a dab not taken in yet: take it in first, see upload_level().)
	if (!gpu_batches.empty() || !gpu_queued.empty()) {
		std::vector<uint8_t> mask(level.block_dirty.size(), 0);
		for (int index : marked) {
			mask[index] = 1;
		}
		if (gpu_dabs_touch(mask)) {
			finish_gpu_edits();
		}
	}
	queue_level_blocks(0, marked);
}

bool SculptTerrain::gpu_dabs_touch(const std::vector<uint8_t> &p_blocks) const {
	const int nb = clipmap.get_blocks(), B = Clipmap::BLOCK;
	auto touches = [&](const std::pair<Vector3i, Vector3i> &p_box) {
		for (int z = floor_div(p_box.first.z, B); z <= floor_div(p_box.second.z, B); z++) {
			for (int y = floor_div(p_box.first.y, B); y <= floor_div(p_box.second.y, B); y++) {
				for (int x = floor_div(p_box.first.x, B); x <= floor_div(p_box.second.x, B); x++) {
					if (p_blocks[clipmap.block_index(Vector3i(Clipmap::wrap_storage(x, nb), Clipmap::wrap_storage(y, nb), Clipmap::wrap_storage(z, nb)))]) {
						return true;
					}
				}
			}
		}
		return false;
	};
	for (const GpuBatch &batch : gpu_batches) {
		for (const auto &box : batch.boxes) {
			if (touches(box)) {
				return true;
			}
		}
	}
	for (const auto &box : gpu_queued) {
		if (touches(box)) {
			return true;
		}
	}
	return false;
}

void SculptTerrain::flush_gpu() {
	clip_gpu.flush();
	if (gpu_queued.empty()) {
		return;
	}
	GpuBatch batch;
	batch.id = next_gpu_batch++;
	batch.boxes = std::move(gpu_queued);
	gpu_queued.clear();
	batch.buffer = clip_gpu.read_results(callable_mp(this, &SculptTerrain::gpu_results).bind(batch.id));
	if (!batch.buffer.is_valid()) {
		return; // (the GPU couldn't run them: they never happened)
	}
	gpu_batches.push_back(std::move(batch));
}

void SculptTerrain::gpu_results(const PackedByteArray &p_data, int64_t p_batch) {
	for (GpuBatch &batch : gpu_batches) {
		if (batch.id == p_batch && !batch.arrived) {
			batch.data = p_data;
			batch.arrived = true;
		}
	}
}

// Frames a brush batch's results may take to come back before they're
// waited for (see take_gpu_results()).
static constexpr int GPU_RESULT_FRAMES = 8;

void SculptTerrain::take_gpu_results(bool p_wait) {
	if (p_wait && !gpu_queued.empty()) {
		flush_gpu();
	}
	while (!gpu_batches.empty()) {
		GpuBatch &batch = gpu_batches.front();
		if (!batch.arrived) {
			// The async read's callback normally comes a few frames later;
			// sometimes it never does (seen with one dab a frame: a stroke's
			// last dabs never reached the world, so the water and physics
			// didn't see them until the next stroke). Past a few frames,
			// wait for it instead.
			if (!p_wait && ++batch.waited <= GPU_RESULT_FRAMES) {
				break;
			}
			if (!p_wait) {
				gpu_late_reads++;
			}
			batch.data = clip_gpu.read_results_now(batch.buffer);
			batch.arrived = true;
		}
		const uint32_t *data = (const uint32_t *)batch.data.ptr();
		int64_t at = 0;
		for (const auto &[lo, hi] : batch.boxes) {
			const Vector3i n = hi - lo + Vector3i(1, 1, 1);
			const int64_t count = (int64_t)n.x * n.y * n.z;
			if ((at + count) * 4 > batch.data.size()) {
				ERR_PRINT("SculptTerrain: a brush dab's results are missing.");
				break;
			}
			commit_gpu_dab(lo, hi, data + at);
			at += count;
		}
		clip_gpu.free_results(batch.buffer);
		gpu_batches.pop_front();
	}
	if (stroke_ending && gpu_batches.empty() && gpu_queued.empty()) {
		end_stroke();
	}
}

void SculptTerrain::commit_gpu_dab(const Vector3i &p_lo, const Vector3i &p_hi, const uint32_t *p_data) {
	const int CH = VoxelWorld::CHUNK;
	const Vector3i n = p_hi - p_lo + Vector3i(1, 1, 1);
	auto at = [&](int x, int y, int z) { return p_data[((size_t)(z - p_lo.z) * n.y + (y - p_lo.y)) * n.x + (x - p_lo.x)]; };
	const uint32_t CHANGED = 1u << 24;
	// What it reports changed, and also where the world here (the CPU's)
	// is on the other side of the surface from what the GPU has: the GPU's
	// level 0 can differ from the world (generated there, not here), and a
	// dab that leaves such a point as the GPU had it reports no change, so
	// the world kept ground the screen didn't show, or lacked ground it did
	// (water ran through sculpted walls; physics fell through them).
	auto take = [&](int x, int y, int z, uint32_t v) {
		if (v & CHANGED) {
			return true;
		}
		const int q = (int)(v & 0xFF) - 128;
		return (q > 0) != (world.point(x, y, z) > 0);
	};
	const Vector3i c0 = VoxelWorld::chunk_of(p_lo.x, p_lo.y, p_lo.z), c1 = VoxelWorld::chunk_of(p_hi.x, p_hi.y, p_hi.z);
	Vector3i changed_lo = p_hi, changed_hi = p_lo;
	std::vector<Vector3i> created, mip_chunks;
	for (int cz = c0.z; cz <= c1.z; cz++) {
		for (int cy = c0.y; cy <= c1.y; cy++) {
			for (int cx = c0.x; cx <= c1.x; cx++) {
				const Vector3i c(cx, cy, cz);
				Vector3i a, b;
				for (int k = 0; k < 3; k++) {
					a[k] = std::max(c[k] * CH, p_lo[k]);
					b[k] = std::min(c[k] * CH + CH - 1, p_hi[k]);
				}
				bool any = false;
				for (int z = a.z; z <= b.z && !any; z++) {
					for (int y = a.y; y <= b.y && !any; y++) {
						for (int x = a.x; x <= b.x && !any; x++) {
							any = take(x, y, z, at(x, y, z));
						}
					}
				}
				if (!any) {
					continue;
				}
				const bool was_edited = world.chunk_edited(c);
				const VoxelWorld::ChunkData data = world.edit_chunk(c);
				if (data.density == nullptr) {
					continue; // beyond the world's top or bottom
				}
				if (!was_edited) {
					created.push_back(c);
				}
				record_chunk(c, data);
				for (int z = a.z; z <= b.z; z++) {
					for (int y = a.y; y <= b.y; y++) {
						for (int x = a.x; x <= b.x; x++) {
							const uint32_t v = at(x, y, z);
							if (!take(x, y, z, v)) {
								continue;
							}
							const size_t i = ((size_t)(z - c.z * CH) * CH + (y - c.y * CH)) * CH + (x - c.x * CH);
							data.density[i] = (int8_t)((int)(v & 0xFF) - 128);
							// The GPU has render_bytes(): the material only if
							// that changed (an id it can't show stays as it was).
							const uint8_t g = (uint8_t)(v >> 8), bb = (uint8_t)(v >> 16);
							uint8_t now[2];
							render_bytes(data.material[i], now);
							if (now[0] != g || now[1] != bb) {
								data.material[i] = (g & 0x80) ? (MaterialId)(MATERIAL_COLOR_BIT | (g & 0x7F) << 8 | bb) : (MaterialId)g; // (a block: its layer, render_layer())
							}
							changed_lo = changed_lo.min(Vector3i(x, y, z));
							changed_hi = changed_hi.max(Vector3i(x, y, z));
						}
					}
				}
				mip_chunks.push_back(c);
			}
		}
	}
	if (mip_chunks.empty()) {
		return;
	}
	WorkerPool::get().run((int)mip_chunks.size(), [&](int i) {
		world.update_mips(mip_chunks[i]);
	});
	// Level 0's GPU copy has it (and maybe later dabs too): only the rest.
	clipmap.refresh(world, changed_lo, changed_hi, false);
	mark_edited(changed_lo, changed_hi);
	const int CHUNK_LAST = CH - 1;
	for (const Vector3i &c : created) {
		clipmap.refresh(world, c * CH, c * CH + Vector3i(CHUNK_LAST, CHUNK_LAST, CHUNK_LAST), false);
	}
}

// --- Grab and snake hook ----------------------------------------------------------

void SculptTerrain::record_chunk(const Vector3i &p_unwrapped_chunk, const VoxelWorld::ChunkData &p_data) {
	// By the chunk itself, not where in which repeat of the world it was
	// touched (symmetry copies can reach the same one twice).
	const Vector3i p_chunk = world.wrap_chunk(p_unwrapped_chunk);
	if (recording.index.count(p_chunk)) {
		return; // already holds how it was before this stroke
	}
	recording.index[p_chunk] = recording.chunks.size();
	const int N = VoxelWorld::CHUNK_POINTS;
	recording.chunks.push_back({ p_chunk, std::vector<int8_t>(p_data.density, p_data.density + N), std::vector<MaterialId>(p_data.material, p_data.material + N) });
}

void SculptTerrain::begin_stroke() {
	finish_gpu_edits(); // (the last stroke ends whole first)
	end_stroke();
	clip_gpu.begin_stroke();
	stroke_exact.clear();
	brush_options().stroke_serial++;
}

void SculptTerrain::end_stroke() {
	if (stroke_held) {
		stroke_ending = false;
		return;
	}
	if (!gpu_batches.empty() || !gpu_queued.empty()) {
		// Its last dabs are still on the GPU: it ends once they're in
		// (take_gpu_results()), rather than waiting for them here.
		stroke_ending = true;
		return;
	}
	stroke_ending = false;
	stroke_coverage.clear();
	stroke_exact.clear();
	if (recording.chunks.empty()) {
		return;
	}
	undo_serial++;
	recording.index.clear();
	finish_step(recording);
	if (recording.chunks.empty()) {
		return; // it changed nothing in the end
	}
	undo_bytes += recording.bytes();
	undo_stack.push_back(std::move(recording));
	recording = UndoStep();
	for (const UndoStep &step : redo_stack) {
		undo_bytes -= step.bytes();
	}
	redo_stack.clear();
	// Forget the oldest strokes past the limits (always keeping the newest).
	size_t drop = 0;
	while (undo_stack.size() - drop > 1 && (undo_stack.size() - drop > (size_t)MAX_UNDO_STEPS || undo_bytes > MAX_UNDO_BYTES)) {
		undo_bytes -= undo_stack[drop].bytes();
		drop++;
	}
	undo_stack.erase(undo_stack.begin(), undo_stack.begin() + drop);
}

void SculptTerrain::finish_step(UndoStep &r_step) {
	std::vector<int8_t> density;
	std::vector<MaterialId> materials;
	std::vector<UndoChunk> kept;
	for (UndoChunk &c : r_step.chunks) {
		if (!world.read_chunk(c.chunk, density, materials)) {
			continue;
		}
		for (int i = 0; i < VoxelWorld::CHUNK_POINTS; i++) {
			if (density[i] != c.density[i] || materials[i] != c.materials[i]) {
				c.points.push_back((uint16_t)i);
				c.density_before.push_back(c.density[i]);
				c.material_before.push_back(c.materials[i]);
				c.density_after.push_back(density[i]);
				c.material_after.push_back(materials[i]);
			}
		}
		c.density = std::vector<int8_t>();
		c.materials = std::vector<MaterialId>();
		if (!c.points.empty()) {
			kept.push_back(std::move(c));
		}
	}
	r_step.chunks = std::move(kept);
}

void SculptTerrain::swap_step(UndoStep &r_step, bool p_undo) {
	const int CH = VoxelWorld::CHUNK;
	for (UndoChunk &saved : r_step.chunks) {
		const VoxelWorld::ChunkData current = world.edit_chunk(saved.chunk);
		if (current.density == nullptr) {
			continue;
		}
		// Only points still as the stroke left them (undo) / as they were
		// before it (redo): anything changed since stays.
		const std::vector<int8_t> &from_d = p_undo ? saved.density_after : saved.density_before;
		const std::vector<MaterialId> &from_m = p_undo ? saved.material_after : saved.material_before;
		const std::vector<int8_t> &to_d = p_undo ? saved.density_before : saved.density_after;
		const std::vector<MaterialId> &to_m = p_undo ? saved.material_before : saved.material_after;
		for (size_t k = 0; k < saved.points.size(); k++) {
			const uint16_t i = saved.points[k];
			if (current.density[i] == from_d[k] && current.material[i] == from_m[k]) {
				current.density[i] = to_d[k];
				current.material[i] = to_m[k];
			}
		}
		world.update_mips(saved.chunk);
		clipmap.refresh(world, saved.chunk * CH, saved.chunk * CH + Vector3i(CH - 1, CH - 1, CH - 1));
		mark_edited(saved.chunk * CH, saved.chunk * CH + Vector3i(CH - 1, CH - 1, CH - 1));
	}
}

bool SculptTerrain::undo() {
	finish_gpu_edits();
	end_stroke();
	if (undo_stack.empty()) {
		return false;
	}
	UndoStep step = std::move(undo_stack.back());
	undo_stack.pop_back();
	swap_step(step, true);
	redo_stack.push_back(std::move(step));
	return true;
}

bool SculptTerrain::redo() {
	finish_gpu_edits();
	end_stroke();
	if (redo_stack.empty()) {
		return false;
	}
	UndoStep step = std::move(redo_stack.back());
	redo_stack.pop_back();
	swap_step(step, false);
	undo_stack.push_back(std::move(step));
	return true;
}

void SculptTerrain::begin_grab() {
	grab_snapshot.clear();
	grab_has_box = false;
	grab_gpu = GRAB_UNDECIDED;
}

void SculptTerrain::end_grab() {
	grab_snapshot.clear();
	grab_has_box = false;
	grab_gpu = GRAB_UNDECIDED;
}

void SculptTerrain::capture_snapshot(const Vector3i &p_min, const Vector3i &p_max) {
	const int C = VoxelWorld::CHUNK;
	const Vector3i c0 = VoxelWorld::chunk_of(p_min.x, p_min.y, p_min.z), c1 = VoxelWorld::chunk_of(p_max.x, p_max.y, p_max.z);
	for (int z = c0.z; z <= c1.z; z++) {
		for (int y = c0.y; y <= c1.y; y++) {
			for (int x = c0.x; x <= c1.x; x++) {
				const Vector3i c(x, y, z);
				if (grab_snapshot.count(c)) {
					continue;
				}
				SnapshotChunk &saved = grab_snapshot[c];
				saved.density.resize((size_t)C * C * C);
				saved.materials.resize((size_t)C * C * C);
				world.read_points(c * C, c * C + Vector3i(C - 1, C - 1, C - 1), saved.density.data(), worker_count(), saved.materials.data());
			}
		}
	}
}

float SculptTerrain::snapshot_point(int x, int y, int z) const {
	const int C = VoxelWorld::CHUNK;
	const Vector3i c = VoxelWorld::chunk_of(x, y, z);
	auto it = grab_snapshot.find(c);
	if (it == grab_snapshot.end()) {
		return -DENSITY_CLAMP; // not captured: never reached by this grab
	}
	return it->second.density[((size_t)(z - c.z * C) * C + (y - c.y * C)) * C + (x - c.x * C)];
}

MaterialId SculptTerrain::snapshot_material(int x, int y, int z) const {
	const int C = VoxelWorld::CHUNK;
	const Vector3i c = VoxelWorld::chunk_of(x, y, z);
	auto it = grab_snapshot.find(c);
	if (it == grab_snapshot.end()) {
		return MAT_STONE;
	}
	return it->second.materials[((size_t)(z - c.z * C) * C + (y - c.y * C)) * C + (x - c.x * C)];
}

void SculptTerrain::read_snapshot(const Vector3i &p_lo, const Vector3i &p_hi, std::vector<float> &r_values, std::vector<MaterialId> &r_materials) const {
	const int CH = VoxelWorld::CHUNK;
	const Vector3i n = p_hi - p_lo + Vector3i(1, 1, 1);
	r_values.assign((size_t)n.x * n.y * n.z, -DENSITY_CLAMP);
	r_materials.assign(r_values.size(), MAT_STONE);
	const Vector3i c0 = VoxelWorld::chunk_of(p_lo.x, p_lo.y, p_lo.z), c1 = VoxelWorld::chunk_of(p_hi.x, p_hi.y, p_hi.z);
	for (int cz = c0.z; cz <= c1.z; cz++) {
		for (int cy = c0.y; cy <= c1.y; cy++) {
			for (int cx = c0.x; cx <= c1.x; cx++) {
				auto it = grab_snapshot.find(Vector3i(cx, cy, cz));
				if (it == grab_snapshot.end()) {
					continue;
				}
				const SnapshotChunk &chunk = it->second;
				const Vector3i base(cx * CH, cy * CH, cz * CH);
				const Vector3i a = base.max(p_lo), b = (base + Vector3i(CH - 1, CH - 1, CH - 1)).min(p_hi);
				for (int z = a.z; z <= b.z; z++) {
					for (int y = a.y; y <= b.y; y++) {
						const size_t from = ((size_t)(z - base.z) * CH + (y - base.y)) * CH + (a.x - base.x);
						const size_t to = ((size_t)(z - p_lo.z) * n.y + (y - p_lo.y)) * n.x + (a.x - p_lo.x);
						std::memcpy(&r_values[to], &chunk.density[from], sizeof(float) * (b.x - a.x + 1));
						std::memcpy(&r_materials[to], &chunk.materials[from], sizeof(MaterialId) * (b.x - a.x + 1));
					}
				}
			}
		}
	}
}

void SculptTerrain::warp(const PackedVector3Array &p_centers, const PackedVector3Array &p_deltas, double p_radius, bool p_grab) {
	ERR_FAIL_COND_MSG(!opened, "SculptTerrain: call open_world() first.");
	brush_t = std::chrono::steady_clock::now();
	const int count = (int)std::min(p_centers.size(), p_deltas.size());
	if (count == 0 || p_radius <= 0.0) {
		return;
	}
	const float r = (float)p_radius, C = DENSITY_CLAMP;
	const int margin = (int)std::ceil(C) + 1;
	std::vector<Vector3> centers(count), deltas(count);
	for (int i = 0; i < count; i++) {
		centers[i] = p_centers[i];
		deltas[i] = p_deltas[i];
		// A snake hook reads the current values around it, so one step can
		// only reach as far as the margin read around the box.
		if (!p_grab && deltas[i].length() > margin - 1.0f) {
			deltas[i] = deltas[i].normalized() * (margin - 1.0f);
		}
	}
	// The box rewritten: around each centre (for a grab, both where the
	// grabbed material started and where it is now). A grab also rewrites
	// last frame's box, so what it no longer covers goes back to how it was.
	Vector3i lo(INT32_MAX, INT32_MAX, INT32_MAX), hi(INT32_MIN, INT32_MIN, INT32_MIN);
	for (int i = 0; i < count; i++) {
		for (int a = 0; a < 3; a++) {
			const float a0 = centers[i][a], a1 = p_grab ? centers[i][a] + deltas[i][a] : a0;
			lo[a] = std::min(lo[a], (int)std::floor(std::min(a0, a1) - r - 1.0f));
			hi[a] = std::max(hi[a], (int)std::ceil(std::max(a0, a1) + r + 1.0f));
		}
	}
	// (This frame's own box: what it changes lies in it. Last frame's is
	// rewritten too, so what it no longer covers goes back to how it was;
	// anything before that, last frame put back already.)
	const Vector3i own_lo = lo, own_hi = hi;
	if (p_grab && grab_has_box) {
		for (int a = 0; a < 3; a++) {
			lo[a] = std::min(lo[a], grab_lo[a]);
			hi[a] = std::max(hi[a], grab_hi[a]);
		}
	}
	const Vector3i rlo = lo - Vector3i(margin, margin, margin), rhi = hi + Vector3i(margin, margin, margin);
	// A grab with no symmetry copies on the GPU, as the brushes are (from
	// the stroke's start values there): decided on its first frame and kept
	// to, as the two take what they move from differently. A frame the GPU
	// can't take then (a box too big, out of its reach) waits.
	if (p_grab && grab_gpu != GRAB_ON_CPU) {
		ClipGpu::Dab dab;
		dab.mode = BRUSH_GRAB;
		dab.center = centers[0];
		dab.radius = r;
		dab.lo = lo;
		dab.hi = hi;
		dab.read_lo = rlo;
		dab.read_hi = rhi;
		dab.falloff = brush_options().falloff;
		dab.shape = brush_options().shape;
		dab.plane_normal = deltas[0];
		dab.lay_flags = (brush_options().shape_with_material ? 1 : 0) | (brush_options().keep_materials ? 2 : 0);
		if (brush_options().material >= 0) {
			uint8_t bytes[2];
			render_bytes((MaterialId)brush_options().material, bytes);
			dab.material = bytes[0] | bytes[1] << 8;
		}
		const bool on_gpu = count == 1 && gpu_dab(dab);
		if (on_gpu || grab_gpu == GRAB_ON_GPU) {
			grab_gpu = GRAB_ON_GPU;
			if (on_gpu) {
				grab_lo = own_lo;
				grab_hi = own_hi;
				grab_has_box = true;
			}
			return;
		}
		grab_gpu = GRAB_ON_CPU;
	}
	finish_gpu_edits();
	const Vector3i n = rhi - rlo + Vector3i(1, 1, 1);
	auto index = [&](int x, int y, int z) { return ((size_t)(z - rlo.z) * n.y + (y - rlo.y)) * n.x + (x - rlo.x); };
	std::vector<float> before((size_t)n.x * n.y * n.z);
	std::vector<MaterialId> materials_before(before.size());
	world.read_points(rlo, rhi, before.data(), worker_count(), materials_before.data());

	if (p_grab) {
		// Everything a grab reads comes from how the terrain was when it
		// started: capture it before this frame's writes. Anything earlier
		// frames wrote lies in boxes already captured. (What lands on a
		// point comes from within the brush of where a copy's grab began,
		// inside the box: each copy is solved on its own.)
		capture_snapshot(rlo, rhi);
	}
	// A grab's snapshot over the read box, read once: every value it takes
	// comes from within the brush of a centre, inside it (anything outside,
	// from the snapshot itself).
	std::vector<float> snap;
	std::vector<MaterialId> snap_materials;
	if (p_grab) {
		read_snapshot(rlo, rhi, snap, snap_materials);
	}
	auto in_box = [&](int x, int y, int z) {
		return x >= rlo.x && y >= rlo.y && z >= rlo.z && x <= rhi.x && y <= rhi.y && z <= rhi.z;
	};
	auto snap_point = [&](int x, int y, int z) -> float {
		return in_box(x, y, z) ? snap[index(x, y, z)] : snapshot_point(x, y, z);
	};
	// The brush's weight at an offset from its middle (the falloff and
	// shape settings).
	auto weight = [&](const Vector3 &d) { return brush_falloff(brush_distance(d) / r); };
	const float cull = brush_options().shape == BRUSH_SHAPE_CUBE ? r * 1.7321f : r;
	auto source = [&](const Vector3 &q) -> float {
		// Trilinear, from the snapshot (grab) or the values just read (snake).
		const float fx = std::floor(q.x), fy = std::floor(q.y), fz = std::floor(q.z);
		const int x = (int)fx, y = (int)fy, z = (int)fz;
		const float tx = q.x - fx, ty = q.y - fy, tz = q.z - fz;
		float c[8];
		for (int k = 0; k < 8; k++) {
			const int px = x + (k & 1), py = y + ((k >> 1) & 1), pz = z + ((k >> 2) & 1);
			if (p_grab) {
				c[k] = snap_point(px, py, pz);
			} else {
				const int cx = std::clamp(px, rlo.x, rhi.x), cy = std::clamp(py, rlo.y, rhi.y), cz = std::clamp(pz, rlo.z, rhi.z);
				c[k] = before[index(cx, cy, cz)];
			}
		}
		auto lerp = [](float a, float b, float t) { return a + (b - a) * t; };
		return lerp(lerp(lerp(c[0], c[1], tx), lerp(c[2], c[3], tx), ty), lerp(lerp(c[4], c[5], tx), lerp(c[6], c[7], tx), ty), tz);
	};

	// Material moves with the terrain: from where the value came from.
	const Vector3i anywhere(INT32_MIN / 2, INT32_MIN / 2, INT32_MIN / 2);
	auto source_material = [&](const Vector3 &q) -> MaterialId {
		if (p_grab) {
			return solid_material_near(q, anywhere, -anywhere, snap_point, [&](int x, int y, int z) {
				return in_box(x, y, z) ? snap_materials[index(x, y, z)] : snapshot_material(x, y, z);
			});
		}
		return solid_material_near(q, rlo, rhi, [&](int x, int y, int z) { return before[index(x, y, z)]; },
				[&](int x, int y, int z) { return materials_before[index(x, y, z)]; });
	};
	// Building with the brush's material (BrushOptions::shape_with_material):
	// what the move raised above how it was (a grab: when it began) takes it.
	const BrushOptions &options = brush_options();
	const bool shape_lays = options.shape_with_material && options.material >= 0;
	const MaterialId paint = (MaterialId)std::max(options.material, 0);
	auto lays = [&](float v, float a) { return shape_lays && a > v + 1e-4f && a > -2.0f && (!options.keep_materials || v <= 0.0f); };

	brush_lap(BRUSH_T_READ);
	std::vector<float> after = before;
	std::vector<MaterialId> materials_after = materials_before;
	std::vector<uint8_t> needs_material; // (snake hook: see spread_materials())
	if (!p_grab) {
		needs_material.assign(after.size(), 0);
	}
	// Each z slice on its own thread (a big grab rewrites millions of points).
	const int slices = hi.z - lo.z + 1;
	if (p_grab) {
		// Grab, as Blender's: material at x moves to x + delta * falloff(|x -
		// centre| / r), centre being where the grab began. Each point p looks
		// for the x that lands on it: x = p - delta * s with
		//   s = falloff(|p - delta * s - centre| / r),
		// which has a root in [0, 1] (the left side minus the right goes from
		// <= 0 to >= 0). Where the move folds material over itself there are
		// several; the most solid wins, so stretched necks stay filled.
		// Each symmetry copy is solved on its own; a point moved by none of
		// them keeps its original value.
		const int SCAN = 12;
		WorkerPool::get().run(slices, [&](int slice) {
			const int z = lo.z + slice;
			for (int y = lo.y; y <= hi.y; y++) {
				for (int x = lo.x; x <= hi.x; x++) {
					const Vector3 p((float)x, (float)y, (float)z);
					// Each copy that moves p offers the most solid of its own
					// roots; the most solid of those wins (where copies
					// overlap). A copy that doesn't move p offers nothing: its
					// "stays put" mustn't win over another copy's move (with
					// symmetry, pulling inward left the solid where it was).
					bool moved = false;
					float value = -INFINITY;
					Vector3 from = p; // where the winning value came from
					for (int c = 0; c < count; c++) {
						const Vector3 &centre = centers[c], &delta = deltas[c];
						// Only material within r of the moved centre's path
						// can reach p; otherwise s = 0 is the only root.
						const float dd = delta.length_squared();
						const float t = dd > 0.0f ? std::clamp((p - centre).dot(delta) / dd, 0.0f, 1.0f) : 0.0f;
						if ((p - centre - delta * t).length_squared() >= cull * cull) {
							continue;
						}
						auto h = [&](float s) { return weight(p - delta * s - centre) - s; };
						float s0 = 0.0f, h0 = h(0.0f);
						bool copy_moves = false;
						float copy_value = -INFINITY;
						Vector3 copy_from = p;
						if (h0 <= 0.0f) {
							// s = 0 is a root: the point's own material stays,
							// unless more solid material lands on it.
							copy_value = source(p);
						}
						for (int k = 1; k <= SCAN; k++) {
							const float s1 = (float)k / SCAN, h1 = h(s1);
							if ((h0 > 0.0f) != (h1 > 0.0f)) {
								float a = s0, b = s1;
								for (int it = 0; it < 8; it++) {
									const float m = (a + b) * 0.5f;
									((h(m) > 0.0f) == (h0 > 0.0f) ? a : b) = m;
								}
								const Vector3 q = p - delta * ((a + b) * 0.5f);
								const float v = source(q);
								if (v > copy_value) {
									copy_value = v;
									copy_from = q;
								}
								copy_moves = true;
							}
							s0 = s1;
							h0 = h1;
						}
						if (copy_moves && copy_value > value) {
							value = copy_value;
							from = copy_from;
							moved = true;
						}
					}
					const float start = snap_point(x, y, z);
					after[index(x, y, z)] = moved ? value : start;
					materials_after[index(x, y, z)] = lays(start, after[index(x, y, z)]) ? paint : source_material(from);
				}
			}
		});
	} else {
		// Snake hook: each point takes the value from a step behind it,
		// weighted by its closeness to the brush's new position, so material
		// near the brush follows it. Stretching thins a volume, so a capsule
		// of 40% of the radius along the step keeps the tendril's thickness.
		const float thickness = 0.4f * r;
		WorkerPool::get().run(slices, [&](int slice) {
			const int z = lo.z + slice;
			for (int y = lo.y; y <= hi.y; y++) {
				for (int x = lo.x; x <= hi.x; x++) {
					const Vector3 p((float)x, (float)y, (float)z);
					Vector3 displacement;
					float capsule = -C;
					for (int i = 0; i < count; i++) {
						displacement += deltas[i] * weight(p - centers[i]);
						const Vector3 a = centers[i] - deltas[i], ab = deltas[i];
						const float t = ab.length_squared() > 0.0f ? std::clamp((p - a).dot(ab) / ab.length_squared(), 0.0f, 1.0f) : 0.0f;
						capsule = std::max(capsule, thickness - (p - (a + ab * t)).length());
					}
					if (displacement.length_squared() == 0.0f && capsule <= -C) {
						continue;
					}
					const float sourced = source(p - displacement);
					after[index(x, y, z)] = std::max(sourced, std::min(capsule, C));
					materials_after[index(x, y, z)] = source_material(p - displacement);
					if (lays(before[index(x, y, z)], after[index(x, y, z)])) {
						materials_after[index(x, y, z)] = paint;
					} else if (sourced <= 0.0f && capsule > 0.0f) {
						// The tendril beyond what it grabbed: from what it grew out of.
						needs_material[index(x, y, z)] = 1;
					}
				}
			}
		});
	}
	if (std::find(needs_material.begin(), needs_material.end(), (uint8_t)1) != needs_material.end()) {
		spread_materials(n, after, needs_material, materials_after);
	}
	brush_lap(BRUSH_T_BRUSH);
	std::vector<Vector3i> grown;
	mask_to_selection(lo, hi, rlo, n, before, after, materials_before, materials_after, true, grown);
	if (blocky_size >= 2) {
		snap_to_blocks(lo, hi, rlo, n, before, after, materials_after);
	}
	std::vector<uint8_t> brushed(after.size(), 0);
	for (size_t i = 0; i < after.size(); i++) {
		brushed[i] = std::abs(after[i] - before[i]) > 1e-5f;
	}
	brush_lap(BRUSH_T_MASK);
	// A warp bends the distances; put them right (see apply_brush).
	redistance(after, n);
	brush_lap(BRUSH_T_REDISTANCE);
	// No dither: a grab recomputes the same values every frame from the
	// snapshot, and random rounding would make them shimmer.
	commit_edit(lo, hi, rlo, n, before, after, brushed, false, materials_before, materials_after);
	select_grown(grown);
	if (p_grab) {
		grab_lo = own_lo;
		grab_hi = own_hi;
		grab_has_box = true;
	}
}

void SculptTerrain::twist(const PackedVector3Array &p_centers, const Array &p_bases, double p_radius) {
	finish_gpu_edits();
	ERR_FAIL_COND_MSG(!opened, "SculptTerrain: call open_world() first.");
	const int count = (int)std::min<int64_t>(p_centers.size(), p_bases.size());
	if (count == 0 || p_radius <= 0.0) {
		return;
	}
	const float r = (float)p_radius, C = DENSITY_CLAMP;
	const int margin = (int)std::ceil(C) + 1;
	// Each copy: material at distance u from the centre ends up turned by
	// slerp(identity, q, s) and scaled by 1 + (k - 1) s, s = falloff(u / r).
	struct Copy {
		Vector3 centre;
		Quaternion q;
		float k = 1.0f;
		float reach = 0.0f; // the farthest any of it lands
	};
	std::vector<Copy> copies(count);
	Vector3i lo(INT32_MAX, INT32_MAX, INT32_MAX), hi(INT32_MIN, INT32_MIN, INT32_MIN);
	for (int i = 0; i < count; i++) {
		Copy &cp = copies[i];
		cp.centre = p_centers[i];
		const Basis b = p_bases[i];
		const float det = (float)b.determinant();
		cp.k = std::clamp(std::cbrt(std::abs(det)), 0.05f, 20.0f);
		Basis rot = b * (1.0f / cp.k);
		rot.orthonormalize();
		if (rot.determinant() < 0.0f) {
			rot = rot * Basis().scaled(Vector3(-1, -1, -1)); // (a mirror would be a negative scale: kept a rotation)
		}
		cp.q = rot.get_rotation_quaternion().normalized();
		cp.reach = r;
		for (int j = 0; j <= 48; j++) {
			const float u = r * (float)j / 48.0f;
			cp.reach = std::max(cp.reach, u * (1.0f + (cp.k - 1.0f) * brush_falloff(u / r)));
		}
		for (int a = 0; a < 3; a++) {
			lo[a] = std::min(lo[a], (int)std::floor(cp.centre[a] - cp.reach - 1.0f));
			hi[a] = std::max(hi[a], (int)std::ceil(cp.centre[a] + cp.reach + 1.0f));
		}
	}
	if (grab_has_box) {
		for (int a = 0; a < 3; a++) {
			lo[a] = std::min(lo[a], grab_lo[a]);
			hi[a] = std::max(hi[a], grab_hi[a]);
		}
	}
	const Vector3i rlo = lo - Vector3i(margin, margin, margin), rhi = hi + Vector3i(margin, margin, margin);
	const Vector3i n = rhi - rlo + Vector3i(1, 1, 1);
	auto index = [&](int x, int y, int z) { return ((size_t)(z - rlo.z) * n.y + (y - rlo.y)) * n.x + (x - rlo.x); };
	std::vector<float> before((size_t)n.x * n.y * n.z);
	std::vector<MaterialId> materials_before(before.size());
	world.read_points(rlo, rhi, before.data(), worker_count(), materials_before.data());
	// Everything is read from how the terrain was when it began (all
	// sources lie within r of a centre, inside this box).
	capture_snapshot(lo - Vector3i(1, 1, 1), hi + Vector3i(1, 1, 1));
	std::vector<float> snap;
	std::vector<MaterialId> snap_materials;
	read_snapshot(rlo, rhi, snap, snap_materials);
	auto in_box = [&](int x, int y, int z) {
		return x >= rlo.x && y >= rlo.y && z >= rlo.z && x <= rhi.x && y <= rhi.y && z <= rhi.z;
	};
	auto snap_point = [&](int x, int y, int z) -> float {
		return in_box(x, y, z) ? snap[index(x, y, z)] : snapshot_point(x, y, z);
	};
	auto source = [&](const Vector3 &q) -> float {
		const float fx = std::floor(q.x), fy = std::floor(q.y), fz = std::floor(q.z);
		const int x = (int)fx, y = (int)fy, z = (int)fz;
		const float tx = q.x - fx, ty = q.y - fy, tz = q.z - fz;
		float c[8];
		for (int k = 0; k < 8; k++) {
			c[k] = snap_point(x + (k & 1), y + ((k >> 1) & 1), z + ((k >> 2) & 1));
		}
		auto lerp = [](float a, float b, float t) { return a + (b - a) * t; };
		return lerp(lerp(lerp(c[0], c[1], tx), lerp(c[2], c[3], tx), ty), lerp(lerp(c[4], c[5], tx), lerp(c[6], c[7], tx), ty), tz);
	};
	const Vector3i anywhere(INT32_MIN / 2, INT32_MIN / 2, INT32_MIN / 2);
	const BrushOptions &options = brush_options();
	const bool shape_lays = options.shape_with_material && options.material >= 0;
	const MaterialId paint = (MaterialId)std::max(options.material, 0);
	auto lays = [&](float v, float a) { return shape_lays && a > v + 1e-4f && a > -2.0f && (!options.keep_materials || v <= 0.0f); };
	std::vector<float> after = before;
	std::vector<MaterialId> materials_after = materials_before;
	// Each point p looks for the material that lands on it: at distance u
	// from the centre, it lands at u * (1 + (k - 1) falloff(u / r)), so u
	// solves that = |p - centre| (a 1D root: scanned, then halved; where
	// scaling up folds material over itself there are several, and the most
	// solid wins). Its direction is p's, turned back.
	const int SCAN = 16;
	WorkerPool::get().run(hi.z - lo.z + 1, [&](int slice) {
		const int z = lo.z + slice;
		for (int y = lo.y; y <= hi.y; y++) {
			for (int x = lo.x; x <= hi.x; x++) {
				const Vector3 p((float)x, (float)y, (float)z);
				bool moved = false;
				float value = -INFINITY;
				Vector3 from = p;
				auto take = [&](const Vector3 &q) {
					const float v = source(q);
					if (v > value) {
						value = v;
						from = q;
					}
					moved = true;
				};
				for (const Copy &cp : copies) {
					const Vector3 d = p - cp.centre;
					const float rho = d.length();
					if (rho >= cp.reach) {
						take(p);
						continue;
					}
					if (rho >= r) {
						take(p); // (its own material, beyond the brush, unless more solid lands on it)
					}
					auto land = [&](float u) { return u * (1.0f + (cp.k - 1.0f) * brush_falloff(u / r)) - rho; };
					auto source_of = [&](float u) {
						const float s = brush_falloff(u / r);
						const Quaternion turn = Quaternion().slerp(cp.q, s);
						const float scale = 1.0f + (cp.k - 1.0f) * s;
						return cp.centre + turn.inverse().xform(d) / scale;
					};
					if (rho < 1e-5f) {
						take(cp.centre);
						continue;
					}
					float u0 = 0.0f, h0 = land(0.0f);
					for (int k = 1; k <= SCAN; k++) {
						const float u1 = r * (float)k / SCAN, h1 = land(u1);
						if ((h0 > 0.0f) != (h1 > 0.0f)) {
							float a = u0, b = u1;
							for (int it = 0; it < 10; it++) {
								const float m = (a + b) * 0.5f;
								((land(m) > 0.0f) == (h0 > 0.0f) ? a : b) = m;
							}
							take(source_of((a + b) * 0.5f));
						}
						u0 = u1;
						h0 = h1;
					}
				}
				const float start = snap_point(x, y, z);
				after[index(x, y, z)] = moved ? value : start;
				materials_after[index(x, y, z)] = lays(start, after[index(x, y, z)]) ? paint : solid_material_near(from, anywhere, -anywhere, snap_point, [&](int mx, int my, int mz) {
					return in_box(mx, my, mz) ? snap_materials[index(mx, my, mz)] : snapshot_material(mx, my, mz);
				});
			}
		}
	});
	std::vector<Vector3i> grown;
	mask_to_selection(lo, hi, rlo, n, before, after, materials_before, materials_after, true, grown);
	if (blocky_size >= 2) {
		snap_to_blocks(lo, hi, rlo, n, before, after, materials_after);
	}
	std::vector<uint8_t> brushed(after.size(), 0);
	for (size_t i = 0; i < after.size(); i++) {
		brushed[i] = std::abs(after[i] - before[i]) > 1e-5f;
	}
	redistance(after, n);
	commit_edit(lo, hi, rlo, n, before, after, brushed, false, materials_before, materials_after);
	select_grown(grown);
	grab_lo = lo;
	grab_hi = hi;
	grab_has_box = true;
}

double SculptTerrain::edited_clearance(const Vector3 &p, double p_reach) const {
	// The chunks the reach touches, nearest edited one's box.
	const int C = VoxelWorld::CHUNK;
	const double r = std::min(p_reach, 160.0);
	const Vector3i c0((int)std::floor((p.x - r) / C), (int)std::floor((p.y - r) / C), (int)std::floor((p.z - r) / C));
	const Vector3i c1((int)std::floor((p.x + r) / C), (int)std::floor((p.y + r) / C), (int)std::floor((p.z + r) / C));
	double nearest = p_reach;
	for (int z = c0.z; z <= c1.z; z++) {
		for (int y = c0.y; y <= c1.y; y++) {
			for (int x = c0.x; x <= c1.x; x++) {
				if (!world.chunk_edited(Vector3i(x, y, z))) {
					continue;
				}
				const Vector3 lo((float)(x * C), (float)(y * C), (float)(z * C));
				const Vector3 out = (lo - p).max(Vector3()) + (p - (lo + Vector3(C, C, C))).max(Vector3());
				nearest = std::min(nearest, (double)out.length());
			}
		}
	}
	return nearest;
}

Variant SculptTerrain::raycast(const Vector3 &p_from, const Vector3 &p_dir, double p_max_distance) {
	if (!opened || p_dir.length_squared() < 1e-12f) {
		return Variant();
	}
	const Vector3 dir = p_dir.normalized();
	// March: the density changes by about 2 per voxel at most, so half of it
	// is a safe step in air. Far from any surface, a coarse level's density
	// (VoxelWorld::lod_texel(): 16 and 4 voxel texels, distances up to 8 of
	// them) allows a longer one first: 0.6 of it (as the shader's march),
	// less how far the point is from that level's lattice point. (The brush
	// preview casts this every frame, 300 voxels: over newly loaded ground,
	// stepping 4 voxels at most took 3-8 ms.)
	double prev = 0.0;
	for (double t = 0.0; t <= p_max_distance;) {
		const Vector3 p = p_from + dir * (float)t;
		double coarse_step = 0.0;
		for (int level : { 4, 2 }) {
			const int s = 1 << level;
			const Vector3i q((int)std::lround(p.x / s) * s, (int)std::lround(p.y / s) * s, (int)std::lround(p.z / s) * s);
			MaterialId material;
			const double d = world.lod_texel(q.x, q.y, q.z, level, material) * DENSITY_STEP * s;
			// (Less what that level leaves out of the full detail.)
			coarse_step = 0.6 * -d - (Vector3(q) - p).length() - world.get_settings().detail_removed(s);
			if (coarse_step > 2.0 * s) {
				break; // (a long step: this level's will do)
			}
			coarse_step = 0.0;
		}
		if (coarse_step > 0.0) {
			// The coarse density is the generator's, which knows nothing of
			// edits: no farther than the nearest edited chunk. (A long step
			// over flat ground went right through something thin built
			// there, a snake or a wall, from close by.)
			coarse_step = std::min(coarse_step, edited_clearance(p, coarse_step) - 1.0);
		}
		if (coarse_step > 1.0) {
			prev = t;
			t += coarse_step;
			continue;
		}
		const float v = world.sample(p);
		if (v > 0.0f) {
			double a = prev, b = t; // air at a (or a == b), solid at b
			for (int i = 0; i < 12 && b - a > 1e-4; i++) {
				const double m = (a + b) * 0.5;
				(world.sample(p_from + dir * (float)m) > 0.0f ? b : a) = m;
			}
			return p_from + dir * (float)b;
		}
		prev = t;
		t += std::max(-v * 0.5, 0.25);
	}
	return Variant();
}

void SculptTerrain::set_biomes(const Array &p_biomes) {
	if (opened) {
		WARN_PRINT("SculptTerrain.set_biomes(): the world is already open; ground generated so far keeps the old biomes.");
	}
	std::vector<Dictionary> list;
	for (int64_t i = 0; i < p_biomes.size() && (int)list.size() < VoxelWorld::MAX_BIOMES - 1; i++) {
		list.push_back(p_biomes[i]);
	}
	world.set_biomes(list);
}

int SculptTerrain::get_biome_at(const Vector3 &p_position) const {
	const int ws = world.get_settings().world_size;
	const float x = std::fmod(std::fmod(p_position.x, (float)ws) + (float)ws, (float)ws), z = std::fmod(std::fmod(p_position.z, (float)ws) + (float)ws, (float)ws);
	return world.biomes_on() ? world.biome_at(std::floor(x), std::floor(z)) : 0;
}

PackedFloat32Array SculptTerrain::get_biome_weights(const Vector3 &p_position) const {
	PackedFloat32Array out;
	out.resize(world.biome_count());
	out.fill(0.0f);
	if (!world.biomes_on()) {
		out.set(0, 1.0f);
		return out;
	}
	const int ws = world.get_settings().world_size;
	const float x = std::fmod(std::fmod(p_position.x, (float)ws) + (float)ws, (float)ws), z = std::fmod(std::fmod(p_position.z, (float)ws) + (float)ws, (float)ws);
	VoxelWorld::BiomeMix mix;
	world.biome_mix(x, z, mix);
	for (int i = 0; i < mix.n; i++) {
		out.set(mix.id[i], mix.w[i]);
	}
	return out;
}

int SculptTerrain::get_biome_count() const {
	return world.biome_count();
}

void SculptTerrain::set_features(const Array &p_features) {
	if (opened) {
		WARN_PRINT("SculptTerrain.set_features(): the world is already open; ground generated so far keeps the old features.");
	}
	std::vector<FeatureShape> shapes;
	std::vector<FeatureDef> defs;
	for (int64_t i = 0; i < p_features.size(); i++) {
		const Dictionary d = p_features[i];
		FeatureDef def;
		const CharString id = String(d.get("id", vformat("feature%d", i))).utf8();
		def.id_hash = 1469598103934665603ull; // (FNV-1a: the same on every computer)
		for (int64_t k = 0; k < id.length(); k++) {
			def.id_hash = (def.id_hash ^ (uint8_t)id[k]) * 1099511628211ull;
		}
		def.per_region = std::max((float)(double)d.get("per_region", 1.0), 0.0f);
		const PackedInt32Array grows_on = d.get("grows_on", PackedInt32Array());
		for (int64_t k = 0; k < grows_on.size(); k++) {
			def.grows_on.push_back((MaterialId)grows_on[k]);
		}
		def.min_up = std::cos((float)Math::deg_to_rad((double)d.get("max_slope", 90.0)));
		def.biome_mask = (uint32_t)(int64_t)d.get("biome_mask", 0);
		def.sink = (float)(double)d.get("sink", 1.0);
		def.follow_slope = (float)(double)d.get("follow_slope", 0.0);
		def.random_turn = d.get("random_turn", true);
		def.scale_min = std::max((float)(double)d.get("scale_min", 1.0), 0.05f);
		def.scale_max = std::max((float)(double)d.get("scale_max", def.scale_min), def.scale_min);
		def.spacing = (float)(double)d.get("spacing", 0.0);
		def.placement = std::clamp((int)d.get("placement", 0), (int)FEATURE_GROUND, (int)FEATURE_FLOATING);
		def.min_height = (float)(double)d.get("min_height", -1e9);
		def.max_height = (float)(double)d.get("max_height", 1e9);
		def.float_min = (float)(double)d.get("float_min", 8.0);
		def.float_max = std::max((float)(double)d.get("float_max", 40.0), def.float_min);
		def.patchiness = (float)(double)d.get("patchiness", 0.0);
		def.patch_size = (float)(double)d.get("patch_size", 256.0);
		const PackedInt32Array types = d.get("world_types", PackedInt32Array());
		if (!types.is_empty()) {
			def.world_types = 0;
			for (int64_t k = 0; k < types.size(); k++) {
				def.world_types |= 1u << types[k];
			}
		}
		const Array list = d.get("shapes", Array());
		for (int64_t k = 0; k < list.size(); k++) {
			const Ref<DensityShape> model = list[k];
			if (model.is_null()) {
				continue;
			}
			const Ref<DensityShape> source = model->merged();
			// Its finest grid (a shape copied from the ground keeps it voxel
			// for voxel as its detail), as stored (whole 1/16 steps).
			FeatureShape shape;
			double fine_voxel = 1.0;
			source->get_fine_grid(shape.size, shape.origin, fine_voxel, shape.density, shape.materials);
			if (shape.size.x < 2 || shape.size.y < 2 || shape.size.z < 2) {
				continue; // (too thin to sample)
			}
			shape.voxel_size = (float)fine_voxel;
			for (float &d : shape.density) {
				d = quantize_density(d) * DENSITY_STEP;
			}
			const Vector3 extent = Vector3(shape.size - Vector3i(1, 1, 1)) * shape.voxel_size;
			for (int c = 0; c < 8; c++) {
				const Vector3 corner = shape.origin + Vector3(c & 1 ? extent.x : 0.0f, c & 2 ? extent.y : 0.0f, c & 4 ? extent.z : 0.0f);
				shape.reach = std::max(shape.reach, corner.length());
				shape.reach_xz = std::max(shape.reach_xz, Vector2(corner.x, corner.z).length());
			}
			def.shapes.push_back((int)shapes.size());
			shapes.push_back(std::move(shape));
		}
		if (!def.shapes.empty()) {
			defs.push_back(std::move(def));
		}
	}
	world.set_features(std::move(shapes), std::move(defs));
}

// --- Bindings ----------------------------------------------------------------

void SculptTerrain::_bind_methods() {
	ClassDB::bind_method(D_METHOD("set_world_size", "voxels"), &SculptTerrain::set_world_size);
	ClassDB::bind_method(D_METHOD("get_world_size"), &SculptTerrain::get_world_size);
	ClassDB::bind_method(D_METHOD("set_world_height", "voxels"), &SculptTerrain::set_world_height);
	ClassDB::bind_method(D_METHOD("get_world_height"), &SculptTerrain::get_world_height);
	ClassDB::bind_method(D_METHOD("set_world_type", "type"), &SculptTerrain::set_world_type);
	ClassDB::bind_method(D_METHOD("get_world_type"), &SculptTerrain::get_world_type);
	ClassDB::bind_method(D_METHOD("set_terrain_height", "voxels"), &SculptTerrain::set_terrain_height);
	ClassDB::bind_method(D_METHOD("get_terrain_height"), &SculptTerrain::get_terrain_height);
	ClassDB::bind_method(D_METHOD("set_terrain_scale", "voxels"), &SculptTerrain::set_terrain_scale);
	ClassDB::bind_method(D_METHOD("get_terrain_scale"), &SculptTerrain::get_terrain_scale);
	ClassDB::bind_method(D_METHOD("set_caves", "enabled"), &SculptTerrain::set_caves);
	ClassDB::bind_method(D_METHOD("get_caves"), &SculptTerrain::get_caves);
	ClassDB::bind_method(D_METHOD("set_seed", "seed"), &SculptTerrain::set_seed);
	ClassDB::bind_method(D_METHOD("get_seed"), &SculptTerrain::get_seed);
	ClassDB::bind_method(D_METHOD("set_cell_size", "voxels"), &SculptTerrain::set_cell_size);
	ClassDB::bind_method(D_METHOD("get_cell_size"), &SculptTerrain::get_cell_size);
	ClassDB::bind_method(D_METHOD("set_island_chance", "value"), &SculptTerrain::set_island_chance);
	ClassDB::bind_method(D_METHOD("get_island_chance"), &SculptTerrain::get_island_chance);
	ClassDB::bind_method(D_METHOD("set_min_radius", "voxels"), &SculptTerrain::set_min_radius);
	ClassDB::bind_method(D_METHOD("get_min_radius"), &SculptTerrain::get_min_radius);
	ClassDB::bind_method(D_METHOD("set_max_radius", "voxels"), &SculptTerrain::set_max_radius);
	ClassDB::bind_method(D_METHOD("get_max_radius"), &SculptTerrain::get_max_radius);
	ClassDB::bind_method(D_METHOD("set_detail", "voxels"), &SculptTerrain::set_detail);
	ClassDB::bind_method(D_METHOD("get_detail"), &SculptTerrain::get_detail);
	ClassDB::bind_method(D_METHOD("set_detail_frequency", "value"), &SculptTerrain::set_detail_frequency);
	ClassDB::bind_method(D_METHOD("get_detail_frequency"), &SculptTerrain::get_detail_frequency);
	ClassDB::bind_method(D_METHOD("set_view_distance", "voxels"), &SculptTerrain::set_view_distance);
	ClassDB::bind_method(D_METHOD("get_view_distance"), &SculptTerrain::get_view_distance);
	ClassDB::bind_method(D_METHOD("find_island", "near"), &SculptTerrain::find_island);
	ClassDB::bind_method(D_METHOD("set_octaves", "octaves"), &SculptTerrain::set_octaves);
	ClassDB::bind_method(D_METHOD("get_octaves"), &SculptTerrain::get_octaves);
	ClassDB::bind_method(D_METHOD("set_save_path", "path"), &SculptTerrain::set_save_path);
	ClassDB::bind_method(D_METHOD("get_save_path"), &SculptTerrain::get_save_path);
	ClassDB::bind_method(D_METHOD("set_autosave_interval", "seconds"), &SculptTerrain::set_autosave_interval);
	ClassDB::bind_method(D_METHOD("get_autosave_interval"), &SculptTerrain::get_autosave_interval);
	ClassDB::bind_method(D_METHOD("set_material", "material"), &SculptTerrain::set_material);
	ClassDB::bind_method(D_METHOD("get_material"), &SculptTerrain::get_material);
	ClassDB::bind_method(D_METHOD("set_prepass_material", "material"), &SculptTerrain::set_prepass_material);
	ClassDB::bind_method(D_METHOD("get_prepass_material"), &SculptTerrain::get_prepass_material);
	ClassDB::bind_method(D_METHOD("set_body_material", "material"), &SculptTerrain::set_body_material);
	ClassDB::bind_method(D_METHOD("get_body_material"), &SculptTerrain::get_body_material);
	ClassDB::bind_method(D_METHOD("set_extra_materials", "materials"), &SculptTerrain::set_extra_materials);
	ClassDB::bind_method(D_METHOD("set_script_lights", "lights", "colors"), &SculptTerrain::set_script_lights);
	ClassDB::bind_method(D_METHOD("get_extra_materials"), &SculptTerrain::get_extra_materials);
	ClassDB::bind_method(D_METHOD("get_edit_serial"), &SculptTerrain::get_edit_serial);
	ClassDB::bind_method(D_METHOD("set_clip_size", "size"), &SculptTerrain::set_clip_size);
	ClassDB::bind_method(D_METHOD("get_clip_size"), &SculptTerrain::get_clip_size);
	ClassDB::bind_method(D_METHOD("set_clip_levels", "levels"), &SculptTerrain::set_clip_levels);
	ClassDB::bind_method(D_METHOD("get_clip_levels"), &SculptTerrain::get_clip_levels);
	ClassDB::bind_method(D_METHOD("set_simulation_radius", "voxels"), &SculptTerrain::set_simulation_radius);
	ClassDB::bind_method(D_METHOD("get_simulation_radius"), &SculptTerrain::get_simulation_radius);
	ClassDB::bind_method(D_METHOD("set_brush_falloff", "falloff"), &SculptTerrain::set_brush_falloff);
	ClassDB::bind_method(D_METHOD("get_brush_falloff"), &SculptTerrain::get_brush_falloff);
	ClassDB::bind_method(D_METHOD("set_brush_shape", "shape"), &SculptTerrain::set_brush_shape);
	ClassDB::bind_method(D_METHOD("get_brush_shape"), &SculptTerrain::get_brush_shape);
	ClassDB::bind_method(D_METHOD("set_flatten_mode", "mode"), &SculptTerrain::set_flatten_mode);
	ClassDB::bind_method(D_METHOD("get_flatten_mode"), &SculptTerrain::get_flatten_mode);
	ClassDB::bind_method(D_METHOD("set_brush_layer_height", "voxels"), &SculptTerrain::set_brush_layer_height);
	ClassDB::bind_method(D_METHOD("get_brush_layer_height"), &SculptTerrain::get_brush_layer_height);
	ClassDB::bind_method(D_METHOD("set_brush_clone_offset", "offset"), &SculptTerrain::set_brush_clone_offset);
	ClassDB::bind_method(D_METHOD("get_brush_clone_offset"), &SculptTerrain::get_brush_clone_offset);
	ClassDB::bind_method(D_METHOD("set_brush_stroke_direction", "direction"), &SculptTerrain::set_brush_stroke_direction);
	ClassDB::bind_method(D_METHOD("set_brush_shape_with_material", "on"), &SculptTerrain::set_brush_shape_with_material);
	ClassDB::bind_method(D_METHOD("get_brush_shape_with_material"), &SculptTerrain::get_brush_shape_with_material);
	ClassDB::bind_method(D_METHOD("set_brush_keep_materials", "on"), &SculptTerrain::set_brush_keep_materials);
	ClassDB::bind_method(D_METHOD("get_brush_keep_materials"), &SculptTerrain::get_brush_keep_materials);
	ClassDB::bind_method(D_METHOD("set_brush_paint_layer", "on"), &SculptTerrain::set_brush_paint_layer);
	ClassDB::bind_method(D_METHOD("get_brush_paint_layer"), &SculptTerrain::get_brush_paint_layer);
	ClassDB::bind_method(D_METHOD("set_brush_material", "material"), &SculptTerrain::set_brush_material);
	ClassDB::bind_method(D_METHOD("get_brush_material"), &SculptTerrain::get_brush_material);
	ClassDB::bind_method(D_METHOD("get_brush_stroke_direction"), &SculptTerrain::get_brush_stroke_direction);
	ClassDB::bind_method(D_METHOD("set_gpu_generation", "on"), &SculptTerrain::set_gpu_generation);
	ClassDB::bind_method(D_METHOD("get_gpu_generation"), &SculptTerrain::get_gpu_generation);
	ClassDB::bind_method(D_METHOD("set_gpu_brushes", "on"), &SculptTerrain::set_gpu_brushes);
	ClassDB::bind_method(D_METHOD("get_gpu_brushes"), &SculptTerrain::get_gpu_brushes);
	ClassDB::bind_method(D_METHOD("set_blocky_size", "voxels"), &SculptTerrain::set_blocky_size);
	ClassDB::bind_method(D_METHOD("get_blocky_size"), &SculptTerrain::get_blocky_size);
	ClassDB::bind_method(D_METHOD("set_thread_count", "value"), &SculptTerrain::set_thread_count);
	ClassDB::bind_method(D_METHOD("get_thread_count"), &SculptTerrain::get_thread_count);

	ClassDB::bind_method(D_METHOD("open_world"), &SculptTerrain::open_world);
	ClassDB::bind_method(D_METHOD("save_world_as", "path"), &SculptTerrain::save_world_as);
	ClassDB::bind_method(D_METHOD("get_world_settings"), &SculptTerrain::get_world_settings);
	ClassDB::bind_method(D_METHOD("set_world_settings", "settings"), &SculptTerrain::set_world_settings);
	ClassDB::bind_method(D_METHOD("get_edited_chunks"), &SculptTerrain::get_edited_chunks);
	ClassDB::bind_method(D_METHOD("get_chunk_data", "chunk"), &SculptTerrain::get_chunk_data);
	ClassDB::bind_method(D_METHOD("set_chunk_data", "chunk", "data"), &SculptTerrain::set_chunk_data);
	ClassDB::bind_method(D_METHOD("set_change_tracking", "on"), &SculptTerrain::set_change_tracking);
	ClassDB::bind_method(D_METHOD("is_change_tracking"), &SculptTerrain::is_change_tracking);
	ClassDB::bind_method(D_METHOD("take_changes"), &SculptTerrain::take_changes);
	ClassDB::bind_method(D_METHOD("apply_change", "chunk", "change", "remote"), &SculptTerrain::apply_change, DEFVAL(true));
	ClassDB::bind_method(D_METHOD("save_world"), &SculptTerrain::save_world);
	ClassDB::bind_method(D_METHOD("update_view", "camera_position", "wait"), &SculptTerrain::update_view, DEFVAL(false));
	ClassDB::bind_method(D_METHOD("apply_brush", "center", "radius", "strength", "mode", "material"), &SculptTerrain::apply_brush, DEFVAL(-1));
	ClassDB::bind_method(D_METHOD("get_block_material", "position"), &SculptTerrain::get_block_material);
	ClassDB::bind_method(D_METHOD("measure_solid", "center", "radius"), &SculptTerrain::measure_solid);
	ClassDB::bind_method(D_METHOD("paint_color", "center", "radius", "color", "opacity", "hardness", "scatter", "seed"), &SculptTerrain::paint_color, DEFVAL(0.0), DEFVAL(0));
	ClassDB::bind_method(D_METHOD("paint_fill", "from", "radius", "threshold", "material", "color", "opacity", "scatter", "seed"), &SculptTerrain::paint_fill);
	ClassDB::bind_method(D_METHOD("set_material_colors", "colors"), &SculptTerrain::set_material_colors);
	ClassDB::bind_method(D_METHOD("get_material_color", "material"), &SculptTerrain::get_material_color);
	ClassDB::bind_static_method("SculptTerrain", D_METHOD("color_to_material", "color"), &SculptTerrain::color_to_material);
	ClassDB::bind_static_method("SculptTerrain", D_METHOD("get_material_names"), &SculptTerrain::get_material_names);
	ClassDB::bind_method(D_METHOD("raycast", "from", "direction", "max_distance"), &SculptTerrain::raycast);
	ClassDB::bind_method(D_METHOD("begin_grab"), &SculptTerrain::begin_grab);
	ClassDB::bind_method(D_METHOD("end_grab"), &SculptTerrain::end_grab);
	ClassDB::bind_method(D_METHOD("warp", "centers", "deltas", "radius", "grab"), &SculptTerrain::warp);
	ClassDB::bind_method(D_METHOD("twist", "centers", "bases", "radius"), &SculptTerrain::twist);
	ClassDB::bind_method(D_METHOD("get_density", "position"), &SculptTerrain::get_density);
	ClassDB::bind_method(D_METHOD("get_surface_density", "position", "within"), &SculptTerrain::get_surface_density);
	ClassDB::bind_method(D_METHOD("get_normal", "position", "spread"), &SculptTerrain::get_normal, DEFVAL(0.5));
	ClassDB::bind_method(D_METHOD("area_normal", "center", "radius"), &SculptTerrain::area_normal);
	ClassDB::bind_method(D_METHOD("set_flatten_plane", "point", "normal"), &SculptTerrain::set_flatten_plane);
	ClassDB::bind_method(D_METHOD("clear_flatten_plane"), &SculptTerrain::clear_flatten_plane);
	ClassDB::bind_method(D_METHOD("take_upload_bytes"), &SculptTerrain::take_upload_bytes);
	ClassDB::bind_method(D_METHOD("take_view_times"), &SculptTerrain::take_view_times);
	ClassDB::bind_method(D_METHOD("get_clip_origin", "level"), &SculptTerrain::get_clip_origin);
	ClassDB::bind_method(D_METHOD("get_lod_density", "point", "level"), &SculptTerrain::get_lod_density);
	ClassDB::bind_method(D_METHOD("get_stats"), &SculptTerrain::get_stats);
	ClassDB::bind_method(D_METHOD("pour_water", "center", "radius", "amount"), &SculptTerrain::pour_water, DEFVAL(1.0));
	ClassDB::bind_method(D_METHOD("drain_water", "center", "radius", "amount"), &SculptTerrain::drain_water, DEFVAL(1.0));
	ClassDB::bind_method(D_METHOD("get_water_level", "position"), &SculptTerrain::get_water_level);
	ClassDB::bind_method(D_METHOD("get_water_stats"), &SculptTerrain::get_water_stats);
	ClassDB::bind_method(D_METHOD("shift_origin", "offset"), &SculptTerrain::shift_origin);
	ClassDB::bind_method(D_METHOD("set_glow_scale", "scale"), &SculptTerrain::set_glow_scale);
	ClassDB::bind_method(D_METHOD("get_glow_scale"), &SculptTerrain::get_glow_scale);
	ClassDB::bind_method(D_METHOD("set_gravity", "voxels_per_second_squared"), &SculptTerrain::set_gravity);
	ClassDB::bind_method(D_METHOD("get_gravity"), &SculptTerrain::get_gravity);
	ClassDB::bind_method(D_METHOD("set_physics_enabled", "enabled"), &SculptTerrain::set_physics_enabled);
	ClassDB::bind_method(D_METHOD("is_physics_enabled"), &SculptTerrain::is_physics_enabled);
	ClassDB::bind_method(D_METHOD("is_world_open"), &SculptTerrain::is_world_open);
	ClassDB::bind_method(D_METHOD("select_sphere", "center", "radius", "add"), &SculptTerrain::select_sphere);
	ClassDB::bind_method(D_METHOD("select_connected", "from", "radius", "add"), &SculptTerrain::select_connected);
	ClassDB::bind_method(D_METHOD("select_similar", "from", "radius", "threshold", "add"), &SculptTerrain::select_similar);
	ClassDB::bind_method(D_METHOD("clear_selection"), &SculptTerrain::clear_selection);
	ClassDB::bind_method(D_METHOD("get_selected_count"), &SculptTerrain::get_selected_count);
	ClassDB::bind_method(D_METHOD("has_selection"), &SculptTerrain::has_selection);
	ClassDB::bind_method(D_METHOD("get_selection_bounds"), &SculptTerrain::get_selection_bounds);
	ClassDB::bind_method(D_METHOD("selection_to_shape", "carve"), &SculptTerrain::selection_to_shape);
	ClassDB::bind_method(D_METHOD("get_selection_center"), &SculptTerrain::get_selection_center);
	ClassDB::bind_method(D_METHOD("get_selection_state"), &SculptTerrain::get_selection_state);
	ClassDB::bind_method(D_METHOD("set_selection_state", "state"), &SculptTerrain::set_selection_state);
	ClassDB::bind_method(D_METHOD("get_selection_serial"), &SculptTerrain::get_selection_serial);
	ClassDB::bind_method(D_METHOD("stamp_shape", "shape", "transform", "material", "select"), &SculptTerrain::stamp_shape, DEFVAL(-1), DEFVAL(true));
	ClassDB::bind_method(D_METHOD("set_features", "features"), &SculptTerrain::set_features);
	ClassDB::bind_method(D_METHOD("set_biomes", "biomes"), &SculptTerrain::set_biomes);
	ClassDB::bind_method(D_METHOD("get_biome_at", "position"), &SculptTerrain::get_biome_at);
	ClassDB::bind_method(D_METHOD("get_biome_weights", "position"), &SculptTerrain::get_biome_weights);
	ClassDB::bind_method(D_METHOD("get_biome_count"), &SculptTerrain::get_biome_count);
	ClassDB::bind_method(D_METHOD("select_inside_shape", "shape", "transform", "add"), &SculptTerrain::select_inside_shape);
	ClassDB::bind_method(D_METHOD("carve_shape", "shape", "transform"), &SculptTerrain::carve_shape);
	ClassDB::bind_method(D_METHOD("begin_extrude"), &SculptTerrain::begin_extrude);
	ClassDB::bind_method(D_METHOD("begin_extrude_at", "center", "radius"), &SculptTerrain::begin_extrude_at);
	ClassDB::bind_method(D_METHOD("extrude", "direction", "distance", "center", "radius", "rigidity"), &SculptTerrain::extrude, DEFVAL(Vector3()), DEFVAL(0.0), DEFVAL(0.0));
	ClassDB::bind_method(D_METHOD("stamp_primitive", "kind", "transform", "size", "thickness", "material", "carve"), &SculptTerrain::stamp_primitive);
	ClassDB::bind_method(D_METHOD("end_extrude"), &SculptTerrain::end_extrude);
	ClassDB::bind_method(D_METHOD("set_stroke_held", "held"), &SculptTerrain::set_stroke_held);
	ClassDB::bind_method(D_METHOD("is_stroke_held"), &SculptTerrain::is_stroke_held);
	ClassDB::bind_method(D_METHOD("get_undo_serial"), &SculptTerrain::get_undo_serial);
	ClassDB::bind_method(D_METHOD("begin_stroke"), &SculptTerrain::begin_stroke);
	ClassDB::bind_method(D_METHOD("end_stroke"), &SculptTerrain::end_stroke);
	ClassDB::bind_method(D_METHOD("undo"), &SculptTerrain::undo);
	ClassDB::bind_method(D_METHOD("redo"), &SculptTerrain::redo);
	ClassDB::bind_method(D_METHOD("get_undo_count"), &SculptTerrain::get_undo_count);
	ClassDB::bind_method(D_METHOD("get_redo_count"), &SculptTerrain::get_redo_count);

	ADD_GROUP("World", "");
	ADD_PROPERTY(PropertyInfo(Variant::INT, "world_type", PROPERTY_HINT_ENUM, "Islands,Terrain,Clouds,Caves"), "set_world_type", "get_world_type");
	ADD_PROPERTY(PropertyInfo(Variant::INT, "world_size", PROPERTY_HINT_RANGE, "256,16384,256,suffix:voxels"), "set_world_size", "get_world_size");
	ADD_PROPERTY(PropertyInfo(Variant::INT, "world_height", PROPERTY_HINT_RANGE, "64,4096,32,suffix:voxels"), "set_world_height", "get_world_height");
	ADD_PROPERTY(PropertyInfo(Variant::INT, "seed"), "set_seed", "get_seed");
	ADD_GROUP("Terrain", "");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "terrain_height", PROPERTY_HINT_RANGE, "1,400,1,suffix:voxels"), "set_terrain_height", "get_terrain_height");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "terrain_scale", PROPERTY_HINT_RANGE, "16,4096,1,suffix:voxels"), "set_terrain_scale", "get_terrain_scale");
	ADD_PROPERTY(PropertyInfo(Variant::BOOL, "caves"), "set_caves", "get_caves");
	ADD_GROUP("Islands", "");
	ADD_PROPERTY(PropertyInfo(Variant::INT, "cell_size", PROPERTY_HINT_RANGE, "32,1024,1,suffix:voxels"), "set_cell_size", "get_cell_size");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "island_chance", PROPERTY_HINT_RANGE, "0,1,0.01"), "set_island_chance", "get_island_chance");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "min_radius", PROPERTY_HINT_RANGE, "1,400,1,suffix:voxels"), "set_min_radius", "get_min_radius");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "max_radius", PROPERTY_HINT_RANGE, "1,400,1,suffix:voxels"), "set_max_radius", "get_max_radius");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "detail", PROPERTY_HINT_RANGE, "0,16,0.5,suffix:voxels"), "set_detail", "get_detail");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "detail_frequency", PROPERTY_HINT_RANGE, "0.005,0.2,0.005"), "set_detail_frequency", "get_detail_frequency");
	ADD_PROPERTY(PropertyInfo(Variant::INT, "octaves", PROPERTY_HINT_RANGE, "0,8,1"), "set_octaves", "get_octaves");
	ADD_GROUP("Saving", "");
	ADD_PROPERTY(PropertyInfo(Variant::STRING, "save_path", PROPERTY_HINT_DIR), "set_save_path", "get_save_path");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "autosave_interval", PROPERTY_HINT_RANGE, "0,600,1,suffix:s"), "set_autosave_interval", "get_autosave_interval");
	ADD_GROUP("Rendering", "");
	ADD_PROPERTY(PropertyInfo(Variant::OBJECT, "material", PROPERTY_HINT_RESOURCE_TYPE, "ShaderMaterial"), "set_material", "get_material");
	ADD_PROPERTY(PropertyInfo(Variant::OBJECT, "prepass_material", PROPERTY_HINT_RESOURCE_TYPE, "ShaderMaterial"), "set_prepass_material", "get_prepass_material");
	ADD_PROPERTY(PropertyInfo(Variant::OBJECT, "body_material", PROPERTY_HINT_RESOURCE_TYPE, "ShaderMaterial"), "set_body_material", "get_body_material");
	ADD_PROPERTY(PropertyInfo(Variant::INT, "clip_size", PROPERTY_HINT_RANGE, "16,256,8"), "set_clip_size", "get_clip_size");
	ADD_PROPERTY(PropertyInfo(Variant::INT, "clip_levels", PROPERTY_HINT_RANGE, "1,8,1"), "set_clip_levels", "get_clip_levels");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "view_distance", PROPERTY_HINT_RANGE, "16,4000,1,suffix:voxels"), "set_view_distance", "get_view_distance");
	ADD_PROPERTY(PropertyInfo(Variant::INT, "thread_count"), "set_thread_count", "get_thread_count");
	ADD_GROUP("Sculpting", "");
	ADD_PROPERTY(PropertyInfo(Variant::INT, "brush_falloff", PROPERTY_HINT_ENUM, "Smooth,Linear,Sharp,Round,Constant"), "set_brush_falloff", "get_brush_falloff");
	ADD_PROPERTY(PropertyInfo(Variant::INT, "brush_shape", PROPERTY_HINT_ENUM, "Sphere,Cube"), "set_brush_shape", "get_brush_shape");
	ADD_PROPERTY(PropertyInfo(Variant::INT, "flatten_mode", PROPERTY_HINT_ENUM, "Both,Fill only,Scrape only"), "set_flatten_mode", "get_flatten_mode");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "brush_layer_height"), "set_brush_layer_height", "get_brush_layer_height");
	ADD_PROPERTY(PropertyInfo(Variant::VECTOR3, "brush_clone_offset"), "set_brush_clone_offset", "get_brush_clone_offset");
	ADD_PROPERTY(PropertyInfo(Variant::VECTOR3, "brush_stroke_direction"), "set_brush_stroke_direction", "get_brush_stroke_direction");
	ADD_PROPERTY(PropertyInfo(Variant::BOOL, "brush_shape_with_material"), "set_brush_shape_with_material", "get_brush_shape_with_material");
	ADD_PROPERTY(PropertyInfo(Variant::BOOL, "brush_keep_materials"), "set_brush_keep_materials", "get_brush_keep_materials");
	ADD_PROPERTY(PropertyInfo(Variant::BOOL, "brush_paint_layer"), "set_brush_paint_layer", "get_brush_paint_layer");
	ADD_PROPERTY(PropertyInfo(Variant::INT, "brush_material"), "set_brush_material", "get_brush_material");
	ADD_PROPERTY(PropertyInfo(Variant::BOOL, "gpu_generation"), "set_gpu_generation", "get_gpu_generation");
	ADD_PROPERTY(PropertyInfo(Variant::BOOL, "gpu_brushes"), "set_gpu_brushes", "get_gpu_brushes");
	ADD_PROPERTY(PropertyInfo(Variant::INT, "blocky_size", PROPERTY_HINT_RANGE, "0,8,1,suffix:voxels"), "set_blocky_size", "get_blocky_size");
	ADD_GROUP("Simulation", "");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "simulation_radius", PROPERTY_HINT_RANGE, "32,1024,1,suffix:voxels"), "set_simulation_radius", "get_simulation_radius");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "gravity", PROPERTY_HINT_RANGE, "0,2000,1,or_greater,suffix:voxels/s^2"), "set_gravity", "get_gravity");
	ADD_PROPERTY(PropertyInfo(Variant::BOOL, "physics_enabled"), "set_physics_enabled", "is_physics_enabled");

	BIND_ENUM_CONSTANT(BRUSH_ADD);
	BIND_ENUM_CONSTANT(BRUSH_SUBTRACT);
	BIND_ENUM_CONSTANT(BRUSH_SMOOTH);
	BIND_ENUM_CONSTANT(BRUSH_FLATTEN);
	BIND_ENUM_CONSTANT(BRUSH_PAINT);
	BIND_ENUM_CONSTANT(BRUSH_INFLATE);
	BIND_ENUM_CONSTANT(BRUSH_PINCH);
	BIND_ENUM_CONSTANT(BRUSH_LAYER);
	BIND_ENUM_CONSTANT(BRUSH_CLAY);
	BIND_ENUM_CONSTANT(BRUSH_CLONE);
	BIND_ENUM_CONSTANT(BRUSH_SCRAPE);
	BIND_ENUM_CONSTANT(BRUSH_FILL);
	BIND_ENUM_CONSTANT(BRUSH_CLAY_ROUND);
	BIND_ENUM_CONSTANT(WORLD_ISLANDS);
	BIND_ENUM_CONSTANT(WORLD_TERRAIN);
	BIND_ENUM_CONSTANT(WORLD_CLOUDS);
	BIND_ENUM_CONSTANT(WORLD_CAVES);
}
