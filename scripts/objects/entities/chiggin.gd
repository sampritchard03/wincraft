extends "res://scripts/objects/entities/creature.gd"
## Chiggins: chigs and queschigs. A chig wanders about on its feet and
## looks around as it goes; a good shove knocks it over: it flaps a while,
## then rolls itself upright (creature.gd).
##
## A queschig is a chiggin with its question-mark hook (the hoog): the
## roosters of the chiggins, one in HOOK_CHANCE of them. Hurt (survival:
## world.gd's hits), or seeing a fellow chiggin hurt near it (ALERT_RADIUS,
## nothing in between), it runs at whoever did it and attacks (ATTACK_*:
## player_health.gd; a sword held up blocks it) till it's been left alone a
## while (ANGER_TIME) or they're far off. Cut where its hoog is, the hoog
## comes off (an item: world.gd's queschig hoog) and it's a chig.
##
## Eggs: a grown chiggin, calm and not crowded, now and then lays an egg
## (chig_egg.gd; LAY_TIME) and broods it: sitting on it most of the time
## (SIT_TIME), off it a little now and then (BREAK_TIME), staying near. An
## egg only warms while sat on, and hatches once warmed HATCH_TIME
## (chig_egg.gd). A grown chiggin that finds an egg left alone (its brooder
## gone) takes it on. A brooding chiggin is territorial: come too near its
## egg for too long (TERRITORY), or hit it, and it attacks, queschig or
## not, till you've gone off a way.
##
## Sleep: in the dark they nod off where they are (a brooder on its egg,
## keeping it warm) and lie still (creature.gd sleeps_in_dark). A push or a
## hit wakes one; a queschig woken goes straight for whoever woke it.
##
## Babies hatch small and yellow (BABY_SIZE, BABY_COLOR), keep near a grown
## chiggin, and grow up over GROW_TIME, their colour fading to a grown
## one's. They don't lay, brood or fight.
##
## Its model is assets/entities/chiggin/chiggin.glb, the hoog on it. Its
## shape keys, baked into the mesh as it loads (meshes here don't show
## shape keys: SculptMesh):
##   hookless  it without its hoog (chigs). With no such key, the vertices
##             weighted to its hoog's bones (named hoog... or hook...: the
##             HOOG_BONES) are the hoog: pulled into its head the same way.
##   angry     (optional) how it looks angry: red eyes, feathers up
## Saved from the game (Ctrl+P: export_model()), it's saved as a queschig
## (its hoog on), not angry, with these keys put back on (a .glb saved
## before that has none: add them again in Blender).
## Not rigged yet: it holds still and slides about until it has a skeleton
## and animations. Its animation slots, once the .glb has them:
##   chiggin_idle       standing about
##   chiggin_walk       walking
##   chiggin_run        running (at someone)
##   chiggin_sit        sitting on an egg (without it: idle)
##   chiggin_flap       in the air, or knocked over
##   chiggin_sleep      asleep (without it: sitting, else idle)
##   chiggin_attack     (optional) played once over the others at each
##                      attack, on its own tracks but its legs' (creature.gd
##                      LEG_WORDS): it pecks as it runs
##   chiggin_angry      (optional) laid over the others while it's angry, on
##                      its own tracks (eyes, feathers), eased in and out
##   chiggin_head_turn  (optional) played at the same time as the others;
##                      without it, its head looks about by itself
## With neither an angry key nor an angry animation, an angry one flushes
## red (creature.gd) so you can tell.
##
## It faces along its +x (where the beak is).

const IDLE := "idle"
const WALK := "walk"
const RUN := "run"
const SIT := "sit"
const FLAP := "flap"
const SLEEP := "sleep"
const ATTACK := "attack"
const ANGRY := "angry"
const HEAD_TURN := "head_turn"

const ModelExport := preload("res://scripts/objects/model_export.gd")

