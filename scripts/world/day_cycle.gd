extends Node
## Day and night: the world's sky going round through its phases (the
## world's extras: "day_cycle" on, "day_phases" the list; world_settings.gd,
## PHASE_FIELDS), one after another, each blending into the next over its
## fade. Each phase has its own sky colors, light color, daylight (how
## bright the sun or moon's light is), sky light, stars, and what crosses
## the sky (a sun, a moon, another shape or nothing).
##
## What crosses the sky: phases in a row that show the same thing share one
## trip across it, rising at the first one's start and setting at the last
## one's end (a phase showing nothing carries on what came before, unseen).
## If every phase shows the same thing it goes all the way round instead,
## below the world half the time. The path is the Sky tab's sun height (the
## highest it climbs) and sun direction (where that is). The light comes
## from whatever is up, fading as it nears the horizon, and the shadows
## follow it (sun_shadows.gd, request_sun()).
##
## The Sky tab's own colors then only tint the biomes: each biome's color
## against the world's own, times the phase's.
##
## Orbits (the Sky tab's "Driven by" Orbits, the Orbits tab; orbits.gd):
## instead of the phases, a little solar system decides the sky. Suns light
## the world and color the sky while they're up (each its own day sky,
## horizon and sunset; the Orbits tab's night sky when none is), moons and
## planets shine with the light they catch (lit from the side: phases),
## what passes in front of a sun dims it (eclipses), and the other bodies'
## pull makes you lighter while they're overhead (orbit_pull; and a home
## world that grows by swallowing others pulls harder). M in the game
## shows the map (toggle_map()). A body's cloud (sky_clouds.gd: a nebula,
## an asteroid belt) goes with it: a haze is a soft glow in the sky from
## outside, and from inside it the sky is its inside (_apply_clouds());
## rocks are drawn each, far off like the meshes (_place_rocks()).
##
## Off (or a world from before it): nothing here runs, the sun stays where
## the Sky tab puts it, as it always did.
##
## The time is saved with the player (world.gd, player.cfg) and a host
## sends it to those joining (network.gd).

const WorldSettings := preload("res://scripts/menu/world_settings.gd")
const Orbits := preload("res://scripts/world/orbits.gd")
const OrbitMap := preload("res://scripts/menu/orbit_map.gd")
const SkyMeshes := preload("res://scripts/world/sky_meshes.gd")
const SkyClouds := preload("res://scripts/world/sky_clouds.gd")

## Shapes (WorldSettings.SKY_BODIES, terrain.gdshader sky_body()).
const NOTHING := 0
const SUN := 1
const MOON := 2
## (Internal: a haze seen from outside, sky_clouds.gd; not in the menus.)
const HAZE := 7
## The least a cloud's piece is drawn at (radians).
const LEAST_PIECE := 0.0007
## The radius of a size 1 thing in the sky (radians).
const BODY_RADIUS := 0.012
const MAX_SKY_BODIES := 8  # terrain.gdshader's
## Orbits: the least a body is drawn at (radians: a far planet, a dot), and
## how much of the light it catches a moon sends on.
const LEAST_RADIUS := 0.0015
const REFLECT := 0.25
const MOST_REFLECTED := 0.6
const MOST_LIGHT := 2.5
## The light never comes from lower than this (sin of the angle): along
## the ground, shadows would reach forever.
const LOWEST_LIGHT := 0.07
## Less daylight than this (all of it from the sun or moon, as it is now):
## night (is_night()).
const NIGHT_BELOW := 0.35
## Where a new world's time starts: this far into its first phase.
const START_AT := 0.3

var world  # world.gd
var on := false
var phases: Array = []  # world_settings.gd's phases (filled in from the presets)
var starts := PackedFloat32Array()  # each phase's start (seconds into the cycle)
var length := 0.0  # the whole cycle (seconds)
## Seconds into the cycle.
var time := 0.0
## How fast time goes (1: as set; for trying things out).
var speed := 1.0
## Per phase: the trip across the sky it's part of: [start, length, full
## circle] (seconds; length < 0: no trip, the Sky tab's fixed sun).
var _trips: Array = []
var _base := {}  # the world's own sky (the Sky tab's): what biomes tint against
var _sky_now := {}  # the sky of where you are (apply_extras(): the biome's)
var _fixed_sun := Vector3.UP  # the Sky tab's
var _noon := Vector3.RIGHT  # horizontal, towards where the path is highest
var _rise := Vector3.FORWARD  # horizontal, where things rise
var _peak := 0.9  # radians: the path's highest
## As update() last worked them out (for is_night(), phase_name(), tests).
var daylight := 1.0
var light_dir := Vector3.UP
var current := 0  # the phase with the most say now
## Orbits (null: the phases drive the sky).
var orbits: Orbits
var orbit_speed := 1.0
var orbit_pull := 10.0
var _night := {}  # the Orbits tab's night sky
var _base_gravity := 120.0  # the world's (World tab)
var _home_surface := 1.0  # the home world's mass / radius^2 at the start
var _orbit_phase := ""
var _main_angle := 0.0  # the brightest sun's place on its path (radians: 0 rising, PI/2 highest)
var _map_layer: CanvasLayer
var _star_spin := 0.0  # how far the stars have turned (radians)
var _delta := 0.0  # the last update()'s seconds
## The light's direction turns at most this fast (radians a second).
const LIGHT_TURN := deg_to_rad(25.0)
## Meshes in the sky (sky_meshes.gd): key -> {node, dir, size, basis},
## placed round the camera just before each frame is drawn.
var _meshes := {}
var _rocks := {}  # body id -> {"node": MultiMeshInstance3D, "layout": [...], "kind": id}
var _bodies_now := {}  # name (lower case) -> {"up", "distance", "inside"}: sky_now()
var _sky_sent := Color(0.45, 0.62, 0.88)
var _mesh_holder: Node3D
## How far off meshes in the sky are drawn: past the ground's farthest
## (SculptTerrain.view_distance), inside the camera's far plane.
const MESH_DISTANCE := 7000.0


