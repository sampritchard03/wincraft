#pragma once

#include "density_shape.h"
#include "sculpt_mesh.h"

#include <godot_cpp/classes/node3d.hpp>
#include <godot_cpp/variant/basis.hpp>
#include <godot_cpp/variant/color.hpp>
#include <godot_cpp/variant/packed_float32_array.hpp>
#include <godot_cpp/variant/packed_vector4_array.hpp>
#include <godot_cpp/variant/transform3d.hpp>

#include <cstdint>
#include <vector>

namespace godot {

class SculptTerrain;
class MeshInstance3D;
class Skeleton3D;

// A physics body that collides through the terrain's density field
// (SculptTerrain.get_density()) rather than collision meshes: no Godot
// physics at all. Its shape is either
//   - `shape`, a small density grid of its own (DensityShape), or a model of
//     several (its parts): drawn by the terrain's raymarcher, sculpted with
//     the terrain's brushes (apply_brush()), its parts posed by their joints
//     (below); or
//   - without one, a cluster of spheres (`spheres`, each Vector4(x, y, z,
//     radius) in the node's own space), e.g. the player's capsule.
// Either way it collides through spheres, which is all a density field can
// answer cheaply: a sphere at c with radius r is inside the ground by
// r + density(c), pushed out along the density's gradient. A grid's spheres
// ("probes") are points of its skin. Against another body, each probe asks
// that body's own density (distance_at()).
//
// SculptTerrain steps every body in the tree once per physics frame (in its
// own _physics_process, which runs after its parent's): gravity, the
// terrain, and the other bodies. Move one yourself by setting its position
// (that counts as a teleport and wakes it) or its velocities, or by applying
// impulses and forces. A body with `drawn` on is drawn by the terrain's own
// raymarching shader, sphere by sphere, lit and shadowed like the ground.
//
// A frozen body doesn't move by itself, but others bounce off it as if it
// moved at its linear_velocity (DensityCharacter3D, the player, is one).
//
// Joints: a shape's parts (part 0 the root) each get a Node3D of their own,
// "Parts/<part name>" (internal children: not saved with a scene). Its
// transform is how far the part is turned (moved, scaled) from rest, about
// its pivot, in its own space: identity at rest. Animate them like any
// Node3D (AnimationPlayer / AnimationTree position, rotation and scale
// tracks on "Parts/leg_l"). The body draws and collides with its parts
// where the joints put them; nothing else is worked out again.
class DensityBody3D : public Node3D {
	GDCLASS(DensityBody3D, Node3D)
	friend class DensityCharacter3D; // reads other bodies' spheres to stand on them

public:
	struct Contact {
		Vector3 position;
		Vector3 normal; // away from what was hit
		uint64_t body = 0; // the other body's instance id, 0 for the terrain
		int sphere = 0; // which of ours
	};

	DensityBody3D();
	~DensityBody3D();

