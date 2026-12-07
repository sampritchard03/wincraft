extends "res://scripts/objects/entities/entity.gd"
## A chig egg (laid by a chiggin: chiggin.gd). It only warms while a grown
## chiggin sits on it (warm(), each frame it's on it), and hatches a baby
## chig once warmed HATCH_TIME. Left alone, it waits (as long as it takes):
## another grown chiggin may find it and take it on.
##
## Its model is made here (an egg-shaped mesh, speckled, no .glb yet): to
## use a model from Blender, set the scene's `model` and it's used instead.
## It can be picked up (E: carrying.gd) and carried off: away from its
## brooder it goes cold, and its brooder may come looking.

const CHIGGIN := "res://scenes/entities/chiggin.tscn"
## Seconds sat on to hatch.
const HATCH_TIME := 300.0
## Its size: a radius (across), as tall again a third.
const RADIUS := 1.8
const TALL := 1.3
const SHELL := Color(0.96, 0.9, 0.76)
const SPECKLE := Color(0.62, 0.48, 0.32)

var egg_id := ""
var warmth := 0.0  # seconds sat on so far
var sitter: Node3D = null  # the chiggin brooding it
var _warm_until := 0  # (msec: warm() keeps it warm a moment)
var _alone := 0.0  # seconds not sat on


func _enter_tree() -> void:
	add_to_group("chig_eggs")


func _ready() -> void:
	if egg_id == "":
		egg_id = "%d_%d" % [Time.get_ticks_usec(), randi()]
	if model == null and model_root == null:
		model_scale = 1.0
		load_model(make_model())
	else:
		super()


func display_name() -> String:
	return "Chig egg"


## Sat on this frame (a brooding chiggin's).
func warm() -> void:
	_warm_until = Time.get_ticks_msec() + 200


func is_warm() -> bool:
	return Time.get_ticks_msec() < _warm_until


## Whether it's been left alone p_for seconds (no brooder, or it's gone).
func is_alone(p_for: float) -> bool:
	var kept: bool = sitter != null and is_instance_valid(sitter) and sitter.get("brood_egg") == self
	return not kept and _alone > p_for


func _physics_process(p_delta: float) -> void:
	if is_warm():
		_alone = 0.0
		warmth += p_delta
		freeze = false
		sleeping = true  # (held still under its brooder)
		if warmth >= HATCH_TIME:
			hatch()
	else:
		_alone += p_delta


## Hatches: a baby chig where it was, and it's gone.
func hatch() -> Node3D:
	var world := get_tree().get_first_node_in_group("world")
	var scene := load(CHIGGIN) as PackedScene
	if world == null or scene == null:
		return null
	var baby = world.creatures.spawn(scene, global_position + Vector3.UP * 0.5, randf() * TAU)
	baby.make_baby()
	if sitter != null and is_instance_valid(sitter) and sitter.get("brood_egg") == self:
		sitter.brood_egg = null
		sitter.brood_id = ""
		sitter._get_off()
	world._take_out(self)
	queue_free()
	return baby


## What it has of its own to save (creatures.gd).
func own_state() -> Dictionary:
	return {"egg_id": egg_id, "warmth": warmth}


func set_own_state(p_state: Dictionary) -> void:
	egg_id = str(p_state.get("egg_id", egg_id))
	warmth = float(p_state.get("warmth", 0.0))


## An egg-shaped mesh, speckled.
static func make_model() -> Node3D:
	var sphere := SphereMesh.new()
	sphere.radius = RADIUS
	sphere.height = RADIUS * 2.0
	sphere.radial_segments = 24
	sphere.rings = 14
	var arrays := sphere.get_mesh_arrays()
	var vertices: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
	var colors := PackedColorArray()
	colors.resize(vertices.size())
	var rng := RandomNumberGenerator.new()
	rng.seed = 7
	for i in vertices.size():
		var v := vertices[i]
		# (narrower at the top: an egg)
		var up := v.y / RADIUS
		var squeeze := 1.0 - 0.18 * maxf(up, 0.0)
		vertices[i] = Vector3(v.x * squeeze, v.y * TALL + RADIUS * (TALL - 1.0), v.z * squeeze)
		colors[i] = (SPECKLE if rng.randf() < 0.12 else SHELL).srgb_to_linear()
	arrays[Mesh.ARRAY_VERTEX] = vertices
	arrays[Mesh.ARRAY_COLOR] = colors
	arrays[Mesh.ARRAY_TANGENT] = null
	var mesh := ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	var root := Node3D.new()
	var instance := MeshInstance3D.new()
	instance.name = "Egg"
	instance.mesh = mesh
	root.add_child(instance)
	return root
