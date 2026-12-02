extends "res://scripts/objects/entities/entity.gd"
## An entity that lives: what frogs and chiggins have in common (chiggin.gd,
## forg.gd extend it):
##
## Falling over: it only holds itself up gently while nearly upright, so a
## good shove knocks it over. Tipped past fall_angle it's down: it lies
## there a while (flailing: its air animation), then rolls itself upright.
##
## Animation: its animations (the AnimationPlayer its model came with: made
## in Blender, moving its skeleton's bones; an old density kind's move its
## parts' joints, "Parts/<part>" tracks), played through an AnimationTree
## the script makes (_build_tree()):
## a base layer, crossfaded from one animation into the next (each carrying
## on where it was when it loops: a walk interrupted by a moment's flap
## picks up mid-stride; one that doesn't loop starts over), and a head layer
## on top (head_animation: its tracks win). With no head animation (or one
## with no keys), its bone (or part) named "head" turns now and then to look
## about.
##
## Frozen (the physics gun, or held to sculpt), it holds its pose.
##
## Far off (or behind the camera) the tree is advanced less often, by the
## time since; far enough away, not at all (it holds its pose). Moving a
## joint costs next to nothing (the parts' grids don't change), so this is
## only the tree's own work and the joints' few transforms.

const HEAD_PART := "head"

## Keeping upright: how hard it leans back (per radian of tilt) and how much
## that's damped. Gentle, so a shove can still knock it over.
@export var balance_strength := 8.0
@export var balance_damping := 4.0
@export var balance_angle := 25.0  # degrees: leaning further, it holds on less and less (none 20 past it)
## Righting itself once it's down: harder.
@export var righting_strength := 26.0
@export var righting_damping := 7.0
## Tipped past this, it's knocked over: down for down_time seconds, then it
## rolls upright again (it's back on its feet within upright_angle).
@export var fall_angle := 55.0  # degrees
@export var upright_angle := 20.0
@export var down_time := 1.2
## Off the ground this long, it's in the air (shorter gaps, between steps, don't count).
@export var air_delay := 0.3
## Seconds to blend from one animation into the next.
@export var blend_time := 0.25
## Which way its model faces: degrees about its up from the way the script
## expects (_model_forward()), for a model made facing elsewhere (set in its
## scene).
@export var facing_offset := 0.0
## And tilted this many degrees up (+) or down from level, about its side:
## for a model made leaning. Its up tilts with it (what it stands upright by).
@export var facing_pitch := 0.0

enum State { UP, DOWN, RIGHTING }

var animator: AnimationPlayer = null
var state := State.UP
var down_timer := 0.0
var air_time := 0.0
var touching := false
var look_angle := 0.0  # radians, + to its left
var look_target := 0.0
var look_timer := 0.0
## The tree playing its animations (_build_tree()), what it plays now, and
## the head: its part (-1: none) and whether any animation moves it.
var tree: AnimationTree = null
var tree_library: AnimationLibrary = null  # the library it was made for
var base_names: Array = []
var current_action := ""
var head_part := -1
var head_bone := -1  # a model's: its skeleton's head bone
var head_animated := false
var head_layered := false  # the head animation has keys: played on top
## Animation detail: time not yet played (see _process()).
var anim_pending := 0.0
var anim_frame := 0
## Distances (voxels, to the camera) past which a creature is posed every
## 3rd and 8th frame, and past which not at all (it holds its pose).
const ANIMATE_NEAR := 150.0
const ANIMATE_FAR := 300.0
const ANIMATE_LIMIT := 600.0


## What the base layer can play (subclasses: their animations' names).
func _base_animations() -> Array:
	return []


## The head layer's own animation's name ("" for none: the turn keys).
func _head_animation() -> String:
	return ""


## Which base animation plays now.
func _action() -> String:
	return ""


## Which way the script expects a model to face (its own space), before facing_offset.
func _model_forward() -> Vector3:
	return Vector3.RIGHT


## Its model's own axes, from its body's: turned by facing_offset, tilted by facing_pitch.
func _facing_basis() -> Basis:
	var turned := Basis(Vector3.UP, deg_to_rad(facing_offset))
	var side := _model_forward().cross(Vector3.UP)
	if side.length_squared() < 1e-6 or absf(facing_pitch) < 1e-4:
		return turned
	return turned * Basis(side.normalized(), deg_to_rad(facing_pitch))


## Which way it faces (world space).
func _forward() -> Vector3:
	return global_basis * (_facing_basis() * _model_forward())


## Which way is up for it (world space): its body's up, tilted with its facing.
func _up() -> Vector3:
	return (global_basis * (_facing_basis() * Vector3.UP)).normalized()


## What it does on its own (walking, hopping), each physics frame. p_on_feet:
## upright and on the ground (or only just off it).
func _move(_delta: float, _on_feet: bool) -> void:
	pass


