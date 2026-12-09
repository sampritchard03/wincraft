extends "res://scripts/objects/entities/creature.gd"
## The blob: a little shiny slime of one pure colour, and a shape by it: red
## ones are balls, green ones triangular prisms, blue ones cubes (kind). It
## rolls about as a humbleweed does, and pulses, faster and harder the
## more worked up it is (its activity, wandering up and down).
##
## Blobs that touch join, as by joints (springs between them: links, up to
## MAX_LINKS each), into a mass that rolls along together (after the
## nearest other mass, or you, close by), each blob in it still wriggling
## about on its own, held on by its links. A hard pull breaks a link. A
## mass is drawn as metaballs (blob_metaballs.gdshader): its blobs melt
## into each other, their shapes going soft where they're joined, their
## colours running together, each pulsing with its own activity. A blob
## that's been in a mass a while takes on the mass's colour (its mix), so
## a big old mass of reds, greens and blues is grey, pulsing faintly with
## the colours it's made of. Let them gather and they're a real problem:
## every blob in it hurts at a touch.
##
## Each blob is its own body (its collision a ball; its placeholder mesh is
## hidden: the metaballs are what's seen), hit and killed on its own.

const Placeholder := preload("res://scripts/objects/entities/placeholder_mesh.gd")
const MetaballShader := preload("res://shaders/blob_metaballs.gdshader")

enum Kind { RED, GREEN, BLUE }
## Each kind's colour (as pure as can be) and shape (the shader's: 0 ball,
## 1 triangular prism, 2 cube).
const COLORS := [Color(1, 0, 0), Color(0, 1, 0), Color(0, 0, 1)]
const SHAPES := [0, 1, 2]
## A blob's size (radius, voxels).
const RADIUS := 2.6
## Joining: links a blob may have, how hard they pull back to their length
## (and how damped), how far one stretches before it breaks (times its
## length), and the most blobs in one mass (the shader's MAX_PARTS).
const MAX_LINKS := 4
const SPRING := 14.0
const SPRING_DAMP := 3.0
const BREAK_AT := 2.6
const MAX_MASS := 32
## Rolling (player heights a second), how hard it gets going.
const ROLL_SPEED := 0.9
const ROLL_PUSH := 10.0
## A mass doesn't roll (its blobs would grind on each other, flinging them):
## it crawls, all of it the same way, faster the bigger it is (ROLL_SPEED,
## and this more for each blob in it, up to MASS_FASTEST times as fast),
## getting going this fast (of its speed, a second).
const MASS_SPEED_PER_BLOB := 0.12
const MASS_FASTEST := 3.0
const MASS_PUSH := 4.0
## Wriggling in a mass (player heights a second, times its activity).
const WRIGGLE := 1.2
## It goes after other masses this near, you this near (player heights).
const SEEK_BLOB := 10.0
const SEEK_PLAYER := 5.0
## Hurting you (survival): at a touch, this much, every ATTACK_TIME at most.
const ATTACK_DAMAGE := 1.0
const ATTACK_TIME := 1.0
## Seconds in a mass till it's taken the mass's colour all the way.
const MIX_TIME := 45.0

@export var kind := -1  # (-1: one at random)
## How worked up it is (0 .. 1): faster, harder pulsing and wriggling.
var activity := 0.5
## How much it's taken on the colours of the mass it's in (0 .. 1).
var mix := 0.0
var mix_color := Color(0.5, 0.5, 0.5)  # (the colour it's mixing towards)
## Its links: other blob's instance id -> the link's length.
var links := {}
var pulse := 0.0  # (-1 .. 1, now)
var _phase := 0.0
var _soft := 0.0  # (shown: its shape gone soft, joined)
var _wriggle := Vector3.ZERO
var _wriggle_t := 0.0
var _wander := Vector3.ZERO
var _wander_t := 0.0
var _attack_wait := 0.0
var _view: MeshInstance3D = null  # (drawing its mass: the mass's first blob's)
var _view_material: ShaderMaterial = null