func _init(p_world) -> void:
	name = "DayCycle"
	world = p_world


func _ready() -> void:
	_mesh_holder = Node3D.new()
	_mesh_holder.name = "SkyMeshes"
	# (In the view's own world, with the camera: as the entities are.)
	var view: Node = world.camera.get_parent() if world.get("camera") != null else self
	view.add_child.call_deferred(_mesh_holder)
	RenderingServer.frame_pre_draw.connect(_place_meshes)


func _exit_tree() -> void:
	if RenderingServer.frame_pre_draw.is_connected(_place_meshes):
		RenderingServer.frame_pre_draw.disconnect(_place_meshes)
	if is_instance_valid(_mesh_holder):
		_mesh_holder.queue_free()


## From the world's extras (again, if they change). p_saved: save_state()'s
## (or a time in seconds into the phases).
func setup(p_extras: Dictionary, p_saved = {}) -> void:
	var p_time := -1.0
	var saved_orbit := {}
	if p_saved is float or p_saved is int:
		p_time = float(p_saved)
	elif p_saved is Dictionary:
		p_time = float(p_saved.get("day_time", -1.0))
		saved_orbit = p_saved.get("orbit", {}) if p_saved.get("orbit") is Dictionary else {}
	on = bool(p_extras.get("day_cycle", false))
	phases.clear()
	var list = p_extras.get("day_phases")
	if not list is Array or (list as Array).is_empty():
		list = WorldSettings.default_phases()
	for p in list:
		if p is Dictionary:
			var phase := WorldSettings.new_phase(str(p.get("kind", "other")))
			phase.merge(p, true)
			phase.duration = maxf(float(phase.duration), 1.0)
			phases.append(phase)
	starts.resize(phases.size())
	length = 0.0
	for i in phases.size():
		starts[i] = length
		length += float(phases[i].duration)
	_base.clear()
	for key in ["sky_color", "horizon_color", "sun_color", "ambient"]:
		_base[key] = p_extras.get(key, WorldSettings.by_key(key).default)
	_sky_now = _base.duplicate()
	var up := deg_to_rad(float(p_extras.get("sun_height", 52.7)))
	var turn := deg_to_rad(float(p_extras.get("sun_turn", 37.9)))
	_fixed_sun = Vector3(cos(up) * cos(turn), sin(up), cos(up) * sin(turn))
	_noon = Vector3(cos(turn), 0.0, sin(turn))
	_rise = Vector3.UP.cross(_noon).normalized()
	_peak = clampf(up, 0.05, PI / 2.0)
	_make_trips()
	time = fposmod(p_time, length) if p_time >= 0.0 else float(phases[0].duration) * START_AT
	orbits = null
	if on and int(p_extras.get("sky_mode", 0)) == 1:
		orbits = Orbits.new()
		orbits.setup(p_extras)
		orbits.load_state(saved_orbit)
		orbit_speed = float(p_extras.get("orbit_speed", 1.0))
		orbit_pull = float(p_extras.get("orbit_pull", 10.0))
		for key in ["night_sky", "night_horizon", "night_ambient"]:
			_night[key] = p_extras.get(key, WorldSettings.by_key(key).default)
		_base_gravity = float(p_extras.get("gravity", 120.0))
		var home := orbits.settings_of(orbits.home_id)
		_home_surface = float(home.mass) / maxf(pow(float(home.radius), 2.0), 1e-4)
	world.terrain.material.set_shader_parameter("sky_bodies_on", on)
	_set_meshes({})
	_clear_rocks()
	_bodies_now.clear()
	_set_cloud_look(0.0, 0.0, Color.WHITE)
	if not on:
		world.terrain.material.set_shader_parameter("star_amount", 0.0)
		world.terrain.material.set_shader_parameter("water_light", 1.0)
		return
	_refresh(true)


## What to save (and send to those joining): setup()'s p_saved.
func save_state() -> Dictionary:
	var out := {"day_time": time}
	if orbits != null:
		out["orbit"] = orbits.save_state()
	return out


func _refresh(p_jump: bool) -> void:
	if orbits != null:
		_apply_orbits(p_jump)
	else:
		_apply(p_jump)


## The sky of where you are changed (world.gd apply_extras(): a biome's).
func sky_changed(p_extras: Dictionary) -> void:
	for key in _base:
		if p_extras.has(key):
			_sky_now[key] = p_extras[key]


func update(p_delta: float) -> void:
	if not on:
		return
	_delta = p_delta * speed
	if orbits != null:
		orbits.advance(p_delta * speed * orbit_speed)
		_apply_orbits(false)
		if _map_layer != null and _map_layer.visible:
			_map_layer.get_node("Panel/Map").queue_redraw()
		return
	time = fposmod(time + p_delta * speed, length)
	_apply(false)


## Jumps to p_time seconds into the cycle (orbits: of the system's time;
## gravity runs there from where it is, or from the start if that's later).
func set_time(p_time: float) -> void:
	if orbits != null:
		if orbits.motion == 1 and p_time < orbits.t:
			orbits.reset()
		orbits.advance(p_time - orbits.t)
		orbits.t = p_time
	else:
		time = fposmod(p_time, length)
	if on:
		_refresh(true)