const HOOKLESS_SHAPE := "hookless"
const ANGRY_SHAPE := "angry"
## A vertex the hookless key moves further than this (of the mesh's size) is the hoog's.
const HOOG_MOVE := 0.04
## A rigged model with no hookless key: the bones whose names start with
## one of these are its hoog's (a vertex mostly theirs is the hoog's).
const HOOG_BONES := ["hoog", "hook"]
## One in this many chiggins made (spawned, dropped, hatched) is a queschig.
const HOOK_CHANCE := 0.15
## Queschigs: how far (player heights) they see a fellow chiggin hurt; how
## long they stay angry unprovoked; how far off (player heights) they give
## up; their attack.
const ALERT_RADIUS := 5.0
const ANGER_TIME := 20.0
const GIVE_UP := 8.0
const ATTACK_DAMAGE := 3.0
const ATTACK_TIME := 1.1  # seconds between attacks
const ATTACK_REACH := 0.55  # player heights, from its middle to the player's
const ATTACK_LUNGE := 1.2  # how hard it leaps at them (player heights a second)
## Eggs: seconds between a grown chiggin's eggs (at random between), none
## while there are MAX_EGGS_NEAR eggs or CROWD chiggins within EGG_NEAR
## player heights.
const LAY_TIME := [360.0, 720.0]
const MAX_EGGS_NEAR := 2
const CROWD := 10
const EGG_NEAR := 8.0
## Brooding: seconds on the egg, then off it (at random between); how far
## off (player heights) it goes; an egg left alone this long (seconds) may
## be taken on by another within FIND_EGG player heights.
const SIT_TIME := [40.0, 90.0]
const BREAK_TIME := [8.0, 20.0]
const BROOD_RANGE := 2.5
const UNATTENDED := 15.0
const FIND_EGG := 5.0
## Territory: nearer its egg than this (player heights) for TERRITORY_TIME
## seconds, and a brooder attacks; it gives up past TERRITORY_CHASE.
const TERRITORY := 1.2
const TERRITORY_TIME := 3.0
const TERRITORY_CHASE := 4.0
## Babies: hatched this size, this colour (how much: its alpha), grown up
## in GROW_TIME seconds.
const BABY_SIZE := 0.35
const BABY_COLOR := Color(1.0, 0.86, 0.12, 0.9)
const GROW_TIME := 1200.0
const EGG_SCENE := "res://scenes/entities/chig_egg.tscn"

@export var walk_speed := 7.0
@export var run_speed := 20.0
@export var turn_speed := 2.5  # radians a second, at most

var wander_dir := Vector3.RIGHT
var wander_timer := 0.0
var walking := false
## Whether it has its hoog (a queschig); null till it's decided (as it's
## made: HOOK_CHANCE).
var hooked = null
## What it's angry at (the player's body), and for how long yet.
var anger_target: Node3D = null
var anger_time := 0.0
var _attack_wait := 0.0
var _world: Node = null
## Its age, seconds (-1: grown).
var age := -1.0
var _shown_growth := -1.0
## Eggs: till the next; the one it broods (and its id, to find it again
## after loading); whether it's on it; till it gets on or off it; how long
## the player's been too near it.
var lay_timer := -1.0
var brood_egg: Node3D = null
var brood_id := ""
var sitting := false
var brood_timer := 0.0
var _near_time := 0.0
var _scan_timer := 0.0
## The angry shape key baked in (_set_mood()).
var _angry_baked := false

## Bakes of the source meshes: [mesh, hookless, angry] -> {"mesh": ArrayMesh,
## "verts": every vertex where the bake has it (SculptMesh's order: its
## surfaces' one after another), "moved": PackedInt32Array (those the keys
## move)}; and each mesh's hoog box (its space, at rest: AABB()).
static var _bakes := {}
static var _hoog_boxes := {}
## Each rigged mesh's hoog bones: mesh -> {"hoog": its skin's bind indices
## of HOOG_BONES, "head": the bind index of the bone they hang from}.
static var _hoog_binds := {}


func _base_animations() -> Array:
	return [IDLE, WALK, RUN, SIT, FLAP, SLEEP]


func _head_animation() -> String:
	return HEAD_TURN


func _attack_animation() -> String:
	return ATTACK


func _angry_animation() -> String:
	return ANGRY


func _is_angry() -> bool:
	return anger_target != null


func _action() -> String:
	if state != State.UP or air_time > air_delay:
		return FLAP
	if anger_target != null and not freeze:
		return RUN if animator != null and animator.has_animation(RUN) else WALK
	if sitting:
		return SIT if animator != null and animator.has_animation(SIT) else IDLE
	return WALK if walking and not freeze else IDLE


func _sleep_animation() -> String:
	for a in [SLEEP, SIT]:
		if animator != null and animator.has_animation(a):
			return a
	return IDLE


## Not while angry; a brooder only on its egg.
func _can_sleep() -> bool:
	if anger_target != null:
		return false
	return sitting if is_brooding() else true


func _while_asleep(_delta: float) -> void:
	if sitting and is_brooding():
		var to: Vector3 = brood_egg.global_position - global_position
		to.y = 0.0
		if to.length() < get_bound_radius() * 0.5:
			brood_egg.warm()


## Woken: a queschig goes for whoever woke it (else the player, if near).
func _woken(p_by: Node3D) -> void:
	if hooked != true or is_baby():
		return
	var target := p_by if p_by != null else _nearest_player(_height() * 3.0)
	if target != null:
		provoke(target)


func walking_stop() -> void:
	walking = false


func _model_forward() -> Vector3:
	return Vector3.RIGHT


## What it's called: a chig, or (with its hoog) a queschig; a baby one.
func display_name() -> String:
	var kind := "Queschig" if hooked == true else "Chig"
	return "Baby " + kind.to_lower() if is_baby() else kind


