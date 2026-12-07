extends RefCounted
## The player's inventory in survival mode: SIZE slots, the first HOTBAR of
## them along the bottom of the screen (1-9, or the wheel, pick one).
## A slot is empty ({}), holds up to STACK of one material
## ({"material": id, "count": n}), or holds one item ({"item": name}: tools,
## later). Material ids are the terrain's (blocks, and painted colors at
## 32768 and up).
##
## Digging gives fractions of a unit (a dab takes a little of the ground):
## they're kept per material until they make a whole one.

const SIZE := 36
const HOTBAR := 9
const STACK := 500
const CANVAS_SIZE := 16  # (crafting.gd SIZE)

signal changed

var slots: Array[Dictionary] = []
var selected := 0  # the hotbar slot in hand
var _fractions := {}  # material id -> the part of a unit it has
var kit_given := false  # the starting tools (world.gd) were handed out
## The crafting canvas (crafting.gd: SIZE x SIZE material ids, -1 empty):
## what's drawn on it has been paid for, and stays (saved) till it's crafted
## or rubbed out (which gives the material back).
var canvas := PackedInt32Array()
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
	changed.emit()

## How many of a material the slots hold, in all.
func count_of(p_material: int) -> int:
	var total := 0
	for slot in slots:
		if slot.get("material", -1) == p_material:
			total += int(slot.count)
	return total

## Adds p_amount (any fraction) of a material, filling its stacks first,
## then empty slots, the hotbar's first. Returns what didn't fit.
func add_material(p_material: int, p_amount: float) -> float:
	if p_amount <= 0.0:
		return 0.0
	var whole := float(_fractions.get(p_material, 0.0)) + p_amount
	var units := int(floor(whole + 0.0001))
	var left := units
	for slot in slots:
		if left == 0:
			break
		if slot.get("material", -1) == p_material and int(slot.count) < STACK:
			var put := mini(left, STACK - int(slot.count))
			slot.count = int(slot.count) + put
			left -= put
	for i in SIZE:
		if left == 0:
			break
		if slots[i].is_empty():
			var put := mini(left, STACK)
			slots[i] = {"material": p_material, "count": put}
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
	for i in range(SIZE - 1, -1, -1):
		if left == 0:
			break
		var slot := slots[i]
		if slot.get("material", -1) == p_material:
			var take := mini(left, int(slot.count))
			slot.count = int(slot.count) - take
			left -= take
			if int(slot.count) == 0:
				slots[i] = {}
	if left != p_amount:
		changed.emit()
	return p_amount - left

## Puts an item (a tool) in the first empty slot. False: no room.
func add_item(p_item: String) -> bool:
	for i in SIZE:
		if slots[i].is_empty():
			slots[i] = {"item": p_item}
			changed.emit()
			return true
	return false

## Puts a whole slot (an item, or a stack: added as material) into the
## inventory. False: it didn't (all) fit.
func add_slot(p_slot: Dictionary) -> bool:
	if p_slot.has("material"):
		return add_material(int(p_slot.material), float(p_slot.count)) <= 0.0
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
	return {"slots": slots.duplicate(true), "selected": selected, "fractions": _fractions.duplicate(), "kit_given": kit_given, "canvas": canvas, "build_material": build_material, "craft_kind": craft_kind}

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
	var fractions = p_saved.get("fractions", {})
	if fractions is Dictionary:
		_fractions = fractions.duplicate()
	changed.emit()
