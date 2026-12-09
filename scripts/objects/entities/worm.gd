extends "res://scripts/objects/entities/creature.gd"
## The big worm: it swims through the ground as if it were water, after
## you once you're near, and bursts out of it in an arc (outside, it falls:
## it can't steer in the air). It doesn't dive straight back in: its head
## thumps down on the ground, and it struggles there a while, thrashing,
## its body flopping about on the surface (STRUGGLE_TIME), till it gets its
## bearings, turns its head down and digs back in. Its head bites (survival).
## It passes through the ground without leaving a tunnel.
##
## Only its head is a body (what's saved); its segments trail behind it
## (segments of them), all drawn as one mesh bent along them (chain_body.gd:
## body_model's, or a tube made in code). Every segment can be hit
## (hit_spheres(): world.gd aims at them as at bodies), and hurts the worm,
## and knocks that part of it. It's moved by its script, not by physics
## (frozen: the ground doesn't stop it). In the ground each segment goes
## where the one before it went; out of it the worm is a ragdoll, each
## segment a weight of its own that falls, swings, lies on the ground and
## floats in water, held to its neighbours, bent by its own muscles.
##
## Its look: body_model, one rigged mesh for all of it (head to tail: a
## .glb whose chain of bones, the root at the head, is laid along it each
## frame: chain_body.gd), else a tube made in code with teeth round its
## mouth. (Its own model, as a creature's, isn't shown.)

const Placeholder := preload("res://scripts/objects/entities/placeholder_mesh.gd")
const ChainBody := preload("res://scripts/objects/entities/chain_body.gd")

## Its segments: how many, how big (radius, player heights), how far apart
## (of their size).
@export var segments := 14
@export var segment_radius := 0.32
@export var spacing := 1.3
## Its whole body's model (see above; none: a tube).
@export var body_model: PackedScene
## Speed in the ground (player heights a second), how fast it turns, and
## gravity out of it (player heights a second, a second).
@export var dig_speed := 9.0
@export var turn := 2.2
@export var fall := 14.0
## It comes for you within this (player heights); hurts this much a bite,
## at most every BITE_TIME seconds.
@export var hunt_range := 40.0
@export var bite := 6.0
const BITE_TIME := 0.8
## On land: how long it struggles (seconds, at random between), how often
## it thrashes (seconds) and how hard (player heights a second).
const STRUGGLE_TIME := Vector2(2.5, 4.5)
const THRASH_EVERY := Vector2(0.25, 0.6)
const THRASH := 3.0
## Out of the ground it's a ragdoll: its head and each segment a weight of
## its own (the head heavier, the tail lighter), joined (a segment's gap
## apart), stiff enough not to fold back on itself. Its muscles bend it in
## a wave down its body (MUSCLE: player heights a second, a second; harder
## while it struggles), the ground holds each up and drags on it (GRIP: of
## its sideways speed, a second), the air on it (AIR_DRAG).
const MUSCLE := 70.0
const MUSCLE_STRUGGLE := 2.2
const WAVE_SPEED := 9.0
const WAVE_STEP := 0.85
const STIFF := 1.55
const GRIP := 7.0
const AIR_DRAG := 0.25
const SOLVE := 8
const HEAD_WEIGHT := 1.6
const TAIL_WEIGHT := 0.7

## Too much of it to pick up (carrying.gd).
var uncarriable := true

enum Move { DIG, AIR, STRUGGLE, BURROW }
var move := Move.DIG
var velocity := Vector3.ZERO  # (its head's, in the ground and going in)
var trail: Array[Vector3] = []  # each segment's middle, nearest the head first
var _body: Node3D = null  # (chain_body.gd)
var _wander := Vector3.DOWN
var _wander_timer := 0.0
var _bite_wait := 0.0
var _struggle := 0.0
var _thrash := 0.0
var _world: Node = null
# The ragdoll (out of the ground): its points (0: the head, then the
# segments), where each was a step before (their speed), how light each is
# (1 / its weight), whether each is still in the ground (pulled along
# through its hole), on the ground, and the ground's height under each
# (looked at now and then).
var _pts := PackedVector3Array()
var _prev := PackedVector3Array()
var _light := PackedFloat32Array()
var _buried: Array[bool] = []
var _touch: Array[bool] = []
var _ground_y := PackedFloat32Array()