func is_baby() -> bool:
	return age >= 0.0


func is_brooding() -> bool:
	return brood_egg != null and is_instance_valid(brood_egg) and not brood_egg.is_queued_for_deletion()


func _ready() -> void:
	if hooked == null:
		hooked = randf() < HOOK_CHANCE
	super()
	_world = get_tree().get_first_node_in_group("world")
	wander_timer = randf_range(1.0, 4.0)
	var a := randf() * TAU
	wander_dir = Vector3(cos(a), 0.0, sin(a))
	if lay_timer < 0.0:
		lay_timer = randf_range(LAY_TIME[0], LAY_TIME[1])


func _enter_tree() -> void:
	add_to_group("chiggins")


# --- Its model: shape keys ------------------------------------------------------------

## Its model, with its shape keys baked in: the hoog off unless it's a
## queschig, angry if it's angry (and has the key).
func load_model(p_root: Node3D) -> void:
	if hooked == null:
		hooked = randf() < HOOK_CHANCE
	if hooked == false or _angry_baked:
		for mesh: MeshInstance3D in p_root.find_children("*", "MeshInstance3D", true, false):
			if mesh.mesh is ArrayMesh:
				_note_hoog_binds(mesh)
				mesh.mesh = _bake(mesh.mesh, hooked == false, _angry_baked).mesh
	super(p_root)


## A queschig (p_on) or a chig. A queschig losing its hoog keeps what's been
## sculpted and painted on it (the hoog's own vertices go where the shape
## key has them: into its head).
func set_hooked(p_on: bool) -> void:
	if hooked == p_on and model_root != null:
		return
	_rebake(p_on, _angry_baked)


## Its model made again for p_hooked / p_angry, keeping what's been done to
## it (the vertices either bake moves go where the new one has them).
func _rebake(p_hooked: bool, p_angry: bool) -> void:
	var edits := get_model_edits()
	var sources := _source_meshes()
	var old := []
	for m in sources:
		old.append(_bake(m, hooked == false, _angry_baked) if m != null else {})
	hooked = p_hooked
	_angry_baked = p_angry
	if model == null:
		return
	load_model(model.instantiate())
	animator = model_animator()
	if animator != null:
		_build_tree()
	_shown_growth = -1.0  # (its tint again, on the new meshes)
	_angry_shown = -1.0
	if edits.is_empty() or not edits.get("meshes") is Array:
		return
	for k in mini(edits.meshes.size(), sources.size()):
		if sources[k] != null:
			edits.meshes[k] = _moved_in_edits(edits.meshes[k], old[k], _bake(sources[k], hooked == false, _angry_baked))
	set_model_edits(edits)


## Its model for saving (Ctrl+P: world.gd, model_export.gd): as a
## queschig, not angry, whatever it is now (a chig's would have its hoog
## pulled in for good), with the file's shape keys put back on.
func export_model() -> Node3D:
	var was_hooked: bool = hooked == true
	var was_angry := _angry_baked
	if not was_hooked or was_angry:
		_rebake(true, false)
	var root := ModelExport.scene_from_model(self)
	ModelExport.restore_keys(root, _source_meshes())
	if not was_hooked or was_angry:
		_rebake(was_hooked, was_angry)
	return root


## The angry key shown or not (when it has one: else creature.gd's).
func _show_angry(p_amount: float) -> void:
	if not _has_key(ANGRY_SHAPE):
		super(p_amount)
		return
	var on := p_amount > 0.5
	if on != _angry_baked:
		_rebake(hooked == true, on)


## Whether its model has the shape key p_name.
func _has_key(p_name: String) -> bool:
	for m in _source_meshes():
		if m != null:
			for i in (m as ArrayMesh).get_blend_shape_count():
				if str((m as ArrayMesh).get_blend_shape_name(i)) == p_name:
					return true
	return false


## The .glb's own meshes, in its meshes' order (before any bake).
static var _sources := {}
func _source_meshes() -> Array:
	if model == null:
		return []
	if not _sources.has(model):
		var list := []
		var root := model.instantiate()
		for mesh: MeshInstance3D in root.find_children("*", "MeshInstance3D", true, false):
			list.append(mesh.mesh if mesh.mesh is ArrayMesh else null)
			if mesh.mesh is ArrayMesh:
				_note_hoog_binds(mesh)
		root.free()
		_sources[model] = list
	return _sources[model]


