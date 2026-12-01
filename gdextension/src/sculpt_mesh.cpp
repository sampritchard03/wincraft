#include "sculpt_mesh.h"

#include "brush_options.h"

#include <godot_cpp/classes/file_access.hpp>
#include <godot_cpp/classes/material.hpp>
#include <godot_cpp/core/class_db.hpp>
#include <godot_cpp/variant/packed_byte_array.hpp>
#include <godot_cpp/variant/packed_color_array.hpp>
#include <godot_cpp/variant/packed_float32_array.hpp>
#include <godot_cpp/variant/packed_int32_array.hpp>
#include <godot_cpp/variant/packed_vector3_array.hpp>

#include <algorithm>
#include <cmath>
#include <cstring>
#include <unordered_map>

using namespace godot;

namespace {

// SculptTerrain::BrushMode.
enum { ADD = 0, SUBTRACT = 1, SMOOTH = 2, FLATTEN = 3, PAINT = 4, INFLATE = 5, PINCH = 6, LAYER = 7, CLAY = 8, CLONE = 9 };

// A vertex's own random number in [0, 1) for a paint seed (scatter).
float scatter_hash(int p_vertex, int p_seed) {
	uint32_t h = (uint32_t)p_vertex * 0x9E3779B1u ^ (uint32_t)p_seed * 0x85EBCA77u;
	h ^= h >> 15;
	h *= 0x2C1B3C6Du;
	h ^= h >> 12;
	h *= 0x297A2D39u;
	h ^= h >> 15;
	return (float)(h & 0xffffff) / 16777216.0f;
}

// Paint's weight at t = distance / radius: full inside p_hardness of the
// radius, easing to nothing at the edge.
float paint_weight(float t, float p_hardness) {
	if (t >= 1.0f) {
		return 0.0f;
	}
	const float hard = std::clamp(p_hardness, 0.0f, 0.999f);
	if (t <= hard) {
		return 1.0f;
	}
	const float u = (t - hard) / (1.0f - hard);
	return 1.0f - u * u * (3.0f - 2.0f * u);
}

} // namespace

bool SculptMesh::set_mesh(const Ref<Mesh> &p_mesh) {
	source = p_mesh;
	output.unref();
	surfaces.clear();
	rest.clear();
	rest_normals.clear();
	colors.clear();
	bones.clear();
	weights.clear();
	triangles.clear();
	bones_per_vertex = 0;
	edited = false;
	dirty = false;
	posed_valid = false;
	if (p_mesh.is_null()) {
		return false;
	}
	// Bones per vertex: 8 if any surface has them so, else 4 (or none).
	for (int s = 0; s < p_mesh->get_surface_count(); s++) {
		const Array arrays = p_mesh->surface_get_arrays(s);
		if (arrays.size() > Mesh::ARRAY_WEIGHTS && arrays[Mesh::ARRAY_BONES].get_type() != Variant::NIL) {
			const int64_t n = PackedVector3Array(arrays[Mesh::ARRAY_VERTEX]).size();
			const int64_t b = PackedInt32Array(arrays[Mesh::ARRAY_BONES]).size();
			if (n > 0) {
				bones_per_vertex = std::max(bones_per_vertex, (int)(b / n));
			}
		}
	}
	for (int s = 0; s < p_mesh->get_surface_count(); s++) {
		const Ref<ArrayMesh> typed = p_mesh;
		if (typed.is_valid() && typed->surface_get_primitive_type(s) != Mesh::PRIMITIVE_TRIANGLES) {
			continue;
		}
		const Array arrays = p_mesh->surface_get_arrays(s);
		const PackedVector3Array v = arrays[Mesh::ARRAY_VERTEX];
		if (v.is_empty()) {
			continue;
		}
		Surface surface;
		surface.first_vertex = (int)rest.size();
		surface.vertex_count = (int)v.size();
		surface.arrays = arrays;
		surface.material = p_mesh->surface_get_material(s);
		Ref<ArrayMesh> array_mesh = p_mesh;
		if (array_mesh.is_valid()) {
			surface.name = array_mesh->surface_get_name(s);
			surface.flags = (uint64_t)array_mesh->surface_get_format(s) & (uint64_t)Mesh::ARRAY_FLAG_USE_8_BONE_WEIGHTS;
		}
		const PackedVector3Array n = arrays[Mesh::ARRAY_NORMAL];
		const PackedColorArray c = arrays[Mesh::ARRAY_COLOR];
		const PackedInt32Array b = arrays[Mesh::ARRAY_BONES];
		const Variant w_variant = arrays[Mesh::ARRAY_WEIGHTS];
		PackedFloat32Array w;
		if (w_variant.get_type() == Variant::PACKED_FLOAT32_ARRAY) {
			w = w_variant;
		} else if (w_variant.get_type() == Variant::PACKED_FLOAT64_ARRAY) {
			const PackedFloat64Array w64 = w_variant;
			w.resize(w64.size());
			for (int64_t i = 0; i < w64.size(); i++) {
				w.set(i, (float)w64[i]);
			}
		}
		const int per = v.size() > 0 && b.size() > 0 ? (int)(b.size() / v.size()) : 0;
		for (int64_t i = 0; i < v.size(); i++) {
			rest.push_back(v[i]);
			rest_normals.push_back(i < n.size() ? n[i] : Vector3(0, 1, 0));
			colors.push_back(i < c.size() ? c[i] : Color(1, 1, 1));
			for (int k = 0; k < bones_per_vertex; k++) {
				const bool has = k < per && i * per + k < b.size();
				bones.push_back(has ? b[i * per + k] : 0);
				weights.push_back(has && i * per + k < w.size() ? w[i * per + k] : 0.0f);
			}
		}
		const PackedInt32Array index = arrays[Mesh::ARRAY_INDEX];
		if (index.is_empty()) {
			for (int i = 0; i + 2 < (int)v.size(); i += 3) {
				for (int k = 0; k < 3; k++) {
					triangles.push_back(surface.first_vertex + i + k);
				}
			}
		} else {
			for (int64_t i = 0; i + 2 < index.size(); i += 3) {
				for (int k = 0; k < 3; k++) {
					triangles.push_back(surface.first_vertex + index[i + k]);
				}
			}
		}
		surfaces.push_back(surface);
	}
	if (rest.empty()) {
		return false;
	}
	build_topology();
	return true;
}

