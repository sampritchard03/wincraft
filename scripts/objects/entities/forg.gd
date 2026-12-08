extends "res://scripts/objects/entities/creature.gd"
## The frog: hops round to face somewhere new now and then, and every so
## often takes a big leap. Each jump crouches first (jump_start), then plays
## jump while it's in the air. A good shove knocks it over: it flails a
## while, then rolls itself upright (creature.gd, as the chiggin does).
##
## Its animations come with its model (assets/entities/frog/forg.glb, made
## in Blender) and move its skeleton's bones (body, head, legs):
##   idle        sitting, breathing
##   jump_start  crouching for a jump (sped up for a little hop)
##   jump        in the air (and knocked over)
##   head_turn   (optional) played on top; without it, its head bone looks
##               about by itself
##
## It faces along its +z.
##
## At night it catches starchildren (critters.gd) that come near: its
## tongue flicks out and back with one, and it glows a while after
## (GLOW_TIME: bright, then fading), lighting what's round it.

const IDLE := "idle"
const JUMP_START := "jump_start"
const JUMP := "jump"
const HEAD_TURN := "head_turn"

## How long it crouches before a little turning hop (a big leap: the whole
## of jump_start).
@export var hop_crouch := 0.25
@export var hop_up := 10.6
@export var leap_speed := 21.0  # forwards and up, each (scaled with gravity: the same arc, slower)

var target_dir := Vector3.FORWARD
var aim_timer := 0.0
var hop_timer := 0.0
var leap_timer := 0.0
var crouch := -1.0  # >= 0: crouching, it jumps when this runs out
var crouch_leap := false
var jumping := false  # launched and not yet landed

## Catching starchildren: how far its tongue reaches (player heights), how
## long a flick takes (out and back, seconds), how often it looks for one,
## how long it glows after (seconds) and in what colour.
const TONGUE_REACH := 2.0
const TONGUE_TIME := 0.35
const TONGUE_LOOK := 0.3
const GLOW_TIME := 45.0
const GLOW_COLOR := Color(1.0, 0.85, 0.45)
var glow_time := 0.0
var _tongue: MeshInstance3D = null
var _tongue_t := -1.0  # (>= 0: flicking)
var _tongue_to := Vector3.ZERO  # (where it's caught one)
var _tongue_look := 0.0
var _glow_shown := -1.0


func _base_animations() -> Array:
	return [IDLE, JUMP_START, JUMP]


func _head_animation() -> String:
	return HEAD_TURN


func _action() -> String:
	if state != State.UP:
		return JUMP
	if crouch >= 0.0:
		return JUMP_START
	if jumping or air_time > air_delay:
		return JUMP
	return IDLE


func _model_forward() -> Vector3:
	return Vector3.BACK  # (+z)


func _ready() -> void:
	super()
	leap_timer = randf_range(4.0, 15.0)
	add_to_group("glowing")


## Saved with it: how long it's still glowing.
func own_state() -> Dictionary:
	return {"glow": glow_time} if glow_time > 0.0 else {}


func set_own_state(p_state: Dictionary) -> void:
	glow_time = float(p_state.get("glow", 0.0))


## Its mouth (world space).
func _mouth() -> Vector3:
	var r := get_bound_radius()
	return global_position + _forward() * r * 0.6 + _up() * r * 0.15


## A starchild near: its tongue out for it.
func _catch(p_delta: float, p_on_feet: bool) -> void:
	_tongue_look -= p_delta
	if _tongue_t >= 0.0 or _tongue_look > 0.0 or not p_on_feet or jumping or crouch >= 0.0:
		return
	_tongue_look = TONGUE_LOOK
	var w := get_tree().get_first_node_in_group("world")
	if w == null or w.get("critters") == null:
		return
	var i: int = w.critters.nearest_starchild(_mouth(), TONGUE_REACH * _player_height())
	if i < 0:
		return
	_tongue_to = w.critters.take_starchild(i)
	_tongue_t = 0.0
	Sounds.play_at(w, Sounds.step_sound(""), _mouth(), -10.0, 2.2)


