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
##   when    "clouds": only when the world has cloud lands; "floor": only
##           when it has a floor (not a ground world's: deep in its rock);
##           "structures": a ground world with monoliths, walls or pits;
##           "rooms": a ground world with rooms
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

const GROUPS := ["World", "Biomes", "Shape", "Clouds", "Blocks", "Features", "Entities", "Sky", "Orbits"]
## Tabs whose content is a list (rule_list.gd, the biomes), not just SETTINGS'
## rows: always shown.
const LIST_GROUPS := ["Biomes", "Features", "Entities"]
## Settings that are the whole world's: a biome can't have its own (the
## rest, a biome changes or follows the world's: biomes.gd).
const WORLD_WIDE := ["seed", "game_mode", "creature_cap", "world_type", "world_size", "world_height", "gravity", "world_scale", "sea_level", "water",
	"ground_level", "biome_mode", "biome_size", "biome_blend", "biome_warp", "biome_climate_size",
	"sun_height", "sun_turn", "day_cycle", "sky_mode", "orbit_motion", "orbit_speed", "orbit_spin", "orbit_pull",
	"night_sky", "night_horizon", "night_ambient"]  # (the sun's shadows are drawn for one direction: sun_shadows.gd)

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
	{"key": "game_mode", "store": "extra", "group": "World", "label": "Game mode", "kind": "enum", "default": 0,
		"options": [["Creative (every tool, sculpt freely)", 0], ["Survival (dig for material, build with it)", 1]],
		"tip": "Survival: the left button digs and drops what it takes, walk up to it to pick it up; the right button builds with the material in hand."},
	{"key": "creature_cap", "store": "extra", "group": "Entities", "label": "Most spawned creatures around you", "kind": "int", "min": 0, "max": 400, "step": 1, "default": 40,
		"tip": "All kinds together (Minecraft's mob cap): no more spawn while this many spawned creatures are around. Ones you've dropped (G) or worked on don't count."},
	{"key": "gravity", "store": "extra", "group": "World", "label": "Gravity", "kind": "float", "min": 20.0, "max": 300.0, "step": 5.0, "default": 120.0,
		"tip": "How fast you and everything else falls (voxels per second squared)."},

	# --- Biomes (the tab's list: main_menu.gd)
	{"key": "biome_mode", "store": "gen", "group": "Biomes", "label": "Laid out", "kind": "enum", "default": 0,
		"options": [["Random regions", 0], ["By climate (heat and wetness)", 1]],
		"tip": "Random regions: patches of each, as common as you make them. By climate: hot, cold, wet and dry parts of the world, each biome where its climate is."},
	{"key": "biome_size", "store": "gen", "group": "Biomes", "label": "Size of regions", "kind": "float", "min": 64.0, "max": 4096.0, "step": 8.0, "default": 600.0, "only": ["biome_mode", 0],
		"tip": "About how far across one region is (times the world's scale)."},
	{"key": "biome_warp", "store": "gen", "group": "Biomes", "label": "Wobbly edges", "kind": "float", "min": 0.0, "max": 0.5, "step": 0.01, "default": 0.2, "only": ["biome_mode", 0],
		"tip": "0: straight borders between regions; more: winding ones."},
	{"key": "biome_climate_size", "store": "gen", "group": "Biomes", "label": "Size of climates", "kind": "float", "min": 128.0, "max": 8192.0, "step": 16.0, "default": 1600.0, "only": ["biome_mode", 1],
		"tip": "How far it is from hot to cold, wet to dry (times the world's scale)."},
	{"key": "biome_blend", "store": "gen", "group": "Biomes", "label": "Border width", "kind": "float", "min": 4.0, "max": 400.0, "step": 1.0, "default": 48.0,
		"tip": "How far one biome's ground takes to turn into the next one's (times the world's scale). Blocks change raggedly across it."},
	{"key": "biome_weight", "store": "gen", "group": "Biomes", "label": "How common", "kind": "float", "min": 0.0, "max": 10.0, "step": 0.05, "default": 1.0, "only": ["biome_mode", 0],
		"tip": "This biome's share of the regions, against the others' (the one being edited: see Editing above)."},
	{"key": "biome_heat", "store": "gen", "group": "Biomes", "label": "Its climate: heat", "kind": "float", "min": 0.0, "max": 1.0, "step": 0.01, "default": 0.5, "only": ["biome_mode", 1],
		"tip": "0 cold .. 1 hot: each place is the biome whose climate is nearest its own."},
	{"key": "biome_wet", "store": "gen", "group": "Biomes", "label": "Its climate: wetness", "kind": "float", "min": 0.0, "max": 1.0, "step": 0.01, "default": 0.5, "only": ["biome_mode", 1],
		"tip": "0 dry .. 1 wet."},

	# --- Shape: every world
	{"key": "world_scale", "store": "gen", "group": "Shape", "label": "World scale", "kind": "float", "min": 0.25, "max": 8.0, "step": 0.05, "default": 1.0,
		"tip": "Everything below that's a length (hills, caves, clouds, islands, the water level, features) times this: 2 is the same world twice as big. Raise the height limit with it, or tall worlds are squashed to fit."},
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
	{"key": "sea_level", "store": "gen", "group": "Shape", "label": "Water level", "kind": "float", "min": -400.0, "max": 400.0, "step": 1.0, "default": 0.0, "only": ["world_type", OPEN]},
	{"key": "sea_depth", "store": "gen", "group": "Shape", "label": "Ocean basins: depth", "kind": "float", "min": 0.0, "max": 3.0, "step": 0.05, "default": 0.5, "only": ["world_type", TERRAIN]},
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
	{"key": "ground_level", "store": "gen", "group": "Shape", "label": "Ground level", "kind": "float", "min": -0.8, "max": 0.8, "step": 0.01, "default": 0.0, "only": ["world_type", TERRAIN],
		"tip": "Where the ground sits in the height limit: below 0, lower (more sky over it); above 0, higher (more underground under it). The water level and the clouds move with it."},
	{"key": "water", "store": "gen", "group": "Shape", "label": "Lakes and oceans", "kind": "bool", "default": true, "only": ["world_type", TERRAIN],
		"tip": "Bodies of water: the low ground open to the sky is filled to the water level (never under the ground or in caves)."},
	# --- Shape: structures (ground worlds): sharp boxes, square to the world
	{"key": "monolith_amount", "store": "gen", "group": "Shape", "label": "Monoliths", "kind": "float", "min": 0.0, "max": 1.0, "step": 0.01, "default": 0.0, "only": ["world_type", TERRAIN],
		"tip": "Sheer blocks standing up out of the ground: how many of the places one could stand have one (0: none)."},
	{"key": "monolith_spacing", "store": "gen", "group": "Shape", "label": "Monoliths: spacing", "kind": "float", "min": 32.0, "max": 2000.0, "step": 1.0, "default": 160.0, "only": ["monolith_amount", "positive"],
		"tip": "At most one in each square this wide."},
	{"key": "monolith_width", "store": "gen", "group": "Shape", "label": "Monoliths: width", "kind": "float", "min": 2.0, "max": 400.0, "step": 1.0, "default": 24.0, "only": ["monolith_amount", "positive"]},
	{"key": "monolith_height", "store": "gen", "group": "Shape", "label": "Monoliths: height", "kind": "float", "min": 1.0, "max": 1000.0, "step": 1.0, "default": 120.0, "only": ["monolith_amount", "positive"],
		"tip": "A typical height above the ground (each is 0.6 to 1.4 times it)."},
	{"key": "maze_amount", "store": "gen", "group": "Shape", "label": "Maze walls", "kind": "float", "min": 0.0, "max": 1.0, "step": 0.01, "default": 0.0, "only": ["world_type", TERRAIN],
		"tip": "Walls along the sides of a grid of squares: how many of the sides have one (about 0.5: a maze; 0: none)."},
	{"key": "maze_spacing", "store": "gen", "group": "Shape", "label": "Maze: square size", "kind": "float", "min": 16.0, "max": 2000.0, "step": 1.0, "default": 96.0, "only": ["maze_amount", "positive"]},
	{"key": "maze_thickness", "store": "gen", "group": "Shape", "label": "Maze: wall thickness", "kind": "float", "min": 1.0, "max": 100.0, "step": 0.5, "default": 6.0, "only": ["maze_amount", "positive"]},
	{"key": "maze_height", "store": "gen", "group": "Shape", "label": "Maze: wall height", "kind": "float", "min": 1.0, "max": 1000.0, "step": 1.0, "default": 60.0, "only": ["maze_amount", "positive"]},
	{"key": "maze_patchiness", "store": "gen", "group": "Shape", "label": "Maze: patchiness", "kind": "float", "min": 0.0, "max": 1.0, "step": 0.01, "default": 0.0, "only": ["maze_amount", "positive"],
		"tip": "0: walls all over; higher: only in patches of the world, with open, empty fields between."},
	{"key": "structure_follow", "store": "gen", "group": "Shape", "label": "Monoliths and walls: tops follow the land", "kind": "float", "min": 0.0, "max": 1.0, "step": 0.05, "default": 0.0, "when": "structures",
		"tip": "0: flat tops. 1: each one is the land under it raised, hills and all (plateaus where they're wide)."},
	{"key": "structure_variety", "store": "gen", "group": "Shape", "label": "Monoliths and walls: variety", "kind": "float", "min": 0.0, "max": 1.0, "step": 0.05, "default": 0.0, "when": "structures",
		"tip": "How much their widths and heights differ from one to the next (1: from about half to twice)."},
	{"key": "pit_amount", "store": "gen", "group": "Shape", "label": "Pitfalls", "kind": "float", "min": 0.0, "max": 1.0, "step": 0.01, "default": 0.0, "only": ["world_type", TERRAIN],
		"tip": "Long, narrow, sheer-sided holes cut deep into the ground: how many of the places one could be have one (0: none)."},
	{"key": "pit_spacing", "store": "gen", "group": "Shape", "label": "Pitfalls: spacing", "kind": "float", "min": 32.0, "max": 2000.0, "step": 1.0, "default": 240.0, "only": ["pit_amount", "positive"],
		"tip": "At most one in each square this wide."},
	{"key": "pit_width", "store": "gen", "group": "Shape", "label": "Pitfalls: width", "kind": "float", "min": 2.0, "max": 400.0, "step": 1.0, "default": 14.0, "only": ["pit_amount", "positive"]},
	{"key": "pit_length", "store": "gen", "group": "Shape", "label": "Pitfalls: length", "kind": "float", "min": 2.0, "max": 2000.0, "step": 1.0, "default": 140.0, "only": ["pit_amount", "positive"]},
	{"key": "pit_depth", "store": "gen", "group": "Shape", "label": "Pitfalls: depth", "kind": "float", "min": 1.0, "max": 2000.0, "step": 1.0, "default": 300.0, "only": ["pit_amount", "positive"]},
	{"key": "room_amount", "store": "gen", "group": "Shape", "label": "Rooms", "kind": "float", "min": 0.0, "max": 1.0, "step": 0.01, "default": 0.0, "only": ["world_type", TERRAIN],
		"tip": "Box-shaped halls under the ground, joined by straight hallways: how many of the places one could be have one (0: none). Pitfalls and tunnels break into them (unless they have walls)."},
	{"key": "room_spacing", "store": "gen", "group": "Shape", "label": "Rooms: spacing", "kind": "float", "min": 32.0, "max": 2000.0, "step": 1.0, "default": 120.0, "only": ["room_amount", "positive"],
		"tip": "At most one in each square this wide, on each level (longer hallways when the rooms are small for it)."},
	{"key": "room_size", "store": "gen", "group": "Shape", "label": "Rooms: width", "kind": "float", "min": 8.0, "max": 1000.0, "step": 1.0, "default": 70.0, "only": ["room_amount", "positive"]},
	{"key": "room_height", "store": "gen", "group": "Shape", "label": "Rooms: height", "kind": "float", "min": 4.0, "max": 500.0, "step": 1.0, "default": 36.0, "only": ["room_amount", "positive"]},
	{"key": "room_levels", "store": "gen", "group": "Shape", "label": "Rooms: levels", "kind": "int", "min": 1, "max": 4, "step": 1, "default": 1, "only": ["room_amount", "positive"],
		"tip": "Floors of rooms, one under another."},
	{"key": "room_level_gap", "store": "gen", "group": "Shape", "label": "Rooms: gap between levels", "kind": "float", "min": 8.0, "max": 1000.0, "step": 1.0, "default": 80.0, "only": ["room_amount", "positive"],
		"tip": "From one level's floor to the next one down's (at least their height and a bit)."},
	{"key": "room_depth", "store": "gen", "group": "Shape", "label": "Rooms: how deep", "kind": "float", "min": 0.0, "max": 2000.0, "step": 1.0, "default": 60.0, "only": ["room_amount", "positive"],
		"tip": "The top level's ceiling, below the ground's middle height (where the ground's lower than that over one, there's no room)."},
	{"key": "room_wall", "store": "gen", "group": "Shape", "label": "Rooms: walls", "kind": "float", "min": 0.0, "max": 30.0, "step": 1.0, "default": 0.0, "only": ["room_amount", "positive"],
		"tip": "Solid kept this thick around the rooms and hallways, so tunnels stop at them rather than break in (0: none). Pitfalls still break in."},
	{"key": "hall_amount", "store": "gen", "group": "Shape", "label": "Hallways", "kind": "float", "min": 0.0, "max": 1.0, "step": 0.01, "default": 0.7, "only": ["room_amount", "positive"],
		"tip": "How many pairs of rooms next to each other are joined."},
	{"key": "hall_width", "store": "gen", "group": "Shape", "label": "Hallways: width", "kind": "float", "min": 2.0, "max": 500.0, "step": 1.0, "default": 14.0, "only": ["room_amount", "positive"]},
	{"key": "hall_height", "store": "gen", "group": "Shape", "label": "Hallways: height", "kind": "float", "min": 2.0, "max": 500.0, "step": 1.0, "default": 24.0, "only": ["room_amount", "positive"]},
	# --- Shape: caverns (caves worlds)
	{"key": "cavern_size", "store": "gen", "group": "Shape", "label": "Caverns: size", "kind": "float", "min": 16.0, "max": 1000.0, "step": 1.0, "default": 220.0, "only": ["world_type", CAVES]},
	{"key": "cavern_openness", "store": "gen", "group": "Shape", "label": "Caverns: how hollow", "kind": "float", "min": 0.0, "max": 1.0, "step": 0.01, "default": 0.45, "only": ["world_type", CAVES],
		"tip": "How much of the rock is open (0: only the tunnels; 1: mostly air)."},
	{"key": "cavern_stretch", "store": "gen", "group": "Shape", "label": "Caverns: tallness", "kind": "float", "min": 0.2, "max": 4.0, "step": 0.05, "default": 0.6, "only": ["world_type", CAVES],
		"tip": "Under 1: low and wide halls; over 1: tall shafts."},
	{"key": "depth_fill", "store": "gen", "group": "Shape", "label": "Deeper: fuller", "kind": "float", "min": 0.0, "max": 1.0, "step": 0.01, "default": 0.0, "only": ["world_type", CAVES],
		"tip": "How much less hollow the caverns are at the bottom of the world than at the top (0: the same all the way down)."},
	{"key": "depth_stretch", "store": "gen", "group": "Shape", "label": "Deeper: taller blobs", "kind": "float", "min": 0.0, "max": 4.0, "step": 0.05, "default": 0.0, "only": ["world_type", CAVES],
		"tip": "How many times taller again the rock's shapes are at the bottom: rising, lava-lamp blobs."},
	{"key": "depth_melt", "store": "gen", "group": "Shape", "label": "Deeper: smoother", "kind": "float", "min": 0.0, "max": 1.0, "step": 0.01, "default": 0.0, "only": ["world_type", CAVES],
		"tip": "How much of the finer bumpiness melts away toward the bottom (1: none left there)."},
	# --- Shape: the floor (all but ground worlds)
	{"key": "floor_on", "store": "gen", "group": "Shape", "label": "Floor", "kind": "bool", "default": false, "only": ["world_type", [ISLANDS, CLOUDS, CAVES]],
		"tip": "A lumpy floor across the bottom of the world, of its own block (Blocks)."},
	{"key": "floor_height", "store": "gen", "group": "Shape", "label": "Floor: height", "kind": "float", "min": 0.0, "max": 1000.0, "step": 1.0, "default": 40.0, "when": "floor",
		"tip": "Voxels above the bottom of the world."},
	{"key": "floor_bumps", "store": "gen", "group": "Shape", "label": "Floor: bumps", "kind": "float", "min": 0.0, "max": 400.0, "step": 1.0, "default": 30.0, "when": "floor",
		"tip": "How far its blobs rise and dip (big: they bulge and hang over)."},
	{"key": "floor_bump_size", "store": "gen", "group": "Shape", "label": "Floor: bump size", "kind": "float", "min": 8.0, "max": 2000.0, "step": 1.0, "default": 120.0, "when": "floor"},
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
	{"key": "support_amount", "store": "gen", "group": "Clouds", "label": "Supports", "kind": "float", "min": 0.0, "max": 1.0, "step": 0.01, "default": 0.0, "when": "clouds",
		"tip": "Pillars holding the clouds up, from their undersides down into the ground: how many of the places one could stand have one (0: none)."},
	{"key": "support_width", "store": "gen", "group": "Clouds", "label": "Supports: thickness", "kind": "float", "min": 1.0, "max": 120.0, "step": 0.5, "default": 12.0, "when": "clouds", "only": ["support_amount", "positive"],
		"tip": "Their radius (voxels)."},
	{"key": "support_spacing", "store": "gen", "group": "Clouds", "label": "Supports: spacing", "kind": "float", "min": 32.0, "max": 2000.0, "step": 1.0, "default": 240.0, "when": "clouds", "only": ["support_amount", "positive"],
		"tip": "At most one in each square this wide."},
	{"key": "support_flare", "store": "gen", "group": "Clouds", "label": "Supports: flare", "kind": "float", "min": 0.0, "max": 3.0, "step": 0.05, "default": 1.0, "when": "clouds", "only": ["support_amount", "positive"],
		"tip": "How much wider they get where they meet the cloud and the ground (0: straight columns)."},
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
	{"key": "shore_material", "store": "gen", "group": "Blocks", "label": "Shore and water floor", "kind": "block", "default": 3, "only": ["world_type", TERRAIN]},
	{"key": "shore_height", "store": "gen", "group": "Blocks", "label": "Shore height (above the water level)", "kind": "float", "min": -40.0, "max": 80.0, "step": 0.5, "default": 2.0, "only": ["world_type", TERRAIN]},
	{"key": "cliff_angle", "store": "gen", "group": "Blocks", "label": "Cliffs: steeper than (degrees)", "kind": "float", "min": 10.0, "max": 90.0, "step": 1.0, "default": 90.0, "only": ["world_type", TERRAIN],
		"tip": "Ground steeper than this is the cliff block (90: none)."},
	{"key": "cliff_material", "store": "gen", "group": "Blocks", "label": "Cliffs: block", "kind": "block", "default": 2, "only": ["world_type", TERRAIN]},
	{"key": "cloud_block_on", "store": "gen", "group": "Blocks", "label": "Clouds: their own block", "kind": "bool", "default": false, "when": "clouds",
		"tip": "The clouds (and their supports) all of one block of their own (off: the blocks above, as the ground)."},
	{"key": "cloud_material", "store": "gen", "group": "Blocks", "label": "Clouds: block", "kind": "block", "default": 6, "when": "clouds", "only": ["cloud_block_on", true]},
	{"key": "ores_on", "store": "gen", "group": "Blocks", "label": "Ores in the stone", "kind": "bool", "default": true,
		"tip": "Lumps of coal, raw iron and raw gold here and there in the stone."},
	{"key": "coal_amount", "store": "gen", "group": "Blocks", "label": "Coal: how much", "kind": "float", "min": 0.0, "max": 1.0, "step": 0.01, "default": 0.65, "only": ["ores_on", true],
		"tip": "How many of the stone's cells have a vein of it (0: none at all, 1: every one)."},
	{"key": "coal_size", "store": "gen", "group": "Blocks", "label": "Coal: lump size", "kind": "float", "min": 0.5, "max": 8.0, "step": 0.1, "default": 1.5, "only": ["ores_on", true],
		"tip": "How big each of a vein's three lumps is (radius, voxels)."},
	{"key": "coal_spacing", "store": "gen", "group": "Blocks", "label": "Coal: spacing", "kind": "float", "min": 4.0, "max": 256.0, "step": 1.0, "default": 11.0, "only": ["ores_on", true],
		"tip": "How far apart its veins are (voxels; at least six lumps' radii)."},
	{"key": "iron_amount", "store": "gen", "group": "Blocks", "label": "Raw iron: how much", "kind": "float", "min": 0.0, "max": 1.0, "step": 0.01, "default": 0.5, "only": ["ores_on", true],
		"tip": "How many of the stone's cells have a vein of it (0: none at all, 1: every one)."},
	{"key": "iron_size", "store": "gen", "group": "Blocks", "label": "Raw iron: lump size", "kind": "float", "min": 0.5, "max": 8.0, "step": 0.1, "default": 1.3, "only": ["ores_on", true],
		"tip": "How big each of a vein's three lumps is (radius, voxels)."},
	{"key": "iron_spacing", "store": "gen", "group": "Blocks", "label": "Raw iron: spacing", "kind": "float", "min": 4.0, "max": 256.0, "step": 1.0, "default": 14.0, "only": ["ores_on", true],
		"tip": "How far apart its veins are (voxels; at least six lumps' radii)."},
	{"key": "gold_amount", "store": "gen", "group": "Blocks", "label": "Raw gold: how much", "kind": "float", "min": 0.0, "max": 1.0, "step": 0.01, "default": 0.35, "only": ["ores_on", true],
		"tip": "How many of the stone's cells have a vein of it (0: none at all, 1: every one)."},
	{"key": "gold_size", "store": "gen", "group": "Blocks", "label": "Raw gold: lump size", "kind": "float", "min": 0.5, "max": 8.0, "step": 0.1, "default": 1.1, "only": ["ores_on", true],
		"tip": "How big each of a vein's three lumps is (radius, voxels)."},
	{"key": "gold_spacing", "store": "gen", "group": "Blocks", "label": "Raw gold: spacing", "kind": "float", "min": 4.0, "max": 256.0, "step": 1.0, "default": 19.0, "only": ["ores_on", true],
		"tip": "How far apart its veins are (voxels; at least six lumps' radii)."},
	{"key": "depth_blocks_on", "store": "gen", "group": "Blocks", "label": "Deeper blocks", "kind": "bool", "default": false,
		"tip": "The middle and bottom thirds of the world's height (down to its floor) all of their own blocks, raggedly between."},
	{"key": "depth_middle_material", "store": "gen", "group": "Blocks", "label": "Deeper: middle third", "kind": "block", "default": 13, "only": ["depth_blocks_on", true]},
	{"key": "depth_deep_material", "store": "gen", "group": "Blocks", "label": "Deeper: bottom third", "kind": "block", "default": 14, "only": ["depth_blocks_on", true]},
	{"key": "floor_material", "store": "gen", "group": "Blocks", "label": "Floor: block", "kind": "block", "default": 8, "when": "floor"},
	{"key": "structure_block_on", "store": "gen", "group": "Blocks", "label": "Monoliths and walls: their own block", "kind": "bool", "default": false, "when": "structures",
		"tip": "Off: the rock block (and its bands)."},
	{"key": "structure_material", "store": "gen", "group": "Blocks", "label": "Monoliths and walls: block", "kind": "block", "default": 2, "when": "structures", "only": ["structure_block_on", true]},
	{"key": "room_block_on", "store": "gen", "group": "Blocks", "label": "Rooms: their own blocks", "kind": "bool", "default": false, "when": "rooms",
		"tip": "Floors, walls and ceilings of rooms and hallways of blocks of their own (off: the rock round them)."},
	{"key": "room_floor_material", "store": "gen", "group": "Blocks", "label": "Rooms: floor", "kind": "block", "default": 5, "when": "rooms", "only": ["room_block_on", true]},
	{"key": "room_wall_material", "store": "gen", "group": "Blocks", "label": "Rooms: walls", "kind": "block", "default": 2, "when": "rooms", "only": ["room_block_on", true]},
	{"key": "room_ceiling_material", "store": "gen", "group": "Blocks", "label": "Rooms: ceiling", "kind": "block", "default": 2, "when": "rooms", "only": ["room_block_on", true]},

	# --- Sky (terrain.gdshader)
	{"key": "sky_color", "store": "extra", "group": "Sky", "label": "Sky", "kind": "color", "default": Color(0.45, 0.62, 0.88)},
	{"key": "horizon_color", "store": "extra", "group": "Sky", "label": "Horizon and haze", "kind": "color", "default": Color(0.78, 0.84, 0.9)},
	{"key": "sun_color", "store": "extra", "group": "Sky", "label": "Sunlight", "kind": "color", "default": Color(1.0, 0.94, 0.82)},
	{"key": "sun_height", "store": "extra", "group": "Sky", "label": "Sun height (degrees)", "kind": "float", "min": 5.0, "max": 90.0, "step": 1.0, "default": 52.7,
		"tip": "How high the sun stands. With day and night: the highest the sun and moon climb, at midday and midnight."},
	{"key": "sun_turn", "store": "extra", "group": "Sky", "label": "Sun direction (degrees)", "kind": "float", "min": 0.0, "max": 360.0, "step": 1.0, "default": 37.9,
		"tip": "Which way the sun is. With day and night: where the sun and moon are at their highest (they rise to one side of it and set to the other)."},
	{"key": "day_cycle", "store": "extra", "group": "Sky", "label": "Day and night", "kind": "bool", "default": true,
		"tip": "The sky goes round through the phases below (day, night, and any you add), the sun or moon crossing it and the shadows following. Off: the sun stands still where it's set above, in the colors above. With it on, the colors above only tint the biomes (each biome's against the world's own)."},
	{"key": "sky_mode", "store": "extra", "group": "Sky", "label": "Day and night: driven by", "kind": "enum", "default": 0, "only": ["day_cycle", true],
		"options": [["Phases (the list below)", 0], ["Orbits (suns, planets and moons: the Orbits tab)", 1]],
		"tip": "Phases: a list of phases one after another. Orbits: a little solar system on a map; the sky is what's seen from the world you live on as it turns and goes round."},
	# --- Orbits (day_cycle.gd, orbits.gd: the tab's map is orbit_editor.gd)
	{"key": "orbit_motion", "store": "extra", "group": "Orbits", "label": "Motion", "kind": "enum", "default": 0, "only": ["sky_mode", 1],
		"options": [["Fixed orbits (circles, the same forever)", 0], ["Gravity (everything pulls on everything: may turn wild)", 1]],
		"tip": "Fixed: each body goes round what it orbits in a circle, forever. Gravity: they start on those circles, then every body pulls on every other by its mass; orbits wobble, swap, fling bodies away, and bodies that touch merge."},
	{"key": "orbit_speed", "store": "extra", "group": "Orbits", "label": "Speed of time", "kind": "float", "min": 0.05, "max": 50.0, "step": 0.05, "default": 1.0,
		"only": ["sky_mode", 1], "tip": "How fast the whole system (and your world's turning) goes: 2 is days and years half as long."},
	{"key": "orbit_spin", "store": "extra", "group": "Orbits", "label": "Your world turns once every (seconds)", "kind": "float", "min": 10.0, "max": 7200.0, "step": 1.0, "default": 600.0,
		"only": ["sky_mode", 1], "tip": "Its own turn (a day is a little longer, as it also goes round its sun)."},
	{"key": "orbit_pull", "store": "extra", "group": "Orbits", "label": "Others' pull on you", "kind": "float", "min": 0.0, "max": 200.0, "step": 0.5, "default": 10.0,
		"only": ["sky_mode", 1], "tip": "How much the other bodies' gravity tugs at you: lighter while a big one is overhead, heavier while it's under your feet (0: not at all; 1: as real; more: exaggerated). Your world's own mass and size always set how heavy you are (if it swallows another, you get heavier)."},
	{"key": "night_sky", "store": "extra", "group": "Orbits", "label": "Night sky", "kind": "color", "default": Color(0.02, 0.03, 0.08), "only": ["sky_mode", 1],
		"tip": "With no sun up (each sun has its own day sky: pick it on the map)."},
	{"key": "night_horizon", "store": "extra", "group": "Orbits", "label": "Night horizon and haze", "kind": "color", "default": Color(0.07, 0.09, 0.17), "only": ["sky_mode", 1]},
	{"key": "night_ambient", "store": "extra", "group": "Orbits", "label": "Night sky light", "kind": "float", "min": 0.0, "max": 1.0, "step": 0.01, "default": 0.15, "only": ["sky_mode", 1]},
	{"key": "ambient", "store": "extra", "group": "Sky", "label": "Sky light", "kind": "float", "min": 0.0, "max": 1.0, "step": 0.01, "default": 0.45,
		"tip": "How much light comes from the sky itself (its colours): what lights the shade, and the night."},
	{"key": "shade_light", "store": "extra", "group": "Sky", "label": "Light in the shade", "kind": "float", "min": 0.0, "max": 1.0, "step": 0.01, "default": 0.0,
		"tip": "How much sunlight still reaches into shadows (1: no shadows at all)."},
	{"key": "water_tint", "store": "extra", "group": "Sky", "label": "Water", "kind": "color", "default": Color(0.24, 0.42, 0.86), "only": ["world_type", OPEN]},
	{"key": "water_clarity", "store": "extra", "group": "Sky", "label": "Water clarity", "kind": "float", "min": 0.5, "max": 40.0, "step": 0.5, "default": 7.0, "only": ["world_type", OPEN]},
]


