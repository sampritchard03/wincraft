extends RefCounted
## Models as .glb files, for Blender and back (Ctrl+P saves, Ctrl+O loads):
##
##   - A density shape (ground, a plain object, an old density creature)
##     becomes a mesh (its surface, DensityShape.make_mesh_arrays()) with
##     its materials as vertex colours, in voxels (1 unit = 1 voxel). One
##     with parts gets a skeleton, a bone a part (at its pivot, the mesh's
##     part bound to it), and the animations that moved its joints, as
##     bone animations.
##   - An entity's model (entity.gd) is saved as it is now: its meshes as
##     sculpted (its vertices shared as the file had them, its own vertex
##     colours), its skeleton and animations, in its own units. Its face
##     paint (colours and blocks) goes in a file beside it
##     (<name>_paint.res, model_paint.gd), put back on when it's loaded.
##
## A loaded .glb (load_glb()) is the scene Godot makes of it, as an
## imported one would be.

## Baked animations: keys a second.
const BAKE_RATE := 30.0


## p_shape as a model scene: a mesh (skinned to a skeleton if it has
## parts), with p_animator's animations (joints: "Parts/<part>" tracks)
## baked onto the bones. Null if it has no surface.
static func scene_from_shape(p_shape: DensityShape, p_animator: AnimationPlayer = null) -> Node3D:
	var parts := p_shape.get_part_count()
	var root := Node3D.new()
	root.name = "Model"
	var vertices := PackedVector3Array()
	var normals := PackedVector3Array()
	var colors := PackedColorArray()
	var indices := PackedInt32Array()
	var bones := PackedInt32Array()
	var weights := PackedFloat32Array()
	for k in maxi(parts, 1):
		var part: DensityShape = p_shape.get_part_shape(k) if parts > 0 else p_shape
		if part == null:
			continue
		var arrays: Array = part.make_mesh_arrays()
		if arrays.is_empty():
			continue
		var rest: Transform3D = p_shape.get_part_rest_transform(k) if parts > 0 else Transform3D.IDENTITY
		var first := vertices.size()
		for v: Vector3 in arrays[Mesh.ARRAY_VERTEX]:
			vertices.append(rest * v)
		for n: Vector3 in arrays[Mesh.ARRAY_NORMAL]:
			normals.append((rest.basis * n).normalized())
		colors.append_array(arrays[Mesh.ARRAY_COLOR])
		for i: int in arrays[Mesh.ARRAY_INDEX]:
			indices.append(first + i)
		for i in (arrays[Mesh.ARRAY_VERTEX] as PackedVector3Array).size():
			bones.append_array([k, 0, 0, 0])
			weights.append_array([1.0, 0.0, 0.0, 0.0])
	if vertices.is_empty():
		root.free()
		return null
	var arrays := []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = vertices
	arrays[Mesh.ARRAY_NORMAL] = normals
	arrays[Mesh.ARRAY_COLOR] = colors
	arrays[Mesh.ARRAY_INDEX] = indices
	var skinned := parts > 1
	if skinned:
		arrays[Mesh.ARRAY_BONES] = bones
		arrays[Mesh.ARRAY_WEIGHTS] = weights
	var mesh := ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	mesh.surface_set_material(0, vertex_color_material())
	var instance := MeshInstance3D.new()
	instance.name = "Mesh"
	instance.mesh = mesh
	if not skinned:
		root.add_child(instance)
		instance.owner = root
		return root
	# The skeleton: a bone a part, resting at its pivot (in its parent's space).
	var skeleton := Skeleton3D.new()
	skeleton.name = "Skeleton3D"
	root.add_child(skeleton)
	skeleton.owner = root
	for k in parts:
		skeleton.add_bone(p_shape.get_part_name(k))
	var skin := Skin.new()
	for k in parts:
		var parent := p_shape.get_part_parent(k)
		if parent >= 0:
			skeleton.set_bone_parent(k, parent)
		skeleton.set_bone_rest(k, p_shape.get_part_pivot(k))
		skeleton.reset_bone_pose(k)
		skin.add_named_bind(p_shape.get_part_name(k), p_shape.get_part_rest_transform(k).affine_inverse())
	skeleton.add_child(instance)
	instance.owner = root
	instance.skin = skin
	instance.skeleton = NodePath("..")
	if p_animator != null:
		var player := AnimationPlayer.new()
		player.name = "AnimationPlayer"
		var library := AnimationLibrary.new()
		for anim_name in p_animator.get_animation_list():
			library.add_animation(anim_name, _bake(p_animator.get_animation(anim_name), p_shape))
		player.add_animation_library("", library)
		root.add_child(player)
		player.owner = root
	return root