func _ready() -> void:
	_world = get_tree().get_first_node_in_group("world")
	add_to_group("hit_spheres")
	var h := _player_height()
	if model == null and model_root == null:
		var tool := Placeholder.begin()
		var r := segment_radius * h * 1.15
		Placeholder.ball(tool, Vector3.ZERO, r, Color(0.62, 0.35, 0.38), 0.1, 2)
		for k in 6:
			var a := float(k) / 6.0 * TAU
			var ring := Vector3(cos(a), sin(a), 0.0) * r * 0.55
			Placeholder.spike(tool, ring + Vector3(0, 0, -r * 0.6), ring * 0.4 + Vector3(0, 0, -r * 1.5), r * 0.15, Color(0.95, 0.9, 0.8))
		load_model(Placeholder.model_root(Placeholder.finish(tool)))
	super()
	freeze = true
	for mesh in model_meshes():
		(mesh as MeshInstance3D).visible = false  # (its body shows all of it)
	_body = ChainBody.new()
	_body.name = "Body"
	add_child(_body)
	if body_model == null or not _body.setup_model(body_model):
		var radii := PackedFloat32Array()
		for k in segments + 1:
			radii.append(_radius_of(k, segments + 1, h))
		_body.setup_tube(segments + 1, segment_radius * h * spacing, radii, Color(0.62, 0.35, 0.38), Color(0.7, 0.42, 0.45), 6)
	velocity = Vector3.DOWN * dig_speed * h * 0.5


func _own_footsteps() -> bool:
	return true


## Where it can be hit: its head and each segment, [middle, radius] each
## (world.gd's aim takes these as it takes bodies).
func hit_spheres() -> Array:
	var h := _player_height()
	var list := [[global_position, segment_radius * h * 1.15]]
	for k in trail.size():
		list.append([trail[k], segment_radius * h * (0.7 if k == trail.size() - 1 else 1.0)])
	return list


## Whether p_at is in the ground.
func _solid(p_at: Vector3) -> bool:
	return _world != null and _world.terrain != null and _world.terrain.get_density(p_at) > 0.0


## The ground's top under p_at (from a little over it), or p_at's own
## height less p_fallback if there's none near.
func _ground_under(p_at: Vector3, h: float):
	return _world.terrain.raycast(p_at + Vector3.UP * h, Vector3.DOWN, h * 4.0)


func _physics_process(p_delta: float) -> void:
	if _world == null or get_meta("far_held", false) or is_carried():
		return
	freeze = true  # (moved by its script: always)
	var h := _player_height()
	if trail.size() != segments:
		# (laid out behind it, once it's where it's put)
		trail.clear()
		for k in segments:
			trail.append(global_position + Vector3.UP * segment_radius * h * spacing * (k + 1))
		_lay_out()
	_bite_wait -= p_delta
	var head := global_position
	var inside := _solid(head)
	var target := Vector3.INF
	var player: Node3D = _world.player
	if player != null and head.distance_to(player.global_position) < hunt_range * h and (_world.health == null or _world.health.hp > 0.0):
		target = player.global_position + Vector3.UP * h * 0.5
	match move:
		Move.DIG:
			if not inside:
				_burst(p_delta)
				_sound(head, true)
			else:
				_dig(p_delta, head, target, h)
				global_position = head + velocity * p_delta
				_follow_in_ground(h)
		Move.BURROW:
			# Its bearings got: head down, into the ground, no longer a
			# ragdoll: its body follows its head down the hole, as in the
			# ground.
			global_position = head + velocity * p_delta
			_follow_in_ground(h)
			if inside and _solid(global_position + Vector3.UP * segment_radius * h):
				move = Move.DIG
	if move != Move.DIG and move != Move.BURROW:
		_ragdoll(p_delta, h)
		global_position = _pts[0]
		for k in trail.size():
			trail[k] = _pts[k + 1]
	# Facing: where it digs in the ground, along its neck out of it.
	var facing := velocity if move == Move.DIG or move == Move.BURROW else _pts[0] - _pts[1]
	if facing.length_squared() > 1e-4:
		var v := facing.normalized()
		global_basis = Basis.looking_at(v, Vector3.UP if absf(v.y) < 0.98 else Vector3.RIGHT)
	_pose_parts()
	# Biting (survival).
	if player != null and _world.survival and _world.health != null and _bite_wait <= 0.0:
		var to: Vector3 = player.global_position + Vector3.UP * h * 0.5 - global_position
		if to.length() < segment_radius * h * 1.2 + h * 0.5:
			_bite_wait = BITE_TIME
			_world.health.hurt(bite, global_position, velocity.normalized() * h * 2.0 + Vector3.UP * h, self)


