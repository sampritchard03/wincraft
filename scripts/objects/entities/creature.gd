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
## picks up mid-stride; one that doesn't loop starts over), an attack over
## it (attack_animation, played once by play_attack(): only its own tracks,
## and never its legs', so it runs while it attacks), and a head layer on
## top (head_animation: its tracks win). With no head animation (or one
## with no keys), its look bones (look_bones; by default the bone, or part,
## named "head") turn now and then to look about.
##
## Sleeping (sleeps_in_dark): once it's dark (world.gd is_night()) it
## nods off a little after (SLEEP_DELAY, each its own), if it's calm and on
## its feet, and lies still: no walking, no holding itself upright or
## righting itself (_sleep_animation() plays; a "z" floats over it). A
## push (WAKE_PUSH: the player walking into it, something thrown) or a hit
## wakes it (_woken(): a queschig attacks), and woken in the dark it stays
## up a while (AWAKE_AFTER) before it nods off again. It wakes by itself
## once it's light.
##
## Frozen (the physics gun, or held to sculpt), it holds its pose; the
## physics gun's U puts it in its rest pose (entity.gd set_rest_pose()) and
## back, until it's let go.
##
## Far off (or behind the camera) the tree is advanced less often, by the
## time since; far enough away, not at all (it holds its pose). Moving a
## joint costs next to nothing (the parts' grids don't change), so this is
## only the tree's own work and the joints' few transforms.

const HEAD_PART := "head"
const Sounds := preload("res://scripts/world/sounds.gd")
const WaterFloat := preload("res://scripts/objects/entities/water_float.gd")
## Footsteps (sounds.gd): one each time it's gone this much of its size
## along the ground on its feet. A creature with feet of its own to step
## with (frez.gd) plays them as its feet land instead (_own_footsteps()).
const STEP_EVERY := 0.6
var _step_walked := 0.0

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
## Whether ones the world spawns (spawner.gd: the world menu's Entities
## tab) may despawn, as Minecraft's animals and monsters do: when you're far
## from them, or at random once nobody's been near for a while. Sculpted,
## painted, frozen or held, one is yours and stays anyway; ones dropped with
## G always stay. Unticked, they all stay (far off, they're put away until
## you come back: creatures.gd).
@export var despawns := true
## Whether it sleeps in the dark (see above).
@export var sleeps_in_dark := false
## Sleep: seconds after dark it nods off (at random between, each its
## own), and after light it wakes; a change in its speed this big (player
## heights a second) wakes it; woken in the dark, seconds it stays up.
const SLEEP_DELAY := [2.0, 14.0]
const WAKE_PUSH := 0.12
const AWAKE_AFTER := [40.0, 90.0]
var asleep := false
var _sleep_wait := -1.0  # (till it nods off, or wakes at light; -1: not waiting)
var _awake_for := 0.0  # (woken in the dark: till it may nod off again)
var _last_velocity := Vector3.ZERO
var _zzz: Label3D = null
## The bones that turn to look about (with no head animation), each with
## the most it turns either way, degrees: bone name -> limit. Each turns by
## where it looks, up to its limit, parents first (a bone under another
## turns on top of it: eyes under the head, with a smaller limit, glance a
## little further). Empty: the bone whose name has "head" in it, up to 90.
## Set in its scene (saved with it).
@export var look_bones: Dictionary[String, float] = {}
## Survival mode: how much hurt it takes (world.gd's tools: a hand does 1,
## a pickaxe 3, a sword 7), and what it leaves when killed: block name ->
## how much (material blobs, material_drops.gd). Empty: its model's paint
## (the nearest face's block, where it was hit last), MEAT_DEFAULT of it.
@export var max_hp := 20.0
@export var drops: Dictionary[String, float] = {}
## Hit points a second it gets back, once it's gone REGEN_WAIT unhurt.
@export var regen := 0.5
const REGEN_WAIT := 8.0
const MEAT_DEFAULT := 40.0
const HURT_FLASH := 0.15
var hp := -1.0  # (-1: max_hp, once it's ready)
var _since_hurt := 1e9
var _flash := 0.0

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
var head_bone := -1  # a model's: its skeleton's head bone (the first look bone)
## A model's look bones (look_bones, or the head): [bone, limit (radians),
## whether a base animation turns it] each.
var look_list: Array = []
var head_animated := false
var head_layered := false  # the head animation has keys: played on top
var attack_layered := false  # an attack animation (with keys) over the base layer
var angry_layered := false  # an angry animation (with keys) laid over while angry
var angry_look := 0.0  # how angry it looks (0 .. 1), eased (_show_angry())
var _angry_shown := -1.0
## Animation detail: time not yet played (see _process()).
var anim_pending := 0.0
var anim_frame := 0
## Distances (voxels, to the camera) past which a creature is posed every
## 3rd and 8th frame, and past which not at all (it holds its pose).
const ANIMATE_NEAR := 150.0
const ANIMATE_FAR := 300.0
## (the graphics' creature distance: world.gd apply_graphics())
static var animate_limit := 600.0


