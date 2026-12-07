#pragma once

#include "voxel_world.h"

#include <godot_cpp/classes/resource.hpp>
#include <godot_cpp/variant/array.hpp>
#include <godot_cpp/variant/basis.hpp>
#include <godot_cpp/variant/color.hpp>
#include <godot_cpp/variant/dictionary.hpp>
#include <godot_cpp/variant/packed_byte_array.hpp>
#include <godot_cpp/variant/packed_color_array.hpp>
#include <godot_cpp/variant/packed_int32_array.hpp>
#include <godot_cpp/variant/packed_string_array.hpp>
#include <godot_cpp/variant/packed_vector3_array.hpp>
#include <godot_cpp/variant/transform3d.hpp>
#include <godot_cpp/variant/vector4.hpp>

#include <algorithm>
#include <cstdint>
#include <mutex>
#include <type_traits>
#include <vector>

namespace godot {

// sculpt_terrain.cpp's distance repair, for grids too (x fastest, then y, z).
void density_redistance(std::vector<float> &r_values, const Vector3i &p_size);
// Points that became solid (p_needs) with no ground next to them take the
// material of the nearest that has one, through solid points (sculpt_terrain.cpp).
void density_spread_materials(const Vector3i &p_size, const std::vector<float> &p_after, const std::vector<uint8_t> &p_needs, std::vector<MaterialId> &r_materials);
// The smooth union of two densities (world or body units, > 0 inside): their
// max, rounded off within p_k of where they meet, so parts that touch join
// without a crease. The terrain's body shader uses the same (smooth_union()).
inline float density_smooth_union(float p_a, float p_b, float p_k) {
	if (p_k <= 0.0f) {
		return std::max(p_a, p_b);
	}
	const float h = std::clamp(0.5f + 0.5f * (p_a - p_b) / p_k, 0.0f, 1.0f);
	return p_b + (p_a - p_b) * h + p_k * h * (1.0f - h);
}

// A small density grid that moves with a DensityBody3D: the body's shape,
// drawn by the terrain's raymarcher and sculpted with the same brushes as the
// terrain. Up to MAX_SIZE points a side, voxel_size apart, the first at
// `origin` (in the shape's own space); densities like the terrain's (signed
// distance in voxels of the grid, positive inside, clamped to DENSITY_CLAMP).
//
// Parts: a shape can be a model of several rigid parts, a tree of them. Part
// 0 is this grid itself (the root: usually the body). Each other part is a
// grid of its own (a DensityShape) on a joint: its pivot is where its own
// space's origin sits in its parent's space, at rest (pivot transform: part
// space -> parent space). A body animates the joints (DensityBody3D, its
// "Parts/<name>" nodes): each part turned (moved, scaled) about its pivot,
// carrying its children. Nothing is worked out again as they move: the
// grids stay as they are, only their transforms change. Where parts meet
// they're joined by a smooth union (density_smooth_union(), blend_radius).
class DensityShape : public Resource {
	GDCLASS(DensityShape, Resource)

public:
	static constexpr int MAX_SIZE = 64; // the drawing atlas's slot (SculptTerrain::GRID_SLOT)
	// Building past MAX_SIZE points a side makes the voxels coarser (twice
	// as big each time) rather than stopping, up to this voxel size.
	static constexpr double MAX_VOXEL_SIZE = 16.0;
	// The most parts a model has (the root too).
	static constexpr int MAX_PARTS = 16;

