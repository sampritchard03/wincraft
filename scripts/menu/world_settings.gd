extends RefCounted
## Every tunable thing about a world's generation, for the world menu
## (main_menu.gd builds its controls from SETTINGS): add an entry here and
## it shows up there, saved with the world.
##
## Each entry:
##   key     its name: a SculptTerrain.get_world_settings() key ("gen"), or
##           one the scripts apply ("extra": world.gd, apply_extras())
##   store   "gen" (world.cfg, the terrain's generator) or "extra" (info.cfg)
##   group   the tab it's on
##   label, tip
##   kind    "float", "int", "bool", "enum" (options: [[label, value]...]),
##           "block" (a block or a color: a MaterialId), "color", "seed"
##   min, max, step (numbers), default
##   only    show only when another setting has this value: [key, value],
##           or one of these: [key, [values]]
##   when    "clouds": only when the world has cloud lands
##   kind_defaults  {kind: value}: the default for those kinds of world
##           (picking the kind in the menu sets it)
##   create_only  can't change once the world is made (its size)
##
## The defaults are the game's world as it always generated: a new world
## with them is the same world (but for its seed).

const ISLANDS := 0
const TERRAIN := 1
const CLOUDS := 2
const CAVES := 3
const KIND_NAMES := {ISLANDS: "Floating islands", TERRAIN: "Ground", CLOUDS: "Cloud lands", CAVES: "Caves"}
## Ground and cloud lands (the kinds with a surface, sky and sea).
const OPEN := [TERRAIN, CLOUDS]

const GROUPS := ["World", "Shape", "Clouds", "Blocks", "Features", "Entities", "Sky"]
## Tabs whose content is a list (rule_list.gd), not SETTINGS' rows: always shown.
const LIST_GROUPS := ["Features", "Entities"]

