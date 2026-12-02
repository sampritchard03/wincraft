extends Node
## Creatures: frogs, chiggins, and anything else dropped from a scene (a
## DensityBody3D whose scene_file_path is set), in the world beside the
## player (world.gd's camera's parent).
##
## Each is its kind's scene: its model (a .glb, entity.gd) and its
## animations come from there. What's sculpted or painted on one is its own,
## saved with it.
##
## Saved with the world's objects (objects.cfg, beside the balls): each
## creature (where it is, how it's moving, what's been done to its model).

## Where kinds' scenes were before the project's files were tidied into
## folders: saves made then name them so.
const MOVED_SCENES := {
	"res://forg.tscn": "res://scenes/entities/forg.tscn",
	"res://chiggin.tscn": "res://scenes/entities/chiggin.tscn",
}

var world: Node  # world.gd
## Loaded creatures waiting for the world (made in restore_loaded()).
var loaded_creatures: Array = []


func _init(p_world: Node) -> void:
	name = "Creatures"
	world = p_world


## Every creature now in the world.
func all() -> Array[DensityBody3D]:
	var list: Array[DensityBody3D] = []
	for child in world.camera.get_parent().get_children():
		if child is DensityBody3D and not child is DensityCharacter3D and child.scene_file_path != "" \
				and (child.shape != null or child.is_mesh_model()) and not child.is_queued_for_deletion():
			list.append(child)
	return list


## A new creature from p_scene at p_position.
func spawn(p_scene: PackedScene, p_position: Vector3, p_yaw := 0.0) -> DensityBody3D:
	var body := p_scene.instantiate() as DensityBody3D
	world.camera.get_parent().add_child(body)
	body.global_position = p_position
	body.rotation.y = p_yaw
	return body


# --- Saving -------------------------------------------------------------------------

## What to save: {"list": [each creature]}.
func to_save() -> Dictionary:
	var list := []
	for body in all():
		var frozen: bool = body.freeze if body.get_meta("net_sim", true) else body.get_meta("net_frozen", false)
		var entry := {
			"scene": body.scene_file_path,
			"position": body.global_position,
			"rotation": body.global_basis.get_rotation_quaternion(),
			"velocity": body.linear_velocity,
			"spin": body.angular_velocity,
			"frozen": frozen,
		}
		if body.get_meta("spawned", false):
			entry["spawned"] = true  # (spawner.gd: goes again when you're far)
		entry.merge(own_entry(body))
		list.append(entry)
	list.append_array(loaded_creatures)  # (not made yet: kept)
	return {"list": list}


func load_from(p_config: ConfigFile) -> void:
	loaded_creatures = p_config.get_value("creatures", "list", [])
	for entry in loaded_creatures:
		if entry is Dictionary and MOVED_SCENES.has(entry.get("scene", "")):
			entry.scene = MOVED_SCENES[entry.scene]


## Makes the loaded creatures, each at the repeat of the wrapping world
## nearest p_player.
func restore_loaded(p_player: Vector3) -> void:
	var entries := loaded_creatures
	loaded_creatures = []
	for entry in entries:
		if not entry is Dictionary or not ResourceLoader.exists(entry.get("scene", "")):
			continue
		var scene := load(entry.scene) as PackedScene
		if scene == null:
			continue
		var at: Vector3 = entry.get("position", Vector3.ZERO)
		var body := spawn(scene, p_player + world.objects._offset_from(p_player, at))
		body.global_basis = Basis(entry.get("rotation", Quaternion.IDENTITY))
		body.linear_velocity = entry.get("velocity", Vector3.ZERO)
		body.angular_velocity = entry.get("spin", Vector3.ZERO)
		body.freeze = entry.get("frozen", false)
		if entry.get("spawned", false):
			body.set_meta("spawned", true)
		restore_own(body, entry)


## What a creature has of its own (saved with it, or copied with Ctrl+C):
## what's been sculpted and painted on its model (an old density kind: its
## shape, if sculpted).
func own_entry(p_body: DensityBody3D) -> Dictionary:
	var entry := {}
	if p_body.is_mesh_model():
		var edits: Dictionary = p_body.get_model_edits()
		if not edits.is_empty():
			entry["model"] = edits
	elif p_body.shape != null and p_body.shape.is_edited():
		entry["shape"] = p_body.shape.to_dict()
	return entry


## Puts back what own_entry() kept.
func restore_own(p_body: DensityBody3D, p_entry: Dictionary) -> void:
	if p_body.is_mesh_model():
		if p_entry.get("model") is Dictionary:
			p_body.set_model_edits(p_entry.model)
	elif p_entry.get("shape") is Dictionary:
		p_body.shape = DensityShape.from_dict(p_entry.shape)
