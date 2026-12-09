extends Node
## Creatures turning up around you (the world menu's Entities tab: a
## world's "entities" extra, world_settings.gd ENTITY_FIELDS). Each rule is
## a kind (KINDS: a creature's scene) and where and how often it spawns.
##
## Every TICK seconds, for each rule with fewer than max_nearby of its kind
## within twice its farthest spawn distance, a try (rate a minute): a spot
## min_distance to max_distance from you (times the world's scale) where
## the rule allows (on the open ground, in a cave, on blocks, between
## heights, in its patches, in its biomes), and a group there. No spawn
## either while there are already creature_cap spawned creatures around
## (the world's setting, all kinds together: Minecraft's mob cap).
##
## A rule can keep to a time of day (by day or at night, and to some of the
## Sky tab's phases), and to the sky (sky_allows()): a celestial body of
## the Orbits tab up or down, near or far, or its cloud around you or not;
## the gravity now; the daylight; the sky's color. All in allowed_now().
##
## Despawning, as Minecraft's: a creature spawned this way whose kind
## despawns (its scene's `despawns`, creature.gd) goes at once when every
## player is farther than its rule's despawn_distance; past its
## random_despawn_distance, once nobody's been that near for DESPAWN_WAIT
## seconds, it has a DESPAWN_CHANCE a second of going. Sculpted, painted,
## frozen or held, it's yours and stays, like ones dropped with G. Ones that
## don't despawn are put away far off and come back (creatures.gd).
##
## Playing alone or hosting only (a host's creatures reach the others like
## any it drops).

const Network := preload("res://scripts/world/network.gd")
const WorldSettings := preload("res://scripts/menu/world_settings.gd")
const Biomes := preload("res://scripts/world/biomes.gd")
const Creatures := preload("res://scripts/objects/entities/creatures.gd")

## Every kind: [[label, scene]...] (creatures.gd KINDS: add new ones there).
static var KINDS: Array = Creatures.kind_list()
const TICK := 1.0
## Random despawning (see above): seconds with nobody near first, then the
## chance a second (Minecraft's 1 in 800 a tick).
const DESPAWN_WAIT := 30.0
const DESPAWN_CHANCE := 0.025
## The world's cap when it has none set (world_settings.gd creature_cap).
const DEFAULT_CAP := 40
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
		"in_water": false,
		"patchiness": 0.0,
		"patch_size": 400.0,
		"min_distance": 48.0,
		"max_distance": 140.0,
		"despawn_distance": 180.0,
		"random_despawn_distance": 64.0,
	}
	# (the kind's own defaults, creatures.gd KINDS)
	var own: Dictionary = Creatures.kind_of(p_kind).get("spawn", {})
	for key in own:
		rule[key] = own[key].duplicate() if own[key] is Array else own[key]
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
	_despawn(bodies, scale)
	bodies = bodies.filter(func(b: DensityBody3D) -> bool: return not b.is_queued_for_deletion())
	# The cap: spawned creatures (all kinds) around you.
	var cap := int(world.world_extras.get("creature_cap", DEFAULT_CAP))
	var around := 0
	var reach := _cap_reach(scale)
	for body in bodies:
		if body.get_meta("spawned", false) and _offset(centre, body.global_position).length() < reach:
			around += 1
	for rule in rules:
		if rule is Dictionary and Creatures.is_critter(str(rule.get("kind", ""))):
			_try_critters(rule, centre, scale)  # (critters: not counted in the cap)
		elif rule is Dictionary and around < cap:
			around += _try_rule(rule, bodies, centre, scale, cap - around)


## Where the cap counts: twice the farthest any rule spawns.
func _cap_reach(p_scale: float) -> float:
	var reach := 0.0
	for rule in rules:
		if rule is Dictionary:
			reach = maxf(reach, float(rule.get("max_distance", 140.0)))
	return reach * 2.0 * p_scale


