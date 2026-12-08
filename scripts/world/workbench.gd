extends RefCounted
## Survival's workbench (in the inventory screen, inventory_screen.gd): one
## or two stacks put in, made into something else. What it can make of
## them is every RECIPES entry whose inputs they are, and their paint
## (PAINTS): any material there grinds down into a paint of its color; two
## paints mix (their average). Each "make" takes one of each input.
##
## Paints are plain-color materials (the terrain's: 15-bit colors, ids from
## 32768): a brush (survival_tools.gd) paints them over the ground as a
## coat, and the crafting canvas paints them over a drawn cell.
##
## To add a recipe: an entry of RECIPES:
##   in     the input materials (block names), one or two (any order)
##   out    the material made (a block name), or
##   item   an item made instead (survival_tools.gd STACKING: glow sticks)
##   count  how many one make gives
##   label  (optional) what its button calls it (else the material's name)
## To make a material grind into a paint: PAINTS, its name and color.
##
## A tool put in by itself is taken apart: some of what it was drawn of
## back (SALVAGE of each material's cells, crafting.gd CELL_COST a cell; its
## paint is lost). A queschig's hoog by itself renders down into chiggin
## (HOOG_CHIGGIN).

const RECIPES := [
	{"in": ["log"], "out": "wood", "count": 2, "label": "planks"},
	{"in": ["stone"], "out": "cobblestone", "count": 1},
	{"in": ["cobblestone", "sand"], "out": "white_bricks", "count": 2},
	{"in": ["cobblestone", "dirt"], "out": "black_bricks", "count": 2},
	{"in": ["slime", "star"], "item": "glow_stick", "count": 6},  # (star stirred into frog slime)
]
## Paints a material grinds into, and how many of it one gives.
const PAINTS := {
	"flesh": Color(0.72, 0.08, 0.1), "chiggin": Color(0.88, 0.45, 0.12), "leaves": Color(0.18, 0.5, 0.14),
	"grass": Color(0.45, 0.78, 0.25), "dirt": Color(0.42, 0.27, 0.15), "sand": Color(0.94, 0.84, 0.42),
	"stone": Color(0.52, 0.52, 0.55), "cobblestone": Color(0.4, 0.4, 0.43), "log": Color(0.3, 0.19, 0.1),
	"wood": Color(0.66, 0.48, 0.28), "cloth": Color(0.95, 0.95, 0.95), "sponge": Color(0.96, 0.86, 0.3),
	"crystal": Color(0.45, 0.85, 0.98), "sky": Color(0.3, 0.55, 0.98), "star": Color(1.0, 0.94, 0.45),
	"white_bricks": Color(0.92, 0.9, 0.87), "black_bricks": Color(0.07, 0.07, 0.09),
	"slime": Color(0.35, 0.85, 0.2), "coal_ore": Color(0.06, 0.06, 0.07), "iron_ore": Color(0.72, 0.42, 0.3),
	"gold_ore": Color(0.98, 0.78, 0.15),
}
const PAINT_COUNT := 2
## Of a tool's material, how much taking it apart gives back.
const SALVAGE := 0.5
## How much chiggin a queschig's hoog renders down into.
const HOOG_CHIGGIN := 24

const Crafting := preload("res://scripts/world/crafting.gd")
const SurvivalTools := preload("res://scripts/world/survival_tools.gd")
## A material id this or more is a plain color (voxel_world.h MATERIAL_COLOR_BIT).
const COLOR_BIT := 0x8000


static func is_color(p_material: int) -> bool:
	return p_material >= COLOR_BIT


## A plain color's material id (5 bits a channel, as the terrain keeps it).
static func color_material(p_color: Color) -> int:
	var r := clampi(roundi(p_color.r * 31.0), 0, 31)
	var g := clampi(roundi(p_color.g * 31.0), 0, 31)
	var b := clampi(roundi(p_color.b * 31.0), 0, 31)
	return COLOR_BIT | (r << 10) | (g << 5) | b