const SETTINGS := [
	# --- World
	{"key": "seed", "store": "gen", "group": "World", "label": "Seed", "kind": "seed", "default": 1,
		"tip": "Which world of this kind: the same seed and settings make the same ground."},
	{"key": "world_type", "store": "gen", "group": "World", "label": "Kind", "kind": "enum", "default": TERRAIN,
		"options": [["Ground (hills, mountains, seas)", TERRAIN], ["Cloud lands (puffy floating ground)", CLOUDS], ["Caves (rock all through, caverns)", CAVES], ["Floating islands (classic)", ISLANDS]]},
	{"key": "world_size", "store": "gen", "group": "World", "label": "Size (wraps around)", "kind": "enum", "default": 8192, "create_only": true,
		"options": [["1024 (tiny planet)", 1024], ["2048", 2048], ["4096", 4096], ["8192", 8192], ["16384 (huge)", 16384]],
		"tip": "Walk this far in a straight line and you're back where you started."},
	{"key": "world_height", "store": "gen", "group": "World", "label": "Height limit", "kind": "enum", "default": 2048, "create_only": true,
		"options": [["512", 512], ["1024", 1024], ["2048", 2048], ["4096", 4096]]},
	{"key": "gravity", "store": "extra", "group": "World", "label": "Gravity", "kind": "float", "min": 20.0, "max": 300.0, "step": 5.0, "default": 120.0,
		"tip": "How fast you and everything else falls (voxels per second squared)."},

	# --- Shape: every world
	{"key": "world_scale", "store": "gen", "group": "Shape", "label": "World scale", "kind": "float", "min": 0.25, "max": 8.0, "step": 0.05, "default": 1.0,
		"tip": "Everything below that's a length (hills, caves, clouds, islands, sea level, features) times this: 2 is the same world twice as big. Raise the height limit with it, or tall worlds are squashed to fit."},
	# --- Shape: ground worlds
	{"key": "terrain_height", "store": "gen", "group": "Shape", "label": "Height of hills", "kind": "float", "min": 1.0, "max": 400.0, "step": 1.0, "default": 80.0, "only": ["world_type", TERRAIN]},
	{"key": "terrain_scale", "store": "gen", "group": "Shape", "label": "Width of hills", "kind": "float", "min": 16.0, "max": 2000.0, "step": 1.0, "default": 200.0, "only": ["world_type", TERRAIN],
		"tip": "Smaller is steeper and busier."},
	{"key": "continent_amount", "store": "gen", "group": "Shape", "label": "Continents: height", "kind": "float", "min": 0.0, "max": 3.0, "step": 0.01, "default": 0.6, "only": ["world_type", TERRAIN]},
	{"key": "continent_size", "store": "gen", "group": "Shape", "label": "Continents: width", "kind": "float", "min": 0.5, "max": 16.0, "step": 0.05, "default": 4.0, "only": ["world_type", TERRAIN],
		"tip": "Times the width of hills."},
	{"key": "hills_amount", "store": "gen", "group": "Shape", "label": "Hills: height", "kind": "float", "min": 0.0, "max": 3.0, "step": 0.01, "default": 0.45, "only": ["world_type", TERRAIN]},
	{"key": "hills_size", "store": "gen", "group": "Shape", "label": "Hills: width", "kind": "float", "min": 0.1, "max": 8.0, "step": 0.05, "default": 1.0, "only": ["world_type", TERRAIN]},
	{"key": "mountain_amount", "store": "gen", "group": "Shape", "label": "Mountains: height", "kind": "float", "min": 0.0, "max": 6.0, "step": 0.05, "default": 1.8, "only": ["world_type", TERRAIN]},
	{"key": "mountain_size", "store": "gen", "group": "Shape", "label": "Mountain ranges: width", "kind": "float", "min": 0.25, "max": 12.0, "step": 0.05, "default": 2.0, "only": ["world_type", TERRAIN]},
	{"key": "ridge_size", "store": "gen", "group": "Shape", "label": "Mountain ridges: width", "kind": "float", "min": 0.1, "max": 6.0, "step": 0.05, "default": 0.75, "only": ["world_type", TERRAIN]},
	{"key": "sea_level", "store": "gen", "group": "Shape", "label": "Sea level", "kind": "float", "min": -400.0, "max": 400.0, "step": 1.0, "default": 0.0, "only": ["world_type", OPEN]},
	{"key": "sea_depth", "store": "gen", "group": "Shape", "label": "Sea basins: depth", "kind": "float", "min": 0.0, "max": 3.0, "step": 0.05, "default": 0.5, "only": ["world_type", TERRAIN]},
	{"key": "caves", "store": "gen", "group": "Shape", "label": "Tunnels", "kind": "bool", "default": true, "only": ["world_type", [TERRAIN, CAVES]]},
	{"key": "cave_width", "store": "gen", "group": "Shape", "label": "Tunnels: width", "kind": "float", "min": 0.02, "max": 0.6, "step": 0.005, "default": 0.085, "kind_defaults": {CAVES: 0.22}, "only": ["world_type", [TERRAIN, CAVES]],
		"tip": "How much of the rock the tunnels take (0.3 and up: huge, joined-up caves)."},
	{"key": "cave_size", "store": "gen", "group": "Shape", "label": "Tunnels: size of bends", "kind": "float", "min": 8.0, "max": 400.0, "step": 1.0, "default": 40.0, "kind_defaults": {CAVES: 90.0}, "only": ["world_type", [TERRAIN, CAVES]],
		"tip": "Bigger: longer, wider, lazier tunnels."},
	{"key": "cave_depth", "store": "gen", "group": "Shape", "label": "Tunnels: how deep", "kind": "float", "min": 10.0, "max": 900.0, "step": 5.0, "default": 90.0, "only": ["world_type", TERRAIN],
		"tip": "Voxels below the ground the tunnels reach."},
	{"key": "cave_entrances", "store": "gen", "group": "Shape", "label": "Tunnels: entrances", "kind": "float", "min": 0.0, "max": 1.0, "step": 0.05, "default": 0.3, "only": ["world_type", TERRAIN],
		"tip": "How much of the land tunnels may come out into the open in (0: none, all sealed under the ground)."},
	{"key": "overhang", "store": "gen", "group": "Shape", "label": "Overhangs", "kind": "float", "min": 0.0, "max": 40.0, "step": 0.5, "default": 4.0, "only": ["world_type", TERRAIN],
		"tip": "How far 3D noise pushes the surface in and out: arches, ledges, floating bits."},
	{"key": "overhang_size", "store": "gen", "group": "Shape", "label": "Overhangs: size", "kind": "float", "min": 4.0, "max": 256.0, "step": 1.0, "default": 24.0, "only": ["world_type", TERRAIN]},
	{"key": "terrace_height", "store": "gen", "group": "Shape", "label": "Terraces: step height", "kind": "float", "min": 0.0, "max": 200.0, "step": 1.0, "default": 0.0, "only": ["world_type", TERRAIN],
		"tip": "Ground in steps, like mesas or rice paddies (0: none)."},
	{"key": "terrace_sharpness", "store": "gen", "group": "Shape", "label": "Terraces: flatness", "kind": "float", "min": 0.0, "max": 0.8, "step": 0.01, "default": 0.5, "only": ["world_type", TERRAIN]},
	{"key": "warp_amount", "store": "gen", "group": "Shape", "label": "Swirl", "kind": "float", "min": 0.0, "max": 400.0, "step": 1.0, "default": 0.0, "only": ["world_type", TERRAIN],
		"tip": "Voxels the landscape is dragged sideways by noise: twisted, alien shapes (0: none; at most its size)."},
	{"key": "warp_size", "store": "gen", "group": "Shape", "label": "Swirl: size", "kind": "float", "min": 16.0, "max": 4096.0, "step": 1.0, "default": 400.0, "only": ["world_type", TERRAIN]},
	{"key": "water", "store": "gen", "group": "Shape", "label": "Sea", "kind": "bool", "default": true, "only": ["world_type", OPEN],
		"tip": "Water up to sea level everywhere open to the sky."},
	# --- Shape: caverns (caves worlds)
	{"key": "cavern_size", "store": "gen", "group": "Shape", "label": "Caverns: size", "kind": "float", "min": 16.0, "max": 1000.0, "step": 1.0, "default": 220.0, "only": ["world_type", CAVES]},
	{"key": "cavern_openness", "store": "gen", "group": "Shape", "label": "Caverns: how hollow", "kind": "float", "min": 0.0, "max": 1.0, "step": 0.01, "default": 0.45, "only": ["world_type", CAVES],
		"tip": "How much of the rock is open (0: only the tunnels; 1: mostly air)."},
	{"key": "cavern_stretch", "store": "gen", "group": "Shape", "label": "Caverns: tallness", "kind": "float", "min": 0.2, "max": 4.0, "step": 0.05, "default": 0.6, "only": ["world_type", CAVES],
		"tip": "Under 1: low and wide halls; over 1: tall shafts."},
	# --- Clouds (cloud lands worlds, or over the ground)
	{"key": "cloud_layers", "store": "gen", "group": "Clouds", "label": "Layers", "kind": "int", "min": 0, "max": 4, "step": 1, "default": 0, "kind_defaults": {CLOUDS: 1}, "only": ["world_type", OPEN],
		"tip": "How many layers of cloud lands (ground worlds: 0 for none; cloud lands worlds always have one)."},
	{"key": "cloud_altitude", "store": "gen", "group": "Clouds", "label": "Height", "kind": "float", "min": -400.0, "max": 900.0, "step": 1.0, "default": 150.0, "when": "clouds"},
	{"key": "cloud_layer_gap", "store": "gen", "group": "Clouds", "label": "Gap between layers", "kind": "float", "min": 16.0, "max": 1000.0, "step": 1.0, "default": 160.0, "when": "clouds"},
	{"key": "cloud_size", "store": "gen", "group": "Clouds", "label": "Width", "kind": "float", "min": 32.0, "max": 4096.0, "step": 1.0, "default": 160.0, "when": "clouds"},
	{"key": "cloud_thickness", "store": "gen", "group": "Clouds", "label": "Tallness", "kind": "float", "min": 2.0, "max": 200.0, "step": 1.0, "default": 60.0, "when": "clouds"},
	{"key": "cloud_coverage", "store": "gen", "group": "Clouds", "label": "How much of the sky", "kind": "float", "min": 0.0, "max": 1.0, "step": 0.01, "default": 0.3, "when": "clouds"},
	{"key": "cloud_flatness", "store": "gen", "group": "Clouds", "label": "Flat undersides", "kind": "float", "min": 0.0, "max": 1.0, "step": 0.01, "default": 0.6, "when": "clouds",
		"tip": "1: sliced flat underneath; 0: as round below as on top."},
	{"key": "cloud_puffiness", "store": "gen", "group": "Clouds", "label": "Billows", "kind": "float", "min": 0.0, "max": 40.0, "step": 0.5, "default": 14.0, "when": "clouds"},
	{"key": "cloud_puff_size", "store": "gen", "group": "Clouds", "label": "Billows: size", "kind": "float", "min": 4.0, "max": 200.0, "step": 1.0, "default": 22.0, "when": "clouds"},
	# --- Shape: islands
	{"key": "cell_size", "store": "gen", "group": "Shape", "label": "Island spacing", "kind": "enum", "default": 256, "only": ["world_type", ISLANDS],
		"options": [["64", 64], ["128", 128], ["256", 256], ["512", 512], ["1024", 1024]],
		"tip": "Space is split into cubes this big, each with at most one island."},
	{"key": "island_chance", "store": "gen", "group": "Shape", "label": "Chance of an island", "kind": "float", "min": 0.0, "max": 1.0, "step": 0.01, "default": 0.5, "only": ["world_type", ISLANDS]},
	{"key": "min_radius", "store": "gen", "group": "Shape", "label": "Smallest island", "kind": "float", "min": 5.0, "max": 400.0, "step": 1.0, "default": 20.0, "only": ["world_type", ISLANDS]},
	{"key": "max_radius", "store": "gen", "group": "Shape", "label": "Biggest island", "kind": "float", "min": 5.0, "max": 400.0, "step": 1.0, "default": 100.0, "only": ["world_type", ISLANDS]},
	{"key": "detail", "store": "gen", "group": "Shape", "label": "Rockiness", "kind": "float", "min": 0.0, "max": 40.0, "step": 0.5, "default": 5.0, "only": ["world_type", ISLANDS]},
	{"key": "detail_frequency", "store": "gen", "group": "Shape", "label": "Rockiness: fineness", "kind": "float", "min": 0.005, "max": 0.3, "step": 0.005, "default": 0.05, "only": ["world_type", ISLANDS]},
	{"key": "octaves", "store": "gen", "group": "Shape", "label": "Rockiness: layers", "kind": "int", "min": 0, "max": 6, "step": 1, "default": 3, "only": ["world_type", ISLANDS]},

	# --- Blocks
	{"key": "surface_material", "store": "gen", "group": "Blocks", "label": "Surface", "kind": "block", "default": 0},
	{"key": "soil_material", "store": "gen", "group": "Blocks", "label": "Soil (under the surface)", "kind": "block", "default": 1},
	{"key": "soil_depth", "store": "gen", "group": "Blocks", "label": "Soil depth", "kind": "float", "min": 1.5, "max": 40.0, "step": 0.5, "default": 4.0},
	{"key": "rock_material", "store": "gen", "group": "Blocks", "label": "Rock (deep down, caves)", "kind": "block", "default": 2},
	{"key": "band_height", "store": "gen", "group": "Blocks", "label": "Rock bands: thickness", "kind": "float", "min": 0.0, "max": 64.0, "step": 1.0, "default": 0.0,
		"tip": "Rock in layers of two blocks, like strata (0: no bands)."},
	{"key": "band_material", "store": "gen", "group": "Blocks", "label": "Rock bands: block", "kind": "block", "default": 5},
	{"key": "shore_material", "store": "gen", "group": "Blocks", "label": "Shore and sea floor", "kind": "block", "default": 3, "only": ["world_type", TERRAIN]},
	{"key": "shore_height", "store": "gen", "group": "Blocks", "label": "Shore height (above sea level)", "kind": "float", "min": -40.0, "max": 80.0, "step": 0.5, "default": 2.0, "only": ["world_type", TERRAIN]},
	{"key": "cliff_angle", "store": "gen", "group": "Blocks", "label": "Cliffs: steeper than (degrees)", "kind": "float", "min": 10.0, "max": 90.0, "step": 1.0, "default": 90.0, "only": ["world_type", TERRAIN],
		"tip": "Ground steeper than this is the cliff block (90: none)."},
	{"key": "cliff_material", "store": "gen", "group": "Blocks", "label": "Cliffs: block", "kind": "block", "default": 2, "only": ["world_type", TERRAIN]},

	# --- Sky (terrain.gdshader)
	{"key": "sky_color", "store": "extra", "group": "Sky", "label": "Sky", "kind": "color", "default": Color(0.45, 0.62, 0.88)},
	{"key": "horizon_color", "store": "extra", "group": "Sky", "label": "Horizon and haze", "kind": "color", "default": Color(0.78, 0.84, 0.9)},
	{"key": "sun_color", "store": "extra", "group": "Sky", "label": "Sunlight", "kind": "color", "default": Color(1.0, 0.94, 0.82)},
	{"key": "sun_height", "store": "extra", "group": "Sky", "label": "Sun height (degrees)", "kind": "float", "min": 5.0, "max": 90.0, "step": 1.0, "default": 52.7},
	{"key": "sun_turn", "store": "extra", "group": "Sky", "label": "Sun direction (degrees)", "kind": "float", "min": 0.0, "max": 360.0, "step": 1.0, "default": 37.9},
	{"key": "ambient", "store": "extra", "group": "Sky", "label": "Light in the shade", "kind": "float", "min": 0.0, "max": 1.0, "step": 0.01, "default": 0.45},
	{"key": "water_tint", "store": "extra", "group": "Sky", "label": "Water", "kind": "color", "default": Color(0.24, 0.42, 0.86), "only": ["world_type", OPEN]},
	{"key": "water_clarity", "store": "extra", "group": "Sky", "label": "Water clarity", "kind": "float", "min": 0.5, "max": 40.0, "step": 0.5, "default": 7.0, "only": ["world_type", OPEN]},
]