## What the base layer can play (subclasses: their animations' names).
func _base_animations() -> Array:
	return []


## The head layer's own animation's name ("" for none: the turn keys).
func _head_animation() -> String:
	return ""


## The attack's animation ("" for none): played once over the base layer
## (play_attack()), on its own tracks but its legs' (LEG_WORDS).
func _attack_animation() -> String:
	return ""


## Bones (or parts) with any of these in their names are legs: an attack
## doesn't move them (the base layer, running, keeps them).
const LEG_WORDS := ["leg", "foot", "feet", "toe", "thigh", "shin", "knee", "ankle", "claw"]


## Plays the attack once over what it's doing (_attack_animation()).
## Returns whether it has one to play.
func play_attack() -> bool:
	if tree == null or not attack_layered:
		return false
	tree.set("parameters/attack/request", AnimationNodeOneShot.ONE_SHOT_REQUEST_FIRE)
	return true


## Its angry look (""): an animation laid over the others while it's
## angry (_is_angry()), eased in and out, on its own tracks: eyes gone red,
## feathers up. A creature can have an "angry" shape key instead
## (chiggin.gd ANGRY_SHAPE); with neither, it flushes red (entity.gdshader
## angry) so you can tell.
func _angry_animation() -> String:
	return ""


## Whether it's angry now (its angry look shows).
func _is_angry() -> bool:
	return false


## Shows its angry look at p_amount (0 .. 1): by default, through its
## angry animation's layer if it has one, else the red flush. (chiggin.gd
## also has a shape key.)
func _show_angry(p_amount: float) -> void:
	if tree != null and angry_layered:
		tree.set("parameters/angry_layer/blend_amount", p_amount)
		return
	for mesh in model_meshes():
		(mesh as GeometryInstance3D).set_instance_shader_parameter("angry", p_amount)


## Survival: what hurt it last (the player's body, or null), for creatures
## that hit back (chiggin.gd: queschigs).
func _hurt_by(_by: Node3D) -> void:
	pass


## Its sleeping animation ("" for none: its idle, still).
func _sleep_animation() -> String:
	return ""


## Whether it may nod off now (it's dark, and it's on its feet). Subclasses:
## not while angry, say.
func _can_sleep() -> bool:
	return true


## Each physics frame while asleep (a brooder keeps its egg warm).
func _while_asleep(_delta: float) -> void:
	pass


## Woken (p_by: who did it, or null). Subclasses: a queschig attacks.
func _woken(_by: Node3D) -> void:
	pass


## Whether it's dark enough to sleep (the world's night).
func _is_dark() -> bool:
	var w := get_tree().get_first_node_in_group("world") if is_inside_tree() else null
	return w != null and w.has_method("is_night") and w.is_night()


## Nods off now (its sleeping animation; it lies still).
func fall_asleep() -> void:
	if asleep:
		return
	asleep = true
	_sleep_wait = -1.0
	walking_stop()
	_last_velocity = linear_velocity
	_show_zzz(true)


## Wakes (p_by: who woke it, or null): up a while if it's still dark.
func wake(p_by: Node3D = null) -> void:
	if not asleep:
		return
	asleep = false
	_sleep_wait = -1.0
	_awake_for = randf_range(AWAKE_AFTER[0], AWAKE_AFTER[1]) if _is_dark() else 0.0
	sleeping = false
	_show_zzz(false)
	_woken(p_by)


## (Subclasses that walk: stop. Called as it nods off.)
func walking_stop() -> void:
	pass


## Falling asleep in the dark (after its own delay), waking in the light;
## asleep: a push wakes it. Returns whether it's asleep (then it does
## nothing else this frame).
func _sleep_step(p_delta: float, p_on_feet: bool) -> bool:
	if not sleeps_in_dark:
		return false
	_awake_for = maxf(_awake_for - p_delta, 0.0)
	var dark := _is_dark()
	if asleep:
		if not dark:
			if _sleep_wait < 0.0:
				_sleep_wait = randf_range(SLEEP_DELAY[0], SLEEP_DELAY[1])
			_sleep_wait -= p_delta
			if _sleep_wait <= 0.0:
				wake()
				return false
		# A push (a sudden change in how it moves) wakes it.
		var height := _player_height()
		if (linear_velocity - _last_velocity).length() > WAKE_PUSH * height:
			wake(_nearest_player(height * 2.0))
			return false
		_last_velocity = linear_velocity
		_while_asleep(p_delta)
		return true
	if dark and _awake_for <= 0.0 and p_on_feet and _can_sleep():
		if _sleep_wait < 0.0:
			_sleep_wait = randf_range(SLEEP_DELAY[0], SLEEP_DELAY[1])
		_sleep_wait -= p_delta
		if _sleep_wait <= 0.0:
			fall_asleep()
			return true
	else:
		_sleep_wait = -1.0
	return false


