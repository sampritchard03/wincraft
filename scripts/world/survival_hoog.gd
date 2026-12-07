extends Node
## Survival: the queschig hoog (an item from a queschig: chiggin.gd), in hand.
##
## Left button on the ground: a snake hook that draws out the chosen
## material (inventory.gd chosen_material(); not the ground's own, which
## would copy ground for free), paid for from the inventory as it goes:
## what it lays is taken, and anything it pulls off is dropped.
##
## Right button on a creature or object: an orange tether ties it to the
## player, as long as it was then. Going further off pulls it along; held,
## the right button reels it in. Right button on nothing (or putting the
## hoog away) lets go.

const SNAKE_STEP := 0.5  # a step, in brush radii (world.gd's)
const SNAKE_STEPS := 8  # most steps a frame
const PULL := 10.0  # how hard a taut tether pulls (per unit stretched)
const REEL_SPEED := 1.5  # player heights a second
const REEL_DELAY := 0.25  # the right button held this long reels in
const ROPE_COLOR := Color(1.0, 0.5, 0.08)
const ROPE_SEGMENTS := 16

var world: Node  # world.gd
## Hooking: the brush's place, and how far off it's held.
var hooking := false
var hook_at := Vector3.ZERO
var hook_distance := 0.0
var _debt := 0.0
## The tether: the body, where on it (its own space), and how long.
var tether_body: DensityBody3D = null
var tether_local := Vector3.ZERO
var tether_length := 0.0
var _right_held := 0.0
var _right_was := false
var rope: MeshInstance3D
var _rope_mesh: ImmediateMesh


func _init(p_world: Node) -> void:
	name = "SurvivalHoog"
	world = p_world


func _ready() -> void:
	_rope_mesh = ImmediateMesh.new()
	rope = MeshInstance3D.new()
	rope.name = "Tether"
	rope.mesh = _rope_mesh
	rope.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	var look := StandardMaterial3D.new()
	look.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	look.albedo_color = ROPE_COLOR
	look.cull_mode = BaseMaterial3D.CULL_DISABLED
	rope.material_override = look
	rope.visible = false
	world.camera.get_parent().add_child.call_deferred(rope)


func in_hand() -> bool:
	return world.inventory.held().get("item", "") == "queschig_hoog"


## Each frame in survival with the hoog in hand (world.gd
## _survival_sculpt()): p_hit the ground aimed at (null: none), p_left /
## p_right the buttons held, p_body / p_point what body the crosshair's on.
func update(p_hit, p_left: bool, p_right: bool, p_body: DensityBody3D, p_point: Vector3, p_delta: float) -> void:
	# The left button: the hook (not while letting go of a tether).
	if p_left:
		_hook(p_hit)
	else:
		hooking = false
	# The right button: tie, reel, let go.
	if p_right and not _right_was:
		_right_held = 0.0
		if p_body != null and p_body != tether_body:
			tie(p_body, p_point)
		elif p_body == null and tether_body != null:
			let_go()
	if p_right:
		_right_held += p_delta
		if tether_body != null and _right_held > REEL_DELAY:
			tether_length = maxf(tether_length - REEL_SPEED * world.player_height * p_delta, world.player_height * 0.3)
	_right_was = p_right


## Ties the tether to p_body at p_point (world space).
func tie(p_body: DensityBody3D, p_point: Vector3) -> void:
	tether_body = p_body
	tether_local = p_body.to_local(p_point)
	tether_length = maxf(_hand().distance_to(p_point), world.player_height * 0.3)
	world.network.use(p_body)
	world._notify("Tethered. Hold the right button to reel it in; right button on nothing lets go")


func let_go() -> void:
	tether_body = null
	rope.visible = false


## Where the tether's held: the hand, a little ahead, low and right.
func _hand() -> Vector3:
	var hs: float = world.player_height / 16.0
	return world.camera.global_transform * (Vector3(0.45, -0.45, -0.9) * hs)


