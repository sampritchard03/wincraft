extends Node
## Survival: carrying things. E on a creature or object small enough
## (MAX_SIZE) picks it up: it's held in front, as the physics gun holds
## one (it still bumps into things), till E again puts it down. Meanwhile:
## - Tab + the mouse turns it;
## - the left button, held, winds up a throw (the longer, the harder, up
##   to CHARGE_TIME) and let go throws it;
## - the right button puts it in the inventory: a "thing" item, named for
##   what it is (a creature's name; a chunk of ground for what it's mostly
##   made of: "spongey thing", "fleshy thing"), its icon a picture of it
##   (item_models.gd render_preview()). In hand, the right button takes it
##   out again to carry, and Q throws it out (world.gd).
##
## A thing kept in the inventory is its saved entry (creatures.gd's or
## physics_objects.gd's entry_of()), made again as it comes out.

const ModelExport := preload("res://scripts/objects/model_export.gd")
const Creatures := preload("res://scripts/objects/entities/creatures.gd")

## The biggest thing that can be picked up: size(), in player heights (a chig's about half).
const MAX_SIZE := 0.6
const CHARGE_TIME := 1.0
## A throw's speed (player heights a second): at no wind-up, and at full.
const THROW_MIN := 1.0
const THROW_MAX := 6.0
const HOLD_PULL := 12.0

var world: Node  # world.gd
var body: DensityBody3D = null
var distance := 0.0
var turned := false
var turn_basis := Basis.IDENTITY
var charge := -1.0  # winding up a throw: 0 .. 1 (-1: not)
var _right_was := false
var _left_was := false


func _init(p_world: Node) -> void:
	name = "Carrying"
	world = p_world


## Whether p_body can be picked up (small enough: size()).
func can_carry(p_body: DensityBody3D) -> bool:
	if p_body != null and is_instance_valid(p_body) and p_body.get("uncarriable") == true:
		return false  # (a big worm: more of it than its head)
	return p_body != null and is_instance_valid(p_body) and not p_body is DensityCharacter3D 			and size(p_body) <= world.player_height * MAX_SIZE


## How big p_body is: half its longest side (a model: as drawn; else its
## bound radius).
func size(p_body: DensityBody3D) -> float:
	if p_body.is_mesh_model():
		var box := AABB()
		var any := false
		for instance: MeshInstance3D in p_body.get_mesh_instances():
			if instance.mesh != null:
				var b := instance.global_transform * instance.mesh.get_aabb()
				box = box.merge(b) if any else b
				any = true
		if any:
			return maxf(box.size.x, maxf(box.size.y, box.size.z)) * 0.5
	return p_body.get_bound_radius()


func pick_up(p_body: DensityBody3D) -> void:
	if body != null:
		put_down()
	body = p_body
	world.network.use(body)
	body.freeze = false
	body.sleeping = false
	body.set_meta("carried", true)
	distance = world.player_height * 0.45 + size(body) * 1.2
	turned = false
	charge = -1.0
	# (the buttons held as it's picked up don't count till they're let go)
	_left_was = true
	_right_was = true


## Lets go of it where it is.
func put_down() -> void:
	if body != null and is_instance_valid(body):
		body.remove_meta("carried")
		body.linear_velocity *= 0.3
	body = null
	charge = -1.0


## Tab + the mouse: turns it (as the physics gun's Tab does).
func turn(p_relative: Vector2) -> void:
	if body == null:
		return
	if not turned:
		turn_basis = body.global_basis.orthonormalized()
		turned = true
	var b: Basis = world.camera.global_basis
	var k: float = world.mouse_sensitivity
	turn_basis = (Basis(b.y, p_relative.x * k) * Basis(b.x, p_relative.y * k) * turn_basis).orthonormalized()


## Each frame in survival while carrying (world.gd _survival_sculpt()):
## p_left / p_right are the buttons held.
func update(p_left: bool, p_right: bool, p_delta: float) -> void:
	if body == null:
		return
	if not is_instance_valid(body) or body.is_queued_for_deletion():
		body = null
		return
	if p_left and not _left_was:
		charge = 0.0
	if charge >= 0.0:
		if p_left:
			charge = minf(charge + p_delta / CHARGE_TIME, 1.0)
		else:
			_throw()
	elif p_right and not _right_was:
		store()
	_left_was = p_left
	_right_was = p_right


## Each physics frame: held where it's carried (pulled there, so it still
## bumps into things), and turned as Tab has it.
func physics_step(p_delta: float) -> void:
	if body == null or not is_instance_valid(body):
		return
	world.network.use(body)
	var camera: Camera3D = world.camera
	var target: Vector3 = camera.global_position + world.aim_dir() * distance
	var away: Vector3 = target - body.global_position
	if away.length() > world.player_height * 3.0:
		put_down()  # (caught on something, and left behind)
		return
	body.sleeping = false
	body.linear_velocity = away * HOLD_PULL + Vector3.UP * world.gravity * body.gravity_scale * p_delta
	if turned:
		var q := (turn_basis * body.global_basis.orthonormalized().inverse()).get_rotation_quaternion()
		if q.w < 0.0:
			q = -q
		var angle := q.get_angle()
		body.angular_velocity = q.get_axis() * angle * 12.0 if angle > 1e-4 else Vector3.ZERO
	else:
		body.angular_velocity *= 0.85


