extends "res://scripts/objects/entities/creature.gd"
## The big worm: it swims through the ground as if it were water, after
## you once you're near, and bursts out of it in an arc (outside, it falls:
## it can't steer in the air). It doesn't dive straight back in: its head
## thumps down on the ground, and it struggles there a while, thrashing,
## its body flopping about on the surface (STRUGGLE_TIME), till it gets its
## bearings, turns its head down and digs back in. Its head bites (survival).
## It passes through the ground without leaving a tunnel.
##
## Only its head is a body (what's saved); its segments trail behind it,
## each where the one before it was (SEGMENTS of them, drawn each as its
## own mesh). Every segment can be hit (hit_spheres(): world.gd aims at
## them as at bodies), and hurts the worm. It's moved by its script, not by
## physics (frozen: the ground doesn't stop it); on land its segments fall
## and lie on the ground, pulled after each other (a rope).
##
## Its look: placeholders made in code (placeholder_mesh.gd). A real one can
## be a .glb: its scene's model as the head, and a segment mesh (and a tail)
## repeated (segment_mesh, tail_mesh); or one long rigged mesh whose chain
## of bones is posed along the segments (as frez.gd poses its legs).

const Placeholder := preload("res://scripts/objects/entities/placeholder_mesh.gd")

## Its segments: how many, how big (radius, player heights), how far apart
## (of their size).
@export var segments := 14
@export var segment_radius := 0.32
@export var spacing := 1.3
## Meshes for its segments and its tail (none: placeholders).
@export var segment_mesh: Mesh
@export var tail_mesh: Mesh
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
## its head thrashes (seconds) and how hard (player heights a second).
const STRUGGLE_TIME := Vector2(2.5, 4.5)
const THRASH_EVERY := Vector2(0.25, 0.6)
const THRASH := 3.0

## Too much of it to pick up (carrying.gd).
var uncarriable := true

enum Move { DIG, AIR, STRUGGLE, BURROW }
var move := Move.DIG
var velocity := Vector3.ZERO
var trail: Array[Vector3] = []  # each segment's middle, nearest the head first
var _trail_before: Array[Vector3] = []  # (on land: last frame's, for their swing)
var _parts: Array[MeshInstance3D] = []
var _wander := Vector3.DOWN
var _wander_timer := 0.0
var _bite_wait := 0.0
var _struggle := 0.0
var _thrash := 0.0
var _ground_y: Array = []  # (on land: the ground under each segment, and the head's last)
var _world: Node = null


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
	if segment_mesh == null:
		segment_mesh = _segment_placeholder(segment_radius * h, Color(0.75, 0.45, 0.48))
	if tail_mesh == null:
		tail_mesh = _segment_placeholder(segment_radius * h * 0.7, Color(0.7, 0.42, 0.45))
	for k in segments:
		var part := MeshInstance3D.new()
		part.mesh = tail_mesh if k == segments - 1 else segment_mesh
		part.material_override = model_material()
		part.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		part.top_level = true
		add_child(part)
		_parts.append(part)
	velocity = Vector3.DOWN * dig_speed * h * 0.5


static func _segment_placeholder(p_radius: float, p_color: Color) -> Mesh:
	var tool := Placeholder.begin()
	Placeholder.ball(tool, Vector3.ZERO, p_radius, p_color, 0.08, 4)
	# (a band round it: you can see it go)
	Placeholder.ball(tool, Vector3.ZERO, p_radius * 1.04, p_color.darkened(0.3), 0.0, 0, 3, 12)
	return Placeholder.finish(tool)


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
	if trail.size() != _parts.size():
		# (laid out behind it, once it's where it's put)
		trail.clear()
		for k in _parts.size():
			trail.append(global_position + Vector3.UP * segment_radius * h * spacing * (k + 1))
		_trail_before = trail.duplicate()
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
				move = Move.AIR  # (burst out)
				_sound(head, true)
			else:
				_dig(p_delta, head, target, h)
		Move.AIR:
			velocity.y -= fall * h * p_delta
			var next := head + velocity * p_delta
			if _solid(next) and velocity.y < 0.0:
				_land(head, h)
			elif inside and velocity.y < 0.0:
				_land(head, h)
		Move.STRUGGLE:
			_flop(p_delta, head, h)
		Move.BURROW:
			# Its bearings got: head down, into the ground.
			var down := (Vector3(velocity.x, 0.0, velocity.z).normalized() * 0.4 + Vector3.DOWN).normalized()
			velocity = velocity.lerp(down * dig_speed * h * 0.35, clampf(p_delta * 4.0, 0.0, 1.0))
			if inside and _solid(head + Vector3.UP * segment_radius * h):
				move = Move.DIG
	if move != Move.STRUGGLE:
		global_position = head + velocity * p_delta
	if velocity.length_squared() > 1e-4:
		var v := velocity.normalized()
		global_basis = Basis.looking_at(v, Vector3.UP if absf(v.y) < 0.98 else Vector3.RIGHT)
	_follow(p_delta, h)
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
	var speed := dig_speed * h
	var v_dir := velocity.normalized() if velocity.length_squared() > 1e-4 else want
	var dir := v_dir.slerp(want, clampf(turn * p_delta, 0.0, 1.0))
	velocity = dir * move_toward(velocity.length(), speed, speed * p_delta * 2.0)


