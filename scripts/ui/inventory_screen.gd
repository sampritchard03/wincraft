extends Control
## Survival mode's inventory (E): every slot, and the crafting canvas.
##
## Slots: click one to pick up what's in it, click another to put it down
## (onto the same material: as much as fits; onto something else: they
## swap); click outside the window, or Q over a slot, to throw it out.
## Right click a material: draw and build with it (inventory.gd
## build_material).
##
## The canvas (crafting.gd): draw a tool's shape out of materials, left
## button to draw (each cell costs crafting.gd CELL_COST of the material
## you draw with), right to rub out (giving it back). Under it, what it
## looks like now and how good a one; Craft makes it. A drawing that looks
## like more than one tool (an axe, or a pickaxe?) can be made into any of
## them: a button for each, under the canvas (always the same height, so
## the canvas doesn't move as they come and go).

const Inventory := preload("res://scripts/world/inventory.gd")
const Crafting := preload("res://scripts/world/crafting.gd")
const SurvivalTools := preload("res://scripts/world/survival_tools.gd")
const UiSkin := preload("res://scripts/ui/ui_skin.gd")

const SLOT := 48.0
const CELL := 18.0
const CHOICE_HEIGHT := 28.0

var world: Node  # world.gd
var inventory: Inventory
var held := {}  # picked up from a slot, on the pointer
var slot_views: Array[Dictionary] = []  # each {panel, icon, count}
var canvas_view: Control
var judged_label: Label
var brush_label: Label
var choices_view: GridContainer
var _hovered := -1  # the slot under the pointer
var held_view: Control
var held_icon: TextureRect
var held_count: Label
var _drawing := 0  # 1: drawing, -1: rubbing out (a held button on the canvas)
var _white: ImageTexture

func _init(p_world: Node) -> void:
	name = "InventoryScreen"
	world = p_world
	inventory = world.inventory
	visible = false
	set_anchors_preset(Control.PRESET_FULL_RECT)
	mouse_filter = Control.MOUSE_FILTER_STOP
	var image := Image.create_empty(4, 4, false, Image.FORMAT_RGBA8)
	image.fill(Color.WHITE)
	_white = ImageTexture.create_from_image(image)
	var shade := ColorRect.new()
	shade.color = Color(0, 0, 0, 0.45)
	shade.set_anchors_preset(Control.PRESET_FULL_RECT)
	shade.mouse_filter = Control.MOUSE_FILTER_IGNORE
	add_child(shade)
	var center := CenterContainer.new()
	center.set_anchors_preset(Control.PRESET_FULL_RECT)
	center.mouse_filter = Control.MOUSE_FILTER_IGNORE
	add_child(center)
	var panel := PanelContainer.new()
	center.add_child(panel)
	var columns := HBoxContainer.new()
	columns.add_theme_constant_override("separation", 24)
	panel.add_child(columns)
	columns.add_child(_make_crafting())
	columns.add_child(_make_slots())
	held_view = Control.new()
	held_view.mouse_filter = Control.MOUSE_FILTER_IGNORE
	held_view.size = Vector2(SLOT, SLOT)
	add_child(held_view)
	held_icon = TextureRect.new()
	held_icon.mouse_filter = Control.MOUSE_FILTER_IGNORE  # (else it's under the pointer, and takes the clicks)
	held_icon.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	held_icon.size = Vector2(36, 36)
	held_icon.texture_filter = CanvasItem.TEXTURE_FILTER_NEAREST
	held_view.add_child(held_icon)
	held_count = Label.new()
	held_count.position = Vector2(20, 22)
	held_count.add_theme_constant_override("outline_size", 4)
	held_count.add_theme_color_override("font_outline_color", Color.BLACK)
	held_view.add_child(held_count)
	gui_input.connect(func(event: InputEvent) -> void:
		# A click outside the window: throws out what's on the pointer.
		if event is InputEventMouseButton and event.pressed and event.button_index == MOUSE_BUTTON_LEFT and not held.is_empty():
			world.throw_out(held)
			held = {}
			refresh())
	inventory.changed.connect(func() -> void:
		if visible:
			refresh())