## The time as a fraction of the whole cycle (0 .. 1: the first phase's
## start). Orbits: of the brightest sun's day (0 it rises, 0.25 midday, 0.5
## it sets, 0.75 midnight).
func fraction() -> float:
	if orbits != null:
		return fposmod(_main_angle / TAU, 1.0)
	return time / length if length > 0.0 else 0.0


## The kind of the phase that has the most say now ("day", "night", "dusk",
## ...), or "" when there's no day and night.
func phase_name() -> String:
	if on and orbits != null:
		return _orbit_phase
	return str(phases[current].get("kind", "")) if on and current < phases.size() else ""


## Whether it's night: the light from the sun (or moon) is dim, or it's down.
func is_night() -> bool:
	return on and daylight < NIGHT_BELOW


## Each phase with a say now, and how much: [[phase index, weight]...]
## (one, or two while one fades into the next).
func weights_at(p_time: float) -> Array:
	var n := phases.size()
	var i := _phase_at(p_time)
	var into := p_time - starts[i]
	var left := float(phases[i].duration) - into
	var next := (i + 1) % n
	var prev := (i - 1 + n) % n
	var fade_out := _fade(i)
	var fade_in := _fade(prev)
	if n > 1 and left < fade_out * 0.5:
		var w := smoothstep(0.0, 1.0, (fade_out * 0.5 - left) / fade_out)  # (0 .. 0.5 by the end)
		return [[i, 1.0 - w], [next, w]]
	if n > 1 and into < fade_in * 0.5:
		var w := smoothstep(0.0, 1.0, 0.5 + into / fade_in)  # (0.5 .. 1)
		return [[prev, 1.0 - w], [i, w]]
	return [[i, 1.0]]


## Phase i's fade into the next: at most either one's length.
func _fade(p_i: int) -> float:
	var next := (p_i + 1) % phases.size()
	return minf(float(phases[p_i].get("fade", 0.0)), minf(float(phases[p_i].duration), float(phases[next].duration)))


func _phase_at(p_time: float) -> int:
	for i in range(phases.size() - 1, -1, -1):
		if p_time >= starts[i]:
			return i
	return 0


## What crosses the sky in phase i (a phase showing nothing: what came
## before it), or NOTHING if no phase shows anything.
func _arc_body(p_i: int) -> int:
	var n := phases.size()
	for k in n:
		var body := int(phases[(p_i - k + n) % n].get("body", NOTHING))
		if body != NOTHING:
			return body
	return NOTHING


func _make_trips() -> void:
	var n := phases.size()
	_trips.clear()
	_trips.resize(n)
	var bodies := []
	for i in n:
		bodies.append(_arc_body(i))
	if bodies.all(func(b) -> bool: return b == NOTHING):
		for i in n:
			_trips[i] = [0.0, -1.0, false]
		return
	if bodies.all(func(b) -> bool: return b == bodies[0]):
		for i in n:
			_trips[i] = [0.0, length, true]
		return
	# Runs of the same thing, round the end of the list too.
	for i in n:
		var first := i
		while bodies[(first - 1 + n) % n] == bodies[i]:
			first = (first - 1 + n) % n
		var trip_length := 0.0
		var k := first
		while bodies[k] == bodies[i]:
			trip_length += float(phases[k].duration)
			k = (k + 1) % n
			if k == first:
				break
		_trips[i] = [starts[first], trip_length, false]


## Where phase i's thing in the sky is at p_time (towards it).
func body_dir(p_i: int, p_time: float) -> Vector3:
	var trip: Array = _trips[p_i]
	var trip_length: float = trip[1]
	if trip_length <= 0.0:
		return _fixed_sun
	var angle: float
	if trip[2]:
		angle = TAU * fposmod(p_time - trip[0], length) / length
	else:
		# Before it rises and after it sets (while a phase fades): below.
		var spare := (length - trip_length) * 0.5
		var offset := fposmod(p_time - trip[0] + spare, length) - spare
		angle = PI * offset / trip_length
	var over := _noon * cos(_peak) + Vector3.UP * sin(_peak)
	return (_rise * cos(angle) + over * sin(angle)).normalized()


## How much of the light reaches the ground from a thing in direction p_dir
## (fading out as it sets).
static func _up_amount(p_dir: Vector3) -> float:
	return smoothstep(-0.03, 0.12, p_dir.y)


static func _color(p_value) -> Color:
	if p_value is Color:
		return p_value
	if p_value is Vector3:
		return Color(p_value.x, p_value.y, p_value.z)
	return Color.WHITE


## The biome's tint for a key: its value against the world's own.
func _tint(p_key: String) -> Color:
	var now = _sky_now.get(p_key)
	var base = _base.get(p_key)
	if now is float or now is int:
		return Color.WHITE * clampf(float(now) / maxf(float(base), 0.02), 0.0, 4.0)
	var a := _color(now)
	var b := _color(base)
	return Color(clampf(a.r / maxf(b.r, 0.02), 0.0, 4.0), clampf(a.g / maxf(b.g, 0.02), 0.0, 4.0), clampf(a.b / maxf(b.b, 0.02), 0.0, 4.0))


static func _v3(p_color: Color) -> Vector3:
	return Vector3(p_color.r, p_color.g, p_color.b)