func _player_height() -> float:
	var w := get_tree().get_first_node_in_group("world")
	return float(w.player_height) if w != null else 16.0


## The player's body if it's within p_reach, else null.
func _nearest_player(p_reach: float) -> Node3D:
	var w := get_tree().get_first_node_in_group("world")
	if w == null or w.player == null:
		return null
	return w.player if (w.player as Node3D).global_position.distance_to(global_position) < p_reach else null


## The "z" over it while it sleeps.
func _show_zzz(p_on: bool) -> void:
	if p_on and _zzz == null:
		_zzz = Label3D.new()
		_zzz.text = "z"
		_zzz.billboard = BaseMaterial3D.BILLBOARD_ENABLED
		_zzz.no_depth_test = false
		_zzz.font_size = 96
		_zzz.outline_size = 18
		_zzz.modulate = Color(0.85, 0.9, 1.0)
		_zzz.pixel_size = _player_height() * 0.0006
		add_child(_zzz)
	if _zzz != null:
		_zzz.visible = p_on


func _float_zzz() -> void:
	if _zzz == null or not _zzz.visible:
		return
	var t := Time.get_ticks_msec() * 0.001 + float(get_instance_id() % 97)
	var rise := fmod(t * 0.4, 1.0)
	var top := get_bound_radius()
	_zzz.global_position = global_position + Vector3.UP * (top * 0.9 + rise * top * 0.5) + Vector3(sin(t * 2.0), 0, 0) * top * 0.1
	_zzz.text = "z" if rise < 0.33 else ("z z" if rise < 0.66 else "z z z")
	_zzz.modulate.a = 1.0 - rise * rise


## Being carried (world.gd's E: carrying.gd), it flails as if in the air
## and doesn't try to walk or keep upright.
func is_carried() -> bool:
	return get_meta("carried", false)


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
	if hp < 0.0:
		hp = max_hp


## Survival: hurt by p_amount, knocked along p_push (a velocity change).
## Returns whether that killed it (world.gd drops what it leaves and takes
## it away).
func hurt(p_amount: float, p_push := Vector3.ZERO, p_by: Node3D = null) -> bool:
	wake(p_by)
	_hurt_by(p_by)
	hp = maxf(hp - p_amount, 0.0)
	_since_hurt = 0.0
	_flash = HURT_FLASH
	_show_flash(true)
	sleeping = false
	apply_central_impulse(p_push * mass)
	return hp <= 0.0


func _show_flash(p_on: bool) -> void:
	for mesh in model_meshes():
		(mesh as GeometryInstance3D).set_instance_shader_parameter("highlight", 1.0 if p_on or highlighted else 0.0)


