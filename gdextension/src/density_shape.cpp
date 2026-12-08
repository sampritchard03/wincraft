#include "density_shape.h"
#include "primitive.h"

#include "parallel.h"
#include "sculpt_terrain.h"

#include <godot_cpp/core/class_db.hpp>
#include <godot_cpp/core/error_macros.hpp>
#include <godot_cpp/classes/mesh.hpp>
#include <godot_cpp/variant/packed_color_array.hpp>
#include <godot_cpp/variant/packed_int32_array.hpp>
#include <godot_cpp/variant/packed_vector3_array.hpp>
#include <godot_cpp/variant/plane.hpp>

#include <algorithm>
#include <functional>
#include <cmath>
#include <cstring>

using namespace godot;

namespace {

constexpr int ZSTD = 2; // FileAccess.COMPRESSION_ZSTD

// A repeatable pseudo-random number in [0, 1) per point and call (as the
// terrain's brushes use): added before rounding, small changes add up on
// average instead of always rounding away.
float dither(int x, int y, int z, uint32_t p_serial) {
	uint32_t h = (uint32_t)x * 0x8DA6B343u ^ (uint32_t)y * 0xD8163841u ^ (uint32_t)z * 0xCB1AB31Fu ^ p_serial * 0x9E3779B9u;
	h ^= h >> 15;
	h *= 0x2C1B3C6Du;
	h ^= h >> 12;
	return (float)(h & 0xFFFFFF) / (float)0x1000000;
}

// The closest point of triangle abc to p, as barycentric weights.
Vector3 closest_on_triangle(const Vector3 &p, const Vector3 &a, const Vector3 &b, const Vector3 &c) {
	const Vector3 ab = b - a, ac = c - a, ap = p - a;
	const float d1 = ab.dot(ap), d2 = ac.dot(ap);
	if (d1 <= 0.0f && d2 <= 0.0f) {
		return Vector3(1, 0, 0);
	}
	const Vector3 bp = p - b;
	const float d3 = ab.dot(bp), d4 = ac.dot(bp);
	if (d3 >= 0.0f && d4 <= d3) {
		return Vector3(0, 1, 0);
	}
	const float vc = d1 * d4 - d3 * d2;
	if (vc <= 0.0f && d1 >= 0.0f && d3 <= 0.0f) {
		const float v = d1 / (d1 - d3);
		return Vector3(1 - v, v, 0);
	}
	const Vector3 cp = p - c;
	const float d5 = ab.dot(cp), d6 = ac.dot(cp);
	if (d6 >= 0.0f && d5 <= d6) {
		return Vector3(0, 0, 1);
	}
	const float vb = d5 * d2 - d1 * d6;
	if (vb <= 0.0f && d2 >= 0.0f && d6 <= 0.0f) {
		const float w = d2 / (d2 - d6);
		return Vector3(1 - w, 0, w);
	}
	const float va = d3 * d6 - d5 * d4;
	if (va <= 0.0f && (d4 - d3) >= 0.0f && (d5 - d6) >= 0.0f) {
		const float w = (d4 - d3) / ((d4 - d3) + (d5 - d6));
		return Vector3(0, 1 - w, w);
	}
	const float denom = 1.0f / (va + vb + vc);
	const float v = vb * denom, w = vc * denom;
	return Vector3(1 - v - w, v, w);
}

// The solid angle triangle abc covers seen from p (signed by its winding).
float solid_angle(const Vector3 &p, const Vector3 &a, const Vector3 &b, const Vector3 &c) {
	const Vector3 x = a - p, y = b - p, z = c - p;
	const float lx = x.length(), ly = y.length(), lz = z.length();
	const float num = x.dot(y.cross(z));
	const float den = lx * ly * lz + x.dot(y) * lz + x.dot(z) * ly + y.dot(z) * lx;
	return 2.0f * std::atan2(num, den);
}

// How each material behaves in a body: density (relative to a colour,
// 1), bounce and friction.
struct MaterialPhysics {
	float density, bounce, friction;
};
MaterialPhysics material_physics(MaterialId p_material) {
	if (is_color_material(p_material)) {
		return { 1.0f, 0.6f, 0.5f };
	}
	switch (p_material) {
		case MAT_GRASS:
			return { 0.7f, 0.3f, 0.8f };
		case MAT_DIRT:
			return { 0.9f, 0.2f, 0.8f };
		case MAT_STONE:
			return { 1.6f, 0.35f, 0.6f };
		case MAT_SAND:
			return { 1.1f, 0.05f, 0.9f };
		case MAT_WOOD:
			return { 0.6f, 0.45f, 0.6f };
		case MAT_COBBLESTONE:
			return { 1.5f, 0.3f, 0.7f };
		case MAT_CLOTH:
			return { 0.4f, 0.15f, 0.9f };
		case MAT_SPONGE:
			return { 0.25f, 0.95f, 0.8f };
		case MAT_STAR:
			return { 0.8f, 0.4f, 0.5f };
		case MAT_SKY:
			return { 0.3f, 0.3f, 0.4f };
		case MAT_CHIGGIN:
			return { 0.5f, 0.5f, 0.7f };
		case MAT_CRYSTAL:
		case MAT_HEATED_CRYSTAL:
			return { 1.3f, 0.5f, 0.25f }; // (hard and slippery)
		case MAT_SUPERHEATED_CRYSTAL:
			return { 1.2f, 0.2f, 0.4f };
		case MAT_COAL_ORE:
			return { 1.3f, 0.3f, 0.6f };
		case MAT_IRON_ORE:
			return { 2.4f, 0.3f, 0.6f };
		case MAT_GOLD_ORE:
			return { 3.0f, 0.25f, 0.6f };
		case MAT_SLIME:
			return { 0.8f, 0.9f, 0.95f }; // (bouncy, sticky)
		default:
			return { 1.0f, 0.4f, 0.6f };
	}
}

// Mass units per cubic voxel of density 1.
constexpr double MASS_PER_VOXEL = 0.01;

MaterialId material_of_color(const Color &p_color) {
	auto channel = [](float v) { return std::clamp((int)std::lround(v * 31.0f), 0, 31); };
	return color_material(channel(p_color.r), channel(p_color.g), channel(p_color.b));
}

// A grid's points (x fastest), clamped to it.
Vector3i clamp_point(const Vector3i &p_point, const Vector3i &p_size) {
	return p_point.clamp(Vector3i(), p_size - Vector3i(1, 1, 1));
}

} // namespace

void DensityShape::changed() {
	version++;
	emit_changed();
}

// --- Properties ----------------------------------------------------------------------

void DensityShape::set_size(const Vector3i &p_size) {
	size = Vector3i(std::clamp(p_size.x, 1, MAX_SIZE), std::clamp(p_size.y, 1, MAX_SIZE), std::clamp(p_size.z, 1, MAX_SIZE));
	rest.assign(count(), -DENSITY_CLAMP);
	materials.assign(count(), MAT_STONE);
	changed();
}

void DensityShape::set_rest(const PackedByteArray &p_bytes) {
	rest.assign(count(), -DENSITY_CLAMP);
	const int64_t n = std::min<int64_t>(p_bytes.size(), (int64_t)rest.size());
	for (int64_t i = 0; i < n; i++) {
		rest[i] = (int8_t)p_bytes[i] * DENSITY_STEP;
	}
	changed();
}

PackedByteArray DensityShape::get_rest() const {
	PackedByteArray bytes;
	bytes.resize((int64_t)rest.size());
	uint8_t *w = bytes.ptrw();
	for (size_t i = 0; i < rest.size(); i++) {
		w[i] = (uint8_t)quantize_density(rest[i]);
	}
	return bytes;
}

void DensityShape::set_materials(const PackedByteArray &p_bytes) {
	materials.assign(count(), MAT_STONE);
	const int64_t n = std::min<int64_t>(p_bytes.size() / 2, (int64_t)materials.size());
	for (int64_t i = 0; i < n; i++) {
		materials[i] = (MaterialId)(p_bytes[2 * i] | p_bytes[2 * i + 1] << 8);
	}
	changed();
}

PackedByteArray DensityShape::get_materials() const {
	PackedByteArray bytes;
	bytes.resize((int64_t)materials.size() * 2);
	uint8_t *w = bytes.ptrw();
	for (size_t i = 0; i < materials.size(); i++) {
		w[2 * i] = (uint8_t)(materials[i] & 0xFF);
		w[2 * i + 1] = (uint8_t)(materials[i] >> 8);
	}
	return bytes;
}

// --- Parts ---------------------------------------------------------------------------

namespace {

// How much a transform scales lengths (its columns' average length).
float scale_of(const Transform3D &p_transform) {
	const Basis &b = p_transform.basis;
	return std::max((b.get_column(0).length() + b.get_column(1).length() + b.get_column(2).length()) / 3.0f, 1e-6f);
}

// A part's name for its mirror image: left and right swapped where it says
// which it is, else "_mirror" after it.
String mirror_name(const String &p_name) {
	static const char *pairs[][2] = { { "_l", "_r" }, { "_L", "_R" }, { ".l", ".r" }, { "left", "right" }, { "Left", "Right" }, { "LEFT", "RIGHT" } };
	for (const auto &pair : pairs) {
		for (int side = 0; side < 2; side++) {
			const String from = pair[side], to = pair[1 - side];
			if (from.length() <= 2 ? p_name.ends_with(from) : p_name.contains(from)) {
				return from.length() <= 2 ? p_name.substr(0, p_name.length() - from.length()) + to : p_name.replace(from, to);
			}
		}
	}
	return p_name + String("_mirror");
}

} // namespace

void DensityShape::parts_changed() {
	parts_version++;
	edited = true;
	emit_changed();
}

String DensityShape::get_part_name(int p_part) const {
	if (p_part == 0) {
		return root_name;
	}
	return p_part > 0 && p_part <= (int)parts.size() ? parts[p_part - 1].name : String();
}

String DensityShape::unique_part_name(const String &p_name, int p_except) const {
	String base = p_name.strip_edges().validate_node_name().replace(" ", "_");
	if (base.is_empty()) {
		base = "part";
	}
	auto taken = [&](const String &p_candidate) {
		for (int k = 0; k < get_part_count(); k++) {
			if (k != p_except && get_part_name(k) == p_candidate) {
				return true;
			}
		}
		return false;
	};
	String name = base;
	for (int n = 2; taken(name); n++) {
		name = base + itos(n);
	}
	return name;
}

String DensityShape::set_part_name(int p_part, const String &p_name) {
	ERR_FAIL_INDEX_V(p_part, get_part_count(), String());
	const String name = unique_part_name(p_name, p_part);
	if (p_part == 0) {
		root_name = name;
	} else {
		parts[p_part - 1].name = name;
	}
	parts_changed();
	return name;
}

int DensityShape::find_part(const String &p_name) const {
	for (int k = 0; k < get_part_count(); k++) {
		if (get_part_name(k) == p_name) {
			return k;
		}
	}
	return -1;
}

int DensityShape::get_part_parent(int p_part) const {
	return p_part > 0 && p_part <= (int)parts.size() ? parts[p_part - 1].parent : -1;
}

Transform3D DensityShape::get_part_pivot(int p_part) const {
	return p_part > 0 && p_part <= (int)parts.size() ? parts[p_part - 1].pivot : Transform3D();
}

void DensityShape::set_part_pivot(int p_part, const Transform3D &p_pivot) {
	ERR_FAIL_COND(p_part <= 0 || p_part > (int)parts.size());
	parts[p_part - 1].pivot = p_pivot;
	parts_changed();
}

void DensityShape::move_part_pivot(int p_part, const Vector3 &p_point) {
	ERR_FAIL_COND(p_part <= 0 || p_part > (int)parts.size());
	Part &part = parts[p_part - 1];
	Transform3D moved = part.pivot;
	moved.origin = p_point;
	// Old part space -> new: the same basis, so a shift.
	const Transform3D shift = moved.affine_inverse() * part.pivot;
	if (part.shape.is_valid()) {
		part.shape->origin = shift.xform(part.shape->origin);
		part.shape->changed();
	}
	for (Part &child : parts) {
		if (child.parent == p_part) {
			child.pivot = shift * child.pivot;
		}
	}
	part.pivot = moved;
	parts_changed();
}

Ref<DensityShape> DensityShape::get_part_shape(int p_part) const {
	if (p_part == 0) {
		return Ref<DensityShape>(const_cast<DensityShape *>(this));
	}
	return p_part > 0 && p_part <= (int)parts.size() ? parts[p_part - 1].shape : Ref<DensityShape>();
}

Transform3D DensityShape::get_part_rest_transform(int p_part) const {
	Transform3D t;
	for (int k = p_part, guard = 0; k > 0 && k <= (int)parts.size() && guard <= MAX_PARTS; guard++) {
		t = parts[k - 1].pivot * t;
		k = parts[k - 1].parent;
	}
	return t;
}

int DensityShape::add_part(const String &p_name, int p_parent, const Vector3 &p_point) {
	if (get_part_count() >= MAX_PARTS) {
		return -1;
	}
	Part part;
	part.parent = std::clamp(p_parent, 0, get_part_count() - 1);
	part.name = unique_part_name(p_name, -1);
	part.pivot = Transform3D(Basis(), p_point);
	part.shape.instantiate();
	const Ref<DensityShape> parent = get_part_shape(part.parent);
	const double vs = parent.is_valid() ? parent->voxel_size : voxel_size;
	part.shape->voxel_size = vs;
	part.shape->size = Vector3i(2, 2, 2);
	part.shape->origin = Vector3(-0.5f, -0.5f, -0.5f) * (float)vs;
	part.shape->rest.assign(8, -DENSITY_CLAMP);
	part.shape->materials.assign(8, MAT_STONE);
	part.shape->edited = true;
	parts.push_back(part);
	parts_changed();
	return (int)parts.size();
}

void DensityShape::remove_part(int p_part, bool p_keep_solid) {
	ERR_FAIL_COND(p_part <= 0 || p_part > (int)parts.size());
	const Part part = parts[p_part - 1];
	if (p_keep_solid && part.shape.is_valid() && !part.shape->is_empty()) {
		// Into its parent's grid, where it is at rest.
		const Ref<DensityShape> parent = get_part_shape(part.parent);
		parent->join(*part.shape.ptr(), part.pivot, (float)blend_radius);
	}
	for (Part &child : parts) {
		if (child.parent == p_part) {
			child.parent = part.parent;
			child.pivot = part.pivot * child.pivot;
		}
	}
	parts.erase(parts.begin() + (p_part - 1));
	for (Part &other : parts) {
		if (other.parent > p_part) {
			other.parent--;
		}
	}
	parts_version += (part.shape.is_valid() ? part.shape->get_version() : 0) + 1; // (the model version never goes back)
	parts_changed();
}

void DensityShape::set_blend_radius(double p_value) {
	blend_radius = std::clamp(p_value, 0.0, 64.0);
	parts_changed();
}

int64_t DensityShape::get_model_version() const {
	int64_t v = version + parts_version;
	for (const Part &p : parts) {
		if (p.shape.is_valid()) {
			v += p.shape->get_version();
		}
	}
	return v;
}

void DensityShape::get_box(Vector3 &r_lo, Vector3 &r_hi, float p_margin) const {
	r_lo = origin - Vector3(p_margin, p_margin, p_margin);
	r_hi = origin + Vector3(size - Vector3i(1, 1, 1)) * (float)voxel_size + Vector3(p_margin, p_margin, p_margin);
}

bool DensityShape::is_empty() const {
	for (float d : rest) {
		if (d > 0.0f) {
			return false;
		}
	}
	return true;
}

Vector4 DensityShape::solid_sphere() const {
	if (sphere_version != version) {
		sphere_version = version;
		Vector3i lo, hi;
		if (solid_box(0.0f, lo, hi)) {
			const float vs = (float)voxel_size;
			const Vector3 a = origin + Vector3(lo) * vs, b = origin + Vector3(hi) * vs;
			const Vector3 c = (a + b) * 0.5f;
			sphere_cache = Vector4(c.x, c.y, c.z, (b - a).length() * 0.5f + vs);
		} else {
			sphere_cache = Vector4(0, 0, 0, -1);
		}
	}
	return sphere_cache;
}

bool DensityShape::solid_box(float p_threshold, Vector3i &r_lo, Vector3i &r_hi) const {
	r_lo = size;
	r_hi = Vector3i(-1, -1, -1);
	if (rest.size() != count()) {
		return false;
	}
	for (int z = 0; z < size.z; z++) {
		for (int y = 0; y < size.y; y++) {
			for (int x = 0; x < size.x; x++) {
				if (rest[index(x, y, z)] >= p_threshold) {
					r_lo = r_lo.min(Vector3i(x, y, z));
					r_hi = r_hi.max(Vector3i(x, y, z));
				}
			}
		}
	}
	return r_hi.x >= 0;
}

float DensityShape::model_density(const Vector3 &p_point, const std::vector<Transform3D> &p_posed, int *r_part) const {
	float best = -1e30f, d = -1e30f;
	for (int k = 0; k < get_part_count(); k++) {
		const Ref<DensityShape> s = get_part_shape(k);
		if (s.is_null() || s->rest.empty()) {
			continue;
		}
		const Transform3D t = k < (int)p_posed.size() ? p_posed[k] : get_part_rest_transform(k);
		const float dk = s->sample_local(t.affine_inverse().xform(p_point)) * (float)s->voxel_size * scale_of(t);
		if (dk > best) {
			best = dk;
			if (r_part != nullptr) {
				*r_part = k;
			}
		}
		d = d <= -1e29f ? dk : density_smooth_union(d, dk, (float)blend_radius);
	}
	return d;
}

