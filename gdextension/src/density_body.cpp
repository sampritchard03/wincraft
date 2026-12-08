#include "density_body.h"

#include <chrono>

#include "sculpt_terrain.h"

#include <godot_cpp/classes/engine.hpp>
#include <godot_cpp/classes/mesh_instance3d.hpp>
#include <godot_cpp/classes/skeleton3d.hpp>
#include <godot_cpp/classes/skin.hpp>
#include <godot_cpp/classes/node3d.hpp>
#include <godot_cpp/classes/time.hpp>
#include <godot_cpp/core/class_db.hpp>
#include <godot_cpp/core/object.hpp>

#include <algorithm>
#include <map>
#include <cmath>

using namespace godot;

namespace {

// How far a body may sink into what it touches before being pushed out:
// a little, so resting contacts stay touching from one step to the next.
constexpr double SLOP = 0.05;
// Below this approach speed (voxels per second, at least) a contact doesn't
// bounce: things come to rest instead of buzzing.
constexpr double REST_SPEED_MIN = 4.0;
// A step is split so nothing moves more than this fraction of its smallest
// sphere's radius at a time (and can't pass through thin ground), into at
// most MAX_SUBSTEPS.
constexpr double SUBSTEP_TRAVEL = 0.4;
constexpr int MAX_SUBSTEPS = 12;
// Bodies within this (voxels, from their bounds to the camera) are stepped
// every physics frame; see step_all().
constexpr double LOD_NEAR = 160.0;
// A body this slow (voxels / radians per second) for SLEEP_TIME seconds
// while touching something stops being simulated until something wakes it.
constexpr double SLEEP_LINEAR = 3.0;
constexpr double SLEEP_ANGULAR = 0.6;
constexpr double SLEEP_TIME = 0.6;
// A sleeping body woken by a contact must be hit at least this fast, or
// pushed in this deep, so one at rest against something can stay asleep.
constexpr double WAKE_SPEED = 1.0;
constexpr int MAX_CONTACTS = 16;
// The player counts as standing when its lowest sphere is this close to a floor.
constexpr double SKIN = 0.3;
// The player's mass per cubic voxel: about what bodies made from the ground
// weigh (DensityShape's MASS_PER_VOXEL), so pushing a boulder the size of
// it is hard work and a pebble isn't.
constexpr double PLAYER_MASS_PER_VOXEL = 0.01;

// The player (a frozen capsule) walking into something pushes it itself,
// in DensityCharacter3D::push_bodies(), as hard as it can.
bool is_character(const DensityBody3D *p_body) {
	return p_body != nullptr && p_body->is_freeze() && Object::cast_to<DensityCharacter3D>(const_cast<DensityBody3D *>(p_body)) != nullptr;
}

Basis zero_basis() {
	return Basis(Vector3(), Vector3(), Vector3());
}

// A mesh model's hull's planes (DensityBody3D::build_dop()): facing the
// cube's 6 faces (+x, -x, +y, -y, +z, -z first), 12 edges and 8 corners.
const std::vector<Vector3> &dop_normals() {
	static const std::vector<Vector3> list = [] {
		std::vector<Vector3> out = { Vector3(1, 0, 0), Vector3(-1, 0, 0), Vector3(0, 1, 0), Vector3(0, -1, 0), Vector3(0, 0, 1), Vector3(0, 0, -1) };
		for (int x = -1; x <= 1; x++) {
			for (int y = -1; y <= 1; y++) {
				for (int z = -1; z <= 1; z++) {
					if (std::abs(x) + std::abs(y) + std::abs(z) >= 2) {
						out.push_back(Vector3((float)x, (float)y, (float)z).normalized());
					}
				}
			}
		}
		return out;
	}();
	return list;
}

} // namespace

// --- DensityBody3D -----------------------------------------------------------------

std::vector<DensityBody3D *> &DensityBody3D::all() {
	static std::vector<DensityBody3D *> bodies;
	return bodies;
}

DensityBody3D::DensityBody3D() {
	spheres.push_back(Vector4(0, 0, 0, 2));
}

DensityBody3D::~DensityBody3D() {
	auto &list = all();
	list.erase(std::remove(list.begin(), list.end(), this), list.end());
}

void DensityBody3D::_notification(int p_what) {
	auto &list = all();
	if (p_what == NOTIFICATION_ENTER_TREE) {
		if (std::find(list.begin(), list.end(), this) == list.end()) {
			list.push_back(this);
		}
		has_written = false;
		world_centers.clear();
	} else if (p_what == NOTIFICATION_EXIT_TREE) {
		list.erase(std::remove(list.begin(), list.end(), this), list.end());
	} else if (p_what == NOTIFICATION_INTERNAL_PROCESS) {
		// Sculpted meshes drawn as they are now: once a frame, however many dabs.
		mesh_commit_due = false;
		for (size_t k = 0; k < meshes.size(); k++) {
			if (meshes[k].is_valid() && meshes[k]->commit()) {
				MeshInstance3D *node = mesh_node((int)k);
				if (node != nullptr && node->get_mesh() != meshes[k]->get_output_mesh()) {
					node->set_mesh(meshes[k]->get_output_mesh());
				}
			}
		}
		set_process_internal(false);
	}
}

void DensityBody3D::set_spheres(const PackedVector4Array &p_spheres) {
	spheres = p_spheres;
	inertia_dirty = true;
	world_centers.clear();
	wake();
}

void DensityBody3D::set_mass(double p_value) {
	mass = std::max(p_value, 1e-6);
	inertia_dirty = true;
}

void DensityBody3D::set_center_of_mass(const Vector3 &p_value) {
	center_of_mass = p_value;
	inertia_dirty = true;
}

void DensityBody3D::set_freeze(bool p_value) {
	freeze = p_value;
	wake();
}

void DensityBody3D::set_can_sleep(bool p_value) {
	can_sleep = p_value;
	if (!can_sleep) {
		wake();
	}
}

void DensityBody3D::set_sleeping(bool p_value) {
	if (p_value) {
		sleeping = true;
		linear_velocity = Vector3();
		angular_velocity = Vector3();
	} else {
		wake();
	}
}

void DensityBody3D::set_linear_velocity(const Vector3 &p_value) {
	linear_velocity = p_value;
	wake();
}

void DensityBody3D::set_angular_velocity(const Vector3 &p_value) {
	angular_velocity = p_value;
	wake();
}

uint64_t DensityBody3D::next_island = 1;

void DensityBody3D::wake() {
	sleeping = false;
	still_time = 0.0;
	if (island != 0) {
		// The rest of its island too (what it lay on, what lay on it).
		const uint64_t id = island;
		island = 0;
		for (DensityBody3D *b : all()) {
			if (b->island == id) {
				b->island = 0;
				b->sleeping = false;
				b->still_time = 0.0;
			}
		}
	}
}

bool DensityBody3D::shape_changed() const {
	if (shape.is_null()) {
		// A sculpted mesh: its hull made again at most every 100 ms meanwhile.
		return hull_mode() && get_mesh_version() != dop_version && (dop_version < 0 || now_ms() - inertia_ms >= 100);
	}
	if (synced_shape != shape.ptr() || synced_version != shape->get_structure_version()) {
		return true; // (parts added or taken away: at once)
	}
	if (shape->get_model_version() == shape_version) {
		return false;
	}
	// Edited: its mass and probes are made again at most every 100 ms while
	// it's brushed (not every dab).
	return shape_version < 0 || now_ms() - inertia_ms >= 100;
}

// --- Parts ---------------------------------------------------------------------------

namespace {

float transform_scale(const Transform3D &p_transform) {
	const Basis &b = p_transform.basis;
	return std::max((b.get_column(0).length() + b.get_column(1).length() + b.get_column(2).length()) / 3.0f, 1e-6f);
}

} // namespace

bool DensityBody3D::sync_parts() {
	if (shape.is_valid() && synced_shape == shape.ptr() && synced_version == shape->get_structure_version()) {
		return false;
	}
	synced_shape = shape.ptr();
	synced_version = shape.is_valid() ? shape->get_structure_version() : -1;
	const int count = shape.is_valid() ? shape->get_part_count() : 0;
	part_shapes.resize(count);
	part_parents.resize(count);
	part_pivots.resize(count);
	for (int k = 0; k < count; k++) {
		part_shapes[k] = shape->get_part_shape(k);
		part_parents[k] = shape->get_part_parent(k);
		part_pivots[k] = shape->get_part_pivot(k);
	}
	// The joint nodes: one per part, by name (kept as they are where the
	// names are the same: an animation goes on as it was).
	Node3D *holder = Object::cast_to<Node3D>(ObjectDB::get_instance(parts_node_id));
	if (holder == nullptr && count > 0) {
		holder = memnew(Node3D);
		holder->set_name("Parts");
		add_child(holder, false, INTERNAL_MODE_FRONT);
		parts_node_id = holder->get_instance_id();
	}
	bool nodes_changed = false;
	std::vector<uint64_t> ids(count, 0);
	if (holder != nullptr) {
		std::vector<Node *> old;
		for (int i = 0; i < holder->get_child_count(); i++) {
			old.push_back(holder->get_child(i));
		}
		std::vector<bool> used(old.size(), false);
		for (int k = 0; k < count; k++) {
			const String name = shape->get_part_name(k);
			Node3D *node = nullptr;
			for (size_t i = 0; i < old.size(); i++) {
				if (!used[i] && String(old[i]->get_name()) == name) {
					node = Object::cast_to<Node3D>(old[i]);
					used[i] = true;
					break;
				}
			}
			if (node == nullptr) {
				node = memnew(Node3D);
				node->set_name(name);
				holder->add_child(node);
				nodes_changed = true;
			}
			ids[k] = node->get_instance_id();
		}
		for (size_t i = 0; i < old.size(); i++) {
			if (!used[i]) {
				holder->remove_child(old[i]);
				old[i]->queue_free();
				nodes_changed = true;
			}
		}
	}
	part_node_ids = ids;
	joints.assign(count, Transform3D());
	posed.assign(count, Transform3D());
	posed_inverse.assign(count, Transform3D());
	posed_scale.assign(count, 1.0f);
	pose_dirty = true;
	read_joints();
	if (nodes_changed) {
		// Animations find the new joints (their track caches are made again).
		for (int i = 0; i < get_child_count(); i++) {
			Node *child = get_child(i);
			if (child->is_class("AnimationMixer")) {
				child->call("clear_caches");
			}
		}
	}
	inertia_dirty = true;
	return true;
}

bool DensityBody3D::read_joints() {
	if (shape.is_valid() && (synced_shape != shape.ptr() || synced_version != shape->get_structure_version())) {
		sync_parts();
		return true;
	}
	bool moved = false;
	for (size_t k = 0; k < part_node_ids.size(); k++) {
		const Node3D *node = Object::cast_to<Node3D>(ObjectDB::get_instance(part_node_ids[k]));
		const Transform3D j = node != nullptr ? node->get_transform() : Transform3D();
		if (j != joints[k]) {
			joints[k] = j;
			moved = true;
		}
	}
	if (moved || pose_dirty || posed.size() != part_node_ids.size()) {
		pose_dirty = false;
		probes_dirty = true;
		posed.resize(part_node_ids.size());
		posed_inverse.resize(part_node_ids.size());
		posed_scale.resize(part_node_ids.size());
		for (size_t k = 0; k < part_node_ids.size(); k++) {
			const int parent = part_parents[k];
			// (A parent comes before its children.)
			const Transform3D frame = parent >= 0 && parent < (int)k ? posed[parent] * part_pivots[k] : part_pivots[k];
			posed[k] = frame * joints[k];
			posed_inverse[k] = posed[k].affine_inverse();
			posed_scale[k] = transform_scale(posed[k]);
		}
	}
	return moved;
}

const std::vector<Ref<DensityShape>> &DensityBody3D::posed_parts() {
	read_joints();
	return part_shapes;
}

float DensityBody3D::grid_density(const Vector3 &p_local, int *r_part) const {
	const float blend = shape.is_valid() ? (float)shape->get_blend_radius() : 0.0f;
	float d = -1e30f, best = -1e30f;
	for (size_t k = 0; k < part_shapes.size(); k++) {
		const DensityShape *s = part_shapes[k].ptr();
		if (s == nullptr) {
			continue;
		}
		const float dk = s->sample_local(posed_inverse[k].xform(p_local)) * (float)s->get_voxel_size() * posed_scale[k];
		if (dk > best) {
			best = dk;
			if (r_part != nullptr) {
				*r_part = (int)k;
			}
		}
		d = k == 0 ? dk : density_smooth_union(d, dk, blend);
	}
	return d;
}

Vector3 DensityBody3D::grid_normal(const Vector3 &p_local) const {
	const float h = 0.5f * (float)(shape.is_valid() ? shape->get_voxel_size() : 1.0);
	const Vector3 grad(grid_density(p_local + Vector3(h, 0, 0)) - grid_density(p_local - Vector3(h, 0, 0)),
			grid_density(p_local + Vector3(0, h, 0)) - grid_density(p_local - Vector3(0, h, 0)),
			grid_density(p_local + Vector3(0, 0, h)) - grid_density(p_local - Vector3(0, 0, h)));
	return grad.length_squared() > 1e-12f ? -grad.normalized() : Vector3(0, 1, 0);
}

int DensityBody3D::get_part_count() const {
	return shape.is_valid() ? shape->get_part_count() : 0;
}

Node3D *DensityBody3D::get_part_node(int p_part) const {
	if (p_part < 0 || p_part >= (int)part_node_ids.size()) {
		return nullptr;
	}
	return Object::cast_to<Node3D>(ObjectDB::get_instance(part_node_ids[p_part]));
}

int DensityBody3D::find_part(const String &p_name) const {
	return shape.is_valid() ? shape->find_part(p_name) : -1;
}

Transform3D DensityBody3D::get_part_transform(int p_part) {
	read_joints();
	return p_part >= 0 && p_part < (int)posed.size() ? posed[p_part] : Transform3D();
}

Transform3D DensityBody3D::get_part_frame(int p_part) {
	read_joints();
	if (p_part < 0 || p_part >= (int)posed.size()) {
		return Transform3D();
	}
	const int parent = part_parents[p_part];
	return parent >= 0 ? posed[parent] * part_pivots[p_part] : part_pivots[p_part];
}

PackedFloat32Array DensityBody3D::get_part_pose() const {
	PackedFloat32Array out;
	if (mesh_mode()) {
		const Skeleton3D *skeleton = model_skeleton();
		for (int k = 0; skeleton != nullptr && k < skeleton->get_bone_count(); k++) {
			const Vector3 p = skeleton->get_bone_pose_position(k);
			const Quaternion q = skeleton->get_bone_pose_rotation(k);
			const Vector3 sc = skeleton->get_bone_pose_scale(k);
			for (float v : { p.x, p.y, p.z, q.x, q.y, q.z, q.w, sc.x, sc.y, sc.z }) {
				out.push_back(v);
			}
		}
		return out;
	}
	for (size_t k = 0; k < part_node_ids.size(); k++) {
		const Node3D *node = Object::cast_to<Node3D>(ObjectDB::get_instance(part_node_ids[k]));
		const Vector3 p = node != nullptr ? node->get_position() : Vector3();
		const Quaternion q = node != nullptr ? node->get_quaternion() : Quaternion();
		const Vector3 sc = node != nullptr ? node->get_scale() : Vector3(1, 1, 1);
		for (float v : { p.x, p.y, p.z, q.x, q.y, q.z, q.w, sc.x, sc.y, sc.z }) {
			out.push_back(v);
		}
	}
	return out;
}

