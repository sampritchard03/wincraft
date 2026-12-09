extends RefCounted
## Floating in water (the water: SculptTerrain's pour_water() and the sea).
## What's under the surface is pushed up harder than it falls (so it floats
## up and bobs at the surface) and slowed as it moves through the water.
## Used by the player (world.gd), creatures (creature.gd), the big worm's
## segments (worm.gd) and fish (critters.gd).

## How hard the water pushes up what's in it, as a part of gravity (over 1:
## things float).
const LIFT := 1.6
## How fast the water slows what moves through it (of its speed, a second,
## as fully under).
const DRAG := 2.5


## The water's surface over p_at (where it's water there), or -INF.
static func level(p_world: Node, p_at: Vector3) -> float:
	if p_world == null or p_world.terrain == null or not p_world.terrain.has_method("get_water_level"):
		return -INF
	var l: float = p_world.terrain.get_water_level(p_at)
	return l


## How much of a ball of radius p_radius at p_at is under the water (0..1),
## given the surface over it (level()).
static func under(p_level: float, p_at: Vector3, p_radius: float) -> float:
	if p_level == -INF:
		return 0.0
	return clampf((p_level - p_at.y + p_radius) / maxf(p_radius * 2.0, 0.001), 0.0, 1.0)


## How much of it is under (0..1), the surface looked up at its middle and
## (if that's above the water) its bottom.
static func submerged(p_world: Node, p_at: Vector3, p_radius: float) -> float:
	var l := level(p_world, p_at)
	if l == -INF:
		l = level(p_world, p_at - Vector3.UP * p_radius * 0.9)
	return under(l, p_at, p_radius)