## Each kind's despawn distances (its rules': the farthest), [at once, at random].
func _despawn_distances() -> Dictionary:
	var out := {}
	for rule in rules:
		if not rule is Dictionary:
			continue
		var kind := str(rule.get("kind", ""))
		var at_once := float(rule.get("despawn_distance", float(rule.get("max_distance", 140.0)) * 2.0))
		var random := float(rule.get("random_despawn_distance", 64.0))
		if out.has(kind):
			out[kind] = [maxf(out[kind][0], at_once), maxf(out[kind][1], random)]
		else:
			out[kind] = [at_once, random]
	return out


func _despawn(p_bodies: Array, p_scale: float) -> void:
	var distances := _despawn_distances()
	for body: DensityBody3D in p_bodies:
		if not body.get_meta("spawned", false):
			continue
		if body.get("despawns") == false:
			continue  # (its kind stays: put away far off instead, creatures.gd)
		if body == world.gun_body or body == world.held_body or (body.freeze and not body.get_meta("far_held", false)) or body.highlighted:
			body.set_meta("far_time", 0.0)
			continue
		if not world.creatures.own_entry(body).is_empty():
			body.remove_meta("spawned")  # (worked on: it's yours now)
			continue
		var d: Array = distances.get(body.scene_file_path, [180.0, 64.0])
		var near: Vector3 = world.creatures.nearest_player(body.global_position)
		var distance := Vector2(near.x, near.z).length()  # (up and down don't count: one up a mountain is still near)
		if distance > maxf(d[0] * p_scale, world.entity_distance):  # (not while it's shown: the graphics' creature distance)
			body.queue_free()
		elif distance > d[1] * p_scale:
			var far_time: float = body.get_meta("far_time", 0.0) + TICK
			body.set_meta("far_time", far_time)
			if far_time >= DESPAWN_WAIT and _rng.randf() < DESPAWN_CHANCE * TICK:
				body.queue_free()
		else:
			body.set_meta("far_time", 0.0)


## How far b is from a across the ground (the nearest way in the wrapping
## world; up and down don't count: one up a mountain is still near).
func _offset(p_from: Vector3, p_to: Vector3) -> Vector3:
	var d: Vector3 = world.objects._offset_from(p_from, p_to) if world.objects != null else p_to - p_from
	return Vector3(d.x, 0.0, d.z)


## Maybe spawns a group for p_rule (at most p_room); returns how many.
func _try_rule(p_rule: Dictionary, p_bodies: Array, p_centre: Vector3, p_scale: float, p_room: int) -> int:
	var scene_path := str(p_rule.get("kind", ""))
	var near_reach := float(p_rule.get("max_distance", 140.0)) * 2.0 * p_scale
	var count := 0
	for body in p_bodies:
		if body.scene_file_path == scene_path and _offset(p_centre, body.global_position).length() < near_reach:
			count += 1
	if not allowed_now(p_rule):
		return 0  # (not its time of day)
	var room := mini(int(p_rule.get("max_nearby", 0)) - count, p_room)
	if room <= 0 or _rng.randf() >= float(p_rule.get("rate", 0.0)) / 60.0 * TICK:
		return 0
	var scene := _scene(scene_path)
	if scene == null:
		return 0
	for i in SPOT_TRIES:
		var spot = _find_spot(p_rule, p_centre, p_scale)
		if spot == null:
			continue
		var made := 0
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
			made += 1
		return made
	return 0


## Maybe spawns a group of critters for p_rule (critters.gd: birds,
## worms, starfolk), as _try_rule() does creatures.
func _try_critters(p_rule: Dictionary, p_centre: Vector3, p_scale: float) -> void:
	if world.critters == null:
		return
	var kind := str(p_rule.get("kind", ""))
	var near_reach := float(p_rule.get("max_distance", 140.0)) * 2.0 * p_scale
	var room: int = int(p_rule.get("max_nearby", 0)) - world.critters.count_near(kind, p_centre, near_reach)
	if room <= 0 or not allowed_now(p_rule) or _rng.randf() >= float(p_rule.get("rate", 0.0)) / 60.0 * TICK:
		return
	for i in SPOT_TRIES:
		var spot = _find_spot(p_rule, p_centre, p_scale)
		if spot != null:
			var group := mini(_rng.randi_range(int(p_rule.get("group_min", 1)), maxi(int(p_rule.get("group_min", 1)), int(p_rule.get("group_max", 1)))), room)
			world.critters.spawn_kind(kind, spot, group)
			return