## The Features tab (features.gd): a list of features, each a kind (a
## built-in one or an imported shape: Features.kinds()) and these. Lengths
## are times the world's scale.
const FEATURE_FIELDS := [
	{"key": "per_region", "label": "How many", "kind": "float", "min": 0.01, "max": 16.0, "step": 0.01,
		"tip": "Tries for one in each 64 x 64 voxels of ground, on average (tries that land where it can't go come to nothing)."},
	{"key": "size", "label": "Size", "kind": "float", "min": 0.1, "max": 8.0, "step": 0.05, "tip": "Times its own size."},
	{"key": "placement", "label": "Where", "kind": "enum",
		"options": [["On the ground (open to the sky)", 0], ["On cave floors (with a roof over it)", 1], ["Hanging from ceilings", 2], ["Floating in the air", 3]]},
	{"key": "float_min", "label": "Floating: lowest over the ground", "kind": "float", "min": 0.0, "max": 600.0, "step": 1.0, "only": ["placement", 3]},
	{"key": "float_max", "label": "Floating: highest over the ground", "kind": "float", "min": 0.0, "max": 600.0, "step": 1.0, "only": ["placement", 3]},
	{"key": "grows_on", "label": "On blocks", "kind": "blocks", "tip": "Only on these blocks (none ticked: any)."},
	{"key": "max_slope", "label": "Steepest ground (degrees)", "kind": "float", "min": 0.0, "max": 90.0, "step": 1.0},
	{"key": "min_height", "label": "Only above height", "kind": "float", "min": -2048.0, "max": 2048.0, "step": 1.0},
	{"key": "max_height", "label": "Only below height", "kind": "float", "min": -2048.0, "max": 2048.0, "step": 1.0},
	{"key": "patchiness", "label": "Patchiness", "kind": "float", "min": 0.0, "max": 1.0, "step": 0.01,
		"tip": "0: spread evenly; 1: only in patches, with none between (more in the patches: the same count overall)."},
	{"key": "patch_size", "label": "Patches: size", "kind": "float", "min": 16.0, "max": 4096.0, "step": 1.0, "only": ["patchiness", "positive"]},
	{"key": "spacing", "label": "Space around it", "kind": "float", "min": 0.0, "max": 200.0, "step": 0.5,
		"tip": "Voxels kept clear of other features."},
	{"key": "sink", "label": "Sunk into the ground", "kind": "float", "min": 0.0, "max": 20.0, "step": 0.25, "tip": "Voxels (times its size)."},
	{"key": "follow_slope", "label": "Leans with the ground", "kind": "float", "min": 0.0, "max": 1.0, "step": 0.05, "tip": "0: straight up; 1: square to the slope."},
	{"key": "random_turn", "label": "Turned any way", "kind": "bool"},
]

