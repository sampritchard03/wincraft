#pragma once

#include <godot_cpp/classes/array_mesh.hpp>
#include <godot_cpp/classes/mesh.hpp>
#include <godot_cpp/classes/ref_counted.hpp>
#include <godot_cpp/variant/array.hpp>
#include <godot_cpp/variant/basis.hpp>
#include <godot_cpp/variant/color.hpp>
#include <godot_cpp/variant/dictionary.hpp>
#include <godot_cpp/variant/transform3d.hpp>

#include <cstdint>
#include <vector>

namespace godot {

// A model's mesh, sculpted the way Blender sculpts without dynamic topology:
// its vertices move, nothing is added or taken away. An entity's model
// (an imported .glb, see DensityBody3D::set_mesh_instances()) has one per
// MeshInstance3D. Everything here is in that MeshInstance3D's own space.
//
// Rest and posed: the vertices as the file has them (rest) are what's
// stored and edited; with a skin, each is drawn moved by its bones
// (posed: set_pose()). Brushes and rays work on what's drawn (posed), and
// a brush's move is taken back through the vertex's bones into rest, so
// what you sculpt on a crouching frog is where it is when it stands.
//
// Vertices at the same place (split for flat shading or colour seams) move
// together: brushes work on points, each the vertices at one place. Their
// normals are worked out again as they move, smoothed across the vertices
// the file smoothed (the same normal there) and kept apart at its hard edges.
//
// Painting is per face: each triangle is one colour, or one block (drawn
// with the block's texture, projected in rest space so it stays put on the
// model as it moves: entity.gdshader). A face never painted shows the
// file's vertex colours. The output mesh shares vertices between faces as
// the file does: a face's paint is on its lead corner, read flat (see
// commit()).
//
// Edits are written into an ArrayMesh of its own (get_output_mesh(), made
// at the first edit: until then it shares the file's) by commit().
class SculptMesh : public RefCounted {
	GDCLASS(SculptMesh, RefCounted)

public:
	// Reads p_mesh's triangle surfaces. Returns false if it has none.
	bool set_mesh(const Ref<Mesh> &p_mesh);
	Ref<Mesh> get_source_mesh() const { return source; }
	// The mesh with the edits in (null until the first edit: draw the source).
	Ref<ArrayMesh> get_output_mesh() const { return output; }
	bool is_edited() const { return edited; }
	// Goes up with every edit (for saving and sending what changed).
	int64_t get_version() const { return version; }
	int get_vertex_count() const { return (int)rest.size(); }

	// The edits as data (for saving, and other players): every vertex's rest
	// position and colour and every face's paint, packed and compressed. set_edits() puts them back
	// on a mesh read from the same file (false if they don't fit it).
	Dictionary get_edits() const;
	bool set_edits(const Dictionary &p_edits);
	// A copy (undo keeps these).
	Ref<SculptMesh> duplicate_mesh() const;
	// Takes p_from's vertices and colours (a copy of the same mesh: undo).
	void copy_state_from(const Ref<SculptMesh> &p_from);