	// Saved form: densities as signed bytes (1/16 voxel), materials as
	// 16-bit ids (little endian).
	void set_size(const Vector3i &p_size);
	Vector3i get_size() const { return size; }
	// (The detail, if any, moves and scales with the grid.)
	void set_origin(const Vector3 &p_origin) {
		detail_origin += p_origin - origin;
		origin = p_origin;
	}
	Vector3 get_origin() const { return origin; }
	void set_voxel_size(double p_value) {
		const double k = std::max(p_value, 0.01) / voxel_size;
		detail_origin = origin + (detail_origin - origin) * (float)k;
		detail_voxel_size *= k;
		voxel_size = std::max(p_value, 0.01);
	}
	double get_voxel_size() const { return voxel_size; }
	void set_rest(const PackedByteArray &p_bytes);
	PackedByteArray get_rest() const;
	void set_materials(const PackedByteArray &p_bytes);
	PackedByteArray get_materials() const;
	void set_edited(bool p_value) { edited = p_value; }
	bool is_edited() const { return edited; }

	// --- Parts (see above) --------------------------------------------------
	int get_part_count() const { return 1 + (int)parts.size(); }
	String get_part_name(int p_part) const;
	// Renamed (made a valid node name, unique among the parts); returns the name it got.
	String set_part_name(int p_part, const String &p_name);
	int find_part(const String &p_name) const; // -1: none
	int get_part_parent(int p_part) const; // -1 for the root
	Transform3D get_part_pivot(int p_part) const;
	// A new pivot transform for part p_part, the part (and its children)
	// moving with it.
	void set_part_pivot(int p_part, const Transform3D &p_pivot);
	// The pivot moved to p_point (in its parent's space) with the part staying
	// where it is: its grid and its children's pivots shift the other way.
	void move_part_pivot(int p_part, const Vector3 &p_point);
	// Part p_part's own grid (part 0: this shape).
	Ref<DensityShape> get_part_shape(int p_part) const;
	// Part space -> model (part 0) space, at rest.
	Transform3D get_part_rest_transform(int p_part) const;
	// A new part (an empty grid, p_parent's voxel size) on p_parent, its
	// pivot at p_point (in p_parent's space). Returns its index (-1: too many).
	int add_part(const String &p_name, int p_parent, const Vector3 &p_point);
	// Takes a part away: its solid (unless !p_keep_solid) joins its parent's,
	// its children hang from its parent instead. Indices after it shift down.
	void remove_part(int p_part, bool p_keep_solid = true);
	// How far parts' smooth union reaches (model units).
	void set_blend_radius(double p_value);
	double get_blend_radius() const { return blend_radius; }
	// Changes with any part's every edit (each part's grid has its own
	// get_version() too, for the drawing atlas).
	int64_t get_model_version() const;
	// The whole model at rest as one grid (in this shape's space; cached):
	// for things that take one grid (stamping into the terrain, a far body
	// drawn as one). A shape with no parts gives itself.
	Ref<DensityShape> merged() const;
	bool has_parts() const { return !parts.empty(); }
	// Changes when parts are added, removed, renamed or moved on their joints.
	int64_t get_structure_version() const { return parts_version; }

	// Moves what's within p_radius of p_center (model space) into part
	// p_into from every other part, with the parts posed by p_posed (each
	// part's space -> model space, from DensityBody3D; empty: at rest): what
	// the brush is on joins that part. Returns whether anything moved.
	bool assign_to_part(const Vector3 &p_center, double p_radius, int p_into, const std::vector<Transform3D> &p_posed);
	// Each part's density (model units) at a model point, with the parts
	// posed by p_posed; the model's is their smooth union (model_density()).
	float model_density(const Vector3 &p_point, const std::vector<Transform3D> &p_posed, int *r_part = nullptr) const;