## Coming down on the ground: its head thumps on it, and it's stranded.
func _land(p_head: Vector3, h: float) -> void:
	move = Move.STRUGGLE
	_struggle = randf_range(STRUGGLE_TIME.x, STRUGGLE_TIME.y)
	_thrash = 0.25
	var g = _ground_under(p_head + Vector3.UP * h, h)
	var r := segment_radius * h * 1.15
	if g != null:
		global_position = g + Vector3.UP * r
	velocity = Vector3(velocity.x, 0.0, velocity.z) * 0.15 + Vector3.UP * h * 1.5  # (a bounce off the thump)
	_trail_before = trail.duplicate()
	_ground_y.clear()
	for k in trail.size():
		_ground_y.append(-INF)
	_sound(global_position, false)
	# (the thump shakes it: you feel it near)
	if _world.player != null and _world.player.global_position.distance_to(global_position) < h * 3.0 and _world.survival and _world.health != null:
		_world.health.hurt(bite * 0.5, global_position, (_world.player.global_position - global_position).normalized() * h * 2.0, self)


## Stranded on land: its head falls and thrashes, now and then flung up and
## sideways; once it's had its struggle, it burrows.
func _flop(p_delta: float, p_head: Vector3, h: float) -> void:
	var r := segment_radius * h * 1.15
	_struggle -= p_delta
	_thrash -= p_delta
	velocity.y -= fall * h * p_delta
	var head := p_head + velocity * p_delta
	var g = _ground_under(head, h)
	if g != null and head.y < g.y + r:
		head.y = g.y + r
		velocity.y = maxf(velocity.y, 0.0)
		velocity.x *= 0.85
		velocity.z *= 0.85
		if _thrash <= 0.0:
			_thrash = randf_range(THRASH_EVERY.x, THRASH_EVERY.y)
			var a := randf() * TAU
			velocity += Vector3(cos(a) * THRASH, randf_range(0.6, 1.6) * THRASH * 0.6, sin(a) * THRASH) * h * 0.6
	global_position = head
	if _struggle <= 0.0 and (g == null or head.y < g.y + r * 1.2):
		move = Move.BURROW
		_sound(head, true)


func _sound(p_at: Vector3, p_digging: bool) -> void:
	var block := Sounds.block_at(_world, p_at + Vector3.DOWN * _player_height() * 0.4)
	Sounds.play_at(_world, Sounds.break_sound(block), p_at, 2.0, 0.7 if p_digging else 0.45)


## Each segment where the one before it was (spacing apart, pulled after
## it). On land they're a rope: they fall, swing, lie on the ground and
## wriggle.
func _follow(p_delta: float, h: float) -> void:
	var gap := segment_radius * h * spacing
	var on_land := move == Move.STRUGGLE or (move == Move.BURROW and not _solid(global_position))
	if on_land:
		var t := Time.get_ticks_msec() * 0.001
		var side := global_basis.x
		for k in trail.size():
			var swing: Vector3 = (trail[k] - _trail_before[k]) * 0.92
			_trail_before[k] = trail[k]
			trail[k] += swing + Vector3.DOWN * fall * h * p_delta * p_delta
			# (wriggling: a wave down its body, harder near the head)
			trail[k] += side * sin(t * 9.0 - k * 0.7) * h * 1.2 * p_delta * (1.0 - float(k) / trail.size())
	var before := global_position
	for iteration in (2 if on_land else 1):
		before = global_position
		for k in trail.size():
			var d := trail[k] - before
			if d.length() > gap or on_land:
				trail[k] = before + d.normalized() * gap if d.length_squared() > 1e-6 else before + Vector3.UP * gap
			before = trail[k]
		if on_land:
			# (stiff: it doesn't fold back on itself, it lies out along the ground)
			for k in trail.size():
				var back: Vector3 = global_position if k < 2 else trail[k - 2]
				var off := trail[k] - back
				off.y *= 0.3
				if off.length() < gap * 1.7:
					var away := off.normalized() if off.length_squared() > 1e-6 else -global_basis.z
					trail[k] += away * (gap * 1.7 - off.length()) * 0.5
	if on_land:
		var r := segment_radius * h
		for k in trail.size():
			# (the ground under each: looked at now and then)
			if _ground_y.size() != trail.size():
				_ground_y.resize(trail.size())
				_ground_y.fill(-INF)
			if Engine.get_physics_frames() % 4 == k % 4 or _ground_y[k] == -INF:
				var g = _ground_under(trail[k], h)
				_ground_y[k] = g.y if g != null else -INF
			# (not under the ground, unless it's going in there head first)
			if _ground_y[k] != -INF and trail[k].y < _ground_y[k] + r and not (move == Move.BURROW and k < 3):
				trail[k].y = _ground_y[k] + r
	before = global_position
	for k in trail.size():
		var part := _parts[k]
		var along := before - trail[k]
		part.global_position = trail[k]
		if along.length_squared() > 1e-6:
			part.global_basis = Basis.looking_at(along.normalized(), Vector3.UP if absf(along.normalized().y) < 0.98 else Vector3.RIGHT)
		before = trail[k]


func _process(p_delta: float) -> void:
	super(p_delta)
	# (hurt: the segments flash too)
	for part in _parts:
		part.set_instance_shader_parameter("highlight", 1.0 if _flash > 0.0 else 0.0)