void SculptMesh::build_topology() {
	const int n = (int)rest.size();
	// Points: vertices at the same place (to a ten-thousandth of the mesh's size).
	Vector3 lo = rest[0], hi = rest[0];
	for (const Vector3 &p : rest) {
		lo = lo.min(p);
		hi = hi.max(p);
	}
	const float cell = std::max((hi - lo).length() * 1e-4f, 1e-6f);
	std::unordered_map<uint64_t, int> at;
	at.reserve(n * 2);
	point_of.assign(n, -1);
	point_rest.clear();
	point_first.clear();
	for (int i = 0; i < n; i++) {
		const Vector3 q = (rest[i] - lo) / cell;
		const uint64_t key = ((uint64_t)std::llround(q.x) & 0x1fffff) | (((uint64_t)std::llround(q.y) & 0x1fffff) << 21) | (((uint64_t)std::llround(q.z) & 0x1fffff) << 42);
		auto it = at.find(key);
		if (it == at.end()) {
			at.emplace(key, (int)point_rest.size());
			point_of[i] = (int)point_rest.size();
			point_rest.push_back(rest[i]);
			point_first.push_back(i);
		} else {
			point_of[i] = it->second;
		}
	}
	const int points = (int)point_rest.size();
	auto csr = [points](const std::vector<std::vector<int>> &p_lists, std::vector<int> &r_start, std::vector<int> &r_list) {
		r_start.assign(points + 1, 0);
		r_list.clear();
		for (int p = 0; p < points; p++) {
			r_start[p] = (int)r_list.size();
			r_list.insert(r_list.end(), p_lists[p].begin(), p_lists[p].end());
		}
		r_start[points] = (int)r_list.size();
	};
	std::vector<std::vector<int>> lists(points);
	for (int i = 0; i < n; i++) {
		lists[point_of[i]].push_back(i);
	}
	csr(lists, point_vertex_start, point_vertex_list);
	for (auto &l : lists) {
		l.clear();
	}
	const int tris = (int)triangles.size() / 3;
	for (int t = 0; t < tris; t++) {
		for (int k = 0; k < 3; k++) {
			std::vector<int> &l = lists[point_of[triangles[t * 3 + k]]];
			if (l.empty() || l.back() != t) {
				l.push_back(t);
			}
		}
	}
	csr(lists, point_tri_start, point_tri_list);
	for (auto &l : lists) {
		l.clear();
	}
	for (int t = 0; t < tris; t++) {
		for (int k = 0; k < 3; k++) {
			const int a = point_of[triangles[t * 3 + k]], b = point_of[triangles[t * 3 + (k + 1) % 3]];
			if (a != b) {
				lists[a].push_back(b);
				lists[b].push_back(a);
			}
		}
	}
	for (auto &l : lists) {
		std::sort(l.begin(), l.end());
		l.erase(std::unique(l.begin(), l.end()), l.end());
	}
	csr(lists, neighbour_start, neighbour_list);
	posed.assign(points, Vector3());
	point_skin.assign(points, Basis());
	posed_valid = false;
}