## The tongue's flick, and its glow.
func _process(p_delta: float) -> void:
	super(p_delta)
	if _tongue_t >= 0.0:
		_tongue_t += p_delta / TONGUE_TIME
		if _tongue == null:
			_tongue = MeshInstance3D.new()
			var box := BoxMesh.new()
			box.size = Vector3(1, 1, 1)
			_tongue.mesh = box
			var look := StandardMaterial3D.new()
			look.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
			look.albedo_color = Color(0.95, 0.45, 0.55)
			_tongue.material_override = look
			_tongue.top_level = true
			_tongue.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
			add_child(_tongue)
		var out := sin(clampf(_tongue_t, 0.0, 1.0) * PI)  # (out, and back)
		var from := _mouth()
		var tip := from.lerp(_tongue_to, out)
		var along := tip - from
		_tongue.visible = along.length() > 0.05
		if _tongue.visible:
			var width := get_bound_radius() * 0.12
			_tongue.global_transform = Transform3D(Basis.looking_at(along.normalized(), Vector3.UP if absf(along.normalized().y) < 0.98 else Vector3.RIGHT).scaled(Vector3(width, width, along.length())), from + along * 0.5)
		if _tongue_t >= 1.0:
			_tongue_t = -1.0
			_tongue.visible = false
			glow_time = GLOW_TIME  # (swallowed it)
	if glow_time > 0.0:
		glow_time = maxf(glow_time - p_delta, 0.0)
	var amount := _glow_amount()
	if absf(amount - _glow_shown) > 0.01:
		_glow_shown = amount
		for mesh in model_meshes():
			(mesh as GeometryInstance3D).set_instance_shader_parameter("glow", Color(GLOW_COLOR.r, GLOW_COLOR.g, GLOW_COLOR.b, amount))


## How much it glows now (0 .. 1: full a while, then fading).
func _glow_amount() -> float:
	return clampf(glow_time / (GLOW_TIME * 0.4), 0.0, 1.0)


## Its light (critters.gd sends it to the terrain): [where, how far, colour],
## or none.
func glow_light() -> Array:
	var amount := _glow_amount()
	if amount <= 0.0:
		return []
	return [global_position, _player_height() * 3.0, GLOW_COLOR * (1.2 * amount)]


func _move(delta: float, p_on_feet: bool) -> void:
	_catch(delta, p_on_feet)
	var facing := _forward()
	facing = Vector3(facing.x, 0.0, facing.z)
	if facing.length_squared() < 1e-4:
		return
	facing = facing.normalized()
	aim_timer -= delta
	if aim_timer <= 0.0:
		aim_timer = randf_range(4.0, 10.0)
		var a := randf() * TAU
		target_dir = Vector3(sin(a), 0.0, cos(a))
	var angle := facing.signed_angle_to(target_dir, Vector3.UP)
	hop_timer -= delta
	leap_timer -= delta
	if jumping and touching and air_time == 0.0 and linear_velocity.y <= 0.5:
		jumping = false  # (landed)
	if crouch >= 0.0:
		if not p_on_feet:
			crouch = -1.0  # (knocked off its feet meanwhile)
			return
		crouch -= delta
		if crouch < 0.0:
			_launch(facing, angle)
		return
	if not p_on_feet or not touching or jumping:
		return
	if leap_timer <= 0.0:
		leap_timer = randf_range(10.0, 15.0)
		_crouch(true)
	elif hop_timer <= 0.0 and absf(angle) > 0.2:
		hop_timer = 0.6
		_crouch(false)


## Crouches for a jump: a big leap the whole of jump_start, a hop briefly
## (jump_start sped up to fit).
func _crouch(p_leap: bool) -> void:
	crouch_leap = p_leap
	var start := _animation(JUMP_START)
	var length := start.length if start != null else 0.5
	crouch = length if p_leap else minf(hop_crouch, length)
	restart(JUMP_START, length / maxf(crouch, 0.01))


func _launch(p_facing: Vector3, p_angle: float) -> void:
	if crouch_leap:
		apply_central_impulse(mass * (p_facing * leap_speed + Vector3.UP * leap_speed))
	else:
		linear_velocity.y += hop_up
		angular_velocity.y += clampf(p_angle * 1.0, -6.0, 6.0)
	jumping = true
	air_time = air_delay  # (in the air from now: it plays jump at once)
	restart(JUMP)