	// A ball of p_radius, of p_material (a block, or a color material), with
	// a band of p_stripe_material round its middle (-1: none).
	static Ref<DensityShape> make_sphere(double p_radius, int p_material, int p_stripe_material = -1, double p_voxel_size = 1.0);
	// The shape of a mesh: p_triangles (3 points each, in the shape's space),
	// p_colors (optional) a color per point, which become the materials. A
	// box p_margin beyond them; the voxels grow if that would be over MAX_SIZE a side.
	void bake_mesh(const PackedVector3Array &p_triangles, const PackedColorArray &p_colors, double p_voxel_size, double p_margin);
	// Copy with its own data (its parts' too), to sculpt one body without changing others.
	// Its surface as a triangle mesh (surface nets over its grid, the root
	// part's only: each part is its own shape), in its own space: Mesh
	// arrays (ARRAY_VERTEX, ARRAY_NORMAL, ARRAY_COLOR, ARRAY_INDEX), the
	// colours its materials' (linear, as a model's vertex colours are).
	// Empty if it has no surface.
	Array make_mesh_arrays() const;
	Ref<DensityShape> duplicate_shape() const;
	// A copy sampled again at p_voxel_size (finer or coarser), its parts
	// too, each on a grid trimmed to what it holds. Coarser than asked (twice,
	// again...) if that wouldn't fit in MAX_SIZE points a side.
	Ref<DensityShape> resampled(double p_voxel_size) const;
	// A copy with the side of the plane through p_point facing p_normal (model
	// space) kept and the other side made its mirror image: symmetric across
	// it. A part across the plane is mirrored in place; one on the kept side
	// gets a mirror-image twin on the other (a left leg, a right one); one on
	// the other side goes.
	Ref<DensityShape> mirrored(const Vector3 &p_point, const Vector3 &p_normal) const;
	// Compact form for save files (zstd).
	Dictionary to_dict() const;
	static Ref<DensityShape> from_dict(const Dictionary &p_dict);

	// This grid alone (not its parts), at a point of its space.
	double get_density(const Vector3 &p_local) const;
	Vector3 get_normal(const Vector3 &p_local) const;
	int get_material_at(const Vector3 &p_local) const;
	// How heavy the material at p_local is (a colour 1, stone heavier...).
	double get_material_density_at(const Vector3 &p_local) const;
	// Sculpting this grid, in its space: as SculptTerrain.apply_brush() and
	// paint_color(). Adding near the edge grows the grid (coarser past
	// MAX_SIZE). Returns whether anything changed.
	bool apply_brush(const Vector3 &p_center, double p_radius, double p_strength, int p_mode, int p_material);
	bool paint_color(const Vector3 &p_center, double p_radius, const Color &p_color, double p_opacity, double p_hardness, double p_scatter = 0.0, int p_seed = 0);
	// As SculptTerrain.paint_fill(): the surface connected to p_center
	// colored like it there (the whole grid: no radius). Returns how many
	// points it painted.
	int paint_fill(const Vector3 &p_center, double p_threshold, int p_material, const Color &p_color, double p_opacity, double p_scatter, int p_seed);
	// Grab and snake hook, as SculptTerrain.warp() (a centre per symmetry
	// copy, this grid's space): begin_grab() keeps the grid as it is; each
	// warp() with p_grab moves it by p_deltas (the whole move since then)
	// from that; a snake hook step pulls the current shape along by p_deltas.
	void begin_grab();
	bool warp(const std::vector<Vector3> &p_centers, const std::vector<Vector3> &p_deltas, double p_radius, bool p_grab);
	// Rotate / scale, as SculptTerrain.twist() (between begin_grab() and
	// end_grab(), each call from the grid as it began).
	bool twist(const std::vector<Vector3> &p_centers, const std::vector<Basis> &p_bases, double p_radius);
	void end_grab();
	// How much solid this grid has, in cubic voxels of its space.
	double get_volume() const;
	// What this grid's materials make it (see material_physics()): its mass
	// (a colour ball of radius 3 is about 1.2), and the bounce and friction
	// of its surface (averaged over its skin).
	void physical_properties(double &r_mass, double &r_bounce, double &r_friction) const;
	double get_mass() const;
	// Splits off the parts no longer connected to the biggest one (cutting
	// a body in two): returns them as shapes in the same space, and keeps
	// only the biggest here. Parts under p_min_voxels are just removed. (Not
	// for a model of parts: it returns none.)
	Array split_parts(int p_min_voxels = 4);
	// A convex solid round some points (the hull of them, at least a voxel
	// or so thick), in their own space, of p_material.
	static Ref<DensityShape> make_hull(const PackedVector3Array &p_points, int p_material, double p_voxel_size = 1.0);
	// The shape tool's solid (primitive.h; SculptTerrain.stamp_primitive()),
	// p_size across, centred on the shape's origin; p_thickness > 0: hollow.
	static Ref<DensityShape> make_primitive(int p_kind, const Vector3 &p_size, double p_thickness, int p_material);
	// A shape of simple solids unioned (the most solid wins, with its
	// material), for shapes built by scripts (ShapeBuilder). Each a
	// Dictionary: {"type": 0, "a": centre, "r": Vector3 half-sizes,
	// "material"} an ellipsoid, or {"type": 1, "a", "b", "ra", "rb",
	// "material"} a capsule from a (ra thick) to b (rb thick). Coarser
	// voxels than p_voxel_size if they don't fit in MAX_SIZE points a side.
	static Ref<DensityShape> make_solids(const Array &p_solids, double p_voxel_size = 1.0);
	// Changes with every edit of this grid (the drawing atlas re-uploads).
	int64_t get_version() const { return version; }
	// Its star (MAT_STAR) as one lump, in this shape's space (cached for the
	// version; weight: its volume, in cubic world units).
	const GlowPatch &glow_patch() const;

