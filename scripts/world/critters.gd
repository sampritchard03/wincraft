extends Node3D
## Critters: the little creatures that come and go round you, too many and
## too small to be bodies each (creatures.gd's are): each is a point the
## script moves, drawn as one of a MultiMesh's instances. They're not saved:
## they're about wherever you are, at their time of day.
##
## Each kind is in creatures.gd KINDS ("critter:<kind>": KINDS below), so G
## drops one (Shift+G picks it) and the world menu's Entities tab has spawn
## rules for them, as for creatures (spawner.gd calls spawn_kind()). Little
## worms and starchildren can be picked up with E (survival: an inventory
## item, ITEMS) and let go again with the right button.
##
##   birds         by day: flocks flying as boids, now and then landing to
##                 hop and peck about, a short flight here and there; come
##                 near (running, from farther) and they're off. A bird on
##                 the ground eats a worm it sees (the early bird...).
##   worms         night to early morning: little worms come up out of the
##                 ground (WORM_GROUND) and wiggle about; once the sun's up
##                 they dig back down.
##   starmen       at night: flying like birds, faster, high, leaving glowing
##                 trails, lighting what they pass.
##   starchildren  at night: little starmen, drifting slowly near the ground
##                 as fireflies do, glowing. Frogs catch them with their
##                 tongues (forg.gd: take_starchild()) and glow a while.
##   fish          in water (the sea, lakes, poured water: SculptTerrain's
##                 water), and only there: schools swimming as boids, as
##                 birds fly, darting off from you. Left on land (the
##                 water gone, or dropped there) a fish flops about, back
##                 into water if it lands in some, else gone after a while.
##
## Their light (starmen, starchildren, and anything in the "glowing" group
## with a glow_light(): a glowing frog) goes to the terrain as its script
## lights (SculptTerrain.set_script_lights()): it lights the ground, the
## bodies, and a frez's sense of light (frez.gd) as star does.
##
## Their looks are placeholders made in code (placeholder_mesh.gd), unless
## there's a model for one (MODELS: a .glb there is used in its place).

const Placeholder := preload("res://scripts/objects/entities/placeholder_mesh.gd")
const ChainBody := preload("res://scripts/objects/entities/chain_body.gd")
## Models in place of the placeholders, used if the file's there. Colours
## as an entity's (vertex colours: entity.gdshader), facing -z, upright;
## each is fitted to its placeholder's size (its longest side) and middle.
## A bird: its wings up (and gliding); "bird_down" (its wings down) and
## "bird_sit" (sitting, wings folded) if they're there, else "bird" for
## those too. A fish: one mesh. A night worm: rigged, one mesh for all of it
## (chain_body.gd: a chain of bones from its head, the root, to its tail).
const MODELS := {
	"bird": "res://assets/entities/critters/bird.glb",
	"bird_down": "res://assets/entities/critters/bird_down.glb",
	"bird_sit": "res://assets/entities/critters/bird_sit.glb",
	"fish": "res://assets/entities/critters/fish.glb",
	"night_worm": "res://assets/entities/critters/night_worm.glb",
}
const Entity := preload("res://scripts/objects/entities/entity.gd")
const Sounds := preload("res://scripts/world/sounds.gd")

## Sizes are made for a player 16 voxels tall, and scaled to the world's.
const MADE_FOR := 16.0
## Night for critters: the daylight under this.
const NIGHT := 0.3

# --- Birds ---------------------------------------------------------------------------
## Flocks about at once by day, birds in one, how far round you (player
## heights) they come and go.
const FLOCKS := 3
const FLOCK_SIZE := Vector2i(4, 11)
const BIRD_RANGE := 70.0
## Flying: speed (player heights a second), height above the ground, how
## long a flock flies before it lands, sits before it's off again (seconds).
const BIRD_SPEED := 5.0
const BIRD_HEIGHT := Vector2(7.0, 16.0)
const FLY_TIME := Vector2(12.0, 30.0)
const SIT_TIME := Vector2(15.0, 45.0)
## You this near a bird on the ground (player heights) and they're off;
## farther, running.
const STARTLE := 3.5
const STARTLE_RUNNING := 7.0

# --- Worms ---------------------------------------------------------------------------
const WORMS := 16
const WORM_RANGE := 28.0
const WORM_SEGMENTS := 6
## Out while the daylight is under this (from night to early morning).
const WORM_DARK := 0.45
const WORM_SPEED := 0.25
## What they come up out of.
const WORM_GROUND := ["grass", "dirt", "sand"]

# --- Starfolk ------------------------------------------------------------------------
## Out while the daylight is under this.
const STAR_DARK := NIGHT
const STARMEN := 5
const STARMAN_SPEED := 13.0
const STARMAN_RANGE := 80.0
const TRAIL_POINTS := 28
const TRAIL_EVERY := 0.03  # seconds between a trail's points
const STARCHILDREN := 22
const STARCHILD_RANGE := 26.0
const STARCHILD_SPEED := 0.5
const STAR_COLOR := Color(1.0, 0.88, 0.55)

# --- Fish ----------------------------------------------------------------------------
## Speed (player heights a second), and darting off (as fast again); you
## this near (player heights) and they dart. How far round you they're kept.
const FISH_SPEED := 1.8
const FISH_DART := 2.6
const FISH_FLEE := 3.5
const FISH_RANGE := 45.0
## How far under the surface and over the bottom they keep (player heights).
const FISH_KEEP := 0.1
## Out of water this long (seconds) and a fish flops; flopping this long, gone.
const FISH_DRY := 0.4
const FISH_GASP := 12.0

## The kinds (creatures.gd KINDS' "scene" for each: "critter:" + kind).
const KINDS := ["bird", "night_worm", "starman", "starchild", "fish"]
## Kinds that can be picked up: kind -> its item's name (survival_tools.gd
## STACKING).
const ITEMS := {"night_worm": "Night worm", "starchild": "Starchild", "bird": "Bird", "fish": "Fish"}
## What each leaves hit (survival's left button: world.gd): a block and how
## much of it.
const REMAINS := {"night_worm": ["slime", 6.0], "starchild": ["star", 6.0], "bird": ["flesh", 6.0], "fish": ["flesh", 6.0]}
## Ones let go or dropped stay about this long (seconds) before the time of
## day sends them off.
const PLACED_STAY := 40.0

var world: Node  # world.gd
var birds: Array = []  # {p, v, state ("fly", "land", "ground", "hop", "flit"), flock, to, t, ...}
var flocks: Array = []  # {goal, timer, landing, id}
var worms: Array = []  # {p, dir, segs, state ("rise", "out", "sink"), t, wig}
var starmen: Array = []  # {p, v, trail, trail_t, goal, goal_t}
var starchildren: Array = []  # {p, v, t, ground_t, ground_y, fade}
var fish: Array = []  # {p, v, school, wig, state ("swim", "flop"), dry, t, turn}
var schools: Array = []  # {id, goal, timer}

