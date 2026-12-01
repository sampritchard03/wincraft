extends RefCounted
## The saved worlds: each a folder in ROOT holding the terrain's own files
## (world.cfg: its generation, which SculptTerrain reads; r.*.bin: the
## edited ground), the game's (objects.cfg, player.cfg) and this script's
## info.cfg: the world's name, when it was made and last played, and the
## tuning the scripts apply rather than the terrain (sky, features, gravity:
## see world_settings.gd, "extra" settings).
##
## The menu (main_menu.gd) makes, copies, edits and deletes them; the one
## to play is `current`, which world.gd opens.

## (Tests point these elsewhere.)
static var ROOT := "user://worlds"
const INFO := "info.cfg"
## The world from before there was a world list: moved into ROOT once.
static var LEGACY := "user://torus"
## world.cfg's names of the kinds of world (SculptTerrain.WorldType's order).
const TYPE_NAMES := ["islands", "terrain", "clouds", "caves"]
## SculptTerrain's world.cfg format (VoxelWorld::SETTINGS_FORMAT).
const SETTINGS_FORMAT := 4

## The world folder world.gd opens ("": the scene's own save_path).
static var current := ""


## Every world, most recently played first: {dir, name, played, created,
## settings (world.cfg's, as SculptTerrain.get_world_settings()), extras}.
static func list() -> Array[Dictionary]:
	migrate_legacy()
	var out: Array[Dictionary] = []
	for folder in DirAccess.get_directories_at(ROOT):
		var dir := ROOT.path_join(folder)
		if not FileAccess.file_exists(dir.path_join("world.cfg")):
			continue
		var info := read_info(dir)
		out.append({
			"dir": dir,
			"name": info.get("name", folder),
			"played": info.get("played", 0),
			"created": info.get("created", 0),
			"settings": read_settings(dir),
			"extras": info.get("extras", {}),
		})
	out.sort_custom(func(a, b): return a.played > b.played)
	return out


## The world played last, or (none yet) a new one with the default tuning.
static func last_or_new() -> String:
	var worlds := list()
	if not worlds.is_empty():
		return worlds[0].dir
	var settings = load("res://scripts/menu/world_settings.gd")
	return create("New world", settings.default_settings(), settings.default_extras())


## The pre-list world (user://torus) into ROOT as "torus", the first time.
static func migrate_legacy() -> void:
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(ROOT))
	if not FileAccess.file_exists(LEGACY.path_join("world.cfg")):
		return
	var target := _unique_dir("torus")
	if DirAccess.rename_absolute(ProjectSettings.globalize_path(LEGACY), ProjectSettings.globalize_path(target)) == OK:
		var now := int(Time.get_unix_time_from_system())
		write_info(target, {"name": "torus", "created": now, "played": now, "extras": {}})
		print("Moved the world %s to %s" % [LEGACY, target])
	else:
		push_warning("Couldn't move %s into %s" % [LEGACY, ROOT])


## A new world folder with these settings (world.cfg) and extras; its path.
static func create(p_name: String, p_settings: Dictionary, p_extras: Dictionary) -> String:
	migrate_legacy()
	var dir := _unique_dir(p_name)
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(dir))
	write_settings(dir, p_settings)
	var now := int(Time.get_unix_time_from_system())
	write_info(dir, {"name": p_name, "created": now, "played": 0, "extras": p_extras})
	return dir


## A copy of the world (its edits, objects and player too), named p_name.
static func copy(p_dir: String, p_name: String) -> String:
	var dir := _unique_dir(p_name)
	_copy_dir(ProjectSettings.globalize_path(p_dir), ProjectSettings.globalize_path(dir))
	var info := read_info(dir)
	info.name = p_name
	info.created = int(Time.get_unix_time_from_system())
	info.played = 0
	write_info(dir, info)
	return dir


## The world to the system's recycle bin (it can be restored from there).
static func delete(p_dir: String) -> Error:
	return OS.move_to_trash(ProjectSettings.globalize_path(p_dir))


## Every edit to the world's ground undone (the region files, to the recycle
## bin): its ground is generated afresh, with its current tuning. Objects,
## creatures and the player stay.
static func reset_edits(p_dir: String) -> Error:
	var regions: Array[String] = []
	for file in DirAccess.get_files_at(p_dir):
		if file.begins_with("r.") and file.ends_with(".bin"):
			regions.append(file)
	if regions.is_empty():
		return OK
	# One folder to the bin, not hundreds of files.
	var trash := p_dir.path_join("edits removed %s" % Time.get_datetime_string_from_system().replace(":", "-"))
	DirAccess.make_dir_absolute(ProjectSettings.globalize_path(trash))
	for file in regions:
		var error := DirAccess.rename_absolute(ProjectSettings.globalize_path(p_dir.path_join(file)), ProjectSettings.globalize_path(trash.path_join(file)))
		if error != OK:
			return error
	return OS.move_to_trash(ProjectSettings.globalize_path(trash))