## A paint's name: the nearest of a few named colors ("Red", "Dark blue").
static func paint_name(p_material: int) -> String:
	var c := color_of(p_material)
	if c.s < 0.18:
		return "White" if c.v > 0.82 else ("Black" if c.v < 0.18 else ("Light grey" if c.v > 0.55 else "Grey"))
	var hues := [[0.0, "Red"], [0.07, "Orange"], [0.15, "Yellow"], [0.22, "Lime"], [0.33, "Green"], [0.47, "Teal"],
		[0.53, "Cyan"], [0.62, "Blue"], [0.75, "Purple"], [0.84, "Magenta"], [0.93, "Pink"], [1.0, "Red"]]
	var best := ""
	var nearest := 2.0
	for entry in hues:
		var d := absf(c.h - float(entry[0]))
		if d < nearest:
			nearest = d
			best = entry[1]
	if best == "Orange" and c.v < 0.6:
		best = "Brown"
	elif c.v < 0.45:
		best = "Dark " + best.to_lower()
	elif c.s < 0.45 and c.v > 0.75:
		best = "Light " + best.to_lower()
	return best


static func color_of(p_material: int) -> Color:
	return Color(((p_material >> 10) & 31) / 31.0, ((p_material >> 5) & 31) / 31.0, (p_material & 31) / 31.0)


## What can be made of materials p_a and p_b (-1: none put in): each
## {"label", "material" (or -1), "item" (or ""), "count", "takes": [ids]}.
static func outcomes(p_a: int, p_b: int, p_names: PackedStringArray) -> Array:
	var given := []
	for m in [p_a, p_b]:
		if m >= 0:
			given.append(m)
	var out := []
	if given.is_empty():
		return out
	var name_of := func(m: int) -> String: return p_names[m] if m >= 0 and m < p_names.size() else ""
	for r: Dictionary in RECIPES:
		var wants: Array = r.in
		if wants.size() != given.size():
			continue
		var names := given.map(name_of)
		var left := names.duplicate()
		var all := true
		for w in wants:
			if w in left:
				left.erase(w)
			else:
				all = false
		if not all:
			continue
		if r.has("item"):
			out.append({"label": "%d %s" % [r.count, str(r.item).replace("_", " ") + "s"], "material": -1, "item": r.item, "count": int(r.count), "takes": given})
		else:
			var made := p_names.find(str(r.out))
			if made >= 0:
				out.append({"label": "%d %s" % [r.count, str(r.get("label", r.out)).capitalize()], "material": made, "item": "", "count": int(r.count), "takes": given})
	if given.size() == 1:
		var only: int = given[0]
		if PAINTS.has(name_of.call(only)):
			var paint := color_material(PAINTS[name_of.call(only)])
			out.append({"label": "%d %s paint" % [PAINT_COUNT, str(name_of.call(only)).capitalize()], "material": paint, "item": "", "count": PAINT_COUNT, "takes": given})
	elif is_color(given[0]) and is_color(given[1]) and given[0] != given[1]:
		var mixed := color_material(color_of(given[0]).lerp(color_of(given[1]), 0.5))
		out.append({"label": "2 mixed paint", "material": mixed, "item": "", "count": 2, "takes": given})
	return out


## What can be made of an item p_slot put in by itself: a tool taken apart,
## a hoog rendered down. Each {"label", "gives": {material id: count},
## "item": its kind}; [] nothing.
static func item_outcomes(p_slot: Dictionary, p_names: PackedStringArray) -> Array:
	var kind := str(p_slot.get("item", ""))
	if kind == "queschig_hoog":
		var chiggin := p_names.find("chiggin")
		if chiggin < 0:
			return []
		return [{"label": "%d Chiggin" % HOOG_CHIGGIN, "gives": {chiggin: HOOG_CHIGGIN}, "item": kind}]
	if not SurvivalTools.TOOLS.has(kind):
		return []
	var gives := salvage_of(p_slot)
	if gives.is_empty():
		return []
	var parts := PackedStringArray()
	for m in gives:
		parts.append("%d %s" % [gives[m], p_names[m].capitalize() if m < p_names.size() else "paint"])
	return [{"label": "Take apart: " + ", ".join(parts), "gives": gives, "item": kind}]


## What taking tool p_slot apart gives back: {material id: count}.
static func salvage_of(p_slot: Dictionary) -> Dictionary:
	var shape: Dictionary = p_slot.get("shape", {})
	if shape.is_empty() and p_slot.has("head"):
		shape = Crafting.template_shape(str(p_slot.item), int(p_slot.head), int(p_slot.handle))
	var cells: PackedInt32Array = shape.get("cells", PackedInt32Array())
	var tally := {}
	for m in cells:
		if m >= 0:
			tally[m] = int(tally.get(m, 0)) + 1
	var gives := {}
	for m in tally:
		var back := floori(tally[m] * Crafting.CELL_COST * SALVAGE)
		if back > 0:
			gives[m] = back
	return gives