void DensityBody3D::blend_part_pose(const PackedFloat32Array &p_pose, double p_weight) {
	constexpr int N = 10; // position, rotation, scale
	if (mesh_mode()) {
		Skeleton3D *skeleton = model_skeleton();
		for (int k = 0; skeleton != nullptr && k < skeleton->get_bone_count() && (int64_t)(k * N + N - 1) < p_pose.size(); k++) {
			const float *v = p_pose.ptr() + k * N;
			Quaternion q(v[3], v[4], v[5], v[6]);
			if (!q.is_normalized()) {
				q = q.length_squared() > 1e-8f ? q.normalized() : Quaternion();
			}
			const float w = (float)std::min(p_weight, 1.0);
			skeleton->set_bone_pose_position(k, skeleton->get_bone_pose_position(k).lerp(Vector3(v[0], v[1], v[2]), w));
			skeleton->set_bone_pose_rotation(k, skeleton->get_bone_pose_rotation(k).normalized().slerp(q, w));
			skeleton->set_bone_pose_scale(k, skeleton->get_bone_pose_scale(k).lerp(Vector3(v[7], v[8], v[9]), w));
		}
		return;
	}
	for (size_t k = 0; k < part_node_ids.size() && (int64_t)(k * N + N - 1) < p_pose.size(); k++) {
		Node3D *node = Object::cast_to<Node3D>(ObjectDB::get_instance(part_node_ids[k]));
		if (node == nullptr) {
			continue;
		}
		const float *v = p_pose.ptr() + k * N;
		const Vector3 p(v[0], v[1], v[2]);
		const Vector3 sc(v[7], v[8], v[9]);
		Quaternion q(v[3], v[4], v[5], v[6]);
		if (!q.is_normalized()) {
			q = q.length_squared() > 1e-8f ? q.normalized() : Quaternion();
		}
		if (p_weight >= 1.0) {
			node->set_position(p);
			node->set_quaternion(q);
			node->set_scale(sc);
		} else {
			// (quaternion and scale set apart: set_quaternion() keeps the scale.)
			node->set_position(node->get_position().lerp(p, (float)p_weight));
			node->set_quaternion(node->get_quaternion().normalized().slerp(q, (float)p_weight));
			node->set_scale(node->get_scale().lerp(sc, (float)p_weight));
		}
	}
}

void DensityBody3D::set_part_pose(const PackedFloat32Array &p_pose) {
	blend_part_pose(p_pose, 1.0);
}

void DensityBody3D::reset_part_pose() {
	for (size_t k = 0; k < part_node_ids.size(); k++) {
		Node3D *node = Object::cast_to<Node3D>(ObjectDB::get_instance(part_node_ids[k]));
		if (node != nullptr) {
			node->set_transform(Transform3D());
		}
	}
}

void DensityBody3D::place_probes() {
	probes_dirty = false;
	local_offsets.clear();
	local_radii.clear();
	has_model_box = false;
	// Every part's probes, where its joint has it: a share of about 96
	// between them (each part's list is spread evenly from its start, so its
	// first few cover it), more for bigger parts.
	std::vector<float> reach(part_shapes.size(), 0.0f);
	float total = 0.0f;
	for (size_t k = 0; k < part_shapes.size(); k++) {
		if (part_shapes[k].is_valid() && !part_shapes[k]->probes().empty()) {
			Vector3 lo, hi;
			part_shapes[k]->get_box(lo, hi);
			reach[k] = (hi - lo).length() * posed_scale[k];
			total += reach[k];
		}
	}
	for (size_t k = 0; k < part_shapes.size(); k++) {
		if (reach[k] <= 0.0f) {
			continue;
		}
		const std::vector<Vector4> &list = part_shapes[k]->probes();
		const size_t take = std::min(list.size(), part_shapes.size() == 1 ? list.size() : std::max<size_t>(8, (size_t)std::lround(96.0f * reach[k] / total)));
		for (size_t i = 0; i < take; i++) {
			const Vector4 &p = list[i];
			const Vector3 at = posed[k].xform(Vector3(p.x, p.y, p.z));
			local_offsets.push_back((at - com_local) * scale);
			local_radii.push_back(p.w * posed_scale[k] * (float)scale);
		}
		Vector3 lo, hi;
		part_shapes[k]->get_box(lo, hi, (float)part_shapes[k]->get_voxel_size());
		for (int c = 0; c < 8; c++) {
			const Vector3 q = posed[k].xform(Vector3((c & 1) ? hi.x : lo.x, (c & 2) ? hi.y : lo.y, (c & 4) ? hi.z : lo.z));
			model_lo = has_model_box ? model_lo.min(q) : q;
			model_hi = has_model_box ? model_hi.max(q) : q;
			has_model_box = true;
		}
	}
	finish_offsets();
}

std::vector<int> DensityBody3D::brush_parts(const Vector3 &p_local, float p_radius, bool p_adding) {
	read_joints();
	std::vector<int> list;
	const int count = (int)part_shapes.size();
	if (edit_part >= 0 && edit_part < count) {
		list.push_back(edit_part);
		return list;
	}
	if (p_adding || count == 1) {
		int best = 0;
		grid_density(p_local, &best);
		list.push_back(best);
		return list;
	}
	for (int k = 0; k < count; k++) {
		if (part_shapes[k].is_null()) {
			continue;
		}
		Vector3 lo, hi;
		const float r = p_radius / posed_scale[k];
		part_shapes[k]->get_box(lo, hi, r + DENSITY_CLAMP * (float)part_shapes[k]->get_voxel_size());
		const Vector3 c = posed_inverse[k].xform(p_local);
		if (c.distance_to(c.clamp(lo, hi)) <= 0.0f) {
			list.push_back(k);
		}
	}
	return list;
}

void DensityBody3D::own_copy() {
	if (shape.is_valid() && !own_shape) {
		shape = shape->duplicate_shape();
		own_shape = true;
		sync_parts();
	}
}

uint64_t DensityBody3D::now_ms() {
	return (uint64_t)std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now().time_since_epoch()).count();
}

void DensityBody3D::update_inertia() {
	inertia_dirty = false;
	inertia_ms = now_ms();
	local_offsets.clear();
	local_radii.clear();
	Basis inertia = zero_basis();
	if (shape.is_valid()) {
		sync_parts();
		read_joints();
		// A model: every part's solid, at rest, its mass spread (per unit
		// mass, about the centroid); its skin as probes, where the joints
		// have the parts now (place_probes()).
		shape_version = shape->get_model_version();
		double total = 0.0, bounce_sum = 0.0, friction_sum = 0.0;
		Vector3 weighted;
		struct Piece {
			double mass;
			Vector3 centroid;
			Basis unit; // per unit mass, about its centroid, the body's axes
		};
		std::vector<Piece> pieces;
		for (int k = 0; k < (int)part_shapes.size(); k++) {
			const DensityShape *grid = part_shapes[k].ptr();
			if (grid == nullptr || (k > 0 && grid->is_empty())) {
				continue;
			}
			const Transform3D rest = shape->get_part_rest_transform(k);
			const double s = transform_scale(rest);
			double m, b, f;
			grid->physical_properties(m, b, f);
			m *= s * s * s;
			Vector3 c;
			Basis unit;
			grid->mass_properties(c, unit);
			const Basis r = rest.basis.orthonormalized();
			pieces.push_back({ m, rest.xform(c), r * unit * r.transposed() * (float)(s * s) });
			total += m;
			bounce_sum += b * m;
			friction_sum += f * m;
			weighted += rest.xform(c) * (float)m;
		}
		if (pieces.empty() || total <= 0.0) {
			pieces.push_back({ 1.0, Vector3(), Basis() });
			total = 1.0;
		}
		const Vector3 centroid = weighted / (float)total;
		Basis unit = zero_basis();
		for (const Piece &piece : pieces) {
			const double w = piece.mass / total;
			const Vector3 d = piece.centroid - centroid; // parallel axis
			for (int a = 0; a < 3; a++) {
				for (int b = 0; b < 3; b++) {
					unit.rows[a][b] += w * (piece.unit.rows[a][b] + (a == b ? d.length_squared() : 0.0) - d[a] * d[b]);
				}
			}
		}
		if (auto_material_properties) {
			mass = std::max(total, 0.01) * scale * scale * scale;
			bounce = bounce_sum / total;
			friction = friction_sum / total;
		}
		com_local = auto_center_of_mass ? centroid : center_of_mass;
		const Vector3 shift = (centroid - com_local) * scale;
		for (int a = 0; a < 3; a++) {
			for (int b = 0; b < 3; b++) {
				inertia.rows[a][b] = mass * (unit.rows[a][b] * scale * scale + (a == b ? shift.length_squared() : 0.0) - shift[a] * shift[b]);
			}
		}
		place_probes();
		inverse_inertia_local = std::abs(inertia.determinant()) > 1e-12 ? inertia.inverse() : Basis();
		return;
	}
	if (hull_mode()) {
		// A mesh model: its hull, probed by spheres round its surface; its
		// inertia a solid box's as big as the hull.
		build_dop();
		const std::vector<Vector3> &normals = dop_normals();
		com_local = auto_center_of_mass ? dop_center : center_of_mass;
		// Half sizes along x, y, z (the first six planes face +-x, +-y, +-z).
		const Vector3 half(0.5f * (dop_offsets[0] + dop_offsets[1]), 0.5f * (dop_offsets[2] + dop_offsets[3]), 0.5f * (dop_offsets[4] + dop_offsets[5]));
		const float smallest_half = std::max(std::min(half.x, std::min(half.y, half.z)), 0.05f);
		constexpr int PROBES = 64;
		const float area = 4.0f * (float)Math_PI * (half.x * half.y + half.y * half.z + half.z * half.x) / 3.0f;
		const float spacing = std::sqrt(area / PROBES);
		const float r = std::clamp(0.6f * spacing, std::min(0.25f, smallest_half), smallest_half);
		for (int i = 0; i < PROBES; i++) {
			// Fibonacci sphere directions from the hull's middle.
			const float y = 1.0f - 2.0f * (i + 0.5f) / PROBES;
			const float ring = std::sqrt(std::max(0.0f, 1.0f - y * y));
			const float a = (float)i * 2.39996323f;
			const Vector3 u(std::cos(a) * ring, y, std::sin(a) * ring);
			float t = 1e30f;
			Vector3 facing = u;
			for (size_t k = 0; k < normals.size(); k++) {
				const float along = u.dot(normals[k]);
				if (along <= 1e-4f) {
					continue;
				}
				const float tk = (dop_offsets[k] - dop_center.dot(normals[k])) / along;
				if (tk < t) {
					t = tk;
					facing = normals[k];
				}
			}
			if (t >= 1e29f) {
				continue;
			}
			const Vector3 at = dop_center + u * std::max(t, 0.0f) - facing * r;
			local_offsets.push_back((at - com_local) * scale);
			local_radii.push_back(r * (float)scale);
		}
		const Vector3 size = half * 2.0f * (float)scale;
		const Vector3 shift = (dop_center - com_local) * scale;
		const double m = mass;
		const double diag[3] = { m / 12.0 * (size.y * size.y + size.z * size.z), m / 12.0 * (size.x * size.x + size.z * size.z),
			m / 12.0 * (size.x * size.x + size.y * size.y) };
		for (int a = 0; a < 3; a++) {
			for (int b = 0; b < 3; b++) {
				inertia.rows[a][b] = (a == b ? diag[a] + m * shift.length_squared() : 0.0) - m * shift[a] * shift[b];
			}
		}
		model_lo = Vector3(-dop_offsets[1], -dop_offsets[3], -dop_offsets[5]);
		model_hi = Vector3(dop_offsets[0], dop_offsets[2], dop_offsets[4]);
		has_model_box = true;
		finish_offsets();
		inverse_inertia_local = std::abs(inertia.determinant()) > 1e-12 ? inertia.inverse() : Basis();
		return;
	}
	{
		com_local = center_of_mass;
		double total = 0.0;
		for (int i = 0; i < (int)spheres.size(); i++) {
			total += std::pow(std::max((double)spheres[i].w, 1e-3) * scale, 3.0);
		}
		for (int i = 0; i < (int)spheres.size(); i++) {
			const Vector4 &s = spheres[i];
			const double r = std::max((double)s.w, 1e-3) * scale;
			const Vector3 d = (Vector3(s.x, s.y, s.z) - center_of_mass) * scale;
			local_offsets.push_back(d);
			local_radii.push_back((float)r);
			// Each sphere a solid ball (its share of the mass by volume), moved
			// out to where it sits (parallel axis theorem).
			const double m = mass * r * r * r / total;
			const double diagonal = 0.4 * m * r * r + m * d.length_squared();
			for (int a = 0; a < 3; a++) {
				for (int b = 0; b < 3; b++) {
					inertia.rows[a][b] += (a == b ? diagonal : 0.0) - m * d[a] * d[b];
				}
			}
		}
	}
	finish_offsets();
	inverse_inertia_local = std::abs(inertia.determinant()) > 1e-12 ? inertia.inverse() : Basis();
}


void DensityBody3D::finish_offsets() {
	// Group by octant (stored together, so a group is a range).
	{
		std::vector<std::pair<int, size_t>> order;
		for (size_t i = 0; i < local_offsets.size(); i++) {
			const Vector3 &o = local_offsets[i];
			order.push_back({ (o.x > 0.0f) | (o.y > 0.0f) << 1 | (o.z > 0.0f) << 2, i });
		}
		std::stable_sort(order.begin(), order.end(), [](const auto &a, const auto &b) { return a.first < b.first; });
		std::vector<Vector3> offsets;
		std::vector<float> radii;
		groups.clear();
		for (size_t k = 0; k < order.size(); k++) {
			if (k == 0 || order[k].first != order[k - 1].first) {
				groups.push_back({ Vector3(), 0.0f, (int)k, (int)k });
			}
			offsets.push_back(local_offsets[order[k].second]);
			radii.push_back(local_radii[order[k].second]);
			groups.back().end = (int)k + 1;
		}
		local_offsets = std::move(offsets);
		local_radii = std::move(radii);
		for (SphereGroup &g : groups) {
			Vector3 sum;
			for (int i = g.begin; i < g.end; i++) {
				sum += local_offsets[i];
			}
			g.center = sum / (float)(g.end - g.begin);
			for (int i = g.begin; i < g.end; i++) {
				g.radius = std::max(g.radius, (local_offsets[i] - g.center).length() + local_radii[i]);
			}
		}
	}
	bound = 0.0f;
	smallest = 1e9f;
	for (size_t i = 0; i < local_offsets.size(); i++) {
		bound = std::max(bound, local_offsets[i].length() + local_radii[i]);
		smallest = std::min(smallest, local_radii[i]);
	}
	if (local_offsets.empty()) {
		smallest = 1.0f;
	}
	// Probes are small, but a grid body can't slip through much less than
	// about its own size in a substep: count its reach, not its probes.
	if (solid_model()) {
		smallest = std::max(smallest, std::min(bound * 0.5f, 3.0f));
	}
}

Basis DensityBody3D::inverse_inertia_world() const {
	return rotation * inverse_inertia_local * rotation.transposed();
}

void DensityBody3D::begin_step(bool p_teleports) {
	const Transform3D t = get_global_transform();
	if (p_teleports && has_written && !t.is_equal_approx(written)) {
		wake(); // moved by something else: a teleport
	}
	const double s = t.basis.get_column(0).length();
	const double new_scale = s > 1e-6 ? s : 1.0;
	if (std::abs(new_scale - scale) > 1e-6) {
		scale = new_scale;
		inertia_dirty = true;
	}
	rotation = t.basis.orthonormalized();
	if (inertia_dirty || shape_changed()) {
		update_inertia();
	} else if (shape.is_valid()) {
		read_joints();
		if (probes_dirty) {
			place_probes(); // (the joints moved the parts)
		}
	}
	com = t.origin + rotation.xform(com_local * scale);
	place_spheres();
	stepped = true;
}

void DensityBody3D::place_spheres() {
	const int count = (int)local_offsets.size();
	world_centers.resize(count);
	world_radii.resize(count);
	for (int i = 0; i < count; i++) {
		world_centers[i] = com + rotation.xform(local_offsets[i]);
		world_radii[i] = local_radii[i];
	}
}

void DensityBody3D::integrate(double p_h, const Vector3 &p_gravity) {
	linear_velocity += p_gravity * gravity_scale * p_h;
	if (linear_damp > 0.0) {
		linear_velocity *= std::max(0.0, 1.0 - linear_damp * p_h);
	}
	if (angular_damp > 0.0) {
		angular_velocity *= std::max(0.0, 1.0 - angular_damp * p_h);
	}
	com += linear_velocity * p_h;
	const double w = angular_velocity.length();
	if (w > 1e-9) {
		rotation = Basis(angular_velocity / w, w * p_h) * rotation;
		rotation.orthonormalize();
	}
	place_spheres();
}

Vector3 DensityBody3D::point_velocity(const Vector3 &p_point) const {
	return linear_velocity + angular_velocity.cross(p_point - com);
}

void DensityBody3D::push(const Vector3 &p_impulse, const Vector3 &p_point) {
	linear_velocity += p_impulse / mass;
	angular_velocity += inverse_inertia_world().xform((p_point - com).cross(p_impulse));
}

double DensityBody3D::response(const Vector3 &p_point, const Vector3 &p_dir) const {
	const Vector3 r = p_point - com;
	return 1.0 / mass + p_dir.dot(inverse_inertia_world().xform(r.cross(p_dir)).cross(r));
}

