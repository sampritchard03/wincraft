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
##
## Far away (past where the ground is let go of: the terrain's
## simulation_radius, beyond which the world's features go too) a creature
## is put away: kept as its saved entry (loaded_creatures) and made again
## once a player comes back near. Ones spawned that may despawn go before
## then instead (spawner.gd).

## Every kind of creature: what G drops (Shift+G goes through them, in this
## order) and what the world menu's Entities tab can spawn (spawner.gd). A
## new creature is one entry here:
##   name   what it's called (the notice, the menu)
##   scene  its scene (a DensityBody3D: creature.gd or a script extending it)
##   spawn  (optional) its own defaults for a new spawn rule, over
##          spawner.gd new_rule()'s
const KINDS := [
	{"name": "Frog", "scene": "res://scenes/entities/forg.tscn"},
	{"name": "Chig", "scene": "res://scenes/entities/chiggin.tscn",
		"spawn": {"max_nearby": 3, "rate": 3.0, "group_max": 2, "spawns_on": ["grass"]}},
	{"name": "Doggle", "scene": "res://scenes/entities/doggle.tscn"},
	{"name": "Frez", "scene": "res://scenes/entities/frez.tscn",
		"spawn": {"max_nearby": 2, "rate": 2.0, "group_max": 1, "time": 2, "spawns_on": ["grass", "dirt", "stone"]}},
	{"name": "Humbleweed", "scene": "res://scenes/entities/humbleweed.tscn",
		"spawn": {"max_nearby": 3, "rate": 2.0, "group_max": 2, "time": 1, "spawns_on": ["grass", "sand", "dirt"]}},
	{"name": "Blob", "scene": "res://scenes/entities/blob.tscn",
		"spawn": {"max_nearby": 6, "rate": 1.5, "group_max": 3, "spawns_on": ["dirt", "stone", "grass"]}},
	{"name": "Worm", "scene": "res://scenes/entities/worm.tscn",
		"spawn": {"max_nearby": 1, "rate": 0.5, "group_max": 1, "spawns_on": ["dirt", "stone", "sand"]}},
	# Critters (critters.gd): not scenes, but spawned and dropped the same.
	{"name": "Birds", "scene": "critter:bird",
		"spawn": {"max_nearby": 24, "rate": 20.0, "group_min": 4, "group_max": 10, "time": 1, "spawns_on": ["grass", "dirt", "sand", "leaves"],
			"min_distance": 160.0, "max_distance": 600.0, "despawn_distance": 1400.0}},
	{"name": "Night worm", "scene": "critter:night_worm",
		"spawn": {"max_nearby": 16, "rate": 120.0, "group_min": 1, "group_max": 3, "time": 2, "spawns_on": ["grass", "dirt", "sand"],
			"min_distance": 40.0, "max_distance": 360.0, "despawn_distance": 560.0}},
	{"name": "Starman", "scene": "critter:starman",
		"spawn": {"max_nearby": 5, "rate": 10.0, "group_min": 1, "group_max": 2, "time": 2, "spawns_on": [],
			"min_distance": 480.0, "max_distance": 1100.0, "despawn_distance": 1800.0}},
	{"name": "Starchild", "scene": "critter:starchild",
		"spawn": {"max_nearby": 22, "rate": 120.0, "group_min": 2, "group_max": 5, "time": 2, "spawns_on": [],
			"min_distance": 64.0, "max_distance": 330.0, "despawn_distance": 540.0}},
	{"name": "Fish", "scene": "critter:fish",
		"spawn": {"max_nearby": 20, "rate": 30.0, "group_min": 3, "group_max": 8, "spawns_on": [], "in_water": true,
			"min_distance": 48.0, "max_distance": 420.0, "despawn_distance": 700.0}},
]


## Whether a kind (its "scene") is a critter (critters.gd), not a scene.
static func is_critter(p_scene: String) -> bool:
	return p_scene.begins_with("critter:")


## KINDS as the menu lists them: [[name, scene]...].
static func kind_list() -> Array:
	return KINDS.map(func(k: Dictionary) -> Array: return [k.name, k.scene])