## Notes which of a rigged mesh's skin binds are its hoog's (_hoog_binds).
static func _note_hoog_binds(p_instance: MeshInstance3D) -> void:
	if _hoog_binds.has(p_instance.mesh) or p_instance.skin == null:
		return
	var skeleton := p_instance.get_node_or_null(p_instance.skeleton) as Skeleton3D
	var skin := p_instance.skin
	var hoog := PackedInt32Array()
	var bone_of := func(b: int) -> int:
		var bind_name := str(skin.get_bind_name(b))
		if bind_name != "" and skeleton != null:
			return skeleton.find_bone(bind_name)
		return skin.get_bind_bone(b)
	var name_of := func(bone: int) -> String:
		return skeleton.get_bone_name(bone).to_lower() if skeleton != null and bone >= 0 else ""
	var head_bone := -1
	for b in skin.get_bind_count():
		var bone: int = bone_of.call(b)
		var bone_name: String = name_of.call(bone)
		if HOOG_BONES.any(func(prefix: String) -> bool: return bone_name.begins_with(prefix)):
			hoog.append(b)
			var parent := skeleton.get_bone_parent(bone)
			if parent >= 0 and not HOOG_BONES.any(func(prefix: String) -> bool: return name_of.call(parent).begins_with(prefix)):
				head_bone = parent
	if hoog.is_empty():
		return
	var head := -1
	for b in skin.get_bind_count():
		if bone_of.call(b) == head_bone:
			head = b
	_hoog_binds[p_instance.mesh] = {"hoog": hoog, "head": head}


## Which vertices of p_mesh are its hoog's, by its bones (_hoog_binds):
## surface after surface, PackedByteArray (1: the hoog's); empty if it
## isn't rigged so.
static func _hoog_by_bones(p_mesh: ArrayMesh) -> Array:
	var binds: Dictionary = _hoog_binds.get(p_mesh, {})
	if binds.is_empty():
		return []
	var out := []
	for s in p_mesh.get_surface_count():
		var arrays := p_mesh.surface_get_arrays(s)
		var count := (arrays[Mesh.ARRAY_VERTEX] as PackedVector3Array).size()
		var mask := PackedByteArray()
		mask.resize(count)
		if arrays[Mesh.ARRAY_BONES] != null and arrays[Mesh.ARRAY_WEIGHTS] != null and count > 0:
			var bones = arrays[Mesh.ARRAY_BONES]
			var weights = arrays[Mesh.ARRAY_WEIGHTS]
			var per: int = bones.size() / count
			for v in count:
				var w := 0.0
				for k in per:
					if int(bones[v * per + k]) in binds.hoog:
						w += float(weights[v * per + k])
				mask[v] = 1 if w > 0.5 else 0
		out.append(mask)
	return out


## p_arrays' bone weights with its hoog's (_hoog_binds) given to the bone it
## hangs from (a hoog pulled in: it no longer moves as the hoog would).
static func _unrig_hoog(p_mesh: ArrayMesh, p_arrays: Array) -> void:
	var binds: Dictionary = _hoog_binds.get(p_mesh, {})
	if binds.is_empty() or int(binds.head) < 0 or p_arrays[Mesh.ARRAY_BONES] == null or p_arrays[Mesh.ARRAY_WEIGHTS] == null:
		return
	var bones = p_arrays[Mesh.ARRAY_BONES]
	for i in bones.size():
		if int(bones[i]) in binds.hoog:
			bones[i] = binds.head
	p_arrays[Mesh.ARRAY_BONES] = bones


## Where a shape key has each vertex of p_mesh, surface after surface
## (PackedVector3Array; empty if it has no such key).
static func _key_targets(p_mesh: ArrayMesh, p_name: String) -> Array:
	var key := -1
	for i in p_mesh.get_blend_shape_count():
		if str(p_mesh.get_blend_shape_name(i)) == p_name:
			key = i
	var out := []
	if key < 0:
		return out
	for s in p_mesh.get_surface_count():
		var verts: PackedVector3Array = p_mesh.surface_get_arrays(s)[Mesh.ARRAY_VERTEX]
		var shapes := p_mesh.surface_get_blend_shape_arrays(s)
		var target := PackedVector3Array(verts)
		if key < shapes.size():
			var keyed: PackedVector3Array = (shapes[key] as Array)[Mesh.ARRAY_VERTEX]
			for v in mini(verts.size(), keyed.size()):
				# (Godot keeps a shape key's vertices where they go, or, made
				# relative, how far they move.)
				target[v] = keyed[v] + (verts[v] if p_mesh.blend_shape_mode == Mesh.BLEND_SHAPE_MODE_RELATIVE else Vector3.ZERO)
		out.append(target)
	return out