var _bird_up: MultiMeshInstance3D
var _bird_down: MultiMeshInstance3D
var _bird_sit: MultiMeshInstance3D
var _starman_mm: MultiMeshInstance3D
var _starchild_mm: MultiMeshInstance3D
var _trails: MeshInstance3D
var _fish_mm: MultiMeshInstance3D
var _fish_flop_mm: MultiMeshInstance3D
var _school_ids := 0
var _flock_ids := 0
var _spawn_t := 0.0
var _player_was := Vector3.INF
var _player_speed := 0.0  # (player heights a second)


func _init(p_world: Node) -> void:
	name = "Critters"
	world = p_world


func _ready() -> void:
	var bird_up := _model_mesh("bird", _bird_mesh(1.4))
	_bird_up = _multimesh(bird_up, 64)
	_bird_down = _multimesh(_model_mesh("bird_down", null, _model_mesh("bird", _bird_mesh(-1.0))), 64)
	_bird_sit = _multimesh(_model_mesh("bird_sit", null, _model_mesh("bird", _bird_mesh(0.0, true))), 64)
	_starman_mm = _multimesh(_star_mesh(2.2, 6, 5.0, Color(1.0, 0.95, 0.75)), STARMEN)
	_starman_mm.set_instance_shader_parameter("glow", Color(STAR_COLOR.r, STAR_COLOR.g, STAR_COLOR.b, 1.2))
	_starchild_mm = _multimesh(_star_mesh(0.7, 4, 1.5, Color(1.0, 0.92, 0.6)), STARCHILDREN)
	_starchild_mm.set_instance_shader_parameter("glow", Color(STAR_COLOR.r, STAR_COLOR.g, STAR_COLOR.b, 1.0))
	var fish_mesh := _model_mesh("fish", _fish_mesh())
	_fish_mm = _multimesh(fish_mesh, 32, true)
	_fish_flop_mm = _multimesh(fish_mesh, 8, true)
	_trails = MeshInstance3D.new()
	_trails.name = "Trails"
	_trails.mesh = ImmediateMesh.new()
	_trails.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	_trails.extra_cull_margin = 16384.0
	var look := StandardMaterial3D.new()
	look.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	look.vertex_color_use_as_albedo = true
	look.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	look.blend_mode = BaseMaterial3D.BLEND_MODE_ADD
	look.cull_mode = BaseMaterial3D.CULL_DISABLED
	look.no_depth_test = false
	_trails.material_override = look
	add_child(_trails)


## p_water: each instance has the water's surface over it (_fill()'s
## p_surfaces): what's under it is seen through the water (entity.gdshader).
func _multimesh(p_mesh: Mesh, p_count: int, p_water := false) -> MultiMeshInstance3D:
	var mm := MultiMesh.new()
	mm.transform_format = MultiMesh.TRANSFORM_3D
	mm.use_custom_data = p_water
	mm.mesh = p_mesh
	mm.instance_count = p_count
	mm.visible_instance_count = 0
	var node := MultiMeshInstance3D.new()
	node.multimesh = mm
	node.material_override = Entity.model_material_variant("multi") if p_water else Entity.model_material()
	node.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	node.extra_cull_margin = 16384.0  # (instances anywhere round you)
	add_child(node)
	return node


# --- Placeholder looks (voxels, for a player MADE_FOR tall; facing -z) -------------

## p_kind's model's mesh (MODELS), fitted to p_like's size and middle; else
## p_like (null: p_fallback).
static func _model_mesh(p_kind: String, p_like: Mesh, p_fallback: Mesh = null) -> Mesh:
	var path: String = MODELS.get(p_kind, "")
	var like := p_like if p_like != null else p_fallback
	if path == "" or not ResourceLoader.exists(path):
		return like
	var scene := load(path) as PackedScene
	if scene == null:
		return like
	var root := scene.instantiate()
	var found := root.find_children("*", "MeshInstance3D", true, false)
	var source: Mesh = (found[0] as MeshInstance3D).mesh if not found.is_empty() else null
	root.free()
	if source == null or like == null:
		return source if source != null else like
	var from := source.get_aabb()
	var to := like.get_aabb()
	var k := to.get_longest_axis_size() / maxf(from.get_longest_axis_size(), 1e-4)
	var out := ArrayMesh.new()
	for surface in source.get_surface_count():
		var arrays := source.surface_get_arrays(surface)
		var verts: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
		for i in verts.size():
			verts[i] = (verts[i] - from.get_center()) * k + to.get_center()
		arrays[Mesh.ARRAY_VERTEX] = verts
		arrays[Mesh.ARRAY_BONES] = null
		arrays[Mesh.ARRAY_WEIGHTS] = null
		out.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	return out


static func _bird_mesh(p_wings: float, p_folded := false) -> Mesh:
	var tool := Placeholder.begin()
	var brown := Color(0.45, 0.32, 0.22)
	Placeholder.ball(tool, Vector3.ZERO, 0.8, brown, 0.0, 0, 6, 8)
	Placeholder.ball(tool, Vector3(0, 0.45, -0.75), 0.5, brown.lightened(0.15), 0.0, 0, 5, 8)
	Placeholder.spike(tool, Vector3(0, 0.4, -1.15), Vector3(0, 0.35, -1.6), 0.15, Color(0.95, 0.75, 0.2))
	Placeholder.spike(tool, Vector3(0, 0.1, 0.6), Vector3(0, 0.25, 1.7), 0.3, brown.darkened(0.3))
	for side in [-1.0, 1.0]:
		if p_folded:
			Placeholder.spike(tool, Vector3(side * 0.5, 0.2, -0.3), Vector3(side * 0.6, 0.25, 1.0), 0.25, brown.darkened(0.2))
		else:
			Placeholder.spike(tool, Vector3(side * 0.4, 0.2, -0.2), Vector3(side * 2.6, p_wings, 0.3), 0.35, brown.darkened(0.2))
	return Placeholder.finish(tool)


static func _fish_mesh() -> Mesh:
	var tool := Placeholder.begin()
	var c := Color(0.56, 0.66, 0.74)
	Placeholder.ball(tool, Vector3(0, 0, -0.35), 0.42, c.lightened(0.1), 0.0, 0, 6, 8)
	Placeholder.ball(tool, Vector3(0, 0, 0.15), 0.36, c, 0.0, 0, 6, 8)
	Placeholder.ball(tool, Vector3(0, 0, 0.55), 0.22, c.darkened(0.15), 0.0, 0, 5, 8)
	# (its tail fin, a fin on its back, its eyes)
	Placeholder.spike(tool, Vector3(0, 0, 0.7), Vector3(0, 0.5, 1.2), 0.14, c.darkened(0.35))
	Placeholder.spike(tool, Vector3(0, 0, 0.7), Vector3(0, -0.5, 1.2), 0.14, c.darkened(0.35))
	Placeholder.spike(tool, Vector3(0, 0.3, -0.25), Vector3(0, 0.62, 0.25), 0.1, c.darkened(0.3))
	for side in [-1.0, 1.0]:
		Placeholder.ball(tool, Vector3(side * 0.3, 0.1, -0.58), 0.08, Color(0.05, 0.05, 0.06), 0.0, 0, 4, 6)
	return Placeholder.finish(tool)