## The kind whose scene is p_scene ({} if none).
static func kind_of(p_scene: String) -> Dictionary:
	for k: Dictionary in KINDS:
		if k.scene == p_scene:
			return k
	return {}


## Where kinds' scenes were before the project's files were tidied into
## folders: saves made then name them so.
const MOVED_SCENES := {
	"res://forg.tscn": "res://scenes/entities/forg.tscn",
	"res://chiggin.tscn": "res://scenes/entities/chiggin.tscn",
	"res://doggle.tscn": "res://scenes/entities/doggle.tscn",
}

var world: Node  # world.gd
## Creatures put away: loaded with the world, or gone far away. Each is its
## saved entry (to_save()), made again when a player is near (_cull()).
var loaded_creatures: Array = []
## Put away past the graphics' creature distance (world.gd entity_distance)
## + CULL_OUT, made again within it - CULL_IN (voxels, along each axis: the
## way the ground's chunks load and unload), checked every CULL_TICK
## seconds. Past simulation_radius (where the ground's let go of) but
## nearer than that, one's shown but held still (frozen, "far_held") till
## a player comes near again.
const CULL_OUT := 40.0
const CULL_IN := 40.0
const CULL_TICK := 0.5
var _cull_timer := 0.0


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


## Where every player is (here, and online the others): what's near is
## near one of them.
func player_positions() -> Array[Vector3]:
	var list: Array[Vector3] = [world.player.global_position if world.player != null else world.camera.global_position]
	if world.network != null and world.network.is_online():
		for id in world.network.remotes:
			var node = world.network.remotes[id].get("node")
			if node != null and is_instance_valid(node):
				list.append(node.global_position)
	return list


## How far p_at is from the nearest player: [the nearest way round the
## wrapping world, the most along any one axis (as chunks load)].
func nearest_player(p_at: Vector3) -> Vector3:
	var best := Vector3.INF
	for p in player_positions():
		var d: Vector3 = world.objects._offset_from(p, p_at) if world.objects != null else p_at - p
		if d.length_squared() < best.length_squared():
			best = d
	return best


## p_at's repeat in the wrapping world nearest a player.
func _near_repeat(p_at: Vector3) -> Vector3:
	var best := Vector3.INF
	var at := p_at
	for p in player_positions():
		var d: Vector3 = world.objects._offset_from(p, p_at) if world.objects != null else p_at - p
		if d.length_squared() < best.length_squared():
			best = d
			at = p + d
	return at


func _chebyshev(p_d: Vector3) -> float:
	return maxf(absf(p_d.x), maxf(absf(p_d.y), absf(p_d.z)))


func _process(p_delta: float) -> void:
	if world.terrain == null or not world.terrain.is_world_open() or world.player == null:
		return
	if world.network != null and world.network.is_joining():
		return  # (the host's to do)
	_cull_timer -= p_delta
	if _cull_timer > 0.0:
		return
	_cull_timer = CULL_TICK
	_cull()


## Puts away creatures far from every player, and makes again the ones put
## away that a player is near.
func _cull() -> void:
	var simulated: float = world.terrain.simulation_radius
	var radius: float = maxf(world.entity_distance, simulated)
	for body in all():
		if body == world.gun_body or body == world.held_body or body.highlighted or body == world.carrying.body or body == world.hoog.tether_body:
			continue  # (in use)
		var away := _chebyshev(nearest_player(body.global_position))
		_hold_far(body, away, simulated)
		if away > radius + CULL_OUT:
			if body.get_meta("spawned", false) and body.get("despawns") == true and own_entry(body).is_empty() and (not body.freeze or body.get_meta("far_held", false)):
				body.queue_free()  # (it would have despawned: spawner.gd)
			else:
				loaded_creatures.append(entry_of(body))
				body.queue_free()
	if loaded_creatures.is_empty():
		return
	var keep := []
	var make := []
	for entry in loaded_creatures:
		if entry is Dictionary and _chebyshev(nearest_player(entry.get("position", Vector3.ZERO))) < radius - CULL_IN:
			make.append(entry)
		else:
			keep.append(entry)
	if make.is_empty():
		return
	loaded_creatures = keep
	for entry in make:
		var made := _make(entry)
		if made != null:
			_hold_far(made, _chebyshev(nearest_player(made.global_position)), simulated)