## Everything to the terrain's material (and the light's direction to the
## sun's shadows; p_jump: at once).
func _apply(p_jump: bool) -> void:
	var weights := weights_at(time)
	var sky_color := Color(0, 0, 0)
	var horizon := Color(0, 0, 0)
	var light := Color(0, 0, 0)
	var ambient := 0.0
	var stars := 0.0
	var day := 0.0
	var best := -1.0
	var best_dir := _fixed_sun
	var bodies := []  # [dir, radius, color with alpha, shape]
	var meshes := {}
	var most := -1.0
	for pair in weights:
		var i: int = pair[0]
		var w: float = pair[1]
		var p: Dictionary = phases[i]
		if w > most:
			most = w
			current = i
		var dir := body_dir(i, time)
		var up := _up_amount(dir) if _trips[i][1] > 0.0 else 1.0
		var strength := float(p.daylight) * up
		sky_color += _color(p.sky_color) * w
		horizon += _color(p.horizon_color) * w
		light += _color(p.light_color) * strength * w
		ambient += float(p.ambient) * w
		stars += float(p.stars) * w
		day += strength * w
		if strength * w > best:
			best = strength * w
			best_dir = dir
		var shape := int(p.get("body", NOTHING))
		if SkyMeshes.is_mesh(shape):
			# Turning slowly, lit from the front.
			meshes["phase%d" % i] = {"shape": shape, "dir": dir, "size": BODY_RADIUS * float(p.body_size),
				"basis": Basis(Vector3.UP, TAU * time / 60.0), "light_dir": -dir,
				"light_color": _color(p.light_color) * maxf(float(p.daylight), 0.5), "glow": 0.0, "alpha": w, "tint": _color(p.body_color)}
		elif shape != NOTHING:
			var c := _color(p.body_color)
			c.a = w
			bodies.append([dir, BODY_RADIUS * float(p.body_size), c, shape, Vector4()])
	_star_spin = TAU * fraction()
	_set_meshes(meshes)
	_send(sky_color, horizon, light, ambient, stars, day, best_dir, bodies, p_jump)


## p_dir lifted to at least LOWEST_LIGHT above the horizon.
func _above_ground(p_dir: Vector3) -> Vector3:
	if p_dir.y >= LOWEST_LIGHT:
		return p_dir
	var flat := Vector3(p_dir.x, 0.0, p_dir.z)
	flat = flat.normalized() if flat.length() > 1e-4 else _noon
	return (flat * sqrt(1.0 - LOWEST_LIGHT * LOWEST_LIGHT) + Vector3.UP * LOWEST_LIGHT).normalized()


## The sky worked out (by the phases or the orbits) to the terrain's
## material, and the light's direction to the shadows. p_bodies: [dir,
## radius, color with alpha, shape, lit] each, drawn in that order.
func _send(sky_color: Color, horizon: Color, light: Color, ambient: float, stars: float, day: float, best_dir: Vector3, bodies: Array, p_jump: bool) -> void:
	daylight = day
	# Lit from whatever's brightest, never from along the ground, and
	# turning at most LIGHT_TURN a second (one light handing over to
	# another across the sky sweeps over, rather than the shadows snapping).
	var lit := _above_ground(best_dir)
	if not p_jump and _delta > 0.0:
		var angle := light_dir.angle_to(lit)
		var most := LIGHT_TURN * _delta
		if angle > most:
			var axis := light_dir.cross(lit)
			if (light_dir + lit).length() < 0.2 or (light_dir + lit).y < 0.0 or axis.length() < 1e-4:
				axis = light_dir.cross(Vector3.UP)  # (over the top)
				if axis.length() < 1e-4:
					axis = _rise
			lit = _above_ground(light_dir.rotated(axis.normalized(), most))
	light_dir = lit
	var m: ShaderMaterial = world.terrain.material
	var sky_tint := _tint("sky_color")
	_sky_sent = sky_color * sky_tint
	var horizon_tint := _tint("horizon_color")
	m.set_shader_parameter("sky_color", _v3(sky_color * sky_tint))
	m.set_shader_parameter("horizon_color", _v3(horizon * horizon_tint))
	m.set_shader_parameter("sun_color", _v3(light * _tint("sun_color")))
	m.set_shader_parameter("ambient_strength", clampf(ambient * _tint("ambient").r, 0.0, 1.0))
	m.set_shader_parameter("star_amount", stars)
	m.set_shader_parameter("water_light", clampf(0.25 + 0.6 * day + ambient, 0.0, 1.0))
	m.set_shader_parameter("sky_axis", _noon)
	m.set_shader_parameter("sky_spin", _star_spin)
	var dirs := PackedVector4Array()
	var colors := PackedVector4Array()
	var shapes := PackedInt32Array()
	var lits := PackedVector4Array()
	for k in MAX_SKY_BODIES:
		if k < bodies.size():
			var b: Array = bodies[k]
			dirs.append(Vector4(b[0].x, b[0].y, b[0].z, b[1]))
			colors.append(Vector4(b[2].r, b[2].g, b[2].b, b[2].a))
			shapes.append(b[3])
			lits.append(b[4])
		else:
			dirs.append(Vector4(0, 1, 0, BODY_RADIUS))
			colors.append(Vector4())
			shapes.append(NOTHING)
			lits.append(Vector4())
	m.set_shader_parameter("sky_body_count", mini(bodies.size(), MAX_SKY_BODIES))
	m.set_shader_parameter("sky_bodies", dirs)
	m.set_shader_parameter("sky_body_colors", colors)
	m.set_shader_parameter("sky_body_shapes", shapes)
	m.set_shader_parameter("sky_body_lit", lits)
	# The light's direction: the shadows follow it (and the terrain's
	# sun_direction switches with them; sun_shadows.gd).
	m.set_shader_parameter("sun_direction", lit)  # (smoothly; the shadow maps follow in steps)
	var shadows = world.sun_shadows
	if shadows == null:
		pass
	elif p_jump or not bool(world.graphics.get("sun_shadows", true)):
		if p_jump or lit.angle_to(shadows.sun) >= shadows.SUN_STEP:
			shadows.set_sun_now(lit)
	else:
		shadows.request_sun(lit)