## In the ground: towards you (from under you), or wandering.
func _dig(p_delta: float, p_head: Vector3, p_target: Vector3, h: float) -> void:
	var want: Vector3
	if p_target != Vector3.INF:
		want = (p_target - p_head).normalized()
		# (from below: it comes up under you, and out)
		if Vector2(p_target.x - p_head.x, p_target.z - p_head.z).length() > h * 6.0:
			want = (want + Vector3.DOWN * 0.35).normalized()
	else:
		_wander_timer -= p_delta
		if _wander_timer <= 0.0:
			_wander_timer = randf_range(2.0, 5.0)
			_wander = Vector3(randf_range(-1, 1), randf_range(-0.6, 0.3), randf_range(-1, 1)).normalized()
		want = _wander
	# (not down out of the bottom of the world)
	var bottom: float = -float(_world.terrain.world_height) * 0.5 if "world_height" in _world.terrain else -INF
	if p_head.y < bottom + h * 6.0:
		want = Vector3(want.x, absf(want.y) + 0.5, want.z).normalized()
		_wander = want
	var speed := dig_speed * h
	var v_dir := velocity.normalized() if velocity.length_squared() > 1e-4 else want
	var dir := v_dir.slerp(want, clampf(turn * p_delta, 0.0, 1.0))
	velocity = dir * move_toward(velocity.length(), speed, speed * p_delta * 2.0)


## In the ground each segment goes where the one before it went: a gap
## behind it, pulled after it (through the ground as through water).
func _follow_in_ground(h: float) -> void:
	var gap := segment_radius * h * spacing
	var before := global_position
	for k in trail.size():
		var d := trail[k] - before
		if d.length() > gap:
			trail[k] = before + d.normalized() * gap
		before = trail[k]
	_lay_out()


## The ragdoll's points made from where it is (the head and trail), all
## still (and the ones in the ground marked so).
func _lay_out() -> void:
	var n := trail.size() + 1
	_pts.resize(n)
	_prev.resize(n)
	_light.resize(n)
	_ground_y.resize(n)
	_buried.resize(n)
	_touch.resize(n)
	_pts[0] = global_position
	for k in trail.size():
		_pts[k + 1] = trail[k]
	for k in n:
		_prev[k] = _pts[k]
		# (the head heavy, the tail light, the body between)
		var weight := HEAD_WEIGHT if k == 0 else lerpf(1.0, TAIL_WEIGHT, float(k - 1) / maxf(n - 2, 1))
		_light[k] = 1.0 / weight
		_ground_y[k] = -INF
		_buried[k] = true
		_touch[k] = false


## Out of the ground: its head flies on as it was going; the rest is pulled
## out of the hole after it.
func _burst(p_delta: float) -> void:
	move = Move.AIR
	_lay_out()
	for k in _pts.size():
		_prev[k] = _pts[k] - velocity * p_delta
	_buried[0] = false


## Coming down on the ground: its head thumps on it, and it's stranded.
func _land(h: float) -> void:
	move = Move.STRUGGLE
	_struggle = randf_range(STRUGGLE_TIME.x, STRUGGLE_TIME.y)
	_thrash = 0.25
	# (a bounce off the thump)
	var v := (_pts[0] - _prev[0]) * Vector3(0.15, 0.0, 0.15) + Vector3.UP * h * 1.5 / Engine.physics_ticks_per_second
	_prev[0] = _pts[0] - v
	_sound(_pts[0], false)
	# (the thump shakes it: you feel it near)
	if _world.player != null and _world.player.global_position.distance_to(_pts[0]) < h * 3.0 and _world.survival and _world.health != null:
		_world.health.hurt(bite * 0.5, _pts[0], (_world.player.global_position - _pts[0]).normalized() * h * 2.0, self)