double DensityShape::_model_density(const Vector3 &p_point, const Array &p_posed) const {
	std::vector<Transform3D> posed;
	for (int64_t i = 0; i < p_posed.size(); i++) {
		posed.push_back(p_posed[i]);
	}
	return model_density(p_point, posed);
}

bool DensityShape::assign_to_part(const Vector3 &p_center, double p_radius, int p_into, const std::vector<Transform3D> &p_posed) {
	if (p_into < 0 || p_into >= get_part_count() || p_radius <= 0.0 || get_part_count() < 2) {
		return false;
	}
	auto posed = [&](int k) { return k < (int)p_posed.size() ? p_posed[k] : get_part_rest_transform(k); };
	const Ref<DensityShape> into = get_part_shape(p_into);
	const Transform3D into_t = posed(p_into), into_inv = into_t.affine_inverse();
	const float into_scale = scale_of(into_t);
	const Vector3 c_into = into_inv.xform(p_center);
	const float r_into = (float)p_radius / into_scale;
	const float C = DENSITY_CLAMP;
	bool any = false;
	for (int k = 0; k < get_part_count(); k++) {
		if (k == p_into) {
			continue;
		}
		const Ref<DensityShape> from = get_part_shape(k);
		if (from.is_null() || from->rest.empty()) {
			continue;
		}
		const Transform3D from_t = posed(k), from_inv = from_t.affine_inverse();
		const float from_scale = scale_of(from_t);
		const Vector3 c_from = from_inv.xform(p_center);
		const float r_from = (float)p_radius / from_scale;
		const float fvs = (float)from->voxel_size;
		// What of it the brush covers (grid points), if any is solid.
		Vector3i lo, hi;
		bool solid = false;
		for (int a = 0; a < 3; a++) {
			lo[a] = std::max((int)std::floor((c_from[a] - r_from - from->origin[a]) / fvs) - 1, 0);
			hi[a] = std::min((int)std::ceil((c_from[a] + r_from - from->origin[a]) / fvs) + 1, from->size[a] - 1);
		}
		if (lo.x > hi.x || lo.y > hi.y || lo.z > hi.z) {
			continue;
		}
		Vector3 solid_lo(1e30f, 1e30f, 1e30f), solid_hi(-1e30f, -1e30f, -1e30f);
		for (int z = lo.z; z <= hi.z; z++) {
			for (int y = lo.y; y <= hi.y; y++) {
				for (int x = lo.x; x <= hi.x; x++) {
					const Vector3 p = from->origin + Vector3((float)x, (float)y, (float)z) * fvs;
					if (from->rest[from->index(x, y, z)] > -2.0f && p.distance_to(c_from) <= r_from + fvs) {
						solid = true;
						const Vector3 q = into_inv.xform(from_t.xform(p));
						solid_lo = solid_lo.min(q);
						solid_hi = solid_hi.max(q);
					}
				}
			}
		}
		if (!solid) {
			continue;
		}
		// Room for it in the part it joins.
		const float room = 2.0f * (float)into->voxel_size;
		into->fit(solid_lo - Vector3(room, room, room), solid_hi + Vector3(room, room, room), true);
		const float ivs = (float)into->voxel_size;
		// The part it joins takes what the brush covers (as dense as it was,
		// cut off at the brush's edge).
		const Transform3D into_to_from = from_inv * into_t;
		const float to_into = fvs * from_scale / (ivs * into_scale); // its voxels -> the joined part's
		Vector3i ilo, ihi;
		for (int a = 0; a < 3; a++) {
			ilo[a] = std::max((int)std::floor((std::max(c_into[a] - r_into, solid_lo[a] - room) - into->origin[a]) / ivs), 0);
			ihi[a] = std::min((int)std::ceil((std::min(c_into[a] + r_into, solid_hi[a] + room) - into->origin[a]) / ivs), into->size[a] - 1);
		}
		const std::vector<float> into_before = into->rest;
		bool joined = false;
		for (int z = ilo.z; z <= ihi.z; z++) {
			for (int y = ilo.y; y <= ihi.y; y++) {
				for (int x = ilo.x; x <= ihi.x; x++) {
					const Vector3 p = into->origin + Vector3((float)x, (float)y, (float)z) * ivs;
					const float in_brush = (r_into - p.distance_to(c_into)) / ivs;
					if (in_brush < -C) {
						continue;
					}
					const Vector3 q = into_to_from.xform(p);
					const float v = std::min(from->sample_local(q) * to_into, in_brush);
					const size_t i = into->index(x, y, z);
					if (v > into->rest[i]) {
						if (v > -2.0f) {
							const Vector3i g = clamp_point(Vector3i(((q - from->origin) / fvs).round()), from->size);
							into->materials[i] = from->materials[from->index(g.x, g.y, g.z)];
						}
						into->rest[i] = std::clamp(v, -C, C);
						joined = true;
					}
				}
			}
		}
		if (joined) {
			into->repair(into->rest, into_before, ilo, ihi);
			into->edited = true;
			into->changed();
		}
		// And it leaves the part it was in.
		const std::vector<float> from_before = from->rest;
		bool cut = false;
		for (int z = lo.z; z <= hi.z; z++) {
			for (int y = lo.y; y <= hi.y; y++) {
				for (int x = lo.x; x <= hi.x; x++) {
					const Vector3 p = from->origin + Vector3((float)x, (float)y, (float)z) * fvs;
					const float outside = (p.distance_to(c_from) - r_from) / fvs;
					const size_t i = from->index(x, y, z);
					if (outside < from->rest[i]) {
						from->rest[i] = std::clamp(outside, -C, C);
						cut = true;
					}
				}
			}
		}
		if (cut) {
			from->repair(from->rest, from_before, lo, hi);
			from->edited = true;
			from->changed();
		}
		any |= joined || cut;
	}
	if (any) {
		parts_changed();
	}
	return any;
}

bool DensityShape::_assign_to_part(const Vector3 &p_center, double p_radius, int p_into, const Array &p_posed) {
	std::vector<Transform3D> posed;
	for (int64_t i = 0; i < p_posed.size(); i++) {
		posed.push_back(p_posed[i]);
	}
	return assign_to_part(p_center, p_radius, p_into, posed);
}

void DensityShape::join(const DensityShape &p_from, const Transform3D &p_from_to_this, float p_smooth) {
	Vector3i slo, shi;
	if (!p_from.solid_box(-2.0f, slo, shi)) {
		return;
	}
	const Transform3D &t = p_from_to_this;
	const Transform3D inv = t.affine_inverse();
	const float pvs = (float)p_from.voxel_size;
	Vector3 lo(1e30f, 1e30f, 1e30f), hi(-1e30f, -1e30f, -1e30f);
	for (int c = 0; c < 8; c++) {
		const Vector3i g((c & 1) ? shi.x : slo.x, (c & 2) ? shi.y : slo.y, (c & 4) ? shi.z : slo.z);
		const Vector3 q = t.xform(p_from.origin + Vector3(g) * pvs);
		lo = lo.min(q);
		hi = hi.max(q);
	}
	const float room = 2.0f * (float)voxel_size + p_smooth;
	fit(lo - Vector3(room, room, room), hi + Vector3(room, room, room), true);
	const float ovs = (float)voxel_size;
	const float to_this = pvs * scale_of(t) / ovs;
	const float k_this = p_smooth / ovs;
	const float C = DENSITY_CLAMP;
	Vector3i glo, ghi;
	for (int a = 0; a < 3; a++) {
		glo[a] = std::max((int)std::floor((lo[a] - room - origin[a]) / ovs), 0);
		ghi[a] = std::min((int)std::ceil((hi[a] + room - origin[a]) / ovs), size[a] - 1);
	}
	const std::vector<float> before = rest;
	for (int z = glo.z; z <= ghi.z; z++) {
		for (int y = glo.y; y <= ghi.y; y++) {
			for (int x = glo.x; x <= ghi.x; x++) {
				const Vector3 q = inv.xform(origin + Vector3((float)x, (float)y, (float)z) * ovs);
				const float v = p_from.sample_local(q) * to_this;
				const size_t i = index(x, y, z);
				if (v > rest[i] && v > -2.0f) {
					const Vector3i g = clamp_point(Vector3i(((q - p_from.origin) / pvs).round()), p_from.size);
					materials[i] = p_from.materials[p_from.index(g.x, g.y, g.z)];
				}
				rest[i] = std::clamp(density_smooth_union(rest[i], v, k_this), -C, C);
			}
		}
	}
	repair(rest, before, glo, ghi);
	edited = true;
	changed();
}

const GlowPatch &DensityShape::glow_patch() const {
	if (glow_version == version) {
		return glow_cache;
	}
	glow_version = version;
	GlowSum sum;
	if (!rest.empty() && materials.size() == rest.size()) {
		const float vs = (float)voxel_size;
		for (int z = 0; z < size.z; z++) {
			for (int y = 0; y < size.y; y++) {
				for (int x = 0; x < size.x; x++) {
					const size_t i = index(x, y, z);
					if (materials[i] == MAT_STAR && rest[i] > 0.0f) {
						sum.add(origin + Vector3((float)x, (float)y, (float)z) * vs, Vector3(), 1.0f);
					}
				}
			}
		}
		glow_cache = sum.patch(vs * vs * vs);
	} else {
		glow_cache = GlowPatch();
	}
	return glow_cache;
}

Ref<DensityShape> DensityShape::merged() const {
	if (parts.empty()) {
		return Ref<DensityShape>(const_cast<DensityShape *>(this));
	}
	const int64_t v = get_model_version();
	if (merged_cache.is_valid() && merged_version == v) {
		return merged_cache;
	}
	// The root's grid, every part's joined on in turn where it is at rest
	// (smoothly, as they're drawn).
	Ref<DensityShape> out;
	out.instantiate();
	copy_grid_to(*out.ptr());
	for (int k = 1; k < get_part_count(); k++) {
		const Ref<DensityShape> part = get_part_shape(k);
		if (part.is_valid()) {
			out->join(*part.ptr(), get_part_rest_transform(k), (float)blend_radius);
		}
	}
	out->edited = true;
	out->changed();
	merged_cache = out;
	merged_version = v;
	return out;
}

// Saved parts: one entry per part beyond the root in each array.
void DensityShape::set_part_shapes(const Array &p_shapes) {
	parts.resize(std::min<int64_t>(p_shapes.size(), MAX_PARTS - 1));
	for (size_t k = 0; k < parts.size(); k++) {
		parts[k].shape = p_shapes[k];
		if (parts[k].shape.is_null()) {
			parts[k].shape.instantiate();
		}
	}
	parts_version++;
}

Array DensityShape::get_part_shapes() const {
	Array a;
	for (const Part &p : parts) {
		a.push_back(p.shape);
	}
	return a;
}

void DensityShape::set_part_names(const PackedStringArray &p_names) {
	if ((int64_t)parts.size() < p_names.size()) {
		parts.resize(std::min<int64_t>(p_names.size(), MAX_PARTS - 1));
	}
	for (size_t k = 0; k < parts.size() && (int64_t)k < p_names.size(); k++) {
		parts[k].name = p_names[k];
	}
	parts_version++;
}

PackedStringArray DensityShape::get_part_names() const {
	PackedStringArray a;
	for (const Part &p : parts) {
		a.push_back(p.name);
	}
	return a;
}

void DensityShape::set_part_parents(const PackedInt32Array &p_parents) {
	if ((int64_t)parts.size() < p_parents.size()) {
		parts.resize(std::min<int64_t>(p_parents.size(), MAX_PARTS - 1));
	}
	for (size_t k = 0; k < parts.size() && (int64_t)k < p_parents.size(); k++) {
		// (A parent comes before its children.)
		parts[k].parent = std::clamp((int)p_parents[k], 0, (int)k);
	}
	parts_version++;
}

PackedInt32Array DensityShape::get_part_parents() const {
	PackedInt32Array a;
	for (const Part &p : parts) {
		a.push_back(p.parent);
	}
	return a;
}

void DensityShape::set_part_pivots(const Array &p_pivots) {
	if ((int64_t)parts.size() < p_pivots.size()) {
		parts.resize(std::min<int64_t>(p_pivots.size(), MAX_PARTS - 1));
	}
	for (size_t k = 0; k < parts.size() && (int64_t)k < p_pivots.size(); k++) {
		parts[k].pivot = p_pivots[k];
	}
	parts_version++;
}

Array DensityShape::get_part_pivots() const {
	Array a;
	for (const Part &p : parts) {
		a.push_back(p.pivot);
	}
	return a;
}

void DensityShape::set_root_name(const String &p_name) {
	root_name = p_name.is_empty() ? String("body") : p_name;
	parts_version++;
}

// --- Making shapes -------------------------------------------------------------------

Ref<DensityShape> DensityShape::make_sphere(double p_radius, int p_material, int p_stripe_material, double p_voxel_size) {
	Ref<DensityShape> shape;
	shape.instantiate();
	const double vs = std::max(p_voxel_size, 0.01);
	const int n = std::min((int)std::ceil(2.0 * p_radius / vs) + 5, MAX_SIZE);
	shape->voxel_size = vs;
	shape->size = Vector3i(n, n, n);
	shape->origin = Vector3(1, 1, 1) * (float)(-(n - 1) * 0.5 * vs);
	shape->rest.assign(shape->count(), 0.0f);
	shape->materials.assign(shape->count(), (MaterialId)std::max(p_material, 0));
	for (int z = 0; z < n; z++) {
		for (int y = 0; y < n; y++) {
			for (int x = 0; x < n; x++) {
				const Vector3 p = shape->origin + Vector3((float)x, (float)y, (float)z) * (float)vs;
				const size_t i = shape->index(x, y, z);
				shape->rest[i] = std::clamp((float)((p_radius - p.length()) / vs), -DENSITY_CLAMP, DENSITY_CLAMP);
				if (p_stripe_material >= 0 && std::abs(p.y) < 0.22 * p_radius) {
					shape->materials[i] = (MaterialId)p_stripe_material;
				}
			}
		}
	}
	shape->changed();
	return shape;
}

void DensityShape::bake_mesh(const PackedVector3Array &p_triangles, const PackedColorArray &p_colors, double p_voxel_size, double p_margin) {
	ERR_FAIL_COND_MSG(p_triangles.size() < 3, "DensityShape.bake_mesh(): no triangles.");
	Vector3 lo(1e30f, 1e30f, 1e30f), hi(-1e30f, -1e30f, -1e30f);
	for (int64_t i = 0; i < p_triangles.size(); i++) {
		lo = lo.min(p_triangles[i]);
		hi = hi.max(p_triangles[i]);
	}
	const Vector3 margin = Vector3(1, 1, 1) * (float)p_margin;
	lo -= margin;
	hi += margin;
	const Vector3 extent = hi - lo;
	double vs = std::max(p_voxel_size, 0.01);
	vs = std::max(vs, (double)std::max({ extent.x, extent.y, extent.z }) / (MAX_SIZE - 1));
	voxel_size = vs;
	origin = lo;
	size = Vector3i((int)std::ceil(extent.x / vs) + 1, (int)std::ceil(extent.y / vs) + 1, (int)std::ceil(extent.z / vs) + 1);
	size = size.min(Vector3i(MAX_SIZE, MAX_SIZE, MAX_SIZE));
	const size_t n = count();
	rest.assign(n, -DENSITY_CLAMP);
	materials.assign(n, MAT_STONE);
	const bool has_colors = p_colors.size() == p_triangles.size();
	const Vector3 *t = p_triangles.ptr();
	const int64_t tri_count = p_triangles.size() / 3;
	for (int z = 0; z < size.z; z++) {
		for (int y = 0; y < size.y; y++) {
			for (int x = 0; x < size.x; x++) {
				const Vector3 p = origin + Vector3((float)x, (float)y, (float)z) * (float)vs;
				float best = 1e30f, winding = 0.0f;
				int64_t best_tri = -1;
				Vector3 best_bary;
				for (int64_t j = 0; j < tri_count; j++) {
					const Vector3 &a = t[3 * j], &b = t[3 * j + 1], &c = t[3 * j + 2];
					winding += solid_angle(p, a, b, c);
					const Vector3 bary = closest_on_triangle(p, a, b, c);
					const float d2 = (a * bary.x + b * bary.y + c * bary.z - p).length_squared();
					if (d2 < best) {
						best = d2;
						best_tri = j;
						best_bary = bary;
					}
				}
				// Inside: the surface winds round the point (robust to
				// small holes, either triangle winding).
				const bool inside = std::abs(winding) / (4.0f * (float)Math_PI) > 0.5f;
				const float d = std::sqrt(best) / (float)vs;
				const size_t i = index(x, y, z);
				rest[i] = std::clamp(inside ? d : -d, -DENSITY_CLAMP, DENSITY_CLAMP);
				if (has_colors && best_tri >= 0) {
					const Color c = p_colors[3 * best_tri] * best_bary.x + p_colors[3 * best_tri + 1] * best_bary.y + p_colors[3 * best_tri + 2] * best_bary.z;
					materials[i] = material_of_color(c);
				}
			}
		}
	}
	edited = true;
	changed();
}

void DensityShape::copy_grid_to(DensityShape &r_into) const {
	r_into.size = size;
	r_into.origin = origin;
	r_into.voxel_size = voxel_size;
	r_into.rest = rest;
	r_into.materials = materials;
	r_into.edited = edited;
	if (has_detail()) {
		r_into.detail_size = detail_size;
		r_into.detail_origin = detail_origin;
		r_into.detail_voxel_size = detail_voxel_size;
		r_into.detail_rest = detail_rest;
		r_into.detail_materials = detail_materials;
		r_into.detail_version = r_into.version;
	}
}