func _ready() -> void:
	super()
	animator = model_animator()
	_build_tree()


## Makes the AnimationTree that plays its animations (again, when its
## animations change): base_names crossfaded (each through a time scale and
## a seek, for restart()), the head animation over them through a filter of
## its own tracks.
func _build_tree() -> void:
	if animator == null:
		return
	tree = get_node_or_null("AnimationTree") as AnimationTree
	if tree == null:
		tree = AnimationTree.new()
		tree.name = "AnimationTree"
		add_child(tree)
	tree.active = false
	tree.anim_player = tree.get_path_to(animator)
	# (A model's tracks are from its own root, as its player has them.)
	tree.root_node = tree.get_path_to(animator.get_node(animator.root_node))
	tree.callback_mode_process = AnimationMixer.ANIMATION_CALLBACK_MODE_PROCESS_MANUAL
	tree_library = animator.get_animation_library("") if animator.has_animation_library("") else null
	base_names = _base_animations().filter(func(n: String) -> bool: return animator.has_animation(n))
	var blend := AnimationNodeBlendTree.new()
	var base := AnimationNodeTransition.new()
	base.xfade_time = blend_time
	base.allow_transition_to_self = true
	base.input_count = base_names.size()
	blend.add_node("base", base)
	head_animated = false
	head_part = -1
	head_bone = -1
	var head_path := ""
	var skeleton := model_skeleton()
	if skeleton != null:
		for b in skeleton.get_bone_count():
			if skeleton.get_bone_name(b).to_lower().contains(HEAD_PART):
				head_bone = b
				break
		if head_bone >= 0:
			var root := animator.get_node(animator.root_node)
			head_path = "%s:%s" % [root.get_path_to(skeleton), skeleton.get_bone_name(head_bone)]
	elif shape != null:
		for k in shape.get_part_count():
			if shape.get_part_name(k).to_lower().contains(HEAD_PART):
				head_part = k
				break
		head_path = "Parts/" + shape.get_part_name(head_part) if head_part >= 0 else ""
	for i in base_names.size():
		var anim_name: String = base_names[i]
		var anim := animator.get_animation(anim_name)
		base.set_input_name(i, anim_name)
		base.set_input_reset(i, anim.loop_mode == Animation.LOOP_NONE)
		var play := AnimationNodeAnimation.new()
		play.animation = anim_name
		blend.add_node("play_" + anim_name, play)
		blend.add_node("seek_" + anim_name, AnimationNodeTimeSeek.new())
		blend.add_node("speed_" + anim_name, AnimationNodeTimeScale.new())
		blend.connect_node("seek_" + anim_name, 0, "play_" + anim_name)
		blend.connect_node("speed_" + anim_name, 0, "seek_" + anim_name)
		blend.connect_node("base", i, "speed_" + anim_name)
		if head_path != "" and anim.find_track(NodePath(head_path), Animation.TYPE_ROTATION_3D) >= 0:
			head_animated = true
	var head_name := _head_animation()
	var head := animator.get_animation(head_name) if head_name != "" and animator.has_animation(head_name) else null
	head_layered = head != null and head.get_track_count() > 0
	if head_layered:
		var layer := AnimationNodeBlend2.new()
		layer.filter_enabled = true
		for t in head.get_track_count():
			layer.set_filter_path(head.track_get_path(t), true)
		var play := AnimationNodeAnimation.new()
		play.animation = head_name
		blend.add_node("head", play)
		blend.add_node("layer", layer)
		blend.connect_node("layer", 0, "base")
		blend.connect_node("layer", 1, "head")
		blend.connect_node("output", 0, "layer")
	else:
		blend.connect_node("output", 0, "base")
	tree.tree_root = blend
	if head_layered:
		tree.set("parameters/layer/blend_amount", 1.0)
	current_action = ""
	tree.active = true


## Whether it's on its feet (not knocked over, and not long off the ground).
func on_feet() -> bool:
	return state == State.UP and air_time < air_delay