void DensityBody3D::add_contact(const Vector3 &p_position, const Vector3 &p_normal, uint64_t p_body, int p_sphere) {
	// One per sphere and thing touched (the latest), however many substeps.
	for (Contact &c : contacts) {
		if (c.body == p_body && c.sphere == p_sphere) {
			c.position = p_position;
			c.normal = p_normal;
			return;
		}
	}
	if ((int)contacts.size() < MAX_CONTACTS) {
		contacts.push_back({ p_position, p_normal, p_body, p_sphere });
	}
}

// A contact at p_point between a and b (null: the terrain), p_normal
// pointing from b towards a, p_depth deep: pushes them apart, then an
// impulse stops them approaching (bouncing back by their bounce, if fast
// enough) and friction resists sliding.
void DensityBody3D::separate(DensityBody3D *a, DensityBody3D *b, const Vector3 &p_normal, double p_depth) {
	const bool a_on = a->moving(), b_on = b != nullptr && b->moving();
	const double inv_a = a_on ? 1.0 / a->mass : 0.0, inv_b = b_on ? 1.0 / b->mass : 0.0;
	const double fix = std::max(p_depth - SLOP, 0.0);
	if (fix <= 0.0 || inv_a + inv_b <= 0.0) {
		return;
	}
	// Out of each other, the lighter one moving more.
	const double share = fix / (inv_a + inv_b);
	if (a_on) {
		a->com += p_normal * (share * inv_a);
		a->place_spheres();
	}
	if (b_on) {
		b->com -= p_normal * (share * inv_b);
		b->place_spheres();
	}
}

void DensityBody3D::resolve(DensityBody3D *a, DensityBody3D *b, const Vector3 &p_point, const Vector3 &p_normal, double p_depth,
		double p_rest_speed, int p_sphere_a, int p_sphere_b, bool p_separate) {
	// The player's own push is already done (DensityCharacter3D::push_bodies()):
	// here it only stops what it's in the way of, not shoving it at full
	// walking speed whatever it weighs (its mass counts as infinite here).
	const bool character = is_character(b);
	auto b_velocity = [&]() {
		Vector3 v = b != nullptr ? b->point_velocity(p_point) : Vector3();
		if (character) {
			const double towards = v.dot(p_normal);
			if (towards > 0.0) {
				v -= p_normal * towards;
			}
		}
		return v;
	};
	const double approach = (a->point_velocity(p_point) - b_velocity()).dot(p_normal);
	// Something moving (or frozen, so pushing) wakes a sleeper it hits.
	const bool hard = p_depth > 2.0 * SLOP || approach < -WAKE_SPEED;
	if (b != nullptr && hard) {
		if (a->dynamic() && a->sleeping && (b->moving() || b->freeze)) {
			a->wake();
		}
		if (b->dynamic() && b->sleeping && (a->moving() || a->freeze)) {
			b->wake();
		}
	}
	const bool a_on = a->moving(), b_on = b != nullptr && b->moving();
	const double inv_a = a_on ? 1.0 / a->mass : 0.0, inv_b = b_on ? 1.0 / b->mass : 0.0;
	a->add_contact(p_point, p_normal, b != nullptr ? b->get_instance_id() : 0, p_sphere_a);
	if (b != nullptr) {
		b->add_contact(p_point, -p_normal, a->get_instance_id(), p_sphere_b);
	}
	if (inv_a + inv_b <= 0.0) {
		return;
	}
	if (p_separate) {
		separate(a, b, p_normal, p_depth);
	}
	auto relative = [&]() {
		return a->point_velocity(p_point) - b_velocity();
	};
	Vector3 v = relative();
	const double vn = v.dot(p_normal);
	if (vn >= 0.0) {
		return; // already separating
	}
	const double bounce = b != nullptr ? std::max(a->bounce, b->bounce) : a->bounce;
	const double e = -vn > p_rest_speed ? bounce : 0.0;
	const double k = (a_on ? a->response(p_point, p_normal) : 0.0) + (b_on ? b->response(p_point, p_normal) : 0.0);
	const double jn = -(1.0 + e) * vn / k;
	if (a_on) {
		a->push(p_normal * jn, p_point);
	}
	if (b_on) {
		b->push(-p_normal * jn, p_point);
	}
	// Friction: up to friction * the push, against the sliding. Spheres
	// rubbing along the ground this way start rolling.
	v = relative();
	const Vector3 slide = v - p_normal * v.dot(p_normal);
	const double speed = slide.length();
	if (speed < 1e-6) {
		return;
	}
	const Vector3 t = slide / speed;
	const double kt = (a_on ? a->response(p_point, t) : 0.0) + (b_on ? b->response(p_point, t) : 0.0);
	const double mu = b != nullptr ? std::sqrt(a->friction * b->friction) : a->friction;
	const double jt = std::min(speed / kt, mu * jn);
	if (a_on) {
		a->push(-t * jt, p_point);
	}
	if (b_on) {
		b->push(t * jt, p_point);
	}
}

void DensityBody3D::collide_terrain(SculptTerrain *p_terrain, double p_rest_speed) {
	// A grid has many small probes: each one's impulse, but one push out of
	// the ground (along the deepest), or neighbouring probes would each push
	// it the whole way and it would never rest.
	const bool grid = solid_model();
	double deepest = 0.0;
	Vector3 deepest_normal;
	for (const SphereGroup &g : groups) {
		if (groups.size() > 1) {
			// Clear of the ground (the density is at least the distance to it,
			// up to its clamp): nothing in this group touches.
			const Vector3 c = com + rotation.xform(g.center);
			if (-p_terrain->get_density(c) > g.radius * 1.15 + 0.5) {
				continue;
			}
		}
		for (int i = g.begin; i < g.end; i++) {
			const Vector3 c = world_centers[i];
			const double r = world_radii[i];
			// The signed distance to the surface, positive inside: a sphere
			// is r + that deep in the ground. (Not the density itself: that's
			// only a bound on it; see get_surface_density().)
			const double depth = r + p_terrain->get_surface_density(c, r + 1.0);
			if (depth <= 0.0) {
				continue;
			}
			const Vector3 n = p_terrain->get_normal(c);
			resolve(this, nullptr, c - n * r, n, depth, p_rest_speed, i, -1, !grid);
			if (depth > deepest) {
				deepest = depth;
				deepest_normal = n;
			}
		}
	}
	if (grid && deepest > 0.0) {
		separate(this, nullptr, deepest_normal, deepest);
	}
}

void DensityBody3D::end_step(double p_delta) {
	if (!moving()) {
		return;
	}
	if (!contacts.empty() && rolling_resistance > 0.0) {
		angular_velocity *= std::max(0.0, 1.0 - rolling_resistance * p_delta);
	}
	const Transform3D t(rotation * Basis::from_scale(Vector3(scale, scale, scale)), com - rotation.xform(com_local * scale));
	set_global_transform(t);
	written = get_global_transform();
	has_written = true;
	// (Whether it sleeps is its island's: sleep_islands().)
	if (can_sleep && !contacts.empty() && linear_velocity.length() < SLEEP_LINEAR && angular_velocity.length() < SLEEP_ANGULAR) {
		still_time += p_delta;
	} else {
		still_time = 0.0;
	}
}

void DensityBody3D::sleep_islands(const std::vector<DensityBody3D *> &p_bodies) {
	// Islands: bodies that may sleep, joined by their contacts with each other
	// (awake or asleep). The player and frozen bodies don't join: standing on
	// a pile doesn't keep it awake.
	const int n = (int)p_bodies.size();
	auto joins = [](const DensityBody3D *b) { return b->dynamic() && b->can_sleep; };
	std::unordered_map<uint64_t, int> at;
	for (int i = 0; i < n; i++) {
		at[p_bodies[i]->get_instance_id()] = i;
	}
	std::vector<int> parent(n);
	for (int i = 0; i < n; i++) {
		parent[i] = i;
	}
	auto find = [&](int i) {
		while (parent[i] != i) {
			parent[i] = parent[parent[i]];
			i = parent[i];
		}
		return i;
	};
	for (int i = 0; i < n; i++) {
		if (!joins(p_bodies[i])) {
			continue;
		}
		for (const Contact &c : p_bodies[i]->contacts) {
			auto other = c.body != 0 ? at.find(c.body) : at.end();
			if (other != at.end() && joins(p_bodies[other->second])) {
				parent[find(i)] = find(other->second);
			}
		}
	}
	// One that sleeps when every awake one in it has been still long enough
	// (and some are awake: else it's asleep already).
	std::vector<char> still(n, 1), awake(n, 0);
	for (int i = 0; i < n; i++) {
		const DensityBody3D *b = p_bodies[i];
		if (joins(b) && b->moving()) {
			const int root = find(i);
			awake[root] = 1;
			if (b->still_time < SLEEP_TIME) {
				still[root] = 0;
			}
		}
	}
	std::unordered_map<int, uint64_t> ids; // root -> its new island id
	std::unordered_map<uint64_t, uint64_t> into; // an old island (sleepers it touched) -> the new one
	for (int i = 0; i < n; i++) {
		DensityBody3D *b = p_bodies[i];
		const int root = find(i);
		if (!joins(b) || !awake[root] || !still[root]) {
			continue;
		}
		auto id = ids.find(root);
		if (id == ids.end()) {
			id = ids.emplace(root, next_island++).first;
		}
		if (b->island != 0) {
			into.emplace(b->island, id->second);
		}
		b->island = id->second;
		if (b->moving()) {
			b->set_sleeping(true);
		}
	}
	if (!into.empty()) {
		// The rest of those old islands join too, so waking any of it wakes all.
		for (DensityBody3D *b : all()) {
			auto to = b->island != 0 ? into.find(b->island) : into.end();
			if (to != into.end()) {
				b->island = to->second;
			}
		}
	}
}

void DensityBody3D::step_all(SculptTerrain *p_terrain, double p_delta, const Vector3 &p_gravity) {
	if (p_delta <= 0.0) {
		return;
	}
	// Simulation detail: bodies near the camera are stepped every physics
	// frame, farther ones every 2nd, 4th or 8th (each on its own turn, so
	// they don't all land on the same frame) by the time since their last
	// step. A world's creatures, mostly far off, cost as much as the near
	// ones did: ~0.15 ms each a step (an Intel i5-4570), 52 of them about
	// half of every frame. Bodies stepped on different strides don't touch
	// each other that frame, but they're hundreds of voxels apart.
	static uint64_t step_number = 0;
	step_number++;
	Vector3 view;
	const bool has_view = p_terrain != nullptr && p_terrain->get_view_point(view);
	std::map<int, std::vector<DensityBody3D *>> due; // by frames since last stepped
	for (DensityBody3D *b : all()) {
		if (!b->is_inside_tree() || (b->spheres.is_empty() && !b->shape.is_valid())) {
			continue;
		}
		int stride = 1;
		if (has_view && !b->freeze) {
			const double d = b->get_global_position().distance_to(view) - b->bound;
			stride = d < LOD_NEAR ? 1 : d < 2.5 * LOD_NEAR ? 2 : d < 6.0 * LOD_NEAR ? 4 : 8;
		}
		b->lod_frames++;
		const uint64_t turn = ((uint64_t)b->get_instance_id() * 2654435761ull) >> 16;
		if ((step_number + turn) % stride == 0 || b->lod_frames >= stride) {
			due[b->lod_frames].push_back(b);
		}
	}
	for (auto &[frames, bodies] : due) {
		for (DensityBody3D *b : bodies) {
			if (frames > 1) {
				// (Forces last a frame: what was applied over the frames
				// skipped, averaged over them.)
				b->force /= (real_t)frames;
				b->torque /= (real_t)frames;
			}
			b->lod_frames = 0;
		}
		step_group(p_terrain, bodies, p_delta * frames, p_gravity);
	}
}

void DensityBody3D::step_group(SculptTerrain *p_terrain, std::vector<DensityBody3D *> &bodies, double p_delta, const Vector3 &p_gravity) {
	if (bodies.empty()) {
		return;
	}
	for (DensityBody3D *b : bodies) {
		// A sleeper keeps the contacts it fell asleep with: it is still
		// lying on that ground (scripts asking "am I on the ground?" see it).
		if (!b->sleeping) {
			b->contacts.clear();
		}
		b->begin_step();
	}
	// Forces act over the whole step. Each body is split into substeps by
	// its own speed (so one fast body doesn't make a resting pile do all its
	// collision work many times over): the step has as many as the fastest
	// needs, and a slower body moves every sub_stride of them.
	std::vector<int> needs(bodies.size(), 0);
	int substeps = 1;
	for (size_t i = 0; i < bodies.size(); i++) {
		DensityBody3D *b = bodies[i];
		if (b->moving()) {
			b->linear_velocity += b->force / b->mass * p_delta;
			b->angular_velocity += b->inverse_inertia_world().xform(b->torque) * p_delta;
			const double reach = (b->linear_velocity.length() + b->angular_velocity.length() * b->bound) * p_delta;
			needs[i] = std::clamp((int)std::ceil(reach / b->smallest / SUBSTEP_TRAVEL), 1, MAX_SUBSTEPS);
			substeps = std::max(substeps, needs[i]);
		}
		b->force = Vector3();
		b->torque = Vector3();
	}
	for (size_t i = 0; i < bodies.size(); i++) {
		bodies[i]->sub_stride = needs[i] > 0 ? std::max(1, substeps / needs[i]) : 0;
		bodies[i]->sub_last = 0;
	}
	const double h = p_delta / substeps;
	auto rest_speed_for = [&](int p_stride) {
		return std::max(REST_SPEED_MIN, 3.0 * p_gravity.length() * h * std::max(p_stride, 1));
	};

	// Pairs that could touch this step: one of them moving (or a frozen
	// body that could push a sleeping one), close enough to meet.
	std::vector<std::pair<DensityBody3D *, DensityBody3D *>> pairs;
	std::vector<std::pair<int, int>> pair_index; // the same, as indices into bodies
	for (size_t i = 0; i < bodies.size(); i++) {
		DensityBody3D *a = bodies[i];
		if (!a->collide_with_bodies) {
			continue;
		}
		for (size_t j = i + 1; j < bodies.size(); j++) {
			DensityBody3D *b = bodies[j];
			if (!b->collide_with_bodies || (a->freeze && b->freeze)) {
				continue;
			}
			if (!a->moving() && !b->moving() && !a->freeze && !b->freeze) {
				continue; // both asleep
			}
			const double reach = a->bound + b->bound + (a->linear_velocity.length() + b->linear_velocity.length()) * p_delta + 1.0;
			if (a->com.distance_squared_to(b->com) <= reach * reach) {
				// The dynamic one first: resolve() treats a as the one hit.
				pairs.push_back(a->freeze ? std::make_pair(b, a) : std::make_pair(a, b));
				pair_index.push_back(a->freeze ? std::make_pair((int)j, (int)i) : std::make_pair((int)i, (int)j));
			}
		}
	}

	std::vector<char> due(bodies.size()); // moved this substep (or the last one, for still ones)

	for (int s = 0; s < substeps; s++) {
		const bool last = s == substeps - 1;
		for (size_t i = 0; i < bodies.size(); i++) {
			DensityBody3D *b = bodies[i];
			due[i] = 0;
			if (b->moving() && b->sub_stride > 0) {
				if (s + 1 - b->sub_last >= b->sub_stride || last) {
					b->integrate(h * (s + 1 - b->sub_last), p_gravity);
					b->sub_last = s + 1;
					due[i] = 1;
				}
			} else if (last) {
				due[i] = 1; // still or frozen: in place all step, checked once
			}
		}
		for (size_t k = 0; k < pairs.size(); k++) {
			DensityBody3D *a = pairs[k].first, *b = pairs[k].second;
			const int ia = pair_index[k].first, ib = pair_index[k].second;
			if (!due[ia] && !due[ib]) {
				continue;
			}
			if (!a->moving() && !b->moving() && !a->freeze && !b->freeze) {
				continue;
			}
			const bool a_was = a->moving(), b_was = b->moving();
			const int fine = std::min(a->sub_stride > 0 ? a->sub_stride : substeps, b->sub_stride > 0 ? b->sub_stride : substeps);
			const double rest_speed = rest_speed_for(fine);
			bool touched = false;
			// Each of a's probes against b's density; for two grids, both
			// ways round (a grid's probes are only its skin points).
			auto probe = [&](DensityBody3D *p_from, DensityBody3D *p_into) {
				const bool grid = p_from->solid_model();
				// p_into's grid box (its own space), grown by a voxel: beyond it
				// there's only air, so a probe clear of it by more than its radius
				// needs no density lookup.
				const bool boxed = p_into->solid_model() && p_into->has_model_box;
				const Vector3 box_lo = p_into->model_lo, box_hi = p_into->model_hi;
				double deepest = 0.0;
				Vector3 deepest_normal;
				for (const SphereGroup &g : p_from->groups) {
					const double group_reach = p_into->bound + g.radius;
					if ((p_from->com + p_from->rotation.xform(g.center)).distance_squared_to(p_into->com) > group_reach * group_reach) {
						continue;
					}
					for (int i = g.begin; i < g.end; i++) {
						const Vector3 c = p_from->world_centers[i];
						const double r = p_from->world_radii[i];
						if (c.distance_squared_to(p_into->com) > (p_into->bound + r) * (p_into->bound + r)) {
							continue;
						}
						if (boxed) {
							const Vector3 local = p_into->to_local(c);
							if (local.distance_to(local.clamp(box_lo, box_hi)) * p_into->scale > r) {
								continue;
							}
						}
						const double depth = r + p_into->density_at(c);
						if (depth <= 0.0) {
							continue;
						}
						const Vector3 n = p_into->normal_at(c);
						resolve(p_from, p_into, c - n * r, n, depth, rest_speed, i, -1, !grid);
						touched = true;
						if (depth > deepest) {
							deepest = depth;
							deepest_normal = n;
						}
					}
				}
				if (grid && deepest > 0.0) {
					separate(p_from, p_into, deepest_normal, deepest);
				}
			};
			probe(a, b);
			if (a->solid_model() && b->solid_model()) {
				probe(b, a);
			}
			if (touched) {
				// Bodies in contact move together from here (one hit by a fast
				// one could be going fast now), from where they are now.
				for (DensityBody3D *p : { a, b }) {
					if (!p->moving()) {
						continue;
					}
					const bool woken = !(p == a ? a_was : b_was) || p->sub_stride == 0;
					if (woken) {
						p->sub_last = s + 1;
						p->sub_stride = fine;
					} else if (fine < p->sub_stride) {
						p->sub_stride = fine;
					}
				}
			}
		}
		// The ground last: it can't move, so nothing may end a step pushed into it.
		for (size_t i = 0; i < bodies.size(); i++) {
			DensityBody3D *b = bodies[i];
			if (due[i] && b->moving()) {
				b->collide_terrain(p_terrain, rest_speed_for(b->sub_stride));
			}
		}
	}
	for (DensityBody3D *b : bodies) {
		b->end_step(p_delta);
	}
	sleep_islands(bodies);
}