// --- Detail ----------------------------------------------------------------------------

void DensityShape::set_detail_grid(const Vector3i &p_size, const Vector3 &p_origin, double p_voxel_size, std::vector<float> &&p_density, std::vector<MaterialId> &&p_materials) {
	ERR_FAIL_COND(p_density.size() != (size_t)p_size.x * p_size.y * p_size.z || p_materials.size() != p_density.size());
	detail_size = p_size;
	detail_origin = p_origin;
	detail_voxel_size = p_voxel_size;
	detail_rest = std::move(p_density);
	detail_materials = std::move(p_materials);
	for (float &d : detail_rest) {
		d = std::clamp(d, -DENSITY_CLAMP, DENSITY_CLAMP);
	}
	density_redistance(detail_rest, detail_size);
	detail_version = version;
}

namespace {
// Trilinear on a grid (as DensityShape::sample_grid()).
float sample_detail(const std::vector<float> &v, const Vector3i &p_size, const Vector3 &p_grid) {
	const Vector3 hi((float)(p_size.x - 1), (float)(p_size.y - 1), (float)(p_size.z - 1));
	const Vector3 c = p_grid.clamp(Vector3(), hi);
	auto at = [&](int x, int y, int z) { return v[((size_t)z * p_size.y + y) * p_size.x + x]; };
	const int x0 = std::min((int)c.x, p_size.x - 1), y0 = std::min((int)c.y, p_size.y - 1), z0 = std::min((int)c.z, p_size.z - 1);
	const int x1 = std::min(x0 + 1, p_size.x - 1), y1 = std::min(y0 + 1, p_size.y - 1), z1 = std::min(z0 + 1, p_size.z - 1);
	const float fx = c.x - x0, fy = c.y - y0, fz = c.z - z0;
	auto lerp = [](float a, float b, float t) { return a + (b - a) * t; };
	const float d = lerp(lerp(lerp(at(x0, y0, z0), at(x1, y0, z0), fx), lerp(at(x0, y1, z0), at(x1, y1, z0), fx), fy),
			lerp(lerp(at(x0, y0, z1), at(x1, y0, z1), fx), lerp(at(x0, y1, z1), at(x1, y1, z1), fx), fy), fz);
	return d - (p_grid - c).length();
}
} // namespace

double DensityShape::get_fine_density(const Vector3 &p_local) const {
	if (!has_detail()) {
		return get_density(p_local);
	}
	return sample_detail(detail_rest, detail_size, (p_local - detail_origin) / (float)detail_voxel_size) * detail_voxel_size;
}

int DensityShape::get_fine_material_at(const Vector3 &p_local) const {
	if (!has_detail()) {
		return get_material_at(p_local);
	}
	const Vector3 g = (p_local - detail_origin) / (float)detail_voxel_size;
	const Vector3i p = Vector3i((int)std::lround(g.x), (int)std::lround(g.y), (int)std::lround(g.z)).clamp(Vector3i(), detail_size - Vector3i(1, 1, 1));
	return detail_materials[((size_t)p.z * detail_size.y + p.y) * detail_size.x + p.x];
}

void DensityShape::get_fine_grid(Vector3i &r_size, Vector3 &r_origin, double &r_voxel_size, std::vector<float> &r_density, std::vector<MaterialId> &r_materials) const {
	if (has_detail()) {
		r_size = detail_size;
		r_origin = detail_origin;
		r_voxel_size = detail_voxel_size;
		r_density = detail_rest;
		r_materials = detail_materials;
	} else {
		r_size = size;
		r_origin = origin;
		r_voxel_size = voxel_size;
		r_density = rest;
		r_materials = materials;
	}
}

void DensityShape::set_detail(const Dictionary &p_detail) {
	detail_rest.clear();
	detail_materials.clear();
	detail_version = -1;
	if (p_detail.is_empty()) {
		return;
	}
	const Vector3i n = p_detail.get("size", Vector3i());
	if (n.x < 1 || n.y < 1 || n.z < 1 || (int64_t)n.x * n.y * n.z > 64 * 1024 * 1024) {
		return;
	}
	const int64_t count = (int64_t)n.x * n.y * n.z;
	const PackedByteArray rest_bytes = ((PackedByteArray)p_detail.get("rest", PackedByteArray())).decompress(count, ZSTD);
	const PackedByteArray material_bytes = ((PackedByteArray)p_detail.get("materials", PackedByteArray())).decompress(count * 2, ZSTD);
	if (rest_bytes.size() != count || material_bytes.size() != count * 2) {
		return;
	}
	detail_size = n;
	detail_origin = p_detail.get("origin", Vector3());
	detail_voxel_size = p_detail.get("voxel_size", 1.0);
	detail_rest.resize(count);
	detail_materials.resize(count);
	for (int64_t i = 0; i < count; i++) {
		detail_rest[i] = (int8_t)rest_bytes[i] * DENSITY_STEP;
		detail_materials[i] = (MaterialId)(material_bytes[2 * i] | material_bytes[2 * i + 1] << 8);
	}
	detail_version = version; // (set after the grid when loading: see _bind_methods())
}

Dictionary DensityShape::get_detail() const {
	Dictionary d;
	if (!has_detail()) {
		return d;
	}
	PackedByteArray rest_bytes, material_bytes;
	rest_bytes.resize((int64_t)detail_rest.size());
	material_bytes.resize((int64_t)detail_materials.size() * 2);
	for (size_t i = 0; i < detail_rest.size(); i++) {
		rest_bytes.set((int64_t)i, (uint8_t)quantize_density(detail_rest[i]));
		material_bytes.set(2 * (int64_t)i, (uint8_t)(detail_materials[i] & 0xFF));
		material_bytes.set(2 * (int64_t)i + 1, (uint8_t)(detail_materials[i] >> 8));
	}
	d["size"] = detail_size;
	d["origin"] = detail_origin;
	d["voxel_size"] = detail_voxel_size;
	d["rest"] = rest_bytes.compress(ZSTD);
	d["materials"] = material_bytes.compress(ZSTD);
	return d;
}

Ref<DensityShape> DensityShape::duplicate_shape() const {
	Ref<DensityShape> copy;
	copy.instantiate();
	copy_grid_to(*copy.ptr());
	copy->root_name = root_name;
	copy->blend_radius = blend_radius;
	copy->parts = parts;
	for (Part &p : copy->parts) {
		if (p.shape.is_valid()) {
			p.shape = p.shape->duplicate_shape();
		}
	}
	return copy;
}

Ref<DensityShape> DensityShape::resampled(double p_voxel_size) const {
	Ref<DensityShape> copy = resampled_grid(p_voxel_size);
	copy->root_name = root_name;
	copy->blend_radius = blend_radius;
	copy->parts = parts;
	for (Part &p : copy->parts) {
		if (p.shape.is_valid()) {
			p.shape = p.shape->resampled_grid(p_voxel_size);
		}
	}
	return copy;
}

Ref<DensityShape> DensityShape::resampled_grid(double p_voxel_size) const {
	Ref<DensityShape> copy;
	copy.instantiate();
	Vector3i slo, shi;
	if (rest.empty() || !solid_box(-2.0f, slo, shi)) {
		copy_grid_to(*copy.ptr());
		return copy;
	}
	const Vector3 lo(slo), hi(shi);
	const float C = DENSITY_CLAMP;
	const float old_vs = (float)voxel_size;
	// A couple of old voxels' room round it.
	const Vector3 room(2.0f, 2.0f, 2.0f);
	const Vector3 blo = origin + (lo - room) * old_vs, bhi = origin + (hi + room) * old_vs;
	double vs = std::clamp(p_voxel_size, 0.01, MAX_VOXEL_SIZE);
	Vector3i n;
	for (;;) {
		const Vector3 extent = (bhi - blo) / (float)vs;
		n = Vector3i((int)std::ceil(extent.x) + 1, (int)std::ceil(extent.y) + 1, (int)std::ceil(extent.z) + 1);
		if ((n.x <= MAX_SIZE && n.y <= MAX_SIZE && n.z <= MAX_SIZE) || vs * 2.0 > MAX_VOXEL_SIZE) {
			break;
		}
		vs *= 2.0;
	}
	n = n.clamp(Vector3i(2, 2, 2), Vector3i(MAX_SIZE, MAX_SIZE, MAX_SIZE));
	const float k = old_vs / (float)vs; // old voxels -> new
	const size_t ncount = (size_t)n.x * n.y * n.z;
	copy->size = n;
	copy->origin = blo;
	copy->voxel_size = vs;
	copy->rest.resize(ncount);
	copy->materials.resize(ncount);
	for (int z = 0; z < n.z; z++) {
		for (int y = 0; y < n.y; y++) {
			for (int x = 0; x < n.x; x++) {
				const size_t j = ((size_t)z * n.y + y) * n.x + x;
				const Vector3 q = (blo + Vector3((float)x, (float)y, (float)z) * (float)vs - origin) / old_vs;
				copy->rest[j] = std::clamp(sample_grid(rest, q) * k, -C, C);
				const Vector3i near = clamp_point(Vector3i((int)std::lround(q.x), (int)std::lround(q.y), (int)std::lround(q.z)), size);
				copy->materials[j] = materials.empty() ? (MaterialId)MAT_STONE : materials[index(near.x, near.y, near.z)];
			}
		}
	}
	density_redistance(copy->rest, n);
	copy->edited = true;
	return copy;
}

Ref<DensityShape> DensityShape::mirrored_grid(const Vector3 &p_point, const Vector3 &p_normal, bool p_whole) const {
	Ref<DensityShape> copy;
	copy.instantiate();
	if (rest.empty() || p_normal.length_squared() < 1e-12f) {
		copy_grid_to(*copy.ptr());
		return copy;
	}
	const Vector3 N = p_normal.normalized();
	const float C = DENSITY_CLAMP;
	const float old_vs = (float)voxel_size;
	auto side = [&](const Vector3 &p) { return (p - p_point).dot(N); };
	auto reflect = [&](const Vector3 &p) { return p - N * (2.0f * side(p)); };
	// What it holds on the kept side, and that mirrored (all of it, reflected, if p_whole).
	Vector3 lo(1e30f, 1e30f, 1e30f), hi(-1e30f, -1e30f, -1e30f);
	for (int z = 0; z < size.z; z++) {
		for (int y = 0; y < size.y; y++) {
			for (int x = 0; x < size.x; x++) {
				if (rest[index(x, y, z)] < -2.0f) {
					continue;
				}
				const Vector3 p = origin + Vector3((float)x, (float)y, (float)z) * old_vs;
				if (p_whole) {
					lo = lo.min(reflect(p));
					hi = hi.max(reflect(p));
				} else if (side(p) >= -old_vs) {
					lo = lo.min(p).min(reflect(p));
					hi = hi.max(p).max(reflect(p));
				}
			}
		}
	}
	if (lo.x > hi.x) {
		copy_grid_to(*copy.ptr()); // (nothing on the kept side)
		return copy;
	}
	const Vector3 room = Vector3(2.0f, 2.0f, 2.0f) * old_vs;
	Vector3 blo = lo - room, bhi = hi + room;
	double vs = voxel_size;
	Vector3i n;
	for (;;) {
		const Vector3 extent = (bhi - blo) / (float)vs;
		n = Vector3i((int)std::ceil(extent.x) + 1, (int)std::ceil(extent.y) + 1, (int)std::ceil(extent.z) + 1);
		if ((n.x <= MAX_SIZE && n.y <= MAX_SIZE && n.z <= MAX_SIZE) || vs * 2.0 > MAX_VOXEL_SIZE) {
			break;
		}
		vs *= 2.0;
	}
	n = n.clamp(Vector3i(2, 2, 2), Vector3i(MAX_SIZE, MAX_SIZE, MAX_SIZE));
	// (Grid points on the old grid's where nothing was coarsened: the kept
	// side keeps its values exactly.)
	if (vs == voxel_size && !p_whole) {
		const Vector3 shift = ((blo - origin) / old_vs).floor();
		blo = origin + shift * old_vs;
		n = Vector3i((int)std::ceil((bhi.x - blo.x) / old_vs) + 1, (int)std::ceil((bhi.y - blo.y) / old_vs) + 1,
				(int)std::ceil((bhi.z - blo.z) / old_vs) + 1)
					.clamp(Vector3i(2, 2, 2), Vector3i(MAX_SIZE, MAX_SIZE, MAX_SIZE));
	}
	const float k = old_vs / (float)vs;
	const size_t ncount = (size_t)n.x * n.y * n.z;
	copy->size = n;
	copy->origin = blo;
	copy->voxel_size = vs;
	copy->rest.resize(ncount);
	copy->materials.resize(ncount);
	for (int z = 0; z < n.z; z++) {
		for (int y = 0; y < n.y; y++) {
			for (int x = 0; x < n.x; x++) {
				const size_t j = ((size_t)z * n.y + y) * n.x + x;
				const Vector3 b = blo + Vector3((float)x, (float)y, (float)z) * (float)vs;
				const Vector3 from = p_whole || side(b) < 0.0f ? reflect(b) : b;
				const Vector3 q = (from - origin) / old_vs;
				copy->rest[j] = std::clamp(sample_grid(rest, q) * k, -C, C);
				const Vector3i near = clamp_point(Vector3i((int)std::lround(q.x), (int)std::lround(q.y), (int)std::lround(q.z)), size);
				copy->materials[j] = materials.empty() ? (MaterialId)MAT_STONE : materials[index(near.x, near.y, near.z)];
			}
		}
	}
	density_redistance(copy->rest, n);
	copy->edited = true;
	return copy;
}

Ref<DensityShape> DensityShape::mirrored(const Vector3 &p_point, const Vector3 &p_normal) const {
	if (p_normal.length_squared() < 1e-12f) {
		return duplicate_shape();
	}
	const Vector3 N = p_normal.normalized();
	Ref<DensityShape> copy = mirrored_grid(p_point, N, false);
	copy->root_name = root_name;
	copy->blend_radius = blend_radius;
	if (parts.empty()) {
		return copy;
	}
	// Reflection across the plane (model space).
	const Basis reflect_basis(Vector3(1, 0, 0) - N * (2.0f * N.x), Vector3(0, 1, 0) - N * (2.0f * N.y), Vector3(0, 0, 1) - N * (2.0f * N.z));
	auto reflect = [&](const Vector3 &p) { return p - N * (2.0f * (p - p_point).dot(N)); };
	const float eps = 0.5f * (float)voxel_size;
	const int count_parts = get_part_count();
	std::vector<int> kept(count_parts, -1), twin(count_parts, -1); // index in the copy
	std::vector<Transform3D> placed(count_parts), twin_placed(count_parts); // model space, at rest
	kept[0] = 0;
	struct Twin {
		int of;
		Transform3D at;
		Ref<DensityShape> shape;
	};
	std::vector<Twin> twins;
	for (int k = 1; k < count_parts; k++) {
		const Part &part = parts[k - 1];
		const int parent = part.parent;
		if (kept[parent] < 0) {
			continue; // (its parent went: it goes too)
		}
		const Transform3D at = get_part_rest_transform(k);
		// Which side its solid is on (its pivot, if it has none).
		float side_lo = 1e30f, side_hi = -1e30f;
		Vector3i slo, shi;
		if (part.shape.is_valid() && part.shape->solid_box(0.0f, slo, shi)) {
			for (int c = 0; c < 8; c++) {
				const Vector3i g((c & 1) ? shi.x : slo.x, (c & 2) ? shi.y : slo.y, (c & 4) ? shi.z : slo.z);
				const float s = (at.xform(part.shape->origin + Vector3(g) * (float)part.shape->voxel_size) - p_point).dot(N);
				side_lo = std::min(side_lo, s);
				side_hi = std::max(side_hi, s);
			}
		} else {
			side_lo = side_hi = (at.origin - p_point).dot(N);
		}
		if (side_hi <= eps && side_lo < -eps) {
			continue; // on the other side: its twin from this side replaces it, if there is one
		}
		Part copy_part = part;
		copy_part.parent = kept[parent];
		const Vector3 n_local = at.basis.transposed().xform(N).normalized();
		if (side_lo < -eps) {
			// Across the plane: mirrored in place, in its own space.
			copy_part.shape = part.shape.is_valid() ? part.shape->mirrored_grid(at.affine_inverse().xform(p_point), n_local, false) : part.shape;
		} else {
			copy_part.shape = part.shape.is_valid() ? part.shape->duplicate_shape() : part.shape;
			if (side_lo > eps) {
				// Wholly on the kept side: a mirror-image twin on the other.
				const Basis s = Basis(Vector3(1, 0, 0) - n_local * (2.0f * n_local.x), Vector3(0, 1, 0) - n_local * (2.0f * n_local.y), Vector3(0, 0, 1) - n_local * (2.0f * n_local.z));
				Twin t;
				t.of = k;
				t.at = Transform3D(reflect_basis * at.basis * s, reflect(at.origin));
				t.shape = part.shape.is_valid() ? part.shape->mirrored_grid(Vector3(), n_local, true) : part.shape;
				twins.push_back(t);
			}
		}
		copy->parts.push_back(copy_part);
		kept[k] = copy->get_part_count() - 1;
		placed[k] = at;
	}
	for (const Twin &t : twins) {
		if (copy->get_part_count() >= MAX_PARTS) {
			break;
		}
		const int parent = parts[t.of - 1].parent;
		// Hung from its parent's twin, if that has one, else from the parent.
		const int new_parent = twin[parent] >= 0 ? twin[parent] : kept[parent];
		const Transform3D parent_at = copy->get_part_rest_transform(new_parent);
		Part p;
		p.name = copy->unique_part_name(mirror_name(parts[t.of - 1].name), -1);
		p.parent = new_parent;
		p.pivot = parent_at.affine_inverse() * t.at;
		p.shape = t.shape;
		copy->parts.push_back(p);
		twin[t.of] = copy->get_part_count() - 1;
	}
	(void)placed;
	(void)twin_placed;
	return copy;
}

