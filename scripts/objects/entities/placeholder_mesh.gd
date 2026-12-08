extends RefCounted
## Placeholder models made in code (for creatures with no .glb yet): balls,
## lumpy balls and spiky ones, coloured with vertex colours (entity.gdshader
## draws those), as ArrayMeshes a creature can take as its model
## (entity.gd load_model(): model_root(...)). Colours are given as seen
## (sRGB) and stored linear, as a .glb's are.


## A ball of p_radius round p_center, its colour p_color; p_rough: how
## lumpy (0 smooth), p_seed: which lumps.
static func ball(p_tool: SurfaceTool, p_center: Vector3, p_radius: float, p_color: Color, p_rough := 0.0, p_seed := 0, p_rings := 8, p_sides := 12) -> void:
	var linear := p_color.srgb_to_linear()
	var rows := []
	for r in p_rings + 1:
		var v := float(r) / p_rings
		var row := []
		for k in p_sides + 1:
			var u := float(k) / p_sides
			var dir := Vector3(sin(v * PI) * cos(u * TAU), cos(v * PI), sin(v * PI) * sin(u * TAU))
			var bump := 1.0
			if p_rough > 0.0:
				bump += p_rough * (sin(dir.x * 5.1 + p_seed) * sin(dir.y * 4.3 + p_seed * 1.7) * sin(dir.z * 4.7 + p_seed * 0.6))
			row.append(p_center + dir * p_radius * bump)
		rows.append(row)
	p_tool.set_color(linear)
	for r in p_rings:
		for k in p_sides:
			var a: Vector3 = rows[r][k]
			var b: Vector3 = rows[r][k + 1]
			var c: Vector3 = rows[r + 1][k + 1]
			var d: Vector3 = rows[r + 1][k]
			_tri(p_tool, a, b, c, p_center)
			_tri(p_tool, a, c, d, p_center)


## A spike from p_from out to p_to, p_width at its root.
static func spike(p_tool: SurfaceTool, p_from: Vector3, p_to: Vector3, p_width: float, p_color: Color) -> void:
	var dir := (p_to - p_from).normalized()
	var side := dir.cross(Vector3.UP if absf(dir.y) < 0.9 else Vector3.RIGHT).normalized() * p_width
	var other := dir.cross(side).normalized() * p_width
	var base := [p_from + side, p_from + other, p_from - side, p_from - other]
	p_tool.set_color(p_color.srgb_to_linear())
	for k in 4:
		_tri(p_tool, base[k], base[(k + 1) % 4], p_to, p_from)


static func _tri(p_tool: SurfaceTool, a: Vector3, b: Vector3, c: Vector3, p_inside: Vector3) -> void:
	var n := (b - a).cross(c - a)
	if n.dot(a - p_inside) > 0.0:  # (Godot: clockwise is the front)
		var t := b
		b = c
		c = t
	p_tool.add_vertex(a)
	p_tool.add_vertex(b)
	p_tool.add_vertex(c)


static func begin() -> SurfaceTool:
	var tool := SurfaceTool.new()
	tool.begin(Mesh.PRIMITIVE_TRIANGLES)
	return tool


static func finish(p_tool: SurfaceTool) -> ArrayMesh:
	p_tool.generate_normals()
	return p_tool.commit()


## A model's root holding p_mesh (one MeshInstance3D, "Body").
static func model_root(p_mesh: Mesh) -> Node3D:
	var root := Node3D.new()
	var mesh := MeshInstance3D.new()
	mesh.name = "Body"
	mesh.mesh = p_mesh
	root.add_child(mesh)
	return root