	void set_spheres(const PackedVector4Array &p_spheres);
	PackedVector4Array get_spheres() const { return spheres; }
	void set_mass(double p_value);
	double get_mass() const { return mass; }
	void set_bounce(double p_value) { bounce = p_value; }
	double get_bounce() const { return bounce; }
	// How much more its star lights round it than its size would (a glow
	// stick's: glow_patches()).
	void set_glow_boost(double p_value) { glow_boost = (float)p_value; }
	double get_glow_boost() const { return glow_boost; }
	void set_friction(double p_value) { friction = p_value; }
	double get_friction() const { return friction; }
	void set_gravity_scale(double p_value) { gravity_scale = p_value; }
	double get_gravity_scale() const { return gravity_scale; }
	void set_linear_damp(double p_value) { linear_damp = p_value; }
	double get_linear_damp() const { return linear_damp; }
	void set_angular_damp(double p_value) { angular_damp = p_value; }
	double get_angular_damp() const { return angular_damp; }
	// Extra angular damping while touching something, so rolling things
	// come to rest (a ball on flat ground would otherwise roll for ages).
	void set_rolling_resistance(double p_value) { rolling_resistance = p_value; }
	double get_rolling_resistance() const { return rolling_resistance; }
	void set_center_of_mass(const Vector3 &p_value);
	Vector3 get_center_of_mass() const { return center_of_mass; }
	void set_freeze(bool p_value);
	bool is_freeze() const { return freeze; }
	void set_can_sleep(bool p_value);
	bool is_able_to_sleep() const { return can_sleep; }
	void set_sleeping(bool p_value);
	bool is_sleeping() const { return sleeping; }
	void set_collide_with_bodies(bool p_value) { collide_with_bodies = p_value; }
	bool get_collide_with_bodies() const { return collide_with_bodies; }
	void set_linear_velocity(const Vector3 &p_value);
	Vector3 get_linear_velocity() const { return linear_velocity; }
	void set_angular_velocity(const Vector3 &p_value);
	Vector3 get_angular_velocity() const { return angular_velocity; }
	void set_drawn(bool p_value) { drawn = p_value; }
	bool is_drawn() const { return drawn; }
	void set_color(const Color &p_value) { color = p_value; }
	Color get_color() const { return color; }
	// A block's texture layer (SculptTerrain.get_material_names() index) to
	// draw the spheres with; -1 = plain `color`. (A shape has its own.)
	void set_material(int p_value) { material = p_value; }
	int get_material() const { return material; }
	void set_shape(const Ref<DensityShape> &p_shape);
	Ref<DensityShape> get_shape() const { return shape; }
	// Joints (see above).
	int get_part_count() const;
	// Part p_part's joint node (null if it has none: no shape).
	Node3D *get_part_node(int p_part) const;
	int find_part(const String &p_name) const;
	// Where part p_part is now (its space -> the body's own space), and its
	// pivot's frame (its parent where it is now, then the pivot: the space
	// its joint turns it in).
	Transform3D get_part_transform(int p_part);
	Transform3D get_part_frame(int p_part);
	// Every joint's transform: position (3), rotation (quaternion, 4) and
	// scale (3) a part, for sending a pose to other players; set_part_pose() puts one
	// back, blend_part_pose() moves the joints p_weight of the way to one.
	PackedFloat32Array get_part_pose() const;
	void set_part_pose(const PackedFloat32Array &p_pose);
	void blend_part_pose(const PackedFloat32Array &p_pose, double p_weight);
	// Every joint back to rest.
	void reset_part_pose();
	// The shape's centre of mass is its solid's centroid (off: center_of_mass).
	void set_auto_center_of_mass(bool p_value);
	bool is_auto_center_of_mass() const { return auto_center_of_mass; }
	// Which part brushes edit: -1 = whichever the brush is on (adding: the
	// part most solid at its centre; the rest: every part it reaches), or
	// that one only.
	void set_edit_part(int p_value) { edit_part = p_value; }
	int get_edit_part() const { return edit_part; }
	// >= 0: brushes don't sculpt, they move what they're on into this part
	// (DensityShape::assign_to_part()): cutting a model into parts.
	void set_assign_part(int p_value) { assign_part = p_value; }
	int get_assign_part() const { return assign_part; }
	// A shape's mass, bounce and friction come from its materials (stone
	// heavy, sponge bouncy...: DensityShape.get_mass()); off: the properties.
	void set_auto_material_properties(bool p_value);
	bool is_auto_material_properties() const { return auto_material_properties; }
	// Whether raycast_bodies() finds it (brushes, the physics gun). Off for
	// previews.
	void set_pickable(bool p_value) { pickable = p_value; }
	bool is_pickable() const { return pickable; }
	// Drawn tinted like the selected ground (a selected body), or only its
	// part highlighted_part (>= 0: the object editor's current part).
	void set_highlighted(bool p_value) { highlighted = p_value; }
	bool is_highlighted() const { return highlighted; }
	void set_highlighted_part(int p_value) { highlighted_part = p_value; }
	int get_highlighted_part() const { return highlighted_part; }
	// After cutting: the parts no longer joined to the biggest, as shapes in
	// this body's space (this one keeps the biggest). Make bodies of them
	// with this body's transform.
	Array split_disconnected();

