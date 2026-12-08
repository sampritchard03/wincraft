extends "res://scripts/objects/entities/creature.gd"
## The frez: a pale thing on two long legs that wanders in the dark and
## can't stand light.
##
## Light: now and then (LOOK_EVERY) it weighs how bright it is where it
## stands and round about (light_at(): the sun or moon where they reach it,
## the open sky over it, star blocks and glow sticks near it; not the
## flashlight). Brighter than COMFY, it heads for the darkest way it can
## see, quicker the brighter it is (walk_speed .. run_speed). Wandering, it
## never turns somewhere brighter than TOO_BRIGHT.
##
## The flashlight: shone straight at it (within BEAM_ANGLE of the aim, in
## the flashlight's reach, nothing in between) it comes for you at
## run_speed, and hits you once near (survival). It still won't go where
## it's too bright: it waits at the light's edge, and gives up after
## BLOCKED_GIVE_UP seconds of that (or ANGER_TIME without the flashlight,
## or once you're GIVE_UP away). Standing in bright light itself, it gives
## up at once and runs for the dark. Hit, it comes for you too.
##
## Its model is assets/entities/frez/frez.glb: a skeleton of pelvis, neck,
## head and two legs of four bones each (leg1_l .. leg4_l, leg1_r ..
## leg4_r). It has no animations: its legs are posed here (_pose_legs()),
## each foot planted on the ground and stepping when the body has gone too
## far past it (one foot at a time), the leg bent to reach it (inverse
## kinematics: a knee between hip and foot, its two halves gently curved).
## Its head turns to look about, or at you when it's angry.
##
## It faces along its +z (where its knees bend).

const LOOK_EVERY := 0.4  # seconds between weighing the light
const COMFY := 0.2  # light it's happy in
const TOO_BRIGHT := 0.5  # light it won't go into
const SAMPLE_DISTANCE := 1.6  # player heights: how far off it weighs the light round it
const SAMPLE_WAYS := 8
## The flashlight: how near the aim it must be (degrees), and for how long
## (seconds) before it comes for you.
const BEAM_ANGLE := 9.0
const BEAM_TIME := 0.15
const FLASHLIGHT_REACH := 10.0  # player heights (world.gd's)
## Angry: seconds it keeps on without the flashlight; player heights off
## that it gives up; seconds held off by light before it gives up.
const ANGER_TIME := 25.0
const GIVE_UP := 14.0
const BLOCKED_GIVE_UP := 6.0
## Its hit: damage, seconds between, how near (player heights, flat).
const ATTACK_DAMAGE := 4.0
const ATTACK_TIME := 1.0
const ATTACK_REACH := 0.7

@export var walk_speed := 6.0
@export var run_speed := 24.0
@export var turn_speed := 3.0  # radians a second, at most
## Legs: how far its hips sit below its legs' full reach (of a leg's
## length: the knees' bend), how long a step takes walking and running
## (seconds), how far (of a leg's length) the body goes past a foot before
## it steps, and how high a foot lifts.
@export var hip_drop := 0.1
@export var step_time := 0.4
@export var run_step_time := 0.2
@export var stride := 0.3
@export var step_lift := 0.12
## Whether its knees bend forwards (+z) or backwards.
@export var knees_forward := true

var _world: Node = null
var wander_dir := Vector3.BACK
var wander_timer := 0.0
var walking := false
var _look_timer := 0.0
var light_here := 0.0
var _dark_dir := Vector3.ZERO  # the darkest way, while it's too bright here
var _urgency := 0.0  # 0 .. 1: how badly it wants the dark
var anger_target: Node3D = null
var anger_time := 0.0
var _beam_time := 0.0
var _blocked_time := 0.0
var _ahead_bright := false
var _attack_wait := 0.0
var _speed_now := 0.0

## Legs (_setup_legs()): each {"bones": [4 bone indices], "lengths": [4],
## "rest": [4 rest transforms, skeleton space], "foot": rest foot (skeleton
## space), "planted": where its foot is on the ground (world; INF: not
## planted), "from", "to", "t" (stepping: 0 .. 1; -1: not stepping)}.
var legs: Array = []
var _pelvis := -1
var _head := -1
var _neck := -1
var _leg_length := 1.0
var _legs_ready := false


