extends RefCounted
## Survival mode's tools, and how hard each material is to dig.
##
## A tool (an inventory item: {"item": name}) has:
## - max_radius: the biggest dig it makes (Ctrl + wheel picks from
##   MIN_RADIUS up to it);
## - power: how well it digs each class of material (0: it can't).
## - damage: how much a hit hurts a creature (creature.gd max_hp), one hit
##   every hit_time seconds while the button's held; push: how hard it
##   knocks it back;
## - gash: the cut a hit leaves on it: [length, width, depth] in voxels
##   (empty: none), a line of small carved dabs across the swing, painted
##   flesh.
## - squash: (optional) a hit flattens the creature where it lands, as a
##   giant hammer would: [brush radius, how deep], both of its size
##   (world.gd _survival_hit(): the flatten brush, onto a plane that far in).
## - right: what the right button does with it (world.gd _survival_right()):
##   "build" (lays the chosen material, inventory.build_material), "scrape"
##   (cuts the ground flat, down to the lie of it), "smooth", "flatten"
##   (onto the face it starts on), "block" (a sword held up: creatures in
##   front are shoved off, and you walk slower; a hit from in front is
##   mostly stopped: player_health.gd), "tether" (the queschig hoog's: a
##   rope to a creature or object, survival_hoog.gd).
## - left: (optional) what the left button does on the ground instead of
##   digging: "hook" (the hoog: draws the chosen material out, as a snake
##   hook, paid for from the inventory).
## - model: (optional) a .glb its model is (item_models.gd), not crafted.
## - brick: (trowels) the brick its right button lays (bricks.gd SHAPES), a
##   crafted one's "unit" (its grid, voxels) going by its blade's size: the
##   biggest it lays (Ctrl+wheel picks a smaller one: world.gd brick_unit()).
##   Its left button ("smooth_bricks") fills the seams between bricks and
##   holes in them.
## - right "chisel": (the chisel) cuts a cube a unit across out of the
##   ground, on the bricks' grid ("unit" as a trowel's).
## - head_material: (optional) the head has to be of this (a brush's
##   bristles: chiggin feathers); crafting.gd won't make it of anything else.
## - left "paint": (the brush) the left button paints the chosen paint or
##   material over the ground as a coat (world.gd _survival_paint()), or
##   onto a creature.
## No tool in hand (an empty slot, or material): the hand, HAND.
##
## How fast a dig goes: VOLUME voxels a second at power / hardness 1 and
## size 2, more for a bigger one (as its cross-section: a dig goes in about
## as fast whatever its size, so a big tool is a quick one).
## Tools made at the crafting canvas (crafting.gd) have their own numbers
## (head size: max_radius; head material: power) over these.

const MIN_RADIUS := 1.0
## Voxels a second dug at power / hardness 1, size 2 (world.gd spends it
## dab by dab, on what each dab really took).
const VOLUME := 40.0
## Each dab's brush strength, in radii: how far it goes towards the whole
## sphere (smaller: finer steps, more dabs).
const DAB_STRENGTH := 0.3

const HAND := {"name": "Hand", "max_radius": 2.0, "power": {"soil": 0.6, "wood": 0.25, "rock": 0.0},
	"damage": 1.0, "hit_time": 0.35, "push": 1.0, "gash": [], "right": "build"}
