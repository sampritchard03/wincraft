extends Node3D
## A body bent along a chain of points (head first: the big worm's, a night
## worm's): one mesh for all of it, skinned to a chain of bones that pose()
## lays along the points each frame, so it bends as one.
##
## Its mesh: a model's, if one's given (setup_model(): a .glb scene with a
## Skeleton3D whose bones are a chain, the root bone at the head and each
## bone's first child the next one towards the tail; its mesh skinned to
## them; its colours as an entity's, vertex colours: entity.gdshader), else
## a tube made here (setup_tube()). However many bones the model has, they're
## spread evenly along the points, and it's stretched to the points' length
## (its thickness with it).

const Entity := preload("res://scripts/objects/entities/entity.gd")

var skeleton: Skeleton3D = null
var meshes: Array[MeshInstance3D] = []
var _chain := PackedInt32Array()  # the bones, head first
var _rest := []  # each chain bone's global rest (Transform3D, the skeleton's space)
var _rest_length := 1.0  # head to tail, at rest
var _rest_up := Vector3.UP


## From a model (see above): whether it had a chain of bones to bend.
func setup_model(p_scene: PackedScene) -> bool:
	var root := p_scene.instantiate()
	var found := root.find_children("*", "Skeleton3D", true, false)
	if found.is_empty():
		root.free()
		return false
	add_child(root)
	_take_skeleton(found[0])
	return _chain.size() >= 2


## A tube (placeholder): p_count bones p_gap apart along +z from the head,
## each p_radii[k] thick there, coloured p_color (the tail p_tail_color),
## with p_teeth teeth round the head end (a mouth).
func setup_tube(p_count: int, p_gap: float, p_radii: PackedFloat32Array, p_color: Color, p_tail_color: Color, p_teeth := 0) -> void:
	var sk := Skeleton3D.new()
	for k in p_count:
		sk.add_bone("b%d" % k)
		if k > 0:
			sk.set_bone_parent(k, k - 1)
			sk.set_bone_rest(k, Transform3D(Basis(), Vector3(0, 0, p_gap)))
		sk.set_bone_pose(k, sk.get_bone_rest(k))
	add_child(sk)
	var mi := MeshInstance3D.new()
	mi.mesh = _tube_mesh(p_count, p_gap, p_radii, p_color, p_tail_color, p_teeth)
	var skin := Skin.new()
	for k in p_count:
		skin.add_bind(k, Transform3D(Basis(), Vector3(0, 0, -p_gap * k)))
	mi.skin = skin
	sk.add_child(mi)
	mi.skeleton = NodePath("..")
	_take_skeleton(sk)


func _take_skeleton(p_skeleton: Skeleton3D) -> void:
	skeleton = p_skeleton
	skeleton.top_level = true
	skeleton.global_transform = Transform3D()
	# The chain: from the root bone, each one's first child.
	_chain = PackedInt32Array()
	var roots := skeleton.get_parentless_bones()
	var bone := roots[0] if roots.size() > 0 else -1
	while bone >= 0:
		_chain.append(bone)
		var children := skeleton.get_bone_children(bone)
		bone = children[0] if children.size() > 0 else -1
	_rest = []
	for b in _chain:
		_rest.append(skeleton.get_bone_global_rest(b))
	_rest_length = 0.0
	for k in range(1, _rest.size()):
		_rest_length += (_rest[k].origin - _rest[k - 1].origin).length()
	_rest_length = maxf(_rest_length, 1e-4)
	var along: Vector3 = (_rest[_rest.size() - 1].origin - _rest[0].origin).normalized() if _rest.size() > 1 else Vector3.BACK
	_rest_up = Vector3.UP if absf(along.dot(Vector3.UP)) < 0.9 else Vector3.BACK
	meshes.clear()
	for m in skeleton.get_parent().find_children("*", "MeshInstance3D", true, false):
		var mi := m as MeshInstance3D
		mi.material_override = Entity.model_material()
		mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		mi.extra_cull_margin = 16384.0  # (posed anywhere: its own box is at rest)
		meshes.append(mi)


## Its bones laid along p_points (head first), each turned to face along
## them (towards the tail), its up kept near the world's.
func pose(p_points: PackedVector3Array) -> void:
	if skeleton == null or _chain.size() < 2 or p_points.size() < 2:
		return
	var length := 0.0
	for k in range(1, p_points.size()):
		length += p_points[k].distance_to(p_points[k - 1])
	var stretch := length / _rest_length
	var n := _chain.size()
	for i in n:
		var u := float(i) / float(n - 1) * float(p_points.size() - 1)
		var at := _point_at(p_points, u)
		var ahead := _point_at(p_points, minf(u + 0.5, p_points.size() - 1))
		var behind := _point_at(p_points, maxf(u - 0.5, 0.0))
		var dir := (ahead - behind).normalized()
		if dir.length_squared() < 1e-6:
			dir = Vector3.BACK
		var rest: Transform3D = _rest[i]
		var rest_dir: Vector3 = ((_rest[mini(i + 1, n - 1)] as Transform3D).origin - (_rest[maxi(i - 1, 0)] as Transform3D).origin).normalized()
		var from := _frame(rest_dir, _rest_up)
		var to := _frame(dir, Vector3.UP if absf(dir.y) < 0.95 else Vector3.BACK)
		var turned := (to * from.inverse()) * rest.basis
		skeleton.set_bone_global_pose(_chain[i], Transform3D(turned.scaled_local(Vector3.ONE * stretch), at))