func _model_forward() -> Vector3:
	return Vector3.BACK  # (+z)


func _own_footsteps() -> bool:
	return true


func display_name() -> String:
	return "Frez"


func _is_angry() -> bool:
	return anger_target != null


func _ready() -> void:
	super()
	add_to_group("frezzes")
	_world = get_tree().get_first_node_in_group("world")
	wander_timer = randf_range(1.0, 4.0)
	_look_timer = randf() * LOOK_EVERY
	var a := randf() * TAU
	wander_dir = Vector3(sin(a), 0.0, cos(a))


func _height() -> float:
	return float(_world.player_height) if _world != null else 16.0


# --- Light ----------------------------------------------------------------------------

## How bright it is at p_at (roughly as the ground's drawn there: 1 is the
## sun's full light on open ground): the sun or moon if nothing's between,
## the open sky over it, the star blocks and glow sticks lighting it (those
## the terrain lights things with now, glow_lights). Not the flashlight.
static func light_at(p_world: Node, p_at: Vector3) -> float:
	var terrain: SculptTerrain = p_world.terrain
	var light := 0.0
	var day: float = p_world.day_cycle.daylight if p_world.day_cycle != null and p_world.day_cycle.on else 1.0
	if day > 0.02:
		var sun = terrain.material.get_shader_parameter("sun_direction")
		if sun is Vector3 and (sun as Vector3).y > 0.0 and terrain.raycast(p_at, (sun as Vector3).normalized(), 600.0) == null:
			light += day
		light += day * (0.35 if terrain.raycast(p_at, Vector3.UP, 600.0) == null else 0.03)
	var material: ShaderMaterial = terrain.get_body_material()
	if material == null:
		return light
	var count = material.get_shader_parameter("glow_light_count")
	var lights = material.get_shader_parameter("glow_lights")
	var colors = material.get_shader_parameter("glow_light_colors")
	if not count is int or not lights is PackedVector4Array or not colors is PackedVector4Array:
		return light
	for i in mini(count, mini(lights.size(), colors.size())):
		var l: Vector4 = lights[i]
		var to := Vector3(l.x, l.y, l.z) - p_at
		var d := to.length()
		if d >= l.w:
			continue
		var x := d / l.w
		var window := (1.0 - x * x) * (1.0 - x * x)
		var size := 0.25 * l.w
		var c: Vector4 = colors[i]
		var amount := maxf(c.x, maxf(c.y, c.z)) * window / (1.0 + d * d / (size * size))
		if amount < 0.03:
			continue
		# (nothing in between: stopping short of the light's own lump)
		if d < 1.0 or terrain.raycast(p_at, to / d, maxf(d - c.w - 1.0, 0.5)) == null:
			light += amount
	return light


## Where it weighs the light: its middle, a little off the ground.
func _light_point(p_ground: Vector3) -> Vector3:
	return p_ground + Vector3.UP * _height() * 0.6


## The ground below p_at (within a couple of player heights), or null.
func _ground_near(p_at: Vector3):
	var h := _height()
	return _world.terrain.raycast(p_at + Vector3.UP * h * 1.2, Vector3.DOWN, h * 3.0)


## Weighs the light here and round about: how bright it is here, and the
## darkest way (if it's too bright here), and whether it's too bright
## ahead (the way it's going).
func _weigh_light(p_going: Vector3) -> void:
	var h := _height()
	var feet := global_position - _up() * _foot_depth()
	light_here = light_at(_world, _light_point(feet))
	_urgency = clampf(inverse_lerp(COMFY, TOO_BRIGHT * 1.5, light_here), 0.0, 1.0)
	_dark_dir = Vector3.ZERO
	if light_here > COMFY:
		var best := light_here
		var turn := randf() * TAU
		for k in SAMPLE_WAYS:
			var a := turn + TAU * k / SAMPLE_WAYS
			var way := Vector3(sin(a), 0.0, cos(a))
			var ground = _ground_near(feet + way * h * SAMPLE_DISTANCE)
			if ground == null:
				continue
			var there := light_at(_world, _light_point(ground))
			if there < best - 0.02:
				best = there
				_dark_dir = way
	_ahead_bright = false
	if p_going.length_squared() > 1e-4:
		var ahead = _ground_near(feet + p_going.normalized() * h * 0.9)
		if ahead != null:
			_ahead_bright = light_at(_world, _light_point(ahead)) > maxf(TOO_BRIGHT, light_here + 0.05)