# --- Orbits -----------------------------------------------------------------

## Where something at p_angle on the sky's path is (0 rising, PI/2 highest).
func _path_dir(p_angle: float) -> Vector3:
	var over := _noon * cos(_peak) + Vector3.UP * sin(_peak)
	return (_rise * cos(p_angle) + over * sin(p_angle)).normalized()


## The orbits' map (x, y on it, z out of it) to the sky as seen from the
## home world now: its map plane is the sky's path, and it turns with the
## home world (a rotation: also turns mesh bodies).
func sky_basis() -> Basis:
	var s := orbits.spin_angle()
	var over := _noon * cos(_peak) + Vector3.UP * sin(_peak)
	return Basis(_path_dir(s + PI / 2.0), _path_dir(s), over.cross(_rise))


func _apply_orbits(p_jump: bool) -> void:
	var o := orbits
	var home := o.position_of(o.home_id)
	var to_sky := sky_basis()
	# Each body as seen from home: [dir, distance, angular radius, path angle].
	var seen := {}
	for id in o.ids():
		if id == o.home_id:
			continue
		var rel := o.position_of(id) - home
		var dist := maxf(rel.length(), 0.01)
		var a := o.spin_angle() - atan2(rel.y, rel.x) + PI / 2.0
		seen[id] = [(to_sky * rel).normalized(), dist, asin(minf(o.radius_of(id) / dist, 1.0)), a]
	var light := Color(0, 0, 0)
	var day := 0.0
	# The light comes from a blend of what's bright, weighted so the
	# brightest has nearly all the say, but handing over smoothly when
	# another overtakes it (no jumping from one to the other).
	var dir_sum := Vector3.ZERO
	var lit_sum := 0.0
	var sky_sum := Color(0, 0, 0)
	var horizon_sum := Color(0, 0, 0)
	var ambient_sum := 0.0
	var sunset_sum := Color(0, 0, 0)
	var sunset_w := 0.0
	var main := -1.0
	var main_y := -1.0
	_main_angle = 0.0
	for id in seen:
		var b := o.settings_of(id)
		if not b.shines:
			continue
		var dir: Vector3 = seen[id][0]
		var dist: float = seen[id][1]
		var size: float = seen[id][2]
		var amount := float(b.brightness) * pow(Orbits.LIGHT_DISTANCE / dist, 2.0)
		# Eclipses: what's nearer and in front of it covers some of it.
		for other in seen:
			if other == id or seen[other][1] >= dist:
				continue
			var gap: float = dir.angle_to(seen[other][0])
			var other_size: float = seen[other][2]
			if gap < size + other_size:
				var cover := clampf((size + other_size - gap) / (2.0 * minf(size, other_size) + 1e-6), 0.0, 1.0)
				amount *= 1.0 - cover * minf(1.0, pow(other_size / maxf(size, 1e-6), 2.0))
		var strength := minf(amount, 3.0) * _up_amount(dir)
		light += _color(b.color) * strength
		day += strength
		dir_sum += dir * pow(strength, 4.0)
		if amount > main:
			main = amount
			main_y = dir.y
			_main_angle = seen[id][3]
		var w := smoothstep(-0.05, 0.25, dir.y) * clampf(amount, 0.0, 1.0)
		lit_sum += w
		sky_sum += _color(b.sky_color) * w
		horizon_sum += _color(b.horizon_color) * w
		ambient_sum += float(b.ambient) * w
		var sw := maxf(smoothstep(-0.2, 0.0, dir.y) - smoothstep(0.02, 0.3, dir.y), 0.0) * clampf(amount, 0.0, 1.0)
		sunset_sum += _color(b.sunset_color) * sw
		sunset_w += sw
	# What the sky shows, and moons' and planets' light.
	var bodies := []  # [distance, entry]
	var reflected := Color(0, 0, 0)
	var reflected_day := 0.0
	var meshes := {}
	for id in seen:
		var b := o.settings_of(id)
		var dir: Vector3 = seen[id][0]
		var size: float = seen[id][2]
		var color := _color(b.color)
		var lit := Vector4()
		var sun_dir := -dir
		var sun_color := Color.WHITE
		if not b.shines:
			# Lit by each sun: the part of its lit side turned to us.
			var at := o.position_of(id)
			var most := 0.0
			for s_id in o.ids():
				var sb := o.settings_of(s_id)
				if s_id == id or not sb.shines:
					continue
				var to_sun := o.position_of(s_id) - at
				var caught := minf(float(sb.brightness) * pow(Orbits.LIGHT_DISTANCE / maxf(to_sun.length(), 0.01), 2.0), 3.0)
				var facing := (1.0 + to_sun.normalized().dot((home - at).normalized())) * 0.5
				# (At most a usual full moon's, however big and near.)
				var sent := REFLECT * minf(caught, 1.0) * facing * clampf(pow(size / 0.02, 2.0), 0.0, 1.0) * _up_amount(dir)
				reflected += color * _color(sb.color) * sent
				reflected_day += sent
				dir_sum += dir * pow(sent, 4.0)
				if caught > most:
					most = caught
					sun_dir = (to_sky * to_sun).normalized()
					sun_color = _color(sb.color) * clampf(caught, 0.15, 1.5)
					lit = Vector4(sun_dir.x, sun_dir.y, sun_dir.z, 1.0 if int(b.shape) == MOON else 0.0)
			color *= clampf(most, 0.15, 1.5)
		color.a = 1.0
		var shape := int(b.shape)
		if SkyMeshes.is_mesh(shape):
			var spin := float(b.mesh_spin)
			var own := Basis(Vector3.BACK, deg_to_rad(float(b.mesh_turn))) * Basis(Vector3.RIGHT, deg_to_rad(float(b.mesh_tilt))) \
					* Basis(Vector3.RIGHT, PI / 2.0) * Basis(Vector3.UP, TAU * o.t / spin if spin > 0.0 else 0.0)
			meshes["body%d" % id] = {"shape": shape, "dir": dir, "size": maxf(size, LEAST_RADIUS), "basis": to_sky * own,
				"light_dir": sun_dir, "light_color": sun_color, "glow": 1.0 if b.shines else 0.0, "alpha": 1.0, "tint": _color(b.color)}
		elif shape != NOTHING:
			bodies.append([seen[id][1], [dir, maxf(size, LEAST_RADIUS), color, shape, lit]])
	# All the moons together at most MOST_REFLECTED, and all the light at
	# most MOST_LIGHT (many big moons, suns close by: bright, not blinding).
	if reflected_day > MOST_REFLECTED:
		reflected *= MOST_REFLECTED / reflected_day
		reflected_day = MOST_REFLECTED
	light += reflected
	day += reflected_day
	var brightest := maxf(light.r, maxf(light.g, light.b))
	if brightest > MOST_LIGHT:
		light *= MOST_LIGHT / brightest
	# The biggest-looking few, drawn far to near (nearer in front).
	bodies.sort_custom(func(x, y) -> bool: return x[1][1] > y[1][1])
	bodies = bodies.slice(0, MAX_SKY_BODIES)
	bodies.sort_custom(func(x, y) -> bool: return x[0] > y[0])
	var entries := []
	for e in bodies:
		entries.append(e[1])
	var dark := 1.0 - minf(lit_sum, 1.0)
	var k := maxf(lit_sum, 1.0)
	var sky_color: Color = _color(_night.night_sky) * dark + sky_sum / k
	var horizon: Color = _color(_night.night_horizon) * dark + horizon_sum / k
	var sunset := sunset_sum / maxf(sunset_w, 1e-6)
	var sunset_amount := clampf(sunset_w, 0.0, 1.0)
	horizon = horizon.lerp(sunset, sunset_amount * 0.85)
	sky_color = sky_color.lerp(sunset * 0.6, sunset_amount * 0.25)
	var ambient := float(_night.night_ambient) * dark + ambient_sum / k
	if main < 0.0:
		_orbit_phase = "night"
	elif main_y > 0.17:
		_orbit_phase = "day"
	elif main_y > -0.12:
		_orbit_phase = "dawn" if cos(_main_angle) > 0.0 else "dusk"
	else:
		_orbit_phase = "night"
	var best_dir := dir_sum.normalized() if dir_sum.length() > 1e-12 else light_dir
	_star_spin = o.spin_angle()
	_set_meshes(meshes)
	# Clouds: seen from outside (a haze among the bodies), or round you.
	var sky := {"sky": sky_color, "horizon": horizon, "light": light, "ambient": ambient,
		"stars": 1.0 - clampf(lit_sum * 1.5, 0.0, 1.0), "day": day, "lit": clampf(lit_sum, 0.0, 1.0)}
	entries = _apply_clouds(sky, entries, home, to_sky)
	_bodies_now.clear()
	for id in o.ids():
		var b := o.settings_of(id)
		var d := 0.0 if id == o.home_id else float(seen[id][1])
		var cloud_r := float(b.cloud_radius) if int(b.cloud) != 0 else -1.0
		_bodies_now[str(b.name).strip_edges().to_lower()] = {"up": id != o.home_id and seen[id][0].y > 0.0, "distance": d, "inside": d < cloud_r}
	_send(sky.sky, sky.horizon, sky.light, sky.ambient, sky.stars, sky.day, best_dir, entries, p_jump)
	_apply_pull(seen)


