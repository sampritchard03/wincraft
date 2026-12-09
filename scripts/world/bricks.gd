extends RefCounted
## Survival's bricks: a trowel (survival_tools.gd "brick") lays them with the
## right button, of the chosen material (inventory.gd build_material), on a
## grid: each brick's corners on multiples of its trowel's unit (voxels,
## crafting.gd: a bigger blade, bigger bricks), so bricks laid against each
## other line up. Which way it lies goes by which way you face, snapped to
## the nearest quarter turn (a stair climbs away from you). Before it's
## laid, an outline shows where it'll go (world.gd _update_brick_outline()).
##
## SHAPES: each trowel's brick, in units: its size (x across your view, y
## up, z away from you) and the boxes it's made of (each [from, to] corner,
## within the size). To add one: a SHAPES entry, a trowel in
## survival_tools.gd TOOLS with "brick" naming it, and its blade's shape
## in crafting.gd TEMPLATES.
##
## A brick's material is taken from the inventory: as much as it really
## added (world.gd _lay_brick(): measured), and it won't be laid without
## that much (its whole volume) to hand.

const SHAPES := {
	"brick": {"size": Vector3(2, 1, 1), "boxes": [[Vector3(0, 0, 0), Vector3(2, 1, 1)]]},
	"block": {"size": Vector3(2, 2, 2), "boxes": [[Vector3(0, 0, 0), Vector3(2, 2, 2)]]},
}
const PRIMITIVE_CUBE := 0  # (SculptTerrain stamp_primitive()'s kinds)


## Which way a brick lies for a look along p_look: x across, y up, z away,
## the nearest quarter turn round the vertical.
static func facing(p_look: Vector3) -> Basis:
	var flat := Vector3(p_look.x, 0.0, p_look.z)
	if flat.length() < 1e-4:
		flat = Vector3.FORWARD
	var away := Vector3.FORWARD
	var best := -INF
	for d in [Vector3.FORWARD, Vector3.BACK, Vector3.LEFT, Vector3.RIGHT]:
		if flat.dot(d) > best:
			best = flat.dot(d)
			away = d
	# (x across: to the left, so the frame isn't mirrored; every shape is
	# the same either side.)
	return Basis(Vector3.UP.cross(away).normalized(), Vector3.UP, away)


## Where a brick of p_shape (SHAPES's) goes, at a hit on the ground p_hit
## (facing p_normal) looked at along p_look, on a grid of p_unit voxels:
## {"basis", "center" (its middle), "boxes": [[Transform3D at a box's
## middle, its size (voxels, its own axes)]...], "bounds": AABB, "volume"}.
static func place(p_shape: String, p_hit: Vector3, p_normal: Vector3, p_look: Vector3, p_unit: float) -> Dictionary:
	var shape: Dictionary = SHAPES.get(p_shape, SHAPES.brick)
	var basis := facing(p_look)
	var size: Vector3 = shape.size * p_unit
	var extent := (basis * size).abs()  # (its size along the world's axes)
	# Out from the face it's laid on (along that face's main axis), then
	# its low corner onto the grid.
	var axis := p_normal.abs().max_axis_index()
	var out := Vector3.ZERO
	out[axis] = signf(p_normal[axis]) if p_normal[axis] != 0.0 else 1.0
	var middle := p_hit + out * (extent[axis] * 0.5 + 0.01)
	var low := ((middle - extent * 0.5) / p_unit).round() * p_unit
	var center := low + extent * 0.5
	var boxes := []
	var volume := 0.0
	for b: Array in shape.boxes:
		var from: Vector3 = b[0] * p_unit
		var to: Vector3 = b[1] * p_unit
		var box_middle: Vector3 = (from + to) * 0.5 - size * 0.5
		boxes.append([Transform3D(basis, center + basis * box_middle), to - from])
		volume += (to - from).x * (to - from).y * (to - from).z
	return {"basis": basis, "center": center, "boxes": boxes, "bounds": AABB(low, extent), "volume": volume}


## Where a chisel (survival_tools.gd "chisel") cuts, at a hit on the ground
## p_hit facing p_normal, on a grid of p_unit voxels (the bricks'): the
## cube a unit across of the grid just in from the face. As place()'s.
static func cut(p_hit: Vector3, p_normal: Vector3, p_unit: float) -> Dictionary:
	var inside := p_hit - p_normal.normalized() * minf(p_unit * 0.5, 1.0)
	var low := (inside / p_unit).floor() * p_unit
	var size := Vector3.ONE * p_unit
	var center := low + size * 0.5
	return {"basis": Basis(), "center": center, "boxes": [[Transform3D(Basis(), center), size]],
			"bounds": AABB(low, size), "volume": p_unit * p_unit * p_unit, "cut": true}


## Cuts it out (one undo step).
static func carve(p_terrain: SculptTerrain, p_placed: Dictionary) -> void:
	p_terrain.begin_stroke()
	for b: Array in p_placed.boxes:
		p_terrain.stamp_primitive(PRIMITIVE_CUBE, b[0], b[1], 0.0, -1, true)
	p_terrain.end_stroke()


## Lays it (one undo step).
static func lay(p_terrain: SculptTerrain, p_placed: Dictionary, p_material: int) -> void:
	p_terrain.begin_stroke()
	for b: Array in p_placed.boxes:
		p_terrain.stamp_primitive(PRIMITIVE_CUBE, b[0], b[1], 0.0, p_material, false)
	p_terrain.end_stroke()


## Its outline's lines (pairs of points), every box's edges.
static func outline(p_placed: Dictionary) -> PackedVector3Array:
	var out := PackedVector3Array()
	for b: Array in p_placed.boxes:
		var t: Transform3D = b[0]
		var h: Vector3 = b[1] * 0.5 + Vector3.ONE * 0.06  # (just outside it: not lost in its faces)
		var corners := []
		for k in 8:
			corners.append(t * Vector3(h.x if k & 1 else -h.x, h.y if k & 2 else -h.y, h.z if k & 4 else -h.z))
		for k in 8:
			for bit in [1, 2, 4]:
				if not (k & bit):
					out.append(corners[k])
					out.append(corners[k | bit])
	return out