const TOOLS := {
	"pickaxe": {"name": "Pickaxe", "max_radius": 6.0, "power": {"soil": 1.0, "wood": 1.0, "rock": 2.5},
		"damage": 3.0, "hit_time": 0.6, "push": 1.0, "gash": [1.6, 0.45, 0.5], "right": "scrape"},
	"shovel": {"name": "Shovel", "max_radius": 8.0, "power": {"soil": 2.5, "wood": 0.6, "rock": 0.3},
		"damage": 2.0, "hit_time": 0.6, "push": 1.5, "gash": [1.2, 0.8, 0.3], "right": "build"},
	"axe": {"name": "Axe", "max_radius": 5.0, "power": {"soil": 0.8, "wood": 3.0, "rock": 0.4},
		"damage": 5.0, "hit_time": 0.7, "push": 1.2, "gash": [2.5, 0.6, 0.8], "right": "flatten"},
	"hammer": {"name": "Mining hammer", "max_radius": 14.0, "power": {"soil": 1.2, "wood": 0.8, "rock": 2.0},
		"damage": 6.0, "hit_time": 0.9, "push": 2.5, "gash": [], "squash": [1.0, 0.45], "right": "smooth"},
	"sword": {"name": "Sword", "max_radius": 1.5, "power": {"soil": 0.6, "wood": 0.25, "rock": 0.0},
		"damage": 7.0, "hit_time": 0.45, "push": 1.0, "gash": [4.0, 0.7, 0.9], "right": "block"},
	"trowel": {"name": "Trowel", "max_radius": 2.0, "power": {"soil": 0.8, "wood": 0.3, "rock": 0.0},
		"damage": 1.5, "hit_time": 0.4, "push": 1.0, "gash": [0.8, 0.4, 0.3], "right": "brick", "brick": "brick", "unit": 4, "left": "smooth_bricks"},
	"square_trowel": {"name": "Square trowel", "max_radius": 2.0, "power": {"soil": 0.8, "wood": 0.3, "rock": 0.0},
		"damage": 1.5, "hit_time": 0.4, "push": 1.0, "gash": [], "right": "brick", "brick": "block", "unit": 4, "left": "smooth_bricks"},
	# (cuts blocks out, on the trowels' grid: a cube a unit across, a bigger
	# blade bigger ones; what it cuts out drops)
	"chisel": {"name": "Chisel", "max_radius": 1.5, "power": {"soil": 1.0, "wood": 1.2, "rock": 1.2},
		"damage": 2.5, "hit_time": 0.35, "push": 1.0, "gash": [0.6, 0.3, 0.3], "right": "chisel", "unit": 4},
	"brush": {"name": "Brush", "max_radius": 4.0, "power": {"soil": 0.4, "wood": 0.1, "rock": 0.0},
		"damage": 0.5, "hit_time": 0.4, "push": 0.5, "gash": [], "right": "pick_paint", "left": "paint", "head_material": "chiggin"},
	# (from a queschig, not crafted: survival_hoog.gd; its model is its .glb)
	"queschig_hoog": {"name": "Queschig hoog", "max_radius": 6.0, "power": {"soil": 0.6, "wood": 0.25, "rock": 0.0},
		"damage": 2.0, "hit_time": 0.5, "push": 1.0, "gash": [], "right": "tether", "left": "hook",
		"model": "res://assets/entities/chiggin/chiggin_hook.glb"},
}
## What each right-button action is called, for hints.
const RIGHT_NAMES := {"build": "builds with", "scrape": "scrapes flat", "smooth": "smooths",
	"flatten": "flattens onto a face", "block": "blocks", "tether": "ties a tether (hold: reel in)",
	"brick": "lays a brick of", "pick_paint": "picks up the paint under it, if you have some", "chisel": "cuts out a block"}
## Items that stack (a slot of them has a "count", up to STACK_OF), and
## aren't tools: glow sticks, thrown with the right button (glow_sticks.gd);
## critters picked up with E (critters.gd ITEMS: a night worm, a
## starchild), let go with the right button. "use": what the right button
## does, for its description.
const STACKING := {
	"glow_stick": {"name": "Glow stick", "stack": 64, "use": "right button throws one (it sticks where it lands, and glows); E on one picks it back up"},
	"night_worm": {"name": "Night worm", "stack": 64, "use": "right button lets one go on the ground where you aim; E on one picks it up"},
	"starchild": {"name": "Starchild", "stack": 64, "use": "right button lets one go where you aim; E on one picks it up"},
	"bird": {"name": "Bird", "stack": 64, "use": "right button lets one go on the ground where you aim; E on one picks it up"},
	"fish": {"name": "Fish", "stack": 64, "use": "right button lets one go where you aim (in water it swims); E on one picks it up"},
}