	// A mesh model (an entity's imported .glb): its MeshInstance3D nodes
	// (anywhere under the body). With them and no shape, it isn't drawn by
	// the terrain (the meshes draw themselves) and collides through a convex
	// hull round the meshes at rest: a 26-sided one (planes facing the
	// cube's faces, edges and corners), probed by spheres round its surface.
	// Brushes, paint and rays work on the meshes themselves (SculptMesh:
	// vertices move, none are added), posed as their skeleton has them now.
	void set_mesh_instances(const Array &p_nodes);
	Array get_mesh_instances() const;
	Array get_mesh_models() const; // SculptMesh, one a node
	bool is_mesh_model() const { return mesh_mode(); }
	// Every mesh's edits (SculptMesh.get_edits(); null for one not edited),
	// and back (for saving, other players).
	Array get_mesh_edits() const;
	void set_mesh_edits(const Array &p_edits);
	// Goes up with every edit to any of them.
	int64_t get_mesh_version() const;
	// Copies of the meshes as they are (undo), and putting them back.
	Array snapshot_meshes() const;
	void restore_meshes(const Array &p_copies);
	// The hull again now (sculpting does it itself, at most every 100 ms).
	void refresh_mesh_hull();
	// A ball round a mesh model, for its shadow on the ground (the terrain
	// casts shadows of the bodies it draws itself): world centre and radius.
	Vector4 get_shadow_sphere();
	// Its star (MAT_STAR) as one lump (world space) onto r_patches, if it
	// has a grid (SculptTerrain's glow lights).
	void glow_patches(std::vector<GlowPatch> &r_patches);
	// Off: a mesh model collides through its `spheres` instead of a hull
	// (a ball: one sphere, so it rolls smoothly).
	void set_mesh_hull(bool p_value);
	bool get_mesh_hull() const { return mesh_hull; }

	// Sculpting the shape, in world space (as SculptTerrain's brushes). The
	// first edit gives the body its own copy of a shared shape.
	bool apply_brush(const Vector3 &p_center, double p_radius, double p_strength, int p_mode, int p_material = -1);
	// Flatten flattens to this plane (world space) until cleared, as the
	// terrain's (SculptTerrain::set_flatten_plane()); else the surface's at the brush.
	void set_flatten_plane(const Vector3 &p_point, const Vector3 &p_normal) {
		flatten_point = p_point;
		flatten_normal = p_normal.normalized();
		flatten_plane_set = true;
	}
	void clear_flatten_plane() { flatten_plane_set = false; }
	bool paint_color(const Vector3 &p_center, double p_radius, const Color &p_color, double p_opacity, double p_hardness, double p_scatter = 0.0, int p_seed = 0);
	// Paint fill on the shape, in world space (see DensityShape.paint_fill()).
	int paint_fill(const Vector3 &p_center, double p_threshold, int p_material, const Color &p_color, double p_opacity, double p_scatter, int p_seed);
	// Grab and snake hook on the shape, in world space (as
	// SculptTerrain.warp(), one centre): begin_grab(), then warp() each frame.
	void begin_grab();
	bool warp(const Vector3 &p_center, const Vector3 &p_delta, double p_radius, bool p_grab);
	// The same with a centre and delta per symmetry copy (world space).
	bool warp_copies(const PackedVector3Array &p_centers, const PackedVector3Array &p_deltas, double p_radius, bool p_grab);
	// Rotate / scale what's within p_radius of each centre (world space) by its
	// basis (world space), from the shape as begin_grab() kept it.
	bool twist(const PackedVector3Array &p_centers, const Array &p_bases, double p_radius);
	void end_grab();
	// Where a ray first enters the body, or null.
	Variant raycast(const Vector3 &p_from, const Vector3 &p_direction, double p_max_distance);
	// The nearest body (not characters) a ray hits within p_max_distance:
	// {body, position, distance}, or empty.
	static Dictionary raycast_bodies(const Vector3 &p_from, const Vector3 &p_direction, double p_max_distance);
	// How far inside the body a world point is (negative: outside), and the
	// way out there.
	double distance_at(const Vector3 &p_point, Vector3 &r_normal);
	// The same without the normal (cheaper), and the normal alone.
	double density_at(const Vector3 &p_point);
	Vector3 normal_at(const Vector3 &p_point);
	double get_density_at(const Vector3 &p_point);
	// The material (or colour) at a world point of its shape (-1: none).
	int get_material_at(const Vector3 &p_point);
	// Reach of its shape from the centre of mass (for drawing and culling).
	double get_bound_radius();