func _make_crafting() -> Control:
	var box := VBoxContainer.new()
	box.add_theme_constant_override("separation", 8)
	var width := CELL * Crafting.SIZE
	var title := Label.new()
	title.text = "Craft: draw a tool"
	box.add_child(title)
	var kinds := Label.new()
	kinds.theme_type_variation = "SmallLabel"
	kinds.text = "Pickaxe, shovel, axe, mining hammer or sword"
	kinds.clip_text = true
	kinds.custom_minimum_size.x = width
	box.add_child(kinds)
	brush_label = Label.new()
	brush_label.theme_type_variation = "SmallLabel"
	brush_label.clip_text = true
	brush_label.custom_minimum_size.x = width
	box.add_child(brush_label)
	canvas_view = Control.new()
	canvas_view.custom_minimum_size = Vector2.ONE * CELL * Crafting.SIZE
	canvas_view.mouse_filter = Control.MOUSE_FILTER_STOP
	canvas_view.draw.connect(_draw_canvas)
	canvas_view.gui_input.connect(_canvas_input)
	box.add_child(canvas_view)
	# The tools it could be (a fixed size: two rows of them, at most).
	choices_view = GridContainer.new()
	choices_view.columns = 3
	choices_view.custom_minimum_size = Vector2(width, CHOICE_HEIGHT * 2 + 4)
	choices_view.add_theme_constant_override("h_separation", 4)
	choices_view.add_theme_constant_override("v_separation", 4)
	box.add_child(choices_view)
	judged_label = Label.new()
	judged_label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	judged_label.custom_minimum_size = Vector2(width, 84)
	judged_label.max_lines_visible = 4
	judged_label.theme_type_variation = "SmallLabel"
	box.add_child(judged_label)
	var buttons := HBoxContainer.new()
	box.add_child(buttons)
	var craft := Button.new()
	craft.text = "Craft"
	craft.pressed.connect(craft_now)
	buttons.add_child(craft)
	var clear := Button.new()
	clear.text = "Rub out all"
	clear.pressed.connect(clear_canvas)
	buttons.add_child(clear)
	return box

func _make_slots() -> Control:
	var box := VBoxContainer.new()
	box.add_theme_constant_override("separation", 8)
	var title := Label.new()
	title.text = "Inventory (right click a material: draw and build with it)"
	box.add_child(title)
	var grid := GridContainer.new()
	grid.columns = Inventory.HOTBAR
	box.add_child(grid)
	var hotbar := GridContainer.new()
	hotbar.columns = Inventory.HOTBAR
	# The backpack (the slots after the hotbar's) above, the hotbar below.
	for i in range(Inventory.HOTBAR, Inventory.SIZE):
		grid.add_child(_make_slot(i))
	var gap := Control.new()
	gap.custom_minimum_size.y = 10
	box.add_child(gap)
	box.add_child(hotbar)
	for i in Inventory.HOTBAR:
		hotbar.add_child(_make_slot(i))
	slot_views.sort_custom(func(a: Dictionary, b: Dictionary) -> bool: return a.index < b.index)
	var hint := Label.new()
	hint.theme_type_variation = "SmallLabel"
	hint.text = "Bottom row: the hotbar (1-9). Q: throw out, Ctrl+Q: all. E or Esc: close"
	box.add_child(hint)
	return box