## Starting points for a world (the editor's Template): each the defaults
## with these changed. "gen": the generator's settings (world_height only
## for a new world), "extra": the rest.
const TEMPLATES := {
	"Sculptica": {"gen": {}, "extra": {}},
	# The sun: floating crystal in a blinding sky, fuller, taller and more
	# melted the deeper, hotter in the middle and bottom thirds, down to a
	# floor of star.
	"Light": {
		"gen": {"world_type": CAVES, "world_height": 4096, "world_scale": 2.0, "caves": false,
			"cavern_size": 240.0, "cavern_openness": 0.82, "cavern_stretch": 0.8,
			"depth_fill": 0.5, "depth_stretch": 2.0, "depth_melt": 0.9,
			"floor_on": true, "floor_height": 50.0, "floor_bumps": 70.0, "floor_bump_size": 220.0, "floor_material": 8,
			"surface_material": 12, "soil_material": 12, "rock_material": 12, "band_height": 0.0,
			"depth_blocks_on": true, "depth_middle_material": 13, "depth_deep_material": 14},
		"extra": {"sky_color": Color(0, 0, 0), "horizon_color": Color(0.99, 1.0, 0.72), "sun_color": Color(1.0, 0.98, 0.73),
			"sun_height": 90.0, "sun_turn": 0.0, "ambient": 1.0, "shade_light": 0.6, "day_cycle": false},
	},
	# The moon: black sky, no sun, flat cold ground in low stepped hills,
	# lone monoliths in empty fields, districts of maze walls, sheer pits
	# breaking the land apart, and under it levels of empty rooms and
	# hallways (the pits break into them) and cramped tunnels.
	"Dark": {
		"gen": {"world_type": TERRAIN, "world_scale": 3.0, "terrain_height": 55.0, "terrain_scale": 400.0,
			"continent_amount": 0.5, "hills_amount": 0.45, "mountain_amount": 0.0,
			"terrace_height": 22.0, "terrace_sharpness": 0.8, "overhang": 0.0, "water": false, "cloud_layers": 0,
			"cave_width": 0.12, "cave_size": 40.0, "cave_depth": 220.0, "cave_entrances": 0.08,
			"monolith_amount": 0.18, "monolith_spacing": 260.0, "monolith_width": 50.0, "monolith_height": 150.0,
			"structure_follow": 1.0, "structure_variety": 0.6,
			"maze_amount": 0.55, "maze_spacing": 80.0, "maze_thickness": 8.0, "maze_height": 70.0, "maze_patchiness": 0.55,
			"pit_amount": 0.35, "pit_spacing": 300.0, "pit_width": 14.0, "pit_length": 220.0, "pit_depth": 400.0,
			"room_amount": 0.7, "room_spacing": 110.0, "room_size": 70.0, "room_height": 30.0, "room_levels": 3, "room_level_gap": 60.0,
			"room_depth": 70.0, "room_wall": 5.0, "hall_amount": 0.75, "hall_width": 12.0, "hall_height": 20.0,
			"room_block_on": true, "room_floor_material": 34825, "room_wall_material": 34882, "room_ceiling_material": 34884,
			"surface_material": 36967, "soil_material": 36965, "rock_material": 34882, "shore_material": 34884,
			"cliff_material": 41224, "band_material": 34825},
		"extra": {"sky_color": Color(0, 0, 0), "horizon_color": Color(0, 0, 0), "sun_color": Color(0, 0, 0),
			"water_tint": Color(0, 0, 0), "ambient": 0.0, "shade_light": 0.0, "day_cycle": false},
	},
}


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
	{"key": "biomes", "label": "In biomes", "kind": "biomes", "tip": "Only in these biomes (none ticked: everywhere). Each one belongs to the biome where it stands."},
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
	{"key": "in_water", "label": "In water", "kind": "bool", "default": false,
		"tip": "Only in water (lakes, oceans, poured water), and never out of it. Off: never under water."},
	{"key": "max_slope", "label": "Steepest ground (degrees)", "kind": "float", "min": 0.0, "max": 90.0, "step": 1.0},
	{"key": "min_height", "label": "Only above height", "kind": "float", "min": -2048.0, "max": 2048.0, "step": 1.0},
	{"key": "max_height", "label": "Only below height", "kind": "float", "min": -2048.0, "max": 2048.0, "step": 1.0},
	{"key": "patchiness", "label": "Patchiness", "kind": "float", "min": 0.0, "max": 1.0, "step": 0.01,
		"tip": "0: anywhere; 1: only in patches of the world (the same patches every time)."},
	{"key": "patch_size", "label": "Patches: size", "kind": "float", "min": 16.0, "max": 4096.0, "step": 1.0, "only": ["patchiness", "positive"]},
	{"key": "min_distance", "label": "Spawn distance: nearest", "kind": "float", "min": 8.0, "max": 400.0, "step": 1.0},
	{"key": "max_distance", "label": "Spawn distance: farthest", "kind": "float", "min": 8.0, "max": 600.0, "step": 1.0},
	{"key": "despawn_distance", "label": "Despawns at once past", "kind": "float", "min": 16.0, "max": 2000.0, "step": 1.0, "default": 180.0,
		"tip": "Spawned ones go as soon as nobody is this near (if their kind despawns, and nobody has sculpted, painted, frozen or held them)."},
	{"key": "random_despawn_distance", "label": "May despawn past", "kind": "float", "min": 8.0, "max": 2000.0, "step": 1.0, "default": 64.0,
		"tip": "Past this, after 30 seconds with nobody this near, each has a small chance a second of going (Minecraft's 1 in 800 a tick)."},
	{"key": "biomes", "label": "In biomes", "kind": "biomes", "tip": "Only in these biomes (none ticked: everywhere)."},
	{"key": "time", "label": "When", "kind": "enum", "options": [["Any time", 0], ["Only by day (light)", 1], ["Only at night (dark)", 2]],
		"tip": "Night: when the sun or moon's light is dim or it's down (the Sky tab's day and night). A world without day and night counts as always day."},
	{"key": "phases", "label": "Only in phases", "kind": "flags", "none": "Any phase",
		"options": [["Day", "day"], ["Night", "night"], ["Dusk", "dusk"], ["Dawn", "dawn"], ["Other", "other"]],  # (PHASE_KINDS)
		"tip": "Only while the day and night is in one of these phases (none ticked: any). Phases are set in the Sky tab; a world without day and night is in none."},
	# The sky (orbits.gd, day_cycle.gd sky_now()): a celestial body, the
	# gravity, the sky's color, the light.
	{"key": "sky_body", "label": "Only with celestial body (its name)", "kind": "text", "default": "",
		"tip": "A sun, planet, moon or cloud of the Orbits tab, by its name (empty: none needed). Then: when it counts, and how near it must be. Only in a sky driven by orbits."},
	{"key": "sky_body_when", "label": "  ...while it's", "kind": "enum", "only": ["sky_body", "set"],
		"options": [["Anywhere", 0], ["Up in the sky (seen)", 1], ["Below the horizon (unseen)", 2], ["Around you (you're inside its cloud)", 3], ["Not around you (outside its cloud)", 4]],
		"tip": "Up: above the horizon where you are. Its cloud: the nebula or asteroid field it has (Orbits tab); inside it, the sky looks like the inside."},
	{"key": "sky_body_min_distance", "label": "  ...at least this far", "kind": "float", "min": 0.0, "max": 20000.0, "step": 1.0, "default": 0.0, "only": ["sky_body", "set"],
		"tip": "From your world, in the orbit map's units."},
	{"key": "sky_body_max_distance", "label": "  ...at most this far", "kind": "float", "min": 0.0, "max": 20000.0, "step": 1.0, "default": 20000.0, "only": ["sky_body", "set"],
		"tip": "From your world, in the orbit map's units (20000: any)."},
	{"key": "min_gravity", "label": "Only with gravity at least", "kind": "float", "min": 0.0, "max": 10.0, "step": 0.01, "default": 0.0,
		"tip": "Your gravity now against the world's own (1: as set; less while something big is overhead, more on a world that has grown)."},
	{"key": "max_gravity", "label": "Only with gravity at most", "kind": "float", "min": 0.0, "max": 10.0, "step": 0.01, "default": 10.0},
	{"key": "min_light", "label": "Only with daylight at least", "kind": "float", "min": 0.0, "max": 3.0, "step": 0.01, "default": 0.0,
		"tip": "The light from suns and moons now (1: a usual day; 0: none)."},
	{"key": "max_light", "label": "Only with daylight at most", "kind": "float", "min": 0.0, "max": 3.0, "step": 0.01, "default": 3.0},
	{"key": "sky_tint_range", "label": "Only with the sky's color near", "kind": "float", "min": 0.0, "max": 1.0, "step": 0.01, "default": 0.0,
		"tip": "How far off the sky's color may be from the color below (0: any sky; small: only very like it). The sky's color: the atmosphere's, as the sun colors it, or a cloud's you're inside."},
	{"key": "sky_tint", "label": "  ...this color", "kind": "color", "only": ["sky_tint_range", "positive"]},
]