## Whether the world's ground has edits (region files).
static func has_edits(p_dir: String) -> bool:
	for file in DirAccess.get_files_at(p_dir):
		if file.begins_with("r.") and file.ends_with(".bin"):
			return true
	return false


## Marks the world as played now.
static func touch(p_dir: String) -> void:
	var info := read_info(p_dir)
	info.played = int(Time.get_unix_time_from_system())
	write_info(p_dir, info)


# --- world.cfg (SculptTerrain's: VoxelWorld::write_settings()) ------------

## world.cfg as SculptTerrain.get_world_settings() keys.
static func read_settings(p_dir: String) -> Dictionary:
	var config := ConfigFile.new()
	if config.load(p_dir.path_join("world.cfg")) != OK:
		return {}
	var d := {}
	d.world_type = maxi(TYPE_NAMES.find(str(config.get_value("world", "type", "islands"))), 0)
	for pair in _KEYS:
		if config.has_section_key(pair[0], pair[1]):
			d[pair[2]] = config.get_value(pair[0], pair[1])
	for key in config.get_section_keys("generation") if config.has_section("generation") else PackedStringArray():
		d[key] = config.get_value("generation", key)
	return d


## Writes settings (get_world_settings() keys) into world.cfg, keeping what's
## there for any not given.
static func write_settings(p_dir: String, p_settings: Dictionary) -> Error:
	var path := p_dir.path_join("world.cfg")
	var config := ConfigFile.new()
	config.load(path)  # (a new world: none yet)
	config.set_value("world", "format", SETTINGS_FORMAT)
	if p_settings.has("world_type"):
		config.set_value("world", "type", TYPE_NAMES[clampi(int(p_settings.world_type), 0, TYPE_NAMES.size() - 1)])
	var known := {"world_type": true}
	for pair in _KEYS:
		known[pair[2]] = true
		if p_settings.has(pair[2]):
			config.set_value(pair[0], pair[1], p_settings[pair[2]])
	for key in p_settings:
		if not known.has(key):
			config.set_value("generation", key, p_settings[key])
	return config.save(path)


## world.cfg's [section] key -> get_world_settings() key, but the type's
## and the tuning's ([generation], the same names).
const _KEYS := [
	["world", "seed", "seed"],
	["world", "size", "world_size"],
	["world", "height", "world_height"],
	["terrain", "height", "terrain_height"],
	["terrain", "scale", "terrain_scale"],
	["terrain", "caves", "caves"],
	["terrain", "sea_level", "sea_level"],
	["terrain", "version", "terrain_version"],
	["islands", "cell_size", "cell_size"],
	["islands", "island_chance", "island_chance"],
	["islands", "min_radius", "min_radius"],
	["islands", "max_radius", "max_radius"],
	["islands", "detail", "detail"],
	["islands", "detail_frequency", "detail_frequency"],
	["islands", "octaves", "octaves"],
]


# --- info.cfg ---------------------------------------------------------------

static func read_info(p_dir: String) -> Dictionary:
	var config := ConfigFile.new()
	var info := {"name": p_dir.get_file(), "created": 0, "played": 0, "extras": {}}
	if config.load(p_dir.path_join(INFO)) == OK:
		for key in ["name", "created", "played", "extras"]:
			info[key] = config.get_value("world", key, info[key])
	return info


static func write_info(p_dir: String, p_info: Dictionary) -> Error:
	var config := ConfigFile.new()
	for key in p_info:
		config.set_value("world", key, p_info[key])
	return config.save(p_dir.path_join(INFO))


## The world's extras (sky, features, gravity...), as saved.
static func read_extras(p_dir: String) -> Dictionary:
	return read_info(p_dir).get("extras", {})


# --- Folders --------------------------------------------------------------

## ROOT/<p_name made safe for a folder>, numbered if that's taken.
static func _unique_dir(p_name: String) -> String:
	var base := p_name.strip_edges().validate_filename().replace(".", "_")
	if base.is_empty():
		base = "world"
	var dir := ROOT.path_join(base)
	var n := 2
	while DirAccess.dir_exists_absolute(ProjectSettings.globalize_path(dir)):
		dir = ROOT.path_join("%s %d" % [base, n])
		n += 1
	return dir


static func _copy_dir(p_from: String, p_to: String) -> void:
	DirAccess.make_dir_recursive_absolute(p_to)
	for file in DirAccess.get_files_at(p_from):
		DirAccess.copy_absolute(p_from.path_join(file), p_to.path_join(file))
	for folder in DirAccess.get_directories_at(p_from):
		_copy_dir(p_from.path_join(folder), p_to.path_join(folder))
