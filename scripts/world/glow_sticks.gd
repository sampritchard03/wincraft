extends Node
## Survival's glow sticks: a stack of them in hand (inventory.gd: a stacking
## item, survival_tools.gd STACKING), the right button throws one. It flies
## point first, as an arrow does, and where it hits the ground it sticks
## in, a little way, and stays (frozen: physics_objects.gd keeps and saves
## it), glowing: it's made of star (MAT_STAR), whose light the terrain
## gathers from bodies as from the ground (SculptTerrain's glow lights).
## Thrown at a creature or an object, it bounces off and lies where it
## falls (still glowing). E on one picks it back up.
##
## Made at the workbench (workbench.gd): frog slime and star make six.

const ShapeBuilder := preload("res://scripts/objects/shape_builder.gd")

const TAG := "glow_stick"  # (physics_objects.gd entry "tag": what a stick is)
## Its size, of the player's height: its length and its radius.
const LENGTH := 0.32
const RADIUS := 0.045
## How far into the ground it sticks (of its length).
const EMBED := 0.3
## How fast it's thrown (player heights a second), and how high above the aim.
const SPEED := 6.0
const LOFT := 0.12
## How much more a stick lights round it than its bit of star would by
## itself (DensityBody3D glow_boost).
const GLOW_BOOST := 14.0
const VOXEL := 0.5  # (its shape's voxels: finer than the terrain's, it's small)

var world: Node  # world.gd
var _flying: Array[DensityBody3D] = []
var _throw_was := false  # (the right button's last frame)


func _init(p_world: Node) -> void:
	name = "GlowSticks"
	world = p_world


## Whether a glow stick is in hand.
func in_hand() -> bool:
	return world.inventory.held().get("item", "") == TAG


## Each frame a stack's in hand: the right button (p_right, held) throws
## one as it's pressed.
func update(p_right: bool) -> void:
	if p_right and not _throw_was:
		throw_one()
	_throw_was = p_right


## Throws one from the stack in hand, ahead.
func throw_one() -> DensityBody3D:
	var slot: Dictionary = world.inventory.held()
	if slot.get("item", "") != TAG or int(slot.get("count", 0)) <= 0:
		return null
	slot.count = int(slot.count) - 1
	if int(slot.count) <= 0:
		world.inventory.slots[world.inventory.selected] = {}
	world.inventory.changed.emit()
	var look: Vector3 = world.aim_dir()
	var height: float = world.player_height
	var from: Vector3 = world.camera.global_position + look * height * 0.4
	var velocity := (look + Vector3.UP * LOFT).normalized() * height * SPEED
	return launch(from, velocity)


## A stick flying from p_from at p_velocity.
func launch(p_from: Vector3, p_velocity: Vector3) -> DensityBody3D:
	var body: DensityBody3D = world.objects.add_shape_body(make_shape(world.player_height, world.material_names.find("star")), p_from)
	body.set_meta("tag", TAG)
	body.glow_boost = GLOW_BOOST
	body.mass = 0.2
	body.bounce = 0.2
	body.linear_velocity = p_velocity
	body.global_basis = _pointing(p_velocity)
	_flying.append(body)
	return body


## Its shape: a rod of star along its y, LENGTH long (of a player of
## p_height).
static func make_shape(p_height: float, p_star: int) -> DensityShape:
	var builder := ShapeBuilder.new(VOXEL)
	var half := p_height * LENGTH * 0.5
	var r := maxf(p_height * RADIUS, VOXEL * 1.2)
	builder.add_capsule(Vector3(0, -half, 0), Vector3(0, half, 0), r, r, maxi(p_star, 0))
	return builder.build()


## A frame turning its y along p_dir (its point, +y, first).
static func _pointing(p_dir: Vector3) -> Basis:
	var y := p_dir.normalized() if p_dir.length() > 1e-4 else Vector3.UP
	var x := y.cross(Vector3.UP if absf(y.y) < 0.95 else Vector3.RIGHT).normalized()
	return Basis(x, y, x.cross(y))


func _physics_process(delta: float) -> void:
	for i in range(_flying.size() - 1, -1, -1):
		var body := _flying[i]
		if not is_instance_valid(body) or body.freeze:
			_flying.remove_at(i)
			continue
		var length: float = world.player_height * LENGTH
		# (The terrain steps bodies before this: a stick that hit the
		# ground this frame has bounced already. It goes in along the way it
		# was flying before: its last velocity.)
		var velocity: Vector3 = body.get_meta("last_velocity", body.linear_velocity)
		var speed := velocity.length()
		if speed > world.player_height * 0.5:
			var dir := velocity / speed
			var tip := body.global_position + dir * length * 0.5
			var hit = world.terrain.raycast(tip - dir * length * 0.6, dir, speed * delta * 2.5 + length * 0.6)
			if hit != null:
				stick(body, hit, dir)
				_flying.remove_at(i)
				continue
		if body.linear_velocity.length() > world.player_height * 0.5:
			# Flying: point first.
			body.global_basis = _pointing(body.linear_velocity)
			body.angular_velocity = Vector3.ZERO
			body.set_meta("last_velocity", body.linear_velocity)
		elif body.is_touching_terrain() or body.sleeping:
			# (slowed, bounced off something: it lies where it is)
			body.remove_meta("last_velocity")
			_flying.remove_at(i)
		else:
			body.set_meta("last_velocity", body.linear_velocity)


## Sticks p_body into the ground at p_at, going in along p_dir.
func stick(p_body: DensityBody3D, p_at: Vector3, p_dir: Vector3) -> void:
	var length: float = world.player_height * LENGTH
	var basis := _pointing(p_dir)
	p_body.linear_velocity = Vector3.ZERO
	p_body.angular_velocity = Vector3.ZERO
	p_body.global_transform = Transform3D(basis, p_at + basis.y * (length * (EMBED - 0.5)))
	p_body.freeze = true
	if p_body.has_meta("last_velocity"):
		p_body.remove_meta("last_velocity")


## Whether p_body is a glow stick.
static func is_stick(p_body: Object) -> bool:
	return p_body is Node and (p_body as Node).get_meta("tag", "") == TAG


## Picks up a stick (E on it): one more in the inventory. False: no room.
func pick_up(p_body: DensityBody3D) -> bool:
	if world.inventory.add_items(TAG, 1) > 0:
		world._notify("No room for it")
		return false
	world.objects.remove(p_body)
	return true
