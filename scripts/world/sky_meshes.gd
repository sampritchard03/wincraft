extends RefCounted
## Meshes that can be things in the sky: planets, moons or suns shaped like
## anything. Each entry of KINDS is one more choice in "The sky shows" /
## "In the sky it looks like" (world_settings.gd SKY_BODIES: the phases'
## list and the Orbits tab's), as [label, id, mesh]:
##   label  what the menu calls it
##   id     a number of its own, 100 or more, never reused (worlds save it)
##   mesh   a model file (res://....glb / .gltf / .tscn / .scn: every
##          mesh in it, as placed), a Mesh resource (.tres / .res / .obj),
##          or a built-in shape: "box", "prism", "torus", "diamond", "sphere"
## To add one: put the model in the project (say res://assets/sky/ring.glb),
## then add a line here: ["Ring world", 105, "res://assets/sky/ring.glb"].
##
## However big the model is, it's shrunk or grown to the body's size; its
## own colors and textures are kept (each surface's albedo), and it's lit
## by the sun it faces (a body that shines glows instead). Its up (the
## model's +Y) starts out of the orbits' map, turned by the body's tilt
## and turn, and it spins round that every mesh_spin seconds (orbits.gd).
## day_cycle.gd draws them, far off in the sky, behind the ground.

const FIRST := 100
const KINDS := [
	["Cube (mesh)", 100, "box"],
	["Pyramid (mesh)", 101, "prism"],
	["Ringed world (mesh)", 102, "torus"],
	["Diamond (mesh)", 103, "diamond"],
	["Frog (mesh)", 104, "res://assets/entities/frog/forg.glb"],
]

const SHADER := preload("res://shaders/sky_mesh.gdshader")

static var _parts := {}  # id -> [[mesh, transform, color, texture]...], fitted to radius 1


static func is_mesh(p_shape: int) -> bool:
	return p_shape >= FIRST


static func _source(p_shape: int) -> String:
	for k in KINDS:
		if int(k[1]) == p_shape:
			return str(k[2])
	return ""


static func _primitive(p_name: String) -> Mesh:
	match p_name:
		"box":
			return BoxMesh.new()
		"prism":
			return PrismMesh.new()
		"torus":
			var t := TorusMesh.new()
			t.inner_radius = 0.6
			t.outer_radius = 1.0
			return t
		"diamond":
			var d := SphereMesh.new()
			d.radial_segments = 4
			d.rings = 1
			return d
		"sphere":
			return SphereMesh.new()
	return null


## The pieces of mesh p_shape: each [mesh, transform (fitted: it all within
## radius 1 of the middle), color, texture or null]. Empty if it can't load.
static func parts(p_shape: int) -> Array:
	if _parts.has(p_shape):
		return _parts[p_shape]
	var found := []  # [mesh, transform]
	var src := _source(p_shape)
	var primitive := _primitive(src)
	if primitive != null:
		found.append([primitive, Transform3D.IDENTITY])
	elif not src.is_empty() and ResourceLoader.exists(src):
		var res = load(src)
		if res is Mesh:
			found.append([res, Transform3D.IDENTITY])
		elif res is PackedScene:
			var node: Node = (res as PackedScene).instantiate()
			_collect(node, Transform3D.IDENTITY, found)
			node.free()
	if found.is_empty():
		push_warning("Sky mesh %d (%s): nothing to draw" % [p_shape, src])
		_parts[p_shape] = []
		return []
	# Fitted: centred, the farthest corner at radius 1.
	var box := AABB()
	var first := true
	for f in found:
		var b: AABB = f[1] * (f[0] as Mesh).get_aabb()
		box = b if first else box.merge(b)
		first = false
	var reach := maxf(box.size.length() * 0.5, 1e-4)
	var fit := Transform3D(Basis.from_scale(Vector3.ONE / reach), -box.get_center() / reach)
	var out := []
	for f in found:
		var mesh: Mesh = f[0]
		for i in mesh.get_surface_count():
			var color := Color.WHITE
			var texture = null
			var m := mesh.surface_get_material(i)
			if m is BaseMaterial3D:
				color = (m as BaseMaterial3D).albedo_color
				texture = (m as BaseMaterial3D).albedo_texture
			out.append([mesh, fit * f[1], color, texture, i])
	_parts[p_shape] = out
	return out


static func _collect(p_node: Node, p_xform: Transform3D, r_found: Array) -> void:
	var xform := p_xform
	if p_node is Node3D:
		xform = p_xform * (p_node as Node3D).transform
	if p_node is MeshInstance3D and (p_node as MeshInstance3D).mesh != null:
		r_found.append([(p_node as MeshInstance3D).mesh, xform])
	for child in p_node.get_children():
		_collect(child, xform, r_found)


## A node drawing mesh p_shape (radius 1; day_cycle.gd places, sizes and
## lights it: set_light()).
static func make(p_shape: int) -> Node3D:
	var root := Node3D.new()
	root.name = "SkyMesh%d" % p_shape
	for p in parts(p_shape):
		var mi := MeshInstance3D.new()
		mi.mesh = p[0]
		mi.transform = p[1]
		mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		mi.extra_cull_margin = 16384.0  # (placed far off each frame)
		var material := ShaderMaterial.new()
		material.shader = SHADER
		material.set_shader_parameter("albedo", p[2])
		material.set_shader_parameter("has_texture", p[3] != null)
		if p[3] != null:
			material.set_shader_parameter("albedo_texture", p[3])
		mi.set_surface_override_material(p[4], material)
		root.add_child(mi)
	return root


## Its light: from p_dir (towards the sun, world), p_color; p_glow 1: it
## shines itself; p_alpha: how much of it shows; p_tint: the body's color.
static func set_light(p_node: Node3D, p_dir: Vector3, p_color: Color, p_glow: float, p_alpha: float, p_tint: Color) -> void:
	for mi in p_node.get_children():
		for i in (mi as MeshInstance3D).get_surface_override_material_count():
			var material = (mi as MeshInstance3D).get_surface_override_material(i)
			if material is ShaderMaterial:
				material.set_shader_parameter("light_dir", p_dir)
				material.set_shader_parameter("light_color", Vector3(p_color.r, p_color.g, p_color.b))
				material.set_shader_parameter("glow", p_glow)
				material.set_shader_parameter("alpha", p_alpha)
				material.set_shader_parameter("tint", p_tint)
