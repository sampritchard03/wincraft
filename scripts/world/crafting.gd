extends RefCounted
## Survival mode's crafting: a tool is drawn on the inventory's canvas
## (inventory_screen.gd: SIZE x SIZE cells, each CELL_COST of a material),
## and whichever tool's best shape (TEMPLATES) it looks most like is what it
## makes. How close it is (0 .. 1) is the tool's quality.
##
## A template is rows of cells: H its head, h its handle, . nothing (no
## row or column of only nothing at its edges: it's what's drawn's
## bounding box that's fitted to it). The
## drawing is compared at any size and in any of 8 turns (every 45 degrees)
## and their mirror images: it's squeezed to the template's grid (its
## bounding box to the template's) and the cells they share counted against
## the cells either has (IoU), and then how well it keeps one material to
## the head and one to the handle.
##
## The tool made (an inventory item: {"item": kind, ...}) has its numbers
## worked out here, over its kind's (survival_tools.gd TOOLS):
## - max_radius: the head's size (more head cells, a bigger dig, up to MAX_RADIUS);
## - power, damage: the head's material (harder, better: soft heads barely
##   scratch rock) and the quality;
## - a handle of wood is best; any other, a little worse;
## - a trowel's unit (its bricks' size, bricks.gd): its blade's size.
## A cell can have a coat of paint over it (inventory.gd canvas_paint): it
## shows on the model (item_models.gd), and changes nothing else.

const SurvivalTools := preload("res://scripts/world/survival_tools.gd")

const SIZE := 16
const CELL_COST := 4
## Below this quality, it's not a tool at all.
const MIN_QUALITY := 0.5

const TEMPLATES := {
	"pickaxe": [
		".HHHHH.",
		"HH.h.HH",
		"H..h..H",
		"...h...",
		"...h...",
		"...h...",
		"...h...",
	],
	"shovel": [
		".HHH.",
		"HHHHH",
		"HHHHH",
		".HHH.",
		"..h..",
		"..h..",
		"..h..",
		"..h..",
	],
	"axe": [
		"hHH.",
		"hHHH",
		"hHHH",
		"hHH.",
		"h...",
		"h...",
		"h...",
		"h...",
	],
	"hammer": [
		"HHHHHHH",
		"HHHHHHH",
		"HHHHHHH",
		"...h...",
		"...h...",
		"...h...",
		"...h...",
		"...h...",
	],
	"sword": [
		"..H..",
		"..H..",
		"..H..",
		"..H..",
		"..H..",
		"hhhhh",
		"..h..",
		"..h..",
	],
	# Trowels: the blade's shape is the brick's (bricks.gd).
	"trowel": [
		"..h..",
		"..h..",
		"..h..",
		"HHHHH",
		"HHHHH",
		".HHH.",
		".HHH.",
		"..H..",
	],
	"square_trowel": [
		"..h..",
		"..h..",
		"HHHHH",
		"HHHHH",
		"HHHHH",
		"HHHHH",
	],
	# A chisel: a long handle, a narrow blade.
	"chisel": [
		"..h..",
		"..h..",
		"..h..",
		".HHH.",
		".HHH.",
		".HHH.",
		".HHH.",
		"..H..",
	],
	# Bristles (of chiggin: survival_tools.gd head_material) on a long handle.
	"brush": [
		"..h..",
		"..h..",
		"..h..",
		"..h..",
		".HHH.",
		"HHHHH",
		"HHHHH",
	],
}
## A head of a kind's own head_material (survival_tools.gd: a brush's
## chiggin bristles) makes it this much better a match: it's what it's for.
const MATERIAL_BONUS := 0.12
## Head cells (on the canvas) a tool's max_radius (survival_tools.gd) is
## for: more, a bigger dig; fewer, smaller. (Its template drawn twice its
## size: four cells for each of its head's.)
const REFERENCE_HEAD := {"pickaxe": 44.0, "shovel": 64.0, "axe": 40.0, "hammer": 84.0, "sword": 20.0,
	"trowel": 68.0, "square_trowel": 80.0, "chisel": 44.0, "brush": 52.0}
## The biggest dig a crafted tool can have.
const MAX_RADIUS := 24.0