## The masses (blobs joined to each other), worked out now and then for all.
static var _masses: Array = []  # [blob...] each
static var _mass_of := {}  # instance id -> its mass's index
static var _masses_at := -1000


func _ready() -> void:
	if kind < 0:
		kind = randi() % 3
	activity = randf_range(0.2, 0.9)
	_phase = randf() * TAU
	if model == null and model_root == null:
		var tool := Placeholder.begin()
		Placeholder.ball(tool, Vector3.ZERO, RADIUS, COLORS[kind], 0.0, 0, 6, 10)
		load_model(Placeholder.model_root(Placeholder.finish(tool)))
	super()
	for mesh in model_meshes():
		(mesh as MeshInstance3D).visible = false  # (the metaballs show it)
	add_to_group("blobs")
	_masses_at = -1000


func _exit_tree() -> void:
	for id in links:
		var other = instance_from_id(id)
		if other != null and is_instance_valid(other):
			other.links.erase(get_instance_id())
	links.clear()
	_masses_at = -1000
	_free_view()


## Saved with it (creatures.gd).
func own_state() -> Dictionary:
	return {"kind": kind, "mix": mix, "mix_color": mix_color, "activity": activity}


func set_own_state(p_state: Dictionary) -> void:
	kind = int(p_state.get("kind", kind))
	mix = float(p_state.get("mix", 0.0))
	mix_color = p_state.get("mix_color", mix_color)
	activity = float(p_state.get("activity", activity))


## Its own colour as it shows now: its kind's, taken towards its mass's.
func shown_color() -> Color:
	return (COLORS[kind] as Color).lerp(mix_color, mix)


## A blob doesn't stand: it's a lump.
func on_feet() -> bool:
	return touching or air_time < air_delay


## The masses, worked out again if they're old (every 0.2 seconds).
static func masses(p_tree: SceneTree) -> Array:
	var now := Time.get_ticks_msec()
	if now - _masses_at < 200:
		return _masses
	_masses_at = now
	_masses = []
	_mass_of = {}
	for b in p_tree.get_nodes_in_group("blobs"):
		if b.is_queued_for_deletion() or _mass_of.has(b.get_instance_id()):
			continue
		var mass := []
		var open := [b]
		_mass_of[b.get_instance_id()] = _masses.size()
		while not open.is_empty():
			var next = open.pop_back()
			mass.append(next)
			for id in next.links:
				var other = instance_from_id(id)
				if other != null and is_instance_valid(other) and not other.is_queued_for_deletion() and not _mass_of.has(id):
					_mass_of[id] = _masses.size()
					open.append(other)
		_masses.append(mass)
	return _masses


## The mass this blob is in ([self] alone).
func my_mass() -> Array:
	var all := masses(get_tree())
	var i: int = _mass_of.get(get_instance_id(), -1)
	return all[i] if i >= 0 and i < all.size() and all[i].has(self) else [self]