	// As RigidBody3D's. p_position (apply_impulse / apply_force): where,
	// relative to the body's origin, in global orientation.
	void apply_central_impulse(const Vector3 &p_impulse);
	void apply_impulse(const Vector3 &p_impulse, const Vector3 &p_position = Vector3());
	void apply_torque_impulse(const Vector3 &p_impulse);
	// Forces last for the next physics step only (call every frame to keep pushing).
	void apply_central_force(const Vector3 &p_force);
	void apply_force(const Vector3 &p_force, const Vector3 &p_position = Vector3());
	void apply_torque(const Vector3 &p_torque);
	// Contacts during the last physics step (with the terrain or bodies);
	// a sleeping body keeps the ones it fell asleep with.
	int get_contact_count() const { return (int)contacts.size(); }
	Vector3 get_contact_position(int p_index) const;
	Vector3 get_contact_normal(int p_index) const;
	// The other body, or null for the terrain.
	Object *get_contact_body(int p_index) const;
	bool is_touching_terrain() const;
	// Where the centre of mass is now, in world space.
	Vector3 get_global_center_of_mass() const;

	// The grid it draws (its shape).
	Ref<DensityShape> get_drawn_shape() { return shape; }
	// Its parts' grids (one a part) and where each is now (its space ->
	// the body's own space), the joints read (for drawing).
	const std::vector<Ref<DensityShape>> &posed_parts();
	const std::vector<Transform3D> &posed_transforms() const { return posed; }

	// --- Used by SculptTerrain ---------------------------------------------
	// Every body in the tree (any viewport).
	static std::vector<DensityBody3D *> &all();
	// Advances every body by p_delta seconds.
	static void step_all(SculptTerrain *p_terrain, double p_delta, const Vector3 &p_gravity);
	// Wakes sleeping bodies within reach of an edited box (x and z compared
	// the short way round a world p_world_size wide).
	static void wake_near(const Vector3 &p_min, const Vector3 &p_max, int p_world_size);
	// Moves every body by p_offset (see SculptTerrain.shift_origin()).
	static void shift_all(const Vector3 &p_offset);

protected:
	static void _bind_methods();
	void _notification(int p_what);

	PackedVector4Array spheres;
	double mass = 1.0;
	double bounce = 0.5;
	float glow_boost = 1.0f;
	double friction = 0.5;
	double gravity_scale = 1.0;
	double linear_damp = 0.0;
	double angular_damp = 0.5;
	double rolling_resistance = 1.0;
	Vector3 center_of_mass;
	bool freeze = false;
	bool can_sleep = true;
	bool sleeping = false;
	bool collide_with_bodies = true;
	Vector3 linear_velocity;
	Vector3 angular_velocity;
	bool drawn = false;
	Color color = Color(1, 1, 1);
	int material = -1;

	Ref<DensityShape> shape;
	bool auto_center_of_mass = true;
	bool auto_material_properties = true;
	bool pickable = true;
	bool highlighted = false;
	int highlighted_part = -1;
	int edit_part = -1;
	int assign_part = -1;
	bool own_shape = false;
	bool flatten_plane_set = false;
	Vector3 flatten_point, flatten_normal;
	int64_t shape_version = -1; // the shape's model version, when its mass and probes were made
	uint64_t inertia_ms = 0; // when the probes were last made
	static uint64_t now_ms();
	// The shape's own copy, before the first edit of a shared one.
	void own_copy();

	// Joints (see above): the "Parts" node and each part's joint node (by
	// instance id), made for the shape's parts by sync_parts().
	uint64_t parts_node_id = 0;
	std::vector<uint64_t> part_node_ids;
	std::vector<Ref<DensityShape>> part_shapes; // each part's grid
	std::vector<int> part_parents;
	std::vector<Transform3D> part_pivots;
	const DensityShape *synced_shape = nullptr;
	int64_t synced_version = -1; // the shape's model version then
	// The parts' nodes and grids for the shape as it is now (made, kept,
	// dropped by name); returns whether the parts changed.
	bool sync_parts();
	// The joints' transforms as they were read (identity: rest) and, from
	// them, each part's space -> the body's own space, its inverse and scale.
	std::vector<Transform3D> joints, posed, posed_inverse;
	std::vector<float> posed_scale;
	bool pose_dirty = true; // posed needs working out even if no joint moved
	bool probes_dirty = false; // a joint moved since the probes were placed
	// Reads the joints; returns whether any moved (the probes move with them).
	bool read_joints();
	// Probes from each part's grid where the joints put them (local_offsets),
	// and the posed model's box (its own space).
	void place_probes();
	Vector3 model_lo, model_hi;
	bool has_model_box = false;
	// The shape's density (its own space and units: smooth union of the
	// parts posed), and which part was most solid.
	float grid_density(const Vector3 &p_local, int *r_part = nullptr) const;
	Vector3 grid_normal(const Vector3 &p_local) const;
	// The parts a brush at p_local (own space) of p_radius edits: p_adding
	// ones (building out) only the part most solid there.
	std::vector<int> brush_parts(const Vector3 &p_local, float p_radius, bool p_adding);
	bool stepped = false; // the step state below has been filled in
	Vector3 com_local; // centre of mass in the node's space (unscaled)