## How far below its middle its feet are (world).
func _foot_depth() -> float:
	return 12.8 * model_scale


# --- The flashlight -------------------------------------------------------------------

## Whether the flashlight is shone straight at it now.
func _in_beam() -> bool:
	if _world == null or not _world.flashlight_on or _world.camera == null:
		return false
	var from: Vector3 = _world.camera.global_position
	var aim: Vector3 = _world.aim_dir()
	var reach: float = _height() * FLASHLIGHT_REACH
	var up := _up()
	# (its hips, its chest, its head)
	for k in 3:
		var p := global_position + up * model_scale * (3.0 + 2.6 * k)
		var to := p - from
		var d := to.length()
		if d > reach or d < 0.01:
			continue
		if rad_to_deg(aim.angle_to(to)) > BEAM_ANGLE:
			continue
		var hit = _world.terrain.raycast(from, to / d, d)
		if hit == null or from.distance_to(hit) > d - 1.0:
			return true
	return false


## Angry at p_target: it comes for them.
func provoke(p_target: Node3D) -> void:
	if p_target == null:
		return
	anger_target = p_target
	anger_time = ANGER_TIME
	_blocked_time = 0.0
	sleeping = false


func _hurt_by(p_by: Node3D) -> void:
	provoke(p_by)


# --- What it does ---------------------------------------------------------------------

func _move(delta: float, p_on_feet: bool) -> void:
	if _world == null or _world.terrain == null:
		return
	_attack_wait -= delta
	# The flashlight on it: it comes for you.
	if _in_beam():
		_beam_time += delta
		if _beam_time >= BEAM_TIME and _world.player != null:
			provoke(_world.player)
	else:
		_beam_time = 0.0
	var going := wander_dir if anger_target == null else _to_target_flat()
	_look_timer -= delta
	if _look_timer <= 0.0:
		_look_timer = LOOK_EVERY
		_weigh_light(going)
	if anger_target != null:
		_chase(delta, p_on_feet)
		return
	if light_here > COMFY and _dark_dir != Vector3.ZERO:
		# Away from the light: quicker the brighter it is.
		walking = true
		wander_dir = _dark_dir
		wander_timer = randf_range(1.0, 3.0)
		_go(delta, p_on_feet, _dark_dir, lerpf(walk_speed, run_speed * 0.8, _urgency))
		return
	_wander(delta, p_on_feet)


func _to_target_flat() -> Vector3:
	if anger_target == null or not is_instance_valid(anger_target):
		return Vector3.ZERO
	var to := anger_target.global_position - global_position
	to.y = 0.0
	return to.normalized() if to.length_squared() > 1e-4 else Vector3.ZERO


func _wander(delta: float, p_on_feet: bool) -> void:
	wander_timer -= delta
	if wander_timer <= 0.0:
		walking = not walking
		wander_timer = randf_range(3.0, 8.0) if walking else randf_range(1.5, 4.0)
		if walking:
			var a := randf() * TAU
			wander_dir = Vector3(sin(a), 0.0, cos(a))
	if walking and _ahead_bright:
		# (never into the light: somewhere else)
		walking = false
		wander_timer = randf_range(0.5, 1.5)
		wander_dir = -wander_dir.rotated(Vector3.UP, randf_range(-1.0, 1.0))
		_ahead_bright = false
	_go(delta, p_on_feet, wander_dir, walk_speed if walking else 0.0)