## p_mesh with its keys baked in (_bakes): hookless (the hoog's vertices
## pulled together just inside the top of what's left: a key that shrinks
## the hoog to a stub would leave a sliver) and angry.
static func _bake(p_mesh: ArrayMesh, p_hookless: bool, p_angry: bool) -> Dictionary:
	var cache_key := [p_mesh, p_hookless, p_angry]
	if _bakes.has(cache_key):
		return _bakes[cache_key]
	var base := []
	for s in p_mesh.get_surface_count():
		base.append(p_mesh.surface_get_arrays(s)[Mesh.ARRAY_VERTEX])
	var now := []
	for b in base:
		now.append(PackedVector3Array(b))
	var reach := HOOG_MOVE * p_mesh.get_aabb().get_longest_axis_size()
	var by_bones := false
	if p_hookless:
		# Which vertices are the hoog's: the ones its key moves far, or
		# (no key) the ones its bones carry.
		var hookless := _key_targets(p_mesh, HOOKLESS_SHAPE)
		var mask := []
		if hookless.is_empty():
			mask = _hoog_by_bones(p_mesh)
			by_bones = not mask.is_empty()
			hookless = base
		else:
			for s in base.size():
				var m := PackedByteArray()
				m.resize((base[s] as PackedVector3Array).size())
				for v in m.size():
					m[v] = 1 if (hookless[s][v] as Vector3).distance_to(base[s][v]) > reach else 0
				mask.append(m)
		if not mask.is_empty():
			var top := -INF
			var middle := Vector3.ZERO
			var count := 0
			var box := AABB()
			for s in base.size():
				for v in (base[s] as PackedVector3Array).size():
					var from: Vector3 = base[s][v]
					var to: Vector3 = hookless[s][v]
					if mask[s][v] == 1:
						middle += to
						box = box.expand(from) if count > 0 else AABB(from, Vector3.ZERO)
						count += 1
					else:
						top = maxf(top, to.y)
			if count > 0:
				middle /= count
				_hoog_boxes[p_mesh] = box
			var inside := Vector3(middle.x, minf(middle.y, top) - reach, middle.z)
			for s in base.size():
				for v in (base[s] as PackedVector3Array).size():
					now[s][v] = inside if mask[s][v] == 1 else hookless[s][v]
	if p_angry:
		var angry := _key_targets(p_mesh, ANGRY_SHAPE)
		for s in mini(base.size(), angry.size()):
			for v in (base[s] as PackedVector3Array).size():
				now[s][v] += angry[s][v] - base[s][v]
	var bake := {"mesh": p_mesh, "verts": PackedVector3Array(), "moved": PackedInt32Array()}
	var out := ArrayMesh.new()
	var offset := 0
	for s in base.size():
		var arrays := p_mesh.surface_get_arrays(s)
		var verts: PackedVector3Array = now[s]
		for v in verts.size():
			if verts[v].distance_to(base[s][v]) > 1e-3:
				bake.moved.append(offset + v)
		bake.verts.append_array(verts)
		arrays[Mesh.ARRAY_VERTEX] = verts
		if by_bones:
			_unrig_hoog(p_mesh, arrays)
		out.add_surface_from_arrays(p_mesh.surface_get_primitive_type(s), arrays)
		out.surface_set_material(s, p_mesh.surface_get_material(s))
		out.surface_set_name(s, p_mesh.surface_get_name(s))
		offset += verts.size()
	out.resource_name = p_mesh.resource_name
	if p_hookless or p_angry:
		bake.mesh = out
	_bakes[cache_key] = bake
	return bake


## A mesh's saved edits (SculptMesh get_edits(): each vertex's rest place
## and colour) with the vertices either bake moves put where p_new has them.
static func _moved_in_edits(p_edits: Dictionary, p_old: Dictionary, p_new: Dictionary) -> Dictionary:
	var moved := {}
	for i in p_old.get("moved", PackedInt32Array()):
		moved[i] = true
	for i in p_new.moved:
		moved[i] = true
	if moved.is_empty() or not p_edits.get("data") is PackedByteArray:
		return p_edits
	var raw: PackedByteArray = (p_edits.data as PackedByteArray).decompress(int(p_edits.size), FileAccess.COMPRESSION_ZSTD)
	if raw.size() != int(p_edits.size):
		return p_edits
	var verts: PackedVector3Array = p_new.verts
	for i: int in moved:
		var at := i * 16
		if at + 12 > raw.size() or i >= verts.size():
			continue
		raw.encode_float(at, verts[i].x)
		raw.encode_float(at + 4, verts[i].y)
		raw.encode_float(at + 8, verts[i].z)
	var out := p_edits.duplicate()
	out.data = raw.compress(FileAccess.COMPRESSION_ZSTD)
	return out


## Where its hoog is (world space; empty if it has none).
func hoog_box() -> AABB:
	if hooked != true or model_root == null:
		return AABB()
	var sources := _source_meshes()
	var meshes := model_meshes()
	for k in mini(sources.size(), meshes.size()):
		if sources[k] == null:
			continue
		_bake(sources[k], true, false)  # (works the box out)
		var bones := _hoog_bone_box(meshes[k])
		if bones.size != Vector3.ZERO:
			return bones
		var box: AABB = _hoog_boxes.get(sources[k], AABB())
		if box.size != Vector3.ZERO:
			return (meshes[k] as MeshInstance3D).global_transform * box
	return AABB()