func _physics_process(delta: float) -> void:
	if freeze:
		return  # (pinned)
	var up := _up()
	var tilt_angle := rad_to_deg(up.angle_to(Vector3.UP))
	touching = get_contact_count() > 0
	air_time = 0.0 if touching else air_time + delta

	match state:
		State.UP:
			if tilt_angle > fall_angle:
				state = State.DOWN
				down_timer = down_time
		State.DOWN:
			down_timer -= delta
			if down_timer <= 0.0:
				state = State.RIGHTING
		State.RIGHTING:
			if tilt_angle < upright_angle:
				state = State.UP

	# Leaning back towards upright (about the horizontal, damped): gently
	# while up, not at all while down, hard while righting itself.
	var tilt := up.cross(Vector3.UP)
	var spin := Vector3(angular_velocity.x, 0.0, angular_velocity.z)
	if state == State.UP:
		# (fading out as it leans past balance_angle: a shove that far topples it)
		var hold := clampf(inverse_lerp(balance_angle + 20.0, balance_angle, tilt_angle), 0.0, 1.0)
		angular_velocity += (tilt * balance_strength - spin * balance_damping) * hold * delta
	elif state == State.RIGHTING:
		if tilt.length_squared() < 1e-4:
			tilt = _forward().cross(Vector3.UP)  # (upside down: any way over)
		angular_velocity += (tilt.normalized() * deg_to_rad(tilt_angle) * righting_strength - spin * righting_damping) * delta
	_move(delta, on_feet())


func _process(delta: float) -> void:
	super(delta)
	if not get_meta("net_sim", true):
		return  # (a copy is posed by its owner)
	if animator != null and animator.is_playing():
		animator.stop()  # (the tree plays them: both at once fight over the joints)
	if tree == null or not tree.active:
		return
	if freeze:
		anim_pending = 0.0
		return  # (frozen: it holds its pose, as it holds still)
	if animator.get_animation_library("") != tree_library if animator.has_animation_library("") else tree_library != null:
		_build_tree()  # (its kind's animations were swapped for new ones)
	# Far off (or behind the camera) it's posed less often, by the time
	# since; too far to see much of it, not at all.
	anim_pending += delta
	anim_frame += 1
	var every := 1
	var camera := get_viewport().get_camera_3d()
	if camera != null:
		var to := global_position - camera.global_position
		var distance := to.length()
		if distance > ANIMATE_LIMIT:
			anim_pending = 0.0
			return
		if distance > ANIMATE_FAR:
			every = 8
		elif distance > ANIMATE_NEAR:
			every = 3
		if to.dot(-camera.global_basis.z) < -get_bound_radius():
			every = 8  # (behind the camera)
	if anim_frame % every != (get_instance_id() >> 4) % every and anim_pending < 0.5:
		return
	_animate(_action(), anim_pending)
	anim_pending = 0.0


## Starts a base animation over (from its start), at p_speed.
func restart(p_name: String, p_speed := 1.0) -> void:
	if tree == null or not p_name in base_names:
		return
	tree.set("parameters/speed_%s/scale" % p_name, p_speed)
	tree.set("parameters/seek_%s/seek_request" % p_name, 0.0)
	if current_action != p_name:
		current_action = p_name
		tree.set("parameters/base/transition_request", p_name)


## Plays the tree on by p_delta with the base layer heading for p_action,
## then turns the head to where it looks (if no animation has it).
func _animate(p_action: String, p_delta: float) -> void:
	if p_action != current_action and p_action in base_names:
		current_action = p_action
		tree.set("parameters/base/transition_request", p_action)
	tree.advance(p_delta)
	if head_layered:
		return
	if head_bone >= 0:
		_turn_head_bone(p_delta)
		return
	if head_part < 0:
		return
	var node := get_part_node(head_part)
	if node == null:
		return
	_look_around(p_delta)
	# About its up, in the frame its joint turns in.
	var up := (get_part_frame(head_part).basis.inverse() * (_facing_basis() * Vector3.UP)).normalized()
	var look := Quaternion(up, look_angle)
	node.quaternion = look * node.quaternion if head_animated else look


## The head bone turned about its up by where it looks (on top of what an
## animation has it doing).
func _turn_head_bone(p_delta: float) -> void:
	var skeleton := model_skeleton()
	if skeleton == null:
		return
	_look_around(p_delta)
	# Its up, in the frame its pose turns it in (its parent bone's).
	var parent := skeleton.get_bone_parent(head_bone)
	var frame: Basis = skeleton.global_basis * (skeleton.get_bone_global_pose(parent).basis if parent >= 0 else Basis.IDENTITY)
	var up := (frame.inverse() * _up()).normalized()
	var look := Quaternion(up, look_angle)
	var base := skeleton.get_bone_pose_rotation(head_bone) if head_animated else skeleton.get_bone_rest(head_bone).basis.get_rotation_quaternion()
	skeleton.set_bone_pose_rotation(head_bone, look * base)


func _animation(p_name: String) -> Animation:
	if animator == null or p_name == "" or not animator.has_animation(p_name):
		return null
	return animator.get_animation(p_name)


## Where it looks: now and then somewhere new, the head easing round.
func _look_around(delta: float) -> void:
	look_timer -= delta
	if look_timer <= 0.0:
		look_timer = randf_range(1.0, 4.0)
		look_target = 0.0 if randf() < 0.35 else randf_range(-PI * 0.5, PI * 0.5)
	look_angle = move_toward(look_angle, look_target, delta * 2.5)