func _move(p_delta: float, _on_feet: bool) -> void:
	state = State.UP
	var h := _player_height()
	var w := get_tree().get_first_node_in_group("world")
	var mass := my_mass()
	# Its mood, and its pulse.
	activity = clampf(activity + randf_range(-0.25, 0.25) * p_delta, 0.1, 1.0)
	_phase += p_delta * (1.5 + activity * 5.0)
	pulse = sin(_phase)
	# Its links: pulled back to their length (each side pulls itself), or
	# broken stretched too far.
	for id in links.keys():
		var other = instance_from_id(id)
		if other == null or not is_instance_valid(other) or other.is_queued_for_deletion():
			links.erase(id)
			_masses_at = -1000
			continue
		var to: Vector3 = other.global_position - global_position
		var d := to.length()
		var rest: float = links[id]
		if d > rest * BREAK_AT:
			links.erase(id)
			other.links.erase(get_instance_id())
			_masses_at = -1000
			continue
		if d > 1e-4:
			var dir := to / d
			var closing: float = (other.linear_velocity - linear_velocity).dot(dir)
			linear_velocity += dir * ((d - rest) * SPRING + closing * SPRING_DAMP) * p_delta
	# Joining others it touches (masses not too big).
	if links.size() < MAX_LINKS:
		for other in get_tree().get_nodes_in_group("blobs"):
			if other == self or links.has(other.get_instance_id()) or other.links.size() >= MAX_LINKS or other.is_queued_for_deletion():
				continue
			var d := global_position.distance_to(other.global_position)
			if d < RADIUS * 2.0 * 1.25:
				var theirs: Array = other.my_mass()
				if theirs != mass and mass.size() + theirs.size() > MAX_MASS:
					continue
				var rest := RADIUS * 2.0  # (touching: not pulled into each other, against their collisions)
				links[other.get_instance_id()] = rest
				other.links[get_instance_id()] = rest
				_masses_at = -1000  # (they've changed)
				break
	# Mixing with the mass's colours.
	if mass.size() > 1:
		var sum := Color(0, 0, 0)
		for b in mass:
			sum += COLORS[b.kind]
		mix_color = Color(sum.r / mass.size(), sum.g / mass.size(), sum.b / mass.size())
		mix = minf(mix + p_delta / MIX_TIME, 1.0)
	_soft = move_toward(_soft, 0.8 if not links.is_empty() else 0.0, p_delta * 1.5)
	# Where the mass is going: after the nearest other mass, or you near.
	var centre := Vector3.ZERO
	for b in mass:
		centre += b.global_position
	centre /= mass.size()
	var goal := Vector3.INF
	var best := SEEK_BLOB * h
	for other in masses(get_tree()):
		if other == mass or other.has(self):
			continue
		var d: float = other[0].global_position.distance_to(centre)
		if d < best:
			best = d
			goal = other[0].global_position
	if w != null and w.player != null and w.survival:
		var to_player: Vector3 = w.player.global_position - global_position
		if to_player.length() < SEEK_PLAYER * h + RADIUS * mass.size():
			goal = w.player.global_position
		_attack_wait -= p_delta
		if to_player.length() < RADIUS + h * 0.45 and _attack_wait <= 0.0 and w.health != null:
			_attack_wait = ATTACK_TIME
			w.health.hurt(ATTACK_DAMAGE, global_position, to_player.normalized() * h * 1.2, self)
	var dir := Vector3.ZERO
	if goal != Vector3.INF:
		dir = goal - centre
	else:
		# (wandering: the mass's first blob picks for them all)
		var lead = mass[0]
		lead._wander_t -= p_delta / mass.size()
		if lead._wander_t <= 0.0:
			lead._wander_t = randf_range(3.0, 8.0)
			var a := randf() * TAU
			lead._wander = Vector3(cos(a), 0, sin(a)) if randf() < 0.7 else Vector3.ZERO
		dir = lead._wander
	dir.y = 0.0
	dir = dir.normalized() if dir.length_squared() > 1e-4 else Vector3.ZERO
	# Wriggling: its own way now and then, harder worked up.
	_wriggle_t -= p_delta
	if _wriggle_t <= 0.0:
		_wriggle_t = randf_range(0.3, 1.2) / (0.4 + activity)
		var a := randf() * TAU
		_wriggle = Vector3(cos(a), randf_range(-0.2, 0.6), sin(a))
	if mass.size() > 1:
		# A mass: every blob in it crawls the mass's way (on the ground, on
		# other blobs or held up by them), wriggling a little its own way.
		var speed := ROLL_SPEED * h * minf(1.0 + MASS_SPEED_PER_BLOB * (mass.size() - 1), MASS_FASTEST)
		var want := dir * speed + Vector3(_wriggle.x, 0, _wriggle.z) * WRIGGLE * activity * h * 0.3
		var flat := Vector3(linear_velocity.x, 0, linear_velocity.z).move_toward(want, speed * MASS_PUSH * p_delta)
		linear_velocity = Vector3(flat.x, linear_velocity.y + _wriggle.y * WRIGGLE * activity * h * p_delta, flat.z)
		angular_velocity = angular_velocity.move_toward(Vector3.ZERO, p_delta * 6.0)
		return
	if not touching:
		return
	var roll := dir + Vector3(_wriggle.x, 0, _wriggle.z) * 0.6 * activity
	if roll.length_squared() < 1e-3:
		angular_velocity = angular_velocity.move_toward(Vector3.ZERO, p_delta * 3.0)
		return
	var want := Vector3.UP.cross(roll.normalized()) * (ROLL_SPEED * h / RADIUS) * clampf(roll.length(), 0.3, 1.2)
	angular_velocity = angular_velocity.move_toward(want, ROLL_PUSH * p_delta)