## A rigged hoog's box (world space): round its bones, as they are now
## (AABB() if it has none).
func _hoog_bone_box(p_instance: MeshInstance3D) -> AABB:
	var skeleton := p_instance.get_node_or_null(p_instance.skeleton) as Skeleton3D
	if skeleton == null:
		return AABB()
	var box := AABB()
	var any := false
	for b in skeleton.get_bone_count():
		var bone_name := skeleton.get_bone_name(b).to_lower()
		if not HOOG_BONES.any(func(prefix: String) -> bool: return bone_name.begins_with(prefix)):
			continue
		var at := skeleton.global_transform * skeleton.get_bone_global_pose(b).origin
		box = box.expand(at) if any else AABB(at, Vector3.ZERO)
		any = true
	if not any:
		return AABB()
	return box.grow(maxf(box.get_longest_axis_size() * 0.3, get_bound_radius() * 0.25))


## Cut (survival: a tool's gash, along p_points, p_radius wide): cut where
## its hoog is, the hoog comes off. Returns where it was (null: it didn't).
func cut_at(p_points: Array, p_radius: float):
	var box := hoog_box()
	if box.size == Vector3.ZERO:
		return null
	var grown := box.grow(p_radius)
	for p: Vector3 in p_points:
		if grown.has_point(p):
			var at := box.get_center()
			set_hooked(false)
			return at
	return null


# --- Saving ---------------------------------------------------------------------------

## What it has of its own to save (creatures.gd): its age, its egg.
func own_state() -> Dictionary:
	var out := {"lay_timer": lay_timer}
	if age >= 0.0:
		out.age = age
	if is_brooding():
		out.brood_id = str(brood_egg.egg_id)
		out.sitting = sitting
	return out


func set_own_state(p_state: Dictionary) -> void:
	lay_timer = float(p_state.get("lay_timer", lay_timer))
	age = float(p_state.get("age", -1.0))
	brood_id = str(p_state.get("brood_id", ""))
	sitting = bool(p_state.get("sitting", false)) and brood_id != ""
	_shown_growth = -1.0


# --- Anger ----------------------------------------------------------------------------

## Hurt: angry at whoever did it (a queschig, or one brooding), and so are
## the queschigs that see it.
func _hurt_by(p_by: Node3D) -> void:
	if p_by == null:
		return
	provoke(p_by)
	for body in get_tree().get_nodes_in_group("chiggins"):
		if body != self and is_instance_valid(body):
			body.saw_hurt(self, p_by)


## A fellow chiggin p_victim hurt by p_by: a queschig near enough to see it
## (nothing in between) goes for them.
func saw_hurt(p_victim: Node3D, p_by: Node3D) -> void:
	if hooked != true or is_baby() or _world == null:
		return
	var reach: float = _world.player_height * ALERT_RADIUS
	if global_position.distance_to(p_victim.global_position) > reach:
		return
	var eye := global_position + Vector3.UP * get_bound_radius()
	var blocked = _world.terrain.raycast(eye, (p_victim.global_position - eye).normalized(), eye.distance_to(p_victim.global_position))
	if blocked == null:
		provoke(p_by)


## Angry at p_target: a queschig, or one brooding, runs at them and attacks.
func provoke(p_target: Node3D) -> void:
	if is_baby() or not (hooked == true or is_brooding()):
		return
	anger_target = p_target
	anger_time = ANGER_TIME
	sleeping = false
	_get_off()


# --- What it does ---------------------------------------------------------------------

## Wandering (laying now and then, taking on eggs left alone); brooding;
## a baby keeping near the grown ones; angry: running at what it's angry
## at, attacking once near.
func _move(delta: float, p_on_feet: bool) -> void:
	if brood_id != "" and not is_brooding():
		_find_brood()
	if anger_target != null:
		_chase(delta, p_on_feet)
		return
	if is_brooding():
		_brood(delta, p_on_feet)
		return
	_get_off()
	if not is_baby():
		_eggs(delta, p_on_feet)
	_wander(delta, p_on_feet)


func _wander(delta: float, p_on_feet: bool) -> void:
	wander_timer -= delta
	if wander_timer <= 0.0:
		walking = not walking
		wander_timer = randf_range(3.0, 7.0) if walking else randf_range(2.0, 5.0)
		if walking:
			var a := randf() * TAU
			wander_dir = Vector3(cos(a), 0.0, sin(a))
			if is_baby():
				# (towards the nearest grown one, if it's strayed)
				var grown := _nearest_grown()
				if grown != null:
					var to := grown.global_position - global_position
					to.y = 0.0
					if to.length() > _height() * 1.0:
						wander_dir = to.normalized()
	_go(delta, p_on_feet, wander_dir, walk_speed * _size() if walking else 0.0)