## Past where the ground's simulated (p_simulated), one's held still (no
## ground to stand on there); back nearer, let go again.
func _hold_far(p_body: DensityBody3D, p_away: float, p_simulated: float) -> void:
	if p_away > p_simulated - 8.0:
		if not p_body.freeze:
			p_body.freeze = true
			p_body.set_meta("far_held", true)
	elif p_away < p_simulated - 24.0 and p_body.get_meta("far_held", false):
		p_body.remove_meta("far_held")
		p_body.freeze = false


## How many are put away (for tests and the curious).
func put_away_count() -> int:
	return loaded_creatures.size()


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
		list.append(entry_of(body))
	list.append_array(loaded_creatures)  # (put away: kept)
	return {"list": list}


## A creature as it's saved (or put away).
func entry_of(p_body: DensityBody3D) -> Dictionary:
	var frozen: bool = p_body.freeze if p_body.get_meta("net_sim", true) else p_body.get_meta("net_frozen", false)
	if p_body.get_meta("far_held", false):
		frozen = false  # (only held still while far: _hold_far())
	var entry := {
		"scene": p_body.scene_file_path,
		"position": p_body.global_position,
		"rotation": p_body.global_basis.get_rotation_quaternion(),
		"velocity": p_body.linear_velocity,
		"spin": p_body.angular_velocity,
		"frozen": frozen,
	}
	if p_body.get_meta("spawned", false):
		entry["spawned"] = true  # (spawner.gd: may despawn)
	var hp = p_body.get("hp")
	if hp != null and float(hp) >= 0.0 and float(hp) < float(p_body.get("max_hp")):
		entry["hp"] = hp  # (survival: hurt)
	if p_body.get("hooked") != null:
		entry["hooked"] = bool(p_body.hooked)  # (chiggin.gd: a queschig)
	if p_body.has_method("own_state"):
		entry["state"] = p_body.own_state()  # (its age, its egg: chiggin.gd, chig_egg.gd)
	entry.merge(own_entry(p_body))
	return entry


func load_from(p_config: ConfigFile) -> void:
	loaded_creatures = p_config.get_value("creatures", "list", [])
	for entry in loaded_creatures:
		if entry is Dictionary and MOVED_SCENES.has(entry.get("scene", "")):
			entry.scene = MOVED_SCENES[entry.scene]


## Makes the loaded creatures that are near p_player (each at the repeat of
## the wrapping world nearest it); the rest wait, put away, until a player
## comes near (_cull()).
func restore_loaded(_p_player: Vector3) -> void:
	_cull()


## A creature made again from its entry (entry_of()): one put in the
## inventory and taken out (carrying.gd).
func make(p_entry: Dictionary) -> DensityBody3D:
	return _make(p_entry)


## Makes a creature again from its entry (entry_of()), at the repeat of the
## wrapping world nearest a player.
func _make(p_entry: Dictionary) -> DensityBody3D:
	if not ResourceLoader.exists(p_entry.get("scene", "")):
		return null
	var scene := load(p_entry.scene) as PackedScene
	if scene == null:
		return null
	var body := spawn(scene, _near_repeat(p_entry.get("position", Vector3.ZERO)))
	body.global_basis = Basis(p_entry.get("rotation", Quaternion.IDENTITY))
	body.linear_velocity = p_entry.get("velocity", Vector3.ZERO)
	body.angular_velocity = p_entry.get("spin", Vector3.ZERO)
	body.freeze = p_entry.get("frozen", false)
	if p_entry.get("spawned", false):
		body.set_meta("spawned", true)
	if p_entry.has("hp") and "hp" in body:
		body.hp = float(p_entry.hp)
	if p_entry.has("hooked") and body.has_method("set_hooked"):
		body.set_hooked(bool(p_entry.hooked))
	if p_entry.get("state") is Dictionary and body.has_method("set_own_state"):
		body.set_own_state(p_entry.state)
	restore_own(body, p_entry)
	return body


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