	// --- Used by DensityBody3D (MeshInstance3D space) -------------------------
	// The skin's matrices (each bind's bone pose times its bind pose), or
	// none (not skinned). Posed positions are worked out again when they change.
	void set_pose(const std::vector<Transform3D> &p_skin);
	bool is_skinned() const { return bones_per_vertex > 0; }
	// The points posed by p_skin (none: at rest), leaving its own pose be
	// (the collision hull: the skeleton at rest).
	void rest_posed(const std::vector<Transform3D> &p_skin, std::vector<Vector3> &r_points) const;
	// Posed bounds.
	void posed_bounds(Vector3 &r_lo, Vector3 &r_hi);
	// Where a ray first meets the surface (posed): its distance, or -1.
	double raycast(const Vector3 &p_from, const Vector3 &p_dir, double p_max) ;
	// SculptTerrain's brush modes (sculpt_terrain.h BrushMode). p_strength:
	// how far (this space's units) a dab moves the surface, at most.
	bool brush(const Vector3 &p_center, double p_radius, double p_strength, int p_mode,
			bool p_plane_set, const Vector3 &p_plane_point, const Vector3 &p_plane_normal, const Color &p_color);
	// Paints the faces the brush reaches (p_color linear) a colour, blending
	// by its weight there.
	bool paint(const Vector3 &p_center, double p_radius, const Color &p_color, double p_opacity, double p_hardness, double p_scatter, int p_seed);
	// Makes the faces the brush reaches block p_layer (render_layer()),
	// p_color (linear) its average colour.
	bool paint_block(const Vector3 &p_center, double p_radius, int p_layer, const Color &p_color);
	// Fills the connected faces like the one at p_center (the same block, or
	// colours within p_threshold of its colour) with p_color, or with block
	// p_layer (>= 0; p_color its average). Returns how many faces changed.
	int fill(const Vector3 &p_center, double p_threshold, const Color &p_color, double p_opacity, double p_scatter, int p_seed, int p_layer);
	// The paint of the face nearest p_point (posed): a block's material id
	// (its render layer), else its colour's (SculptTerrain::color_to_material()),
	// and how far that face is (r_distance). -1: no faces.
	int material_near(const Vector3 &p_point, float &r_distance);
	void begin_grab();
	// Grab (p_grab: each delta from where the grab began, centres there) or
	// snake hook (a step: centres where it is now).
	bool warp(const std::vector<Vector3> &p_centers, const std::vector<Vector3> &p_deltas, double p_radius, bool p_grab);
	bool twist(const std::vector<Vector3> &p_centers, const std::vector<Basis> &p_bases, double p_radius);
	void end_grab();
	// Writes the edits into the output mesh (once a frame at most is plenty).
	// Returns whether there was anything to write.
	bool commit();
	// The mesh as the file has it (its vertices, normals and vertex colours
	// as sculpted, no face paint): what a .glb is saved with.
	Ref<ArrayMesh> make_export_mesh() const;
	// Its face paint, to keep beside its .glb (entity.gd): each face's
	// middle (rest) and paint; {} if none is painted. set_face_paint() puts
	// it on, each face taking the nearest saved face's (so it fits a mesh
	// changed a little in Blender since); it isn't counted as an edit.
	// Returns how many faces took paint.
	Dictionary get_face_paint() const;
	int set_face_paint(const Dictionary &p_paint);
	bool needs_commit() const { return dirty; }
	// Layer's height (world voxels, brush_options()) in this space's units.
	void set_layer_scale(float p_value) { layer_scale = p_value; }

protected:
	static void _bind_methods();

private:
	Ref<Mesh> source;
	Ref<ArrayMesh> output;
	struct Surface {
		int first_vertex = 0, vertex_count = 0;
		int first_triangle = 0, triangle_count = 0;
		Array arrays; // the file's, as a template for the rest
		Ref<Material> material;
		String name;
		uint64_t flags = 0;
	};
	std::vector<Surface> surfaces;
	// Per vertex.
	std::vector<Vector3> rest, rest_normals;
	std::vector<Color> colors;
	std::vector<int> point_of;
	std::vector<int> vertex_group; // the first vertex at its point the file smooths it with
	std::vector<int> bones; // bones_per_vertex each
	std::vector<float> weights;
	int bones_per_vertex = 0;
	// Per point (vertices at one place).
	std::vector<Vector3> point_rest;
	std::vector<Vector3> point_normals; // its triangles' (rest)
	std::vector<int> point_first; // a vertex of it (its skin)
	std::vector<int> point_vertex_start, point_vertex_list; // its vertices
	std::vector<int> neighbour_start, neighbour_list; // points joined by an edge
	std::vector<int> point_tri_start, point_tri_list; // its triangles
	// Triangles (vertex indices, 3 each) and as points.
	std::vector<int> triangles;
	std::vector<int> face_neighbour_start, face_neighbour_list; // sharing an edge
	// Face paint: FACE_UNPAINTED (the file's vertex colours), FACE_COLOR
	// (face_colors'), or a block's render layer.
	enum { FACE_UNPAINTED = -2, FACE_COLOR = -1 };
	std::vector<int8_t> face_blocks;
	std::vector<Color> face_colors; // linear; a block's average, unpainted: its vertices'
	Vector3 face_normal(int t) const; // (rest, area weighted)
	// The point of face t nearest p (posed).
	Vector3 face_nearest(int t, const Vector3 &p) const;
	void reset_faces();

	// Posing.
	std::vector<Transform3D> skin;
	std::vector<Vector3> posed; // per point
	std::vector<Basis> point_skin; // per point: rest -> posed (its basis)
	bool posed_valid = false;
	void update_posed();
	void pose_point(int p);
	float layer_scale = 1.0f;
	// A move in posed space into rest space at point p.
	Vector3 to_rest(int p, const Vector3 &p_move) const;
	Vector3 posed_normal(int p) const;

	bool edited = false;
	bool dirty = false;
	int64_t version = 0;
	// The grab's starting points (posed) and rest.
	std::vector<Vector3> grab_posed, grab_rest;
	// Layer: where the points were when the stroke began.
	std::vector<Vector3> layer_rest;
	uint32_t layer_serial = 0xffffffffu;
	// Paint, as the terrain's: within a stroke going over a face again
	// doesn't build past the opacity (each face blends from its colour when
	// the stroke reached it, by the most the brush has covered it).
	std::vector<uint8_t> paint_cover;
	std::vector<Color> paint_from;
	uint32_t paint_serial = 0xffffffffu;
	// A face's paint colour (p_color linear), varied by p_scatter as the
	// terrain varies a point's (SculptTerrain::scatter_color(), in sRGB).
	static Color scatter_face(const Color &p_color, double p_scatter, int p_face, int p_seed);

	void build_topology();
	// Rest normals again for the points p_points touch (and their neighbours).
	void renormal(const std::vector<int> &p_points);
	void moved(const std::vector<int> &p_points);
	void begin_edit();
};

} // namespace godot
