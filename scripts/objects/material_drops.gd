extends Node3D
## Survival mode's dropped material: what digging takes out of the ground
## (and, later, what creatures leave) lies about as small blobs until a
## player walks up to them, and then goes into the inventory
## (inventory.gd). Like Minecraft's dropped items:
## - a blob falls until it rests on the ground;
## - near the player (PULL_HEIGHTS of its height) it's drawn in, and
##   touching, picked up (what doesn't fit stays);
## - more of one material dropped near a blob of it joins that blob, so a
##   dig leaves one blob, not one a frame;
## - after LIFETIME seconds it's gone.
## Items (tools) are dropped too, as their models (item_models.gd), lying
## about and picked up the same way. Q throws what's in hand (world.gd
## survival_drop()): what's thrown isn't picked up for THROW_WAIT seconds.
## Blobs aren't saved with the world, and in multiplayer they're each
## player's own (digging gives the one who dug).

const LIFETIME := 300.0
const MERGE_HEIGHTS := 0.5  # joins a blob of its material this close (in player heights)
const PULL_HEIGHTS := 0.6
const FALL_GRAVITY := 60.0
const PULL_SPEED := 40.0  # voxels per second at the edge of the pull, faster closer
const POP_SPEED := 10.0  # a new blob hops up out of the hole
const THROW_WAIT := 1.5
const ITEM_SIZE := 0.03  # a dropped tool's cell, in player heights
const SPIN := 1.2  # a dropped tool turns slowly (radians a second)

var world: Node  # world.gd
## Each: {node: MeshInstance3D, material, amount, velocity: Vector3, age,
## resting, radius (its size, for landing), wait (not picked up till its
## age is this)}, and an item's {item: the slot, material -1}.
var blobs: Array[Dictionary] = []
var _mesh := SphereMesh.new()
var _looks := {}  # material id -> StandardMaterial3D

func _init(p_world: Node) -> void:
	name = "MaterialDrops"
	world = p_world
	_mesh.radius = 0.5
	_mesh.height = 1.0
	_mesh.radial_segments = 12
	_mesh.rings = 6

## Drops p_amount of a material at p_at: into a blob of it near by, or a
## new one. p_velocity: thrown (null: it hops up); p_wait: not picked up for
## that long.
func drop(p_at: Vector3, p_material: int, p_amount: float, p_velocity = null, p_wait := 0.0) -> void:
	if p_amount <= 0.0:
		return
	var merge: float = world.player_height * MERGE_HEIGHTS
	for blob in blobs:
		if not blob.has("item") and blob.material == p_material and (blob.node as Node3D).global_position.distance_to(p_at) < merge:
			blob.amount += p_amount
			blob.age = 0.0
			blob.wait = maxf(blob.wait, p_wait)
			_resize(blob)
			return
	var node := MeshInstance3D.new()
	node.mesh = _mesh
	node.material_override = _look(p_material)
	node.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	add_child(node)
	node.global_position = p_at
	var blob := {"node": node, "material": p_material, "amount": p_amount, "velocity": p_velocity if p_velocity is Vector3 else Vector3.UP * POP_SPEED,
		"age": 0.0, "resting": false, "radius": 0.5, "wait": p_wait}
	blobs.append(blob)
	_resize(blob)

## Drops an item (a tool: an inventory slot) at p_at, as its model.
func drop_item(p_at: Vector3, p_item: Dictionary, p_velocity = null, p_wait := 0.0) -> void:
	var node := MeshInstance3D.new()
	node.mesh = world.item_models.mesh(p_item)
	node.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	add_child(node)
	node.global_position = p_at
	var size: float = world.player_height * ITEM_SIZE
	node.scale = Vector3.ONE * size
	node.rotation.y = randf() * TAU
	var radius := 0.5
	if node.mesh != null:
		var box: AABB = node.mesh.get_aabb()
		radius = maxf(box.size.x, box.size.y) * 0.5 * size
	blobs.append({"node": node, "item": p_item.duplicate(true), "material": -1, "amount": 1.0,
		"velocity": p_velocity if p_velocity is Vector3 else Vector3.UP * POP_SPEED, "age": 0.0, "resting": false, "radius": radius, "wait": p_wait})

## How many items are lying about (for tests).
func item_count() -> int:
	return blobs.filter(func(blob: Dictionary) -> bool: return blob.has("item")).size()