## The Entities tab (spawner.gd): creatures that turn up around you, each a
## kind (Spawner.KINDS) and these.
const ENTITY_FIELDS := [
	{"key": "max_nearby", "label": "How many around you", "kind": "int", "min": 0, "max": 40, "step": 1,
		"tip": "No more spawn while this many of them are within reach (twice the spawn distance)."},
	{"key": "rate", "label": "Spawns a minute", "kind": "float", "min": 0.0, "max": 120.0, "step": 0.5, "tip": "Tries a minute, while there are fewer than that."},
	{"key": "group_min", "label": "Group: fewest", "kind": "int", "min": 1, "max": 12, "step": 1},
	{"key": "group_max", "label": "Group: most", "kind": "int", "min": 1, "max": 12, "step": 1},
	{"key": "placement", "label": "Where", "kind": "enum",
		"options": [["On the ground (open to the sky)", 0], ["In caves (with a roof over it)", 1], ["Anywhere on the ground", 2]]},
	{"key": "spawns_on", "label": "On blocks", "kind": "blocks", "tip": "Only on these blocks (none ticked: any)."},
	{"key": "max_slope", "label": "Steepest ground (degrees)", "kind": "float", "min": 0.0, "max": 90.0, "step": 1.0},
	{"key": "min_height", "label": "Only above height", "kind": "float", "min": -2048.0, "max": 2048.0, "step": 1.0},
	{"key": "max_height", "label": "Only below height", "kind": "float", "min": -2048.0, "max": 2048.0, "step": 1.0},
	{"key": "patchiness", "label": "Patchiness", "kind": "float", "min": 0.0, "max": 1.0, "step": 0.01,
		"tip": "0: anywhere; 1: only in patches of the world (the same patches every time)."},
	{"key": "patch_size", "label": "Patches: size", "kind": "float", "min": 16.0, "max": 4096.0, "step": 1.0, "only": ["patchiness", "positive"]},
	{"key": "min_distance", "label": "Spawn distance: nearest", "kind": "float", "min": 8.0, "max": 400.0, "step": 1.0},
	{"key": "max_distance", "label": "Spawn distance: farthest", "kind": "float", "min": 8.0, "max": 600.0, "step": 1.0},
]