// --- Posing -------------------------------------------------------------------------------

void SculptMesh::set_pose(const std::vector<Transform3D> &p_skin) {
	if (!is_skinned()) {
		if (!posed_valid) {
			update_posed();
		}
		return;
	}
	if (posed_valid && p_skin.size() == skin.size()) {
		bool same = true;
		for (size_t i = 0; i < skin.size() && same; i++) {
			same = skin[i] == p_skin[i];
		}
		if (same) {
			return;
		}
	}
	skin = p_skin;
	posed_valid = false;
	update_posed();
}

void SculptMesh::update_posed() {
	const int points = (int)point_rest.size();
	posed.resize(points);
	point_skin.resize(points);
	for (int p = 0; p < points; p++) {
		pose_point(p);
	}
	posed_valid = true;
}

void SculptMesh::pose_point(int p) {
	const Vector3 &x = point_rest[p];
	if (!is_skinned() || skin.empty()) {
		posed[p] = x;
		point_skin[p] = Basis();
		return;
	}
	const int v = point_first[p];
	Transform3D blended = Transform3D(Basis(Vector3(), Vector3(), Vector3()), Vector3());
	float total = 0.0f;
	for (int k = 0; k < bones_per_vertex; k++) {
		const float w = weights[v * bones_per_vertex + k];
		const int b = bones[v * bones_per_vertex + k];
		if (w <= 0.0f || b < 0 || b >= (int)skin.size()) {
			continue;
		}
		const Transform3D &m = skin[b];
		for (int a = 0; a < 3; a++) {
			blended.basis.rows[a] += m.basis.rows[a] * w;
		}
		blended.origin += m.origin * w;
		total += w;
	}
	if (total <= 1e-6f) {
		posed[p] = x;
		point_skin[p] = Basis();
		return;
	}
	if (std::abs(total - 1.0f) > 1e-3f) {
		for (int a = 0; a < 3; a++) {
			blended.basis.rows[a] /= total;
		}
		blended.origin /= total;
	}
	posed[p] = blended.xform(x);
	point_skin[p] = blended.basis;
}

void SculptMesh::rest_posed(const std::vector<Transform3D> &p_skin, std::vector<Vector3> &r_points) const {
	r_points.resize(point_rest.size());
	for (int p = 0; p < (int)point_rest.size(); p++) {
		const Vector3 &x = point_rest[p];
		if (!is_skinned() || p_skin.empty()) {
			r_points[p] = x;
			continue;
		}
		const int v = point_first[p];
		Vector3 sum;
		float total = 0.0f;
		for (int k = 0; k < bones_per_vertex; k++) {
			const float w = weights[v * bones_per_vertex + k];
			const int b = bones[v * bones_per_vertex + k];
			if (w > 0.0f && b >= 0 && b < (int)p_skin.size()) {
				sum += p_skin[b].xform(x) * w;
				total += w;
			}
		}
		r_points[p] = total > 1e-6f ? sum / total : x;
	}
}

Vector3 SculptMesh::to_rest(int p, const Vector3 &p_move) const {
	if (!is_skinned() || skin.empty()) {
		return p_move;
	}
	const Basis &b = point_skin[p];
	const float det = b.determinant();
	return std::abs(det) > 1e-8f ? b.inverse().xform(p_move) : p_move;
}

Vector3 SculptMesh::posed_normal(int p) const {
	const Vector3 n = rest_normals[point_first[p]];
	if (!is_skinned() || skin.empty()) {
		return n;
	}
	// Normals go by the inverse transpose (the same as the basis for turns).
	const Basis &b = point_skin[p];
	const float det = b.determinant();
	const Vector3 out = std::abs(det) > 1e-8f ? b.inverse().transposed().xform(n) : n;
	return out.length_squared() > 1e-12f ? out.normalized() : n;
}