func _throw() -> void:
	var speed: float = lerpf(THROW_MIN, THROW_MAX, maxf(charge, 0.0)) * world.player_height
	var thrown := body
	put_down()
	thrown.linear_velocity = world.aim_dir() * speed + Vector3.UP * world.player_height * 0.5
	world._swing = 1.0


## What it's called: a creature's name; a model's file; a chunk of ground
## for what it's mostly made of.
func thing_name(p_body: DensityBody3D) -> String:
	if p_body.has_method("display_name"):
		return p_body.display_name()
	if p_body.scene_file_path != "":
		var kind := Creatures.kind_of(p_body.scene_file_path)
		if not kind.is_empty():
			return str(kind.name)
	var kind_name: String = world.objects.kind_of(p_body)
	if kind_name == "ball":
		return "Ball"
	if kind_name == "model":
		return str(p_body.get_meta("glb", "Thing")).get_file().get_basename().capitalize()
	var most := _main_material(p_body)
	if most < 0:
		return "Thing"
	return "%s thing" % adjective(most).capitalize()


## A material as a thing made of it is called: "spongey", "fleshy",
## "stoney", "clayey".
func adjective(p_material: int) -> String:
	var word: String = world._material_label(p_material).to_lower()
	if word.ends_with("y"):
		return word + "ey"
	return word + "y"


## What a chunk of ground (a density shape) is mostly made of (-1: no shape).
func _main_material(p_body: DensityBody3D) -> int:
	var shape: DensityShape = p_body.shape
	if shape == null:
		return int(p_body.material) if int(p_body.material) >= 0 else -1
	var rest := shape.get_rest()
	var materials := shape.get_materials()
	var tally := {}
	for i in mini(rest.size(), materials.size() / 2):
		var d := rest[i]
		if d >= 1 and d <= 127:  # (solid: its signed density above 0)
			var id := materials[2 * i] | (materials[2 * i + 1] << 8)
			tally[id] = int(tally.get(id, 0)) + 1
	var best := -1
	var most := 0
	for id in tally:
		if tally[id] > most:
			most = tally[id]
			best = id
	return best


## Puts what's carried in the inventory (a "thing" item); says so if
## there's no room.
func store() -> void:
	if body == null:
		return
	var creature: bool = body in world.creatures.all()
	var slot := {"item": "thing", "tid": "%d_%d" % [Time.get_ticks_usec(), randi()], "name": thing_name(body),
		"kind": "creature" if creature else "object",
		"entry": world.creatures.entry_of(body) if creature else world.objects.entry_of(body)}
	if not world.inventory.add_slot(slot):
		world._notify("No room in the inventory")
		return
	var preview := _preview_of(body)
	var gone := body
	put_down()
	world._take_out(gone)
	if creature:
		gone.queue_free()
	else:
		world.objects.remove(gone)
	world._notify("Put %s away" % str(slot.name).to_lower())
	if preview != null:
		var tid: String = slot.tid
		world.item_models.render_preview(slot, preview, func(p_image: Image) -> void: _keep_icon(tid, p_image))


## A drawn icon, kept with its thing (wherever it is now).
func _keep_icon(p_tid: String, p_image: Image) -> void:
	var png := p_image.save_png_to_buffer()
	for slot in world.inventory.slots:
		if slot.get("tid", "") == p_tid:
			slot["icon"] = png
	var held: Dictionary = world.inventory_screen.held
	if held.get("tid", "") == p_tid:
		held["icon"] = png


## A picture of p_body for its icon: its meshes as they're drawn (a model),
## or its shape's surface (ground), in its own frame.
func _preview_of(p_body: DensityBody3D) -> Node3D:
	var root := Node3D.new()
	if p_body.is_mesh_model():
		var inverse := p_body.global_transform.affine_inverse()
		for instance: MeshInstance3D in p_body.get_mesh_instances():
			if instance.mesh == null:
				continue
			var copy := MeshInstance3D.new()
			copy.mesh = instance.mesh
			copy.transform = inverse * instance.global_transform
			copy.material_override = preload("res://scripts/objects/entities/entity.gd").model_material_variant("icon")
			root.add_child(copy)
	elif p_body.shape != null:
		var scene := ModelExport.scene_from_shape(p_body.shape)
		if scene == null:
			root.free()
			return null
		var look := StandardMaterial3D.new()
		look.vertex_color_use_as_albedo = true
		look.roughness = 1.0
		for mesh: MeshInstance3D in scene.find_children("*", "MeshInstance3D", true, false):
			mesh.material_override = look
		root.add_child(scene)
	if root.get_child_count() == 0:
		root.free()
		return null
	return root


## A thing in the inventory, made again at p_at (null if it can't be).
func bring_out(p_slot: Dictionary, p_at: Vector3) -> DensityBody3D:
	var entry = p_slot.get("entry")
	if not entry is Dictionary:
		return null
	var made: DensityBody3D = null
	if p_slot.get("kind", "") == "creature":
		made = world.creatures.make(entry)
	else:
		made = world.objects.restore(entry, p_at)
	if made == null:
		return null
	made.global_position = p_at
	made.linear_velocity = Vector3.ZERO
	made.freeze = false
	return made