func _process(p_delta: float) -> void:
	super(p_delta)
	var mass := my_mass()
	# The mass's first blob (by id) draws it.
	var leader = mass[0]
	for b in mass:
		if b.get_instance_id() < leader.get_instance_id():
			leader = b
	if leader != self:
		_free_view()
		return
	_draw_mass(mass)


func _free_view() -> void:
	if _view != null:
		model_material_variants().erase("blob:%d" % get_instance_id())
		_view.queue_free()
		_view = null
		_view_material = null


## The mass drawn: a box round it, the metaballs marched inside. Its
## material is one of entity.gd's variants while it's drawn (world.gd keeps
## their lighting as the ground's).
func _draw_mass(p_mass: Array) -> void:
	if _view == null:
		_view = MeshInstance3D.new()
		_view.name = "Metaballs"
		var box := BoxMesh.new()
		box.size = Vector3.ONE
		_view.mesh = box
		_view.top_level = true
		_view.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		_view_material = ShaderMaterial.new()
		_view_material.shader = MetaballShader
		_view.material_override = _view_material
		add_child(_view)
		model_material_variants()["blob:%d" % get_instance_id()] = _view_material
	var count := mini(p_mass.size(), MAX_MASS)
	var parts := PackedVector4Array()
	var looks := PackedVector4Array()
	var turns := PackedVector4Array()
	var softs := PackedFloat32Array()
	parts.resize(MAX_MASS)
	looks.resize(MAX_MASS)
	turns.resize(MAX_MASS)
	softs.resize(MAX_MASS)
	var lo := Vector3.INF
	var hi := -Vector3.INF
	for i in count:
		var b = p_mass[i]
		var r: float = RADIUS * (1.0 + 0.1 * b.pulse * (0.4 + b.activity))
		var at: Vector3 = b.global_position
		parts[i] = Vector4(at.x, at.y, at.z, r)
		# (its colour pulsing brighter and dimmer with it; linear)
		var c: Color = b.shown_color() * (0.7 + 0.3 * b.pulse * b.activity)
		var flash := 0.9 if b._flash > 0.0 else 0.0
		looks[i] = Vector4(c.r, c.g, c.b, float(SHAPES[b.kind]) + flash)
		var q: Quaternion = b.global_basis.get_rotation_quaternion()
		turns[i] = Vector4(q.x, q.y, q.z, q.w)
		softs[i] = b._soft
		lo = lo.min(at - Vector3.ONE * r * 1.6)
		hi = hi.max(at + Vector3.ONE * r * 1.6)
	var blend := RADIUS * 0.9
	lo -= Vector3.ONE * blend
	hi += Vector3.ONE * blend
	_view.global_transform = Transform3D(Basis.from_scale(hi - lo), (lo + hi) * 0.5)
	_view_material.set_shader_parameter("part_count", count)
	_view_material.set_shader_parameter("parts", parts)
	_view_material.set_shader_parameter("looks", looks)
	_view_material.set_shader_parameter("turns", turns)
	_view_material.set_shader_parameter("softs", softs)
	_view_material.set_shader_parameter("blend", blend)
	_view_material.set_shader_parameter("box_min", lo)
	_view_material.set_shader_parameter("box_max", hi)