void DensityBody3D::wake_near(const Vector3 &p_min, const Vector3 &p_max, int p_world_size) {
	const double size = p_world_size;
	const Vector3 centre = (p_min + p_max) * 0.5, half = (p_max - p_min) * 0.5;
	for (DensityBody3D *b : all()) {
		if (!b->sleeping || !b->is_inside_tree()) {
			continue;
		}
		Vector3 d = b->get_global_center_of_mass() - centre;
		for (int a : { 0, 2 }) {
			d[a] = std::fmod(d[a] + size * 0.5, size);
			if (d[a] < 0.0) {
				d[a] += size;
			}
			d[a] -= size * 0.5;
		}
		const double margin = b->bound + 2.0;
		if (std::abs(d.x) <= half.x + margin && std::abs(d.y) <= half.y + margin && std::abs(d.z) <= half.z + margin) {
			b->wake();
		}
	}
}

void DensityBody3D::shift_all(const Vector3 &p_offset) {
	for (DensityBody3D *b : all()) {
		if (!b->is_inside_tree()) {
			continue;
		}
		b->set_global_position(b->get_global_position() + p_offset);
		b->com += p_offset;
		for (Vector3 &c : b->world_centers) {
			c += p_offset;
		}
		if (b->has_written) {
			b->written = b->get_global_transform(); // not a teleport
		}
	}
}

Vector3 DensityBody3D::get_global_center_of_mass() const {
	const Transform3D t = get_global_transform();
	return t.xform(com_local);
}

void DensityBody3D::apply_central_impulse(const Vector3 &p_impulse) {
	linear_velocity += p_impulse / mass;
	wake();
}

void DensityBody3D::apply_impulse(const Vector3 &p_impulse, const Vector3 &p_position) {
	// Between steps the transform is the truth (a script may have moved it).
	const Transform3D t = get_global_transform();
	rotation = t.basis.orthonormalized();
	if (inertia_dirty || shape_changed()) {
		update_inertia();
	}
	const Vector3 offset = p_position - t.basis.xform(com_local);
	linear_velocity += p_impulse / mass;
	angular_velocity += inverse_inertia_world().xform(offset.cross(p_impulse));
	wake();
}

void DensityBody3D::apply_torque_impulse(const Vector3 &p_impulse) {
	rotation = get_global_transform().basis.orthonormalized();
	if (inertia_dirty || shape_changed()) {
		update_inertia();
	}
	angular_velocity += inverse_inertia_world().xform(p_impulse);
	wake();
}

void DensityBody3D::apply_central_force(const Vector3 &p_force) {
	force += p_force;
	wake();
}

void DensityBody3D::apply_force(const Vector3 &p_force, const Vector3 &p_position) {
	const Vector3 offset = p_position - get_global_transform().basis.xform(com_local);
	force += p_force;
	torque += offset.cross(p_force);
	wake();
}

void DensityBody3D::apply_torque(const Vector3 &p_torque) {
	torque += p_torque;
	wake();
}

Vector3 DensityBody3D::get_contact_position(int p_index) const {
	ERR_FAIL_INDEX_V(p_index, (int)contacts.size(), Vector3());
	return contacts[p_index].position;
}

Vector3 DensityBody3D::get_contact_normal(int p_index) const {
	ERR_FAIL_INDEX_V(p_index, (int)contacts.size(), Vector3());
	return contacts[p_index].normal;
}

Object *DensityBody3D::get_contact_body(int p_index) const {
	ERR_FAIL_INDEX_V(p_index, (int)contacts.size(), nullptr);
	return contacts[p_index].body != 0 ? ObjectDB::get_instance(contacts[p_index].body) : nullptr;
}

bool DensityBody3D::is_touching_terrain() const {
	for (const Contact &c : contacts) {
		if (c.body == 0) {
			return true;
		}
	}
	return false;
}

Vector3 DensityBody3D::to_local(const Vector3 &p_point) const {
	const Vector3 origin_world = com - rotation.xform(com_local * scale);
	return rotation.xform_inv(p_point - origin_world) / (float)scale;
}

void DensityBody3D::set_shape(const Ref<DensityShape> &p_shape) {
	shape = p_shape;
	own_shape = false; // shared until sculpted
	inertia_dirty = true;
	shape_version = -1;
	sync_parts();
	wake();
}

void DensityBody3D::set_auto_material_properties(bool p_value) {
	auto_material_properties = p_value;
	inertia_dirty = true;
}

Array DensityBody3D::split_disconnected() {
	if (shape.is_null() || shape->has_parts()) {
		return Array(); // (a model of parts stays whole)
	}
	own_copy();
	const Array parts = shape->split_parts();
	if (!parts.is_empty()) {
		inertia_dirty = true;
		wake();
	}
	return parts;
}

void DensityBody3D::set_auto_center_of_mass(bool p_value) {
	auto_center_of_mass = p_value;
	inertia_dirty = true;
}

double DensityBody3D::distance_at(const Vector3 &p_point, Vector3 &r_normal) {
	if (!stepped || inertia_dirty || shape_changed()) {
		begin_step(false);
	}
	if (shape.is_valid()) {
		const Vector3 local = to_local(p_point);
		r_normal = rotation.xform(grid_normal(local));
		return grid_density(local) * scale;
	}
	if (hull_mode()) {
		Vector3 n;
		const float d = dop_distance(to_local(p_point), &n);
		r_normal = rotation.xform(n);
		return -d * scale;
	}
	if (capsule_radius > 0.0) {
		Vector3 d;
		const double inside = capsule_inside(p_point, d);
		r_normal = d;
		return inside;
	}
	double best = -1e30;
	r_normal = Vector3(0, 1, 0);
	for (size_t i = 0; i < world_centers.size(); i++) {
		const Vector3 d = p_point - world_centers[i];
		const double dist = d.length();
		const double inside = world_radii[i] - dist;
		if (inside > best) {
			best = inside;
			r_normal = dist > 1e-6 ? d / dist : Vector3(0, 1, 0);
		}
	}
	return best;
}

double DensityBody3D::density_at(const Vector3 &p_point) {
	if (!stepped || inertia_dirty || shape_changed()) {
		begin_step(false);
	}
	if (shape.is_valid()) {
		return grid_density(to_local(p_point)) * scale;
	}
	if (hull_mode()) {
		return -dop_distance(to_local(p_point)) * scale;
	}
	if (capsule_radius > 0.0) {
		Vector3 d;
		return capsule_inside(p_point, d);
	}
	double best = -1e30;
	for (size_t i = 0; i < world_centers.size(); i++) {
		best = std::max(best, (double)world_radii[i] - (p_point - world_centers[i]).length());
	}
	return best;
}

double DensityBody3D::capsule_inside(const Vector3 &p_point, Vector3 &r_normal) const {
	const Vector3 local = to_local(p_point);
	const Vector3 ab = capsule_b - capsule_a;
	const float len2 = ab.length_squared();
	const float t = len2 > 0.0f ? std::clamp((local - capsule_a).dot(ab) / len2, 0.0f, 1.0f) : 0.0f;
	const Vector3 d = local - (capsule_a + ab * t);
	const double dist = d.length();
	r_normal = dist > 1e-6 ? rotation.xform(d / (float)dist) : Vector3(0, 1, 0);
	return (capsule_radius - dist) * scale;
}

Vector3 DensityBody3D::normal_at(const Vector3 &p_point) {
	Vector3 n;
	distance_at(p_point, n);
	return n;
}

double DensityBody3D::get_density_at(const Vector3 &p_point) {
	read_joints(); // (a script may have just turned one)
	return density_at(p_point);
}

int DensityBody3D::get_material_at(const Vector3 &p_point) {
	if (mesh_mode()) {
		// A model: its face nearest the point (painted, or as the file has it).
		int found = -1;
		float nearest = 1e30f;
		for (size_t k = 0; k < meshes.size(); k++) {
			Transform3D to_mesh, from_mesh;
			float s;
			if (!mesh_space((int)k, to_mesh, from_mesh, s)) {
				continue;
			}
			meshes[k]->set_pose(mesh_skin((int)k, false));
			float d = 0.0f;
			const int m = meshes[k]->material_near(to_mesh.xform(p_point), d);
			if (m >= 0 && d * s < nearest) {
				nearest = d * s;
				found = m;
			}
		}
		return found >= 0 ? found : material;
	}
	if (shape.is_null()) {
		return material;
	}
	if (!stepped || inertia_dirty || shape_changed()) {
		begin_step(false);
	}
	read_joints();
	const Vector3 local = to_local(p_point);
	int part = 0;
	grid_density(local, &part);
	return part < (int)part_shapes.size() && part_shapes[part].is_valid() ? part_shapes[part]->get_material_at(posed_inverse[part].xform(local)) : -1;
}

double DensityBody3D::get_bound_radius() {
	if (!stepped || inertia_dirty || shape_changed()) {
		begin_step(false);
	}
	if (shape.is_null()) {
		return bound;
	}
	// The probes (and `bound` from them) are made again at most every 100 ms
	// while it's sculpted, and are a thinned few of its skin: a bump just
	// built out may not be among them. Drawing and aiming at it go by every
	// part's solid as it is now (a sphere round each, cached per edit).
	read_joints();
	float reach = bound;
	for (size_t k = 0; k < part_shapes.size() && k < posed.size(); k++) {
		if (part_shapes[k].is_null()) {
			continue;
		}
		const Vector4 sphere = part_shapes[k]->solid_sphere();
		if (sphere.w >= 0.0f) {
			const Vector3 c = posed[k].xform(Vector3(sphere.x, sphere.y, sphere.z));
			reach = std::max(reach, (float)(((c - com_local).length() + sphere.w * posed_scale[k]) * scale));
		}
	}
	return reach;
}

bool DensityBody3D::apply_brush(const Vector3 &p_center, double p_radius, double p_strength, int p_mode, int p_material) {
	if (mesh_mode()) {
		return mesh_brush(p_center, p_radius, p_strength, p_mode, p_material);
	}
	if (shape.is_null()) {
		return false;
	}
	own_copy();
	read_joints();
	const Transform3D t = get_global_transform();
	const double s = std::max((double)t.basis.get_column(0).length(), 1e-6);
	const Transform3D inv = t.affine_inverse();
	const Vector3 local = inv.xform(p_center);
	if (assign_part >= 0) {
		// Cutting it into parts: what the brush is on joins that part.
		const bool moved = shape->assign_to_part(local, p_radius / s, assign_part, posed);
		if (moved) {
			inertia_dirty = true;
			wake();
		}
		return moved;
	}
	enum { ADD = 0, INFLATE = 5, LAYER = 7, CLAY = 8, CLONE = 9, SCRAPE = 10, FILL = 11, CLAY_ROUND = 12 };
	const bool adding = p_mode == ADD || p_mode == CLONE || ((p_mode == INFLATE || p_mode == LAYER || p_mode == CLAY || p_mode == FILL || p_mode == CLAY_ROUND) && p_strength > 0.0) ||
			(p_mode == SCRAPE && p_strength < 0.0);
	bool any = false;
	for (int k : brush_parts(local, (float)(p_radius / s), adding)) {
		DensityShape *grid = part_shapes[k].ptr();
		// The brush in the part's space (its grid's units: voxel_size).
		const Transform3D to_part = posed_inverse[k] * inv;
		const float ks = (float)s * posed_scale[k];
		DensityShape::BrushLocal &b = grid->brush_local;
		const float vs = (float)grid->get_voxel_size();
		const Vector3 origin = grid->get_origin();
		b.plane_set = flatten_plane_set;
		if (flatten_plane_set) {
			b.plane_point = (to_part.xform(flatten_point) - origin) / vs;
			b.plane_normal = to_part.basis.xform(flatten_normal).normalized();
		}
		b.clone_offset = to_part.basis.xform(brush_options().clone_offset) / vs;
		b.stroke_direction = to_part.basis.xform(brush_options().stroke_direction);
		any |= grid->apply_brush(to_part.xform(p_center), p_radius / ks, p_strength / ks, p_mode, p_material);
	}
	if (any) {
		// (Its mass and probes follow the edit when shape_changed() says:
		// not made again every dab, which was most of the lag brushing it.)
		wake();
	}
	return any;
}

bool DensityBody3D::paint_color(const Vector3 &p_center, double p_radius, const Color &p_color, double p_opacity, double p_hardness, double p_scatter, int p_seed) {
	if (mesh_mode()) {
		return mesh_paint(p_center, p_radius, p_color, p_opacity, p_hardness, p_scatter, p_seed);
	}
	if (shape.is_null()) {
		return false;
	}
	own_copy();
	const Transform3D t = get_global_transform();
	const double s = std::max((double)t.basis.get_column(0).length(), 1e-6);
	const Transform3D inv = t.affine_inverse();
	bool any = false;
	for (int k : brush_parts(inv.xform(p_center), (float)(p_radius / s), false)) {
		const float ks = (float)s * posed_scale[k];
		any |= part_shapes[k]->paint_color((posed_inverse[k] * inv).xform(p_center), p_radius / ks, p_color, p_opacity, p_hardness, p_scatter, p_seed);
	}
	return any;
}

int DensityBody3D::paint_fill(const Vector3 &p_center, double p_threshold, int p_material, const Color &p_color, double p_opacity, double p_scatter, int p_seed) {
	if (mesh_mode()) {
		const SculptTerrain *terrain = SculptTerrain::get_singleton();
		const Color color = p_material >= 0 && terrain != nullptr ? terrain->get_material_color(p_material) : p_color;
		// A block fills as that block (its texture), a colour as a colour.
		const int layer = p_material >= 0 && !is_color_material((MaterialId)p_material) ? render_layer((MaterialId)p_material) : -1;
		return mesh_fill(p_center, p_threshold, color, p_opacity, p_scatter, p_seed, layer);
	}
	if (shape.is_null()) {
		return 0;
	}
	own_copy();
	const Transform3D inv = get_global_transform().affine_inverse();
	const std::vector<int> list = brush_parts(inv.xform(p_center), 0.0f, true); // (the part it's on)
	if (list.empty()) {
		return 0;
	}
	const int k = list[0];
	return part_shapes[k]->paint_fill((posed_inverse[k] * inv).xform(p_center), p_threshold, p_material, p_color, p_opacity, p_scatter, p_seed);
}

