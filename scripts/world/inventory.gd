extends RefCounted
## The player's inventory in survival mode: SIZE slots, the first HOTBAR of
## them along the bottom of the screen (1-9, or the wheel, pick one).
## A slot is empty ({}), holds up to STACK of one material
## ({"material": id, "count": n}), or holds one item ({"item": name}: tools),
## or a stack of a stacking item ({"item": name, "count": n}: glow sticks,
## survival_tools.gd STACKING). Material ids are the terrain's (blocks, and painted colors at
## 32768 and up).
##
## Digging gives fractions of a unit (a dab takes a little of the ground):
## they're kept per material until they make a whole one.

const SIZE := 36
const HOTBAR := 9
## Units of material (voxels) in a cubic metre, as the player measures it
## (its count is shown in these: 1.00 a cubic metre).
const UNITS_PER_METER := 500
## A slot holds up to 50 cubic metres of a material.
const STACK := UNITS_PER_METER * 50
const CANVAS_SIZE := 16  # (crafting.gd SIZE)
const SurvivalTools := preload("res://scripts/world/survival_tools.gd")
const BENCH := 2  # the workbench's slots (workbench.gd)
## The paint palette's swatches: paints (plain colors, workbench.gd) go
## there, not into the slots (while it has room), each color a stack.
const PALETTE := 16
const COLOR_BIT := 0x8000  # (a material id this or more is a paint: workbench.gd)

signal changed

var slots: Array[Dictionary] = []
var selected := 0  # the hotbar slot in hand
var _fractions := {}  # material id -> the part of a unit it has
var kit_given := false  # the starting tools (world.gd) were handed out
## The crafting canvas (crafting.gd: SIZE x SIZE material ids, -1 empty):
## what's drawn on it has been paid for, and stays (saved) till it's crafted
## or rubbed out (which gives the material back).
var canvas := PackedInt32Array()
## A coat of paint over each canvas cell (a color material, -1 none):
## drawing a paint over a drawn cell (inventory_screen.gd).
var canvas_paint := PackedInt32Array()
## The workbench's slots (workbench.gd): stacks put in it, kept (saved)
## till they're made into something or taken out.
var bench: Array[Dictionary] = []
## The paint palette (PALETTE stacks of paint, {} empty).
var paints: Array[Dictionary] = []
## A finished tool put back on the canvas to be painted (inventory_screen.gd):
## the tool's slot, with "at_x", "at_y" (where its shape's corner is on the
## canvas); {} none.
var canvas_tool := {}
## The material chosen to build and draw with (right click it in the
## inventory, or middle click it in the world): a shovel builds with it,
## and the canvas draws with it. -1, or none of it left: chosen_material().
var build_material := -1
## The tool picked to make of the canvas (crafting.gd judge()'s choices):
## "" for the closest.
var craft_kind := ""

func _init() -> void:
	clear()

func clear() -> void:
	slots.clear()
	for i in SIZE:
		slots.append({})
	_fractions.clear()
	selected = 0
	kit_given = false
	build_material = -1
	craft_kind = ""
	canvas.resize(CANVAS_SIZE * CANVAS_SIZE)
	canvas.fill(-1)
	canvas_paint.resize(CANVAS_SIZE * CANVAS_SIZE)
	canvas_paint.fill(-1)
	bench.clear()
	for i in BENCH:
		bench.append({})
	paints.clear()
	for i in PALETTE:
		paints.append({})
	canvas_tool = {}
	changed.emit()

## How many of a material the slots hold, in all.
func count_of(p_material: int) -> int:
	var total := 0
	for slot in slots + paints:
		if slot.get("material", -1) == p_material:
			total += int(slot.count)
	return total

## Whether p_material is a paint (it goes in the palette).
static func is_paint(p_material: int) -> bool:
	return p_material >= COLOR_BIT