## The Sky tab's day and night (day_cycle.gd): a list of phases, one after
## another round and round, each a kind (PHASE_KINDS: where its settings
## start) and these. Each blends into the next over its "fade".
const SkyMeshes := preload("res://scripts/world/sky_meshes.gd")
## (Then the meshes: sky_meshes.gd's KINDS, add more there.)
const SKY_BODIES := [["Nothing", 0], ["Sun", 1], ["Moon", 2], ["Black disc (a silhouette)", 3], ["Ring", 4], ["Square", 5], ["Four-point star", 6]] + SkyMeshes.KINDS
const PHASE_FIELDS := [
	{"key": "duration", "label": "Lasts (seconds)", "kind": "float", "min": 5.0, "max": 3600.0, "step": 1.0},
	{"key": "fade", "label": "Fades into the next (seconds)", "kind": "float", "min": 0.0, "max": 600.0, "step": 1.0,
		"tip": "How long it takes to turn into the next phase (at most either one's length)."},
	{"key": "sky_color", "label": "Sky", "kind": "color"},
	{"key": "horizon_color", "label": "Horizon and haze", "kind": "color"},
	{"key": "light_color", "label": "Sunlight (or moonlight) color", "kind": "color"},
	{"key": "daylight", "label": "Daylight", "kind": "float", "min": 0.0, "max": 2.0, "step": 0.01,
		"tip": "How bright the light from the sun (or moon) is: 1 the usual day, 0 none (only the sky's light)."},
	{"key": "ambient", "label": "Sky light", "kind": "float", "min": 0.0, "max": 1.0, "step": 0.01,
		"tip": "How much the sky itself lights everything, shadows too."},
	{"key": "body", "label": "The sky shows", "kind": "enum", "options": SKY_BODIES,
		"tip": "What crosses the sky, and where the light comes from. Phases in a row showing the same thing share one trip across the sky (day and dusk both Sun: it sets at the end of dusk). Nothing: whatever came before carries on, unseen."},
	{"key": "body_color", "label": "Its color", "kind": "color", "only": ["body", "positive"]},
	{"key": "body_size", "label": "Its size", "kind": "float", "min": 0.2, "max": 6.0, "step": 0.05, "only": ["body", "positive"]},
	{"key": "stars", "label": "Stars", "kind": "float", "min": 0.0, "max": 1.0, "step": 0.01,
		"tip": "How bright the stars are (0: none)."},
]
## Where a new phase's settings start: [label, kind] for the Add list, and
## each kind's values.
const PHASE_KINDS := [["Day", "day"], ["Night", "night"], ["Dusk", "dusk"], ["Dawn", "dawn"], ["Other", "other"]]
const PHASE_PRESETS := {
	"day": {"duration": 600.0, "fade": 40.0, "sky_color": Color(0.45, 0.62, 0.88), "horizon_color": Color(0.78, 0.84, 0.9),
		"light_color": Color(1.0, 0.94, 0.82), "daylight": 1.0, "ambient": 0.45, "body": 1, "body_color": Color(1.0, 0.95, 0.8), "body_size": 1.0, "stars": 0.0},
	"night": {"duration": 420.0, "fade": 40.0, "sky_color": Color(0.02, 0.03, 0.08), "horizon_color": Color(0.07, 0.09, 0.17),
		"light_color": Color(0.55, 0.65, 0.9), "daylight": 0.25, "ambient": 0.2, "body": 2, "body_color": Color(0.9, 0.92, 1.0), "body_size": 2.2, "stars": 1.0},
	"dusk": {"duration": 90.0, "fade": 30.0, "sky_color": Color(0.3, 0.28, 0.52), "horizon_color": Color(0.98, 0.55, 0.32),
		"light_color": Color(1.0, 0.6, 0.35), "daylight": 0.7, "ambient": 0.35, "body": 1, "body_color": Color(1.0, 0.6, 0.3), "body_size": 1.4, "stars": 0.15},
	"dawn": {"duration": 90.0, "fade": 30.0, "sky_color": Color(0.4, 0.45, 0.7), "horizon_color": Color(0.95, 0.7, 0.58),
		"light_color": Color(1.0, 0.78, 0.62), "daylight": 0.7, "ambient": 0.35, "body": 1, "body_color": Color(1.0, 0.75, 0.55), "body_size": 1.3, "stars": 0.1},
	"other": {"duration": 120.0, "fade": 30.0, "sky_color": Color(0.35, 0.1, 0.4), "horizon_color": Color(0.8, 0.3, 0.6),
		"light_color": Color(0.9, 0.5, 1.0), "daylight": 0.6, "ambient": 0.35, "body": 4, "body_color": Color(1.0, 0.6, 1.0), "body_size": 3.0, "stars": 0.5},
}


