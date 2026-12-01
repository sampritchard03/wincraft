extends "res://scripts/objects/entities/entity.gd"
## A bouncy ball (F throws one; physics_objects.gd makes and keeps them):
## an entity whose model is a sphere mesh made here (no .glb), coloured
## through its vertices, with a darker band round its middle to show it
## roll. It collides as one sphere, so it rolls smoothly however it's
## sculpted.

## The look it was made with (saved, so a loaded ball is made the same).
var radius := 3.0
var look := Color.WHITE


## Makes it a ball of p_radius in p_color (a block's colour already, for a
## block ball).
func make(p_radius: float, p_color: Color) -> void:
	radius = p_radius
	look = p_color
	model_scale = 1.0
	load_model(make_model(p_radius, p_color))
	spheres = PackedVector4Array([Vector4(0.0, 0.0, 0.0, p_radius)])
	set_mesh_hull(false)


## A sphere mesh of p_radius coloured p_color, banded.
static func make_model(p_radius: float, p_color: Color) -> Node3D:
	var sphere := SphereMesh.new()
	sphere.radius = p_radius
	sphere.height = p_radius * 2.0
	sphere.radial_segments = 48
	sphere.rings = 24
	var arrays := sphere.get_mesh_arrays()
	var vertices: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
	var colors := PackedColorArray()
	colors.resize(vertices.size())
	var main := p_color.srgb_to_linear()
	var band := p_color.darkened(0.35).srgb_to_linear()
	for i in vertices.size():
		colors[i] = band if absf(vertices[i].y) < p_radius * 0.18 else main
	arrays[Mesh.ARRAY_COLOR] = colors
	arrays[Mesh.ARRAY_TANGENT] = null
	var mesh := ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	var root := Node3D.new()
	var instance := MeshInstance3D.new()
	instance.name = "Ball"
	instance.mesh = mesh
	root.add_child(instance)
	return root