## How much is lying about, of a material (-1: all), for tests and the HUD.
func total(p_material := -1) -> float:
	var sum := 0.0
	for blob in blobs:
		if not blob.has("item") and (p_material < 0 or blob.material == p_material):
			sum += blob.amount
	return sum

## The world moved under the player (world.gd _wrap_player()).
func shift(p_offset: Vector3) -> void:
	for blob in blobs:
		(blob.node as Node3D).global_position += p_offset

func clear() -> void:
	for blob in blobs:
		(blob.node as Node).queue_free()
	blobs.clear()

func _physics_process(delta: float) -> void:
	if blobs.is_empty():
		return
	var player: Node3D = world.player
	var middle: Vector3 = player.global_position + Vector3.UP * world.player_height * 0.5
	var pull: float = world.player_height * PULL_HEIGHTS
	var touch: float = maxf(world.player_height * 0.3, 1.5)
	for i in range(blobs.size() - 1, -1, -1):
		var blob := blobs[i]
		var node := blob.node as Node3D
		blob.age += delta
		if blob.age > LIFETIME:
			node.queue_free()
			blobs.remove_at(i)
			continue
		var size: float = blob.radius
		var to_player := middle - node.global_position
		var distance := to_player.length()
		var item := blob.has("item")
		var ready: bool = world.survival and blob.age >= blob.wait
		if item and blob.resting:
			node.rotation.y += SPIN * delta
		if distance < touch and ready:
			if item:
				if world.inventory.add_slot(blob.item):
					node.queue_free()
					blobs.remove_at(i)
					continue
			else:
				var left: float = world.inventory.add_material(blob.material, blob.amount)
				if left <= 0.0:
					node.queue_free()
					blobs.remove_at(i)
					continue
				if left < blob.amount:
					blob.amount = left
					_resize(blob)
		var room: bool = world.inventory.has_empty() if item else world.inventory_has_room(blob.material)
		if distance < pull and ready and room:
			# Drawn in, faster as it nears.
			var speed := PULL_SPEED * (1.5 - distance / pull)
			node.global_position += to_player / maxf(distance, 0.001) * minf(speed * delta, distance)
			blob.resting = false
			blob.velocity = Vector3.ZERO
			continue
		if blob.resting:
			# Ground dug out from under it: falls again.
			if world.terrain.get_density(node.global_position - Vector3.UP * (size + 0.5)) < 0.0:
				blob.resting = false
			continue
		blob.velocity.y -= FALL_GRAVITY * delta
		blob.velocity.x *= 1.0 - minf(delta * 1.5, 1.0)  # (a throw slows in the air)
		blob.velocity.z *= 1.0 - minf(delta * 1.5, 1.0)
		var next: Vector3 = node.global_position + blob.velocity * delta
		if world.terrain.get_density(next) > 0.0 and world.terrain.get_density(node.global_position) <= 0.0:
			# (thrown into a wall: stops at it, and falls)
			next = node.global_position
			blob.velocity = Vector3(0, minf(blob.velocity.y, 0.0), 0)
		if blob.velocity.y < 0.0 and world.terrain.get_density(next - Vector3.UP * size) > 0.0:
			# Landed: back up out of the ground to rest on it.
			var lift := 0
			while lift < 16 and world.terrain.get_density(next - Vector3.UP * size) > 0.0:
				next.y += 0.25
				lift += 1
			blob.velocity = Vector3.ZERO
			blob.resting = true
		node.global_position = next

## A blob's size goes with how much it holds (the cube root: its volume),
## kept small enough not to get in the way.
func _resize(p_blob: Dictionary) -> void:
	var size: float = clampf(pow(p_blob.amount, 1.0 / 3.0) * 0.6, 0.8, 4.0) * world.player_height / 16.0
	(p_blob.node as Node3D).scale = Vector3.ONE * size
	p_blob.radius = size * 0.5

func _look(p_material: int) -> StandardMaterial3D:
	if _looks.has(p_material):
		return _looks[p_material]
	var look := StandardMaterial3D.new()
	look.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	if p_material >= 0 and p_material < world.material_names.size():
		look.albedo_texture = world.block_icon(p_material)
		look.texture_filter = BaseMaterial3D.TEXTURE_FILTER_NEAREST
		look.uv1_scale = Vector3(2, 1, 1)
	else:
		look.albedo_color = world.terrain.get_material_color(p_material)
	_looks[p_material] = look
	return look