void DensityBody3D::begin_grab() {
	if (mesh_mode()) {
		for (size_t k = 0; k < meshes.size(); k++) {
			meshes[k]->set_pose(mesh_skin((int)k, false));
			meshes[k]->begin_grab();
		}
		return;
	}
	if (shape.is_null()) {
		return;
	}
	own_copy();
	read_joints();
	for (const Ref<DensityShape> &grid : part_shapes) {
		if (grid.is_valid()) {
			grid->begin_grab();
		}
	}
}

bool DensityBody3D::warp(const Vector3 &p_center, const Vector3 &p_delta, double p_radius, bool p_grab) {
	PackedVector3Array centers, deltas;
	centers.push_back(p_center);
	deltas.push_back(p_delta);
	return warp_copies(centers, deltas, p_radius, p_grab);
}

bool DensityBody3D::warp_copies(const PackedVector3Array &p_centers, const PackedVector3Array &p_deltas, double p_radius, bool p_grab) {
	if (mesh_mode()) {
		return mesh_warp(p_centers, p_deltas, p_radius, p_grab);
	}
	if (shape.is_null() || p_centers.is_empty()) {
		return false;
	}
	own_copy();
	const Transform3D t = get_global_transform();
	const Transform3D inv = t.affine_inverse();
	const double s = std::max((double)t.basis.get_column(0).length(), 1e-6);
	float reach = (float)(p_radius / s);
	for (int64_t i = 0; i < p_deltas.size(); i++) {
		reach = std::max(reach, (float)(p_radius / s) + (float)(p_deltas[i].length() / s));
	}
	bool any = false;
	for (int k : brush_parts(inv.xform(p_centers[0]), reach, false)) {
		const Transform3D to_part = posed_inverse[k] * inv;
		std::vector<Vector3> centers, deltas;
		for (int64_t i = 0; i < std::min(p_centers.size(), p_deltas.size()); i++) {
			centers.push_back(to_part.xform(p_centers[i]));
			deltas.push_back(to_part.basis.xform(p_deltas[i]));
		}
		any |= part_shapes[k]->warp(centers, deltas, p_radius / (s * posed_scale[k]), p_grab);
	}
	return any; // (mass and probes: as for apply_brush())
}

bool DensityBody3D::twist(const PackedVector3Array &p_centers, const Array &p_bases, double p_radius) {
	if (mesh_mode()) {
		return mesh_twist(p_centers, p_bases, p_radius);
	}
	if (shape.is_null() || p_centers.is_empty()) {
		return false;
	}
	own_copy();
	const Transform3D t = get_global_transform();
	const Transform3D inv = t.affine_inverse();
	const double s = std::max((double)t.basis.get_column(0).length(), 1e-6);
	bool any = false;
	for (int k : brush_parts(inv.xform(p_centers[0]), (float)(p_radius / s) * 1.5f, false)) {
		const Transform3D to_part = posed_inverse[k] * inv;
		const Transform3D from_part = t * posed[k];
		std::vector<Vector3> centers;
		std::vector<Basis> bases;
		for (int64_t i = 0; i < std::min<int64_t>(p_centers.size(), p_bases.size()); i++) {
			centers.push_back(to_part.xform(p_centers[i]));
			const Basis b = p_bases[i];
			bases.push_back(to_part.basis * b * from_part.basis); // (the same turn and scale, about the part's axes)
		}
		any |= part_shapes[k]->twist(centers, bases, p_radius / (s * posed_scale[k]));
	}
	return any; // (mass and probes: as for apply_brush())
}

void DensityBody3D::end_grab() {
	for (const Ref<SculptMesh> &m : meshes) {
		m->end_grab();
	}
	for (const Ref<DensityShape> &grid : part_shapes) {
		if (grid.is_valid()) {
			grid->end_grab();
		}
	}
	inertia_dirty = true;
	wake();
}

Variant DensityBody3D::raycast(const Vector3 &p_from, const Vector3 &p_direction, double p_max_distance) {
	if (mesh_mode()) {
		return mesh_raycast(p_from, p_direction, p_max_distance);
	}
	if (p_direction.length_squared() < 1e-12f || (spheres.is_empty() && shape.is_null())) {
		return Variant();
	}
	if (shape.is_valid()) {
		read_joints(); // (a script may have just turned one)
		if (probes_dirty) {
			begin_step(false); // (its reach, for the bounds below)
		}
	}
	const Vector3 dir = p_direction.normalized();
	const double radius = get_bound_radius() + 0.5;
	const Vector3 centre = com;
	// Only between where the ray enters and leaves the bounding sphere.
	const Vector3 oc = p_from - centre;
	const double b = oc.dot(dir), c = oc.length_squared() - radius * radius, h = b * b - c;
	if (h < 0.0) {
		return Variant();
	}
	const double t_out = std::min(-b + std::sqrt(h), p_max_distance);
	double t = std::max(-b - std::sqrt(h), 0.0), prev = t;
	for (int i = 0; i < 160 && t <= t_out; i++) {
		const double d = density_at(p_from + dir * (float)t);
		if (d > 0.0) {
			double lo = prev, hi = t; // outside at lo, inside at hi
			for (int j = 0; j < 10; j++) {
				const double m = (lo + hi) * 0.5;
				(density_at(p_from + dir * (float)m) > 0.0 ? hi : lo) = m;
			}
			return p_from + dir * (float)hi;
		}
		prev = t;
		t += std::max(-d * 0.8, 0.05);
	}
	return Variant();
}

Dictionary DensityBody3D::raycast_bodies(const Vector3 &p_from, const Vector3 &p_direction, double p_max_distance) {
	Dictionary best;
	double best_distance = p_max_distance;
	for (DensityBody3D *b : all()) {
		if (!b->is_inside_tree() || !b->pickable || Object::cast_to<DensityCharacter3D>(b) != nullptr) {
			continue;
		}
		const Variant hit = b->raycast(p_from, p_direction, best_distance);
		if (hit.get_type() == Variant::VECTOR3) {
			const Vector3 p = hit;
			best_distance = p.distance_to(p_from);
			best["body"] = b;
			best["position"] = p;
			best["distance"] = best_distance;
		}
	}
	return best;
}

// --- Mesh models -------------------------------------------------------------------------

void DensityBody3D::set_mesh_instances(const Array &p_nodes) {
	mesh_node_ids.clear();
	meshes.clear();
	for (int64_t i = 0; i < p_nodes.size(); i++) {
		MeshInstance3D *node = Object::cast_to<MeshInstance3D>(p_nodes[i]);
		if (node == nullptr || node->get_mesh().is_null()) {
			continue;
		}
		Ref<SculptMesh> mesh;
		mesh.instantiate();
		if (!mesh->set_mesh(node->get_mesh())) {
			continue;
		}
		mesh_node_ids.push_back(node->get_instance_id());
		meshes.push_back(mesh);
	}
	dop_version = -1;
	inertia_dirty = true;
	world_centers.clear();
	wake();
}

Array DensityBody3D::get_mesh_instances() const {
	Array out;
	for (size_t k = 0; k < mesh_node_ids.size(); k++) {
		out.push_back(mesh_node((int)k));
	}
	return out;
}

Array DensityBody3D::get_mesh_models() const {
	Array out;
	for (const Ref<SculptMesh> &m : meshes) {
		out.push_back(m);
	}
	return out;
}

Array DensityBody3D::get_mesh_edits() const {
	Array out;
	for (const Ref<SculptMesh> &m : meshes) {
		out.push_back(m->is_edited() ? Variant(m->get_edits()) : Variant());
	}
	return out;
}

void DensityBody3D::set_mesh_edits(const Array &p_edits) {
	bool any = false;
	for (size_t k = 0; k < meshes.size() && (int64_t)k < p_edits.size(); k++) {
		if (p_edits[k].get_type() == Variant::DICTIONARY) {
			any |= meshes[k]->set_edits(p_edits[k]);
		}
	}
	if (any) {
		mesh_edited();
		refresh_mesh_hull();
	}
}

int64_t DensityBody3D::get_mesh_version() const {
	int64_t total = 0;
	for (const Ref<SculptMesh> &m : meshes) {
		total += m->get_version();
	}
	return total;
}

Array DensityBody3D::snapshot_meshes() const {
	Array out;
	for (const Ref<SculptMesh> &m : meshes) {
		out.push_back(m->duplicate_mesh());
	}
	return out;
}

void DensityBody3D::restore_meshes(const Array &p_copies) {
	for (size_t k = 0; k < meshes.size() && (int64_t)k < p_copies.size(); k++) {
		meshes[k]->copy_state_from(p_copies[k]);
	}
	mesh_edited();
	refresh_mesh_hull();
}

void DensityBody3D::set_mesh_hull(bool p_value) {
	mesh_hull = p_value;
	inertia_dirty = true;
	world_centers.clear();
	wake();
}

Vector4 DensityBody3D::get_shadow_sphere() {
	if (!stepped || inertia_dirty || shape_changed()) {
		begin_step(false);
	}
	float radius;
	Vector3 centre = com;
	if (hull_mode() && has_model_box) {
		const Vector3 half = (model_hi - model_lo) * 0.5f;
		radius = 0.8f * (half.x + half.y + half.z) / 3.0f * (float)scale;
		centre = com + rotation.xform((dop_center - com_local) * scale);
	} else {
		radius = spheres.is_empty() ? bound : spheres[0].w * (float)scale;
	}
	return Vector4(centre.x, centre.y, centre.z, radius);
}

void DensityBody3D::glow_patches(std::vector<GlowPatch> &r_patches) {
	auto add = [&](const GlowPatch &g, const Transform3D &t) {
		if (g.weight <= 0.0f) {
			return;
		}
		const Basis &b = t.basis;
		const float s = (b.get_column(0).length() + b.get_column(1).length() + b.get_column(2).length()) / 3.0f;
		r_patches.push_back({ t.xform(g.position), g.color, g.weight * s * s * s * glow_boost });
	};
	if (shape.is_valid()) {
		const Ref<DensityShape> whole = shape->merged();
		if (whole.is_valid()) {
			add(whole->glow_patch(), get_global_transform());
		}
	}
}

void DensityBody3D::refresh_mesh_hull() {
	if (mesh_mode()) {
		dop_version = -1;
		inertia_dirty = true;
		wake();
	}
}

MeshInstance3D *DensityBody3D::mesh_node(int p_index) const {
	if (p_index < 0 || p_index >= (int)mesh_node_ids.size()) {
		return nullptr;
	}
	return Object::cast_to<MeshInstance3D>(ObjectDB::get_instance(mesh_node_ids[p_index]));
}

Skeleton3D *DensityBody3D::model_skeleton() const {
	for (size_t k = 0; k < mesh_node_ids.size(); k++) {
		MeshInstance3D *node = mesh_node((int)k);
		if (node == nullptr || node->get_skeleton_path().is_empty()) {
			continue;
		}
		Skeleton3D *skeleton = Object::cast_to<Skeleton3D>(node->get_node_or_null(node->get_skeleton_path()));
		if (skeleton != nullptr) {
			return skeleton;
		}
	}
	return nullptr;
}

std::vector<Transform3D> DensityBody3D::mesh_skin(int p_index, bool p_rest) const {
	std::vector<Transform3D> out;
	MeshInstance3D *node = mesh_node(p_index);
	if (node == nullptr || p_index >= (int)meshes.size() || !meshes[p_index]->is_skinned() || node->get_skeleton_path().is_empty()) {
		return out;
	}
	Skeleton3D *skeleton = Object::cast_to<Skeleton3D>(node->get_node_or_null(node->get_skeleton_path()));
	if (skeleton == nullptr) {
		return out;
	}
	auto pose = [&](int p_bone) {
		return p_rest ? skeleton->get_bone_global_rest(p_bone) : skeleton->get_bone_global_pose(p_bone);
	};
	const Ref<Skin> skin = node->get_skin();
	if (skin.is_valid()) {
		for (int i = 0; i < skin->get_bind_count(); i++) {
			int bone = skin->get_bind_bone(i);
			if (bone < 0) {
				bone = skeleton->find_bone(String(skin->get_bind_name(i)));
			}
			out.push_back(bone >= 0 && bone < skeleton->get_bone_count() ? pose(bone) * skin->get_bind_pose(i) : Transform3D());
		}
	} else {
		// No skin of its own: the skeleton's bones, bound where they rest.
		for (int bone = 0; bone < skeleton->get_bone_count(); bone++) {
			out.push_back(pose(bone) * skeleton->get_bone_global_rest(bone).affine_inverse());
		}
	}
	return out;
}

bool DensityBody3D::mesh_space(int p_index, Transform3D &r_to_mesh, Transform3D &r_from_mesh, float &r_scale) const {
	MeshInstance3D *node = mesh_node(p_index);
	if (node == nullptr || !node->is_inside_tree()) {
		return false;
	}
	r_from_mesh = node->get_global_transform();
	r_to_mesh = r_from_mesh.affine_inverse();
	r_scale = std::max(r_from_mesh.basis.get_column(0).length(), 1e-6f);
	return true;
}

void DensityBody3D::build_dop() {
	const std::vector<Vector3> &normals = dop_normals();
	dop_offsets.assign(normals.size(), -1e30f);
	dop_version = get_mesh_version();
	const Transform3D to_node = is_inside_tree() ? get_global_transform().affine_inverse() : Transform3D();
	bool any = false;
	for (size_t k = 0; k < meshes.size(); k++) {
		MeshInstance3D *node = mesh_node((int)k);
		if (node == nullptr) {
			continue;
		}
		// The mesh at rest (its skeleton's rest pose), in the body's space.
		const Transform3D mesh_to_node = node->is_inside_tree() ? to_node * node->get_global_transform() : node->get_transform();
		const std::vector<Transform3D> skin = mesh_skin((int)k, true);
		std::vector<Vector3> points;
		meshes[k]->rest_posed(skin, points);
		for (const Vector3 &q : points) {
			const Vector3 p = mesh_to_node.xform(q);
			for (size_t i = 0; i < normals.size(); i++) {
				dop_offsets[i] = std::max(dop_offsets[i], normals[i].dot(p));
			}
			any = true;
		}
	}
	if (!any) {
		dop_offsets.assign(normals.size(), 0.5f);
	}
	dop_center = Vector3(0.5f * (dop_offsets[0] - dop_offsets[1]), 0.5f * (dop_offsets[2] - dop_offsets[3]), 0.5f * (dop_offsets[4] - dop_offsets[5]));
}

float DensityBody3D::dop_distance(const Vector3 &p_local, Vector3 *r_normal) const {
	const std::vector<Vector3> &normals = dop_normals();
	float best = -1e30f;
	int which = 2;
	for (size_t i = 0; i < normals.size() && i < dop_offsets.size(); i++) {
		const float d = normals[i].dot(p_local) - dop_offsets[i];
		if (d > best) {
			best = d;
			which = (int)i;
		}
	}
	if (r_normal != nullptr) {
		*r_normal = normals[which];
	}
	return best;
}

void DensityBody3D::mesh_edited() {
	if (!mesh_commit_due) {
		mesh_commit_due = true;
		set_process_internal(true);
	}
	wake();
}

bool DensityBody3D::mesh_brush(const Vector3 &p_center, double p_radius, double p_strength, int p_mode, int p_material) {
	enum { ADD = 0, PAINT = 4, CLAY = 8, CLAY_ROUND = 12 };
	if ((p_mode == ADD || p_mode == CLAY || p_mode == CLAY_ROUND) && p_material >= 0 && p_strength > 0.0) {
		// Building with a material lays it, as on the ground: what the brush
		// raises (most of its radius) takes it on.
		const bool moved = mesh_brush(p_center, p_radius, p_strength, p_mode, -1);
		const bool painted = mesh_brush(p_center, p_radius * 0.8, 0.0, PAINT, p_material);
		return moved || painted;
	}
	if (p_mode == PAINT) {
		// A material painted on: a colour as a colour, a block as that block
		// (its texture: entity.gdshader).
		const SculptTerrain *terrain = SculptTerrain::get_singleton();
		if (terrain == nullptr || p_material < 0) {
			return false;
		}
		const MaterialId m = (MaterialId)p_material;
		if (is_color_material(m)) {
			return mesh_paint(p_center, p_radius, terrain->get_material_color(p_material), 1.0, 0.5, 0.0, 0);
		}
		const Color average = terrain->get_material_color(p_material).srgb_to_linear();
		bool any = false;
		for (size_t k = 0; k < meshes.size(); k++) {
			Transform3D to_mesh, from_mesh;
			float s;
			if (!mesh_space((int)k, to_mesh, from_mesh, s)) {
				continue;
			}
			meshes[k]->set_pose(mesh_skin((int)k, false));
			any |= meshes[k]->paint_block(to_mesh.xform(p_center), p_radius / s, render_layer(m), average);
		}
		if (any) {
			mesh_edited();
		}
		return any;
	}
	bool any = false;
	for (size_t k = 0; k < meshes.size(); k++) {
		Transform3D to_mesh, from_mesh;
		float s;
		if (!mesh_space((int)k, to_mesh, from_mesh, s)) {
			continue;
		}
		meshes[k]->set_pose(mesh_skin((int)k, false));
		meshes[k]->set_layer_scale(1.0f / s);
		const Vector3 plane_point = flatten_plane_set ? to_mesh.xform(flatten_point) : Vector3();
		const Vector3 plane_normal = flatten_plane_set ? to_mesh.basis.xform(flatten_normal).normalized() : Vector3(0, 1, 0);
		any |= meshes[k]->brush(to_mesh.xform(p_center), p_radius / s, p_strength / s, p_mode, flatten_plane_set, plane_point, plane_normal, Color());
	}
	if (any) {
		mesh_edited();
	}
	return any;
}

