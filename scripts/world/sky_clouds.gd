extends RefCounted
## Clouds in space: nebulae and asteroid fields. Any celestial body of the
## Orbits tab can have one (its "Cloud": orbits.gd's cloud, cloud_radius,
## cloud_color, cloud_tilt, cloud_turn, cloud_spin), of any size, moving
## with it: a water world in a giant blue cloud, a planet with an asteroid
## belt, a sun in a nebula. A body shown as Nothing with a cloud is a cloud
## on its own (it can still orbit, or stand still).
##
## Each entry of KINDS is one more choice in the Orbits tab's "Cloud" list.
## To add one, add a Dictionary here (the game can't load new ones itself:
## they're made here):
##   id      a number of its own, 1 or more, never reused (worlds save it)
##   label   what the menu calls it
##   haze    (optional) a glowing cloud: seen from outside, a soft patch in
##           the sky in the cloud's color; Dictionary of:
##             glow     how bright it is by its own light (0 .. 2)
##             wisps    how patchy (0 smooth .. 1 ragged)
##             edge     how soft its edge is (0 sharp .. 1 all soft)
##   rocks   (optional) pieces round it; Dictionary of:
##             count    how many
##             layout   "belt" (a flat ring), "shell" (a ball's surface) or
##                      "ball" (all through it)
##             width    a belt's breadth (of its radius), or how deep a shell is
##             size     each piece's size (of the cloud's radius), at random
##                      up to twice that
##             piece    "rock", "ice", "crystal", or a model or mesh file
##                      (res://...: its first mesh)
##             color    (optional) the pieces' color (else the cloud's)
##   inside  how the sky looks from inside it (in the cloud's color),
##           Dictionary of (each optional):
##             sky        the sky overhead: the cloud's color times this
##             horizon    the horizon and the haze: the cloud's color times this
##             light      the sunlight, times this (dimmed)
##             light_tint how much the sunlight takes the cloud's color (0 .. 1)
##             ambient    the sky light, times this
##             stars      how much of the stars still show (0 .. 1)
##             fog        how thick the haze is: the ground fades out this
##                        much nearer (0 .. 1)
##             wisps      how much of the cloud's patchiness shows round you
##                        (0 .. 1)
##             depth      how far in (of its radius) the inside's full look
##                        takes over (the edge blends from outside)
## A body's cloud is around you (the sky looks like its inside) while your
## world is within its radius of it. Spawn rules can ask for that too
## (spawner.gd: "around you").

const KINDS := [
	{"id": 1, "label": "Nebula",
		"haze": {"glow": 0.9, "wisps": 0.7, "edge": 0.8},
		"inside": {"sky": 0.55, "horizon": 0.9, "light": 0.7, "light_tint": 0.5, "ambient": 0.8, "stars": 0.35, "fog": 0.35, "wisps": 1.0, "depth": 0.4}},
	{"id": 2, "label": "Deep water haze (underwater)",
		"haze": {"glow": 0.35, "wisps": 0.25, "edge": 0.5},
		"inside": {"sky": 0.35, "horizon": 0.7, "light": 0.45, "light_tint": 0.85, "ambient": 0.6, "stars": 0.0, "fog": 0.8, "wisps": 0.35, "depth": 0.25}},
	{"id": 3, "label": "Dust cloud",
		"haze": {"glow": 0.15, "wisps": 0.9, "edge": 0.6},
		"inside": {"sky": 0.6, "horizon": 0.8, "light": 0.55, "light_tint": 0.6, "ambient": 0.6, "stars": 0.1, "fog": 0.6, "wisps": 0.8, "depth": 0.3}},
	{"id": 10, "label": "Asteroid belt",
		"rocks": {"count": 420, "layout": "belt", "width": 0.18, "size": 0.012, "piece": "rock"}},
	{"id": 11, "label": "Asteroid field (all round)",
		"rocks": {"count": 360, "layout": "ball", "width": 1.0, "size": 0.012, "piece": "rock"},
		"inside": {"stars": 1.0, "fog": 0.0}},
	{"id": 12, "label": "Ice ring",
		"rocks": {"count": 500, "layout": "belt", "width": 0.08, "size": 0.008, "piece": "ice"}},
	{"id": 13, "label": "Crystal shell",
		"rocks": {"count": 300, "layout": "shell", "width": 0.06, "size": 0.012, "piece": "crystal"}},
	{"id": 20, "label": "Nebula with rocks",
		"haze": {"glow": 0.7, "wisps": 0.8, "edge": 0.8},
		"rocks": {"count": 260, "layout": "ball", "width": 1.0, "size": 0.01, "piece": "rock", "color": Color(0.5, 0.46, 0.42)},
		"inside": {"sky": 0.5, "horizon": 0.85, "light": 0.7, "light_tint": 0.5, "ambient": 0.8, "stars": 0.3, "fog": 0.3, "wisps": 1.0, "depth": 0.4}},
]

## What an entry's inside is when it says nothing (no haze: the sky as it
## is; a haze: thick).
const NO_INSIDE := {"sky": 1.0, "horizon": 1.0, "light": 1.0, "light_tint": 0.0, "ambient": 1.0, "stars": 1.0, "fog": 0.0, "wisps": 0.0, "depth": 0.3}

const SHADER := preload("res://shaders/sky_mesh.gdshader")
## Pieces this near (of the distance) or nearer are left out (inside a
## piece's own radius: it'd fill the view).
const NEAREST := 3.0

static var _pieces := {}  # piece -> Mesh


## The menu's choices: [label, id] (0: none).
static func choices() -> Array:
	var out := [["None", 0]]
	for k in KINDS:
		out.append([str(k.label), int(k.id)])
	return out