	Vector3 force, torque; // for the next step
	std::vector<Contact> contacts;

	// The state a step works on, read from the node's transform at the start
	// and written back at the end.
	Basis rotation; // orthonormal
	double scale = 1.0; // uniform
	Vector3 com; // world
	std::vector<Vector3> local_offsets; // sphere centres relative to the centre of mass, scaled, body space
	std::vector<float> local_radii; // scaled
	// The spheres in up to 8 groups (by octant round the centre of mass,
	// stored together): a group whose bounding sphere is clear of the
	// ground is skipped with one density lookup.
	struct SphereGroup {
		Vector3 center; // relative to the centre of mass, scaled, body space
		float radius = 0.0f;
		int begin = 0, end = 0;
	};
	std::vector<SphereGroup> groups;
	std::vector<Vector3> world_centers;
	std::vector<float> world_radii;
	float bound = 0.0f; // reach from the centre of mass
	float smallest = 1.0f; // smallest sphere radius
	Basis inverse_inertia_local; // about the centre of mass, scaled
	bool inertia_dirty = true;
	// A capsule (DensityCharacter3D): other bodies' distances to it are worked
	// out from it exactly (capsule_radius > 0), not from its spheres, of which
	// a big one has thousands. Its axis, node space.
	double capsule_radius = 0.0;
	Vector3 capsule_a, capsule_b;
	Transform3D written; // what the last step set, to spot teleports
	bool has_written = false;
	double still_time = 0.0;
	// Bodies touching each other sleep together, as an island, once every
	// one of them has been still for SLEEP_TIME; waking one wakes them all.
	// A sleeping body's island (0: none, or awake).
	uint64_t island = 0;
	static uint64_t next_island;
	// Puts the still islands of p_bodies to sleep (after a step).
	static void sleep_islands(const std::vector<DensityBody3D *> &p_bodies);
	// Within step_all(): this body moves every sub_stride substeps (0: not
	// at all), and has been moved up to the end of substep sub_last - 1.
	int sub_stride = 0, sub_last = 0;
	// step_all()'s simulation detail: physics frames since this body was
	// last stepped (it's stepped every 1, 2, 4 or 8 by its distance).
	int lod_frames = 0;
	// One step of these bodies by p_delta seconds (they collide with each
	// other and the terrain).
	static void step_group(SculptTerrain *p_terrain, std::vector<DensityBody3D *> &r_bodies, double p_delta, const Vector3 &p_gravity);

	// Mesh models (see set_mesh_instances()).
	std::vector<uint64_t> mesh_node_ids;
	std::vector<Ref<SculptMesh>> meshes;
	bool mesh_mode() const { return shape.is_null() && !meshes.empty(); }
	bool mesh_hull = true;
	bool hull_mode() const { return mesh_mode() && mesh_hull; }
	// Collides as a solid of its own (a grid, or a mesh's hull): many small
	// probes on its skin, and others' probes ask its distance.
	bool solid_model() const { return shape.is_valid() || hull_mode(); }
	// The hull: a plane facing each of dop_normals() this far out (node space).
	std::vector<float> dop_offsets;
	Vector3 dop_center;
	int64_t dop_version = -1; // get_mesh_version() when it was made
	bool mesh_commit_due = false;
	MeshInstance3D *mesh_node(int p_index) const;
	Skeleton3D *model_skeleton() const;
	// p_index's skin matrices (its skeleton's pose now, or at rest).
	std::vector<Transform3D> mesh_skin(int p_index, bool p_rest) const;
	void build_dop();
	// How far outside the hull a node-space point is (negative: inside), and
	// the plane's normal that says so.
	float dop_distance(const Vector3 &p_local, Vector3 *r_normal = nullptr) const;
	// A world point into mesh p_index's own space, and how big a unit there is in the world.
	bool mesh_space(int p_index, Transform3D &r_to_mesh, Transform3D &r_from_mesh, float &r_scale) const;
	// After an edit: drawn at the next frame, the hull renewed within 100 ms.
	void mesh_edited();
	bool mesh_brush(const Vector3 &p_center, double p_radius, double p_strength, int p_mode, int p_material);
	bool mesh_paint(const Vector3 &p_center, double p_radius, const Color &p_color, double p_opacity, double p_hardness, double p_scatter, int p_seed);
	int mesh_fill(const Vector3 &p_center, double p_threshold, const Color &p_color, double p_opacity, double p_scatter, int p_seed, int p_layer = -1);
	bool mesh_warp(const PackedVector3Array &p_centers, const PackedVector3Array &p_deltas, double p_radius, bool p_grab);
	bool mesh_twist(const PackedVector3Array &p_centers, const Array &p_bases, double p_radius);
	Variant mesh_raycast(const Vector3 &p_from, const Vector3 &p_direction, double p_max_distance);