## Worlds from before the Features and Entities lists: their "trees" and
## "mushrooms" switches as list entries (the same features, in the same
## places). Changes p_extras.
static func upgrade_extras(p_extras: Dictionary) -> void:
	if not p_extras.has("features"):
		var list := []
		for old in [["trees", "tree_amount", "tree_size", "tree"], ["mushrooms", "mushroom_amount", "mushroom_size", "mushroom"]]:
			if bool(p_extras.get(old[0], false)):
				var rule: Dictionary = load("res://scripts/features/features.gd").new_rule(old[3])
				rule.per_region = float(p_extras.get(old[1], rule.per_region))
				rule.size = float(p_extras.get(old[2], 1.0))
				list.append(rule)
		p_extras["features"] = list
	if not p_extras.has("entities"):
		p_extras["entities"] = []


## Whether a list entry's field applies (its "only").
static func field_applies(p_field: Dictionary, p_rule: Dictionary) -> bool:
	if not p_field.has("only"):
		return true
	var v = p_rule.get(p_field.only[0])
	if p_field.only[1] is String and p_field.only[1] == "positive":
		return float(v) > 0.0
	return v == p_field.only[1]


## Whether an entry applies, given the values (p_value: entry -> its value).
static func applies(p_entry: Dictionary, p_value: Callable) -> bool:
	if p_entry.has("only"):
		var v = p_value.call(by_key(p_entry.only[0]))
		var want = p_entry.only[1]
		if want is Array:
			if not want.has(v):
				return false
		elif v != want:
			return false
	if p_entry.get("when", "") == "clouds":
		var kind := int(p_value.call(by_key("world_type")))
		if not (kind == CLOUDS or (kind == TERRAIN and int(p_value.call(by_key("cloud_layers"))) > 0)):
			return false
	return true