## Getting better, and the hurt flash going.
func _heal(p_delta: float) -> void:
	_since_hurt += p_delta
	if _flash > 0.0:
		_flash -= p_delta
		if _flash <= 0.0:
			_show_flash(false)
	if _since_hurt > REGEN_WAIT and hp < max_hp:
		hp = minf(hp + regen * p_delta, max_hp)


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
	look_list = []
	var head_path := ""
	var bone_paths := []  # look_list's, as the animations' tracks name them
	var skeleton := model_skeleton()
	if skeleton != null:
		look_list = _look_bones(skeleton)
		if not look_list.is_empty():
			head_bone = look_list[0][0]
			var root := animator.get_node(animator.root_node)
			for entry in look_list:
				bone_paths.append("%s:%s" % [root.get_path_to(skeleton), skeleton.get_bone_name(entry[0])])
			head_path = bone_paths[0]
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
		for k in bone_paths.size():
			if anim.find_track(NodePath(bone_paths[k]), Animation.TYPE_ROTATION_3D) >= 0:
				look_list[k][2] = true
	# The attack: once, over the base layer, on its own tracks but the legs'.
	var under := "base"
	var attack_name := _attack_animation()
	var attack := animator.get_animation(attack_name) if attack_name != "" and animator.has_animation(attack_name) else null
	attack_layered = false
	if attack != null and attack.get_track_count() > 0:
		var shot := AnimationNodeOneShot.new()
		shot.filter_enabled = true
		shot.fadein_time = 0.08
		shot.fadeout_time = 0.15
		for t in attack.get_track_count():
			var track := attack.track_get_path(t)
			var bone := str(track.get_concatenated_subnames() if track.get_subname_count() > 0 else track.get_name(track.get_name_count() - 1)).to_lower()
			if not LEG_WORDS.any(func(w: String) -> bool: return bone.contains(w)):
				shot.set_filter_path(track, true)
				attack_layered = true
		if attack_layered:
			var play := AnimationNodeAnimation.new()
			play.animation = attack_name
			blend.add_node("attack_play", play)
			blend.add_node("attack", shot)
			blend.connect_node("attack", 0, "base")
			blend.connect_node("attack", 1, "attack_play")
			under = "attack"
	# The angry look: its own tracks over the rest, by how angry it is.
	var angry_name := _angry_animation()
	var angry := animator.get_animation(angry_name) if angry_name != "" and animator.has_animation(angry_name) else null
	angry_layered = angry != null and angry.get_track_count() > 0
	if angry_layered:
		var mood := AnimationNodeBlend2.new()
		mood.filter_enabled = true
		for t in angry.get_track_count():
			mood.set_filter_path(angry.track_get_path(t), true)
		var play := AnimationNodeAnimation.new()
		play.animation = angry_name
		blend.add_node("angry_play", play)
		blend.add_node("angry_layer", mood)
		blend.connect_node("angry_layer", 0, under)
		blend.connect_node("angry_layer", 1, "angry_play")
		under = "angry_layer"
	_angry_shown = -1.0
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
		blend.connect_node("layer", 0, under)
		blend.connect_node("layer", 1, "head")
		blend.connect_node("output", 0, "layer")
	else:
		blend.connect_node("output", 0, under)
	tree.tree_root = blend
	if head_layered:
		tree.set("parameters/layer/blend_amount", 1.0)
	current_action = ""
	tree.active = true


## Its look bones in p_skeleton: look_bones' (each found by its name, or
## failing that the same name in any case), or the head's ([bone, limit,
## animated] each; see look_list).
func _look_bones(p_skeleton: Skeleton3D) -> Array:
	var list := []
	if look_bones.is_empty():
		for b in p_skeleton.get_bone_count():
			if p_skeleton.get_bone_name(b).to_lower().contains(HEAD_PART):
				list.append([b, PI * 0.5, false])
				break
		return list
	for bone_name: String in look_bones:
		var b := p_skeleton.find_bone(bone_name)
		if b < 0:
			for k in p_skeleton.get_bone_count():
				if p_skeleton.get_bone_name(k).to_lower() == bone_name.to_lower():
					b = k
					break
		if b < 0:
			push_warning("%s: no bone named \"%s\" to look with (look_bones)" % [name, bone_name])
			continue
		list.append([b, deg_to_rad(absf(look_bones[bone_name])), false])
	# (parents first, whatever order they're listed in: each turns on top of the last)
	var depth := func(p_bone: int) -> int:
		var d := 0
		while p_bone >= 0:
			p_bone = p_skeleton.get_bone_parent(p_bone)
			d += 1
		return d
	list.sort_custom(func(x: Array, y: Array) -> bool: return depth.call(x[0]) < depth.call(y[0]))
	return list


## Whether it's on its feet (not knocked over, and not long off the ground).
func on_feet() -> bool:
	return state == State.UP and air_time < air_delay


func _physics_process(delta: float) -> void:
	if freeze:
		return  # (pinned)
	_float(delta)
	var up := _up()
	var tilt_angle := rad_to_deg(up.angle_to(Vector3.UP))
	touching = get_contact_count() > 0
	air_time = 0.0 if touching else air_time + delta
	if is_carried():
		air_time = air_delay + 1.0  # (flailing, in hand)
		wake(_nearest_player(_player_height() * 3.0))  # (picked up: that wakes it)
		return
	if _sleep_step(delta, on_feet()):
		return  # (asleep: lying still, not holding itself up)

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
	_footsteps(delta)


## In water: pushed up harder than it falls (water_float.gd), so it floats
## up and bobs at the surface, and slowed (how much of it is under: wet).
var wet := 0.0

