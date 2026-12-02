extends Node
## Creatures turning up around you (the world menu's Entities tab: a
## world's "entities" extra, world_settings.gd ENTITY_FIELDS). Each rule is
## a kind (KINDS: a creature's scene) and where and how often it spawns.
##
## Every TICK seconds, for each rule with fewer than max_nearby of its kind
## within twice its farthest spawn distance, a try (rate a minute): a spot
## min_distance to max_distance from you (times the world's scale) where
## the rule allows (on the open ground, in a cave, on blocks, between
## heights, in its patches), and a group there. Creatures spawned this way
## go again once you're far from them (three times the farthest spawn
## distance), unless they've been sculpted, painted, frozen or held: those
## stay, like ones dropped with G.
##
## Playing alone or hosting only (a host's creatures reach the others like
## any it drops).

const Network := preload("res://scripts/world/network.gd")
const WorldSettings := preload("res://scripts/menu/world_settings.gd")

## Every kind: [[label, scene]...].
const KINDS := [
	["Frog", "res://scenes/entities/forg.tscn"],
	["Chiggin", "res://scenes/entities/chiggin.tscn"],
]
const TICK := 1.0
## Tries for a spot on each go.
const SPOT_TRIES := 6

var world: Node  # world.gd
var rules: Array = []
var _timer := 0.0
var _rng := RandomNumberGenerator.new()
var _scenes := {}
var _noise := {}  # kind -> FastNoiseLite (the patches)


func _init(p_world: Node, p_rules: Array) -> void:
	name = "Spawner"
	world = p_world
	rules = p_rules
	_rng.randomize()


## A new rule for a kind (the menu's).
static func new_rule(p_kind: String) -> Dictionary:
	var rule := {
		"kind": p_kind,
		"max_nearby": 5,
		"rate": 6.0,
		"group_min": 1,
		"group_max": 3,
		"placement": 0,
		"spawns_on": ["grass", "dirt"],
		"max_slope": 35.0,
		"min_height": -2048.0,
		"max_height": 2048.0,
		"patchiness": 0.0,
		"patch_size": 400.0,
		"min_distance": 48.0,
		"max_distance": 140.0,
	}
	if p_kind.ends_with("chiggin.tscn"):
		rule.max_nearby = 3
		rule.rate = 3.0
		rule.group_max = 2
		rule.spawns_on = ["grass"]
	return rule


func _process(p_delta: float) -> void:
	if rules.is_empty() or world.terrain == null or not world.terrain.is_world_open() or world.creatures == null:
		return
	if world.network != null and world.network.mode == Network.Mode.CLIENT:
		return
	_timer -= p_delta
	if _timer > 0.0:
		return
	_timer = TICK
	var scale := float(world.terrain.get_world_settings().get("world_scale", 1.0))
	var centre: Vector3 = world.player.global_position
	var bodies: Array = world.creatures.all()
	_despawn_far(bodies, centre, scale)
	for rule in rules:
		if rule is Dictionary:
			_try_rule(rule, bodies, centre, scale)


func _despawn_far(p_bodies: Array, p_centre: Vector3, p_scale: float) -> void:
	var reach := 0.0
	for rule in rules:
		if rule is Dictionary:
			reach = maxf(reach, float(rule.get("max_distance", 140.0)))
	reach = maxf(reach * 3.0 * p_scale, 128.0)
	for body in p_bodies:
		if not body.get_meta("spawned", false) or body == world.gun_body or body.freeze:
			continue
		if not world.creatures.own_entry(body).is_empty():
			body.remove_meta("spawned")  # (worked on: it's yours now)
			continue
		if _offset(p_centre, body.global_position).length() > reach:
			body.queue_free()


## How far b is from a across the ground (the nearest way in the wrapping
## world; up and down don't count: one up a mountain is still near).
func _offset(p_from: Vector3, p_to: Vector3) -> Vector3:
	var d: Vector3 = world.objects._offset_from(p_from, p_to) if world.objects != null else p_to - p_from
	return Vector3(d.x, 0.0, d.z)