## A step of the ragdoll: each point moves on as it was going, falls,
## floats in water, its muscles bend it; then held a gap from its
## neighbours (the lighter moved more), kept from folding back on itself,
## and kept out of the ground (dragging on it). Points still in the ground
## are pulled through their hole after the one before (the head end out)
## or, going in, pull the ones behind them in.
func _ragdoll(p_delta: float, h: float) -> void:
	var n := _pts.size()
	var gap := segment_radius * h * spacing
	var dt2 := p_delta * p_delta
	var t := Time.get_ticks_msec() * 0.001
	var gravity := fall * h
	_struggle -= p_delta
	_thrash -= p_delta
	# Which points are in the ground: coming out, a point's out once it's
	# clear of it (and stays out); going in, a point's in once it's in the
	# ground behind one that is.
	for k in n:
		if move == Move.BURROW:
			if not _buried[k] and (k == 0 or _buried[k - 1]) and _solid(_pts[k]):
				_buried[k] = true
		elif _buried[k] and not _solid(_pts[k]):
			_buried[k] = false
	# Muscles: a wave of bending down its body (each joint pushed one way,
	# its neighbours the other: it bends itself, it isn't pushed).
	var push := PackedVector3Array()
	push.resize(n)
	var strength := MUSCLE * h * (MUSCLE_STRUGGLE if move == Move.STRUGGLE else (0.15 if move == Move.AIR else 0.5))
	for k in range(1, n - 1):
		# (only a joint out of the ground, and its neighbours: one in the
		# ground wouldn't take its push back, and the worm would push itself
		# along, out of its hole and up)
		if _buried[k - 1] or _buried[k] or _buried[k + 1]:
			continue
		var along := _pts[k + 1] - _pts[k - 1]
		var side := along.cross(Vector3.UP)
		if side.length_squared() < 1e-6:
			side = global_basis.x
		side = side.normalized()
		# (and now and then it arches up off the ground)
		var lift := Vector3.UP * maxf(sin(t * 3.1 + k * 0.4), 0.0) * 0.35
		var f := (side * sin(t * WAVE_SPEED - k * WAVE_STEP) + lift) * strength * (1.0 - 0.6 * float(k) / n)
		push[k] += f
		push[k - 1] -= f * 0.5
		push[k + 1] -= f * 0.5
	# Thrashing (on land): flung about now and then, the head most.
	if move == Move.STRUGGLE and _thrash <= 0.0 and _touch.has(true):
		_thrash = randf_range(THRASH_EVERY.x, THRASH_EVERY.y)
		var at := 0 if randf() < 0.4 else randi_range(1, n - 1)
		var a := randf() * TAU
		var kick := Vector3(cos(a) * THRASH, randf_range(0.6, 1.6) * THRASH * 0.6, sin(a) * THRASH) * h * 0.6
		for k in n:
			var near := maxf(1.0 - absf(k - at) / 4.0, 0.0)
			if near > 0.0 and not _buried[k]:
				_prev[k] -= kick * near * _light[k] * p_delta
	# Moving on, falling, floating.
	for k in n:
		if _buried[k]:
			_prev[k] = _pts[k]  # (pulled along: its speed is what it's pulled this step)
			continue
		if k == 0 and move == Move.BURROW:
			continue
		var v := _pts[k] - _prev[k]
		var r := _radius(k, h)
		var soak := WaterFloat.submerged(_world, _pts[k], r)
		v *= exp(-(AIR_DRAG + WaterFloat.DRAG * soak) * p_delta)
		if _touch[k]:
			# (dragging on the ground)
			var slow := exp(-GRIP * p_delta)
			v.x *= slow
			v.z *= slow
		_prev[k] = _pts[k]
		_pts[k] += v + (Vector3.DOWN * gravity * (1.0 - WaterFloat.LIFT * soak) + push[k] * _light[k]) * dt2
	# Held together.
	for iteration in SOLVE:
		for k in n - 1:
			_hold(k, k + 1, gap, false)
		for k in n - 2:
			_hold(k, k + 2, gap * STIFF, true)
	# Kept out of the ground.
	for k in n:
		_touch[k] = false
		if _buried[k] or (k == 0 and move == Move.BURROW):
			continue
		# (going in: the one behind the hole goes in after it)
		if move == Move.BURROW and k > 0 and _buried[k - 1]:
			continue
		var r := _radius(k, h)
		if _ground_y[k] == -INF or Engine.get_physics_frames() % 3 == k % 3 or _solid(_pts[k]):
			var g = _ground_under(_pts[k], h)
			_ground_y[k] = g.y if g != null else -INF
		if _ground_y[k] != -INF and _pts[k].y < _ground_y[k] + r:
			# (lifted out of it without the lift becoming speed: no fling
			# up out of the ground; and it stops going down)
			var lift := _ground_y[k] + r - _pts[k].y
			_pts[k].y += lift
			_prev[k].y = minf(_prev[k].y + lift, _pts[k].y)
			_touch[k] = true
	# Its head coming down on the ground: a thump.
	if move == Move.AIR and _touch[0] and _pts[0].y - _prev[0].y <= 0.0:
		_land(h)
	if move == Move.STRUGGLE and _struggle <= 0.0 and _touch[0]:
		# (head down, the way it faces, steadily: no fling from a thrash)
		move = Move.BURROW
		var forward := _pts[0] - _pts[1]
		forward.y = 0.0
		if forward.length_squared() < 1e-6:
			forward = Vector3.FORWARD
		velocity = (forward.normalized() * 0.4 + Vector3.DOWN).normalized() * dig_speed * h * 0.35
		_sound(_pts[0], true)