void SculptMesh::posed_bounds(Vector3 &r_lo, Vector3 &r_hi) {
	if (!posed_valid) {
		update_posed();
	}
	if (posed.empty()) {
		r_lo = r_hi = Vector3();
		return;
	}
	r_lo = r_hi = posed[0];
	for (const Vector3 &p : posed) {
		r_lo = r_lo.min(p);
		r_hi = r_hi.max(p);
	}
}

double SculptMesh::raycast(const Vector3 &p_from, const Vector3 &p_dir, double p_max) {
	if (!posed_valid) {
		update_posed();
	}
	const Vector3 d = p_dir.normalized();
	double best = p_max;
	bool hit = false;
	const int tris = (int)triangles.size() / 3;
	for (int t = 0; t < tris; t++) {
		const Vector3 &a = posed[point_of[triangles[t * 3]]];
		const Vector3 &b = posed[point_of[triangles[t * 3 + 1]]];
		const Vector3 &c = posed[point_of[triangles[t * 3 + 2]]];
		// Möller–Trumbore, both sides.
		const Vector3 e1 = b - a, e2 = c - a;
		const Vector3 pv = d.cross(e2);
		const float det = e1.dot(pv);
		if (std::abs(det) < 1e-12f) {
			continue;
		}
		const float inv = 1.0f / det;
		const Vector3 tv = p_from - a;
		const float u = tv.dot(pv) * inv;
		if (u < 0.0f || u > 1.0f) {
			continue;
		}
		const Vector3 qv = tv.cross(e1);
		const float v = d.dot(qv) * inv;
		if (v < 0.0f || u + v > 1.0f) {
			continue;
		}
		const float dist = e2.dot(qv) * inv;
		if (dist >= 0.0f && dist < best) {
			best = dist;
			hit = true;
		}
	}
	return hit ? best : -1.0;
}

// --- Editing ------------------------------------------------------------------------------

void SculptMesh::begin_edit() {
	if (!posed_valid) {
		update_posed();
	}
}

void SculptMesh::moved(const std::vector<int> &p_points) {
	if (p_points.empty()) {
		return;
	}
	for (int p : p_points) {
		for (int k = point_vertex_start[p]; k < point_vertex_start[p + 1]; k++) {
			rest[point_vertex_list[k]] = point_rest[p];
		}
	}
	renormal(p_points);
	// Posed again (the ones that moved: the rest keep theirs).
	for (int p : p_points) {
		pose_point(p);
	}
	edited = true;
	dirty = true;
	version++;
}

void SculptMesh::renormal(const std::vector<int> &p_points) {
	// The moved points' triangles' corners all get new normals.
	std::vector<int> touched;
	touched.reserve(p_points.size() * 4);
	std::vector<char> seen(point_rest.size(), 0);
	for (int p : p_points) {
		for (int k = neighbour_start[p]; k < neighbour_start[p + 1]; k++) {
			const int q = neighbour_list[k];
			if (!seen[q]) {
				seen[q] = 1;
				touched.push_back(q);
			}
		}
		if (!seen[p]) {
			seen[p] = 1;
			touched.push_back(p);
		}
	}
	for (int p : touched) {
		Vector3 sum;
		for (int k = point_tri_start[p]; k < point_tri_start[p + 1]; k++) {
			const int t = point_tri_list[k];
			const Vector3 &a = point_rest[point_of[triangles[t * 3]]];
			const Vector3 &b = point_rest[point_of[triangles[t * 3 + 1]]];
			const Vector3 &c = point_rest[point_of[triangles[t * 3 + 2]]];
			sum += (b - a).cross(c - a); // (area weighted)
		}
		if (sum.length_squared() < 1e-20f) {
			continue;
		}
		const Vector3 n = sum.normalized();
		for (int k = point_vertex_start[p]; k < point_vertex_start[p + 1]; k++) {
			rest_normals[point_vertex_list[k]] = n;
		}
	}
}

