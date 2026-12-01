extends "res://scripts/objects/physics_object.gd"
## An entity: the physics objects that are more than loose ground (bouncy
## balls, frogs, chiggins...).
##
## Its look is a model: a .glb made in Blender (`model`), its colours the
## mesh's vertex colours, moved by its skeleton and the animations that come
## with it (creature.gd plays them). It's drawn as a mesh, lit as the ground
## is (entity.gdshader). Brushes sculpt it the way Blender sculpts without
## dynamic topology: its vertices move, none are added (DensityBody3D mesh
## models, SculptMesh); paint goes on its vertex colours. It collides
## through a convex hull round the model at rest (DensityBody3D).
##
## Edits are its own, saved with it (get_model_edits()).
##
## An entity with no `model` is the old kind, a density shape of its own
## (parts on joints, finer voxels): kept for creatures that have no .glb
## yet. Ctrl+P on one exports it as a .glb to carry on in Blender.

## The voxel size an old kind's shapes are made at (half the terrain's).
const ENTITY_VOXEL_SIZE := 0.5

## The model (a .glb's scene), and how many voxels one of its units is.
@export var model: PackedScene
@export var model_scale := 1.0

## The model's root (the .glb's scene, "Model"), once loaded.
var model_root: Node3D = null

static var _material: ShaderMaterial = null
var _highlight_shown := false


## The material every entity's meshes are drawn with (world.gd keeps its
## lighting the terrain's).
static func model_material() -> ShaderMaterial:
	if _material == null:
		_material = ShaderMaterial.new()
		_material.shader = load("res://shaders/entity.gdshader")
	return _material


func is_entity() -> bool:
	return true


func get_object_voxel_size() -> float:
	return ENTITY_VOXEL_SIZE if model == null else 1.0


func _ready() -> void:
	if model != null and model_root == null:
		load_model(model.instantiate())


## Makes p_root (a model's scene) its model, in place of any it had.
func load_model(p_root: Node3D) -> void:
	if model_root != null:
		remove_child(model_root)
		model_root.queue_free()
	model_root = p_root
	model_root.name = "Model"
	model_root.scale = Vector3.ONE * model_scale
	add_child(model_root)
	var meshes := model_meshes()
	for mesh: MeshInstance3D in meshes:
		mesh.material_override = model_material()
		mesh.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	drawn = false
	set_mesh_instances(meshes)


## Its model's meshes.
func model_meshes() -> Array:
	if model_root == null:
		return []
	return model_root.find_children("*", "MeshInstance3D", true, false)


## Its model's skeleton (null: none).
func model_skeleton() -> Skeleton3D:
	if model_root == null:
		return null
	var found := model_root.find_children("*", "Skeleton3D", true, false)
	return found[0] if not found.is_empty() else null


## The AnimationPlayer its model came with (null: none).
func model_animator() -> AnimationPlayer:
	if model_root == null:
		return get_node_or_null("AnimationPlayer") as AnimationPlayer
	var found := model_root.find_children("*", "AnimationPlayer", true, false)
	return found[0] if not found.is_empty() else null


## What's been done to its model (saved with it, sent to other players): {}
## if nothing.
func get_model_edits() -> Dictionary:
	if not is_mesh_model() or get_mesh_version() == 0:
		return {}
	return {"meshes": get_mesh_edits()}


func set_model_edits(p_edits: Dictionary) -> void:
	if is_mesh_model() and p_edits.get("meshes") is Array:
		set_mesh_edits(p_edits.meshes)


func _process(_delta: float) -> void:
	# Selected: tinted (its meshes aren't drawn by the terrain, which tints
	# the rest).
	if model_root != null and highlighted != _highlight_shown:
		_highlight_shown = highlighted
		for mesh: MeshInstance3D in model_meshes():
			mesh.set_instance_shader_parameter("highlight", 1.0 if highlighted else 0.0)