## Adds p_amount (any fraction) of a material, filling its stacks first,
## then empty slots, the hotbar's first. Returns what didn't fit.
func add_material(p_material: int, p_amount: float) -> float:
	if p_amount <= 0.0:
		return 0.0
	var whole := float(_fractions.get(p_material, 0.0)) + p_amount
	var units := int(floor(whole + 0.0001))
	var left := units
	# (A paint: into the palette first, then the slots once it's full.)
	for list: Array[Dictionary] in ([paints, slots] if is_paint(p_material) else [slots]):
		for slot in list:
			if left == 0:
				break
			if slot.get("material", -1) == p_material and int(slot.count) < STACK:
				var put := mini(left, STACK - int(slot.count))
				slot.count = int(slot.count) + put
				left -= put
	for list: Array[Dictionary] in ([paints, slots] if is_paint(p_material) else [slots]):
		for i in list.size():
			if left == 0:
				break
			if list[i].is_empty():
				var put := mini(left, STACK)
				list[i] = {"material": p_material, "count": put}
				left -= put
	if units != left:
		changed.emit()
	if left > 0:
		_fractions.erase(p_material)
		return float(left) + (whole - units)  # (the fraction stays with what's left over)
	_fractions[p_material] = whole - units
	return 0.0

## Takes up to p_amount (whole units) of a material: the last stacks first,
## so the hotbar's stay. Returns how many it took.
func take_material(p_material: int, p_amount: int) -> int:
	var left := p_amount
	for list: Array[Dictionary] in [slots, paints]:
		for i in range(list.size() - 1, -1, -1):
			if left == 0:
				break
			var slot := list[i]
			if slot.get("material", -1) == p_material:
				var take := mini(left, int(slot.count))
				slot.count = int(slot.count) - take
				left -= take
				if int(slot.count) == 0:
					list[i] = {}
	if left != p_amount:
		changed.emit()
	return p_amount - left

## Takes up to p_count of a stacking item away (from the slot in hand
## first). Returns how many it took.
func remove_items(p_item: String, p_count: int) -> int:
	var order: Array = [selected]
	for i in SIZE:
		if i != selected:
			order.append(i)
	var taken := 0
	for i in order:
		if taken >= p_count:
			break
		var slot: Dictionary = slots[i]
		if slot.get("item", "") != p_item:
			continue
		var take := mini(p_count - taken, int(slot.get("count", 1)))
		slot["count"] = int(slot.get("count", 1)) - take
		taken += take
		if int(slot.count) <= 0:
			slots[i] = {}
	if taken > 0:
		changed.emit()
	return taken

## Puts an item (a tool) in the first empty slot. False: no room.
func add_item(p_item: String) -> bool:
	for i in SIZE:
		if slots[i].is_empty():
			slots[i] = {"item": p_item}
			changed.emit()
			return true
	return false

## How much a slot holds, as shown on it: a material in cubic metres (two
## decimals), a stacking item counted; "" for one item.
static func amount_text(p_slot: Dictionary) -> String:
	if not p_slot.has("count"):
		return ""
	if p_slot.has("material"):
		return "%.2f" % (float(p_slot.count) / UNITS_PER_METER)
	return str(p_slot.count)

## The most of a stacking item a slot holds (1: it doesn't stack).
static func stack_of(p_item: String) -> int:
	return int((SurvivalTools.STACKING.get(p_item, {}) as Dictionary).get("stack", 1))

## Adds p_count of a stacking item (glow sticks): onto its stacks first,
## then empty slots. Returns how many didn't fit.
func add_items(p_item: String, p_count: int) -> int:
	var left := p_count
	var most := stack_of(p_item)
	for slot in slots:
		if left == 0:
			break
		if slot.get("item", "") == p_item and slot.has("count") and int(slot.count) < most:
			var put := mini(left, most - int(slot.count))
			slot.count = int(slot.count) + put
			left -= put
	for i in SIZE:
		if left == 0:
			break
		if slots[i].is_empty():
			var put := mini(left, most)
			slots[i] = {"item": p_item, "count": put}
			left -= put
	if left != p_count:
		changed.emit()
	return left

## How many of a stacking item the slots hold.
func count_items(p_item: String) -> int:
	var total := 0
	for slot in slots:
		if slot.get("item", "") == p_item:
			total += int(slot.get("count", 1))
	return total