static func kind(p_id: int) -> Dictionary:
	for k in KINDS:
		if int(k.id) == p_id:
			return k
	return {}


## The inside's look of kind p_id, every key there.
static func inside_of(p_id: int) -> Dictionary:
	var k := kind(p_id)
	var out := NO_INSIDE.duplicate()
	out.merge(k.get("inside", {}), true)
	return out


## The pieces of a rock cloud: for each, [its place (of the cloud's
## radius, in the cloud's own space: a belt flat in x, y), its size (of
## the radius), its own turn (a Basis), its color's shade]. The same every
## time for the same body (p_seed).
static func rock_layout(p_rocks: Dictionary, p_seed: int) -> Array:
	var rng := RandomNumberGenerator.new()
	rng.seed = p_seed
	var out := []
	var width := float(p_rocks.get("width", 0.2))
	var size := float(p_rocks.get("size", 0.01))
	for i in int(p_rocks.get("count", 200)):
		var at := Vector3.ZERO
		match str(p_rocks.get("layout", "belt")):
			"belt":
				var a := rng.randf() * TAU
				var r := 1.0 + rng.randfn(0.0, width * 0.4)
				at = Vector3(cos(a) * r, sin(a) * r, rng.randfn(0.0, width * 0.12))
			"shell":
				at = _on_sphere(rng) * (1.0 - rng.randf() * width)
			_:
				at = _on_sphere(rng) * pow(rng.randf(), 1.0 / 3.0)
		var turn := Basis(_on_sphere(rng), rng.randf() * TAU)
		out.append([at, size * (0.5 + rng.randf() * 1.5), turn, rng.randf_range(0.75, 1.15)])
	return out


static func _on_sphere(p_rng: RandomNumberGenerator) -> Vector3:
	var v := Vector3(p_rng.randfn(), p_rng.randfn(), p_rng.randfn())
	return v.normalized() if v.length() > 1e-6 else Vector3.UP


## A piece's mesh (radius about 1).
static func piece_mesh(p_piece: String) -> Mesh:
	if _pieces.has(p_piece):
		return _pieces[p_piece]
	var mesh: Mesh = null
	match p_piece:
		"rock", "ice":
			mesh = _lumpy(5, 0.35 if p_piece == "rock" else 0.15, 3)
		"crystal":
			var c := CylinderMesh.new()
			c.top_radius = 0.0
			c.bottom_radius = 0.45
			c.height = 2.0
			c.radial_segments = 5
			c.rings = 1
			mesh = c
		_:
			if p_piece.begins_with("res://") and ResourceLoader.exists(p_piece):
				var res = load(p_piece)
				if res is Mesh:
					mesh = res
				elif res is PackedScene:
					var node: Node = (res as PackedScene).instantiate()
					mesh = _first_mesh(node)
					node.free()
	if mesh == null:
		mesh = _lumpy(5, 0.35, 3)
	_pieces[p_piece] = mesh
	return mesh


static func _first_mesh(p_node: Node) -> Mesh:
	if p_node is MeshInstance3D and (p_node as MeshInstance3D).mesh != null:
		return (p_node as MeshInstance3D).mesh
	for child in p_node.get_children():
		var m := _first_mesh(child)
		if m != null:
			return m
	return null


## A lumpy ball: a low sphere, each corner pushed in or out.
static func _lumpy(p_segments: int, p_lumps: float, p_seed: int) -> Mesh:
	var sphere := SphereMesh.new()
	sphere.radial_segments = p_segments + 2
	sphere.rings = p_segments - 1
	var arrays := sphere.get_mesh_arrays()
	var vertices: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
	var noise := FastNoiseLite.new()
	noise.seed = p_seed
	noise.frequency = 1.3
	for i in vertices.size():
		var v := vertices[i].normalized()
		vertices[i] = v * (1.0 + noise.get_noise_3dv(v * 2.0) * p_lumps * 2.0) * Vector3(1.0, 0.8, 0.9)
	arrays[Mesh.ARRAY_VERTEX] = vertices
	arrays[Mesh.ARRAY_NORMAL] = null
	arrays[Mesh.ARRAY_TANGENT] = null
	var st := SurfaceTool.new()
	st.create_from_arrays(arrays)
	st.deindex()
	st.generate_normals()  # (flat: faceted)
	return st.commit()


## A node drawing a rock cloud's pieces (day_cycle.gd places them each frame).
static func make_rocks(p_rocks: Dictionary, p_count: int) -> MultiMeshInstance3D:
	var mm := MultiMesh.new()
	mm.transform_format = MultiMesh.TRANSFORM_3D
	mm.use_colors = true
	mm.mesh = piece_mesh(str(p_rocks.get("piece", "rock")))
	mm.instance_count = p_count
	var node := MultiMeshInstance3D.new()
	node.multimesh = mm
	node.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	node.extra_cull_margin = 16384.0
	var material := ShaderMaterial.new()
	material.shader = SHADER
	material.set_shader_parameter("instance_colors", true)
	node.material_override = material
	return node


## The color of a piece kind (times the cloud's, or its own).
static func piece_color(p_rocks: Dictionary, p_cloud_color: Color) -> Color:
	if p_rocks.get("color") is Color:
		return p_rocks.color
	match str(p_rocks.get("piece", "rock")):
		"ice":
			return p_cloud_color.lerp(Color(0.85, 0.93, 1.0), 0.6)
		"crystal":
			return p_cloud_color.lerp(Color(0.7, 0.9, 1.0), 0.3)
	return p_cloud_color.lerp(Color(0.45, 0.42, 0.38), 0.7)