func _make_slot(p_index: int) -> Control:
	var panel := PanelContainer.new()
	panel.add_theme_stylebox_override("panel", UiSkin.box("slot", UiSkin.SLOT_MARGIN, 5.0))
	panel.custom_minimum_size = Vector2(SLOT, SLOT)
	panel.mouse_filter = Control.MOUSE_FILTER_STOP
	var icon := TextureRect.new()
	icon.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	icon.stretch_mode = TextureRect.STRETCH_KEEP_ASPECT_CENTERED
	icon.custom_minimum_size = Vector2(32, 32)
	icon.texture_filter = CanvasItem.TEXTURE_FILTER_NEAREST
	icon.mouse_filter = Control.MOUSE_FILTER_IGNORE
	panel.add_child(icon)
	var count := Label.new()
	count.size_flags_horizontal = Control.SIZE_SHRINK_END
	count.size_flags_vertical = Control.SIZE_SHRINK_END
	count.add_theme_constant_override("outline_size", 4)
	count.add_theme_color_override("font_outline_color", Color.BLACK)
	count.mouse_filter = Control.MOUSE_FILTER_IGNORE
	panel.add_child(count)
	panel.gui_input.connect(func(event: InputEvent) -> void:
		if event is InputEventMouseButton and event.pressed:
			if event.button_index == MOUSE_BUTTON_LEFT:
				click_slot(p_index)
			elif event.button_index == MOUSE_BUTTON_RIGHT:
				var material := int(inventory.slots[p_index].get("material", -1))
				if material >= 0:
					inventory.build_material = material
					refresh()
			panel.accept_event())
	panel.mouse_entered.connect(func() -> void: _hovered = p_index)
	panel.mouse_exited.connect(func() -> void:
		if _hovered == p_index:
			_hovered = -1)
	slot_views.append({"index": p_index, "panel": panel, "icon": icon, "count": count})
	return panel

## Open or close it. Closing puts back what's on the pointer.
func toggle() -> void:
	visible = not visible
	if visible:
		refresh()
	else:
		_put_back_held()
		_drawing = 0

func refresh() -> void:
	for view in slot_views:
		_show(view.icon, view.count, inventory.slots[view.index])
		(view.panel as Control).tooltip_text = describe(inventory.slots[view.index])
		(view.panel as Control).modulate = Color(1.0, 0.92, 0.6) if view.index == inventory.selected else Color.WHITE
		var chosen: bool = view.index >= 0 and int(inventory.slots[view.index].get("material", -2)) == current_brush()
		(view.panel as Control).self_modulate = Color(0.7, 1.0, 0.75) if chosen else Color.WHITE
	var brush := current_brush()
	brush_label.text = ("Drawing and building with: %s (%d)" % [world._material_label(brush), inventory.count_of(brush)]) if brush >= 0 else "No material to draw with: dig some up first"
	held_view.visible = not held.is_empty()
	_show(held_icon, held_count, held)
	var judged := Crafting.judge(inventory.canvas)
	var chosen := Crafting.choice(judged, inventory.craft_kind)
	_show_choices(judged, str(chosen.kind))
	var item := Crafting.make_item(chosen, world.material_names)
	if item.is_empty():
		judged_label.text = "Doesn't look like a tool yet." if _cells() > 0 else "Draw a tool here (left button: draw, right: rub out)."
	else:
		judged_label.text = "Looks like a %s, %d%% good.\n%s" % [SurvivalTools.TOOLS[chosen.kind].name.to_lower(), roundi(chosen.quality * 100.0), describe(item)]
	canvas_view.queue_redraw()

## A button for each tool the drawing could be (the one to be made, down).
func _show_choices(p_judged: Dictionary, p_kind: String) -> void:
	for child in choices_view.get_children():
		choices_view.remove_child(child)
		child.queue_free()
	for c: Dictionary in p_judged.get("choices", []).slice(0, 6):
		var button := Button.new()
		button.toggle_mode = true
		button.button_pressed = c.kind == p_kind
		button.text = "%s %d%%" % [str(c.kind).capitalize(), roundi(c.quality * 100.0)]
		button.clip_text = true
		button.custom_minimum_size = Vector2((CELL * Crafting.SIZE - 8.0) / 3.0, CHOICE_HEIGHT)
		button.add_theme_font_size_override("font_size", 12)
		button.tooltip_text = "Make it a %s" % str(SurvivalTools.TOOLS[c.kind].name).to_lower()
		var kind: String = c.kind
		button.pressed.connect(func() -> void:
			inventory.craft_kind = kind
			refresh())
		choices_view.add_child(button)

func _process(_delta: float) -> void:
	if visible and not held.is_empty():
		held_view.position = get_local_mouse_position() - Vector2(18, 18)

## The material the canvas draws with: the one picked, while there's any
## of it; else the first in the slots.
func current_brush() -> int:
	return inventory.chosen_material()