func _float(p_delta: float) -> void:
	if is_carried():
		wet = 0.0
		_show_water(-INF)
		return
	var w := get_tree().get_first_node_in_group("world")
	var r := maxf(get_bound_radius(), 0.5)
	var l := WaterFloat.level(w, global_position)
	if l == -INF:
		l = WaterFloat.level(w, global_position - Vector3.UP * r * 0.9)
	wet = WaterFloat.under(l, global_position, r)
	_show_water(l)
	if wet <= 0.0:
		return
	sleeping = false
	var g: float = w.gravity if w != null and "gravity" in w else 120.0
	linear_velocity += Vector3.UP * g * gravity_scale * WaterFloat.LIFT * wet * p_delta
	linear_velocity *= exp(-WaterFloat.DRAG * wet * p_delta)
	angular_velocity *= exp(-WaterFloat.DRAG * wet * p_delta)


## The water's surface over it, to its meshes (entity.gdshader: what's
## under it is seen through the water), when it changes.
var _water_shown := -1e9

func _show_water(p_level: float) -> void:
	var l := p_level if p_level != -INF else -1e9
	if absf(l - _water_shown) < 0.05:
		return
	_water_shown = l
	for mesh in model_meshes():
		(mesh as GeometryInstance3D).set_instance_shader_parameter("water_surface", l)


## Whether it plays its own footsteps (as its feet land: frez.gd).
func _own_footsteps() -> bool:
	return false


func _footsteps(p_delta: float) -> void:
	if _own_footsteps() or not touching or not on_feet():
		return
	var radius := get_bound_radius()
	_step_walked += Vector2(linear_velocity.x, linear_velocity.z).length() * p_delta
	if _step_walked < maxf(radius * 2.0 * STEP_EVERY, 1.0):
		return
	_step_walked = 0.0
	var w := get_tree().get_first_node_in_group("world")
	if w != null:
		play_step(global_position - _up() * radius * 0.8)


## A footstep at p_feet (by what's there), as loud and deep as it's big.
func play_step(p_feet: Vector3) -> void:
	var w := get_tree().get_first_node_in_group("world")
	if w != null:
		Sounds.step(w, p_feet, get_bound_radius() * 2.0 / _player_height())


func _process(delta: float) -> void:
	super(delta)
	_heal(delta)
	_float_zzz()
	angry_look = move_toward(angry_look, 1.0 if _is_angry() else 0.0, delta * 4.0)
	if absf(angry_look - _angry_shown) > 0.01:
		_angry_shown = angry_look
		_show_angry(angry_look)
	if not get_meta("net_sim", true):
		return  # (a copy is posed by its owner)
	if animator != null and animator.is_playing():
		animator.stop()  # (the tree plays them: both at once fight over the joints)
	if tree == null or not tree.active:
		return
	if freeze:
		anim_pending = 0.0
		return  # (frozen: it holds its pose, as it holds still; or its rest pose, set_rest_pose())
	if rest_posed:
		rest_posed = false  # (let go: its animations pose it again)
		_pose_before = []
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
		if distance > animate_limit:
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
	_animate(_sleep_animation() if asleep else _action(), anim_pending)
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
	if head_layered or asleep:
		return  # (asleep: its head doesn't look about)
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


## The look bones (look_list) turned about its up by where it looks, each
## up to its limit (on top of what an animation has it doing).
func _turn_head_bone(p_delta: float) -> void:
	var skeleton := model_skeleton()
	if skeleton == null:
		return
	_look_around(p_delta)
	for entry in look_list:
		var bone: int = entry[0]
		# Its up, in the frame its pose turns it in (its parent bone's, as
		# posed now: turned already, if it's a look bone listed before it).
		var parent := skeleton.get_bone_parent(bone)
		var frame: Basis = skeleton.global_basis * (skeleton.get_bone_global_pose(parent).basis if parent >= 0 else Basis.IDENTITY)
		var up := (frame.inverse() * _up()).normalized()
		var look := Quaternion(up, clampf(look_angle, -entry[1], entry[1]))
		var base := skeleton.get_bone_pose_rotation(bone) if entry[2] else skeleton.get_bone_rest(bone).basis.get_rotation_quaternion()
		skeleton.set_bone_pose_rotation(bone, look * base)


func _animation(p_name: String) -> Animation:
	if animator == null or p_name == "" or not animator.has_animation(p_name):
		return null
	return animator.get_animation(p_name)


## Where it looks: now and then somewhere new, the head easing round.
func _look_around(delta: float) -> void:
	look_timer -= delta
	if look_timer <= 0.0:
		look_timer = randf_range(1.0, 4.0)
		# (as far as its furthest-turning look bone goes; 90 degrees by default)
		var reach := PI * 0.5
		if not look_list.is_empty():
			reach = look_list.map(func(e: Array) -> float: return e[1]).max()
		look_target = 0.0 if randf() < 0.35 else randf_range(-reach, reach)
	look_angle = move_toward(look_angle, look_target, delta * 2.5)