func _height() -> float:
	return _world.player_height if _world != null else 16.0


## Its size, as a baby grows (1 grown).
func _size() -> float:
	return lerpf(BABY_SIZE, 1.0, clampf(age / GROW_TIME, 0.0, 1.0)) if is_baby() else 1.0


func _nearest_grown() -> Node3D:
	var best: Node3D = null
	var nearest := _height() * 6.0
	for body in get_tree().get_nodes_in_group("chiggins"):
		if body != self and is_instance_valid(body) and not body.is_baby():
			var d := global_position.distance_to(body.global_position)
			if d < nearest:
				nearest = d
				best = body
	return best


## Turning towards p_dir (flat) and, if p_speed, going that way.
func _go(delta: float, p_on_feet: bool, p_dir: Vector3, p_speed: float) -> void:
	var facing := _forward()
	facing = Vector3(facing.x, 0.0, facing.z)
	if facing.length_squared() > 1e-4 and p_on_feet:
		facing = facing.normalized()
		var angle := facing.signed_angle_to(p_dir, Vector3.UP)
		var turn := turn_speed * (2.0 if anger_target != null else 1.0)
		var want := clampf(angle * 3.0, -turn, turn) if p_speed > 0.0 else 0.0
		angular_velocity.y = lerpf(angular_velocity.y, want, minf(delta * 8.0, 1.0))
		if p_speed > 0.0 and touching:
			var flat := Vector3(linear_velocity.x, 0.0, linear_velocity.z)
			var go := facing * p_speed * clampf(1.0 - absf(angle) / PI, 0.3, 1.0)
			linear_velocity += (go - flat) * minf(delta * 6.0, 1.0)


func _chase(delta: float, p_on_feet: bool) -> void:
	anger_time -= delta
	_attack_wait -= delta
	var target := anger_target
	var height := _height()
	if not is_instance_valid(target) or anger_time <= 0.0 or not (hooked == true or is_brooding()):
		anger_target = null
		return
	var feet := target.global_position
	var to := feet + Vector3.UP * height * 0.3 - global_position
	if to.length() > height * GIVE_UP or (_world != null and (not _world.survival or _world.health.hp <= 0.0)):
		anger_target = null
		return
	if hooked != true and is_brooding() and brood_egg.global_position.distance_to(feet) > height * TERRITORY_CHASE:
		anger_target = null  # (a brooder: they've gone, back to its egg)
		return
	var flat := Vector3(to.x, 0.0, to.z)
	var dir := flat.normalized() if flat.length_squared() > 1e-4 else _forward()
	_go(delta, p_on_feet, dir, run_speed)
	if to.length() < height * ATTACK_REACH + get_bound_radius() and _attack_wait <= 0.0 and p_on_feet:
		_attack_wait = ATTACK_TIME
		play_attack()
		linear_velocity += dir * height * ATTACK_LUNGE * 0.3 + Vector3.UP * height * 0.4
		if _world != null:
			_world.health.hurt(ATTACK_DAMAGE, global_position, dir * height * 2.0 + Vector3.UP * height * 1.2, self)


# --- Eggs -----------------------------------------------------------------------------

## A grown one, not brooding: now and then laying an egg (not when there
## are eggs or chiggins enough about), and looking for eggs left alone.
func _eggs(delta: float, p_on_feet: bool) -> void:
	_scan_timer -= delta
	if _scan_timer <= 0.0:
		_scan_timer = 2.0
		var height := _height()
		for egg in get_tree().get_nodes_in_group("chig_eggs"):
			if is_instance_valid(egg) and not egg.is_queued_for_deletion() and egg.is_alone(UNATTENDED) \
					and global_position.distance_to(egg.global_position) < height * FIND_EGG:
				_take_on(egg)
				return
	lay_timer -= delta
	if lay_timer > 0.0 or not p_on_feet or freeze:
		return
	lay_timer = randf_range(LAY_TIME[0], LAY_TIME[1])
	if _crowded():
		return
	lay_egg()


## Whether there are eggs or chiggins enough near already.
func _crowded() -> bool:
	var near := _height() * EGG_NEAR
	var eggs := 0
	for egg in get_tree().get_nodes_in_group("chig_eggs"):
		if is_instance_valid(egg) and egg.global_position.distance_to(global_position) < near:
			eggs += 1
	var others := 0
	for body in get_tree().get_nodes_in_group("chiggins"):
		if is_instance_valid(body) and body.global_position.distance_to(global_position) < near:
			others += 1
	return eggs >= MAX_EGGS_NEAR or others >= CROWD