## A slot's tooltip: what it holds, and a tool's numbers.
func describe(p_slot: Dictionary) -> String:
	if p_slot.has("material"):
		return "%s x%d" % [world._material_label(int(p_slot.material)), int(p_slot.count)]
	if not p_slot.has("item"):
		return ""
	if p_slot.item == "thing":
		return "%s (picked up)
In hand: right button takes it out to carry, Q throws it" % str(p_slot.get("name", "Thing"))
	if p_slot.item == "queschig_hoog":
		return "Queschig hoog: left button draws the chosen material out of the ground (as a snake hook), right button ties a tether to a creature or object (hold: reel it in; again on nothing: let go)"
	var tool: Dictionary = SurvivalTools.of_slot(p_slot)
	var action: String = tool.get("right", "build")
	var text := "%s: dig size up to %.1f, damage %.1f, right button %s\nDigs soil %.1f, wood %.1f, rock %.1f" % [
		tool.name, tool.max_radius, tool.damage, "blocks" if action == "block" else SurvivalTools.RIGHT_NAMES.get(action, action) + (" the chosen material" if action == "build" else ""),
		tool.power.get("soil", 0.0), tool.power.get("wood", 0.0), tool.power.get("rock", 0.0)]
	if p_slot.has("head"):
		text += "\n%s head, %s handle" % [world._material_label(int(p_slot.head)), world._material_label(int(p_slot.handle))]
	return text

func _show(p_icon: TextureRect, p_count: Label, p_slot: Dictionary) -> void:
	var material := int(p_slot.get("material", -1))
	p_icon.self_modulate = Color.WHITE
	if material >= 0 and material < world.material_names.size():
		p_icon.texture = world.block_icon(material)
	elif material >= 0:
		p_icon.texture = _white
		p_icon.self_modulate = world.terrain.get_material_color(material)
	elif p_slot.has("item"):
		p_icon.texture = world.item_models.icon(p_slot)
	else:
		p_icon.texture = null
	p_count.text = str(p_slot.count) if material >= 0 else ""

# --- Slots ---------------------------------------------------------------------------

## A click on slot p_index: pick up, put down, add to, or swap.
func click_slot(p_index: int) -> void:
	var slot: Dictionary = inventory.slots[p_index]
	if held.is_empty():
		held = slot
		inventory.slots[p_index] = {}
	elif slot.is_empty():
		inventory.slots[p_index] = held
		held = {}
	elif slot.has("material") and slot.get("material") == held.get("material", -2):
		var put := mini(int(held.count), Inventory.STACK - int(slot.count))
		slot.count = int(slot.count) + put
		held.count = int(held.count) - put
		if int(held.count) <= 0:
			held = {}
	else:
		inventory.slots[p_index] = held
		held = slot
	inventory.changed.emit()

## Q in the window: throws out the slot under the pointer (Ctrl: all of
## it; material: world.gd DROP_COUNT of it), else what's on the pointer.
func drop_hovered(p_all: bool) -> void:
	if _hovered >= 0 and not inventory.slots[_hovered].is_empty():
		var slot: Dictionary = inventory.slots[_hovered]
		if slot.has("item") or p_all or int(slot.count) <= world.DROP_COUNT:
			inventory.slots[_hovered] = {}
			world.throw_out(slot)
		else:
			slot.count = int(slot.count) - world.DROP_COUNT
			world.throw_out({"material": slot.material, "count": world.DROP_COUNT})
	elif not held.is_empty():
		world.throw_out(held)
		held = {}
	inventory.changed.emit()
	refresh()

## What's on the pointer back into the slots (closing): onto its own kind,
## else an empty slot; what doesn't fit is dropped at your feet.
func _put_back_held() -> void:
	if held.is_empty():
		return
	if held.has("material"):
		var spill := inventory.add_material(int(held.material), float(held.count))
		if spill > 0.0:
			world.drops.drop(world.player.global_position + Vector3.UP * world.player_height * 0.5, int(held.material), spill)
		held = {}
	else:
		for i in Inventory.SIZE:
			if inventory.slots[i].is_empty():
				inventory.slots[i] = held
				held = {}
				break
		# (an item with no room: kept on the pointer till there is one)
	inventory.changed.emit()

# --- The canvas ----------------------------------------------------------------------