# --- Meshes in the sky ---------------------------------------------------------

## The meshes to show now (key -> shape, dir, size (angular radius), basis,
## light_dir, light_color, glow, alpha, tint): made, lit, or taken away.
func _set_meshes(p_meshes: Dictionary) -> void:
	if _mesh_holder == null:
		return
	for key in _meshes.keys():
		if not p_meshes.has(key) or int(_meshes[key].shape) != int(p_meshes[key].shape):
			_meshes[key].node.queue_free()
			_meshes.erase(key)
	for key in p_meshes:
		var want: Dictionary = p_meshes[key]
		if not _meshes.has(key):
			var node := SkyMeshes.make(int(want.shape))
			_mesh_holder.add_child(node)
			_meshes[key] = {"node": node}
		var have: Dictionary = _meshes[key]
		have.merge(want, true)
		SkyMeshes.set_light(have.node, want.light_dir, want.light_color, want.glow, want.alpha, want.tint)


## Each mesh far off in its direction from the camera, its size in the sky
## its angular size (just before drawing: wherever the camera ended up).
func _place_meshes() -> void:
	if world == null or world.camera == null:
		return
	var eye: Vector3 = world.camera.global_position
	for id in _rocks:
		var node: Node3D = _rocks[id].node
		if node.is_inside_tree():
			node.global_position = eye  # (its pieces placed round it: _place_rocks())
	for key in _meshes:
		var mesh: Dictionary = _meshes[key]
		if not mesh.has("dir") or not mesh.node.is_inside_tree():
			continue
		var scale := MESH_DISTANCE * tan(float(mesh.size))
		mesh.node.global_transform = Transform3D((mesh.basis as Basis).orthonormalized().scaled(Vector3.ONE * scale), eye + mesh.dir * MESH_DISTANCE)