Dictionary DensityShape::to_dict() const {
	Dictionary d;
	d["size"] = size;
	d["origin"] = origin;
	d["voxel_size"] = voxel_size;
	d["rest"] = get_rest().compress(ZSTD);
	d["materials"] = get_materials().compress(ZSTD);
	if (!parts.empty()) {
		d["root_name"] = root_name;
		d["blend_radius"] = blend_radius;
		Array list;
		for (const Part &p : parts) {
			Dictionary e;
			e["name"] = p.name;
			e["parent"] = p.parent;
			e["pivot"] = p.pivot;
			e["shape"] = p.shape.is_valid() ? p.shape->to_dict() : Dictionary();
			list.push_back(e);
		}
		d["parts"] = list;
	}
	const Dictionary detail = get_detail();
	if (!detail.is_empty()) {
		d["detail"] = detail;
	}
	return d;
}

Ref<DensityShape> DensityShape::from_dict(const Dictionary &p_dict) {
	Ref<DensityShape> shape;
	shape.instantiate();
	shape->set_size(p_dict.get("size", Vector3i(1, 1, 1)));
	shape->origin = p_dict.get("origin", Vector3());
	shape->voxel_size = p_dict.get("voxel_size", 1.0);
	const int64_t n = (int64_t)shape->count();
	if (p_dict.has("rest")) {
		shape->set_rest(((PackedByteArray)p_dict["rest"]).decompress(n, ZSTD));
	} else {
		// Older saves: whole densities, the first the shape.
		const Array packed = p_dict.get("keys", Array());
		if (!packed.is_empty()) {
			shape->set_rest(((PackedByteArray)packed[0]).decompress(n, ZSTD));
		}
	}
	shape->set_materials(((PackedByteArray)p_dict.get("materials", PackedByteArray())).decompress(n * 2, ZSTD));
	shape->root_name = p_dict.get("root_name", "body");
	shape->blend_radius = p_dict.get("blend_radius", 1.0);
	const Array list = p_dict.get("parts", Array());
	for (int64_t k = 0; k < list.size() && k < MAX_PARTS - 1; k++) {
		const Dictionary e = list[k];
		Part p;
		p.name = e.get("name", "part");
		p.parent = std::clamp((int)e.get("parent", 0), 0, (int)k);
		p.pivot = e.get("pivot", Transform3D());
		const Dictionary s = e.get("shape", Dictionary());
		p.shape = s.is_empty() ? Ref<DensityShape>() : from_dict(s);
		if (p.shape.is_null()) {
			p.shape.instantiate();
		}
		shape->parts.push_back(p);
	}
	shape->edited = true;
	shape->set_detail(p_dict.get("detail", Dictionary()));
	return shape;
}

// --- Sampling ------------------------------------------------------------------------

float DensityShape::sample_grid(const std::vector<float> &v, const Vector3 &p_grid) const {
	const Vector3 hi((float)(size.x - 1), (float)(size.y - 1), (float)(size.z - 1));
	const Vector3 c = p_grid.clamp(Vector3(), hi);
	const int x0 = std::min((int)c.x, size.x - 1), y0 = std::min((int)c.y, size.y - 1), z0 = std::min((int)c.z, size.z - 1);
	const int x1 = std::min(x0 + 1, size.x - 1), y1 = std::min(y0 + 1, size.y - 1), z1 = std::min(z0 + 1, size.z - 1);
	const float fx = c.x - x0, fy = c.y - y0, fz = c.z - z0;
	auto lerp = [](float a, float b, float t) { return a + (b - a) * t; };
	const float d = lerp(lerp(lerp(v[index(x0, y0, z0)], v[index(x1, y0, z0)], fx), lerp(v[index(x0, y1, z0)], v[index(x1, y1, z0)], fx), fy),
			lerp(lerp(v[index(x0, y0, z1)], v[index(x1, y0, z1)], fx), lerp(v[index(x0, y1, z1)], v[index(x1, y1, z1)], fx), fy), fz);
	return d - (p_grid - c).length();
}

double DensityShape::get_density(const Vector3 &p_local) const {
	if (rest.empty()) {
		return -DENSITY_CLAMP * voxel_size;
	}
	return sample_local(p_local) * voxel_size;
}

double DensityShape::get_material_density_at(const Vector3 &p_local) const {
	const int m = get_material_at(p_local);
	return m >= 0 ? material_physics((MaterialId)m).density : 1.0;
}

Vector3 DensityShape::get_normal(const Vector3 &p_local) const {
	if (rest.empty()) {
		return Vector3(0, 1, 0);
	}
	const Vector3 g = (p_local - origin) / (float)voxel_size;
	const float h = 0.5f;
	const Vector3 grad(sample_grid(rest, g + Vector3(h, 0, 0)) - sample_grid(rest, g - Vector3(h, 0, 0)),
			sample_grid(rest, g + Vector3(0, h, 0)) - sample_grid(rest, g - Vector3(0, h, 0)),
			sample_grid(rest, g + Vector3(0, 0, h)) - sample_grid(rest, g - Vector3(0, 0, h)));
	return grad.length_squared() > 1e-12f ? -grad.normalized() : Vector3(0, 1, 0);
}

int DensityShape::get_material_at(const Vector3 &p_local) const {
	if (materials.empty()) {
		return -1;
	}
	const Vector3 g = (p_local - origin) / (float)voxel_size;
	const int x = std::clamp((int)std::lround(g.x), 0, size.x - 1), y = std::clamp((int)std::lround(g.y), 0, size.y - 1),
			  z = std::clamp((int)std::lround(g.z), 0, size.z - 1);
	return materials[index(x, y, z)];
}

// --- Sculpting -----------------------------------------------------------------------

void DensityShape::grow(Vector3i p_lo, Vector3i p_hi) {
	Vector3i nlo, nhi = size - Vector3i(1, 1, 1);
	for (int a = 0; a < 3; a++) {
		// Never drop what's there: grow only as far as MAX_SIZE allows.
		const int room = MAX_SIZE - size[a];
		const int down = std::min(std::max(-p_lo[a], 0), room);
		const int up = std::min(std::max(p_hi[a] - (size[a] - 1), 0), room - down);
		nlo[a] = -down;
		nhi[a] = size[a] - 1 + up;
	}
	regrid(nlo, nhi);
}


void DensityShape::regrid(const Vector3i &nlo, const Vector3i &nhi) {
	if (nlo == Vector3i() && nhi == size - Vector3i(1, 1, 1)) {
		return;
	}
	const Vector3i nsize = nhi - nlo + Vector3i(1, 1, 1);
	const size_t old_count = count(), new_count = (size_t)nsize.x * nsize.y * nsize.z;
	auto new_index = [&](int x, int y, int z) { return ((size_t)z * nsize.y + y) * nsize.x + x; };
	// Old point for each new one, and whether it's inside the old grid.
	auto remap = [&](auto &r_values, auto p_outside, bool p_extend) {
		using T = typename std::decay_t<decltype(r_values)>::value_type;
		if (r_values.size() != old_count) {
			return;
		}
		std::vector<T> result(new_count, p_outside);
		for (int z = 0; z < nsize.z; z++) {
			for (int y = 0; y < nsize.y; y++) {
				for (int x = 0; x < nsize.x; x++) {
					const Vector3i old = Vector3i(x, y, z) + nlo;
					const Vector3i c = old.clamp(Vector3i(), size - Vector3i(1, 1, 1));
					if (old == c || p_extend) {
						result[new_index(x, y, z)] = r_values[index(c.x, c.y, c.z)];
					}
				}
			}
		}
		r_values = std::move(result);
	};
	remap(rest, -DENSITY_CLAMP, false);
	remap(materials, (MaterialId)MAT_STONE, true); // new air keeps the material of the edge it faces
	remap(grab_rest, -DENSITY_CLAMP, false);
	remap(grab_materials, (MaterialId)MAT_STONE, true);
	origin += Vector3(nlo) * (float)voxel_size;
	size = nsize;
	version++;
}

void DensityShape::coarsen() {
	// Points 0, 2, 4... of the old grid, one more if needed so the last old
	// point is still covered (sampled past the edge as sample_grid() does).
	const Vector3i nsize = (size - Vector3i(1, 1, 1)) / 2 + Vector3i(1, 1, 1) + Vector3i(size.x % 2 == 0, size.y % 2 == 0, size.z % 2 == 0);
	const Vector3i n = nsize.clamp(Vector3i(1, 1, 1), Vector3i(MAX_SIZE, MAX_SIZE, MAX_SIZE));
	const size_t ncount = (size_t)n.x * n.y * n.z;
	const size_t old_count = count();
	auto coarse_density = [&](std::vector<float> &r_values) {
		if (r_values.size() != old_count) {
			return;
		}
		std::vector<float> result(ncount);
		for (int z = 0; z < n.z; z++) {
			for (int y = 0; y < n.y; y++) {
				for (int x = 0; x < n.x; x++) {
					const Vector3i o(x * 2, y * 2, z * 2);
					const Vector3i c = o.clamp(Vector3i(), size - Vector3i(1, 1, 1));
					// Distances in the new (twice as big) voxels.
					const float d = r_values[index(c.x, c.y, c.z)] - Vector3(o - c).length();
					result[((size_t)z * n.y + y) * n.x + x] = std::clamp(d * 0.5f, -DENSITY_CLAMP, DENSITY_CLAMP);
				}
			}
		}
		density_redistance(result, n);
		r_values = std::move(result);
	};
	auto coarse_materials = [&](std::vector<MaterialId> &r_values) {
		if (r_values.size() != old_count) {
			return;
		}
		std::vector<MaterialId> result(ncount);
		for (int z = 0; z < n.z; z++) {
			for (int y = 0; y < n.y; y++) {
				for (int x = 0; x < n.x; x++) {
					const Vector3i c = Vector3i(x * 2, y * 2, z * 2).clamp(Vector3i(), size - Vector3i(1, 1, 1));
					result[((size_t)z * n.y + y) * n.x + x] = r_values[index(c.x, c.y, c.z)];
				}
			}
		}
		r_values = std::move(result);
	};
	coarse_density(rest);
	coarse_materials(materials);
	coarse_density(grab_rest);
	coarse_materials(grab_materials);
	size = n;
	voxel_size *= 2.0;
	version++;
}

bool DensityShape::trim() {
	if (rest.size() != count()) {
		return false;
	}
	// Points within reach of the surface (nearer than the clamp), now or
	// when a grab began.
	const float far = -DENSITY_CLAMP + 0.5f;
	Vector3 lo(1e30f, 1e30f, 1e30f), hi(-1e30f, -1e30f, -1e30f);
	auto hold = [&](const std::vector<float> &p_values) {
		if (p_values.size() != count()) {
			return;
		}
		for (int z = 0; z < size.z; z++) {
			for (int y = 0; y < size.y; y++) {
				for (int x = 0; x < size.x; x++) {
					if (p_values[index(x, y, z)] >= far) {
						const Vector3 p((float)x, (float)y, (float)z);
						lo = lo.min(p);
						hi = hi.max(p);
					}
				}
			}
		}
	};
	hold(rest);
	hold(grab_rest);
	if (lo.x > hi.x) {
		return false; // (all air: left as it is)
	}
	const Vector3i m(2, 2, 2); // (a little air kept round it)
	const Vector3i last = size - Vector3i(1, 1, 1);
	const Vector3i nlo = (Vector3i((int)std::floor(lo.x), (int)std::floor(lo.y), (int)std::floor(lo.z)) - m).clamp(Vector3i(), last);
	const Vector3i nhi = (Vector3i((int)std::ceil(hi.x), (int)std::ceil(hi.y), (int)std::ceil(hi.z)) + m).clamp(nlo, last);
	if (nlo == Vector3i() && nhi == last) {
		return false;
	}
	regrid(nlo, nhi);
	return true;
}

void DensityShape::fit(const Vector3 &p_lo, const Vector3 &p_hi, bool p_coarsen) {
	bool coarsened = false, trimmed = false;
	while (p_coarsen && voxel_size * 2.0 <= MAX_VOXEL_SIZE) {
		// The points the grid would need a side, with the box (as grow() counts them).
		const float gvs = (float)voxel_size;
		int points = 0;
		for (int a = 0; a < 3; a++) {
			const int blo = std::min((int)std::floor((p_lo[a] - origin[a]) / gvs), 0);
			const int bhi = std::max((int)std::ceil((p_hi[a] - origin[a]) / gvs), size[a] - 1);
			points = std::max(points, bhi - blo + 1);
		}
		if (points <= MAX_SIZE) {
			break;
		}
		// Air round it goes before any detail does.
		if (!trimmed) {
			trimmed = true;
			if (trim()) {
				coarsened = true; // (changed: drawn anew)
				continue;
			}
		}
		coarsen();
		coarsened = true;
	}
	const float vs = (float)voxel_size;
	Vector3i lo, hi;
	for (int a = 0; a < 3; a++) {
		lo[a] = (int)std::floor((p_lo[a] - origin[a]) / vs);
		hi[a] = (int)std::ceil((p_hi[a] - origin[a]) / vs);
	}
	grow(lo, hi);
	if (coarsened) {
		changed(); // (even if the edit that needed the room then changes nothing)
	}
}

void DensityShape::repair(std::vector<float> &r_after, const std::vector<float> &p_before, const Vector3i &p_lo, const Vector3i &p_hi) const {
	// A changed point moves distances up to the clamp away (the edit box
	// grown by M); those are worked out from the surface up to the clamp
	// beyond them (grown by M again). The rest of the grid can't change, so
	// repairing all of it every brush call (as it used to) was wasted work.
	const int M = (int)std::ceil(DENSITY_CLAMP) + 1;
	const Vector3i last = size - Vector3i(1, 1, 1), m(M, M, M);
	const Vector3i elo = (p_lo - m).clamp(Vector3i(), last), ehi = (p_hi + m).clamp(Vector3i(), last);
	const Vector3i rlo = (elo - m).clamp(Vector3i(), last), rhi = (ehi + m).clamp(Vector3i(), last);
	if (elo.x > ehi.x || elo.y > ehi.y || elo.z > ehi.z) {
		return;
	}
	const Vector3i n = rhi - rlo + Vector3i(1, 1, 1);
	auto sub_index = [&](int x, int y, int z) { return ((size_t)(z - rlo.z) * n.y + (y - rlo.y)) * n.x + (x - rlo.x); };
	std::vector<float> repaired((size_t)n.x * n.y * n.z);
	for (int z = rlo.z; z <= rhi.z; z++) {
		for (int y = rlo.y; y <= rhi.y; y++) {
			std::memcpy(&repaired[sub_index(rlo.x, y, z)], &r_after[index(rlo.x, y, z)], sizeof(float) * n.x);
		}
	}
	density_redistance(repaired, n);
	// Points the edit changed take the repaired value; the rest keep theirs
	// unless the repair finds the surface nearer, or on their other side.
	// Re-rounding them every call would make the whole shape drift (the
	// repair's distances are only within ~8%).
	const float tolerance = 2.0f * DENSITY_STEP;
	for (int z = elo.z; z <= ehi.z; z++) {
		for (int y = elo.y; y <= ehi.y; y++) {
			for (int x = elo.x; x <= ehi.x; x++) {
				const size_t i = index(x, y, z);
				const bool changed = std::abs(r_after[i] - p_before[i]) > 1e-5f;
				const float r = repaired[sub_index(x, y, z)], b = p_before[i];
				r_after[i] = changed || (r > 0.0f) != (b > 0.0f) || std::abs(r) < std::abs(b) - tolerance ? r : b;
			}
		}
	}
}