## Coming for what it's angry at: as far as the light lets it, hitting
## them once near.
func _chase(delta: float, p_on_feet: bool) -> void:
	anger_time -= delta
	var target := anger_target
	var h := _height()
	if not is_instance_valid(target) or anger_time <= 0.0 or light_here > TOO_BRIGHT:
		anger_target = null  # (or in the light itself: it gives up, and runs for the dark)
		return
	if _world.health != null and _world.health.hp <= 0.0:
		anger_target = null
		return
	var to: Vector3 = target.global_position - global_position
	var flat := Vector3(to.x, 0.0, to.z)
	if flat.length() > h * GIVE_UP:
		anger_target = null
		return
	var dir := flat.normalized() if flat.length_squared() > 1e-4 else _forward()
	if _ahead_bright:
		# Too bright that way: it waits at the edge, facing you.
		_blocked_time += delta
		if _blocked_time > BLOCKED_GIVE_UP:
			anger_target = null
			return
		_go(delta, p_on_feet, dir, 0.0, true)
		return
	_blocked_time = maxf(_blocked_time - delta * 0.5, 0.0)
	_go(delta, p_on_feet, dir, run_speed)
	var feet_gap: float = absf(target.global_position.y - (global_position.y - _foot_depth()))
	if flat.length() < h * ATTACK_REACH and feet_gap < h * 1.5 and _attack_wait <= 0.0 and p_on_feet:
		_attack_wait = ATTACK_TIME
		linear_velocity += dir * h * 0.4
		if _world.survival and _world.health != null:
			_world.health.hurt(ATTACK_DAMAGE, global_position, dir * h * 2.5 + Vector3.UP * h * 1.0, self)


## Turning towards p_dir (flat) and, if p_speed, going that way (p_turn:
## turning even standing still).
func _go(delta: float, p_on_feet: bool, p_dir: Vector3, p_speed: float, p_turn := false) -> void:
	_speed_now = p_speed
	var facing := _forward()
	facing = Vector3(facing.x, 0.0, facing.z)
	if facing.length_squared() < 1e-4 or not p_on_feet or p_dir.length_squared() < 1e-4:
		return
	facing = facing.normalized()
	var angle := facing.signed_angle_to(p_dir, Vector3.UP)
	var turn := turn_speed * (2.0 if anger_target != null else 1.0)
	var want := clampf(angle * 3.0, -turn, turn) if p_speed > 0.0 or p_turn else 0.0
	angular_velocity.y = lerpf(angular_velocity.y, want, minf(delta * 8.0, 1.0))
	if touching:
		var flat := Vector3(linear_velocity.x, 0.0, linear_velocity.z)
		var go := facing * p_speed * clampf(1.0 - absf(angle) / PI, 0.2, 1.0)
		linear_velocity += (go - flat) * minf(delta * 6.0, 1.0)


func walking_stop() -> void:
	walking = false


# --- Legs -----------------------------------------------------------------------------

## Finds its legs' bones (legN_l, legN_r: N from the hip down) and keeps
## their rest (skeleton space).
func _setup_legs() -> bool:
	var skeleton := model_skeleton()
	if skeleton == null:
		return false
	legs = []
	for side in ["_l", "_r"]:
		var bones := []
		for n in range(1, 10):
			var b := skeleton.find_bone("leg%d%s" % [n, side])
			if b < 0:
				break
			bones.append(b)
		if bones.size() < 2:
			continue
		var rest := []
		for b in bones:
			rest.append(_rest_global(skeleton, b))
		var lengths := []
		for k in bones.size() - 1:
			lengths.append((rest[k + 1].origin - rest[k].origin).length())
		lengths.append(lengths.back())  # (the last bone: as long as the one before)
		var last: Transform3D = rest.back()
		var foot: Vector3 = last.origin + last.basis.y.normalized() * float(lengths.back())
		legs.append({"bones": bones, "lengths": lengths, "rest": rest, "foot": foot,
				"planted": Vector3.INF, "from": Vector3.ZERO, "to": Vector3.ZERO, "t": -1.0})
	_pelvis = skeleton.find_bone("pelvis")
	_neck = skeleton.find_bone("neck")
	_head = skeleton.find_bone("head")
	_leg_length = 1.0
	for leg in legs:
		var total := 0.0
		for l in leg.lengths:
			total += l
		_leg_length = maxf(_leg_length, total)
	return not legs.is_empty()


static func _rest_global(p_skeleton: Skeleton3D, p_bone: int) -> Transform3D:
	var t := p_skeleton.get_bone_rest(p_bone)
	var parent := p_skeleton.get_bone_parent(p_bone)
	while parent >= 0:
		t = p_skeleton.get_bone_rest(parent) * t
		parent = p_skeleton.get_bone_parent(parent)
	return t


func _process(delta: float) -> void:
	super(delta)
	if model_root == null or freeze:
		return
	if not _legs_ready:
		_legs_ready = _setup_legs()
		if not _legs_ready:
			return
	var camera := get_viewport().get_camera_3d()
	if camera != null and camera.global_position.distance_to(global_position) > animate_limit:
		return
	_pose_legs(delta)