## Your gravity: the home world's own (stronger if it has grown), less the
## pull of what's overhead (more under your feet), times orbit_pull.
func _apply_pull(p_seen: Dictionary) -> void:
	var o := orbits
	var surface := o.mass_of(o.home_id) / maxf(pow(o.radius_of(o.home_id), 2.0), 1e-4)
	var lift := 0.0
	for id in p_seen:
		var dist: float = p_seen[id][1]
		lift += o.mass_of(id) / (dist * dist) / maxf(surface, 1e-6) * p_seen[id][0].y
	var g := _base_gravity * clampf(surface / maxf(_home_surface, 1e-6) * clampf(1.0 - orbit_pull * lift, 0.1, 3.0), 0.1, 10.0)
	if absf(g - float(world.gravity)) > 0.002 * g:
		world.gravity = g
		if world.terrain.is_world_open():
			world.terrain.gravity = g


# --- Clouds (sky_clouds.gd) ------------------------------------------------------

## The sky now, for what depends on it (spawner.gd's rules): your gravity
## against the world's own, the daylight, the sky's color, and each body
## by name (lower case): {up (above your horizon), distance (map units),
## inside (you're inside its cloud)}.
func sky_now() -> Dictionary:
	var g := 1.0
	if orbits != null and _base_gravity > 0.0:
		g = float(world.gravity) / _base_gravity
	return {"gravity": g, "daylight": daylight if on else 1.0, "sky_color": _sky_sent, "bodies": _bodies_now}


## Each body's cloud as seen from home: a haze from outside is one more
## thing in the sky (p_entries, returned with them); round you, the sky
## (p_sky: sky, horizon, light, ambient, stars, day, lit) turns to its
## inside's. Rocks: placed (_place_rocks()).
func _apply_clouds(p_sky: Dictionary, p_entries: Array, p_home: Vector3, p_to_sky: Basis) -> Array:
	var o := orbits
	var fog := 0.0
	var wisps := 0.0
	var wisp_color := Color.WHITE
	var hazes := []
	var with_rocks := {}
	var star := o.brightest_star()
	var sun_dir := Vector3.UP
	var sun_color := Color.WHITE
	if not star.is_empty():
		sun_dir = (p_to_sky * (o.position_of(int(star.id)) - p_home)).normalized()
		sun_color = _color(star.color)
	for id in o.ids():
		var b := o.settings_of(id)
		var kind := SkyClouds.kind(int(b.cloud))
		if kind.is_empty():
			continue
		var radius := maxf(float(b.cloud_radius), 0.01)
		var rel := o.position_of(id) - p_home
		var d := rel.length()
		var color := _color(b.cloud_color)
		var inside := SkyClouds.inside_of(int(b.cloud))
		# How far in: 0 at its edge, 1 from depth in.
		var amount := 1.0 - smoothstep(radius * (1.0 - float(inside.depth)), radius, d)
		if kind.has("haze"):
			var haze: Dictionary = kind.haze
			if amount < 1.0 and d > 1e-4:
				# From outside: a soft glow, as big as it looks (its own light,
				# and what the suns light of it).
				var size := asin(minf(radius / d, 1.0)) if d > radius else PI * 0.45
				var glow := float(haze.get("glow", 0.6)) + 0.4 * float(p_sky.lit)
				var c := color * glow
				c.a = (1.0 - amount) * clampf(glow, 0.0, 1.0)
				hazes.append([d, [(p_to_sky * rel).normalized(), size, c, HAZE, Vector4(float(haze.get("wisps", 0.5)), float(haze.get("edge", 0.7)), float(id % 17), 0.0)]])
		if amount > 0.0:
			# Round you: the sky its inside's.
			var bright := maxf(clampf(float(p_sky.lit), 0.15, 1.0), float(kind.get("haze", {}).get("glow", 0.0)) * 0.45)
			if kind.has("haze"):
				p_sky.sky = (p_sky.sky as Color).lerp(color * float(inside.sky) * bright, amount)
				p_sky.horizon = (p_sky.horizon as Color).lerp(color * float(inside.horizon) * bright, amount)
			var light: Color = p_sky.light
			var strength := maxf(light.r, maxf(light.g, light.b))
			light = light * lerpf(1.0, float(inside.light), amount)
			light = light.lerp(color * strength * float(inside.light), float(inside.light_tint) * amount)
			p_sky.light = light
			p_sky.day = float(p_sky.day) * lerpf(1.0, float(inside.light), amount)
			p_sky.ambient = float(p_sky.ambient) * lerpf(1.0, float(inside.ambient), amount)
			p_sky.stars = float(p_sky.stars) * lerpf(1.0, float(inside.stars), amount)
			if float(inside.fog) * amount > fog:
				fog = float(inside.fog) * amount
			if float(inside.wisps) * amount > wisps:
				wisps = float(inside.wisps) * amount
				wisp_color = color * bright
		if kind.has("rocks"):
			with_rocks[id] = true
			_place_rocks(id, b, kind, p_home, p_to_sky, sun_dir, sun_color)
	for id in _rocks.keys():
		if not with_rocks.has(id):
			_rocks[id].node.queue_free()
			_rocks.erase(id)
	_set_cloud_look(fog, wisps, wisp_color)
	if hazes.is_empty():
		return p_entries
	# (The hazes behind the bodies: drawn first. MAX_SKY_BODIES in all.)
	hazes.sort_custom(func(x, y) -> bool: return x[0] > y[0])
	var out := []
	for h in hazes:
		out.append(h[1])
	out.append_array(p_entries)
	if out.size() > MAX_SKY_BODIES:
		out = out.slice(out.size() - MAX_SKY_BODIES)
	return out