static func _ball_mesh(p_radius: float, p_color: Color) -> Mesh:
	var tool := Placeholder.begin()
	Placeholder.ball(tool, Vector3.ZERO, p_radius, p_color, 0.0, 0, 5, 8)
	return Placeholder.finish(tool)


static func _star_mesh(p_radius: float, p_points: int, p_reach: float, p_color: Color) -> Mesh:
	var tool := Placeholder.begin()
	Placeholder.ball(tool, Vector3.ZERO, p_radius, p_color, 0.0, 0, 6, 8)
	for k in p_points:
		var a := float(k) / p_points * TAU
		var dir := Vector3(cos(a), sin(a), 0.0) if k % 2 == 0 else Vector3(cos(a), sin(a) * 0.4, sin(a)).normalized()
		Placeholder.spike(tool, dir * p_radius * 0.6, dir * p_reach, p_radius * 0.35, p_color)
	return Placeholder.finish(tool)


# --- Each frame ----------------------------------------------------------------------

func _height() -> float:
	return float(world.player_height)


## The daylight now (1 without day and night).
func daylight() -> float:
	var dc = world.day_cycle
	return float(dc.daylight) if dc != null and dc.on else 1.0


func _player() -> Vector3:
	return world.player.global_position if world.player != null else world.camera.global_position


func _physics_process(p_delta: float) -> void:
	if world == null or world.terrain == null or not world.terrain.is_world_open():
		return
	var h := _height()
	var me := _player()
	if _player_was != Vector3.INF:
		var moved := Vector2(me.x - _player_was.x, me.z - _player_was.z).length()
		_player_speed = lerpf(_player_speed, moved / maxf(p_delta, 1e-4) / h, 0.2)
	_player_was = me
	_birds_step(p_delta, me, h)
	_worms_step(p_delta, me, h)
	_starmen_step(p_delta, me, h)
	_starchildren_step(p_delta, me, h)
	_fish_step(p_delta, me, h)


func _process(_delta: float) -> void:
	if world == null or world.camera == null:
		return
	var h := _height()
	_draw_birds(h)
	_draw_worms(h)
	_draw_stars(h)
	_draw_fish(h)
	_send_lights(h)


## The ground under p_at (from p_up above it, down p_down), or null.
func _ground(p_at: Vector3, p_up: float, p_down: float):
	return world.terrain.raycast(p_at + Vector3.UP * p_up, Vector3.DOWN, p_up + p_down)


func _solid(p_at: Vector3) -> bool:
	return world.terrain.get_density(p_at) > 0.0


## A spot on the ground p_near .. p_far (player heights) from p_from, or null.
func _ground_spot(p_from: Vector3, p_near: float, p_far: float, h: float):
	var a := randf() * TAU
	var d := randf_range(p_near, p_far) * h
	var at := p_from + Vector3(cos(a) * d, 0.0, sin(a) * d)
	return _ground(at, h * 30.0, h * 60.0)


## How many of p_kind ("critter:bird", or "bird") are within p_reach
## (across the ground) of p_at.
func count_near(p_kind: String, p_at: Vector3, p_reach: float) -> int:
	var n := 0
	for c in _list(p_kind.trim_prefix("critter:")):
		if _flat(c.p - p_at) < p_reach:
			n += 1
	return n


func _list(p_kind: String) -> Array:
	match p_kind:
		"bird":
			return birds
		"night_worm":
			return worms
		"starman":
			return starmen
		"starchild":
			return starchildren
		"fish":
			return fish
	return []


## Makes p_count of p_kind ("critter:bird", or "bird") at p_at (on the
## ground there): a flock of birds (sitting, or now and then flying in), a
## few worms up out of the ground, starmen up in the sky, starchildren
## drifting. p_placed: put there (dropped, let go), not spawned: they stay
## about a while whatever the time of day (PLACED_STAY).
func spawn_kind(p_kind: String, p_at: Vector3, p_count := 1, p_placed := false) -> void:
	var h := _height()
	var until := Time.get_ticks_msec() * 0.001 + (PLACED_STAY if p_placed else 0.0)
	match p_kind.trim_prefix("critter:"):
		"bird":
			_new_flock(p_at, h, not p_placed and randf() < 0.3, p_count)
		"night_worm":
			for k in p_count:
				var g = _ground_spot(p_at, 0.0, 1.5 if p_count > 1 else 0.0, h) if k > 0 else _ground(p_at, h, h * 3.0)
				if g != null:
					_new_worm(g, h, until)
		"starman":
			for k in p_count:
				var p: Vector3 = p_at + Vector3.UP * h * (3.0 if p_placed else randf_range(10.0, 25.0)) + Vector3(randf_range(-2, 2), 0, randf_range(-2, 2)) * h
				starmen.append({"p": p, "v": Vector3(randf_range(-1, 1), 0, randf_range(-1, 1)).normalized() * STARMAN_SPEED * h * 0.5,
						"trail": [], "trail_t": 0.0, "goal": p, "goal_t": 0.0, "until": until})
		"fish":
			_new_school(p_at, h, p_count, until)
		"starchild":
			for k in p_count:
				var p: Vector3 = p_at + Vector3.UP * h * randf_range(0.4, 1.5) + (Vector3(randf_range(-1, 1), 0, randf_range(-1, 1)) * h * 1.5 if k > 0 else Vector3.ZERO)
				starchildren.append({"p": p, "v": Vector3.ZERO, "t": randf() * 10.0,
						"ground_t": 0.0, "ground_y": p_at.y, "fade": 1.0 if p_placed else 0.0, "until": until})


## How far from you a critter of p_kind goes away (its spawn rules'
## despawn distance: spawner.gd; p_default with none).
func _gone_past(p_kind: String, p_default: float) -> float:
	return world.spawner.critter_despawn("critter:" + p_kind, p_default) if world.get("spawner") != null else p_default


## Whether p_c (a starman, a starchild, a worm) was put there a while
## ago enough for the time of day to send it off.
static func _due(p_c: Dictionary) -> bool:
	return Time.get_ticks_msec() * 0.001 >= float(p_c.get("until", 0.0))