## Where its feet go and its legs bent to reach them; its hips bobbing and
## leaning as it goes; its head looking about.
func _pose_legs(delta: float) -> void:
	var skeleton := model_skeleton()
	var to_world := skeleton.global_transform
	var to_skeleton := to_world.affine_inverse()
	var scale := to_world.basis.get_scale().y
	var standing := state == State.UP and not is_carried() and air_time < air_delay * 2.0
	var velocity := Vector3(linear_velocity.x, 0.0, linear_velocity.z)
	var speed := velocity.length()
	var running := clampf(inverse_lerp(walk_speed, run_speed, speed), 0.0, 1.0)
	var time := lerpf(step_time, run_step_time, running)
	var drop := hip_drop * _leg_length
	var bob := 0.0
	# One foot at a time: a foot steps if the body's gone too far past it
	# and the other's down (or it's too far behind to wait).
	var any_stepping := false
	for leg in legs:
		any_stepping = any_stepping or leg.t >= 0.0
	for leg: Dictionary in legs:
		if not standing:
			leg.planted = Vector3.INF
			leg.t = -1.0
			continue
		var home: Vector3 = to_world * (leg.foot + Vector3(-leg.foot.x * 0.25, 0.0, 0.0))
		var want: Vector3 = home + velocity * time * 0.9
		if leg.planted == Vector3.INF:
			var ground = _ground_under(home, scale)
			leg.planted = ground if ground != null else home
			continue
		if leg.t >= 0.0:
			leg.t = minf(leg.t + delta / time, 1.0)
			# (the step's end kept up with where the body's going)
			var aim = _ground_under(want, scale) if speed > 1.0 else null
			if aim != null:
				leg.to = (leg.to as Vector3).lerp(aim, minf(delta * 10.0, 1.0))
			if leg.t >= 1.0:
				leg.planted = leg.to
				leg.t = -1.0
				play_step(leg.planted)
			continue
		var off := Vector3(want.x - leg.planted.x, 0.0, want.z - leg.planted.z).length()
		var far := stride * _leg_length * scale
		if off > far and (not any_stepping or off > far * 2.0):
			var ground = _ground_under(want, scale)
			leg.from = leg.planted
			leg.to = ground if ground != null else want
			leg.t = 0.0
			any_stepping = true
	# The legs bent to reach their feet.
	for leg: Dictionary in legs:
		var foot: Vector3
		if not standing or leg.planted == Vector3.INF:
			foot = leg.foot + Vector3.DOWN * drop * 0.5  # (dangling, nearly straight)
		elif leg.t >= 0.0:
			var s := smoothstep(0.0, 1.0, leg.t)
			var lift := sin(leg.t * PI) * step_lift * _leg_length * scale
			foot = to_skeleton * ((leg.from as Vector3).lerp(leg.to, s) + _up() * lift)
			bob += sin(leg.t * PI) * 0.25
		else:
			foot = to_skeleton * leg.planted
		_bend_leg(skeleton, leg, foot, drop)
	# Hips: down by the knees' bend, a little up mid-step, leaning into its run.
	var hips_down := drop * (1.0 - bob * 0.3) if standing else 0.0
	if _pelvis >= 0:
		var rest := skeleton.get_bone_rest(_pelvis)
		var forward := clampf(speed / maxf(run_speed, 0.01), 0.0, 1.0) if standing else 0.0
		var lean := Quaternion(Vector3.RIGHT, deg_to_rad(14.0) * forward * (1.0 if knees_forward else -1.0))
		skeleton.set_bone_pose_position(_pelvis, rest.origin + Vector3.DOWN * hips_down)
		skeleton.set_bone_pose_rotation(_pelvis, lean * rest.basis.get_rotation_quaternion())
	_turn_head(skeleton, delta)


## The ground below p_at (world), within a leg's length or so, or null.
func _ground_under(p_at: Vector3, p_scale: float):
	var up := _up()
	var reach := _leg_length * p_scale
	return _world.terrain.raycast(p_at + up * reach * 0.5, -up, reach * 1.2) if _world != null else null