## Each block's class and hardness (by its name: SculptTerrain.get_material_names()).
## Blocks not listed, and painted colors: DEFAULT.
const MATERIALS := {
	"grass": ["soil", 1.1], "dirt": ["soil", 1.0], "sand": ["soil", 0.8], "leaves": ["soil", 0.4],
	"cloth": ["soil", 0.6], "sponge": ["soil", 0.5], "flesh": ["soil", 0.8], "chiggin": ["soil", 0.8],
	"wood": ["wood", 1.5], "log": ["wood", 1.6],
	"stone": ["rock", 2.0], "cobblestone": ["rock", 2.2], "white_bricks": ["rock", 2.5], "black_bricks": ["rock", 2.5],
	"checkerboard": ["rock", 2.0], "star": ["rock", 2.0], "sky": ["rock", 2.0],
	"crystal": ["rock", 3.0], "heated_crystal": ["rock", 3.2], "superheated_crystal": ["rock", 3.5],
	"coal": ["rock", 1.8], "raw_iron": ["rock", 2.6], "raw_gold": ["rock", 2.3], "slime": ["soil", 0.5],
}
const DEFAULT := ["rock", 2.0]

static var _icons := {}

## The tool for an inventory slot: its item's kind's, with the item's own
## numbers over them (a crafted one: crafting.gd make_item()), or the hand.
static func of_slot(p_slot: Dictionary) -> Dictionary:
	var kind: String = p_slot.get("item", "")
	if not TOOLS.has(kind):
		return HAND
	if not p_slot.has("quality"):
		return TOOLS[kind]
	var tool := (TOOLS[kind] as Dictionary).duplicate(true)
	for key in ["max_radius", "power", "damage", "unit"]:
		if p_slot.has(key):
			tool[key] = p_slot[key]
	return tool

## A material's [class, hardness].
static func material_info(p_material: int, p_names: PackedStringArray) -> Array:
	if p_material >= 0 and p_material < p_names.size():
		return MATERIALS.get(p_names[p_material], DEFAULT)
	return DEFAULT

## How fast p_tool digs p_material: power / hardness (0: not at all).
static func dig_rate(p_tool: Dictionary, p_material: int, p_names: PackedStringArray) -> float:
	var info := material_info(p_material, p_names)
	return float(p_tool.power.get(info[0], 0.0)) / float(info[1])

## Voxels a second p_rate digs at size p_radius.
static func dig_volume(p_rate: float, p_radius := 2.0) -> float:
	return VOLUME * p_rate * maxf(1.0, pow(p_radius / 2.0, 2.0))

## A tool's icon (pixel art, drawn here until there are real ones).
static func icon(p_item: String) -> Texture2D:
	if _icons.has(p_item):
		return _icons[p_item]
	var rows: Array = ICONS.get(p_item, [])
	var image := Image.create_empty(16, 16, false, Image.FORMAT_RGBA8)
	for y in rows.size():
		var row: String = rows[y]
		for x in row.length():
			var c: String = row[x]
			if PALETTE.has(c):
				image.set_pixel(x, y, PALETTE[c])
	var texture := ImageTexture.create_from_image(image)
	_icons[p_item] = texture
	return texture

const PALETTE := {"s": Color(0.62, 0.64, 0.68), "S": Color(0.82, 0.84, 0.88), "d": Color(0.36, 0.37, 0.4),
	"w": Color(0.55, 0.36, 0.2), "W": Color(0.7, 0.5, 0.3)}
const ICONS := {
	"pickaxe": [
		"................",
		"....dsssss......",
		"..dsSSSSSSss....",
		".dSSddddddSss...",
		".ds.......wSs...",
		"dd.......wW.ss..",
		"d.......wW...s..",
		".......wW....sd.",
		"......wW......d.",
		".....wW.......d.",
		"....wW..........",
		"...wW...........",
		"..wW............",
		".wW.............",
		"wW..............",
		"w...............",
	],
}