## p_animation's joint tracks ("Parts/<part>": position, rotation, scale
## from rest) as bone tracks ("Skeleton3D:<part>": the bone's pose, pivot
## and joint together), sampled BAKE_RATE times a second.
static func _bake(p_animation: Animation, p_shape: DensityShape) -> Animation:
	var baked := Animation.new()
	baked.length = p_animation.length
	baked.loop_mode = p_animation.loop_mode
	var parts := p_shape.get_part_count()
	var tracks := []
	for k in parts:
		var name := p_shape.get_part_name(k)
		var path := NodePath("Parts/" + name)
		var bone := "Skeleton3D:" + name
		var t := {"pos": p_animation.find_track(path, Animation.TYPE_POSITION_3D),
				"rot": p_animation.find_track(path, Animation.TYPE_ROTATION_3D),
				"scale": p_animation.find_track(path, Animation.TYPE_SCALE_3D)}
		t["out_pos"] = baked.add_track(Animation.TYPE_POSITION_3D)
		baked.track_set_path(t.out_pos, bone)
		t["out_rot"] = baked.add_track(Animation.TYPE_ROTATION_3D)
		baked.track_set_path(t.out_rot, bone)
		t["out_scale"] = baked.add_track(Animation.TYPE_SCALE_3D)
		baked.track_set_path(t.out_scale, bone)
		tracks.append(t)
	var steps := maxi(ceili(p_animation.length * BAKE_RATE), 1)
	for i in steps + 1:
		var time := minf(i / BAKE_RATE, p_animation.length)
		for k in parts:
			var t: Dictionary = tracks[k]
			var position: Vector3 = p_animation.position_track_interpolate(t.pos, time) if t.pos >= 0 else Vector3.ZERO
			var rotation: Quaternion = p_animation.rotation_track_interpolate(t.rot, time) if t.rot >= 0 else Quaternion.IDENTITY
			var scale: Vector3 = p_animation.scale_track_interpolate(t.scale, time) if t.scale >= 0 else Vector3.ONE
			var joint := Transform3D(Basis(rotation).scaled(scale), position)
			var pose: Transform3D = p_shape.get_part_pivot(k) * joint
			baked.position_track_insert_key(t.out_pos, time, pose.origin)
			baked.rotation_track_insert_key(t.out_rot, time, pose.basis.get_rotation_quaternion())
			baked.scale_track_insert_key(t.out_scale, time, pose.basis.get_scale())
	return baked


## An entity's model as it is now (its sculpted meshes, skeleton and
## animations), a copy to save: under a root of its own, scaled by its
## model_scale, so it comes back as big as it was.
static func scene_from_model(p_body: DensityBody3D) -> Node3D:
	var model: Node3D = p_body.model_root
	var copy := model.duplicate() as Node3D
	copy.transform = Transform3D(Basis.from_scale(Vector3.ONE * p_body.model_scale), Vector3.ZERO)
	# Each mesh as the file has it, sculpted (not as drawn: SculptMesh).
	var instances: Array = p_body.get_mesh_instances()
	var models: Array = p_body.get_mesh_models()
	for k in mini(instances.size(), models.size()):
		var twin := copy.get_node_or_null(model.get_path_to(instances[k])) as MeshInstance3D
		if twin != null:
			twin.mesh = models[k].make_export_mesh()
	for mesh: MeshInstance3D in copy.find_children("*", "MeshInstance3D", true, false):
		mesh.material_override = null
		if mesh.mesh != null:
			mesh.mesh = mesh.mesh.duplicate()
			for s in mesh.mesh.get_surface_count():
				mesh.mesh.surface_set_material(s, vertex_color_material())
	var root := Node3D.new()
	root.name = "Root"
	root.add_child(copy)
	copy.owner = root
	_own(copy, root)
	return root