## Puts a whole slot (an item, or a stack: added as material) into the
## inventory. False: it didn't (all) fit.
func add_slot(p_slot: Dictionary) -> bool:
	if p_slot.has("material"):
		return add_material(int(p_slot.material), float(p_slot.count)) <= 0.0
	if p_slot.has("count") and p_slot.has("item"):
		return add_items(str(p_slot.item), int(p_slot.count)) <= 0
	for i in SIZE:
		if slots[i].is_empty():
			slots[i] = p_slot.duplicate(true)
			changed.emit()
			return true
	return false

## Whether there's an empty slot.
func has_empty() -> bool:
	return slots.any(func(slot: Dictionary) -> bool: return slot.is_empty())

## The material chosen (build_material) while there's any of it, else the
## first one in the slots (-1: none at all).
func chosen_material() -> int:
	if build_material >= 0 and count_of(build_material) > 0:
		return build_material
	for slot in slots:
		if slot.has("material"):
			return int(slot.material)
	return -1

func has_item(p_item: String) -> bool:
	return slots.any(func(slot: Dictionary) -> bool: return slot.get("item", "") == p_item)

## The slot in hand.
func held() -> Dictionary:
	return slots[selected]

## The material in hand (-1: none: an empty slot or an item).
func held_material() -> int:
	return int(slots[selected].get("material", -1))

func select(p_slot: int) -> void:
	selected = posmod(p_slot, HOTBAR)
	changed.emit()

## For the player's save (player.cfg).
func to_dict() -> Dictionary:
	return {"slots": slots.duplicate(true), "selected": selected, "fractions": _fractions.duplicate(), "kit_given": kit_given, "canvas": canvas, "build_material": build_material, "craft_kind": craft_kind,
		"canvas_paint": canvas_paint, "bench": bench.duplicate(true), "paints": paints.duplicate(true), "canvas_tool": canvas_tool.duplicate(true)}

func from_dict(p_saved: Dictionary) -> void:
	clear()
	var saved: Array = p_saved.get("slots", [])
	for i in mini(saved.size(), SIZE):
		var slot = saved[i]
		if slot is Dictionary and (slot.has("item") or int(slot.get("count", 0)) > 0):
			slots[i] = (slot as Dictionary).duplicate(true)
	selected = posmod(int(p_saved.get("selected", 0)), HOTBAR)
	kit_given = bool(p_saved.get("kit_given", false))
	build_material = int(p_saved.get("build_material", -1))
	craft_kind = str(p_saved.get("craft_kind", ""))
	var saved_canvas = p_saved.get("canvas", null)
	if saved_canvas is PackedInt32Array and saved_canvas.size() == canvas.size():
		canvas = saved_canvas.duplicate()
	var saved_paint = p_saved.get("canvas_paint", null)
	if saved_paint is PackedInt32Array and saved_paint.size() == canvas_paint.size():
		canvas_paint = saved_paint.duplicate()
	var saved_bench: Array = p_saved.get("bench", [])
	for i in mini(saved_bench.size(), BENCH):
		if saved_bench[i] is Dictionary:
			bench[i] = (saved_bench[i] as Dictionary).duplicate(true)
	var saved_paints: Array = p_saved.get("paints", [])
	for i in mini(saved_paints.size(), PALETTE):
		if saved_paints[i] is Dictionary and int(saved_paints[i].get("count", 0)) > 0:
			paints[i] = (saved_paints[i] as Dictionary).duplicate(true)
	var saved_tool = p_saved.get("canvas_tool", {})
	if saved_tool is Dictionary:
		canvas_tool = saved_tool.duplicate(true)
	# (Paints kept in the slots before there was a palette: moved into it.)
	for i in SIZE:
		var m := int(slots[i].get("material", -1))
		if is_paint(m):
			var stack: Dictionary = slots[i]
			slots[i] = {}
			for k in PALETTE:
				if paints[k].get("material", -1) == m and int(paints[k].count) + int(stack.count) <= STACK:
					paints[k].count = int(paints[k].count) + int(stack.count)
					stack = {}
					break
			if not stack.is_empty():
				var room := paints.find({})
				if room >= 0:
					paints[room] = stack
				else:
					slots[i] = stack
	var fractions = p_saved.get("fractions", {})
	if fractions is Dictionary:
		_fractions = fractions.duplicate()
	changed.emit()