bool SculptMesh::brush(const Vector3 &p_center, double p_radius, double p_strength, int p_mode,
		bool p_plane_set, const Vector3 &p_plane_point, const Vector3 &p_plane_normal, const Color &p_color) {
	if (point_rest.empty() || p_radius <= 0.0 || p_mode == CLONE || p_mode == PAINT) {
		return false;
	}
	begin_edit();
	const float r = (float)p_radius;
	const float strength = (float)p_strength;
	// The points within reach, and their weights.
	std::vector<int> in;
	std::vector<float> w;
	Vector3 area_normal, area_center;
	float area_weight = 0.0f;
	for (int p = 0; p < (int)posed.size(); p++) {
		const Vector3 d = posed[p] - p_center;
		const float t = brush_distance(d) / r;
		if (t >= 1.0f) {
			continue;
		}
		const float wt = p_mode == INFLATE ? inflate_falloff(t) : brush_falloff(t);
		if (wt <= 0.0f) {
			continue;
		}
		in.push_back(p);
		w.push_back(wt);
		area_normal += posed_normal(p) * wt;
		area_center += posed[p] * wt;
		area_weight += wt;
	}
	if (in.empty()) {
		return false;
	}
	area_center /= area_weight;
	area_normal = area_normal.length_squared() > 1e-12f ? area_normal.normalized() : Vector3(0, 1, 0);
	// Layer measures from where the stroke began.
	if (p_mode == LAYER && layer_serial != brush_options().stroke_serial) {
		layer_serial = brush_options().stroke_serial;
		layer_rest = point_rest;
	}
	std::vector<Vector3> moves(in.size());
	switch (p_mode) {
		case ADD:
		case SUBTRACT: {
			const float sign = p_mode == SUBTRACT ? -1.0f : 1.0f;
			for (size_t i = 0; i < in.size(); i++) {
				moves[i] = area_normal * (sign * strength * w[i]);
			}
		} break;
		case INFLATE: {
			for (size_t i = 0; i < in.size(); i++) {
				moves[i] = posed_normal(in[i]) * (strength * w[i]);
			}
		} break;
		case SMOOTH: {
			const float k = std::clamp(std::abs(strength) * 0.5f, 0.0f, 1.0f);
			for (size_t i = 0; i < in.size(); i++) {
				const int p = in[i];
				const int count = neighbour_start[p + 1] - neighbour_start[p];
				if (count == 0) {
					continue;
				}
				Vector3 avg;
				for (int j = neighbour_start[p]; j < neighbour_start[p + 1]; j++) {
					avg += posed[neighbour_list[j]];
				}
				avg /= (float)count;
				Vector3 move = (avg - posed[p]) * (k * w[i]);
				if (strength < 0.0f) {
					move = -move; // (sharpen)
				}
				moves[i] = move;
			}
		} break;
		case FLATTEN:
		case CLAY: {
			Vector3 point = area_center, normal = area_normal;
			if (p_plane_set && p_mode == FLATTEN) {
				point = p_plane_point;
				normal = p_plane_normal.normalized();
			}
			if (p_mode == CLAY) {
				point += normal * (r * 0.15f * (strength >= 0.0f ? 1.0f : -1.0f));
			}
			const float k = std::clamp(std::abs(strength) * 0.5f, 0.0f, 1.0f);
			const int mode = p_mode == CLAY ? (strength >= 0.0f ? FLATTEN_FILL : FLATTEN_SCRAPE) : brush_options().flatten_mode;
			for (size_t i = 0; i < in.size(); i++) {
				const float height = (posed[in[i]] - point).dot(normal);
				if ((mode == FLATTEN_FILL && height >= 0.0f) || (mode == FLATTEN_SCRAPE && height <= 0.0f)) {
					continue;
				}
				moves[i] = normal * (-height * k * w[i]);
			}
		} break;
		case PINCH: {
			const float k = std::clamp(std::abs(strength) * 0.3f, 0.0f, 1.0f) * (strength >= 0.0f ? 1.0f : -1.0f);
			for (size_t i = 0; i < in.size(); i++) {
				Vector3 to = p_center - posed[in[i]];
				to -= area_normal * to.dot(area_normal);
				moves[i] = to * (k * w[i]);
			}
		} break;
		case LAYER: {
			const float height = brush_options().layer_height * layer_scale * (strength >= 0.0f ? 1.0f : -1.0f);
			const float k = std::clamp(std::abs(strength) * 0.5f, 0.0f, 1.0f);
			for (size_t i = 0; i < in.size(); i++) {
				const int p = in[i];
				// Where it was at the stroke's start, posed now, and raised by
				// the height along its normal: no farther than that.
				const Vector3 start_rest = p < (int)layer_rest.size() ? layer_rest[p] : point_rest[p];
				const Vector3 start = posed[p] + (is_skinned() && !skin.empty() ? point_skin[p].xform(start_rest - point_rest[p]) : start_rest - point_rest[p]);
				const Vector3 n = posed_normal(p);
				const float done = (posed[p] - start).dot(n);
				const float left = height - done;
				if ((height >= 0.0f && left <= 0.0f) || (height < 0.0f && left >= 0.0f)) {
					continue;
				}
				moves[i] = n * (left * k * w[i]);
			}
		} break;
		default:
			return false;
	}
	std::vector<int> changed;
	for (size_t i = 0; i < in.size(); i++) {
		if (moves[i].length_squared() < 1e-14f) {
			continue;
		}
		const int p = in[i];
		point_rest[p] += to_rest(p, moves[i]);
		changed.push_back(p);
	}
	moved(changed);
	return !changed.empty();
}