## The critter p_from looks at along p_dir within p_reach that can be
## picked up (ITEMS): {"kind", "entry" (its own), "distance"}, or {}.
## Little things are easy to miss: anything within PICK_SLACK of the line
## counts.
const PICK_SLACK := 0.15  # player heights
func aimed(p_from: Vector3, p_dir: Vector3, p_reach: float) -> Dictionary:
	var h := _height()
	var best := {}
	var best_d := p_reach
	for kind in ITEMS:
		for c in _list(kind):
			if kind == "night_worm" and c.state != "out":
				continue
			var to: Vector3 = c.p - p_from
			var along := to.dot(p_dir)
			if along < 0.0 or along > best_d:
				continue
			if (to - p_dir * along).length() < PICK_SLACK * h + along * 0.03:
				best_d = along
				best = {"kind": kind, "entry": c, "distance": along}
	return best


## Takes a critter away (picked up: aimed()'s): whether it was there.
func take(p_aimed: Dictionary) -> bool:
	var list := _list(str(p_aimed.get("kind", "")))
	if not list.has(p_aimed.get("entry")):
		return false
	list.erase(p_aimed.entry)
	return true


# --- Birds ---------------------------------------------------------------------------

func _new_flock(p_spot: Vector3, h: float, p_flying: bool, p_count := -1) -> void:
	_flock_ids += 1
	var flock := {"id": _flock_ids, "goal": p_spot + Vector3.UP * h * randf_range(BIRD_HEIGHT.x, BIRD_HEIGHT.y),
			"timer": randf_range(FLY_TIME.x, FLY_TIME.y) if p_flying else randf_range(SIT_TIME.x, SIT_TIME.y),
			"sitting": not p_flying, "leaving": false}
	flocks.append(flock)
	for k in (p_count if p_count > 0 else randi_range(FLOCK_SIZE.x, FLOCK_SIZE.y)):
		var bird := {"flock": flock.id, "t": randf() * 3.0, "flap": randf() * TAU, "face": Vector3.FORWARD.rotated(Vector3.UP, randf() * TAU)}
		if p_flying:
			bird.p = flock.goal + Vector3(randf_range(-3, 3), randf_range(-1, 1), randf_range(-3, 3)) * h
			bird.v = Vector3(randf_range(-1, 1), 0, randf_range(-1, 1)).normalized() * BIRD_SPEED * h
			bird.state = "fly"
		else:
			var g = _ground_spot(p_spot, 0.0, 3.0, h)
			bird.p = g if g != null else p_spot
			bird.v = Vector3.ZERO
			bird.state = "ground"
		birds.append(bird)


func _flock(p_id: int) -> Dictionary:
	for f in flocks:
		if f.id == p_id:
			return f
	return {}


## The whole flock off (from p_from: away from it).
func _take_off(p_flock: Dictionary, p_from: Vector3, h: float) -> void:
	p_flock.sitting = false
	p_flock.timer = randf_range(FLY_TIME.x, FLY_TIME.y)
	var away := Vector3.ZERO
	for b in birds:
		if b.flock == p_flock.id:
			away += b.p
	var n := maxi(birds.filter(func(b): return b.flock == p_flock.id).size(), 1)
	away = away / n - p_from
	away.y = 0.0
	away = away.normalized() if away.length_squared() > 1e-4 else Vector3.FORWARD.rotated(Vector3.UP, randf() * TAU)
	p_flock.goal = p_from + away * h * 25.0 + Vector3.UP * h * randf_range(BIRD_HEIGHT.x, BIRD_HEIGHT.y)
	var ground = _ground(p_flock.goal, h * 30.0, h * 60.0)
	if ground != null:
		p_flock.goal.y = maxf(p_flock.goal.y, ground.y + h * BIRD_HEIGHT.x)
	for b in birds:
		if b.flock == p_flock.id and b.state != "fly":
			b.state = "fly"
			b.v = (away + Vector3.UP * randf_range(1.0, 1.8)).normalized() * BIRD_SPEED * h * randf_range(0.8, 1.2)


func _birds_step(p_delta: float, p_me: Vector3, h: float) -> void:
	var light := daylight()
	var gone := _gone_past("bird", BIRD_RANGE * h * 1.3)
	# The flocks: where they're going, when they land and take off.
	for f in flocks.duplicate():
		var members := birds.filter(func(b): return b.flock == f.id)
		if members.is_empty():
			flocks.erase(f)
			continue
		var center := Vector3.ZERO
		for b in members:
			center += b.p
		center /= members.size()
		if _flat(center - p_me) > gone:
			for b in members:
				birds.erase(b)
			flocks.erase(f)
			continue
		f.timer -= p_delta
		if f.sitting:
			# You near one: they're all off.
			var reach := (STARTLE_RUNNING if _player_speed > 2.5 else STARTLE) * h
			for b in members:
				if b.state == "ground" and b.p.distance_to(p_me) < reach:
					_take_off(f, p_me, h)
					break
			if f.sitting and f.timer <= 0.0:
				_take_off(f, center, h)
			continue
		if light < NIGHT and not f.leaving:
			# (dusk: they fly off, out of range, and are gone)
			f.leaving = true
			f.goal = p_me + (center - p_me).normalized() * BIRD_RANGE * h * 2.0 + Vector3.UP * h * BIRD_HEIGHT.y
		if f.leaving:
			continue
		if center.distance_to(f.goal) < h * 6.0:
			# (there: somewhere else, or down to land)
			if f.timer <= 0.0:
				var spot = _ground(f.goal, h * 10.0, h * 60.0)
				if spot != null and not _solid(spot + Vector3.UP * h * 0.5):
					f.sitting = true
					f.timer = randf_range(SIT_TIME.x, SIT_TIME.y)
					for b in members:
						var g = _ground_spot(spot, 0.0, 3.5, h)
						b.state = "land"
						b.to = g if g != null else spot
					continue
			var next = _ground_spot(p_me, 10.0, BIRD_RANGE * 0.7, h)
			if next != null:
				f.goal = next + Vector3.UP * h * randf_range(BIRD_HEIGHT.x, BIRD_HEIGHT.y)
	# Each bird.
	for b in birds:
		b.flap += p_delta * (18.0 if b.state in ["fly", "land", "flit"] else 0.0)
		match b.state:
			"fly":
				_boid(b, p_delta, h)
			"land", "flit":
				var to: Vector3 = b.to - b.p
				var d := to.length()
				if d < h * 0.15:
					b.p = b.to
					b.v = Vector3.ZERO
					b.state = "ground"
					b.t = randf_range(0.5, 3.0)
				else:
					var speed := minf(BIRD_SPEED * h * (0.7 if b.state == "flit" else 1.0), d * 2.5 + h)
					var want := to / d * speed
					# (coming down from above: a glide in)
					if d > h * 2.0 and b.state == "land":
						want.y = maxf(want.y, -BIRD_SPEED * h * 0.5)
					b.v = b.v.lerp(want, clampf(p_delta * 4.0, 0.0, 1.0))
					b.p += b.v * p_delta
					if b.v.length_squared() > 1e-3:
						b.face = Vector3(b.v.x, 0, b.v.z).normalized() if Vector2(b.v.x, b.v.z).length() > 1e-3 else b.face
			"ground":
				_ground_bird(b, p_delta, h)
			"hop":
				b.t += p_delta / 0.22
				var s := minf(b.t, 1.0)
				b.p = b.from.lerp(b.to, s) + Vector3.UP * sin(s * PI) * h * 0.12
				if s >= 1.0:
					b.state = "ground"
					b.t = randf_range(0.3, 2.5)