## p_leg bent to reach p_foot (skeleton space), its hip p_drop down: a knee
## where hip-to-knee and knee-to-foot are each half its length (towards the
## way the knees bend), the joints between curved a little the same way.
func _bend_leg(p_skeleton: Skeleton3D, p_leg: Dictionary, p_foot: Vector3, p_drop: float) -> void:
	var bones: Array = p_leg.bones
	var rest: Array = p_leg.rest
	var lengths: Array = p_leg.lengths
	var n := bones.size()
	var hip: Vector3 = rest[0].origin + Vector3.DOWN * p_drop
	var half := n / 2
	var upper := 0.0
	var lower := 0.0
	for k in n:
		if k < half:
			upper += lengths[k]
		else:
			lower += lengths[k]
	var to := p_foot - hip
	var d := clampf(to.length(), absf(upper - lower) + 0.01, (upper + lower) * 0.999)
	var along := to.normalized() if to.length_squared() > 1e-6 else Vector3.DOWN
	var pole := Vector3.BACK if knees_forward else Vector3.FORWARD
	var side := (pole - along * pole.dot(along))
	side = side.normalized() if side.length_squared() > 1e-6 else Vector3.BACK
	var cos_hip := clampf((upper * upper + d * d - lower * lower) / (2.0 * upper * d), -1.0, 1.0)
	var knee := hip + along * upper * cos_hip + side * upper * sqrt(1.0 - cos_hip * cos_hip)
	var foot := hip + along * d
	var bend := 1.0 - d / (upper + lower)  # (0 straight, more the more it bends)
	# The joints: along hip -> knee -> foot, bowed out a little towards the knee's side.
	var points: Array[Vector3] = [hip]
	var walked := 0.0
	for k in range(1, n):
		walked += lengths[k - 1]
		var p: Vector3
		if k < half:
			var f := walked / upper
			p = hip.lerp(knee, f) + side * sin(f * PI) * upper * bend * 0.35
		elif k == half:
			p = knee
		else:
			var f := (walked - upper) / lower
			p = knee.lerp(foot, f) + side * sin(f * PI) * lower * bend * 0.35
		points.append(p)
	points.append(foot)
	# Each bone turned from its rest the least way to point at the next joint.
	var parent_global := Basis.IDENTITY
	var root_parent := p_skeleton.get_bone_parent(bones[0])
	if root_parent >= 0:
		parent_global = p_skeleton.get_bone_global_pose(root_parent).basis.orthonormalized()
	for k in n:
		var rest_basis: Basis = (rest[k] as Transform3D).basis.orthonormalized()
		var dir := (points[k + 1] - points[k])
		if dir.length_squared() < 1e-8:
			continue
		var global_basis := Basis(Quaternion(rest_basis.y.normalized(), dir.normalized())) * rest_basis
		var local := parent_global.inverse() * global_basis
		p_skeleton.set_bone_pose_rotation(bones[k], local.get_rotation_quaternion())
		parent_global = global_basis
	if root_parent < 0:
		p_skeleton.set_bone_pose_position(bones[0], p_skeleton.get_bone_rest(bones[0]).origin + Vector3.DOWN * p_drop)


## Its head (and neck, a little) turned to look about, or at what it's angry at.
func _turn_head(p_skeleton: Skeleton3D, p_delta: float) -> void:
	if _head < 0:
		return
	var angle := 0.0
	if anger_target != null and is_instance_valid(anger_target):
		var to := anger_target.global_position - global_position
		var facing := _forward()
		angle = clampf(Vector3(facing.x, 0, facing.z).signed_angle_to(Vector3(to.x, 0, to.z), _up()), -1.3, 1.3)
		look_angle = move_toward(look_angle, angle, p_delta * 6.0)
	else:
		_look_around(p_delta)
	var head_rest := p_skeleton.get_bone_rest(_head).basis.get_rotation_quaternion()
	p_skeleton.set_bone_pose_rotation(_head, Quaternion(Vector3.UP, look_angle * 0.65) * head_rest)
	if _neck >= 0:
		var neck_rest := p_skeleton.get_bone_rest(_neck).basis.get_rotation_quaternion()
		p_skeleton.set_bone_pose_rotation(_neck, Quaternion(Vector3.UP, look_angle * 0.35) * neck_rest)