bool SculptMesh::paint(const Vector3 &p_center, double p_radius, const Color &p_color, double p_opacity, double p_hardness, double p_scatter, int p_seed) {
	if (point_rest.empty() || p_radius <= 0.0) {
		return false;
	}
	begin_edit();
	const float r = (float)p_radius;
	const float opacity = std::clamp((float)p_opacity, 0.0f, 1.0f);
	bool any = false;
	for (int p = 0; p < (int)posed.size(); p++) {
		const float t = brush_distance(posed[p] - p_center) / r;
		const float wt = paint_weight(t, (float)p_hardness) * opacity;
		if (wt <= 0.0f) {
			continue;
		}
		for (int k = point_vertex_start[p]; k < point_vertex_start[p + 1]; k++) {
			const int v = point_vertex_list[k];
			if (p_scatter > 0.0 && scatter_hash(v, p_seed) < p_scatter) {
				continue;
			}
			const Color before = colors[v];
			Color after = before.lerp(p_color, wt);
			after.a = before.a;
			colors[v] = after;
			any = true;
		}
	}
	if (any) {
		edited = true;
		dirty = true;
		version++;
	}
	return any;
}

int SculptMesh::fill(const Vector3 &p_center, double p_threshold, const Color &p_color, double p_opacity, double p_scatter, int p_seed) {
	if (point_rest.empty()) {
		return 0;
	}
	begin_edit();
	// The point nearest the centre starts it.
	int start = -1;
	float nearest = 1e30f;
	for (int p = 0; p < (int)posed.size(); p++) {
		const float d = posed[p].distance_squared_to(p_center);
		if (d < nearest) {
			nearest = d;
			start = p;
		}
	}
	if (start < 0) {
		return 0;
	}
	const Color from = colors[point_first[start]];
	const float threshold = (float)std::max(p_threshold, 0.0);
	auto close = [&](const Color &c) {
		return std::abs(c.r - from.r) <= threshold && std::abs(c.g - from.g) <= threshold && std::abs(c.b - from.b) <= threshold;
	};
	const float opacity = std::clamp((float)p_opacity, 0.0f, 1.0f);
	std::vector<char> seen(point_rest.size(), 0);
	std::vector<int> stack{ start };
	seen[start] = 1;
	int count = 0;
	while (!stack.empty()) {
		const int p = stack.back();
		stack.pop_back();
		bool matched = false;
		for (int k = point_vertex_start[p]; k < point_vertex_start[p + 1]; k++) {
			const int v = point_vertex_list[k];
			if (!close(colors[v])) {
				continue;
			}
			matched = true;
			if (p_scatter > 0.0 && scatter_hash(v, p_seed) < p_scatter) {
				continue;
			}
			Color after = colors[v].lerp(p_color, opacity);
			after.a = colors[v].a;
			colors[v] = after;
			count++;
		}
		if (!matched) {
			continue;
		}
		for (int k = neighbour_start[p]; k < neighbour_start[p + 1]; k++) {
			const int q = neighbour_list[k];
			if (!seen[q]) {
				seen[q] = 1;
				stack.push_back(q);
			}
		}
	}
	if (count > 0) {
		edited = true;
		dirty = true;
		version++;
	}
	return count;
}

void SculptMesh::begin_grab() {
	begin_edit();
	grab_posed = posed;
	grab_rest = point_rest;
}