bool DensityShape::brush_grid(std::vector<float> &r_values, std::vector<MaterialId> &r_materials, const Vector3 &c, float r, float s, int p_mode, int p_material, Vector3i &lo, Vector3i &hi) {
	enum { ADD, SUBTRACT, SMOOTH, FLATTEN, PAINT, INFLATE, PINCH, LAYER, CLAY, CLONE, SCRAPE, FILL, CLAY_ROUND };
	const float C = DENSITY_CLAMP;
	const bool sphere_mode = p_mode == ADD || p_mode == SUBTRACT;
	const float reach = sphere_mode ? r + C : (p_mode == CLAY ? r * 1.42f + 1.0f : r + 1.0f);
	for (int a = 0; a < 3; a++) {
		lo[a] = std::max((int)std::floor(c[a] - reach), 0);
		hi[a] = std::min((int)std::ceil(c[a] + reach), size[a] - 1);
		if (lo[a] > hi[a]) {
			return false;
		}
	}
	const float blend = std::clamp(s / r, 0.0f, 1.0f);
	const std::vector<MaterialId> materials_before = r_materials;
	const std::vector<float> before = r_values;
	std::vector<float> &after = r_values;
	std::vector<uint8_t> needs_material; // see density_spread_materials()
	auto at = [&](int x, int y, int z) {
		return before[index(std::clamp(x, 0, size.x - 1), std::clamp(y, 0, size.y - 1), std::clamp(z, 0, size.z - 1))];
	};
	Vector3 plane_normal;
	Vector3 plane_point = c;
	if (p_mode == FLATTEN && brush_local.plane_set) {
		plane_point = brush_local.plane_point;
		plane_normal = brush_local.plane_normal;
	} else if (p_mode == FLATTEN || p_mode == PINCH || p_mode == CLAY || p_mode == CLAY_ROUND || p_mode == SCRAPE || p_mode == FILL) {
		const float h = 0.5f;
		const Vector3 grad(sample_grid(before, c + Vector3(h, 0, 0)) - sample_grid(before, c - Vector3(h, 0, 0)),
				sample_grid(before, c + Vector3(0, h, 0)) - sample_grid(before, c - Vector3(0, h, 0)),
				sample_grid(before, c + Vector3(0, 0, h)) - sample_grid(before, c - Vector3(0, 0, h)));
		plane_normal = grad.length_squared() > 1e-12f ? -grad.normalized() : Vector3(0, 1, 0);
	}
	if (p_mode == SCRAPE || p_mode == FILL) {
		// Scrape / fill: to the plane through the surface's average under
		// the brush (Blender's), not through the brush's middle.
		Vector3 sum;
		float weight = 0.0f;
		for (int z = lo.z; z <= hi.z; z++) {
			for (int y = lo.y; y <= hi.y; y++) {
				for (int x = lo.x; x <= hi.x; x++) {
					const Vector3 p((float)x, (float)y, (float)z);
					const float w = brush_falloff(brush_distance(p - c) / r);
					if (w > 0.0f && std::abs(before[index(x, y, z)]) < 1.0f) {
						sum += p * w;
						weight += w;
					}
				}
			}
		}
		if (weight > 0.0f) {
			plane_point = sum / weight;
		}
	}
	const float clay_depth = r * (p_mode == CLAY_ROUND ? 0.1f : 0.2f) * (s < 0.0f ? -1.0f : 1.0f);
	const int scrape_mode = (p_mode == SCRAPE) == (s >= 0.0f) ? FLATTEN_SCRAPE : FLATTEN_FILL;
	const int spread = smooth_spread(r);
	const float layer = brush_options().layer_height / (float)voxel_size * (s < 0.0f ? -1.0f : 1.0f);
	const Vector3 last_point = Vector3(size - Vector3i(1, 1, 1));
	bool any = false;
	for (int z = lo.z; z <= hi.z; z++) {
		for (int y = lo.y; y <= hi.y; y++) {
			for (int x = lo.x; x <= hi.x; x++) {
				const Vector3 p((float)x, (float)y, (float)z);
				const size_t i = index(x, y, z);
				const float v = before[i];
				const float dist = brush_distance(p - c);
				switch (p_mode) {
					case ADD:
						after[i] = v + (std::max(v, std::min(r - dist, C)) - v) * blend * sphere_brush_weight(dist / r);
						if (p_material >= 0 && after[i] > v + 1e-4f && after[i] > -2.0f) {
							r_materials[i] = (MaterialId)p_material;
						}
						break;
					case SUBTRACT:
						after[i] = v + (std::min(v, std::max(dist - r, -C)) - v) * blend * sphere_brush_weight(dist / r);
						break;
					case SMOOTH: {
						const int h = spread, g = smooth_near(spread);
						const float avg = (v + at(x - h, y, z) + at(x + h, y, z) + at(x, y - h, z) + at(x, y + h, z) + at(x, y, z - h) + at(x, y, z + h) +
												  at(x - g, y, z) + at(x + g, y, z) + at(x, y - g, z) + at(x, y + g, z) + at(x, y, z - g) + at(x, y, z + g)) /
								13.0f;
						after[i] = std::clamp(v + (avg - v) * std::clamp(s * brush_falloff(dist / r), -0.5f, 1.0f), -C, C);
					} break;
					case FLATTEN: {
						const float target = std::clamp(-(p - plane_point).dot(plane_normal), -C, C);
						after[i] = flatten_limit(v, std::clamp(v + (target - v) * std::clamp(s * brush_falloff(dist / r), -0.5f, 1.0f), -C, C));
					} break;
					case SCRAPE:
					case FILL: {
						const float target = std::clamp(-(p - plane_point).dot(plane_normal), -C, C);
						const float moved = std::clamp(v + (target - v) * std::clamp(std::abs(s) * brush_falloff(dist / r), 0.0f, 1.0f), -C, C);
						after[i] = scrape_mode == FLATTEN_SCRAPE ? std::min(v, moved) : std::max(v, moved);
					} break;
					case CLAY_ROUND: {
						// Clay (Blender's): round, up to a plane a little out
						// from the surface here (in, negative: scraping).
						const float f = brush_falloff(dist / r);
						if (f > 0.0f) {
							const float target = std::clamp(clay_depth - (p - c).dot(plane_normal), -C, C);
							const float moved = v + (target - v) * std::min(std::abs(s) * f, 1.0f);
							after[i] = s >= 0.0f ? std::max(v, moved) : std::min(v, moved);
							if (p_material >= 0 && after[i] > v + 1e-4f && after[i] > -2.0f) {
								r_materials[i] = (MaterialId)p_material;
							}
						}
					} break;
					case INFLATE:
						if (std::abs(v) < C) {
							after[i] = std::clamp(v + s * inflate_falloff(dist / r), -C, C);
						}
						break;
					case PINCH: {
						const float f = brush_falloff(dist / r);
						if (f > 0.0f) {
							const Vector3 d = p - c;
							const Vector3 along = plane_normal * d.dot(plane_normal);
							const Vector3 q = c + along + (d - along) * (1.0f + std::clamp(s / r, -0.3f, 0.3f) * f);
							// From the grid as it was before this brush.
							after[i] = sample_grid(before, q.clamp(Vector3(), Vector3(size - Vector3i(1, 1, 1))));
						}
					} break;
					case PAINT:
						if (dist <= r && std::abs(v) < 2.5f) {
							r_materials[i] = (MaterialId)p_material;
						}
						break;
					case LAYER: {
						// Up to `layer` above the surface as the stroke found it.
						const float f = brush_falloff(dist / r);
						if (f > 0.0f) {
							const float base = brush_local.layer_from != nullptr && brush_local.layer_from->size() == before.size() ? (*brush_local.layer_from)[i] : v;
							// (Not from "at least CLAMP away": see SculptTerrain.)
							if (layer > 0.0f ? base <= -C + 0.01f : base >= C - 0.01f) {
								break;
							}
							const float target = std::clamp(base + layer * f, -C, C);
							const float moved = v + (target - v) * std::min(std::abs(s), 1.0f);
							after[i] = s >= 0.0f ? std::max(v, moved) : std::min(v, moved);
						}
					} break;
					case CLAY: {
						const Vector3 l = strip_frame(p - c, plane_normal, brush_local.stroke_direction);
						const float f = brush_falloff(std::max(std::abs(l.x), std::abs(l.y)) / r);
						if (f > 0.0f && std::abs(l.z) < r) {
							const float target = std::clamp(clay_depth - l.z, -C, C);
							const float moved = v + (target - v) * std::min(std::abs(s) * f, 1.0f);
							after[i] = s >= 0.0f ? std::max(v, moved) : std::min(v, moved);
							if (p_material >= 0 && after[i] > v + 1e-4f && after[i] > -2.0f) {
								r_materials[i] = (MaterialId)p_material;
							}
						}
					} break;
					case CLONE: {
						const float f = brush_falloff(dist / r);
						const Vector3 q = p + brush_local.clone_offset;
						if (f > 0.0f && brush_local.clone_offset.length_squared() > 0.25f) {
							const float from = sample_grid(before, q.clamp(Vector3(), last_point));
							after[i] = v + (from - v) * std::min(std::abs(s) * f, 1.0f);
							if (f > 0.3f && from > -2.5f) {
								const Vector3i qi = Vector3i(q.round()).clamp(Vector3i(), size - Vector3i(1, 1, 1));
								r_materials[i] = materials_before[index(qi.x, qi.y, qi.z)];
							}
						}
					} break;
				}
				if ((p_mode == SMOOTH || p_mode == FLATTEN || p_mode == FILL || p_mode == SCRAPE || p_mode == INFLATE || p_mode == LAYER ||
							((p_mode == CLAY || p_mode == CLAY_ROUND) && p_material < 0)) &&
						v <= 0.0f && after[i] > 0.0f) {
					// Raised from air: the material of the solid neighbour
					// nearest the surface (the top coat, not what's under
					// it), or with none, of the nearest ground it grew from.
					const Vector3i ns[6] = { { x - 1, y, z }, { x + 1, y, z }, { x, y - 1, z }, { x, y + 1, z }, { x, y, z - 1 }, { x, y, z + 1 } };
					float least = INFINITY;
					for (const Vector3i &q : ns) {
						const Vector3i cq = q.clamp(Vector3i(), size - Vector3i(1, 1, 1));
						const float b = before[index(cq.x, cq.y, cq.z)];
						if (b > 0.0f && b < least) {
							least = b;
							r_materials[i] = materials_before[index(cq.x, cq.y, cq.z)];
						}
					}
					if (least == INFINITY) {
						if (needs_material.empty()) {
							needs_material.assign(after.size(), 0);
						}
						needs_material[i] = 1;
					}
				}
				any |= after[i] != v;
			}
		}
	}
	if (!needs_material.empty()) {
		density_spread_materials(size, after, needs_material, r_materials);
	}
	if (p_mode != PAINT && p_mode != SMOOTH && p_mode != LAYER && p_mode != CLAY && p_mode != CLAY_ROUND) {
		// Repair the distances as the terrain does (commit_edit()), around
		// the brush only. (Not after smoothing: an average of distances is
		// still a safe one, and the repair's own error, every frame, would
		// outweigh a gentle smoothing: SculptTerrain::apply_brush().)
		repair(after, before, lo, hi);
	}
	any |= r_materials != materials_before;
	return any;
}

bool DensityShape::apply_brush(const Vector3 &p_center, double p_radius, double p_strength, int p_mode, int p_material) {
	if (rest.empty() || p_radius <= 0.0 || p_mode < 0 || p_mode > 12 || (p_mode == 4 && p_material < 0)) {
		return false;
	}
	enum { ADD = 0, LAYER = 7 };
	// (Inflate, layer, clay and fill build out too, unless carving.)
	if (p_mode == ADD || ((p_mode == 5 || p_mode == LAYER || p_mode == 8 || p_mode == 11 || p_mode == 12) && p_strength > 0.0) || (p_mode == 10 && p_strength < 0.0)) {
		// Room for what it builds, plus a little air: past MAX_SIZE points a
		// side, coarser voxels rather than a wall it can't build past.
		const Vector3 room = Vector3(1, 1, 1) * (float)(p_radius + 2.0 * voxel_size);
		fit(p_center - room, p_center + room, true);
	}
	const float vs = (float)voxel_size;
	const float r = (float)p_radius / vs, s = (float)p_strength / vs;
	const Vector3 c = (p_center - origin) / vs;
	Vector3i lo, hi;
	// Layer measures from the grid as the stroke found it (taken at its
	// first dab: a new stroke, or a resized grid, takes it anew).
	brush_local.layer_from = nullptr;
	if (p_mode == LAYER) {
		const uint32_t serial = brush_options().stroke_serial;
		if (layer_serial != serial || layer_base.size() != count()) {
			layer_serial = serial;
			layer_base = rest;
		}
		brush_local.layer_from = &layer_base;
	}
	const bool any = brush_grid(rest, materials, c, r, s, p_mode, p_material, lo, hi);
	if (any) {
		edited = true;
		changed();
	}
	return any;
}

bool DensityShape::paint_color(const Vector3 &p_center, double p_radius, const Color &p_color, double p_opacity, double p_hardness, double p_scatter, int p_seed) {
	if (rest.empty() || p_radius <= 0.0) {
		return false;
	}
	const Vector3 target = p_center;
	const float vs = (float)voxel_size, r = (float)p_radius / vs;
	const Vector3 c = (target - origin) / vs;
	const float hard = std::clamp((float)p_hardness, 0.0f, 0.999f);
	const float opacity = std::clamp((float)p_opacity, 0.0f, 1.0f);
	// Only the points within the brush (not the whole grid, every frame).
	Vector3i lo, hi;
	for (int a = 0; a < 3; a++) {
		lo[a] = std::max((int)std::floor(c[a] - r), 0);
		hi[a] = std::min((int)std::ceil(c[a] + r), size[a] - 1);
		if (lo[a] > hi[a]) {
			return false;
		}
	}
	// What the brush lays down, in the 5-bit steps a color material has.
	auto target_of = [](const Color &p_c, float r_target[3]) {
		r_target[0] = (float)std::lround(std::clamp(p_c.r, 0.0f, 1.0f) * 31.0f);
		r_target[1] = (float)std::lround(std::clamp(p_c.g, 0.0f, 1.0f) * 31.0f);
		r_target[2] = (float)std::lround(std::clamp(p_c.b, 0.0f, 1.0f) * 31.0f);
	};
	float target_color[3];
	target_of(p_color, target_color);
	const SculptTerrain *terrain = SculptTerrain::get_singleton();
	paint_serial++;
	bool any = false;
	for (int z = lo.z; z <= hi.z; z++) {
		for (int y = lo.y; y <= hi.y; y++) {
			for (int x = lo.x; x <= hi.x; x++) {
				const float dist = brush_distance(Vector3((float)x, (float)y, (float)z) - c);
				if (dist > r) {
					continue;
				}
				const size_t i = index(x, y, z);
				// The skin.
				const float nearest = std::abs(rest[i]);
				if (nearest > 2.5f) {
					continue;
				}
				const float cover = paint_weight(dist / r, hard);
				const float t = opacity * cover;
				if (t <= 0.0f) {
					continue;
				}
				const MaterialId m = materials[i];
				// A block starts from its texture's average colour, as on the terrain.
				const Color base = terrain != nullptr ? terrain->get_material_color(m)
													  : SculptTerrain::plain_material_color(m);
				const float from[3] = { base.r * 31.0f, base.g * 31.0f, base.b * 31.0f };
				// Brushing blends a little every frame. Rounded plainly to 5
				// bits, a small step rounds away every time and the colour stops
				// short of the paint, the old one showing through; a dither
				// makes the steps add up on average.
				const float d = dither(x, y, z, paint_serial);
				if (p_scatter > 0.0) {
					target_of(SculptTerrain::scatter_color(p_color, p_scatter, x, y, z, p_seed), target_color);
				}
				int channel[3];
				for (int a = 0; a < 3; a++) {
					channel[a] = std::clamp((int)std::floor(from[a] + (target_color[a] - from[a]) * t + d), 0, 31);
				}
				const MaterialId next = color_material(channel[0], channel[1], channel[2]);
				if (next != m) {
					materials[i] = next;
					any = true;
				}
			}
		}
	}
	if (any) {
		edited = true;
		changed();
	}
	return any;
}

int DensityShape::paint_fill(const Vector3 &p_center, double p_threshold, int p_material, const Color &p_color, double p_opacity, double p_scatter, int p_seed) {
	if (rest.empty()) {
		return 0;
	}
	const Vector3 target = p_center;
	const Vector3 c = (target - origin) / (float)voxel_size;
	const SculptTerrain *terrain = SculptTerrain::get_singleton();
	auto color_of = [&](MaterialId m) {
		return terrain != nullptr ? terrain->get_material_color(m)
								  : SculptTerrain::plain_material_color(m);
	};
	// How near the surface a point is.
	auto nearest = [&](size_t i) { return std::abs(rest[i]); };
	const float SKIN = 2.5f;
	auto inside = [&](const Vector3i &q) { return q.x >= 0 && q.y >= 0 && q.z >= 0 && q.x < size.x && q.y < size.y && q.z < size.z; };
	// From the most solid point next to where the ray hit.
	const Vector3i centre((int)std::lround(c.x), (int)std::lround(c.y), (int)std::lround(c.z));
	Vector3i start = centre;
	float best = -1e9f;
	for (int dz = -1; dz <= 1; dz++) {
		for (int dy = -1; dy <= 1; dy++) {
			for (int dx = -1; dx <= 1; dx++) {
				const Vector3i q = centre + Vector3i(dx, dy, dz);
				if (inside(q) && rest[index(q.x, q.y, q.z)] > best) {
					best = rest[index(q.x, q.y, q.z)];
					start = q;
				}
			}
		}
	}
	if (best <= 0.0f) {
		return 0;
	}
	const Color want = color_of(materials[index(start.x, start.y, start.z)]);
	std::vector<uint8_t> seen(count(), 0);
	auto accept = [&](size_t i) {
		if (rest[i] <= 0.0f || nearest(i) >= SKIN) {
			return false;
		}
		const Color m = color_of(materials[i]);
		const float dr = m.r - want.r, dg = m.g - want.g, db = m.b - want.b;
		return std::sqrt(dr * dr + dg * dg + db * db) <= (float)p_threshold + 1e-4f;
	};
	const Vector3i steps[6] = { { 1, 0, 0 }, { -1, 0, 0 }, { 0, 1, 0 }, { 0, -1, 0 }, { 0, 0, 1 }, { 0, 0, -1 } };
	std::vector<Vector3i> found;
	std::vector<int> depth; // air: steps out from the solid found
	seen[index(start.x, start.y, start.z)] = 1;
	found.push_back(start);
	depth.push_back(0);
	for (size_t k = 0; k < found.size(); k++) {
		const Vector3i p = found[k];
		const bool solid = depth[k] == 0;
		for (const Vector3i &s : steps) {
			const Vector3i q = p + s;
			if (!inside(q)) {
				continue;
			}
			const size_t i = index(q.x, q.y, q.z);
			if (seen[i]) {
				continue;
			}
			if (solid && accept(i)) {
				seen[i] = 1;
				found.push_back(q);
				depth.push_back(0);
			} else if (rest[i] <= 0.0f && nearest(i) < SKIN && depth[k] < 2) {
				// The skin of air just outside it, two steps deep.
				seen[i] = 1;
				found.push_back(q);
				depth.push_back(depth[k] + 1);
			}
		}
	}
	const float opacity = std::clamp((float)p_opacity, 0.0f, 1.0f);
	int painted = 0;
	for (const Vector3i &p : found) {
		const size_t i = index(p.x, p.y, p.z);
		const MaterialId next = p_material >= 0 ? (MaterialId)p_material
												: (MaterialId)SculptTerrain::color_to_material(color_of(materials[i]).lerp(SculptTerrain::scatter_color(p_color, p_scatter, p.x, p.y, p.z, p_seed), opacity));
		if (next != materials[i]) {
			materials[i] = next;
			painted++;
		}
	}
	if (painted > 0) {
		edited = true;
		changed();
	}
	return painted;
}