## A flying bird: with its flock (apart, alike, together), towards its goal,
## up off the ground.
func _boid(b: Dictionary, p_delta: float, h: float) -> void:
	var f := _flock(b.flock)
	var goal: Vector3 = f.get("goal", b.p)
	var apart := Vector3.ZERO
	var align := Vector3.ZERO
	var together := Vector3.ZERO
	var n := 0
	for o in birds:
		if o == b or o.flock != b.flock or o.state != "fly":
			continue
		var d: Vector3 = b.p - o.p
		var dl := d.length()
		if dl < h * 4.0:
			n += 1
			align += o.v
			together += o.p
			if dl < h * 1.2 and dl > 1e-3:
				apart += d / (dl * dl) * h
	var steer := Vector3.ZERO
	if n > 0:
		steer += (align / n - b.v) * 0.6
		steer += (together / n - b.p) * 0.5
		steer += apart * BIRD_SPEED * 1.5
	steer += (goal - b.p).normalized() * BIRD_SPEED * h * 0.6
	# (the ground ahead: up)
	if _solid(b.p + b.v * 0.6 + Vector3.DOWN * h * 0.5):
		steer += Vector3.UP * BIRD_SPEED * h * 3.0
	b.v += steer * p_delta
	var speed: float = b.v.length()
	var cap := BIRD_SPEED * h * 1.3
	if speed > cap:
		b.v *= cap / speed
	elif speed < BIRD_SPEED * h * 0.6:
		b.v = b.v.normalized() * BIRD_SPEED * h * 0.6 if speed > 1e-3 else Vector3.FORWARD * BIRD_SPEED * h * 0.6
	b.p += b.v * p_delta


## A bird on the ground: pecking, hopping about, a short flight now and
## then; a worm near: it goes for it.
func _ground_bird(b: Dictionary, p_delta: float, h: float) -> void:
	b.t -= p_delta
	# The early bird: a worm out near it.
	for w in worms:
		if w.state == "out" and w.p.distance_to(b.p) < h * 2.5:
			if w.p.distance_to(b.p) < h * 0.25:
				w.state = "eaten"
				b.t = 1.0
			elif b.t <= 0.0:
				_hop(b, w.p, h)
			return
	if b.t > 0.0:
		return
	var roll := randf()
	if roll < 0.12:
		# A short flight.
		var g = _ground_spot(b.p, 2.0, 7.0, h)
		if g != null:
			b.state = "flit"
			b.to = g
			b.v = Vector3.UP * BIRD_SPEED * h * 0.6
			return
	if roll < 0.7:
		var g = _ground_spot(b.p, 0.2, 0.9, h)
		if g != null and absf(g.y - b.p.y) < h * 0.5:
			_hop(b, g, h)
			return
	b.face = b.face.rotated(Vector3.UP, randf_range(-1.5, 1.5))
	b.t = randf_range(0.4, 2.0)


func _hop(b: Dictionary, p_to: Vector3, _h: float) -> void:
	b.state = "hop"
	b.from = b.p
	b.to = p_to
	b.t = 0.0
	var flat := Vector3(p_to.x - b.p.x, 0, p_to.z - b.p.z)
	if flat.length_squared() > 1e-4:
		b.face = flat.normalized()


func _draw_birds(h: float) -> void:
	var lists := [[], [], []]  # wings up, down, folded
	var size := h / MADE_FOR
	for b in birds:
		var basis: Basis
		if b.state in ["fly", "land", "flit"] and b.v.length_squared() > 1e-3:
			basis = Basis.looking_at(b.v.normalized(), Vector3.UP if absf(b.v.normalized().y) < 0.98 else Vector3.RIGHT)
			lists[0 if sin(b.flap) > 0.0 else 1].append(Transform3D(basis.scaled(Vector3.ONE * size), b.p + Vector3.UP * 0.8 * size))
		else:
			basis = Basis.looking_at(b.face, Vector3.UP)
			# (pecking: a bob now and then)
			var peck := 0.25 * maxf(sin(b.t * 9.0), 0.0) if b.state == "ground" else 0.0
			basis = basis * Basis(Vector3.RIGHT, -peck)
			lists[2].append(Transform3D(basis.scaled(Vector3.ONE * size), b.p + Vector3.UP * 0.8 * size))
	var nodes := [_bird_up, _bird_down, _bird_sit]
	for k in 3:
		_fill(nodes[k], lists[k])


func _fill(p_node: MultiMeshInstance3D, p_list: Array, p_surfaces := []) -> void:
	var mm := p_node.multimesh
	if p_list.size() > mm.instance_count:
		mm.instance_count = p_list.size() * 2
	for i in p_list.size():
		mm.set_instance_transform(i, p_list[i])
		if mm.use_custom_data:
			var top: float = p_surfaces[i] if i < p_surfaces.size() else -INF
			mm.set_instance_custom_data(i, Color(top if top != -INF else -1e9, 0, 0, 0))
	mm.visible_instance_count = p_list.size()


# --- Worms ---------------------------------------------------------------------------

func _new_worm(p_spot: Vector3, h: float, p_until := 0.0) -> void:
	var a := randf() * TAU
	var dir := Vector3(cos(a), 0, sin(a))
	var segs := []
	for k in WORM_SEGMENTS:
		segs.append(p_spot + Vector3.DOWN * h * 0.08 * (k + 1))
	worms.append({"p": p_spot + Vector3.DOWN * h * 0.1, "ground": p_spot, "dir": dir, "segs": segs, "state": "rise",
			"t": 0.0, "wig": randf() * TAU, "stay": randf_range(0.0, 0.08), "ground_t": 0.0, "until": p_until})