## Puts p_sources' shape keys (the file's own meshes, in its meshes'
## order) back on the meshes of p_root (scene_from_model(): SculptMesh's
## export has none), each key moving a vertex as far from where it is now
## as it moved it from where the file had it. A mesh whose vertices don't
## match its source's (one for one) is left without.
static func restore_keys(p_root: Node3D, p_sources: Array) -> void:
	var meshes := p_root.find_children("*", "MeshInstance3D", true, false)
	for k in mini(meshes.size(), p_sources.size()):
		var source := p_sources[k] as ArrayMesh
		var instance := meshes[k] as MeshInstance3D
		var now := instance.mesh as ArrayMesh
		if source == null or now == null or source.get_blend_shape_count() == 0 or now.get_surface_count() != source.get_surface_count():
			continue
		var keyed := ArrayMesh.new()
		keyed.blend_shape_mode = Mesh.BLEND_SHAPE_MODE_NORMALIZED
		for i in source.get_blend_shape_count():
			keyed.add_blend_shape(source.get_blend_shape_name(i))
		var ok := true
		for s in now.get_surface_count():
			var arrays := now.surface_get_arrays(s)
			var base := source.surface_get_arrays(s)
			var vertices: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
			var base_vertices: PackedVector3Array = base[Mesh.ARRAY_VERTEX]
			if vertices.size() != base_vertices.size():
				ok = false
				break
			var keys := []
			for key in source.surface_get_blend_shape_arrays(s):
				var target: PackedVector3Array = key[Mesh.ARRAY_VERTEX]
				if source.blend_shape_mode == Mesh.BLEND_SHAPE_MODE_RELATIVE:
					target = target.duplicate()
					for v in target.size():
						target[v] += base_vertices[v]
				var moved := vertices.duplicate()
				for v in mini(moved.size(), target.size()):
					moved[v] += target[v] - base_vertices[v]
				var shape := []
				shape.resize(Mesh.ARRAY_MAX)
				shape[Mesh.ARRAY_VERTEX] = moved
				shape[Mesh.ARRAY_NORMAL] = arrays[Mesh.ARRAY_NORMAL]
				shape[Mesh.ARRAY_TANGENT] = arrays[Mesh.ARRAY_TANGENT]
				keys.append(shape)
			keyed.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays, keys)
			keyed.surface_set_material(s, now.surface_get_material(s))
		if ok:
			instance.mesh = keyed


static func _own(p_node: Node, p_root: Node) -> void:
	for child in p_node.get_children():
		child.owner = p_root
		_own(child, p_root)


## A material showing the vertex colours (what a .glb keeps them with).
static func vertex_color_material() -> StandardMaterial3D:
	var material := StandardMaterial3D.new()
	material.vertex_color_use_as_albedo = true
	material.roughness = 1.0
	return material


## Writes p_root (and what's under it) to a .glb at p_path.
static func save_glb(p_root: Node3D, p_path: String) -> Error:
	var document := GLTFDocument.new()
	var state := GLTFState.new()
	var error := document.append_from_scene(p_root, state)
	if error == OK:
		error = document.write_to_filesystem(state, p_path)
	return error


## The scene a .glb at p_path makes (null if it can't be read).
static func load_glb(p_path: String) -> Node3D:
	var document := GLTFDocument.new()
	var state := GLTFState.new()
	if document.append_from_file(p_path, state) != OK:
		return null
	return document.generate_scene(state) as Node3D