## The terrain's haze round you (a cloud you're in): p_fog its thickness,
## p_wisps how much of its patchiness shows, in p_color.
func _set_cloud_look(p_fog: float, p_wisps: float, p_color: Color) -> void:
	var m: ShaderMaterial = world.terrain.material
	m.set_shader_parameter("cloud_fog", p_fog)
	m.set_shader_parameter("cloud_wisps", p_wisps)
	m.set_shader_parameter("cloud_wisp_color", _v3(p_color))


func _clear_rocks() -> void:
	for id in _rocks:
		_rocks[id].node.queue_free()
	_rocks.clear()


## A rock cloud's pieces: each far off in its direction from you, as big
## as it looks (sky_clouds.gd), lit by the brightest sun.
func _place_rocks(p_id: int, p_body: Dictionary, p_kind: Dictionary, p_home: Vector3, p_to_sky: Basis, p_sun_dir: Vector3, p_sun_color: Color) -> void:
	var rocks: Dictionary = p_kind.rocks
	if not _rocks.has(p_id) or int(_rocks[p_id].kind) != int(p_body.cloud):
		if _rocks.has(p_id):
			_rocks[p_id].node.queue_free()
		var layout := SkyClouds.rock_layout(rocks, p_id * 7919 + int(p_body.cloud))
		var node := SkyClouds.make_rocks(rocks, layout.size())
		if _mesh_holder != null:
			_mesh_holder.add_child(node)
		_rocks[p_id] = {"node": node, "layout": layout, "kind": int(p_body.cloud)}
	var entry: Dictionary = _rocks[p_id]
	var node: MultiMeshInstance3D = entry.node
	var radius := maxf(float(p_body.cloud_radius), 0.01)
	var centre := orbits.position_of(p_id)
	var d := centre.distance_to(p_home)
	# Too small to see at all: hidden.
	node.visible = d < radius or asin(minf(radius / maxf(d, 1e-4), 1.0)) > 0.004
	var color := SkyClouds.piece_color(rocks, _color(p_body.cloud_color))
	var material := node.material_override as ShaderMaterial
	material.set_shader_parameter("light_dir", p_sun_dir)
	material.set_shader_parameter("light_color", Vector3(p_sun_color.r, p_sun_color.g, p_sun_color.b))
	material.set_shader_parameter("tint", color)
	if not node.visible:
		return
	var plane := p_to_sky * orbits.cloud_basis(p_body, orbits.t)
	var spin := orbits.t * 0.3
	var mm := node.multimesh
	var layout: Array = entry.layout
	for i in layout.size():
		var piece: Array = layout[i]
		var at: Vector3 = centre + orbits.cloud_basis(p_body, orbits.t) * ((piece[0] as Vector3) * radius) - p_home
		var dist := at.length()
		var piece_r := float(piece[1]) * radius
		if dist < piece_r * SkyClouds.NEAREST:
			mm.set_instance_transform(i, Transform3D(Basis.from_scale(Vector3.ZERO), Vector3.ZERO))
			continue
		var dir := (p_to_sky * at) / dist
		var angle := maxf(asin(minf(piece_r / dist, 1.0)), LEAST_PIECE)
		var scale := MESH_DISTANCE * tan(angle)
		var turn: Basis = plane * (piece[2] as Basis) * Basis(Vector3.UP, spin * (0.5 + float(i % 5) * 0.2))
		mm.set_instance_transform(i, Transform3D(turn.orthonormalized().scaled(Vector3.ONE * scale), dir * MESH_DISTANCE))
		mm.set_instance_color(i, Color(piece[3], piece[3], piece[3]))


## The orbits' map over the game (M), showing where everything is now.
func toggle_map() -> void:
	if orbits == null:
		world._notify("No orbits in this world (world menu, Sky tab: Driven by Orbits).")
		return
	if _map_layer == null:
		_map_layer = CanvasLayer.new()
		_map_layer.layer = 9
		add_child(_map_layer)
		var panel := PanelContainer.new()
		panel.name = "Panel"
		panel.set_anchors_preset(Control.PRESET_FULL_RECT)
		for side in [SIDE_LEFT, SIDE_TOP, SIDE_RIGHT, SIDE_BOTTOM]:
			panel.set_anchor(side, 0.12 if side in [SIDE_LEFT, SIDE_TOP] else 0.88)
		panel.mouse_filter = Control.MOUSE_FILTER_IGNORE
		var style := StyleBoxFlat.new()
		style.bg_color = Color(0.02, 0.03, 0.06, 0.85)
		style.set_corner_radius_all(8)
		panel.add_theme_stylebox_override("panel", style)
		_map_layer.add_child(panel)
		var map := OrbitMap.new()
		map.name = "Map"
		map.mouse_filter = Control.MOUSE_FILTER_IGNORE
		panel.add_child(map)
		map.show_live(orbits)
		map.view_tilt = 0.5  # (a little from the side: tilted orbits show)
		_map_layer.visible = false
	_map_layer.visible = not _map_layer.visible
	if _map_layer.visible:
		(_map_layer.get_node("Panel/Map") as OrbitMap).fit()