func _worms_step(p_delta: float, p_me: Vector3, h: float) -> void:
	var light := daylight()
	var gap := h * 0.07
	var gone := _gone_past("night_worm", WORM_RANGE * h * 1.3)
	for w in worms.duplicate():
		if w.state == "eaten" or _flat(w.p - p_me) > gone:
			worms.erase(w)
			continue
		w.wig += p_delta * 6.0
		match w.state:
			"rise":
				# (up out of the ground)
				w.p = w.p.move_toward(w.ground + Vector3.UP * h * 0.03, h * 0.15 * p_delta)
				if w.p.y >= w.ground.y:
					w.state = "out"
			"out":
				if light > WORM_DARK + w.stay and _due(w):
					w.state = "sink"  # (the sun's up: back down)
				w.dir = w.dir.rotated(Vector3.UP, sin(w.wig * 0.3) * p_delta * 1.5 + randf_range(-1.0, 1.0) * p_delta)
				w.p += w.dir * WORM_SPEED * h * p_delta * (0.6 + 0.4 * sin(w.wig))
				w.ground_t -= p_delta
				if w.ground_t <= 0.0:
					w.ground_t = 0.2
					var g = _ground(w.p, h * 0.6, h * 1.2)
					if g == null:
						w.dir = -w.dir  # (an edge: back)
					else:
						w.ground = g
				w.p.y = move_toward(w.p.y, w.ground.y + h * 0.03, h * p_delta)
			"sink":
				w.p += Vector3.DOWN * h * 0.12 * p_delta
				if w.p.y < w.ground.y - h * 0.5:
					worms.erase(w)
					continue
		# The body after the head.
		var before: Vector3 = w.p
		for k in w.segs.size():
			var d: Vector3 = w.segs[k] - before
			if d.length() > gap:
				w.segs[k] = before + d.normalized() * gap
			before = w.segs[k]


## Each worm's body, bent along it (chain_body.gd), one for each worm
## (made as they're needed, hidden while not).
var _worm_bodies: Array = []

func _draw_worms(h: float) -> void:
	while _worm_bodies.size() < worms.size():
		var body := ChainBody.new()
		add_child(body)
		var scene: PackedScene = load(MODELS.night_worm) if ResourceLoader.exists(MODELS.night_worm) else null
		if scene == null or not body.setup_model(scene):
			var radii := PackedFloat32Array()
			for k in WORM_SEGMENTS + 1:
				radii.append(0.6 if k == 0 else 0.55 * (1.0 - 0.08 * k))
			body.setup_tube(WORM_SEGMENTS + 1, 0.07 * MADE_FOR, radii, Color(0.85, 0.45, 0.5), Color(0.8, 0.42, 0.47))
		_worm_bodies.append(body)
	for i in _worm_bodies.size():
		var body: Node3D = _worm_bodies[i]
		body.visible = i < worms.size()
		if not body.visible:
			continue
		var w: Dictionary = worms[i]
		var side: Vector3 = Vector3(w.dir.z, 0, -w.dir.x)
		var points := PackedVector3Array([w.p])
		for k in w.segs.size():
			points.append(w.segs[k] + side * sin(w.wig - k * 1.1) * h * 0.02)
		body.pose(points)


# --- Starfolk ------------------------------------------------------------------------

func _starmen_step(p_delta: float, p_me: Vector3, h: float) -> void:
	var light := daylight()
	var gone := _gone_past("starman", STARMAN_RANGE * h * 1.4)
	for s in starmen.duplicate():
		if _flat(s.p - p_me) > gone or (light > STAR_DARK + 0.1 and _due(s) and _flat(s.p - p_me) > h * 40.0):
			starmen.erase(s)
			continue
		s.goal_t -= p_delta
		if s.goal_t <= 0.0 or s.p.distance_to(s.goal) < h * 5.0:
			s.goal_t = randf_range(2.0, 6.0)
			var g = _ground_spot(p_me, 5.0, STARMAN_RANGE * 0.7, h)
			if g != null:
				# (mostly high; now and then a swoop down low)
				s.goal = g + Vector3.UP * h * (randf_range(1.5, 4.0) if randf() < 0.25 else randf_range(10.0, 28.0))
			if light > STAR_DARK and _due(s):
				s.goal = s.p + (s.p - p_me).normalized() * STARMAN_RANGE * h * 2.0 + Vector3.UP * h * 20.0
		# (as a bird: towards the goal, a little apart from the others)
		var steer: Vector3 = (s.goal - s.p).normalized() * STARMAN_SPEED * h * 1.2
		for o in starmen:
			if o != s and o.p.distance_to(s.p) < h * 3.0:
				steer += (s.p - o.p).normalized() * STARMAN_SPEED * h
		if _solid(s.p + s.v * 0.4):
			steer += Vector3.UP * STARMAN_SPEED * h * 4.0
		s.v += steer * p_delta
		var speed: float = s.v.length()
		if speed > STARMAN_SPEED * h:
			s.v *= STARMAN_SPEED * h / speed
		s.p += s.v * p_delta
		s.trail_t -= p_delta
		if s.trail_t <= 0.0:
			s.trail_t = TRAIL_EVERY
			s.trail.push_front(s.p)
			if s.trail.size() > TRAIL_POINTS:
				s.trail.pop_back()


func _starchildren_step(p_delta: float, p_me: Vector3, h: float) -> void:
	var light := daylight()
	var gone := _gone_past("starchild", STARCHILD_RANGE * h * 1.3)
	for c in starchildren.duplicate():
		if _flat(c.p - p_me) > gone:
			starchildren.erase(c)
			continue
		c.t += p_delta
		var day := light > STAR_DARK and _due(c)
		c.fade = move_toward(c.fade, 0.0 if day else 1.0, p_delta * 0.5)
		if c.fade <= 0.0 and day:
			starchildren.erase(c)
			continue
		c.ground_t -= p_delta
		if c.ground_t <= 0.0:
			c.ground_t = 0.5
			var g = _ground(c.p, h * 0.5, h * 6.0)
			c.ground_y = g.y if g != null else c.p.y - h * 3.0
		# (drifting, wandering, keeping near the ground)
		var wander := Vector3(sin(c.t * 0.7 + c.ground_t), sin(c.t * 1.3) * 0.5, cos(c.t * 0.9)) * STARCHILD_SPEED * h
		var above: float = c.p.y - c.ground_y
		if above < h * 0.4:
			wander.y += STARCHILD_SPEED * h
		elif above > h * 2.5:
			wander.y -= STARCHILD_SPEED * h
		c.v = c.v.lerp(wander, clampf(p_delta, 0.0, 1.0))
		c.p += c.v * p_delta


## How bright a starchild is now (0 .. 1: pulsing, as a firefly).
static func pulse(c: Dictionary) -> float:
	return c.fade * (0.45 + 0.55 * maxf(sin(c.t * 2.2 + float(c.ground_y)), 0.0))


## The starchild nearest p_at within p_reach (voxels): its index, or -1.
func nearest_starchild(p_at: Vector3, p_reach: float) -> int:
	var best := -1
	var best_d := p_reach
	for i in starchildren.size():
		var d := (starchildren[i].p as Vector3).distance_to(p_at)
		if d < best_d:
			best_d = d
			best = i
	return best


## Takes starchild p_index away (caught: forg.gd): where it was.
func take_starchild(p_index: int) -> Vector3:
	if p_index < 0 or p_index >= starchildren.size():
		return Vector3.INF
	var c: Dictionary = starchildren[p_index]
	starchildren.remove_at(p_index)
	return c.p


