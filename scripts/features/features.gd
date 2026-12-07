extends RefCounted
## The world's features (feature.gd: trees, mushrooms, imported shapes...),
## given to the terrain's generator before the world opens (world.gd). The
## generator grows them as it makes the ground, the same way as the rest of
## the world: nothing to place each frame, nothing saved unless edited.
##
## Which ones a world has, and where, is its "features" extra (the world
## menu's Features tab, world_settings.gd FEATURE_FIELDS): a list of rules,
## each a kind (kinds()) and its settings. A kind is one of BUILT_IN (a
## script extending procedural_feature.gd or handmade_feature.gd: see
## procedural/tree.gd, handmade/mushroom.gd), or "file:<path>": a density
## shape (.res, as Ctrl+P saves one) in res://assets/features/ or imported
## into IMPORTED (import_shape(), the tab's Import button). Earlier rules
## get first pick of a region's ground (later ones keep their spacing from
## them).
##
## Every player must have the same features: an imported shape is only on
## the computer that imported it, so someone joining without it doesn't
## get it (and the world differs there).

const BUILT_IN: Array[GDScript] = [
	preload("res://scripts/features/procedural/tree.gd"),
	preload("res://scripts/features/handmade/mushroom.gd"),
]
const HandmadeFeature := preload("res://scripts/features/handmade_feature.gd")
const WorldSettings := preload("res://scripts/menu/world_settings.gd")
## Shapes in the game's files that are features on their own (any .res here
## not already a built-in's).
const SHAPES_DIR := "res://assets/features"
## Where Import puts shapes.
const IMPORTED := "user://features"


## Every kind there is: [[label, kind]...].
static func kinds() -> Array:
	var list := []
	var used := {}
	for script in BUILT_IN:
		var feature = script.new()
		list.append([feature.id.capitalize(), feature.id])
		if feature is HandmadeFeature:
			for path in feature.shape_paths:
				used[path] = true
	for dir in [SHAPES_DIR, IMPORTED]:
		for file in _shape_files(dir):
			var path: String = dir.path_join(file)
			if not used.has(path):
				list.append([file.get_basename().capitalize() + (" (imported)" if dir == IMPORTED else ""), "file:" + path])
	return list


static func _shape_files(p_dir: String) -> PackedStringArray:
	var out := PackedStringArray()
	for file in ResourceLoader.list_directory(p_dir) if DirAccess.dir_exists_absolute(p_dir) else PackedStringArray():
		if file.get_extension() in ["res", "tres"]:
			out.append(file)
	return out


## The feature for a kind (null: none such, or its shape is missing).
static func make_feature(p_kind: String):
	if p_kind.begins_with("file:"):
		var path := p_kind.trim_prefix("file:")
		if not ResourceLoader.exists(path):
			return null
		var feature := HandmadeFeature.new()
		feature.id = p_kind
		feature.shape_paths = PackedStringArray([path])
		feature.grows_on = PackedStringArray()
		feature.spacing = 4.0
		return feature
	for script in BUILT_IN:
		var feature = script.new()
		if feature.id == p_kind:
			return feature
	return null


## A new rule for a kind: its feature's own settings.
static func new_rule(p_kind: String) -> Dictionary:
	var feature = make_feature(p_kind)
	if feature == null:
		feature = HandmadeFeature.new()
	return {
		"kind": p_kind,
		"per_region": feature.per_region,
		"size": 1.0,
		"placement": feature.placement,
		"float_min": feature.float_min,
		"float_max": feature.float_max,
		"grows_on": Array(feature.grows_on),
		"max_slope": feature.max_slope,
		"min_height": -2048.0,
		"max_height": 2048.0,
		"patchiness": feature.patchiness,
		"patch_size": feature.patch_size,
		"spacing": feature.spacing,
		"sink": feature.sink,
		"follow_slope": feature.follow_slope,
		"random_turn": feature.random_turn,
	}


## Copies a density shape file into IMPORTED (named after it, numbered if
## that's taken) and returns its kind, or "" (with p_error[0] why) if it
## isn't one.
static func import_shape(p_path: String, p_error: Array = []) -> String:
	var shape := ResourceLoader.load(p_path, "", ResourceLoader.CACHE_MODE_IGNORE) as DensityShape
	if shape == null:
		p_error.append("%s isn't a density shape (save one with Ctrl+P on a selection or object)." % p_path.get_file())
		return ""
	DirAccess.make_dir_recursive_absolute(IMPORTED)
	var base := p_path.get_file().get_basename().validate_filename()
	var target := IMPORTED.path_join(base + ".res")
	var n := 2
	while FileAccess.file_exists(target):
		target = IMPORTED.path_join("%s_%d.res" % [base, n])
		n += 1
	var error := ResourceSaver.save(shape, target)
	if error != OK:
		p_error.append("Couldn't save %s (%s)." % [target, error_string(error)])
		return ""
	return "file:" + target


## Builds the shapes of every feature p_extras (a world's extra settings,
## Worlds.read_extras()) lists and gives them to p_terrain (before
## open_world()).
static func register(p_terrain: SculptTerrain, p_extras := {}) -> void:
	var start := Time.get_ticks_msec()
	WorldSettings.upgrade_extras(p_extras)
	var list := []
	var ids := {}
	for rule in p_extras.get("features", []):
		if not rule is Dictionary:
			continue
		var feature = make_feature(str(rule.get("kind", "")))
		if feature == null:
			push_warning("Feature %s: not on this computer, left out" % rule.get("kind", "?"))
			continue
		# The same kind twice: each its own places (the first keeps the
		# kind's, as worlds had before there was a list).
		var id: String = feature.id
		ids[id] = int(ids.get(id, 0)) + 1
		if ids[id] > 1:
			feature.id = "%s#%d" % [id, ids[id]]
		feature.per_region = float(rule.get("per_region", feature.per_region))
		feature.scale_range *= float(rule.get("size", 1.0))
		feature.placement = int(rule.get("placement", feature.placement))
		feature.float_min = float(rule.get("float_min", feature.float_min))
		feature.float_max = float(rule.get("float_max", feature.float_max))
		feature.grows_on = PackedStringArray(rule.get("grows_on", feature.grows_on))
		feature.max_slope = float(rule.get("max_slope", feature.max_slope))
		feature.min_height = float(rule.get("min_height", -2048.0))
		feature.max_height = float(rule.get("max_height", 2048.0))
		if feature.min_height <= -2048.0:
			feature.min_height = -1.0e9  # (the slider's end: no limit)
		if feature.max_height >= 2048.0:
			feature.max_height = 1.0e9
		feature.patchiness = float(rule.get("patchiness", feature.patchiness))
		feature.patch_size = float(rule.get("patch_size", feature.patch_size))
		feature.spacing = float(rule.get("spacing", feature.spacing))
		feature.sink = float(rule.get("sink", feature.sink))
		feature.follow_slope = float(rule.get("follow_slope", feature.follow_slope))
		feature.random_turn = bool(rule.get("random_turn", feature.random_turn))
		var entry: Dictionary = feature.to_dict()
		entry["biome_mask"] = load("res://scripts/world/biomes.gd").mask(rule.get("biomes", []), p_extras)
		if entry.shapes.is_empty():
			push_warning("Feature %s has no shapes: left out" % feature.id)
			continue
		list.append(entry)
	p_terrain.set_features(list)
	if not list.is_empty():
		print("Features ready in %d ms" % (Time.get_ticks_msec() - start))