## Each physics frame: a taut tether pulls what it's tied to back in.
func physics_step(_p_delta: float) -> void:
	if tether_body == null:
		return
	if not is_instance_valid(tether_body) or tether_body.is_queued_for_deletion() or not world.survival or not in_hand():
		let_go()
		return
	var point := tether_body.to_global(tether_local)
	var d := point - _hand()
	var dist := d.length()
	if dist > tether_length * 3.0 + world.player_height * 6.0:
		let_go()  # (snapped)
		return
	if dist > tether_length and dist > 1e-4:
		var dir := d / dist
		var v := tether_body.linear_velocity
		var out_speed := v.dot(dir)
		if out_speed > 0.0:
			v -= dir * out_speed
		v -= dir * (dist - tether_length) * PULL
		tether_body.linear_velocity = v
		tether_body.sleeping = false
		if tether_body.freeze and not tether_body.get_meta("carried", false):
			tether_body.freeze = false
		world.network.use(tether_body)


## Each frame: the rope drawn from hand to what it's tied to, sagging as
## much as it's slack.
func draw_rope() -> void:
	if tether_body == null or not is_instance_valid(tether_body):
		rope.visible = false
		return
	rope.visible = true
	var a := _hand()
	var b := tether_body.to_global(tether_local)
	var slack := maxf(tether_length - a.distance_to(b), 0.0)
	var sag := minf(slack * 0.5, world.player_height)
	var hs: float = world.player_height / 16.0
	var points := PackedVector3Array()
	for i in ROPE_SEGMENTS + 1:
		var t := float(i) / ROPE_SEGMENTS
		points.append(a.lerp(b, t) + Vector3.DOWN * sag * 4.0 * t * (1.0 - t))
	_rope_mesh.clear_surfaces()
	_rope_mesh.surface_begin(Mesh.PRIMITIVE_TRIANGLES)
	var view: Vector3 = world.camera.global_position
	for i in ROPE_SEGMENTS:
		var p0 := points[i]
		var p1 := points[i + 1]
		var along := (p1 - p0).normalized()
		# (a flat strip, turned to face the camera: thin at the hand, so close
		# to the eye, thicker further off)
		var side0 := along.cross(view - p0).normalized() * lerpf(0.025, 0.12, float(i) / ROPE_SEGMENTS) * hs
		var side1 := along.cross(view - p1).normalized() * lerpf(0.025, 0.12, float(i + 1) / ROPE_SEGMENTS) * hs
		for v in [p0 - side0, p0 + side0, p1 + side1, p0 - side0, p1 + side1, p1 - side1]:
			_rope_mesh.surface_add_vertex(v)
	_rope_mesh.surface_end()


## One frame of the hook: the brush pulled towards where the crosshair is,
## held as far off as it began, laying the chosen material as it goes.
func _hook(p_hit) -> void:
	var camera: Camera3D = world.camera
	if not hooking:
		if p_hit == null:
			return
		hooking = true
		hook_at = p_hit
		hook_distance = camera.global_position.distance_to(p_hit)
	var inventory = world.inventory
	var material: int = inventory.chosen_material()
	if material < 0 or inventory.count_of(material) <= 0:
		if Time.get_ticks_msec() >= world.notice_until:
			world._notify("Nothing to draw out: pick up some material first")
		return
	var terrain: SculptTerrain = world.terrain
	var radius: float = world.survival_dig_radius()
	var target: Vector3 = camera.global_position + world.aim_dir() * hook_distance
	var max_step := minf(radius * SNAKE_STEP, 8.0)
	terrain.brush_shape_with_material = true
	terrain.brush_material = material
	for i in SNAKE_STEPS:
		var move: Vector3 = target - hook_at
		if move.length() < 0.05 or inventory.count_of(material) <= 0:
			break
		var step: Vector3 = move.limit_length(max_step)
		var middle: Vector3 = hook_at + step * 0.5
		var reach: float = radius + step.length() + 1.0
		var before: Dictionary = terrain.measure_solid(middle, reach)
		terrain.warp(PackedVector3Array([hook_at]), PackedVector3Array([step]), radius, false)
		var after: Dictionary = terrain.measure_solid(middle, reach)
		hook_at += step
		# What it added, paid for in the material it lays; what it took
		# off anything, dropped.
		var added := 0.0
		for id in after:
			added += float(after[id])
		for id in before:
			added -= float(before[id])
			var lost: float = float(before[id]) - float(after.get(id, 0.0))
			if lost > 0.01 and int(id) != material:
				world.drops.drop(middle, int(id), lost)
		_debt += maxf(added, 0.0)
		var whole := int(floor(_debt))
		if whole > 0:
			inventory.take_material(material, whole)
			_debt -= whole
	terrain.brush_shape_with_material = false
	world._digging_now = true