bool SculptMesh::warp(const std::vector<Vector3> &p_centers, const std::vector<Vector3> &p_deltas, double p_radius, bool p_grab) {
	const int count = (int)std::min(p_centers.size(), p_deltas.size());
	if (point_rest.empty() || count == 0 || p_radius <= 0.0) {
		return false;
	}
	begin_edit();
	if (p_grab && grab_posed.size() != posed.size()) {
		return false;
	}
	const float r = (float)p_radius;
	std::vector<int> changed;
	for (int p = 0; p < (int)posed.size(); p++) {
		Vector3 move;
		bool reached = false;
		for (int i = 0; i < count; i++) {
			// A grab moves each point from where it was when the grab began;
			// a snake hook from where it is, by this step.
			const Vector3 from = p_grab ? p_centers[i] : p_centers[i] - p_deltas[i];
			const Vector3 at = p_grab ? grab_posed[p] : posed[p];
			const float t = brush_distance(at - from) / r;
			const float wt = brush_falloff(t);
			if (wt > 0.0f) {
				move += p_deltas[i] * wt;
				reached = true;
			}
		}
		if (p_grab) {
			// From the grab's start: where it goes now (and back, out of reach).
			const Vector3 target_rest = grab_rest[p] + to_rest(p, move);
			if (!target_rest.is_equal_approx(point_rest[p])) {
				point_rest[p] = target_rest;
				changed.push_back(p);
			}
		} else if (reached && move.length_squared() > 1e-14f) {
			point_rest[p] += to_rest(p, move);
			changed.push_back(p);
		}
	}
	moved(changed);
	return !changed.empty();
}

bool SculptMesh::twist(const std::vector<Vector3> &p_centers, const std::vector<Basis> &p_bases, double p_radius) {
	const int count = (int)std::min(p_centers.size(), p_bases.size());
	if (point_rest.empty() || count == 0 || p_radius <= 0.0) {
		return false;
	}
	begin_edit();
	if (grab_posed.size() != posed.size()) {
		begin_grab();
	}
	const float r = (float)p_radius;
	std::vector<int> changed;
	for (int p = 0; p < (int)posed.size(); p++) {
		Vector3 move;
		for (int i = 0; i < count; i++) {
			const Vector3 rel = grab_posed[p] - p_centers[i];
			const float wt = brush_falloff(brush_distance(rel) / r);
			if (wt > 0.0f) {
				move += (p_bases[i].xform(rel) - rel) * wt;
			}
		}
		const Vector3 target_rest = grab_rest[p] + to_rest(p, move);
		if (!target_rest.is_equal_approx(point_rest[p])) {
			point_rest[p] = target_rest;
			changed.push_back(p);
		}
	}
	moved(changed);
	return !changed.empty();
}

void SculptMesh::end_grab() {
	grab_posed.clear();
	grab_rest.clear();
}

bool SculptMesh::commit() {
	if (!dirty || surfaces.empty()) {
		return false;
	}
	dirty = false;
	if (output.is_null()) {
		output.instantiate();
	} else {
		output->clear_surfaces();
	}
	for (const Surface &s : surfaces) {
		Array arrays = s.arrays.duplicate(false);
		PackedVector3Array v, n;
		PackedColorArray c;
		v.resize(s.vertex_count);
		n.resize(s.vertex_count);
		c.resize(s.vertex_count);
		for (int i = 0; i < s.vertex_count; i++) {
			v.set(i, rest[s.first_vertex + i]);
			n.set(i, rest_normals[s.first_vertex + i]);
			c.set(i, colors[s.first_vertex + i]);
		}
		arrays[Mesh::ARRAY_VERTEX] = v;
		arrays[Mesh::ARRAY_NORMAL] = n;
		arrays[Mesh::ARRAY_COLOR] = c;
		arrays[Mesh::ARRAY_TANGENT] = Variant(); // (no longer matches the normals)
		output->add_surface_from_arrays(Mesh::PRIMITIVE_TRIANGLES, arrays, Array(), Dictionary(), (BitField<Mesh::ArrayFormat>)s.flags);
		const int index = output->get_surface_count() - 1;
		if (s.material.is_valid()) {
			output->surface_set_material(index, s.material);
		}
		if (!s.name.is_empty()) {
			output->surface_set_name(index, s.name);
		}
	}
	return true;
}

// --- Data -----------------------------------------------------------------------------------

Dictionary SculptMesh::get_edits() const {
	Dictionary out;
	const int n = (int)rest.size();
	PackedByteArray raw;
	raw.resize((int64_t)n * 16);
	uint8_t *w = raw.ptrw();
	for (int i = 0; i < n; i++) {
		const float xyz[3] = { rest[i].x, rest[i].y, rest[i].z };
		std::memcpy(w + i * 16, xyz, 12);
		const Color &c = colors[i];
		w[i * 16 + 12] = (uint8_t)std::lround(std::clamp(c.r, 0.0f, 1.0f) * 255.0f);
		w[i * 16 + 13] = (uint8_t)std::lround(std::clamp(c.g, 0.0f, 1.0f) * 255.0f);
		w[i * 16 + 14] = (uint8_t)std::lround(std::clamp(c.b, 0.0f, 1.0f) * 255.0f);
		w[i * 16 + 15] = (uint8_t)std::lround(std::clamp(c.a, 0.0f, 1.0f) * 255.0f);
	}
	out["count"] = n;
	out["size"] = raw.size();
	out["data"] = raw.compress(FileAccess::COMPRESSION_ZSTD);
	return out;
}