bool DensityBody3D::mesh_paint(const Vector3 &p_center, double p_radius, const Color &p_color, double p_opacity, double p_hardness, double p_scatter, int p_seed) {
	bool any = false;
	for (size_t k = 0; k < meshes.size(); k++) {
		Transform3D to_mesh, from_mesh;
		float s;
		if (!mesh_space((int)k, to_mesh, from_mesh, s)) {
			continue;
		}
		meshes[k]->set_pose(mesh_skin((int)k, false));
		any |= meshes[k]->paint(to_mesh.xform(p_center), p_radius / s, p_color.srgb_to_linear(), p_opacity, p_hardness, p_scatter, p_seed); // (vertex colours are linear)
	}
	if (any) {
		mesh_edited();
	}
	return any;
}

int DensityBody3D::mesh_fill(const Vector3 &p_center, double p_threshold, const Color &p_color, double p_opacity, double p_scatter, int p_seed, int p_layer) {
	// The mesh nearest the point (the one it's on).
	int best = -1;
	float nearest = 1e30f;
	for (size_t k = 0; k < meshes.size(); k++) {
		Transform3D to_mesh, from_mesh;
		float s;
		if (!mesh_space((int)k, to_mesh, from_mesh, s)) {
			continue;
		}
		meshes[k]->set_pose(mesh_skin((int)k, false));
		Vector3 lo, hi;
		meshes[k]->posed_bounds(lo, hi);
		const Vector3 c = to_mesh.xform(p_center);
		const float d = c.distance_to(c.clamp(lo, hi)) * s;
		if (d < nearest) {
			nearest = d;
			best = (int)k;
		}
	}
	if (best < 0) {
		return 0;
	}
	Transform3D to_mesh, from_mesh;
	float s;
	mesh_space(best, to_mesh, from_mesh, s);
	const int count = meshes[best]->fill(to_mesh.xform(p_center), p_threshold, p_color.srgb_to_linear(), p_opacity, p_scatter, p_seed, p_layer);
	if (count > 0) {
		mesh_edited();
	}
	return count;
}

bool DensityBody3D::mesh_warp(const PackedVector3Array &p_centers, const PackedVector3Array &p_deltas, double p_radius, bool p_grab) {
	bool any = false;
	for (size_t k = 0; k < meshes.size(); k++) {
		Transform3D to_mesh, from_mesh;
		float s;
		if (!mesh_space((int)k, to_mesh, from_mesh, s)) {
			continue;
		}
		if (!p_grab) {
			meshes[k]->set_pose(mesh_skin((int)k, false));
		}
		std::vector<Vector3> centers, deltas;
		for (int64_t i = 0; i < std::min(p_centers.size(), p_deltas.size()); i++) {
			centers.push_back(to_mesh.xform(p_centers[i]));
			deltas.push_back(to_mesh.basis.xform(p_deltas[i]));
		}
		any |= meshes[k]->warp(centers, deltas, p_radius / s, p_grab);
	}
	if (any) {
		mesh_edited();
	}
	return any;
}

bool DensityBody3D::mesh_twist(const PackedVector3Array &p_centers, const Array &p_bases, double p_radius) {
	bool any = false;
	for (size_t k = 0; k < meshes.size(); k++) {
		Transform3D to_mesh, from_mesh;
		float s;
		if (!mesh_space((int)k, to_mesh, from_mesh, s)) {
			continue;
		}
		std::vector<Vector3> centers;
		std::vector<Basis> bases;
		for (int64_t i = 0; i < std::min<int64_t>(p_centers.size(), p_bases.size()); i++) {
			centers.push_back(to_mesh.xform(p_centers[i]));
			const Basis b = p_bases[i];
			bases.push_back(to_mesh.basis * b * from_mesh.basis); // (the same turn and scale, about the mesh's axes)
		}
		any |= meshes[k]->twist(centers, bases, p_radius / s);
	}
	if (any) {
		mesh_edited();
	}
	return any;
}

Variant DensityBody3D::mesh_raycast(const Vector3 &p_from, const Vector3 &p_direction, double p_max_distance) {
	if (p_direction.length_squared() < 1e-12f) {
		return Variant();
	}
	if (!stepped || inertia_dirty || shape_changed()) {
		begin_step(false);
	}
	const Vector3 dir = p_direction.normalized();
	// Only near it: its hull's reach, with room for limbs an animation moves out.
	const double radius = bound * 1.5 + 1.0;
	const Vector3 oc = p_from - com;
	const double b = oc.dot(dir), c = oc.length_squared() - radius * radius;
	if (b * b - c < 0.0 || (c > 0.0 && b > 0.0)) {
		return Variant();
	}
	double best = p_max_distance;
	bool hit = false;
	for (size_t k = 0; k < meshes.size(); k++) {
		Transform3D to_mesh, from_mesh;
		float s;
		if (!mesh_space((int)k, to_mesh, from_mesh, s)) {
			continue;
		}
		meshes[k]->set_pose(mesh_skin((int)k, false));
		const Vector3 from = to_mesh.xform(p_from);
		const Vector3 d = to_mesh.basis.xform(dir);
		const double t = meshes[k]->raycast(from, d, best / s + 1e-3);
		if (t < 0.0) {
			continue;
		}
		const Vector3 at = from_mesh.xform(from + d.normalized() * (float)t);
		const double distance = at.distance_to(p_from);
		if (distance < best) {
			best = distance;
			hit = true;
		}
	}
	return hit ? Variant(p_from + dir * (float)best) : Variant();
}

void DensityBody3D::_bind_methods() {
	ClassDB::bind_method(D_METHOD("set_spheres", "spheres"), &DensityBody3D::set_spheres);
	ClassDB::bind_method(D_METHOD("get_spheres"), &DensityBody3D::get_spheres);
	ClassDB::bind_method(D_METHOD("set_mass", "mass"), &DensityBody3D::set_mass);
	ClassDB::bind_method(D_METHOD("get_mass"), &DensityBody3D::get_mass);
	ClassDB::bind_method(D_METHOD("set_bounce", "bounce"), &DensityBody3D::set_bounce);
	ClassDB::bind_method(D_METHOD("get_bounce"), &DensityBody3D::get_bounce);
	ClassDB::bind_method(D_METHOD("set_glow_boost", "boost"), &DensityBody3D::set_glow_boost);
	ClassDB::bind_method(D_METHOD("get_glow_boost"), &DensityBody3D::get_glow_boost);
	ClassDB::bind_method(D_METHOD("set_friction", "friction"), &DensityBody3D::set_friction);
	ClassDB::bind_method(D_METHOD("get_friction"), &DensityBody3D::get_friction);
	ClassDB::bind_method(D_METHOD("set_gravity_scale", "scale"), &DensityBody3D::set_gravity_scale);
	ClassDB::bind_method(D_METHOD("get_gravity_scale"), &DensityBody3D::get_gravity_scale);
	ClassDB::bind_method(D_METHOD("set_linear_damp", "damp"), &DensityBody3D::set_linear_damp);
	ClassDB::bind_method(D_METHOD("get_linear_damp"), &DensityBody3D::get_linear_damp);
	ClassDB::bind_method(D_METHOD("set_angular_damp", "damp"), &DensityBody3D::set_angular_damp);
	ClassDB::bind_method(D_METHOD("get_angular_damp"), &DensityBody3D::get_angular_damp);
	ClassDB::bind_method(D_METHOD("set_rolling_resistance", "damp"), &DensityBody3D::set_rolling_resistance);
	ClassDB::bind_method(D_METHOD("get_rolling_resistance"), &DensityBody3D::get_rolling_resistance);
	ClassDB::bind_method(D_METHOD("set_center_of_mass", "position"), &DensityBody3D::set_center_of_mass);
	ClassDB::bind_method(D_METHOD("get_center_of_mass"), &DensityBody3D::get_center_of_mass);
	ClassDB::bind_method(D_METHOD("set_freeze", "freeze"), &DensityBody3D::set_freeze);
	ClassDB::bind_method(D_METHOD("is_freeze"), &DensityBody3D::is_freeze);
	ClassDB::bind_method(D_METHOD("set_can_sleep", "enabled"), &DensityBody3D::set_can_sleep);
	ClassDB::bind_method(D_METHOD("is_able_to_sleep"), &DensityBody3D::is_able_to_sleep);
	ClassDB::bind_method(D_METHOD("set_sleeping", "sleeping"), &DensityBody3D::set_sleeping);
	ClassDB::bind_method(D_METHOD("is_sleeping"), &DensityBody3D::is_sleeping);
	ClassDB::bind_method(D_METHOD("set_collide_with_bodies", "enabled"), &DensityBody3D::set_collide_with_bodies);
	ClassDB::bind_method(D_METHOD("get_collide_with_bodies"), &DensityBody3D::get_collide_with_bodies);
	ClassDB::bind_method(D_METHOD("set_linear_velocity", "velocity"), &DensityBody3D::set_linear_velocity);
	ClassDB::bind_method(D_METHOD("get_linear_velocity"), &DensityBody3D::get_linear_velocity);
	ClassDB::bind_method(D_METHOD("set_angular_velocity", "velocity"), &DensityBody3D::set_angular_velocity);
	ClassDB::bind_method(D_METHOD("get_angular_velocity"), &DensityBody3D::get_angular_velocity);
	ClassDB::bind_method(D_METHOD("set_drawn", "drawn"), &DensityBody3D::set_drawn);
	ClassDB::bind_method(D_METHOD("is_drawn"), &DensityBody3D::is_drawn);
	ClassDB::bind_method(D_METHOD("set_color", "color"), &DensityBody3D::set_color);
	ClassDB::bind_method(D_METHOD("get_color"), &DensityBody3D::get_color);
	ClassDB::bind_method(D_METHOD("set_material", "material"), &DensityBody3D::set_material);
	ClassDB::bind_method(D_METHOD("get_material"), &DensityBody3D::get_material);
	ClassDB::bind_method(D_METHOD("apply_central_impulse", "impulse"), &DensityBody3D::apply_central_impulse);
	ClassDB::bind_method(D_METHOD("apply_impulse", "impulse", "position"), &DensityBody3D::apply_impulse, DEFVAL(Vector3()));
	ClassDB::bind_method(D_METHOD("apply_torque_impulse", "impulse"), &DensityBody3D::apply_torque_impulse);
	ClassDB::bind_method(D_METHOD("apply_central_force", "force"), &DensityBody3D::apply_central_force);
	ClassDB::bind_method(D_METHOD("apply_force", "force", "position"), &DensityBody3D::apply_force, DEFVAL(Vector3()));
	ClassDB::bind_method(D_METHOD("apply_torque", "torque"), &DensityBody3D::apply_torque);
	ClassDB::bind_method(D_METHOD("get_contact_count"), &DensityBody3D::get_contact_count);
	ClassDB::bind_method(D_METHOD("get_contact_position", "index"), &DensityBody3D::get_contact_position);
	ClassDB::bind_method(D_METHOD("get_contact_normal", "index"), &DensityBody3D::get_contact_normal);
	ClassDB::bind_method(D_METHOD("get_contact_body", "index"), &DensityBody3D::get_contact_body);
	ClassDB::bind_method(D_METHOD("is_touching_terrain"), &DensityBody3D::is_touching_terrain);
	ClassDB::bind_method(D_METHOD("get_global_center_of_mass"), &DensityBody3D::get_global_center_of_mass);
	ClassDB::bind_method(D_METHOD("set_mesh_instances", "nodes"), &DensityBody3D::set_mesh_instances);
	ClassDB::bind_method(D_METHOD("get_mesh_instances"), &DensityBody3D::get_mesh_instances);
	ClassDB::bind_method(D_METHOD("get_mesh_models"), &DensityBody3D::get_mesh_models);
	ClassDB::bind_method(D_METHOD("is_mesh_model"), &DensityBody3D::is_mesh_model);
	ClassDB::bind_method(D_METHOD("get_mesh_edits"), &DensityBody3D::get_mesh_edits);
	ClassDB::bind_method(D_METHOD("set_mesh_edits", "edits"), &DensityBody3D::set_mesh_edits);
	ClassDB::bind_method(D_METHOD("get_mesh_version"), &DensityBody3D::get_mesh_version);
	ClassDB::bind_method(D_METHOD("snapshot_meshes"), &DensityBody3D::snapshot_meshes);
	ClassDB::bind_method(D_METHOD("restore_meshes", "copies"), &DensityBody3D::restore_meshes);
	ClassDB::bind_method(D_METHOD("refresh_mesh_hull"), &DensityBody3D::refresh_mesh_hull);
	ClassDB::bind_method(D_METHOD("set_mesh_hull", "on"), &DensityBody3D::set_mesh_hull);
	ClassDB::bind_method(D_METHOD("get_mesh_hull"), &DensityBody3D::get_mesh_hull);
	ClassDB::bind_method(D_METHOD("set_shape", "shape"), &DensityBody3D::set_shape);
	ClassDB::bind_method(D_METHOD("get_shape"), &DensityBody3D::get_shape);
	ClassDB::bind_method(D_METHOD("get_part_count"), &DensityBody3D::get_part_count);
	ClassDB::bind_method(D_METHOD("get_part_node", "part"), &DensityBody3D::get_part_node);
	ClassDB::bind_method(D_METHOD("find_part", "name"), &DensityBody3D::find_part);
	ClassDB::bind_method(D_METHOD("get_part_transform", "part"), &DensityBody3D::get_part_transform);
	ClassDB::bind_method(D_METHOD("get_part_frame", "part"), &DensityBody3D::get_part_frame);
	ClassDB::bind_method(D_METHOD("get_part_pose"), &DensityBody3D::get_part_pose);
	ClassDB::bind_method(D_METHOD("set_part_pose", "pose"), &DensityBody3D::set_part_pose);
	ClassDB::bind_method(D_METHOD("blend_part_pose", "pose", "weight"), &DensityBody3D::blend_part_pose);
	ClassDB::bind_method(D_METHOD("reset_part_pose"), &DensityBody3D::reset_part_pose);
	ClassDB::bind_method(D_METHOD("get_material_at", "position"), &DensityBody3D::get_material_at);
	ClassDB::bind_method(D_METHOD("set_auto_center_of_mass", "enabled"), &DensityBody3D::set_auto_center_of_mass);
	ClassDB::bind_method(D_METHOD("is_auto_center_of_mass"), &DensityBody3D::is_auto_center_of_mass);
	ClassDB::bind_method(D_METHOD("set_edit_part", "part"), &DensityBody3D::set_edit_part);
	ClassDB::bind_method(D_METHOD("get_edit_part"), &DensityBody3D::get_edit_part);
	ClassDB::bind_method(D_METHOD("set_assign_part", "part"), &DensityBody3D::set_assign_part);
	ClassDB::bind_method(D_METHOD("get_assign_part"), &DensityBody3D::get_assign_part);
	ClassDB::bind_method(D_METHOD("set_highlighted_part", "part"), &DensityBody3D::set_highlighted_part);
	ClassDB::bind_method(D_METHOD("get_highlighted_part"), &DensityBody3D::get_highlighted_part);
	ClassDB::bind_method(D_METHOD("apply_brush", "center", "radius", "strength", "mode", "material"), &DensityBody3D::apply_brush, DEFVAL(-1));
	ClassDB::bind_method(D_METHOD("set_flatten_plane", "point", "normal"), &DensityBody3D::set_flatten_plane);
	ClassDB::bind_method(D_METHOD("clear_flatten_plane"), &DensityBody3D::clear_flatten_plane);
	ClassDB::bind_method(D_METHOD("paint_color", "center", "radius", "color", "opacity", "hardness", "scatter", "seed"), &DensityBody3D::paint_color, DEFVAL(0.0), DEFVAL(0));
	ClassDB::bind_method(D_METHOD("paint_fill", "center", "threshold", "material", "color", "opacity", "scatter", "seed"), &DensityBody3D::paint_fill);
	ClassDB::bind_method(D_METHOD("raycast", "from", "direction", "max_distance"), &DensityBody3D::raycast);
	ClassDB::bind_method(D_METHOD("begin_grab"), &DensityBody3D::begin_grab);
	ClassDB::bind_method(D_METHOD("warp", "center", "delta", "radius", "grab"), &DensityBody3D::warp);
	ClassDB::bind_method(D_METHOD("warp_copies", "centers", "deltas", "radius", "grab"), &DensityBody3D::warp_copies);
	ClassDB::bind_method(D_METHOD("end_grab"), &DensityBody3D::end_grab);
	ClassDB::bind_method(D_METHOD("twist", "centers", "bases", "radius"), &DensityBody3D::twist);
	ClassDB::bind_static_method("DensityBody3D", D_METHOD("raycast_bodies", "from", "direction", "max_distance"), &DensityBody3D::raycast_bodies);
	ClassDB::bind_method(D_METHOD("get_density_at", "position"), &DensityBody3D::get_density_at);
	ClassDB::bind_method(D_METHOD("get_bound_radius"), &DensityBody3D::get_bound_radius);
	ClassDB::bind_method(D_METHOD("set_auto_material_properties", "enabled"), &DensityBody3D::set_auto_material_properties);
	ClassDB::bind_method(D_METHOD("is_auto_material_properties"), &DensityBody3D::is_auto_material_properties);
	ClassDB::bind_method(D_METHOD("set_pickable", "pickable"), &DensityBody3D::set_pickable);
	ClassDB::bind_method(D_METHOD("is_pickable"), &DensityBody3D::is_pickable);
	ClassDB::bind_method(D_METHOD("set_highlighted", "highlighted"), &DensityBody3D::set_highlighted);
	ClassDB::bind_method(D_METHOD("is_highlighted"), &DensityBody3D::is_highlighted);
	ClassDB::bind_method(D_METHOD("split_disconnected"), &DensityBody3D::split_disconnected);
	ClassDB::bind_method(D_METHOD("get_drawn_shape"), &DensityBody3D::get_drawn_shape);

	ADD_GROUP("Shape", "");
	ADD_PROPERTY(PropertyInfo(Variant::OBJECT, "shape", PROPERTY_HINT_RESOURCE_TYPE, "DensityShape"), "set_shape", "get_shape");
	ADD_PROPERTY(PropertyInfo(Variant::INT, "edit_part", PROPERTY_HINT_RANGE, "-1,16,1", PROPERTY_USAGE_NONE), "set_edit_part", "get_edit_part");
	ADD_PROPERTY(PropertyInfo(Variant::INT, "assign_part", PROPERTY_HINT_RANGE, "-1,16,1", PROPERTY_USAGE_NONE), "set_assign_part", "get_assign_part");
	ADD_PROPERTY(PropertyInfo(Variant::INT, "highlighted_part", PROPERTY_HINT_RANGE, "-1,16,1", PROPERTY_USAGE_NONE), "set_highlighted_part", "get_highlighted_part");
	ADD_PROPERTY(PropertyInfo(Variant::PACKED_VECTOR4_ARRAY, "spheres"), "set_spheres", "get_spheres");
	ADD_GROUP("Physics", "");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "mass", PROPERTY_HINT_RANGE, "0.001,1000,0.001,or_greater"), "set_mass", "get_mass");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "bounce", PROPERTY_HINT_RANGE, "0,1,0.01"), "set_bounce", "get_bounce");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "glow_boost", PROPERTY_HINT_RANGE, "0,100,0.1"), "set_glow_boost", "get_glow_boost");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "friction", PROPERTY_HINT_RANGE, "0,2,0.01"), "set_friction", "get_friction");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "gravity_scale", PROPERTY_HINT_RANGE, "-8,8,0.001,or_greater,or_less"), "set_gravity_scale", "get_gravity_scale");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "linear_damp", PROPERTY_HINT_RANGE, "0,10,0.001,or_greater"), "set_linear_damp", "get_linear_damp");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "angular_damp", PROPERTY_HINT_RANGE, "0,10,0.001,or_greater"), "set_angular_damp", "get_angular_damp");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "rolling_resistance", PROPERTY_HINT_RANGE, "0,10,0.001,or_greater"), "set_rolling_resistance", "get_rolling_resistance");
	ADD_PROPERTY(PropertyInfo(Variant::BOOL, "auto_material_properties"), "set_auto_material_properties", "is_auto_material_properties");
	ADD_PROPERTY(PropertyInfo(Variant::BOOL, "auto_center_of_mass"), "set_auto_center_of_mass", "is_auto_center_of_mass");
	ADD_PROPERTY(PropertyInfo(Variant::BOOL, "pickable"), "set_pickable", "is_pickable");
	ADD_PROPERTY(PropertyInfo(Variant::BOOL, "highlighted", PROPERTY_HINT_NONE, "", PROPERTY_USAGE_NONE), "set_highlighted", "is_highlighted");
	ADD_PROPERTY(PropertyInfo(Variant::VECTOR3, "center_of_mass", PROPERTY_HINT_NONE, "suffix:voxels"), "set_center_of_mass", "get_center_of_mass");
	ADD_PROPERTY(PropertyInfo(Variant::BOOL, "freeze"), "set_freeze", "is_freeze");
	ADD_PROPERTY(PropertyInfo(Variant::BOOL, "can_sleep"), "set_can_sleep", "is_able_to_sleep");
	ADD_PROPERTY(PropertyInfo(Variant::BOOL, "sleeping"), "set_sleeping", "is_sleeping");
	ADD_PROPERTY(PropertyInfo(Variant::BOOL, "collide_with_bodies"), "set_collide_with_bodies", "get_collide_with_bodies");
	ADD_PROPERTY(PropertyInfo(Variant::VECTOR3, "linear_velocity", PROPERTY_HINT_NONE, "suffix:voxels/s"), "set_linear_velocity", "get_linear_velocity");
	ADD_PROPERTY(PropertyInfo(Variant::VECTOR3, "angular_velocity", PROPERTY_HINT_NONE, "suffix:rad/s"), "set_angular_velocity", "get_angular_velocity");
	ADD_GROUP("Drawing", "");
	ADD_PROPERTY(PropertyInfo(Variant::BOOL, "drawn"), "set_drawn", "is_drawn");
	ADD_PROPERTY(PropertyInfo(Variant::COLOR, "color", PROPERTY_HINT_COLOR_NO_ALPHA), "set_color", "get_color");
	ADD_PROPERTY(PropertyInfo(Variant::INT, "material", PROPERTY_HINT_RANGE, "-1,127,1"), "set_material", "get_material");
}