func _cells() -> int:
	return inventory.canvas.size() - inventory.canvas.count(-1)

func _draw_canvas() -> void:
	var n := Crafting.SIZE
	canvas_view.draw_rect(Rect2(Vector2.ZERO, Vector2.ONE * CELL * n), Color(0.1, 0.1, 0.12, 0.9))
	for i in inventory.canvas.size():
		var material := inventory.canvas[i]
		if material < 0:
			continue
		var rect := Rect2(Vector2(i % n, i / n) * CELL, Vector2.ONE * CELL)
		if material < world.material_names.size():
			canvas_view.draw_texture_rect(world.block_icon(material), rect, false)
		else:
			canvas_view.draw_rect(rect, world.terrain.get_material_color(material))
	var line := Color(1, 1, 1, 0.08)
	for k in n + 1:
		canvas_view.draw_line(Vector2(k * CELL, 0), Vector2(k * CELL, n * CELL), line)
		canvas_view.draw_line(Vector2(0, k * CELL), Vector2(n * CELL, k * CELL), line)

func _canvas_input(event: InputEvent) -> void:
	if event is InputEventMouseButton:
		if event.pressed and event.button_index in [MOUSE_BUTTON_LEFT, MOUSE_BUTTON_RIGHT]:
			_drawing = 1 if event.button_index == MOUSE_BUTTON_LEFT else -1
			_canvas_at(event.position)
		elif not event.pressed:
			_drawing = 0
	elif event is InputEventMouseMotion and _drawing != 0:
		_canvas_at(event.position)

func _canvas_at(p_position: Vector2) -> void:
	var cell := Vector2i((p_position / CELL).floor())
	if cell.x < 0 or cell.y < 0 or cell.x >= Crafting.SIZE or cell.y >= Crafting.SIZE:
		return
	if _drawing > 0:
		draw_cell(cell.y * Crafting.SIZE + cell.x, current_brush())
	else:
		rub_out(cell.y * Crafting.SIZE + cell.x)

## Draws p_material into a cell, paying for it (the cell's old material
## comes back first). False: not enough of it.
func draw_cell(p_cell: int, p_material: int) -> bool:
	if p_material < 0 or inventory.canvas[p_cell] == p_material:
		return false
	if inventory.count_of(p_material) < Crafting.CELL_COST:
		world._notify("Not enough %s: each square takes %d" % [world._material_label(p_material), Crafting.CELL_COST])
		return false
	rub_out(p_cell)
	inventory.take_material(p_material, Crafting.CELL_COST)
	inventory.canvas[p_cell] = p_material
	refresh()
	return true

## Rubs out a cell, giving its material back.
func rub_out(p_cell: int) -> void:
	var material := inventory.canvas[p_cell]
	if material < 0:
		return
	inventory.canvas[p_cell] = -1
	var spill := inventory.add_material(material, float(Crafting.CELL_COST))
	if spill > 0.0:
		world.drops.drop(world.player.global_position + Vector3.UP * world.player_height * 0.5, material, spill)
	refresh()

func clear_canvas() -> void:
	for i in inventory.canvas.size():
		if inventory.canvas[i] >= 0:
			rub_out(i)

## Makes what the canvas looks like, if it looks like a tool and there's a
## slot for it: the canvas's material goes into it. Returns the item ({}: none).
func craft_now() -> Dictionary:
	var chosen := Crafting.choice(Crafting.judge(inventory.canvas), inventory.craft_kind)
	var item := Crafting.make_item(chosen, world.material_names, inventory.canvas)
	if item.is_empty():
		world._notify("That doesn't look like a tool yet")
		return {}
	var room := -1
	for i in Inventory.SIZE:
		if inventory.slots[i].is_empty():
			room = i
			break
	if room < 0:
		world._notify("No room for it: empty a slot first")
		return {}
	inventory.slots[room] = item
	inventory.canvas.fill(-1)
	inventory.craft_kind = ""
	inventory.changed.emit()
	var made := str(SurvivalTools.TOOLS[item.item].name).to_lower()
	world._notify("Made %s %s (%d%% good)" % ["an" if made[0] in "aeiou" else "a", made, roundi(item.quality * 100.0)])
	return item