static func _frame(p_dir: Vector3, p_up: Vector3) -> Basis:
	var x := p_up.cross(p_dir).normalized()
	var y := p_dir.cross(x).normalized()
	return Basis(x, y, p_dir)


static func _point_at(p_points: PackedVector3Array, p_u: float) -> Vector3:
	var k := clampi(int(floor(p_u)), 0, p_points.size() - 2)
	return p_points[k].lerp(p_points[k + 1], clampf(p_u - k, 0.0, 1.0))


## An instance shader parameter on all of it (entity.gdshader's).
func set_param(p_name: String, p_value) -> void:
	for mi in meshes:
		mi.set_instance_shader_parameter(p_name, p_value)


## The tube: rings along +z (two between each pair of bones, weighted to
## both), capped at each end; vertex colours (linear) from p_color at the
## head to p_tail_color at the tail.
static func _tube_mesh(p_count: int, p_gap: float, p_radii: PackedFloat32Array, p_color: Color, p_tail_color: Color, p_teeth: int) -> ArrayMesh:
	const SIDES := 12
	const STEPS := 3  # rings a bone
	var verts := PackedVector3Array()
	var normals := PackedVector3Array()
	var colors := PackedColorArray()
	var bones := PackedInt32Array()
	var weights := PackedFloat32Array()
	var indices := PackedInt32Array()
	var add := func(p: Vector3, nrm: Vector3, c: Color, b0: int, b1: int, w1: float) -> int:
		verts.append(p)
		normals.append(nrm)
		colors.append(c.srgb_to_linear())
		bones.append_array([b0, b1, 0, 0])
		weights.append_array([1.0 - w1, w1, 0.0, 0.0])
		return verts.size() - 1
	var rings := (p_count - 1) * STEPS + 1
	var ring_start := []
	for r in rings:
		var f := float(r) / STEPS  # (in bones)
		var b0 := mini(int(floor(f)), p_count - 1)
		var b1 := mini(b0 + 1, p_count - 1)
		var w1 := f - b0
		var radius := lerpf(p_radii[b0], p_radii[b1], w1)
		var c := p_color.lerp(p_tail_color, f / maxf(p_count - 1, 1))
		# (a band now and then: segments you can see go)
		if r % STEPS == 0 and r > 0:
			c = c.darkened(0.18)
		ring_start.append(verts.size())
		for s in SIDES:
			var a := float(s) / SIDES * TAU
			var nrm := Vector3(cos(a), sin(a), 0.0)
			add.call(nrm * radius + Vector3(0, 0, f * p_gap), nrm, c, b0, b1, w1)
	for r in rings - 1:
		for s in SIDES:
			var a0: int = ring_start[r] + s
			var a1: int = ring_start[r] + (s + 1) % SIDES
			var c0: int = ring_start[r + 1] + s
			var c1: int = ring_start[r + 1] + (s + 1) % SIDES
			indices.append_array([a0, c0, a1, a1, c0, c1])
	# Caps: the head's (rounded out a little) and the tail's.
	for end in 2:
		var b := 0 if end == 0 else p_count - 1
		var z := 0.0 if end == 0 else (p_count - 1) * p_gap
		var out := -1.0 if end == 0 else 1.0
		var tip: int = add.call(Vector3(0, 0, z + out * p_radii[b] * 0.6), Vector3(0, 0, out), p_color if end == 0 else p_tail_color, b, b, 0.0)
		var start: int = ring_start[0] if end == 0 else ring_start[rings - 1]
		for s in SIDES:
			var a0 := start + s
			var a1 := start + (s + 1) % SIDES
			if end == 0:
				indices.append_array([tip, a0, a1])
			else:
				indices.append_array([tip, a1, a0])
	# Teeth round the mouth (the head end), pointing out of it.
	for t in p_teeth:
		var a := float(t) / p_teeth * TAU
		var ring := Vector3(cos(a), sin(a), 0.0) * p_radii[0] * 0.55
		var base := ring + Vector3(0, 0, -p_radii[0] * 0.35)
		var point := ring * 0.5 + Vector3(0, 0, -p_radii[0] * 1.3)
		var side := Vector3(-sin(a), cos(a), 0.0) * p_radii[0] * 0.14
		var white := Color(0.95, 0.9, 0.8)
		var i0: int = add.call(base - side, ring.normalized(), white, 0, 0, 0.0)
		var i1: int = add.call(base + side, ring.normalized(), white, 0, 0, 0.0)
		var i2: int = add.call(base - ring.normalized() * p_radii[0] * 0.15, -ring.normalized(), white, 0, 0, 0.0)
		var i3: int = add.call(point, Vector3(0, 0, -1), white, 0, 0, 0.0)
		indices.append_array([i0, i1, i3, i1, i2, i3, i2, i0, i3])
	var arrays := []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = verts
	arrays[Mesh.ARRAY_NORMAL] = normals
	arrays[Mesh.ARRAY_COLOR] = colors
	arrays[Mesh.ARRAY_BONES] = bones
	arrays[Mesh.ARRAY_WEIGHTS] = weights
	arrays[Mesh.ARRAY_INDEX] = indices
	var mesh := ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	return mesh