func _draw_stars(h: float) -> void:
	var size := h / MADE_FOR
	var spin := Time.get_ticks_msec() * 0.001
	var list := []
	for s in starmen:
		list.append(Transform3D(Basis(Vector3.UP, spin * 3.0).scaled(Vector3.ONE * size), s.p))
	_fill(_starman_mm, list)
	list = []
	for c in starchildren:
		list.append(Transform3D(Basis(Vector3.UP, spin + c.t).scaled(Vector3.ONE * size * (0.5 + 0.7 * pulse(c))), c.p))
	_fill(_starchild_mm, list)
	# The trails: ribbons facing the camera, fading to nothing behind.
	var mesh := _trails.mesh as ImmediateMesh
	mesh.clear_surfaces()
	var eye: Vector3 = world.camera.global_position
	var any := false
	for s in starmen:
		if s.trail.size() >= 2:
			any = true
	if not any:
		return
	mesh.surface_begin(Mesh.PRIMITIVE_TRIANGLES)
	for s in starmen:
		var points: Array = [s.p] + s.trail
		for i in points.size() - 1:
			var a: Vector3 = points[i]
			var b: Vector3 = points[i + 1]
			var along := b - a
			if along.length_squared() < 1e-6:
				continue
			var fa := 1.0 - float(i) / (points.size() - 1)
			var fb := 1.0 - float(i + 1) / (points.size() - 1)
			var sa := along.cross(eye - a).normalized() * h * 0.08 * fa
			var sb := along.cross(eye - b).normalized() * h * 0.08 * fb
			var ca := Color(STAR_COLOR.r, STAR_COLOR.g, STAR_COLOR.b, fa * 0.9)
			var cb := Color(STAR_COLOR.r, STAR_COLOR.g, STAR_COLOR.b, fb * 0.9)
			for v in [[a + sa, ca], [a - sa, ca], [b + sb, cb], [a - sa, ca], [b - sb, cb], [b + sb, cb]]:
				mesh.surface_set_color(v[1])
				mesh.surface_add_vertex(v[0])
	mesh.surface_end()


## Their light, and the "glowing" group's, to the terrain (as star's).
func _send_lights(h: float) -> void:
	var lights := PackedVector4Array()
	var colors := PackedColorArray()
	var add := func(p_at: Vector3, p_range: float, p_color: Color) -> void:
		lights.append(Vector4(p_at.x, p_at.y, p_at.z, p_range))
		colors.append(p_color)
	for s in starmen:
		add.call(s.p, h * 5.0, STAR_COLOR * 0.9)
	# (the starchildren nearest you: a few)
	var eye: Vector3 = world.camera.global_position
	var near := starchildren.duplicate()
	near.sort_custom(func(a, b): return (a.p as Vector3).distance_squared_to(eye) < (b.p as Vector3).distance_squared_to(eye))
	for i in mini(near.size(), 10):
		add.call(near[i].p, h * 1.6, STAR_COLOR * (0.5 * pulse(near[i])))
	for node in get_tree().get_nodes_in_group("glowing"):
		if node.has_method("glow_light"):
			var l: Array = node.glow_light()
			if not l.is_empty():
				add.call(l[0], l[1], l[2])
	if lights.is_empty() and _sent_none:
		return
	_sent_none = lights.is_empty()
	world.terrain.set_script_lights(lights, colors)


var _sent_none := false


# --- Fish ----------------------------------------------------------------------------

## The water's surface over p_at, where it's water there (-INF: not).
func _water(p_at: Vector3) -> float:
	return world.terrain.get_water_level(p_at)


## Whether p_at is in water, p_keep under its surface.
func _in_water(p_at: Vector3, p_keep: float) -> bool:
	var top := _water(p_at)
	return top != -INF and p_at.y < top - p_keep


## A school of p_count at p_spot (the bottom under water, or wherever
## they're dropped: on land, flopping).
func _new_school(p_spot: Vector3, h: float, p_count: int, p_until := 0.0) -> void:
	_school_ids += 1
	var school := {"id": _school_ids, "goal": p_spot, "timer": 0.0}
	var top := _water(p_spot + Vector3.UP * h * 0.3)
	var depth := top - p_spot.y if top != -INF else 0.0
	school.goal = p_spot + Vector3.UP * depth * 0.5
	schools.append(school)
	for k in p_count:
		var p: Vector3 = school.goal + Vector3(randf_range(-1, 1), 0, randf_range(-1, 1)) * h * 0.8
		p.y = p_spot.y + depth * randf_range(0.25, 0.75) if depth > 0.0 else p_spot.y + h * 0.3
		if not _in_water(p, 0.0):
			p = school.goal
		var dry := not _in_water(p, 0.0)
		fish.append({"p": p, "v": Vector3(randf_range(-1, 1), 0, randf_range(-1, 1)).normalized() * FISH_SPEED * h * 0.5,
				"school": school.id, "wig": randf() * TAU, "state": "flop" if dry else "swim", "dry": 0.0, "t": 0.0,
				"turn": 1.0 if randf() < 0.5 else -1.0, "until": p_until, "hop": 0.0})


func _school(p_id: int) -> Dictionary:
	for f in schools:
		if f.id == p_id:
			return f
	return {}


func _fish_step(p_delta: float, p_me: Vector3, h: float) -> void:
	if fish.is_empty():
		schools.clear()
		return
	var gone := _gone_past("fish", FISH_RANGE * h * 1.3)
	# The schools: somewhere new now and then (in the water).
	for f in schools.duplicate():
		var members := fish.filter(func(o): return o.school == f.id and o.state == "swim")
		if members.is_empty():
			if not fish.any(func(o): return o.school == f.id):
				schools.erase(f)
			continue
		var center := Vector3.ZERO
		for o in members:
			center += o.p
		center /= members.size()
		f.timer -= p_delta
		if f.timer <= 0.0 or center.distance_to(f.goal) < h * 1.5:
			f.timer = randf_range(4.0, 10.0)
			for k in 6:
				var a := randf() * TAU
				var goal := center + Vector3(cos(a), 0, sin(a)) * h * randf_range(3.0, 10.0) + Vector3.UP * h * randf_range(-1.5, 1.5)
				if _in_water(goal, FISH_KEEP * h) and not _solid(goal - Vector3.UP * FISH_KEEP * h):
					f.goal = goal
					break
	for o in fish.duplicate():
		if _flat(o.p - p_me) > gone:
			fish.erase(o)
			continue
		var speed: float = o.v.length()
		o.wig += p_delta * (4.0 + speed / h * 5.0)
		if o.state == "swim":
			_swim_fish(o, p_delta, p_me, h)
			o.dry = 0.0 if _in_water(o.p, 0.0) else o.dry + p_delta
			if o.dry > FISH_DRY:
				o.state = "flop"
				o.t = 0.0
		else:
			_flop_fish(o, p_delta, h)
			if o.t > FISH_GASP:
				fish.erase(o)


