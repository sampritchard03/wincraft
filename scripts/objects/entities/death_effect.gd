extends Node3D
## A creature killed: a copy of how it looked, decimated away. Its meshes
## lose detail step by step till nothing's left: the entity shader snaps
## their vertices to a grid that grows coarser (entity.gdshader decimate),
## so faces collapse and vanish, and at the end shrinks what's left
## (vanish). It all happens on the GPU (two numbers a mesh a frame), so it
## costs next to nothing however detailed the model is.
##
## (The creature itself is gone at once: this is only its look, left
## where it was for TIME seconds.)

const TIME := 1.1
## The grid, from this fine to this coarse (of the model's size), growing
## geometrically (each step a like change: detail goes evenly).
const FROM := 0.02
const TO := 0.7
const STEPS := 9  # (snapped: it loses detail in steps, not smoothly)

var _meshes: Array[MeshInstance3D] = []
var _size := 1.0
var _time := 0.0


## Copies p_body's meshes (as they're drawn now) into a new effect under
## p_parent. Null if it has none (an old density kind: drawn by the terrain).
static func from_body(p_body: DensityBody3D, p_parent: Node) -> Node3D:
	if not p_body.is_mesh_model():
		return null
	var effect = (load("res://scripts/objects/entities/death_effect.gd") as GDScript).new()
	effect.name = "DeathEffect"
	p_parent.add_child(effect)
	effect.global_transform = p_body.global_transform
	var inverse := p_body.global_transform.affine_inverse()
	var size := 0.0
	for instance: MeshInstance3D in p_body.get_mesh_instances():
		if instance.mesh == null:
			continue
		var copy := MeshInstance3D.new()
		copy.mesh = instance.mesh
		copy.material_override = instance.material_override
		copy.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		copy.transform = inverse * instance.global_transform
		effect.add_child(copy)
		effect._meshes.append(copy)
		var box := instance.mesh.get_aabb()
		size = maxf(size, maxf(box.size.x, maxf(box.size.y, box.size.z)))
	if effect._meshes.is_empty():
		effect.queue_free()
		return null
	effect._size = maxf(size, 1e-3)
	return effect


func _process(p_delta: float) -> void:
	_time += p_delta
	var t := clampf(_time / TIME, 0.0, 1.0)
	var stepped := floorf(t * STEPS) / STEPS
	var cell := _size * FROM * pow(TO / FROM, stepped)
	var vanish := smoothstep(0.75, 1.0, t)
	for mesh in _meshes:
		mesh.set_instance_shader_parameter("decimate", cell)
		mesh.set_instance_shader_parameter("vanish", vanish)
		mesh.set_instance_shader_parameter("highlight", 0.0)
	if _time >= TIME:
		queue_free()