// --- DensityCharacter3D ------------------------------------------------------------

DensityCharacter3D::DensityCharacter3D() {
	freeze = true;
	can_sleep = false;
	rebuild_spheres();
}

void DensityCharacter3D::set_radius(double p_value) {
	radius = std::max(p_value, 0.5);
	rebuild_spheres();
}

void DensityCharacter3D::set_height(double p_value) {
	height = std::max(p_value, 1.0);
	rebuild_spheres();
}

int DensityCharacter3D::axis_count() const {
	return (int)samples.size();
}

Vector3 DensityCharacter3D::axis_point(const Vector3 &p_feet, int p_index) const {
	const Vector4 &q = samples[p_index];
	return p_feet + Vector3(q.x, q.y, q.z);
}

void DensityCharacter3D::rebuild_spheres() {
	// The terrain's density only says how far a surface is up to about 8
	// voxels (DENSITY_CLAMP): a sphere wider than that would always seem
	// buried. A capsule that wide is made of smaller spheres round its
	// surface instead (the lowest, straight below, first: it finds the floor).
	samples.clear();
	const double r = radius, h = std::max(height, 2.0 * r);
	if (r <= MAX_SAMPLE_RADIUS) {
		// Spheres along the axis, half a radius apart.
		const double length = h - 2.0 * r;
		const int n = (int)std::ceil(length / (r * 0.5)) + 1;
		for (int i = 0; i < n; i++) {
			samples.push_back(Vector4(0, (float)(r + (n > 1 ? length * i / (n - 1) : 0.0)), 0, (float)r));
		}
	} else {
		const double rs = MAX_SAMPLE_RADIUS, inner = r - rs, spacing = rs * 0.9;
		const float rsf = (float)rs;
		samples.push_back(Vector4(0, rsf, 0, rsf)); // the bottom
		// The two hemispheres: points spread evenly over them (a Fibonacci spiral).
		const int shell = std::max(8, (int)std::ceil(4.0 * Math_PI * inner * inner / (spacing * spacing)));
		const double golden = Math_PI * (3.0 - std::sqrt(5.0));
		for (int i = 0; i < shell; i++) {
			const double y = 1.0 - 2.0 * (i + 0.5) / shell, ring = std::sqrt(1.0 - y * y), a = golden * i;
			const Vector3 dir((float)(std::cos(a) * ring), (float)y, (float)(std::sin(a) * ring));
			const double centre = y < 0.0 ? r : h - r;
			samples.push_back(Vector4(dir.x * (float)inner, (float)centre + dir.y * (float)inner, dir.z * (float)inner, rsf));
		}
		samples.push_back(Vector4(0, (float)(h - rs), 0, rsf)); // the top
		// The side: rings of them.
		const int rings = (int)std::ceil((h - 2.0 * r) / spacing);
		const int around = std::max(6, (int)std::ceil(2.0 * Math_PI * inner / spacing));
		for (int j = 0; j <= rings; j++) {
			const double y = r + (rings > 0 ? (h - 2.0 * r) * j / rings : 0.0);
			for (int i = 0; i < around; i++) {
				const double a = 2.0 * Math_PI * (i + 0.5 * (j & 1)) / around;
				samples.push_back(Vector4((float)(std::cos(a) * inner), (float)y, (float)(std::sin(a) * inner), rsf));
			}
		}
	}
	PackedVector4Array list;
	for (const Vector4 &q : samples) {
		list.push_back(q);
	}
	set_spheres(list);
	mass = std::max(PLAYER_MASS_PER_VOXEL * Math_PI * r * r * (h - 2.0 * r + 4.0 / 3.0 * r), 1e-3);
	capsule_radius = r;
	capsule_a = Vector3(0, (float)r, 0);
	capsule_b = Vector3(0, (float)(h - r), 0);
	build_patches();
	forget_checks();
}

void DensityCharacter3D::build_patches() {
	patches.clear();
	small_patches.clear();
	// Groups points (sample centres, or small patch centres) into cells
	// p_cell across: each group a patch with its bounding sphere and the
	// coarse level that can vouch for it.
	auto group = [](const std::vector<Vector3> &p_points, const std::vector<double> &p_radii, double p_cell, std::vector<Patch> &r_patches) {
		std::unordered_map<Vector3i, int, Vector3iHash> index;
		for (int i = 0; i < (int)p_points.size(); i++) {
			const Vector3 &c = p_points[i];
			const Vector3i key((int)std::floor(c.x / p_cell), (int)std::floor(c.y / p_cell), (int)std::floor(c.z / p_cell));
			auto found = index.find(key);
			if (found == index.end()) {
				found = index.emplace(key, (int)r_patches.size()).first;
				r_patches.push_back(Patch());
			}
			r_patches[found->second].members.push_back(i);
		}
		for (Patch &p : r_patches) {
			Vector3 sum;
			for (int i : p.members) {
				sum += p_points[i];
			}
			p.centre = sum / (float)p.members.size();
			for (int i : p.members) {
				p.reach = std::max(p.reach, (double)(p_points[i] - p.centre).length() + p_radii[i]);
			}
			// The coarse level whose distances (at most ~0.6 * CLAMP lattice
			// steps, less a corner's offset) reach past the patch.
			p.level = 1;
			while (p.level < 7 && (0.6 * DENSITY_CLAMP - 1.75) * (1 << p.level) < p.reach + CLEAR_GAP + 1.0) {
				p.level++;
			}
		}
	};
	if (samples.size() <= 16) {
		// A normal-sized player: a few spheres, all checked.
		Patch all;
		all.level = -1;
		all.members.push_back(0);
		patches.push_back(all);
		Patch every;
		every.level = -1;
		for (int i = 0; i < (int)samples.size(); i++) {
			every.members.push_back(i);
		}
		small_patches.push_back(every);
		return;
	}
	std::vector<Vector3> points;
	std::vector<double> radii;
	for (const Vector4 &q : samples) {
		points.push_back(Vector3(q.x, q.y, q.z));
		radii.push_back(q.w);
	}
	group(points, radii, SMALL_PATCH, small_patches);
	std::vector<Vector3> centres;
	std::vector<double> reaches;
	for (const Patch &p : small_patches) {
		centres.push_back(p.centre);
		reaches.push_back(p.reach);
	}
	group(centres, reaches, std::max(SMALL_PATCH * 2.0, radius * 0.4), patches);
}

void DensityCharacter3D::forget_checks() {
	patch_margin.assign(patches.size() + small_patches.size(), -1.0f);
	patch_feet.assign(patch_margin.size(), Vector3());
	sample_margin.assign(samples.size(), -1.0f);
	sample_feet.assign(samples.size(), Vector3());
}

double DensityCharacter3D::worst_gap(SculptTerrain *p_terrain, const Vector3 &p_feet, Vector3 &r_normal) const {
	double worst = 1e30;
	int deepest = -1;
	r_normal = Vector3(0, 1, 0);
	// A ground check is good while the feet stay within its margin of where
	// they were for it (the ground can't have come nearer than that; an edit
	// forgets them all): a big player re-reads only what it moved near.
	if (remembered_serial != p_terrain->get_edit_serial()) {
		remembered_serial = p_terrain->get_edit_serial();
		std::fill(patch_margin.begin(), patch_margin.end(), -1.0f);
		std::fill(sample_margin.begin(), sample_margin.end(), -1.0f);
	}
	// Whether nothing (ground or a near body) is within reach of a patch
	// (index p_slot of patch_margin / patch_feet).
	auto clear = [&](const Patch &p, int p_slot) {
		if (p.level < 0) {
			return false;
		}
		const Vector3 c = p_feet + p.centre;
		for (const DensityBody3D *b : near_bodies) {
			const double reach = b->bound + p.reach + 1.0;
			if (b->com.distance_squared_to(c) <= reach * reach) {
				return false;
			}
		}
		if (patch_margin[p_slot] > 0.0f && patch_feet[p_slot].distance_squared_to(p_feet) < patch_margin[p_slot] * patch_margin[p_slot]) {
			return true;
		}
		const double room = p_terrain->clear_distance(c, p.level) - p.reach - CLEAR_GAP;
		patch_margin[p_slot] = (float)room;
		patch_feet[p_slot] = p_feet;
		return room > 0.0;
	};
	for (int bi = 0; bi < (int)patches.size(); bi++) {
		const Patch &big = patches[bi];
		if (clear(big, bi)) {
			worst = std::min(worst, CLEAR_GAP);
			continue;
		}
		for (int s : big.members) {
			const Patch &p = small_patches[s];
			if (clear(p, (int)patches.size() + s)) {
				worst = std::min(worst, CLEAR_GAP);
				continue;
			}
			for (int k : p.members) {
				// The ground's distance only (one density read): the way out
				// (two normals, a dozen more reads) is only needed for the
				// deepest sample, below. Near a body, the whole check.
				const Vector3 c = axis_point(p_feet, k);
				double g;
				if (near_bodies.empty()) {
					if (sample_margin[k] > 0.0f && sample_feet[k].distance_squared_to(p_feet) < sample_margin[k] * sample_margin[k]) {
						worst = std::min(worst, CLEAR_GAP);
						continue;
					}
					g = -p_terrain->get_density(c) - samples[k].w;
					// Densities can overstate the distance (up to ~1.7x): half of it.
					sample_margin[k] = (float)(0.5 * (g + samples[k].w) - samples[k].w * 0.5 - CLEAR_GAP);
					sample_feet[k] = p_feet;
					if (g < 1.0) {
						// Maybe touching: the density's only a bound on the
						// distance (often well under it), so the real one.
						g = -p_terrain->get_surface_density(c, samples[k].w + 2.0) - samples[k].w;
					}
				} else {
					Vector3 n;
					g = gap(p_terrain, c, samples[k].w, true, n);
				}
				if (g < worst) {
					worst = g;
					deepest = k;
				}
			}
		}
	}
	if (deepest >= 0) {
		worst = gap(p_terrain, axis_point(p_feet, deepest), samples[deepest].w, true, r_normal);
	}
	return worst;
}