## Sets the settings with their own default for a kind of world to it
## (after the kind changes).
static func apply_kind_defaults(p_settings: Dictionary, p_kind: int) -> void:
	for entry in SETTINGS:
		if entry.has("kind_defaults"):
			p_settings[entry.key] = entry.kind_defaults.get(p_kind, entry.default)


## Keys whose value changes which entries apply.
static func deciding_keys() -> Array:
	var keys := ["world_type", "cloud_layers"]
	for entry in SETTINGS:
		if entry.has("only") and not keys.has(entry.only[0]):
			keys.append(entry.only[0])
	return keys


static func by_key(p_key: String) -> Dictionary:
	for entry in SETTINGS:
		if entry.key == p_key:
			return entry
	return {}


## The terrain's settings for a new world: the generator's defaults
## (SculptTerrain's), then SETTINGS' (a ground world).
static func default_settings() -> Dictionary:
	var terrain := SculptTerrain.new()
	var d: Dictionary = terrain.get_world_settings()
	terrain.free()
	for entry in SETTINGS:
		if entry.store == "gen":
			d[entry.key] = entry.default
	d.seed = randi()
	return d


static func default_extras() -> Dictionary:
	var d := {}
	for entry in SETTINGS:
		if entry.store == "extra":
			d[entry.key] = entry.default
	d["features"] = []
	d["entities"] = []
	return d


