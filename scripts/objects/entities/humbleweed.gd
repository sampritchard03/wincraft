extends "res://scripts/objects/entities/creature.gd"
## The humbleweed: a ball of dry twigs that gets about only by rolling. It
## picks a way to go now and then, rolls that way a while (turning itself
## by its spin, as a frog rolls itself upright), and stops for a rest. It
## never stands up: it's round, so it's never knocked over either.
##
## Its look: a placeholder made in code (placeholder_mesh.gd), a lumpy ball
## with twigs sticking out, unless its scene gives it a model (a .glb: then
## that, rolling all the same).

const Placeholder := preload("res://scripts/objects/entities/placeholder_mesh.gd")

## How fast it rolls (player heights a second), how hard it gets going, and
## how long it rolls and rests (seconds, at random between).
@export var roll_speed := 1.4
@export var roll_push := 6.0
@export var roll_time := Vector2(3.0, 9.0)
@export var rest_time := Vector2(1.0, 6.0)
## Its size (radius, voxels) for the placeholder.
@export var radius := 5.0

var roll_dir := Vector3.ZERO  # (none: resting)
var _roll_timer := 0.0


func _ready() -> void:
	if model == null and model_root == null:
		load_model(_placeholder())
	super()
	_roll_timer = randf_range(rest_time.x, rest_time.y)


func _placeholder() -> Node3D:
	var tool := Placeholder.begin()
	var tan := Color(0.72, 0.58, 0.36)
	Placeholder.ball(tool, Vector3.ZERO, radius * 0.85, tan, 0.25, 3)
	Placeholder.ball(tool, Vector3(radius * 0.2, radius * 0.1, 0), radius * 0.6, tan.darkened(0.25), 0.4, 7)
	var rng := RandomNumberGenerator.new()
	rng.seed = 11
	for k in 26:
		var dir := Vector3(rng.randf_range(-1, 1), rng.randf_range(-1, 1), rng.randf_range(-1, 1)).normalized()
		Placeholder.spike(tool, dir * radius * 0.7, dir * radius * rng.randf_range(1.0, 1.25), radius * 0.07, tan.lightened(rng.randf() * 0.2))
	return Placeholder.model_root(Placeholder.finish(tool))


## Round: it's never "down" (creature.gd), and it holds nothing upright.
func on_feet() -> bool:
	return touching or air_time < air_delay


func _move(p_delta: float, _on_feet: bool) -> void:
	state = State.UP
	_roll_timer -= p_delta
	if _roll_timer <= 0.0:
		if roll_dir == Vector3.ZERO:
			var a := randf() * TAU
			roll_dir = Vector3(cos(a), 0.0, sin(a))
			_roll_timer = randf_range(roll_time.x, roll_time.y)
		else:
			roll_dir = Vector3.ZERO
			_roll_timer = randf_range(rest_time.x, rest_time.y)
	if not touching:
		return
	var r := maxf(get_bound_radius(), 0.5)
	if roll_dir == Vector3.ZERO:
		# (resting: settles)
		angular_velocity = angular_velocity.move_toward(Vector3.ZERO, p_delta * 2.0)
		return
	# Spun the way that rolls it along roll_dir: about up x roll_dir, at the
	# speed it means to go (its contact with the ground carries it).
	var want := Vector3.UP.cross(roll_dir) * (roll_speed * _player_height() / r)
	angular_velocity = angular_velocity.move_toward(want, roll_push * p_delta)
	# (veering a little as it goes)
	roll_dir = roll_dir.rotated(Vector3.UP, randf_range(-0.6, 0.6) * p_delta).normalized()