	// --- For DensityBody3D and SculptTerrain --------------------------------
	// Collision probes of this grid: points just inside the surface, each a
	// sphere (xyz in its space, w radius).
	const std::vector<Vector4> &probes() const;
	// Solid points of this grid: their centroid, and the inertia tensor per
	// unit mass about it (its space).
	void mass_properties(Vector3 &r_centroid, Basis &r_inertia) const;
	// Layers [0, p_layers) of z slices for the atlas: MAX_SIZE * MAX_SIZE
	// RGBA8 texels each (R density + 128, G B material as the clipmap's, see
	// render_bytes(); A unused: RGB8 uploads are over twice as slow, drivers
	// padding every texel).
	void fill_slices(int p_layers, uint8_t *r_texels) const;
	// Replaces the grid (distances are repaired).
	void init_grid(const Vector3i &p_size, const Vector3 &p_origin, double p_voxel_size, std::vector<float> &&p_density, std::vector<MaterialId> &&p_materials);
	// The detail: the same shape at a finer grid than MAX_SIZE allows (ground
	// copied from the terrain, SculptTerrain.selection_to_shape(), is copied
	// voxel for voxel), for what puts it back into the terrain
	// (stamp_shape(), features); drawing it as a body uses the grid above.
	// Only while the shape is as it was made: any edit after drops it.
	void set_detail_grid(const Vector3i &p_size, const Vector3 &p_origin, double p_voxel_size, std::vector<float> &&p_density, std::vector<MaterialId> &&p_materials);
	bool has_detail() const { return !detail_rest.empty() && detail_version == version; }
	// Density (world-sized: times its voxel size) and material at a point of
	// its space: from the detail if it has one, else the grid.
	double get_fine_density(const Vector3 &p_local) const;
	int get_fine_material_at(const Vector3 &p_local) const;
	// The finest grid it has (the detail, or the grid), for features.
	void get_fine_grid(Vector3i &r_size, Vector3 &r_origin, double &r_voxel_size, std::vector<float> &r_density, std::vector<MaterialId> &r_materials) const;
	// Saved (a Dictionary: empty without one).
	void set_detail(const Dictionary &p_detail);
	Dictionary get_detail() const;
	// Trilinear density of this grid at a point of its space, voxels of
	// it (beyond the grid, the edge's value less how far out).
	float sample_local(const Vector3 &p_local) const { return sample_grid(rest, (p_local - origin) / (float)voxel_size); }
	// The grid box (its space), grown by p_margin.
	void get_box(Vector3 &r_lo, Vector3 &r_hi, float p_margin = 0.0f) const;
	// Whether any of it is solid.
	bool is_empty() const;
	// A sphere round its solid (xyz centre in its space, w radius; w < 0:
	// none), cached.
	Vector4 solid_sphere() const;

protected:
	static void _bind_methods();