## A swimming fish: with its school (apart, alike, together), towards its
## goal, away from you if you're near, kept in the water (under the
## surface, off the bottom, away from the banks).
func _swim_fish(o: Dictionary, p_delta: float, p_me: Vector3, h: float) -> void:
	var f := _school(o.school)
	var goal: Vector3 = f.get("goal", o.p)
	var apart := Vector3.ZERO
	var align := Vector3.ZERO
	var together := Vector3.ZERO
	var n := 0
	for m in fish:
		if m == o or m.school != o.school or m.state != "swim":
			continue
		var d: Vector3 = o.p - m.p
		var dl := d.length()
		if dl < h * 2.5:
			n += 1
			align += m.v
			together += m.p
			if dl < h * 0.5 and dl > 1e-3:
				apart += d / (dl * dl) * h
	var steer := Vector3.ZERO
	if n > 0:
		steer += (align / n - o.v) * 0.8
		steer += (together / n - o.p) * 0.6
		steer += apart * FISH_SPEED * 1.5
	steer += (goal - o.p).normalized() * FISH_SPEED * h * 0.5
	var cap := FISH_SPEED * h
	var from_me: Vector3 = o.p - (p_me + Vector3.UP * h * 0.5)
	if from_me.length() < FISH_FLEE * h:
		# (you near: darting off)
		steer += from_me.normalized() * FISH_SPEED * h * 6.0
		cap *= FISH_DART
	# Kept in the water: what's ahead looked at.
	var ahead: Vector3 = o.p + o.v.normalized() * h * 0.4 if o.v.length_squared() > 1e-4 else o.p
	var keep := FISH_KEEP * h
	var top := _water(o.p)
	o.top = top  # (drawn seen through the water: _draw_fish())
	if top != -INF and ahead.y > top - keep:
		steer += Vector3.DOWN * FISH_SPEED * h * 4.0  # (not out over the surface)
	# (off the bottom: up, harder the nearer)
	for k in 3:
		if _solid(o.p - Vector3.UP * keep * (k + 1)):
			steer += Vector3.UP * FISH_SPEED * h * (6.0 - k * 1.5)
			break
	var flat_v := Vector3(o.v.x, 0.0, o.v.z)
	var level_ahead: Vector3 = o.p + (flat_v.normalized() * h * 0.4 if flat_v.length_squared() > 1e-4 else Vector3.ZERO)
	if top != -INF:
		level_ahead.y = minf(level_ahead.y, top - keep)  # (the surface isn't a bank)
	if not _in_water(level_ahead, 0.0) or _solid(level_ahead):
		# (a bank ahead: turning away along it)
		steer += flat_v.cross(Vector3.UP).normalized() * o.turn * FISH_SPEED * h * 5.0 - flat_v * 2.0
	elif not _in_water(ahead, keep * 0.5) or _solid(ahead):
		# (the bottom or the surface ahead: level out)
		steer += Vector3(0.0, -o.v.y * 3.0, 0.0)
	o.v += steer * p_delta
	speed_limit(o, cap, FISH_SPEED * h * 0.3)
	var next: Vector3 = o.p + o.v * p_delta
	if _in_water(next, 0.0) and not _solid(next):
		o.p = next
		return
	# (it can't go there: along, level, if it can; else turned round)
	var along: Vector3 = o.p + Vector3(o.v.x, 0.0, o.v.z) * p_delta
	if _in_water(along, 0.0) and not _solid(along):
		o.p = along
		o.v.y = -o.v.y * 0.3  # (off the surface or the bottom)
	else:
		o.v = -o.v * 0.4
		o.turn = -o.turn


## Its speed between p_least and p_most.
static func speed_limit(o: Dictionary, p_most: float, p_least: float) -> void:
	var speed: float = o.v.length()
	if speed > p_most:
		o.v *= p_most / speed
	elif speed < p_least:
		o.v = o.v.normalized() * p_least if speed > 1e-3 else Vector3.FORWARD * p_least


## A fish out of water: falling, flopping about on the ground; into water,
## it swims again.
func _flop_fish(o: Dictionary, p_delta: float, h: float) -> void:
	o.t += p_delta
	o.top = -INF  # (out of the water)
	var gravity: float = world.gravity if "gravity" in world else 120.0
	o.v.y -= gravity * p_delta
	var next: Vector3 = o.p + o.v * p_delta
	if _in_water(next, 0.0):
		o.p = next
		o.v *= 0.3
		o.state = "swim"
		o.dry = 0.0
		return
	var g = _ground(next, h * 0.5, h * 2.0)
	var lie := h * 0.06
	if g != null and next.y <= g.y + lie:
		next.y = g.y + lie
		o.v = Vector3.ZERO
		o.hop -= p_delta
		if o.hop <= 0.0:
			# (a flop: a little hop, any way)
			o.hop = randf_range(0.25, 0.8)
			var a := randf() * TAU
			o.v = Vector3(cos(a), 0, sin(a)) * h * randf_range(0.3, 1.0) + Vector3.UP * h * randf_range(1.0, 2.2)
	elif _solid(next):
		next = o.p
		o.v = Vector3(0, minf(o.v.y, 0.0), 0)
	o.p = next


func _draw_fish(h: float) -> void:
	var swimming := []
	var flopping := []
	var swim_tops := []
	var flop_tops := []
	var size := h / MADE_FOR * 1.4
	for o in fish:
		var v: Vector3 = o.v
		var basis: Basis
		if o.state == "swim":
			var look := v.normalized() if v.length_squared() > 1e-4 else Vector3.FORWARD
			look.y *= 0.5
			basis = Basis.looking_at(look.normalized(), Vector3.UP)
			# (swimming: its body wags)
			basis = basis * Basis(Vector3.UP, sin(o.wig) * 0.3)
			swimming.append(Transform3D(basis.scaled(Vector3.ONE * size), o.p))
			swim_tops.append(o.get("top", -INF))
		else:
			# (on its side, curling)
			var flat := Vector3(v.x, 0, v.z)
			basis = Basis.looking_at(flat.normalized() if flat.length_squared() > 1e-4 else Vector3.FORWARD, Vector3.UP)
			basis = basis * Basis(Vector3.FORWARD, PI * 0.5) * Basis(Vector3.RIGHT, sin(o.t * 14.0) * 0.4)
			flopping.append(Transform3D(basis.scaled(Vector3.ONE * size), o.p + Vector3.UP * size * 0.3))
			flop_tops.append(o.get("top", -INF))
	_fill(_fish_mm, swimming, swim_tops)
	_fill(_fish_flop_mm, flopping, flop_tops)


static func _flat(v: Vector3) -> float:
	return Vector2(v.x, v.z).length()