// --- For bodies and drawing ----------------------------------------------------------

const std::vector<Vector4> &DensityShape::probes() const {
	std::lock_guard<std::mutex> lock(probe_mutex);
	if (probe_version != version) {
		probe_version = version;
		probe_list = thin_probes(skin_of(size, origin, voxel_size, rest));
	}
	return probe_list;
}

std::vector<Vector4> DensityShape::thin_probes(const std::vector<Vector4> &p_skin) {
	// MAX_PROBES spread evenly over the skin (farthest point sampling: each
	// next one the skin point farthest from those taken), from the lowest, so
	// feet, tips and edges are among them. (Every n-th in grid order bunched
	// them in stripes across z.)
	std::vector<Vector4> list;
	if (p_skin.size() <= (size_t)MAX_PROBES) {
		return p_skin;
	}
	size_t first = 0;
	for (size_t i = 1; i < p_skin.size(); i++) {
		if (p_skin[i].y < p_skin[first].y) {
			first = i;
		}
	}
	std::vector<float> nearest(p_skin.size(), INFINITY); // squared distance to the nearest taken
	size_t next = first;
	while ((int)list.size() < MAX_PROBES) {
		const Vector4 &t = p_skin[next];
		list.push_back(t);
		float farthest = -1.0f;
		for (size_t i = 0; i < p_skin.size(); i++) {
			const Vector4 &q = p_skin[i];
			const float d = (q.x - t.x) * (q.x - t.x) + (q.y - t.y) * (q.y - t.y) + (q.z - t.z) * (q.z - t.z);
			nearest[i] = std::min(nearest[i], d);
			if (nearest[i] > farthest) {
				farthest = nearest[i];
				next = i;
			}
		}
		if (farthest <= 0.0f) {
			break; // (all taken)
		}
	}
	return list;
}

std::vector<Vector4> DensityShape::skin_of(const Vector3i &p_size, const Vector3 &p_origin, double p_voxel_size, const std::vector<float> &v) {
	// Solid points next to air (the skin), each a sphere as big as its
	// distance to the surface, so together they stand in for the surface.
	std::vector<Vector4> skin;
	const Vector3i size = p_size;
	if (v.size() != (size_t)size.x * size.y * size.z) {
		return skin;
	}
	auto index = [&](int x, int y, int z) { return ((size_t)z * size.y + y) * size.x + x; };
	auto solid = [&](int x, int y, int z) {
		return x >= 0 && y >= 0 && z >= 0 && x < size.x && y < size.y && z < size.z && v[index(x, y, z)] > 0.0f;
	};
	for (int z = 0; z < size.z; z++) {
		for (int y = 0; y < size.y; y++) {
			for (int x = 0; x < size.x; x++) {
				const float d = v[index(x, y, z)];
				if (d <= 0.0f) {
					continue;
				}
				if (solid(x - 1, y, z) && solid(x + 1, y, z) && solid(x, y - 1, z) && solid(x, y + 1, z) && solid(x, y, z - 1) && solid(x, y, z + 1)) {
					continue;
				}
				const Vector3 p = p_origin + Vector3((float)x, (float)y, (float)z) * (float)p_voxel_size;
				skin.push_back(Vector4(p.x, p.y, p.z, std::max(d, 0.5f) * (float)p_voxel_size));
			}
		}
	}
	return skin;
}

void DensityShape::mass_properties_now(Vector3 &r_centroid, Basis &r_inertia) const {
	const float vs = (float)voxel_size;
	std::vector<Vector3> points;
	std::vector<float> weights; // each point's material density
	if (rest.size() == count()) {
		for (int z = 0; z < size.z; z++) {
			for (int y = 0; y < size.y; y++) {
				for (int x = 0; x < size.x; x++) {
					if (rest[index(x, y, z)] > 0.0f) {
						points.push_back(origin + Vector3((float)x, (float)y, (float)z) * vs);
						weights.push_back(material_physics(materials[index(x, y, z)]).density);
					}
				}
			}
		}
	}
	if (points.empty()) {
		r_centroid = origin + Vector3(size - Vector3i(1, 1, 1)) * (vs * 0.5f);
		r_inertia = Basis().scaled(Vector3(1, 1, 1) * vs * vs);
		return;
	}
	// Heavier materials pull the centre of mass their way.
	Vector3 sum;
	float total = 0.0f;
	for (size_t i = 0; i < points.size(); i++) {
		sum += points[i] * weights[i];
		total += weights[i];
	}
	r_centroid = sum / total;
	Basis inertia = Basis(Vector3(), Vector3(), Vector3());
	for (size_t i = 0; i < points.size(); i++) {
		const Vector3 &p = points[i];
		const float w = weights[i] / total;
		const Vector3 d = p - r_centroid;
		for (int a = 0; a < 3; a++) {
			for (int b = 0; b < 3; b++) {
				inertia.rows[a][b] += w * ((a == b ? d.length_squared() + vs * vs / 6.0f : 0.0f) - d[a] * d[b]);
			}
		}
	}
	r_inertia = inertia;
}

void DensityShape::fill_slices(int p_layers, uint8_t *r_texels) const {
	const bool ok = rest.size() == count();
	const bool mats_ok = materials.size() == count();
	const size_t layer_bytes = (size_t)MAX_SIZE * MAX_SIZE * 4;
	for (int z = 0; z < p_layers; z++) {
		uint8_t *layer = r_texels + layer_bytes * z;
		for (int y = 0; y < MAX_SIZE; y++) {
			uint8_t *t = layer + (size_t)y * MAX_SIZE * 4;
			int x = 0;
			if (ok && y < size.y && z < size.z) {
				const size_t row = index(0, y, z);
				for (; x < size.x; x++, t += 4) {
					t[0] = (uint8_t)(quantize_density(rest[row + x]) + 128);
					render_bytes(mats_ok ? materials[row + x] : (MaterialId)MAT_STONE, t + 1);
					t[3] = 255;
				}
			}
			for (; x < MAX_SIZE; x++, t += 4) {
				t[0] = (uint8_t)(128 - DENSITY_LIMIT);
				t[1] = (uint8_t)MAT_STONE;
				t[2] = 0;
				t[3] = 255;
			}
		}
	}
}

// --- Selections, grab and snake hook ---------------------------------------------

void DensityShape::init_grid(const Vector3i &p_size, const Vector3 &p_origin, double p_voxel_size, std::vector<float> &&p_density, std::vector<MaterialId> &&p_materials) {
	size = p_size;
	origin = p_origin;
	voxel_size = p_voxel_size;
	for (float &d : p_density) {
		d = std::clamp(d, -DENSITY_CLAMP, DENSITY_CLAMP);
	}
	rest = std::move(p_density);
	materials = std::move(p_materials);
	density_redistance(rest, size);
	edited = true;
	changed();
}

double DensityShape::get_volume() const {
	size_t solid = 0;
	for (float d : rest) {
		solid += d > 0.0f;
	}
	return solid * voxel_size * voxel_size * voxel_size;
}

void DensityShape::begin_grab() {
	grab_rest = rest;
	grab_materials = materials;
	grab_has_box = false;
}

void DensityShape::end_grab() {
	grab_rest.clear();
	grab_materials.clear();
	grab_has_box = false;
}