## What a drawing (SIZE * SIZE material ids, -1 empty) would make: the
## closest tool, {kind, quality, head, handle, head_cells, roles} (kind "" if
## nothing: too few cells, or not close enough to any), and in "choices"
## every tool it's close enough to (each like it, the best first): any of
## them can be made of it (inventory_screen.gd lets you pick).
## roles: for each drawn cell (in canvas order), 1 if it's the head, 2 the
## handle, 0 neither (crafting's model: item_models.gd).
static func judge(p_canvas: PackedInt32Array, p_names := PackedStringArray()) -> Dictionary:
	var points: Array[Vector2] = []
	var materials: PackedInt32Array = []
	for i in p_canvas.size():
		if p_canvas[i] >= 0:
			points.append(Vector2(i % SIZE, i / SIZE))
			materials.append(p_canvas[i])
	var best := {"kind": "", "quality": 0.0, "head": -1, "handle": -1, "head_cells": 0, "roles": PackedByteArray(), "choices": []}
	if points.size() < 4:
		return best
	var choices: Array[Dictionary] = []
	for kind in TEMPLATES:
		var template: Array = TEMPLATES[kind]
		var kind_best := {"quality": -1.0}
		for turn in 8:
			for mirror in [false, true]:
				var result := _compare(points, materials, template, turn * PI / 4.0, mirror)
				if result.quality > kind_best.quality:
					kind_best = result
		kind_best.kind = kind
		# A kind whose head has to be of something (a brush's bristles):
		# not of it, it's not one; of it, all the more one.
		var wants: String = (SurvivalTools.TOOLS.get(kind, {}) as Dictionary).get("head_material", "")
		if wants != "":
			var head: int = kind_best.get("head", -1)
			if head >= 0 and head < p_names.size() and p_names[head] == wants:
				kind_best.quality = minf(kind_best.quality + MATERIAL_BONUS, 1.0)
			else:
				kind_best.quality = 0.0
		if kind_best.quality >= MIN_QUALITY:
			choices.append(kind_best)
		if kind_best.quality > best.quality:
			best = kind_best.duplicate()
	choices.sort_custom(func(a: Dictionary, b: Dictionary) -> bool: return a.quality > b.quality)
	if best.quality < MIN_QUALITY:
		best.kind = ""
	best.choices = choices
	return best

## p_judged's choice of kind p_kind (judge()), or p_judged itself if it
## isn't one of them.
static func choice(p_judged: Dictionary, p_kind: String) -> Dictionary:
	for c: Dictionary in p_judged.get("choices", []):
		if c.kind == p_kind:
			return c
	return p_judged

## The drawing turned by p_angle (mirrored first), squeezed onto the
## template's grid, against the template.
static func _compare(p_points: Array[Vector2], p_materials: PackedInt32Array, p_template: Array, p_angle: float, p_mirror: bool) -> Dictionary:
	var th := p_template.size()
	var tw: int = (p_template[0] as String).length()
	var moved: Array[Vector2] = []
	var lo := Vector2(INF, INF)
	var hi := Vector2(-INF, -INF)
	for p in p_points:
		var q := Vector2(-p.x if p_mirror else p.x, p.y).rotated(p_angle)
		moved.append(q)
		lo = lo.min(q)
		hi = hi.max(q)
	var span := (hi - lo).max(Vector2.ONE * 0.001)
	# Each drawn cell into the template cell it lands in.
	var counts := PackedInt32Array()
	counts.resize(tw * th)
	var cell_of := PackedInt32Array()
	for q in moved:
		var u := clampi(int((q.x - lo.x) / span.x * tw), 0, tw - 1)
		var v := clampi(int((q.y - lo.y) / span.y * th), 0, th - 1)
		counts[v * tw + u] += 1
		cell_of.append(v * tw + u)
	# A template cell counts as drawn when enough of it is (its share of
	# the drawing's box: a 45-degree turn spreads cells out, so less).
	var area := (span.x + 1.0) * (span.y + 1.0) / float(tw * th)
	var need := maxf(1.0, area * 0.3)
	var inter := 0
	var union := 0
	for v in th:
		var row: String = p_template[v]
		for u in tw:
			var wanted := row[u] != "."
			var drawn := counts[v * tw + u] >= need
			if wanted and drawn:
				inter += 1
			if wanted or drawn:
				union += 1
	var iou := float(inter) / maxf(union, 1)
	# Materials: the most of one in the head, and in the handle.
	var head_tally := {}
	var handle_tally := {}
	var head_cells := 0
	var roles := PackedByteArray()
	roles.resize(cell_of.size())
	for i in cell_of.size():
		var c := cell_of[i]
		var role: String = (p_template[c / tw] as String)[c % tw]
		if role == "H":
			head_tally[p_materials[i]] = int(head_tally.get(p_materials[i], 0)) + 1
			head_cells += 1
			roles[i] = 1
		elif role == "h":
			handle_tally[p_materials[i]] = int(handle_tally.get(p_materials[i], 0)) + 1
			roles[i] = 2
	var head := _most(head_tally)
	var handle := _most(handle_tally)
	var placed := 0
	for i in cell_of.size():
		if (roles[i] == 1 and p_materials[i] == head) or (roles[i] == 2 and p_materials[i] == handle):
			placed += 1
	var consistency := float(placed) / p_points.size()
	return {"kind": "", "quality": iou * (0.7 + 0.3 * consistency), "head": head, "handle": handle, "head_cells": head_cells, "roles": roles}