	bool dynamic() const { return !freeze; }
	bool moving() const { return !freeze && !sleeping; }
	void wake();
	Basis inverse_inertia_world() const;
	void update_inertia();
	// Groups the sphere offsets by octant and measures their reach.
	void finish_offsets();
	// A world point in the body's own space (from the step state).
	Vector3 to_local(const Vector3 &p_point) const;
	// Reads the node's transform into the step state (p_teleports: a
	// transform that isn't what the last step wrote wakes it).
	void begin_step(bool p_teleports = true);
	bool shape_changed() const;
	void place_spheres();
	void end_step(double p_delta);
	void integrate(double p_h, const Vector3 &p_gravity);
	void collide_terrain(SculptTerrain *p_terrain, double p_rest_speed);
	void add_contact(const Vector3 &p_position, const Vector3 &p_normal, uint64_t p_body, int p_sphere);
	// How far inside the capsule (capsule_radius) a world point is, and the way out.
	double capsule_inside(const Vector3 &p_point, Vector3 &r_normal) const;
	// Velocity of a world point moving with the body.
	Vector3 point_velocity(const Vector3 &p_point) const;
	void push(const Vector3 &p_impulse, const Vector3 &p_point);
	// An impulse's effect on the velocity along p_dir at p_point, per unit.
	double response(const Vector3 &p_point, const Vector3 &p_dir) const;
	// p_separate: also push them apart (else the caller does it once for
	// many contacts, with separate()).
	static void resolve(DensityBody3D *a, DensityBody3D *b, const Vector3 &p_point, const Vector3 &p_normal, double p_depth,
			double p_rest_speed, int p_sphere_a, int p_sphere_b, bool p_separate = true);
	static void separate(DensityBody3D *a, DensityBody3D *b, const Vector3 &p_normal, double p_depth);
};

// The player: a frozen DensityBody3D shaped like a capsule (spheres along
// its axis, its feet at the origin) with CharacterBody3D's way of moving:
// set `velocity`, call move_and_slide() in _physics_process. It slides
// along the terrain and can stand on (but not be pushed by) other bodies;
// they bounce off it. Walking into one pushes it, as hard as push_strength
// lets it: heavy things barely move, and slow the player down to their pace.
// Its mass goes with its size (the capsule's volume, at the density bodies
// get from their shapes), set whenever the radius or height change.
class DensityCharacter3D : public DensityBody3D {
	GDCLASS(DensityCharacter3D, DensityBody3D)

public:
	DensityCharacter3D();

	void set_radius(double p_value);
	double get_radius() const { return radius; }
	void set_height(double p_value);
	double get_height() const { return height; }
	void set_velocity(const Vector3 &p_value) { velocity = p_value; }
	Vector3 get_velocity() const { return velocity; }
	void set_floor_max_angle(double p_value) { floor_max_angle = p_value; }
	double get_floor_max_angle() const { return floor_max_angle; }
	void set_floor_snap_length(double p_value) { floor_snap_length = p_value; }
	double get_floor_snap_length() const { return floor_snap_length; }
	// Ledges up to this high are stepped onto while walking into them.
	void set_step_height(double p_value) { step_height = std::max(p_value, 0.0); }
	double get_step_height() const { return step_height; }
	// The most it can push with, in its own weights (mass * gravity).
	void set_push_strength(double p_value) { push_strength = std::max(p_value, 0.0); }
	double get_push_strength() const { return push_strength; }