static func new_phase(p_kind: String) -> Dictionary:
	var phase: Dictionary = PHASE_PRESETS.get(p_kind, PHASE_PRESETS.other).duplicate()
	phase["kind"] = p_kind
	return phase


## A new world's day and night: a day, then a night.
static func default_phases() -> Array:
	return [new_phase("day"), new_phase("night")]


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
	if not p_extras.has("biomes"):
		p_extras["biomes"] = []
	# (Worlds from before day and night: the sun stays put, as it was.)
	if not p_extras.has("day_cycle"):
		p_extras["day_cycle"] = false
	if not p_extras.get("day_phases") is Array:
		p_extras["day_phases"] = default_phases()


## Whether a list entry's field applies (its "only").
static func field_applies(p_field: Dictionary, p_rule: Dictionary) -> bool:
	if not p_field.has("only"):
		return true
	var v = p_rule.get(p_field.only[0])
	if p_field.only[1] is String and p_field.only[1] == "positive":
		return (v is int or v is float) and float(v) > 0.0  # (not set yet: no)
	if p_field.only[1] is String and p_field.only[1] == "set":
		return v != null and str(v).strip_edges() != ""
	return v == p_field.only[1]


## Whether an entry applies, given the values (p_value: entry -> its value).
static func applies(p_entry: Dictionary, p_value: Callable) -> bool:
	if p_entry.has("only"):
		var v = p_value.call(by_key(p_entry.only[0]))
		var want = p_entry.only[1]
		if want is Array:
			if not want.has(v):
				return false
		elif want is String and want == "positive":
			if float(v) <= 0.0:
				return false
		elif want is bool:
			if bool(v) != want:
				return false
		elif v != want:
			return false
	if p_entry.get("when", "") == "clouds":
		var kind := int(p_value.call(by_key("world_type")))
		if not (kind == CLOUDS or (kind == TERRAIN and int(p_value.call(by_key("cloud_layers"))) > 0)):
			return false
	if p_entry.get("when", "") == "structures":
		if int(p_value.call(by_key("world_type"))) != TERRAIN or (float(p_value.call(by_key("monolith_amount"))) <= 0.0 and float(p_value.call(by_key("maze_amount"))) <= 0.0):
			return false
	if p_entry.get("when", "") == "rooms":
		if int(p_value.call(by_key("world_type"))) != TERRAIN or float(p_value.call(by_key("room_amount"))) <= 0.0:
			return false
	if p_entry.get("when", "") == "floor":
		if int(p_value.call(by_key("world_type"))) == TERRAIN or not bool(p_value.call(by_key("floor_on"))):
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
	var keys := ["world_type", "cloud_layers", "floor_on", "monolith_amount", "maze_amount", "room_amount", "day_cycle"]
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
	d["biomes"] = []
	d["day_phases"] = default_phases()
	d["orbit_bodies"] = load("res://scripts/world/orbits.gd").default_bodies()
	d["orbit_home"] = 2
	return d