static func _most(p_tally: Dictionary) -> int:
	var best := -1
	var most := 0
	for material in p_tally:
		if p_tally[material] > most:
			most = p_tally[material]
			best = material
	return best

## The item a judged drawing makes ({} if none): its kind with numbers of
## its own (survival_tools.gd of_slot() reads them over its kind's), and
## its shape (p_canvas cut down to what's drawn: item_models.gd makes its
## model of it).
static func make_item(p_judged: Dictionary, p_names: PackedStringArray, p_canvas := PackedInt32Array(), p_paint := PackedInt32Array()) -> Dictionary:
	var kind: String = p_judged.get("kind", "")
	if kind.is_empty() or not SurvivalTools.TOOLS.has(kind):
		return {}
	var base: Dictionary = SurvivalTools.TOOLS[kind]
	var quality: float = p_judged.quality
	var head_info := SurvivalTools.material_info(p_judged.head, p_names)
	var hardness: float = head_info[1]
	var handle_info := SurvivalTools.material_info(p_judged.handle, p_names)
	var handle_k := 1.0 if handle_info[0] == "wood" else 0.85
	var strength := clampf(hardness / 2.0, 0.2, 1.5) * (0.5 + quality) * handle_k
	var power := {}
	for material_class in base.power:
		var p: float = base.power[material_class] * strength
		if material_class == "rock":
			p *= smoothstep(0.9, 2.0, hardness)  # (soft heads barely scratch rock)
		power[material_class] = snappedf(p, 0.01)
	var head_size := sqrt(float(p_judged.head_cells) / float(REFERENCE_HEAD.get(kind, 16.0)))
	var item := {
		"item": kind,
		"quality": snappedf(quality, 0.01),
		"head": p_judged.head,
		"handle": p_judged.handle,
		"max_radius": snappedf(clampf(float(base.max_radius) * head_size, 1.0, MAX_RADIUS), 0.1),
		"power": power,
		"damage": snappedf(float(base.damage) * strength, 0.1),
	}
	if base.has("unit"):
		# A trowel's bricks (a chisel's blocks): as big as its blade (2 to 8
		# voxels a unit, even).
		item.unit = clampi(roundi(2.0 * head_size), 1, 4) * 2
	if p_canvas.size() == SIZE * SIZE:
		item.shape = shape_of(p_canvas, p_judged.get("roles", PackedByteArray()), p_paint)
	return item

## A drawing cut down to its bounding box: {w, h, cells (material ids, -1
## empty, row by row), roles (judge()'s, the same way)}.
static func shape_of(p_canvas: PackedInt32Array, p_roles: PackedByteArray, p_paint := PackedInt32Array()) -> Dictionary:
	var lo := Vector2i(SIZE, SIZE)
	var hi := Vector2i(-1, -1)
	for i in p_canvas.size():
		if p_canvas[i] >= 0:
			lo = lo.min(Vector2i(i % SIZE, i / SIZE))
			hi = hi.max(Vector2i(i % SIZE, i / SIZE))
	if hi.x < 0:
		return {}
	var w := hi.x - lo.x + 1
	var h := hi.y - lo.y + 1
	var cells := PackedInt32Array()
	cells.resize(w * h)
	cells.fill(-1)
	var roles := PackedByteArray()
	roles.resize(w * h)
	var paint := PackedInt32Array()
	paint.resize(w * h)
	paint.fill(-1)
	var painted := false
	var n := 0  # (the drawn cell's index: roles go in canvas order)
	for i in p_canvas.size():
		if p_canvas[i] < 0:
			continue
		var at := (i / SIZE - lo.y) * w + (i % SIZE - lo.x)
		cells[at] = p_canvas[i]
		roles[at] = p_roles[n] if n < p_roles.size() else 0
		if i < p_paint.size() and p_paint[i] >= 0:
			paint[at] = p_paint[i]
			painted = true
		n += 1
	var out := {"w": w, "h": h, "cells": cells, "roles": roles}
	if painted:
		out.paint = paint  # (a coat of paint over a cell: its color material, -1 none)
	return out

## A tool's template drawn twice its size as a shape (shape_of()), its head
## p_head and handle p_handle: the model of a tool not drawn (the starting
## pickaxe).
static func template_shape(p_kind: String, p_head: int, p_handle: int) -> Dictionary:
	var template: Array = TEMPLATES.get(p_kind, [])
	if template.is_empty():
		return {}
	var tw: int = (template[0] as String).length()
	var w := tw * 2
	var h := template.size() * 2
	var cells := PackedInt32Array()
	cells.resize(w * h)
	cells.fill(-1)
	var roles := PackedByteArray()
	roles.resize(w * h)
	for y in h:
		for x in w:
			var c: String = (template[y / 2] as String)[x / 2]
			if c != ".":
				cells[y * w + x] = p_head if c == "H" else p_handle
				roles[y * w + x] = 1 if c == "H" else 2
	return {"w": w, "h": h, "cells": cells, "roles": roles}