double DensityCharacter3D::gap(SculptTerrain *p_terrain, const Vector3 &p_center, double p_radius, bool p_bodies, Vector3 &r_normal) const {
	const double distance = -p_terrain->get_surface_density(p_center, p_radius + 2.0); // to the ground, from the centre
	double best = distance - p_radius;
	r_normal = Vector3(0, 1, 0);
	if (best < 1.0) {
		// The way out, taken near the surface touched rather than at the
		// centre: in a corner (floor meeting wall) the centre is about as
		// far from both, and its gradient points diagonally, which would
		// carry the player up walls or stop it on flat ground.
		// Over a couple of voxels, so a slightly rough surface (brushed
		// ground) doesn't jostle the player about.
		const double spread = std::clamp(p_radius * 0.3, 0.5, 2.0);
		r_normal = p_terrain->get_normal(p_center, spread);
		const Vector3 near_surface = p_center - r_normal * (float)std::max(distance - 0.5, 0.0);
		r_normal = p_terrain->get_normal(near_surface, spread);
	}
	if (!p_bodies) {
		return best;
	}
	const double floor_cos = std::cos(floor_max_angle);
	for (DensityBody3D *b : near_bodies) {
		const double reach = b->bound + p_radius + 1.0;
		if (b->com.distance_squared_to(p_center) > reach * reach) {
			continue;
		}
		Vector3 n;
		const double g = body_gap(b, p_center, p_radius, n);
		// Only from above: something to stand on. From the side the player
		// walks into it and it gets pushed (it bounces off us).
		if (g < best && n.y >= floor_cos) {
			best = g;
			r_normal = n;
		}
	}
	return best;
}

double DensityCharacter3D::body_gap(DensityBody3D *p_body, const Vector3 &p_center, double p_radius, Vector3 &r_normal) {
	const double d = -p_body->distance_at(p_center, r_normal); // from the centre
	if (p_body->shape.is_null()) {
		return d - p_radius;
	}
	// The farthest its density tells reliably (DENSITY_CLAMP voxels, less a margin).
	const double reach = 0.75 * DENSITY_CLAMP * p_body->shape->get_voxel_size() * p_body->scale;
	if (p_radius <= reach || d < reach) {
		return d - p_radius; // (told, or near enough that the centre's reading is right)
	}
	// Smaller spheres, each as wide as it tells, inside this one and
	// touching its surface: the middle and 26 ways out (faces, edges, corners).
	static const std::vector<Vector3> ways = [] {
		std::vector<Vector3> list;
		for (int x = -1; x <= 1; x++) {
			for (int y = -1; y <= 1; y++) {
				for (int z = -1; z <= 1; z++) {
					if (x != 0 || y != 0 || z != 0) {
						list.push_back(Vector3((float)x, (float)y, (float)z).normalized());
					}
				}
			}
		}
		return list;
	}();
	const double out = p_radius - reach;
	const double far = 0.95 * DENSITY_CLAMP * p_body->shape->get_voxel_size() * p_body->scale; // (a reading this far: farther than it tells)
	double best = d; // (none near: clear by more than any of them tells)
	for (const Vector3 &w : ways) {
		Vector3 n;
		const double distance = -p_body->distance_at(p_center + w * (float)out, n);
		if (distance >= far) {
			continue;
		}
		const double g = distance - reach;
		if (g < best) {
			best = g;
			r_normal = n;
		}
	}
	return best;
}

void DensityCharacter3D::push_bodies(const Vector3 &p_feet, double p_dt, double p_gravity) {
	if (near_bodies.empty() || p_dt <= 0.0) {
		return;
	}
	const double floor_cos = std::cos(floor_max_angle);
	const Vector3 ahead = p_feet + velocity * (float)p_dt;
	// The most it can push with over this step, however light it is.
	const double most = push_strength * mass * std::max(p_gravity, 0.0) * p_dt;
	for (DensityBody3D *b : near_bodies) {
		if (!b->dynamic()) {
			continue; // frozen (or another computer's, online): not pushed
		}
		// Where the capsule, moved on by this step, goes into it deepest
		// (or comes within SKIN of it).
		double deepest = -SKIN;
		Vector3 normal, point;
		bool found = false;
		for (int k = 0; k < axis_count(); k++) {
			const Vector3 c = axis_point(ahead, k);
			const double r = samples[k].w;
			const double reach = b->bound + r + 1.0;
			if (b->com.distance_squared_to(c) > reach * reach) {
				continue;
			}
			Vector3 n;
			const double depth = -body_gap(b, c, r, n);
			if (depth > deepest && n.length_squared() > 1e-12) {
				deepest = depth;
				normal = n.normalized();
				point = c - normal * (float)r;
				found = true;
			}
		}
		// Standing on it isn't pushing it.
		if (!found || normal.y >= floor_cos) {
			continue;
		}
		const Vector3 into = -normal;
		const double vp = velocity.dot(into);
		const double vb = b->point_velocity(point).dot(into);
		if (vp <= vb) {
			continue; // not catching it up
		}
		// An inelastic collision between the two (both then move on at the
		// same speed: a light thing at nearly the player's, a heavy one
		// barely), unless that needs more than the player can push.
		const double k = b->response(point, into);
		const double j = std::min((vp - vb) / (1.0 / mass + k), most);
		if (j <= 0.0) {
			continue;
		}
		// (push() takes a world point, as response() does; apply_impulse()'s
		// position is an offset from the body's origin.)
		b->push(into * (float)j, point);
		b->wake();
		// No faster into it than it now gives way.
		velocity -= into * (float)(vp - (vb + j * k));
	}
}

bool DensityCharacter3D::move_and_slide() {
	SculptTerrain *terrain = SculptTerrain::get_singleton();
	const double dt = get_physics_process_delta_time();
	Vector3 feet = get_global_position();
	const bool was_on_floor = on_floor;
	on_floor = on_wall = on_ceiling = false;
	floor_normal = Vector3(0, 1, 0);
	if (terrain == nullptr || !terrain->is_world_open()) {
		feet += velocity * dt;
		set_global_position(feet);
		linear_velocity = velocity;
		return false;
	}
	const double floor_cos = std::cos(floor_max_angle);
	// The bodies it could touch this move. gap() is asked hundreds of times
	// a move (every sphere, every iteration and substep, stepping up): it
	// used to go through every body in the world each time.
	near_bodies.clear();
	{
		const double h = std::max(height, 2.0 * radius);
		const Vector3 middle = feet + Vector3(0, (float)(h * 0.5), 0);
		const double reach = h * 0.5 + radius + velocity.length() * dt + step_height * 2.0 + floor_snap_length + std::min(radius, MAX_SAMPLE_RADIUS) + 2.0;
		for (DensityBody3D *b : all()) {
			if (b == this || !b->collide_with_bodies || !b->is_inside_tree() || !b->stepped || Object::cast_to<DensityCharacter3D>(b) != nullptr) {
				continue;
			}
			const double r = reach + b->bound;
			if (b->com.distance_squared_to(middle) <= r * r) {
				near_bodies.push_back(b);
			}
		}
	}
	push_bodies(feet, dt, terrain->get_gravity());
	bool touched = false;
	auto classify = [&](const Vector3 &n) {
		if (n.y >= floor_cos) {
			on_floor = true;
			floor_normal = n;
		} else if (n.y <= -0.7) {
			on_ceiling = true;
		} else {
			on_wall = true;
		}
	};
	// Pushes the capsule at r_feet out of what it's in, along the deepest
	// sphere's way out, a few times. p_slide: also classify the contacts and
	// take away velocity into them. Returns whether it hit a wall.
	auto depenetrate = [&](Vector3 &r_feet, bool p_slide) {
		bool wall = false;
		for (int iteration = 0; iteration < 4; iteration++) {
			Vector3 out;
			const double worst = std::min(worst_gap(terrain, r_feet, out), 0.0);
			if (worst >= -1e-3) {
				break;
			}
			const bool is_wall = out.y < floor_cos && out.y > -0.7;
			// A wall's way out, level: walking into a steep slope mustn't
			// lift the player up it (pushed out and slid along its normal,
			// every step, it would climb it and fly off the top).
			Vector3 level(out.x, 0.0f, out.z);
			const bool level_out = is_wall && level.length_squared() > 1e-6f;
			if (level_out) {
				level.normalize();
			}
			if (out.y >= floor_cos) {
				// A floor: straight up, enough to clear it (as far along the
				// normal as it's in), so rough ground doesn't push sideways.
				r_feet.y += (float)(-worst / out.y);
			} else if (level_out) {
				r_feet += level * (float)(-worst / std::max((double)level.dot(out), 0.3));
			} else {
				r_feet += out * -worst;
			}
			wall |= is_wall;
			if (p_slide) {
				touched = true;
				classify(out);
				// Slide: no velocity left into what it hit (into a wall: none
				// left sideways into it, and none gained upwards).
				const Vector3 against = level_out ? level : out;
				const double into = velocity.dot(against);
				if (into < 0.0) {
					velocity -= against * into;
				}
			}
		}
		return wall;
	};
	// How far the lowest sphere is above what's under it, following it down
	// (at most p_max): moves r_feet there and returns the gap left.
	auto settle = [&](Vector3 &r_feet, double p_max, Vector3 &r_normal) {
		const double top = r_feet.y;
		double g = 0.0;
		for (int i = 0; i < 8; i++) {
			g = gap(terrain, axis_point(r_feet, 0), samples[0].w, true, r_normal);
			if (g <= SKIN || top - r_feet.y + g > p_max) {
				break;
			}
			r_feet.y -= g; // the gap is to the nearest surface, so at most the drop
		}
		return g;
	};
	const int steps = std::clamp((int)std::ceil(velocity.length() * dt / (std::min(radius, MAX_SAMPLE_RADIUS) * 0.4)), 1, 24);
	for (int s = 0; s < steps; s++) {
		const Vector3 start = feet;
		const Vector3 velocity_before = velocity;
		feet += velocity * (dt / steps); // velocity as clipped by earlier contacts
		const bool hit_wall = depenetrate(feet, true);
		// Blocked by a low ledge while walking: step up onto it (up, across,
		// then back down onto the ledge), if there's room above and floor on it.
		Vector3 across = velocity_before * (dt / steps);
		across.y = 0.0f;
		Vector3 got = feet - start;
		got.y = 0.0f;
		if (hit_wall && step_height > 0.0 && (was_on_floor || on_floor) && across.length() > 1e-4f && got.length() < across.length() * 0.7f) {
			// Look a radius ahead, up a step, for a floor there (so the lowest
			// sphere is over the ledge, not on its corner).
			const Vector3 lift(0, (float)step_height, 0);
			Vector3 n;
			bool room = worst_gap(terrain, start + lift, n) > -0.05;
			Vector3 ahead = start + lift + across.normalized() * (float)std::max((double)across.length(), std::min(radius, MAX_SAMPLE_RADIUS));
			room = room && worst_gap(terrain, ahead, n) > -0.05;
			if (room) {
				const double g = settle(ahead, step_height * 2.0, n);
				// The rise counts from the floor last stood on, so a ledge can't be
				// climbed a step at a time.
				const double rise = ahead.y - start.y;
				const double above_floor = ahead.y - (was_on_floor ? std::min((double)start.y, standing_height) : start.y);
				if (g <= SKIN * 2.0 && n.y >= floor_cos && rise > 0.05 && above_floor <= step_height + 0.01) {
					// Up by the ledge's height, and on by this step's move.
					Vector3 stepped = start + across + Vector3(0, (float)rise + 0.05f, 0);
					depenetrate(stepped, false);
					Vector3 got_up = stepped - start;
					got_up.y = 0.0f;
					if (got_up.length() > got.length() + 1e-3f) {
						feet = stepped;
						velocity = Vector3(velocity_before.x, std::min(velocity_before.y, 0.0f), velocity_before.z);
						on_floor = true;
						on_wall = false;
						floor_normal = n;
					}
				}
			}
		}
	}
	// Standing: the lowest sphere just above a floor (velocity.y = 0 there
	// leaves no push to detect it by).
	Vector3 n;
	double g = gap(terrain, axis_point(feet, 0), samples[0].w, true, n);
	if (!on_floor && g < SKIN && n.y >= floor_cos) {
		on_floor = true;
		floor_normal = n;
	}
	// Walking off a step or down a slope: follow the ground down rather than
	// flying off it, if it is within floor_snap_length.
	if (!on_floor && was_on_floor && velocity.y <= 0.0 && floor_snap_length > 0.0) {
		Vector3 probe = feet;
		g = settle(probe, floor_snap_length, n);
		if (g <= SKIN * 2.0 && n.y >= floor_cos && feet.y - probe.y <= floor_snap_length) {
			feet = probe;
			on_floor = true;
			floor_normal = n;
			touched = true;
		}
	}
	if (on_floor) {
		standing_height = feet.y;
	}
	set_global_position(feet);
	linear_velocity = velocity; // what bodies it hits feel
	return touched;
}

void DensityCharacter3D::_bind_methods() {
	ClassDB::bind_method(D_METHOD("set_radius", "radius"), &DensityCharacter3D::set_radius);
	ClassDB::bind_method(D_METHOD("get_radius"), &DensityCharacter3D::get_radius);
	ClassDB::bind_method(D_METHOD("set_height", "height"), &DensityCharacter3D::set_height);
	ClassDB::bind_method(D_METHOD("get_height"), &DensityCharacter3D::get_height);
	ClassDB::bind_method(D_METHOD("set_velocity", "velocity"), &DensityCharacter3D::set_velocity);
	ClassDB::bind_method(D_METHOD("get_velocity"), &DensityCharacter3D::get_velocity);
	ClassDB::bind_method(D_METHOD("set_floor_max_angle", "radians"), &DensityCharacter3D::set_floor_max_angle);
	ClassDB::bind_method(D_METHOD("get_floor_max_angle"), &DensityCharacter3D::get_floor_max_angle);
	ClassDB::bind_method(D_METHOD("set_floor_snap_length", "voxels"), &DensityCharacter3D::set_floor_snap_length);
	ClassDB::bind_method(D_METHOD("get_floor_snap_length"), &DensityCharacter3D::get_floor_snap_length);
	ClassDB::bind_method(D_METHOD("set_step_height", "voxels"), &DensityCharacter3D::set_step_height);
	ClassDB::bind_method(D_METHOD("get_step_height"), &DensityCharacter3D::get_step_height);
	ClassDB::bind_method(D_METHOD("set_push_strength", "weights"), &DensityCharacter3D::set_push_strength);
	ClassDB::bind_method(D_METHOD("get_push_strength"), &DensityCharacter3D::get_push_strength);
	ClassDB::bind_method(D_METHOD("move_and_slide"), &DensityCharacter3D::move_and_slide);
	ClassDB::bind_method(D_METHOD("is_on_floor"), &DensityCharacter3D::is_on_floor);
	ClassDB::bind_method(D_METHOD("is_on_wall"), &DensityCharacter3D::is_on_wall);
	ClassDB::bind_method(D_METHOD("is_on_ceiling"), &DensityCharacter3D::is_on_ceiling);
	ClassDB::bind_method(D_METHOD("get_floor_normal"), &DensityCharacter3D::get_floor_normal);

	ADD_GROUP("Capsule", "");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "radius", PROPERTY_HINT_RANGE, "0.5,64,0.1,suffix:voxels"), "set_radius", "get_radius");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "height", PROPERTY_HINT_RANGE, "1,256,0.1,suffix:voxels"), "set_height", "get_height");
	ADD_GROUP("Movement", "");
	ADD_PROPERTY(PropertyInfo(Variant::VECTOR3, "velocity", PROPERTY_HINT_NONE, "suffix:voxels/s"), "set_velocity", "get_velocity");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "floor_max_angle", PROPERTY_HINT_RANGE, "0,180,0.1,radians_as_degrees"), "set_floor_max_angle", "get_floor_max_angle");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "floor_snap_length", PROPERTY_HINT_RANGE, "0,32,0.1,suffix:voxels"), "set_floor_snap_length", "get_floor_snap_length");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "step_height", PROPERTY_HINT_RANGE, "0,32,0.1,suffix:voxels"), "set_step_height", "get_step_height");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "push_strength", PROPERTY_HINT_RANGE, "0,10,0.1,or_greater"), "set_push_strength", "get_push_strength");
}