## A random world: every setting somewhere in its range (but the world's
## size, and the kind, unless p_keep_kind is false). For trying ideas.
static func surprise(p_settings: Dictionary, p_extras: Dictionary, p_rng: RandomNumberGenerator) -> void:
	var blocks := SculptTerrain.get_material_names().size()
	for entry in SETTINGS:
		if entry.get("create_only", false) or entry.key in ["world_type", "world_scale"]:
			continue
		var target: Dictionary = p_settings if entry.store == "gen" else p_extras
		match entry.kind:
			"float":
				# Mostly near the default, sometimes anywhere.
				var lo: float = entry.min
				var hi: float = entry.max
				var v: float
				if p_rng.randf() < 0.35:
					v = p_rng.randf_range(lo, hi)
				else:
					v = clampf(float(entry.default) * p_rng.randf_range(0.4, 2.2), lo, hi)
				target[entry.key] = snappedf(v, entry.step)
			"int":
				target[entry.key] = p_rng.randi_range(entry.min, entry.max)
			"bool":
				target[entry.key] = p_rng.randf() < 0.6
			"enum":
				var options: Array = entry.options
				target[entry.key] = options[p_rng.randi() % options.size()][1]
			"seed":
				target[entry.key] = p_rng.randi()
			"block":
				if p_rng.randf() < 0.3:
					target[entry.key] = SculptTerrain.color_to_material(Color.from_hsv(p_rng.randf(), p_rng.randf_range(0.2, 0.9), p_rng.randf_range(0.2, 0.95)))
				else:
					target[entry.key] = p_rng.randi() % blocks
			"color":
				target[entry.key] = Color.from_hsv(p_rng.randf(), p_rng.randf_range(0.1, 0.8), p_rng.randf_range(0.3, 1.0))
	if float(p_settings.get("max_radius", 100.0)) < float(p_settings.get("min_radius", 20.0)):
		p_settings.max_radius = p_settings.min_radius
	p_extras.sun_height = maxf(float(p_extras.get("sun_height", 50.0)), 15.0)