static func is_world_wide(p_entry: Dictionary) -> bool:
	return p_entry.key in WORLD_WIDE


## A random world: every setting somewhere in its range (but the world's
## size, its kind and its scale). For trying ideas. p_group: only that
## tab's (its Randomize button), the rest left as they are; then the clouds
## stay on or off as they were (just how many layers changes).
static func surprise(p_settings: Dictionary, p_extras: Dictionary, p_rng: RandomNumberGenerator, p_group := "") -> void:
	var blocks := SculptTerrain.get_material_names().size()
	var layers := int(p_settings.get("cloud_layers", 0))
	for entry in SETTINGS:
		if entry.get("create_only", false) or entry.key in ["world_type", "world_scale", "sky_mode"]:
			continue
		if not p_group.is_empty() and entry.group != p_group:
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
	if p_group == "Clouds":
		p_settings.cloud_layers = 0 if layers <= 0 else p_rng.randi_range(1, 3)
	# (Supports only now and then, and a sensible ground level, in a whole
	# surprise.)
	if p_group.is_empty() or p_group == "Clouds":
		if p_rng.randf() < 0.7:
			p_settings.support_amount = 0.0
	if p_group.is_empty() or p_group == "Shape":
		p_settings.ground_level = snappedf(clampf(p_rng.randfn(0.0, 0.25), -0.6, 0.6), 0.01)
		# (Structures now and then; depth changes and a floor now and then.)
		for key in ["monolith_amount", "maze_amount", "pit_amount", "room_amount"]:
			if p_rng.randf() < 0.7:
				p_settings[key] = 0.0
		if p_rng.randf() < 0.6:
			for key in ["depth_fill", "depth_stretch", "depth_melt"]:
				p_settings[key] = 0.0
		p_settings.floor_on = p_rng.randf() < 0.3
	if p_group.is_empty() or p_group == "Blocks":
		p_settings.depth_blocks_on = p_rng.randf() < 0.25
	if float(p_settings.get("max_radius", 100.0)) < float(p_settings.get("min_radius", 20.0)):
		p_settings.max_radius = p_settings.min_radius
	p_extras.sun_height = maxf(float(p_extras.get("sun_height", 50.0)), 15.0)