bool SculptMesh::set_edits(const Dictionary &p_edits) {
	const int n = (int)p_edits.get("count", -1);
	if (n != (int)rest.size() || n <= 0) {
		return false;
	}
	const PackedByteArray packed = p_edits.get("data", PackedByteArray());
	const int64_t size = (int64_t)p_edits.get("size", 0);
	const PackedByteArray raw = packed.decompress(size, FileAccess::COMPRESSION_ZSTD);
	if (raw.size() != (int64_t)n * 16) {
		return false;
	}
	const uint8_t *r = raw.ptr();
	for (int i = 0; i < n; i++) {
		float xyz[3];
		std::memcpy(xyz, r + i * 16, 12);
		rest[i] = Vector3(xyz[0], xyz[1], xyz[2]);
		colors[i] = Color(r[i * 16 + 12] / 255.0f, r[i * 16 + 13] / 255.0f, r[i * 16 + 14] / 255.0f, r[i * 16 + 15] / 255.0f);
	}
	std::vector<int> all(point_rest.size());
	for (int p = 0; p < (int)point_rest.size(); p++) {
		point_rest[p] = rest[point_first[p]];
		all[p] = p;
	}
	posed_valid = false;
	renormal(all);
	update_posed();
	edited = true;
	dirty = true;
	version++;
	return true;
}

Ref<SculptMesh> SculptMesh::duplicate_mesh() const {
	Ref<SculptMesh> copy;
	copy.instantiate();
	copy->source = source;
	copy->surfaces = surfaces;
	copy->rest = rest;
	copy->rest_normals = rest_normals;
	copy->colors = colors;
	copy->point_of = point_of;
	copy->bones = bones;
	copy->weights = weights;
	copy->bones_per_vertex = bones_per_vertex;
	copy->point_rest = point_rest;
	copy->point_first = point_first;
	copy->point_vertex_start = point_vertex_start;
	copy->point_vertex_list = point_vertex_list;
	copy->neighbour_start = neighbour_start;
	copy->neighbour_list = neighbour_list;
	copy->point_tri_start = point_tri_start;
	copy->point_tri_list = point_tri_list;
	copy->triangles = triangles;
	copy->skin = skin;
	copy->posed = posed;
	copy->point_skin = point_skin;
	copy->posed_valid = posed_valid;
	copy->edited = edited;
	copy->version = version;
	copy->layer_scale = layer_scale;
	return copy;
}

void SculptMesh::copy_state_from(const Ref<SculptMesh> &p_from) {
	if (p_from.is_null() || p_from->rest.size() != rest.size()) {
		return;
	}
	rest = p_from->rest;
	rest_normals = p_from->rest_normals;
	colors = p_from->colors;
	point_rest = p_from->point_rest;
	posed_valid = false;
	update_posed();
	edited = p_from->edited;
	dirty = true;
	version++;
}

void SculptMesh::_bind_methods() {
	ClassDB::bind_method(D_METHOD("set_mesh", "mesh"), &SculptMesh::set_mesh);
	ClassDB::bind_method(D_METHOD("get_source_mesh"), &SculptMesh::get_source_mesh);
	ClassDB::bind_method(D_METHOD("get_output_mesh"), &SculptMesh::get_output_mesh);
	ClassDB::bind_method(D_METHOD("is_edited"), &SculptMesh::is_edited);
	ClassDB::bind_method(D_METHOD("get_version"), &SculptMesh::get_version);
	ClassDB::bind_method(D_METHOD("get_vertex_count"), &SculptMesh::get_vertex_count);
	ClassDB::bind_method(D_METHOD("get_edits"), &SculptMesh::get_edits);
	ClassDB::bind_method(D_METHOD("set_edits", "edits"), &SculptMesh::set_edits);
	ClassDB::bind_method(D_METHOD("duplicate_mesh"), &SculptMesh::duplicate_mesh);
	ClassDB::bind_method(D_METHOD("copy_state_from", "from"), &SculptMesh::copy_state_from);
	ClassDB::bind_method(D_METHOD("commit"), &SculptMesh::commit);
}