	// Saved parts (see _bind_methods()).
	void set_part_shapes(const Array &p_shapes);
	Array get_part_shapes() const;
	void set_part_names(const PackedStringArray &p_names);
	PackedStringArray get_part_names() const;
	void set_part_parents(const PackedInt32Array &p_parents);
	PackedInt32Array get_part_parents() const;
	void set_part_pivots(const Array &p_pivots);
	Array get_part_pivots() const;
	void set_root_name(const String &p_name);
	String get_root_name() const { return root_name; }

	// Scripting forms of model_density() and assign_to_part() (at rest, or posed by an Array of Transform3D).
	double _model_density(const Vector3 &p_point, const Array &p_posed) const;
	bool _assign_to_part(const Vector3 &p_center, double p_radius, int p_into, const Array &p_posed);

private:
	// A part beyond the root: its grid and its joint.
	struct Part {
		String name;
		int parent = 0;
		Transform3D pivot; // part space -> parent space, at rest
		Ref<DensityShape> shape;
	};
	std::vector<Part> parts; // part k + 1 is parts[k]
	String root_name = "body";
	double blend_radius = 1.0;
	int64_t parts_version = 0; // parts added, removed, moved, renamed
	void parts_changed();
	// A name for a part like p_name not used by any other (but p_except).
	String unique_part_name(const String &p_name, int p_except) const;
	mutable Ref<DensityShape> merged_cache;
	mutable int64_t merged_version = -1;

	// A collision probe set: MAX_PROBES spread evenly over the skin (solid
	// points next to air, each a sphere as big as its distance to the surface).
	static constexpr int MAX_PROBES = 64;
	static std::vector<Vector4> skin_of(const Vector3i &p_size, const Vector3 &p_origin, double p_voxel_size, const std::vector<float> &p_density);
	static std::vector<Vector4> thin_probes(const std::vector<Vector4> &p_skin);

	Vector3i size;
	Vector3 origin;
	double voxel_size = 1.0;
	std::vector<float> rest; // densities, voxels of the grid
	std::vector<MaterialId> materials;
	bool edited = false;
	int64_t version = 0;
	Vector3i detail_size;
	Vector3 detail_origin;
	double detail_voxel_size = 1.0;
	std::vector<float> detail_rest;
	std::vector<MaterialId> detail_materials;
	int64_t detail_version = -1; // `version` it was made at
	// The grid when a grab began.
	std::vector<float> grab_rest;
	std::vector<MaterialId> grab_materials;
	Vector3 grab_box_lo, grab_box_hi; // what the grab has rewritten so far (shape space)
	bool grab_has_box = false;
	// The snake hook's, kept from step to step while nothing else changes.
	std::vector<Vector3> snake_centers;
	int64_t snake_version = -1;
	mutable GlowPatch glow_cache;
	mutable int64_t glow_version = -1;
	uint32_t paint_serial = 0; // varies paint_color()'s rounding dither between calls
	mutable Vector4 sphere_cache;
	mutable int64_t sphere_version = -1;
	mutable std::mutex probe_mutex;
	mutable std::vector<Vector4> probe_list;
	mutable int64_t probe_version = -1;
	// physical_properties() and mass_properties() of `mass_version` (they
	// read every point: bodies sharing the shape reuse them).
	mutable int64_t mass_version = -1;
	mutable double cached_mass = 0.0, cached_bounce = 0.5, cached_friction = 0.5;
	mutable Vector3 cached_centroid;
	mutable Basis cached_inertia;
	void update_mass_cache() const;
	void physical_properties_now(double &r_mass, double &r_bounce, double &r_friction) const;
	void mass_properties_now(Vector3 &r_centroid, Basis &r_inertia) const;