	// Moves by velocity * the physics frame time, pushed out of the ground
	// and sliding along it. Returns whether it touched anything.
	bool move_and_slide();
	bool is_on_floor() const { return on_floor; }
	bool is_on_wall() const { return on_wall; }
	bool is_on_ceiling() const { return on_ceiling; }
	Vector3 get_floor_normal() const { return floor_normal; }

protected:
	static void _bind_methods();

private:
	double radius = 4.0;
	double height = 16.0;
	Vector3 velocity;
	double floor_max_angle = 0.785398;
	double floor_snap_length = 4.0;
	double step_height = 3.0;
	double push_strength = 2.0;
	double standing_height = 0.0; // feet height when last on the floor
	bool on_floor = false, on_wall = false, on_ceiling = false;
	Vector3 floor_normal = Vector3(0, 1, 0);

	void rebuild_spheres();
	// Pushes the near bodies it would walk into this move (from p_feet, over
	// p_dt), as hard as push_strength allows, and slows to what they move at.
	void push_bodies(const Vector3 &p_feet, double p_dt, double p_gravity);
	// The axis points (sphere centres) of the capsule with its feet at p_feet.
	int axis_count() const;
	Vector3 axis_point(const Vector3 &p_feet, int p_index) const;
	// How far the capsule's p_index-th sphere is from the nearest thing it
	// collides with (negative: that deep inside), and the way out.
	// p_bodies: other bodies count only from above (to stand on): those in
	// near_bodies, gathered once per move_and_slide().
	double gap(SculptTerrain *p_terrain, const Vector3 &p_center, double p_radius, bool p_bodies, Vector3 &r_normal) const;
	// How far a sphere (p_center, p_radius) is from body p_body (negative:
	// that deep in), and the way out. A body's density only tells distances
	// up to about 8 of its voxels: a sphere wider than that (a fine-voxel
	// object) is tried as smaller spheres round its inside instead.
	static double body_gap(DensityBody3D *p_body, const Vector3 &p_center, double p_radius, Vector3 &r_normal);
	// The spheres it collides with (offset from the feet, radius); the
	// lowest first. See rebuild_spheres().
	std::vector<Vector4> samples;
	// Well under the ~7.9 voxels the terrain's density tells distances to: its
	// distances understate more the farther out they are, and bigger samples
	// (7 was tried) left a big player standing several voxels above the ground.
	static constexpr double MAX_SAMPLE_RADIUS = 5.0;
	std::vector<DensityBody3D *> near_bodies;
	// The samples in patches (spatially, a few dozen whatever the size): a
	// patch whose bounding sphere the ground can't reach (by the terrain's
	// coarse data, SculptTerrain.clear_distance()) and no near body touches
	// is skipped whole. A big player's samples are mostly far from anything.
	struct Patch {
		Vector3 centre; // from the feet
		double reach = 0.0; // bounding radius of its samples
		int level = 0; // coarse level whose distances cover the reach (-1: always check)
		std::vector<int> members; // samples (small patches) or small patches (big ones)
	};
	// Two tiers: big patches (a fraction of the radius across, a few dozen)
	// hold small ones (~SMALL_PATCH voxels), which hold the samples. A big
	// one clear of the ground skips all of its small ones; on the ground,
	// only the small ones near it check their samples.
	static constexpr double SMALL_PATCH = 12.0;
	std::vector<Patch> patches; // big
	std::vector<Patch> small_patches;
	// Remembered checks (worst_gap()): for each patch (big, then small) and
	// sample, where the feet were and how far they may move before it needs
	// checking again (<= 0: check).
	mutable std::vector<float> patch_margin, sample_margin;
	mutable std::vector<Vector3> patch_feet, sample_feet;
	mutable int64_t remembered_serial = -1;
	void forget_checks();
	void build_patches();
	// The smallest gap() of the capsule's samples at p_feet (and that one's
	// normal), skipping patches that are certainly clear: then it's at least
	// CLEAR_GAP.
	static constexpr double CLEAR_GAP = 0.5;
	double worst_gap(SculptTerrain *p_terrain, const Vector3 &p_feet, Vector3 &r_normal) const;
};

} // namespace godot