func _try_rule(p_rule: Dictionary, p_bodies: Array, p_centre: Vector3, p_scale: float) -> void:
	var scene_path := str(p_rule.get("kind", ""))
	var near_reach := float(p_rule.get("max_distance", 140.0)) * 2.0 * p_scale
	var count := 0
	for body in p_bodies:
		if body.scene_file_path == scene_path and _offset(p_centre, body.global_position).length() < near_reach:
			count += 1
	var room := int(p_rule.get("max_nearby", 0)) - count
	if room <= 0 or _rng.randf() >= float(p_rule.get("rate", 0.0)) / 60.0 * TICK:
		return
	var scene := _scene(scene_path)
	if scene == null:
		return
	for i in SPOT_TRIES:
		var spot = _find_spot(p_rule, p_centre, p_scale)
		if spot == null:
			continue
		var group := mini(_rng.randi_range(int(p_rule.get("group_min", 1)), maxi(int(p_rule.get("group_min", 1)), int(p_rule.get("group_max", 1)))), room)
		for g in group:
			var at: Vector3 = spot
			if g > 0:
				# The rest of the group round it, each on the ground there.
				var near = _ground_below(spot + Vector3(_rng.randf_range(-1, 1), 0, _rng.randf_range(-1, 1)) * 8.0 * p_scale + Vector3.UP * 6.0 * p_scale, 24.0 * p_scale)
				if near == null or (int(p_rule.get("placement", 0)) == 1 and world.terrain.raycast(near + Vector3.UP * 2.0, Vector3.UP, 600.0) == null):
					continue  # (in caves: each one under the roof too)
				at = near
			var body: DensityBody3D = world.creatures.spawn(scene, at + Vector3.UP * 4.0 * p_scale, _rng.randf() * TAU)
			body.set_meta("spawned", true)
		return


func _scene(p_path: String) -> PackedScene:
	if not _scenes.has(p_path):
		_scenes[p_path] = load(p_path) if ResourceLoader.exists(p_path) else null
	return _scenes[p_path]


## A spot the rule allows (the ground's point), or null.
func _find_spot(p_rule: Dictionary, p_centre: Vector3, p_scale: float):
	var terrain: SculptTerrain = world.terrain
	var angle := _rng.randf() * TAU
	var distance := _rng.randf_range(float(p_rule.get("min_distance", 48.0)), maxf(float(p_rule.get("max_distance", 140.0)), float(p_rule.get("min_distance", 48.0)))) * p_scale
	var x := p_centre.x + cos(angle) * distance
	var z := p_centre.z + sin(angle) * distance
	var placement := int(p_rule.get("placement", 0))
	var hit = null
	if placement == 0:
		# The top of the ground: down from high over it.
		var top := minf(p_centre.y + 400.0 * p_scale, terrain.get_world_height() * 0.5 - 2.0)
		hit = terrain.raycast(Vector3(x, top, z), Vector3.DOWN, top - p_centre.y + 600.0 * p_scale)
	else:
		# From a height near yours in the air, down to a floor (caves: with
		# a roof over it).
		var start := Vector3(x, p_centre.y + _rng.randf_range(-40.0, 30.0) * p_scale, z)
		if terrain.get_density(start) > 0.0:
			return null
		hit = terrain.raycast(start, Vector3.DOWN, 120.0 * p_scale)
		if hit != null and placement == 1 and terrain.raycast(hit + Vector3.UP * 2.0, Vector3.UP, 600.0) == null:
			return null
	if hit == null:
		return null
	var ground: Vector3 = hit
	if ground.y < float(p_rule.get("min_height", -2048.0)) * p_scale and float(p_rule.get("min_height", -2048.0)) > -2048.0:
		return null
	if ground.y > float(p_rule.get("max_height", 2048.0)) * p_scale and float(p_rule.get("max_height", 2048.0)) < 2048.0:
		return null
	var normal: Vector3 = terrain.get_normal(ground)
	if normal.y < cos(deg_to_rad(float(p_rule.get("max_slope", 90.0)))):
		return null
	var blocks: Array = p_rule.get("spawns_on", [])
	if not blocks.is_empty():
		var m := terrain.get_block_material(ground - normal * 0.5)
		var names := SculptTerrain.get_material_names()
		if m < 0 or m >= names.size() or not blocks.has(names[m]):
			return null
	if placement == 0 and bool(terrain.material.get_shader_parameter("has_sea")) and ground.y < float(terrain.material.get_shader_parameter("sea_level")) + 0.5:
		return null  # (under the sea)
	var patchiness := float(p_rule.get("patchiness", 0.0))
	if patchiness > 0.0:
		var n := _patches(str(p_rule.get("kind", "")), float(p_rule.get("patch_size", 400.0)) * p_scale).get_noise_2d(ground.x, ground.z)
		var a := clampf((n + 0.2) / 0.4, 0.0, 1.0)
		if _rng.randf() >= 1.0 - patchiness + patchiness * a * a * (3.0 - 2.0 * a):
			return null
	return ground


func _ground_below(p_from: Vector3, p_reach: float):
	if world.terrain.get_density(p_from) > 0.0:
		return null
	return world.terrain.raycast(p_from, Vector3.DOWN, p_reach)


## The patches of a kind: the same every time for this world.
func _patches(p_kind: String, p_size: float) -> FastNoiseLite:
	var key := "%s/%d" % [p_kind, int(p_size)]
	if not _noise.has(key):
		var noise := FastNoiseLite.new()
		noise.noise_type = FastNoiseLite.TYPE_PERLIN
		noise.seed = hash("%d/%s" % [int(world.terrain.get_world_settings().get("seed", 0)), p_kind])
		noise.frequency = 1.0 / maxf(p_size, 16.0)
		noise.fractal_octaves = 2
		_noise[key] = noise
	return _noise[key]