## How far from every player a critter of p_kind goes (its rules'
## despawn_distance, the farthest; p_default with none).
func critter_despawn(p_kind: String, p_default: float) -> float:
	var reach := -1.0
	var scale := float(world.terrain.get_world_settings().get("world_scale", 1.0)) if world.terrain != null else 1.0
	for rule in rules:
		if rule is Dictionary and str(rule.get("kind", "")) == p_kind:
			reach = maxf(reach, float(rule.get("despawn_distance", float(rule.get("max_distance", 140.0)) * 2.0)) * scale)
	return reach if reach > 0.0 else p_default


## Whether p_rule may spawn at this time of day (its "time": by day, at
## night or any time; its "phases": only in those, none: any). Day and
## night are world.gd's (the Sky tab's day_cycle.gd).
func allowed_now(p_rule: Dictionary) -> bool:
	var night: bool = world.is_night() if world.has_method("is_night") else false
	match int(p_rule.get("time", 0)):
		1:
			if night:
				return false
		2:
			if not night:
				return false
	var phases: Array = p_rule.get("phases", [])
	if not phases.is_empty():
		var now: String = world.day_phase() if world.has_method("day_phase") else ""
		if not phases.has(now):
			return false
	return sky_allows(p_rule, world.sky_now() if world.has_method("sky_now") else {})


## Whether p_rule's sky conditions hold in p_sky (day_cycle.gd sky_now():
## gravity, daylight, sky_color, bodies by name).
static func sky_allows(p_rule: Dictionary, p_sky: Dictionary) -> bool:
	var gravity := float(p_sky.get("gravity", 1.0))
	if gravity < float(p_rule.get("min_gravity", 0.0)) - 1e-4 or gravity > float(p_rule.get("max_gravity", 10.0)) + 1e-4:
		return false
	var light := float(p_sky.get("daylight", 1.0))
	if light < float(p_rule.get("min_light", 0.0)) - 1e-4 or light > float(p_rule.get("max_light", 3.0)) + 1e-4:
		return false
	var tint_range := float(p_rule.get("sky_tint_range", 0.0))
	if tint_range > 0.0:
		var want: Color = p_rule.get("sky_tint", Color.WHITE) if p_rule.get("sky_tint") is Color else Color.WHITE
		var now: Color = p_sky.get("sky_color", Color(0.45, 0.62, 0.88))
		var off := Vector3(now.r - want.r, now.g - want.g, now.b - want.b).length() / sqrt(3.0)
		if off > tint_range:
			return false
	var body_name := str(p_rule.get("sky_body", "")).strip_edges().to_lower()
	if body_name.is_empty():
		return true
	var body: Dictionary = (p_sky.get("bodies", {}) as Dictionary).get(body_name, {})
	if body.is_empty():
		return false  # (no such body: not in this sky, or it's gone)
	var distance := float(body.distance)
	if distance < float(p_rule.get("sky_body_min_distance", 0.0)):
		return false
	var most := float(p_rule.get("sky_body_max_distance", 20000.0))
	if most < 20000.0 and distance > most:
		return false
	match int(p_rule.get("sky_body_when", 0)):
		1:
			return bool(body.up)
		2:
			return not bool(body.up)
		3:
			return bool(body.inside)
		4:
			return not bool(body.inside)
	return true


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
	var biomes := Biomes.mask(p_rule.get("biomes", []), world.world_extras)
	if biomes != 0 and not Biomes.allows(biomes, terrain.get_biome_at(Vector3(x, 0.0, z))):
		return null  # (not one of its biomes)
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
	# In water (a lake, an ocean, poured water): only what lives in it ("in_water": fish)
	# comes there, and only there.
	var wet := terrain.get_water_level(ground + Vector3.UP * 1.5) != -INF
	if bool(p_rule.get("in_water", false)):
		if not wet:
			return null
		return ground
	if wet:
		return null  # (under water)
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
