extends "res://scripts/objects/physics_object.gd"
## An entity: the physics objects that are more than loose ground (bouncy
## balls, frogs, chiggins...).
##
## Its look is a model: a .glb made in Blender (`model`), its colours the
## mesh's vertex colours, moved by its skeleton and the animations that come
## with it (creature.gd plays them). It's drawn as a mesh, lit as the ground
## is (entity.gdshader). Brushes sculpt it the way Blender sculpts without
## dynamic topology: its vertices move, none are added (DensityBody3D mesh
## models, SculptMesh); paint goes on its faces, a colour or a block each.
## It collides through a convex hull round the model at rest (DensityBody3D).
##
## Edits are its own, saved with it (get_model_edits()). Paint can also come
## with the model: a <name>_paint.res beside its .glb (model_paint.gd) is
## put on as it loads.
##
## An entity with no `model` is the old kind, a density shape of its own
## (parts on joints, finer voxels): kept for creatures that have no .glb
## yet. Ctrl+P on one exports it as a .glb to carry on in Blender.

const ModelPaint := preload("res://scripts/objects/entities/model_paint.gd")

## The voxel size an old kind's shapes are made at (half the terrain's).
const ENTITY_VOXEL_SIZE := 0.5

## The model (a .glb's scene), and how many voxels one of its units is.
@export var model: PackedScene
@export var model_scale := 1.0

## The model's root (the .glb's scene, "Model"), once loaded.
var model_root: Node3D = null

static var _material: ShaderMaterial = null
## Paint files read so far, by path (null: none there).
static var _paints := {}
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
	_apply_model_paint()


## The .glb its model came from ("" if it isn't known).
func model_path() -> String:
	if model != null and model.resource_path != "":
		return model.resource_path
	return get_meta("glb", "")


## The paint file beside a .glb (model_paint.gd), read once (null: none).
static func model_paint(p_glb: String) -> ModelPaint:
	var path := ModelPaint.path_for(p_glb)
	if not _paints.has(path):
		var paint: ModelPaint = null
		if ResourceLoader.exists(path) or FileAccess.file_exists(path):
			paint = ResourceLoader.load(path, "", ResourceLoader.CACHE_MODE_IGNORE) as ModelPaint
		_paints[path] = paint
	return _paints[path]


## Forgets a paint file read before (it's been saved again).
static func forget_model_paint(p_glb: String) -> void:
	_paints.erase(ModelPaint.path_for(p_glb))


## Puts on the paint its model comes with (model_paint.gd), if any: each
## mesh's by its name (or, a model of one mesh, the file's only one).
func _apply_model_paint() -> void:
	var path := model_path()
	if path == "" or not is_mesh_model():
		return
	var paint := model_paint(path)
	if paint == null or paint.meshes.is_empty():
		return
	var instances: Array = get_mesh_instances()
	var models: Array = get_mesh_models()
	for k in mini(instances.size(), models.size()):
		var instance: MeshInstance3D = instances[k]
		var data = paint.meshes.get(String(instance.name))
		if data == null and instances.size() == 1 and paint.meshes.size() == 1:
			data = paint.meshes.values()[0]
		if data is Dictionary and models[k].set_face_paint(data) > 0:
			models[k].commit()
			instance.mesh = models[k].get_output_mesh()


## Its paint, for a paint file beside a .glb of its model (null: none).
func make_model_paint() -> ModelPaint:
	var paint := ModelPaint.new()
	var instances: Array = get_mesh_instances()
	var models: Array = get_mesh_models()
	for k in mini(instances.size(), models.size()):
		var data: Dictionary = models[k].get_face_paint()
		if not data.is_empty():
			paint.meshes[String(instances[k].name)] = data
	return paint if not paint.meshes.is_empty() else null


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