## Points p_a and p_b held p_gap apart (or, p_at_least, no nearer): the
## lighter moves more. One in the ground is pulled after the one before it
## (coming out) or holds still (going in: it pulls the one behind).
func _hold(p_a: int, p_b: int, p_gap: float, p_at_least: bool) -> void:
	var d := _pts[p_b] - _pts[p_a]
	var length := d.length()
	if length < 1e-5 or (p_at_least and length >= p_gap):
		return
	var wa: float = _light[p_a]
	var wb: float = _light[p_b]
	var a_fixed := _buried[p_a] or (p_a == 0 and move == Move.BURROW)
	var b_fixed := _buried[p_b]
	# (what's in the ground follows the one before it; what's going in
	# holds still, pulling what's behind it)
	if b_fixed:
		wa = 0.0
		wb = 1.0
	elif a_fixed:
		wa = 0.0
	if wa + wb <= 0.0:
		return
	var fix := d / length * (length - p_gap) / (wa + wb)
	_pts[p_a] += fix * wa
	_pts[p_b] -= fix * wb


func _radius(p_k: int, h: float) -> float:
	return _radius_of(p_k, _pts.size(), h)


## Point p_k's radius of p_n (0: the head): the head a little bigger,
## tapering to the tail.
func _radius_of(p_k: int, p_n: int, h: float) -> float:
	return segment_radius * h * (1.15 if p_k == 0 else lerpf(1.0, 0.7, clampf(float(p_k - p_n + 4) / 3.0, 0.0, 1.0)))


## Hit: the part nearest where it was hit is knocked (the rest swings with it).
func hurt(p_amount: float, p_push := Vector3.ZERO, p_by: Node3D = null) -> bool:
	var dead := super(p_amount, Vector3.ZERO, p_by)
	if move != Move.DIG and _pts.size() > 0 and p_push != Vector3.ZERO:
		var at: Vector3 = _world.survival_target_point if _world != null and "survival_target_point" in _world else global_position
		var best := 0
		for k in _pts.size():
			if _pts[k].distance_squared_to(at) < _pts[best].distance_squared_to(at):
				best = k
		var h := _player_height()
		for k in _pts.size():
			var near := maxf(1.0 - absf(k - best) / 3.0, 0.0)
			if near > 0.0 and not _buried[k]:
				_prev[k] -= p_push * h * 0.25 * near * _light[k] / Engine.physics_ticks_per_second
	return dead


func _sound(p_at: Vector3, p_digging: bool) -> void:
	var block := Sounds.block_at(_world, p_at + Vector3.DOWN * _player_height() * 0.4)
	Sounds.play_at(_world, Sounds.break_sound(block), p_at, 2.0, 0.7 if p_digging else 0.45)


## Its body bent along it: the head, then each segment. (And the water's
## surface over its middle, now and then: entity.gdshader.)
var _water_shown_at := -1e9
func _pose_parts() -> void:
	if _body == null:
		return
	var points := PackedVector3Array([global_position])
	points.append_array(PackedVector3Array(trail))
	_body.pose(points)
	if Engine.get_physics_frames() % 6 == 0 and _world != null:
		var l := WaterFloat.level(_world, trail[trail.size() / 2] if not trail.is_empty() else global_position)
		if l == -INF:
			l = WaterFloat.level(_world, global_position)
		var shown := l if l != -INF else -1e9
		if absf(shown - _water_shown_at) > 0.05:
			_water_shown_at = shown
			_body.set_param("water_surface", shown)


func _process(p_delta: float) -> void:
	super(p_delta)
	# (hurt: all of it flashes)
	if _body != null:
		_body.set_param("highlight", 1.0 if _flash > 0.0 else 0.0)