## Lays an egg behind it, and starts brooding it. Returns it.
func lay_egg() -> Node3D:
	var scene := load(EGG_SCENE) as PackedScene
	if scene == null:
		return null
	var egg := scene.instantiate() as DensityBody3D
	get_parent().add_child(egg)
	var back := -_forward()
	back.y = 0.0
	egg.global_position = global_position + back.normalized() * get_bound_radius() * 0.6 + Vector3.UP * 0.5
	_take_on(egg)
	return egg


## Broods p_egg from now on (it's this one's, and this one stays: no despawning).
func _take_on(p_egg: Node3D) -> void:
	brood_egg = p_egg
	brood_id = str(p_egg.egg_id)
	p_egg.sitter = self
	remove_meta("spawned")
	sitting = false
	brood_timer = 0.0


## Finds the egg it brooded again (after loading): by its id.
func _find_brood() -> void:
	for egg in get_tree().get_nodes_in_group("chig_eggs"):
		if is_instance_valid(egg) and str(egg.egg_id) == brood_id:
			brood_egg = egg
			if egg.sitter == null or not is_instance_valid(egg.sitter):
				egg.sitter = self
			return
	if _world != null and global_position.distance_to(_world.camera.global_position) < _world.terrain.simulation_radius * 0.5:
		brood_id = ""  # (near, and not there: gone)
		sitting = false


## Brooding: on the egg a long while, off it a little, never far; and
## seeing off whoever comes too near it.
func _brood(delta: float, p_on_feet: bool) -> void:
	var egg := brood_egg
	if egg.sitter != self and is_instance_valid(egg.sitter):
		brood_egg = null  # (another has it)
		brood_id = ""
		_get_off()
		return
	egg.sitter = self
	var height := _height()
	# Too near its egg too long: it attacks (survival).
	if _world != null and _world.survival:
		var player: Node3D = _world.player
		if player.global_position.distance_to(egg.global_position) < height * TERRITORY:
			_near_time += delta
			if _near_time > TERRITORY_TIME:
				_near_time = 0.0
				provoke(player)
				return
		else:
			_near_time = maxf(_near_time - delta, 0.0)
	brood_timer -= delta
	if brood_timer <= 0.0:
		if sitting:
			_get_off()
			brood_timer = randf_range(BREAK_TIME[0], BREAK_TIME[1])
		else:
			sitting = true
			brood_timer = randf_range(SIT_TIME[0], SIT_TIME[1])
	var to: Vector3 = egg.global_position - global_position
	to.y = 0.0
	if sitting:
		var reach: float = get_bound_radius() + egg.get_bound_radius()
		if to.length() > reach:
			# (on its way back to it)
			set_collide_with_bodies(true)
			_go(delta, p_on_feet, to.normalized(), walk_speed)
			return
		# At it: drawn over it (they don't push each other apart
		# meanwhile), and on it, still, it's warmed.
		set_collide_with_bodies(false)
		sleeping = false
		if to.length() < get_bound_radius() * 0.5:
			egg.warm()
		linear_velocity.x = to.x * 6.0
		linear_velocity.z = to.z * 6.0
		angular_velocity.y *= 0.8
		walking = false
		return
	# Off it: wandering, never far.
	if to.length() > height * BROOD_RANGE:
		wander_dir = to.normalized()
		walking = true
	_wander(delta, p_on_feet)


## Off its egg (if it was on it): bumping into things again.
func _get_off() -> void:
	if sitting:
		sitting = false
	if not get_collide_with_bodies():
		set_collide_with_bodies(true)


# --- Growing up -----------------------------------------------------------------------

## A baby, just hatched: small and yellow.
func make_baby() -> void:
	age = 0.0
	_shown_growth = -1.0
	_grow(0.0)


## A baby growing: bigger, and its yellow fading, till it's grown.
func _grow(p_delta: float) -> void:
	if age < 0.0:
		if _shown_growth != 1.0 and _shown_growth >= 0.0:
			_show_growth(1.0)
		return
	if not freeze:
		age += p_delta
	var g := clampf(age / GROW_TIME, 0.0, 1.0)
	if absf(g - _shown_growth) > 0.01 or _shown_growth < 0.0:
		_show_growth(g)
	if g >= 1.0:
		age = -1.0  # (grown)


func _show_growth(p_growth: float) -> void:
	_shown_growth = p_growth
	var size := lerpf(BABY_SIZE, 1.0, p_growth)
	if absf(scale.x - size) > 0.005:
		scale = Vector3.ONE * size
		refresh_mesh_hull()
	var tint := Color(BABY_COLOR.r, BABY_COLOR.g, BABY_COLOR.b, BABY_COLOR.a * (1.0 - p_growth))
	for mesh in model_meshes():
		(mesh as GeometryInstance3D).set_instance_shader_parameter("tint", tint)


func _process(delta: float) -> void:
	super(delta)
	_grow(delta)