bool DensityShape::warp(const std::vector<Vector3> &p_centers, const std::vector<Vector3> &p_deltas, double p_radius, bool p_grab) {
	const int count = (int)std::min(p_centers.size(), p_deltas.size());
	if (rest.empty() || count == 0 || p_radius <= 0.0 || (p_grab && grab_rest.size() != rest.size())) {
		return false;
	}
	const std::vector<Vector3> &mapped = p_centers;
	// Room for where it goes (the grid grows as for adding): past MAX_SIZE
	// points a side, coarser voxels (the grab's saved shape with them) rather
	// than a wall the shape stops at.
	{
		Vector3 lo_l(1e30f, 1e30f, 1e30f), hi_l(-1e30f, -1e30f, -1e30f);
		for (int i = 0; i < count; i++) {
			const Vector3 a = mapped[i], b = p_grab ? mapped[i] + p_deltas[i] : mapped[i] - p_deltas[i];
			lo_l = lo_l.min(a.min(b));
			hi_l = hi_l.max(a.max(b));
		}
		const Vector3 room = Vector3(1, 1, 1) * (float)(p_radius + 2.0 * voxel_size);
		fit(lo_l - room, hi_l + room, true);
	}
	const float vs = (float)voxel_size, r = (float)p_radius / vs, C = DENSITY_CLAMP;
	std::vector<Vector3> centers(count), deltas(count);
	for (int i = 0; i < count; i++) {
		centers[i] = (mapped[i] - origin) / vs;
		deltas[i] = p_deltas[i] / vs;
	}
	// The points rewritten (they used to be every point of the grid, each
	// frame): around each centre (a grab: where it began and where it is
	// now; a snake hook: this step), and for a grab, every box since it
	// began, so what it no longer covers goes back to how it was.
	Vector3 blo(1e30f, 1e30f, 1e30f), bhi(-1e30f, -1e30f, -1e30f);
	for (int i = 0; i < count; i++) {
		const Vector3 a = centers[i], b = p_grab ? centers[i] + deltas[i] : centers[i] - deltas[i];
		blo = blo.min(a.min(b) - Vector3(1, 1, 1) * (r + 1.0f));
		bhi = bhi.max(a.max(b) + Vector3(1, 1, 1) * (r + 1.0f));
	}
	if (p_grab) {
		// Kept in body space: the grid may grow (and move its origin).
		Vector3 lo_l = origin + blo * vs, hi_l = origin + bhi * vs;
		if (grab_has_box) {
			lo_l = lo_l.min(grab_box_lo);
			hi_l = hi_l.max(grab_box_hi);
		}
		grab_box_lo = lo_l;
		grab_box_hi = hi_l;
		grab_has_box = true;
		blo = (lo_l - origin) / vs;
		bhi = (hi_l - origin) / vs;
	}
	Vector3i lo, hi;
	bool outside = false;
	for (int a = 0; a < 3; a++) {
		lo[a] = std::max((int)std::floor(blo[a]), 0);
		hi[a] = std::min((int)std::ceil(bhi[a]), size[a] - 1);
		outside |= lo[a] > hi[a];
	}
	// Trilinear from a grid of this size (air beyond it).
	auto sample_from = [&](const std::vector<float> &p_values, const Vector3 &q) {
		return sample_grid(p_values, q);
	};
	// Grab: where the material at p came from: p - delta * s, s =
	// falloff(|that - c| / r), the most solid (by p_solid) of the roots of
	// every copy (as the terrain's grab).
	auto grab_source = [&](const Vector3 &p, auto &&p_solid) {
		// Each copy that moves p offers the most solid of its roots; the
		// most solid of those wins. One that doesn't move it offers nothing
		// (its "stays put" mustn't win over another copy's move).
		float value = -INFINITY;
		Vector3 best_from = p;
		for (int cc = 0; cc < count; cc++) {
			const Vector3 &c = centers[cc], &delta = deltas[cc];
			// Only material within r of the centre's path can reach p;
			// otherwise s = 0 is the only root.
			const float dd = delta.length_squared();
			const float tt = dd > 0.0f ? std::clamp((p - c).dot(delta) / dd, 0.0f, 1.0f) : 0.0f;
			const float cull = brush_options().shape == BRUSH_SHAPE_CUBE ? r * 1.7321f : r;
			if ((p - c - delta * tt).length_squared() >= cull * cull) {
				continue;
			}
			auto h = [&](float s) { return brush_falloff(brush_distance(p - delta * s - c) / r) - s; };
			const int SCAN = 12;
			float s0 = 0.0f, h0 = h(0.0f);
			bool copy_moves = false;
			float copy_value = h0 <= 0.0f ? p_solid(p) : -INFINITY;
			Vector3 copy_from = p;
			for (int j = 1; j <= SCAN; j++) {
				const float s1 = (float)j / SCAN, h1 = h(s1);
				if ((h0 > 0.0f) != (h1 > 0.0f)) {
					float a = s0, b = s1;
					for (int it = 0; it < 8; it++) {
						const float m = (a + b) * 0.5f;
						((h(m) > 0.0f) == (h0 > 0.0f) ? a : b) = m;
					}
					const Vector3 q = p - delta * ((a + b) * 0.5f);
					const float v = p_solid(q);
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
				best_from = copy_from;
			}
		}
		return best_from;
	};
	// Snake hook: how far a point is pulled this step.
	auto snake_displacement = [&](const Vector3 &p) {
		Vector3 displacement;
		for (int cc = 0; cc < count; cc++) {
			displacement += deltas[cc] * brush_falloff(brush_distance(p - centers[cc]) / r);
		}
		return displacement;
	};
	bool any = false;
	if (!outside) {
		// The grid is moved.
		const std::vector<float> before = rest;
		const std::vector<float> &source_values = p_grab ? grab_rest : before;
		std::vector<MaterialId> materials_copy;
		if (!p_grab) {
			materials_copy = materials;
		}
		const std::vector<MaterialId> &materials_from = p_grab ? grab_materials : materials_copy;
		auto source = [&](const Vector3 &q) { return sample_from(source_values, q); };
		auto source_material = [&](const Vector3 &q) {
			const Vector3i i = Vector3i(q.round()).clamp(Vector3i(), size - Vector3i(1, 1, 1));
			return materials_from[index(i.x, i.y, i.z)];
		};
		const float thickness = 0.4f * r;
		for (int z = lo.z; z <= hi.z; z++) {
			for (int y = lo.y; y <= hi.y; y++) {
				for (int x = lo.x; x <= hi.x; x++) {
					const Vector3 p((float)x, (float)y, (float)z);
					const size_t i = index(x, y, z);
					Vector3 from;
					if (p_grab) {
						from = grab_source(p, source);
						rest[i] = source(from);
					} else {
						// Snake hook: pulled along a step, keeping a tendril's
						// thickness (overlapping copies add up).
						const Vector3 displacement = snake_displacement(p);
						float capsule = -C;
						for (int cc = 0; cc < count; cc++) {
							const Vector3 &c = centers[cc], &delta = deltas[cc];
							const Vector3 a = c - delta;
							const float t = delta.length_squared() > 0.0f ? std::clamp((p - a).dot(delta) / delta.length_squared(), 0.0f, 1.0f) : 0.0f;
							capsule = std::max(capsule, thickness - (p - (a + delta * t)).length());
						}
						if (displacement.length_squared() == 0.0f && capsule <= -C) {
							continue;
						}
						from = p - displacement;
						rest[i] = std::max(source(from), std::min(capsule, C));
					}
					materials[i] = source_material(from);
				}
			}
		}
		// Repair, around what moved (see apply_brush).
		repair(rest, before, lo, hi);
		any = rest != before;
	}
	if (any) {
		edited = true;
		changed();
	}
	return any;
}

bool DensityShape::twist(const std::vector<Vector3> &p_centers, const std::vector<Basis> &p_bases, double p_radius) {
	const int count = (int)std::min(p_centers.size(), p_bases.size());
	if (rest.empty() || count == 0 || p_radius <= 0.0 || grab_rest.size() != rest.size()) {
		return false;
	}
	// Each copy, as SculptTerrain.twist(): material at distance u from the
	// centre ends up turned by slerp(identity, q, s) and scaled by
	// 1 + (k - 1) s, s = falloff(u / r).
	struct Copy {
		Vector3 centre; // body space, then grid space
		Quaternion q;
		float k = 1.0f;
		float reach = 0.0f; // the farthest any of it lands
	};
	const float R = (float)p_radius;
	std::vector<Copy> copies(count);
	Vector3 lo_l(1e30f, 1e30f, 1e30f), hi_l(-1e30f, -1e30f, -1e30f);
	for (int i = 0; i < count; i++) {
		Copy &cp = copies[i];
		cp.centre = p_centers[i];
		const Basis &b = p_bases[i];
		cp.k = std::clamp(std::cbrt(std::abs((float)b.determinant())), 0.05f, 20.0f);
		Basis rot = b * (1.0f / cp.k);
		rot.orthonormalize();
		if (rot.determinant() < 0.0f) {
			rot = rot * Basis().scaled(Vector3(-1, -1, -1));
		}
		cp.q = rot.get_rotation_quaternion().normalized();
		cp.reach = R;
		for (int j = 0; j <= 48; j++) {
			const float u = R * (float)j / 48.0f;
			cp.reach = std::max(cp.reach, u * (1.0f + (cp.k - 1.0f) * brush_falloff(u / R)));
		}
		lo_l = lo_l.min(cp.centre - Vector3(1, 1, 1) * cp.reach);
		hi_l = hi_l.max(cp.centre + Vector3(1, 1, 1) * cp.reach);
	}
	// Room for where it goes (as a grab: coarser voxels past MAX_SIZE).
	const Vector3 room = Vector3(2, 2, 2) * (float)voxel_size;
	fit(lo_l - room, hi_l + room, true);
		const float vs = (float)voxel_size, r = R / vs;
	for (Copy &cp : copies) {
		cp.centre = (cp.centre - origin) / vs;
		cp.reach /= vs;
	}
	// The points rewritten: what this covers and everything it has since it
	// began (body space: the grid may have grown).
	Vector3 box_lo = lo_l - room, box_hi = hi_l + room;
	if (grab_has_box) {
		box_lo = box_lo.min(grab_box_lo);
		box_hi = box_hi.max(grab_box_hi);
	}
	grab_box_lo = box_lo;
	grab_box_hi = box_hi;
	grab_has_box = true;
	Vector3i lo, hi;
	bool outside = false;
	for (int a = 0; a < 3; a++) {
		lo[a] = std::max((int)std::floor((box_lo[a] - origin[a]) / vs), 0);
		hi[a] = std::min((int)std::ceil((box_hi[a] - origin[a]) / vs), size[a] - 1);
		outside |= lo[a] > hi[a];
	}
	// Where the material at p came from (grid space): the most solid of
	// every copy's roots, as SculptTerrain.twist().
	auto source = [&](const Vector3 &q) { return sample_grid(grab_rest, q); };
	auto twist_source = [&](const Vector3 &p) {
		float value = -INFINITY;
		Vector3 from = p;
		auto take = [&](const Vector3 &q) {
			const float v = source(q);
			if (v > value) {
				value = v;
				from = q;
			}
		};
		const int SCAN = 16;
		for (const Copy &cp : copies) {
			const Vector3 d = p - cp.centre;
			const float rho = d.length();
			if (rho >= cp.reach) {
				take(p);
				continue;
			}
			if (rho >= r) {
				take(p);
			}
			if (rho < 1e-5f) {
				take(cp.centre);
				continue;
			}
			auto land = [&](float u) { return u * (1.0f + (cp.k - 1.0f) * brush_falloff(u / r)) - rho; };
			auto source_of = [&](float u) {
				const float sv = brush_falloff(u / r);
				const Quaternion turn = Quaternion().slerp(cp.q, sv);
				return cp.centre + turn.inverse().xform(d) / (1.0f + (cp.k - 1.0f) * sv);
			};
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
		return from;
	};
	bool any = false;
	if (!outside) {
		// The grid moves.
		const std::vector<float> before = rest;
		for (int z = lo.z; z <= hi.z; z++) {
			for (int y = lo.y; y <= hi.y; y++) {
				for (int x = lo.x; x <= hi.x; x++) {
					const Vector3 p((float)x, (float)y, (float)z);
					const size_t i = index(x, y, z);
					const Vector3 from = twist_source(p);
					rest[i] = source(from);
					const Vector3i m = Vector3i(from.round()).clamp(Vector3i(), size - Vector3i(1, 1, 1));
					materials[i] = grab_materials[index(m.x, m.y, m.z)];
				}
			}
		}
		repair(rest, before, lo, hi);
		any = rest != before;
	}
	if (any) {
		edited = true;
		changed();
	}
	return any;
}

// --- Materials, splitting, hulls ------------------------------------------------------

void DensityShape::physical_properties_now(double &r_mass, double &r_bounce, double &r_friction) const {
	r_mass = 0.0;
	r_bounce = 0.5;
	r_friction = 0.5;
	if (rest.size() != count()) {
		return;
	}
	const double cube = voxel_size * voxel_size * voxel_size;
	double bounce = 0.0, friction = 0.0, skin = 0.0;
	const std::vector<float> &v = rest;
	for (int z = 0; z < size.z; z++) {
		for (int y = 0; y < size.y; y++) {
			for (int x = 0; x < size.x; x++) {
				const size_t i = index(x, y, z);
				if (v[i] <= 0.0f) {
					continue;
				}
				const MaterialPhysics m = material_physics(materials[i]);
				r_mass += m.density * cube * MASS_PER_VOXEL;
				if (v[i] < 1.5f) { // the skin: what touches things
					bounce += m.bounce;
					friction += m.friction;
					skin += 1.0;
				}
			}
		}
	}
	if (skin > 0.0) {
		r_bounce = bounce / skin;
		r_friction = friction / skin;
	}
	r_mass = std::max(r_mass, 0.01);
}

void DensityShape::update_mass_cache() const {
	if (mass_version == version) {
		return;
	}
	mass_version = version;
	physical_properties_now(cached_mass, cached_bounce, cached_friction);
	mass_properties_now(cached_centroid, cached_inertia);
}

void DensityShape::physical_properties(double &r_mass, double &r_bounce, double &r_friction) const {
	update_mass_cache();
	r_mass = cached_mass;
	r_bounce = cached_bounce;
	r_friction = cached_friction;
}

void DensityShape::mass_properties(Vector3 &r_centroid, Basis &r_inertia) const {
	update_mass_cache();
	r_centroid = cached_centroid;
	r_inertia = cached_inertia;
}

double DensityShape::get_mass() const {
	double mass, bounce, friction;
	physical_properties(mass, bounce, friction);
	return mass;
}

Array DensityShape::split_parts(int p_min_voxels) {
	Array pieces;
	if (rest.size() != count() || !parts.empty()) {
		return pieces;
	}
	// Label the solid points of the rest shape by connected part (6 neighbours).
	const size_t n = count();
	std::vector<int> label(n, -1);
	std::vector<int> part_size;
	std::vector<size_t> queue;
	const std::vector<float> &v = rest;
	auto neighbours = [&](size_t i, auto &&p_f) {
		const int x = (int)(i % size.x), y = (int)((i / size.x) % size.y), z = (int)(i / ((size_t)size.x * size.y));
		if (x > 0) p_f(i - 1);
		if (x < size.x - 1) p_f(i + 1);
		if (y > 0) p_f(i - size.x);
		if (y < size.y - 1) p_f(i + size.x);
		if (z > 0) p_f(i - (size_t)size.x * size.y);
		if (z < size.z - 1) p_f(i + (size_t)size.x * size.y);
	};
	for (size_t s = 0; s < n; s++) {
		if (v[s] <= 0.0f || label[s] >= 0) {
			continue;
		}
		const int id = (int)part_size.size();
		part_size.push_back(0);
		queue.assign(1, s);
		label[s] = id;
		for (size_t q = 0; q < queue.size(); q++) {
			part_size[id]++;
			neighbours(queue[q], [&](size_t j) {
				if (v[j] > 0.0f && label[j] < 0) {
					label[j] = id;
					queue.push_back(j);
				}
			});
		}
	}
	if (part_size.size() <= 1) {
		return pieces;
	}
	// Every other point belongs to the nearest piece, by spreading the
	// labels out breadth first.
	queue.clear();
	for (size_t i = 0; i < n; i++) {
		if (label[i] >= 0) {
			queue.push_back(i);
		}
	}
	for (size_t q = 0; q < queue.size(); q++) {
		const int id = label[queue[q]];
		neighbours(queue[q], [&](size_t j) {
			if (label[j] < 0) {
				label[j] = id;
				queue.push_back(j);
			}
		});
	}
	const int biggest = (int)(std::max_element(part_size.begin(), part_size.end()) - part_size.begin());
	// One piece's own copy: everything else becomes air (then the distances
	// are repaired).
	auto only = [&](int p_id, std::vector<float> &r_rest) {
		r_rest = rest;
		for (size_t i = 0; i < n; i++) {
			if (label[i] != p_id) {
				r_rest[i] = std::min(r_rest[i], -0.5f);
			}
		}
		density_redistance(r_rest, size);
	};
	for (int id = 0; id < (int)part_size.size(); id++) {
		if (id == biggest || part_size[id] < p_min_voxels) {
			continue;
		}
		Ref<DensityShape> piece;
		piece.instantiate();
		piece->size = size;
		piece->origin = origin;
		piece->voxel_size = voxel_size;
		only(id, piece->rest);
		piece->materials = materials;
		piece->edited = true;
		piece->changed();
		pieces.push_back(piece);
	}
	std::vector<float> kept;
	only(biggest, kept);
	rest = std::move(kept);
	edited = true;
	changed();
	return pieces;
}

Ref<DensityShape> DensityShape::make_hull(const PackedVector3Array &p_points, int p_material, double p_voxel_size) {
	ERR_FAIL_COND_V_MSG(p_points.is_empty(), Ref<DensityShape>(), "DensityShape.make_hull(): no points.");
	std::vector<Vector3> points(p_points.ptr(), p_points.ptr() + p_points.size());
	// Give flat (or line, or single point) sets some thickness: points
	// across whatever directions they don't span.
	Vector3 centre;
	for (const Vector3 &p : points) {
		centre += p;
	}
	centre /= (float)points.size();
	Vector3 a_dir, normal;
	for (const Vector3 &p : points) {
		if ((p - centre).length() > 1e-3f) {
			a_dir = (p - centre).normalized();
			break;
		}
	}
	if (a_dir != Vector3()) {
		for (const Vector3 &p : points) {
			const Vector3 c = a_dir.cross(p - centre);
			if (c.length() > 1e-3f) {
				normal = c.normalized();
				break;
			}
		}
	}
	bool flat = true;
	if (normal != Vector3()) {
		for (const Vector3 &p : points) {
			if (std::abs((p - centre).dot(normal)) > 0.05f) {
				flat = false;
				break;
			}
		}
	}
	if (flat) {
		std::vector<Vector3> dirs;
		if (a_dir == Vector3()) {
			dirs = { Vector3(1, 0, 0), Vector3(0, 1, 0), Vector3(0, 0, 1) }; // one point
		} else if (normal == Vector3()) {
			const Vector3 u = a_dir.cross(std::abs(a_dir.y) < 0.9f ? Vector3(0, 1, 0) : Vector3(1, 0, 0)).normalized();
			dirs = { u, a_dir.cross(u).normalized() }; // a line
		} else {
			dirs = { normal }; // a plane
		}
		const std::vector<Vector3> base = points;
		points.clear();
		for (const Vector3 &p : base) {
			for (const Vector3 &d : dirs) {
				points.push_back(p + d * 0.75f);
				points.push_back(p - d * 0.75f);
			}
		}
	}
	// The hull's faces: every plane through three points with all the
	// others on one side (fine for the few points the geometry tool places).
	std::vector<Plane> planes;
	const int m = (int)points.size();
	for (int i = 0; i < m; i++) {
		for (int j = i + 1; j < m; j++) {
			for (int k = j + 1; k < m; k++) {
				Vector3 nrm = (points[j] - points[i]).cross(points[k] - points[i]);
				if (nrm.length() < 1e-5f) {
					continue;
				}
				nrm.normalize();
				const float d = nrm.dot(points[i]);
				bool above = false, below = false;
				for (int q = 0; q < m && !(above && below); q++) {
					const float s = nrm.dot(points[q]) - d;
					above |= s > 1e-3f;
					below |= s < -1e-3f;
				}
				if (above && below) {
					continue;
				}
				const Plane plane = above ? Plane(-nrm, -d) : Plane(nrm, d); // facing out
				bool known = false;
				for (const Plane &e : planes) {
					known |= e.normal.dot(plane.normal) > 0.9999f && std::abs(e.d - plane.d) < 1e-3f;
				}
				if (!known) {
					planes.push_back(plane);
				}
			}
		}
	}
	Vector3 lo = points[0], hi = points[0];
	for (const Vector3 &p : points) {
		lo = lo.min(p);
		hi = hi.max(p);
	}
	// Room for the whole distance band around it: stamped into the terrain,
	// its distances replace the old ones out to the clamp (a thinner pad left
	// the ground's old, farther distances just above a box's top, and the
	// player, trusting them, dropped into it and was pushed back out every
	// frame).
	const float pad_by = std::ceil(DENSITY_CLAMP) + 1.0f;
	const Vector3 pad = Vector3(pad_by, pad_by, pad_by);
	lo -= pad;
	hi += pad;
	Ref<DensityShape> shape;
	shape.instantiate();
	double vs = std::max(p_voxel_size, 0.01);
	const Vector3 extent = hi - lo;
	vs = std::max(vs, (double)std::max({ extent.x, extent.y, extent.z }) / (MAX_SIZE - 1));
	shape->voxel_size = vs;
	shape->origin = lo;
	shape->size = Vector3i((int)std::ceil(extent.x / vs) + 1, (int)std::ceil(extent.y / vs) + 1, (int)std::ceil(extent.z / vs) + 1).min(Vector3i(MAX_SIZE, MAX_SIZE, MAX_SIZE));
	shape->rest.assign(shape->count(), 0.0f);
	shape->materials.assign(shape->count(), (MaterialId)std::max(p_material, 0));
	for (int z = 0; z < shape->size.z; z++) {
		for (int y = 0; y < shape->size.y; y++) {
			for (int x = 0; x < shape->size.x; x++) {
				const Vector3 p = lo + Vector3((float)x, (float)y, (float)z) * (float)vs;
				float outside = -1e30f; // how far beyond the farthest face
				for (const Plane &pl : planes) {
					outside = std::max(outside, pl.normal.dot(p) - pl.d);
				}
				shape->rest[shape->index(x, y, z)] = std::clamp(-outside / (float)vs, -DENSITY_CLAMP, DENSITY_CLAMP);
			}
		}
	}
	shape->edited = true;
	shape->changed();
	return shape;
}

Ref<DensityShape> DensityShape::make_primitive(int p_kind, const Vector3 &p_size, double p_thickness, int p_material) {
	const Vector3 half = p_size.abs() * 0.5f;
	const float pad = std::ceil(DENSITY_CLAMP) + 1.0f;
	const Vector3 lo = -half - Vector3(pad, pad, pad), extent = (half + Vector3(pad, pad, pad)) * 2.0f;
	Ref<DensityShape> shape;
	shape.instantiate();
	const double vs = std::max(1.0, (double)std::max({ extent.x, extent.y, extent.z }) / (MAX_SIZE - 1));
	shape->voxel_size = vs;
	shape->origin = lo;
	shape->size = Vector3i((int)std::ceil(extent.x / vs) + 1, (int)std::ceil(extent.y / vs) + 1, (int)std::ceil(extent.z / vs) + 1).min(Vector3i(MAX_SIZE, MAX_SIZE, MAX_SIZE));
	shape->rest.assign(shape->count(), 0.0f);
	shape->materials.assign(shape->count(), (MaterialId)std::max(p_material, 0));
	// (A shell thinner than the voxels would vanish: at least one thick.)
	const float thickness = p_thickness > 0.0 ? std::max((float)p_thickness, (float)vs) : 0.0f;
	for (int z = 0; z < shape->size.z; z++) {
		for (int y = 0; y < shape->size.y; y++) {
			for (int x = 0; x < shape->size.x; x++) {
				const Vector3 p = lo + Vector3((float)x, (float)y, (float)z) * (float)vs;
				shape->rest[shape->index(x, y, z)] = std::clamp(primitive_shell(p_kind, p, half, thickness) / (float)vs, -DENSITY_CLAMP, DENSITY_CLAMP);
			}
		}
	}
	shape->edited = true;
	shape->changed();
	return shape;
}

// --- Solids (scripts' shapes) ------------------------------------------------------

Ref<DensityShape> DensityShape::make_solids(const Array &p_solids, double p_voxel_size) {
	struct Solid {
		int type = 0;
		Vector3 a, b, r;
		float ra = 0.0f, rb = 0.0f;
		MaterialId material = MAT_STONE;
		Vector3 lo, hi;
	};
	std::vector<Solid> solids;
	Vector3 lo(1e30f, 1e30f, 1e30f), hi(-1e30f, -1e30f, -1e30f);
	for (int64_t i = 0; i < p_solids.size(); i++) {
		const Dictionary d = p_solids[i];
		Solid solid;
		solid.type = d.get("type", 0);
		solid.a = d.get("a", Vector3());
		solid.material = (MaterialId)(int)d.get("material", (int)MAT_STONE);
		if (solid.type == 0) {
			solid.r = ((Vector3)d.get("r", Vector3(1, 1, 1))).max(Vector3(0.01f, 0.01f, 0.01f));
			solid.lo = solid.a - solid.r;
			solid.hi = solid.a + solid.r;
		} else {
			solid.b = d.get("b", solid.a);
			solid.ra = std::max((float)(double)d.get("ra", 1.0), 0.01f);
			solid.rb = std::max((float)(double)d.get("rb", solid.ra), 0.01f);
			const float r = std::max(solid.ra, solid.rb);
			solid.lo = solid.a.min(solid.b) - Vector3(r, r, r);
			solid.hi = solid.a.max(solid.b) + Vector3(r, r, r);
		}
		lo = lo.min(solid.lo);
		hi = hi.max(solid.hi);
		solids.push_back(solid);
	}
	ERR_FAIL_COND_V_MSG(solids.empty(), Ref<DensityShape>(), "DensityShape.make_solids(): no solids.");
	// A few voxels of air round them (the surface's outside), coarser
	// voxels while it doesn't fit.
	double vs = std::max(p_voxel_size, 0.01);
	Vector3i n;
	Vector3 origin;
	while (true) {
		const float margin = 3.0f * (float)vs;
		origin = ((lo - Vector3(margin, margin, margin)) / (float)vs).floor() * (float)vs;
		const Vector3 far = hi + Vector3(margin, margin, margin);
		n = Vector3i(((far - origin) / (float)vs).ceil()) + Vector3i(1, 1, 1);
		if ((n.x <= MAX_SIZE && n.y <= MAX_SIZE && n.z <= MAX_SIZE) || vs >= MAX_VOXEL_SIZE) {
			n = n.min(Vector3i(MAX_SIZE, MAX_SIZE, MAX_SIZE));
			break;
		}
		vs *= 2.0;
	}
	const size_t count = (size_t)n.x * n.y * n.z;
	std::vector<float> density(count, -1e30f);
	std::vector<MaterialId> materials(count, solids[0].material);
	auto distance = [](const Solid &s, const Vector3 &p) -> float {
		if (s.type == 0) {
			// Ellipsoid: a close bound of the true distance.
			const Vector3 q = (p - s.a) / s.r;
			const float k0 = q.length();
			if (k0 < 1e-5f) {
				return std::min({ s.r.x, s.r.y, s.r.z });
			}
			const float k1 = (q / s.r).length();
			return -k0 * (k0 - 1.0f) / k1;
		}
		const Vector3 ab = s.b - s.a;
		const float t = std::clamp((p - s.a).dot(ab) / std::max(ab.length_squared(), 1e-6f), 0.0f, 1.0f);
		return s.ra + (s.rb - s.ra) * t - p.distance_to(s.a + ab * t);
	};
	// Each solid at the points within the stored distances of it (each
	// point's material: the most solid one's, so air near a surface has the
	// surface's; farther points are clamped air anyway).
	const float reach = (DENSITY_CLAMP + 1.0f) * (float)vs;
	for (const Solid &s : solids) {
		const Vector3i a = Vector3i(((s.lo - Vector3(reach, reach, reach) - origin) / (float)vs).floor()).max(Vector3i()).min(n - Vector3i(1, 1, 1));
		const Vector3i b = Vector3i(((s.hi + Vector3(reach, reach, reach) - origin) / (float)vs).ceil()).max(Vector3i()).min(n - Vector3i(1, 1, 1));
		WorkerPool::get().run(b.z - a.z + 1, [&](int dz) {
			const int z = a.z + dz;
			for (int y = a.y; y <= b.y; y++) {
				for (int x = a.x; x <= b.x; x++) {
					const size_t i = ((size_t)z * n.y + y) * n.x + x;
					const float d = distance(s, origin + Vector3((float)x, (float)y, (float)z) * (float)vs) / (float)vs;
					if (d > density[i]) {
						density[i] = d;
						materials[i] = s.material;
					}
				}
			}
		});
	}
	Ref<DensityShape> shape;
	shape.instantiate();
	shape->init_grid(n, origin, vs, std::move(density), std::move(materials));
	return shape;
}

// --- Scripting -----------------------------------------------------------------------


Array DensityShape::make_mesh_arrays() const {
	Array out;
	if (rest.empty() || size.x < 2 || size.y < 2 || size.z < 2) {
		return out;
	}
	const float vs = (float)voxel_size;
	const SculptTerrain *terrain = SculptTerrain::get_singleton();
	// A vertex in each cell the surface crosses: the average of where it
	// crosses the cell's edges.
	const Vector3i cells(size.x - 1, size.y - 1, size.z - 1);
	auto cell_index = [&](int x, int y, int z) { return ((size_t)z * cells.y + y) * cells.x + x; };
	std::vector<int> vertex_of((size_t)cells.x * cells.y * cells.z, -1);
	PackedVector3Array vertices, normals;
	PackedColorArray colors;
	static const int edges[12][2] = { { 0, 1 }, { 2, 3 }, { 4, 5 }, { 6, 7 }, { 0, 2 }, { 1, 3 }, { 4, 6 }, { 5, 7 }, { 0, 4 }, { 1, 5 }, { 2, 6 }, { 3, 7 } };
	for (int z = 0; z < cells.z; z++) {
		for (int y = 0; y < cells.y; y++) {
			for (int x = 0; x < cells.x; x++) {
				float d[8];
				int inside = 0;
				for (int k = 0; k < 8; k++) {
					d[k] = rest[index(x + (k & 1), y + ((k >> 1) & 1), z + ((k >> 2) & 1))];
					inside += d[k] > 0.0f ? 1 : 0;
				}
				if (inside == 0 || inside == 8) {
					continue;
				}
				Vector3 sum;
				int count = 0;
				for (const auto &e : edges) {
					const float a = d[e[0]], b = d[e[1]];
					if ((a > 0.0f) == (b > 0.0f)) {
						continue;
					}
					const float t = a / (a - b);
					const Vector3 pa((float)(e[0] & 1), (float)((e[0] >> 1) & 1), (float)((e[0] >> 2) & 1));
					const Vector3 pb((float)(e[1] & 1), (float)((e[1] >> 1) & 1), (float)((e[1] >> 2) & 1));
					sum += pa + (pb - pa) * t;
					count++;
				}
				const Vector3 grid = Vector3((float)x, (float)y, (float)z) + sum / (float)count;
				const Vector3 local = origin + grid * vs;
				vertex_of[cell_index(x, y, z)] = (int)vertices.size();
				vertices.push_back(local);
				normals.push_back(get_normal(local));
				// The material of the cell's most solid corner.
				int best = 0;
				for (int k = 1; k < 8; k++) {
					if (d[k] > d[best]) {
						best = k;
					}
				}
				const MaterialId m = materials.empty() ? 0 : materials[index(x + (best & 1), y + ((best >> 1) & 1), z + ((best >> 2) & 1))];
				const Color color = terrain != nullptr ? terrain->get_material_color((int)m) : Color(1, 1, 1);
				colors.push_back(color.srgb_to_linear());
			}
		}
	}
	// A quad for each grid edge the surface crosses, joining the four cells
	// round it; each triangle turned to face the way out.
	PackedInt32Array indices;
	auto add_triangle = [&](int a, int b, int c) {
		const Vector3 n = (vertices[b] - vertices[a]).cross(vertices[c] - vertices[a]);
		const Vector3 out_dir = normals[a] + normals[b] + normals[c];
		// (Godot's front faces wind clockwise: their cross product faces in.)
		if (n.dot(out_dir) > 0.0f) {
			std::swap(b, c);
		}
		indices.push_back(a);
		indices.push_back(b);
		indices.push_back(c);
	};
	for (int z = 0; z < size.z; z++) {
		for (int y = 0; y < size.y; y++) {
			for (int x = 0; x < size.x; x++) {
				const bool here = rest[index(x, y, z)] > 0.0f;
				for (int axis = 0; axis < 3; axis++) {
					Vector3i next(x, y, z);
					next[axis] += 1;
					if (next[axis] >= size[axis] || (rest[index(next.x, next.y, next.z)] > 0.0f) == here) {
						continue;
					}
					// The four cells sharing this edge.
					const int u = (axis + 1) % 3, v = (axis + 2) % 3;
					int quad[4];
					bool ok = true;
					for (int k = 0; k < 4 && ok; k++) {
						Vector3i cell(x, y, z);
						cell[u] -= (k == 1 || k == 2) ? 1 : 0;
						cell[v] -= (k >= 2) ? 1 : 0;
						if (cell.x < 0 || cell.y < 0 || cell.z < 0 || cell.x >= cells.x || cell.y >= cells.y || cell.z >= cells.z) {
							ok = false;
							break;
						}
						quad[k] = vertex_of[cell_index(cell.x, cell.y, cell.z)];
						ok = quad[k] >= 0;
					}
					if (!ok) {
						continue;
					}
					add_triangle(quad[0], quad[1], quad[2]);
					add_triangle(quad[0], quad[2], quad[3]);
				}
			}
		}
	}
	if (indices.is_empty()) {
		return out;
	}
	out.resize(Mesh::ARRAY_MAX);
	out[Mesh::ARRAY_VERTEX] = vertices;
	out[Mesh::ARRAY_NORMAL] = normals;
	out[Mesh::ARRAY_COLOR] = colors;
	out[Mesh::ARRAY_INDEX] = indices;
	return out;
}

void DensityShape::_bind_methods() {
	ClassDB::bind_method(D_METHOD("set_size", "size"), &DensityShape::set_size);
	ClassDB::bind_method(D_METHOD("get_size"), &DensityShape::get_size);
	ClassDB::bind_method(D_METHOD("set_origin", "origin"), &DensityShape::set_origin);
	ClassDB::bind_method(D_METHOD("get_origin"), &DensityShape::get_origin);
	ClassDB::bind_method(D_METHOD("set_voxel_size", "size"), &DensityShape::set_voxel_size);
	ClassDB::bind_method(D_METHOD("get_voxel_size"), &DensityShape::get_voxel_size);
	ClassDB::bind_method(D_METHOD("set_rest", "bytes"), &DensityShape::set_rest);
	ClassDB::bind_method(D_METHOD("get_rest"), &DensityShape::get_rest);
	ClassDB::bind_method(D_METHOD("set_materials", "bytes"), &DensityShape::set_materials);
	ClassDB::bind_method(D_METHOD("get_materials"), &DensityShape::get_materials);
	ClassDB::bind_method(D_METHOD("set_edited", "edited"), &DensityShape::set_edited);
	ClassDB::bind_method(D_METHOD("is_edited"), &DensityShape::is_edited);

	ClassDB::bind_method(D_METHOD("get_part_count"), &DensityShape::get_part_count);
	ClassDB::bind_method(D_METHOD("get_part_name", "part"), &DensityShape::get_part_name);
	ClassDB::bind_method(D_METHOD("set_part_name", "part", "name"), &DensityShape::set_part_name);
	ClassDB::bind_method(D_METHOD("find_part", "name"), &DensityShape::find_part);
	ClassDB::bind_method(D_METHOD("get_part_parent", "part"), &DensityShape::get_part_parent);
	ClassDB::bind_method(D_METHOD("get_part_pivot", "part"), &DensityShape::get_part_pivot);
	ClassDB::bind_method(D_METHOD("set_part_pivot", "part", "pivot"), &DensityShape::set_part_pivot);
	ClassDB::bind_method(D_METHOD("move_part_pivot", "part", "point"), &DensityShape::move_part_pivot);
	ClassDB::bind_method(D_METHOD("get_part_shape", "part"), &DensityShape::get_part_shape);
	ClassDB::bind_method(D_METHOD("get_part_rest_transform", "part"), &DensityShape::get_part_rest_transform);
	ClassDB::bind_method(D_METHOD("add_part", "name", "parent", "point"), &DensityShape::add_part);
	ClassDB::bind_method(D_METHOD("remove_part", "part", "keep_solid"), &DensityShape::remove_part, DEFVAL(true));
	ClassDB::bind_method(D_METHOD("set_blend_radius", "radius"), &DensityShape::set_blend_radius);
	ClassDB::bind_method(D_METHOD("get_blend_radius"), &DensityShape::get_blend_radius);
	ClassDB::bind_method(D_METHOD("get_model_version"), &DensityShape::get_model_version);
	ClassDB::bind_method(D_METHOD("merged"), &DensityShape::merged);
	ClassDB::bind_method(D_METHOD("has_parts"), &DensityShape::has_parts);
	ClassDB::bind_method(D_METHOD("model_density", "point", "posed"), &DensityShape::_model_density, DEFVAL(Array()));
	ClassDB::bind_method(D_METHOD("assign_to_part", "center", "radius", "part", "posed"), &DensityShape::_assign_to_part, DEFVAL(Array()));
	ClassDB::bind_method(D_METHOD("set_part_shapes", "shapes"), &DensityShape::set_part_shapes);
	ClassDB::bind_method(D_METHOD("get_part_shapes"), &DensityShape::get_part_shapes);
	ClassDB::bind_method(D_METHOD("set_part_names", "names"), &DensityShape::set_part_names);
	ClassDB::bind_method(D_METHOD("get_part_names"), &DensityShape::get_part_names);
	ClassDB::bind_method(D_METHOD("set_part_parents", "parents"), &DensityShape::set_part_parents);
	ClassDB::bind_method(D_METHOD("get_part_parents"), &DensityShape::get_part_parents);
	ClassDB::bind_method(D_METHOD("set_part_pivots", "pivots"), &DensityShape::set_part_pivots);
	ClassDB::bind_method(D_METHOD("get_part_pivots"), &DensityShape::get_part_pivots);
	ClassDB::bind_method(D_METHOD("set_root_name", "name"), &DensityShape::set_root_name);
	ClassDB::bind_method(D_METHOD("get_root_name"), &DensityShape::get_root_name);

	ClassDB::bind_static_method("DensityShape", D_METHOD("make_sphere", "radius", "material", "stripe_material", "voxel_size"), &DensityShape::make_sphere, DEFVAL(-1), DEFVAL(1.0));
	ClassDB::bind_method(D_METHOD("bake_mesh", "triangles", "colors", "voxel_size", "margin"), &DensityShape::bake_mesh);
	ClassDB::bind_method(D_METHOD("duplicate_shape"), &DensityShape::duplicate_shape);
	ClassDB::bind_method(D_METHOD("set_detail", "detail"), &DensityShape::set_detail);
	ClassDB::bind_method(D_METHOD("get_detail"), &DensityShape::get_detail);
	ClassDB::bind_method(D_METHOD("has_detail"), &DensityShape::has_detail);
	ClassDB::bind_method(D_METHOD("make_mesh_arrays"), &DensityShape::make_mesh_arrays);
	ClassDB::bind_method(D_METHOD("resampled", "voxel_size"), &DensityShape::resampled);
	ClassDB::bind_method(D_METHOD("mirrored", "point", "normal"), &DensityShape::mirrored);
	ClassDB::bind_method(D_METHOD("to_dict"), &DensityShape::to_dict);
	ClassDB::bind_static_method("DensityShape", D_METHOD("from_dict", "dict"), &DensityShape::from_dict);
	ClassDB::bind_method(D_METHOD("get_density", "position"), &DensityShape::get_density);
	ClassDB::bind_method(D_METHOD("get_normal", "position"), &DensityShape::get_normal);
	ClassDB::bind_method(D_METHOD("get_material_at", "position"), &DensityShape::get_material_at);
	ClassDB::bind_method(D_METHOD("apply_brush", "center", "radius", "strength", "mode", "material"), &DensityShape::apply_brush, DEFVAL(-1));
	ClassDB::bind_method(D_METHOD("paint_color", "center", "radius", "color", "opacity", "hardness", "scatter", "seed"), &DensityShape::paint_color, DEFVAL(0.0), DEFVAL(0));
	ClassDB::bind_method(D_METHOD("paint_fill", "center", "threshold", "material", "color", "opacity", "scatter", "seed"), &DensityShape::paint_fill);
	ClassDB::bind_method(D_METHOD("get_version"), &DensityShape::get_version);
	ClassDB::bind_method(D_METHOD("get_volume"), &DensityShape::get_volume);
	ClassDB::bind_method(D_METHOD("get_mass"), &DensityShape::get_mass);
	ClassDB::bind_method(D_METHOD("is_empty"), &DensityShape::is_empty);
	ClassDB::bind_method(D_METHOD("split_parts", "min_voxels"), &DensityShape::split_parts, DEFVAL(4));
	ClassDB::bind_static_method("DensityShape", D_METHOD("make_hull", "points", "material", "voxel_size"), &DensityShape::make_hull, DEFVAL(1.0));
	ClassDB::bind_static_method("DensityShape", D_METHOD("make_solids", "solids", "voxel_size"), &DensityShape::make_solids, DEFVAL(1.0));
	ClassDB::bind_static_method("DensityShape", D_METHOD("make_primitive", "kind", "size", "thickness", "material"), &DensityShape::make_primitive);

	// Saved: size first (it sizes the rest), the parts after the root's grid.
	ADD_PROPERTY(PropertyInfo(Variant::VECTOR3I, "size", PROPERTY_HINT_NONE, "", PROPERTY_USAGE_STORAGE), "set_size", "get_size");
	ADD_PROPERTY(PropertyInfo(Variant::VECTOR3, "origin"), "set_origin", "get_origin");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "voxel_size", PROPERTY_HINT_RANGE, "0.01,16,0.01"), "set_voxel_size", "get_voxel_size");
	ADD_PROPERTY(PropertyInfo(Variant::PACKED_BYTE_ARRAY, "rest", PROPERTY_HINT_NONE, "", PROPERTY_USAGE_STORAGE), "set_rest", "get_rest");
	ADD_PROPERTY(PropertyInfo(Variant::PACKED_BYTE_ARRAY, "materials", PROPERTY_HINT_NONE, "", PROPERTY_USAGE_STORAGE), "set_materials", "get_materials");
	ADD_PROPERTY(PropertyInfo(Variant::BOOL, "edited", PROPERTY_HINT_NONE, "", PROPERTY_USAGE_STORAGE), "set_edited", "is_edited");
	ADD_PROPERTY(PropertyInfo(Variant::STRING, "root_name"), "set_root_name", "get_root_name");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "blend_radius", PROPERTY_HINT_RANGE, "0,16,0.05"), "set_blend_radius", "get_blend_radius");
	ADD_PROPERTY(PropertyInfo(Variant::ARRAY, "part_shapes", PROPERTY_HINT_ARRAY_TYPE, "DensityShape", PROPERTY_USAGE_STORAGE), "set_part_shapes", "get_part_shapes");
	ADD_PROPERTY(PropertyInfo(Variant::PACKED_STRING_ARRAY, "part_names", PROPERTY_HINT_NONE, "", PROPERTY_USAGE_STORAGE), "set_part_names", "get_part_names");
	ADD_PROPERTY(PropertyInfo(Variant::PACKED_INT32_ARRAY, "part_parents", PROPERTY_HINT_NONE, "", PROPERTY_USAGE_STORAGE), "set_part_parents", "get_part_parents");
	ADD_PROPERTY(PropertyInfo(Variant::ARRAY, "part_pivots", PROPERTY_HINT_NONE, "", PROPERTY_USAGE_STORAGE), "set_part_pivots", "get_part_pivots");
	// Last: loading sets the grid first, and an edit drops the detail.
	ADD_PROPERTY(PropertyInfo(Variant::DICTIONARY, "detail", PROPERTY_HINT_NONE, "", PROPERTY_USAGE_STORAGE), "set_detail", "get_detail");
}
