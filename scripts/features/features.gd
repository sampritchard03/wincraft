extends RefCounted
## The world's features (feature.gd: trees, mushrooms...), given to the
## terrain's generator before the world opens (world.gd). The generator
## grows them as it makes the ground, the same way as the rest of the
## world: nothing to place each frame, nothing saved unless edited.
##
## To add a feature: a script extending procedural_feature.gd or
## handmade_feature.gd (see procedural/tree.gd, handmade/mushroom.gd), added
## to FEATURES. Earlier entries get first pick of a region's ground (later
## ones keep their spacing from them).

const FEATURES: Array[GDScript] = [
	preload("res://scripts/features/procedural/tree.gd"),
	preload("res://scripts/features/handmade/mushroom.gd"),
]
## Whether the generator grows them when a world doesn't say (worlds made
## in the world menu do: their "trees" and "mushrooms" settings, see
## scripts/menu/world_settings.gd).
const GENERATE := false
## A feature's id -> the world settings that tune it: on/off, how many
## (times per_region's... set outright), size (times its scale_range).
const TUNING := {
	"tree": ["trees", "tree_amount", "tree_size"],
	"mushroom": ["mushrooms", "mushroom_amount", "mushroom_size"],
}


## Builds the shapes of every feature p_extras (a world's extra settings,
## Worlds.read_extras()) turns on and gives them to p_terrain (before
## open_world()).
static func register(p_terrain: SculptTerrain, p_extras := {}) -> void:
	var start := Time.get_ticks_msec()
	var list := []
	for script in FEATURES:
		var feature = script.new()
		var tuning: Array = TUNING.get(feature.id, [])
		var on := GENERATE
		if not tuning.is_empty() and p_extras.has(tuning[0]):
			on = bool(p_extras[tuning[0]])
		if not on:
			continue
		if not tuning.is_empty():
			feature.per_region = float(p_extras.get(tuning[1], feature.per_region))
			feature.scale_range *= float(p_extras.get(tuning[2], 1.0))
		var entry: Dictionary = feature.to_dict()
		if entry.shapes.is_empty():
			push_warning("Feature %s has no shapes: left out" % feature.id)
			continue
		list.append(entry)
	p_terrain.set_features(list)
	if not list.is_empty():
		print("Features ready in %d ms" % (Time.get_ticks_msec() - start))