	// This grid, mirrored across the plane through p_point facing p_normal
	// (its space): the side it faces kept and the other made its image
	// (p_whole false), or all of it reflected (p_whole).
	Ref<DensityShape> mirrored_grid(const Vector3 &p_point, const Vector3 &p_normal, bool p_whole) const;
	// This grid resampled (see resampled()).
	Ref<DensityShape> resampled_grid(double p_voxel_size) const;
	// Joins p_from's solid onto this grid (smooth union, p_smooth in this
	// grid's space), p_from placed by p_from_to_this.
	void join(const DensityShape &p_from, const Transform3D &p_from_to_this, float p_smooth);
	// Copies the grid's own data (not parts) to p_into.
	void copy_grid_to(DensityShape &r_into) const;
	// Where `rest` is solid at or above p_threshold: the box (grid points).
	bool solid_box(float p_threshold, Vector3i &r_lo, Vector3i &r_hi) const;

public:
	// What a brush takes beyond its arguments, in grid units (the body sets
	// them before each apply_brush(): DensityBody3D::apply_brush()).
	struct BrushLocal {
		bool plane_set = false; // Flatten: to this plane (else the surface's at the centre)
		Vector3 plane_point, plane_normal;
		Vector3 clone_offset; // Clone: copies from a point plus this
		Vector3 stroke_direction; // Clay strips: along this
		const std::vector<float> *layer_from = nullptr; // Layer: the grid as the stroke found it
	} brush_local;

private:
	std::vector<float> layer_base;
	uint32_t layer_serial = UINT32_MAX;
	// A brush (apply_brush()'s modes) on one grid of this size: values and
	// materials, centre in grid units. r_lo, r_hi: the points it may have
	// changed. Returns whether anything changed.
	bool brush_grid(std::vector<float> &r_values, std::vector<MaterialId> &r_materials, const Vector3 &p_center, float p_radius, float p_strength, int p_mode, int p_material, Vector3i &r_lo, Vector3i &r_hi);

	size_t count() const { return (size_t)size.x * size.y * size.z; }
	size_t index(int x, int y, int z) const { return ((size_t)z * size.y + y) * size.x + x; }
	// Trilinear density of a grid of this size at a grid position (voxels
	// from the first point), and beyond the grid, the edge's value minus how far out.
	float sample_grid(const std::vector<float> &p_values, const Vector3 &p_grid) const;
	// Makes the grid cover [p_lo, p_hi] (grid points, may be outside it now),
	// as far as MAX_SIZE allows, keeping what's there.
	void grow(Vector3i p_lo, Vector3i p_hi);
	// The grid made to cover exactly old points [p_lo, p_hi] (outside the old
	// grid: air, material extended from its edge).
	void regrid(const Vector3i &p_lo, const Vector3i &p_hi);
	// Drops the air round what it holds (far enough that nothing it draws
	// changes): no detail lost. Returns whether it shrank.
	bool trim();
	// Halves the resolution: voxels twice as big, every other point kept
	// (the grab's saved shape too).
	void coarsen();
	// Makes the grid cover the box [p_lo, p_hi] of its space (p_coarsen:
	// making the voxels coarser if it wouldn't fit in MAX_SIZE; else as far as fits).
	void fit(const Vector3 &p_lo, const Vector3 &p_hi, bool p_coarsen);
	// After an edit of the grid within grid box [p_lo, p_hi]: repairs the
	// distances (as the terrain's commit_edit()) where it can have changed
	// them, the box grown by the clamp. Points the edit changed take the
	// repaired value; the rest keep theirs unless the repair finds the
	// surface nearer, or on their other side.
	void repair(std::vector<float> &r_after, const std::vector<float> &p_before, const Vector3i &p_lo, const Vector3i &p_hi) const;
	void changed();
};

} // namespace godot
