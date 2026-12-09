extends Control
## Survival mode's inventory (E): every slot, and the crafting canvas.
##
## Slots: click one to pick up what's in it, click another to put it down
## (onto the same material: as much as fits; onto something else: they
## swap); click outside the window, or Q over a slot, to throw it out.
## Right click a material: build, lay bricks and paint with it in the world
## (inventory.gd build_material).
##
## The canvas (crafting.gd): pick up a material (click its slot), then draw
## a tool's shape with it, left button (each cell costs crafting.gd
## CELL_COST of it, from the stack on the pointer); the wheel over the
## canvas sizes the brush (1 to BRUSH_MOST cells across); right button rubs
## out (giving it back). A paint (workbench.gd) drawn over a drawn cell is a
## coat over it (inventory.gd canvas_paint, PAINT_COST a cell): the cell
## stays what it is; over a paint, or nothing, it's a cell of paint. Under
## it, what it looks like now and how good a one; Craft makes it.
##
## A finished tool put on the empty canvas (click it there with the tool on
## the pointer) lies there as it was drawn, to be painted: only paint goes
## on it then (a coat over its cells; right button takes a coat off), and
## "Take it back" gives it back painted (inventory.gd canvas_tool).
##
## The paint palette, under the slots: paints (workbench.gd) go there, a
## swatch a color, not into the slots. Pick one up to draw with it on the
## canvas, right click it to paint with it in the world (a brush).
##
## The workbench, under the palette (workbench.gd): put one or two stacks in
## its slots, then a button for each thing they make. A tool by itself is
## taken apart (some of its material back), a hoog rendered into chiggin. A drawing that looks
## like more than one tool (an axe, or a pickaxe?) can be made into any of
## them: a button for each, under the canvas (always the same height, so
## the canvas doesn't move as they come and go).

const Inventory := preload("res://scripts/world/inventory.gd")
const Crafting := preload("res://scripts/world/crafting.gd")
const SurvivalTools := preload("res://scripts/world/survival_tools.gd")
const UiSkin := preload("res://scripts/ui/ui_skin.gd")

const Workbench := preload("res://scripts/world/workbench.gd")

const SLOT := 48.0
const CELL := 18.0
const CHOICE_HEIGHT := 28.0
const BRUSH_MOST := 4
const PAINT_COST := 2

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
var brush_size := 1  # cells across the canvas's brush (the wheel over it)
var _canvas_hover := Vector2i(-1, -1)  # the cell under the pointer
var bench_views: Array[Dictionary] = []  # each {panel, icon, count}
var bench_outcomes: HFlowContainer
var palette_views: Array[Dictionary] = []  # each {panel, icon, count}
var craft_button: Button
var clear_button: Button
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
	title.text = "Craft: pick up a material, draw a tool with it"
	box.add_child(title)
	var kinds := Label.new()
	kinds.theme_type_variation = "SmallLabel"
	kinds.text = "Pickaxe, shovel, axe, hammer, sword, 3 trowels, brush"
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
	canvas_view.mouse_exited.connect(func() -> void:
		_canvas_hover = Vector2i(-1, -1)
		canvas_view.queue_redraw())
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
	craft_button = Button.new()
	craft_button.text = "Craft"
	craft_button.pressed.connect(func() -> void:
		if inventory.canvas_tool.is_empty():
			craft_now()
		else:
			take_tool_back())
	buttons.add_child(craft_button)
	clear_button = Button.new()
	clear_button.text = "Rub out all"
	clear_button.pressed.connect(clear_canvas)
	buttons.add_child(clear_button)
	return box

func _make_slots() -> Control:
	var box := VBoxContainer.new()
	box.add_theme_constant_override("separation", 8)
	var title := Label.new()
	title.text = "Inventory (right click a material: build and paint with it)"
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
	box.add_child(_make_palette())
	box.add_child(_make_bench())
	return box

## The paint palette: a swatch a paint (inventory.gd paints).
func _make_palette() -> Control:
	var box := VBoxContainer.new()
	box.add_theme_constant_override("separation", 4)
	var title := Label.new()
	title.text = "Paints (pick one up to paint on the canvas; right click: the brush's)"
	title.theme_type_variation = "SmallLabel"
	title.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	var top := HBoxContainer.new()
	top.add_child(title)
	var sort := Button.new()
	sort.text = "Sort"
	sort.add_theme_font_size_override("font_size", 11)
	sort.tooltip_text = "Sort the paints by color (greys last)"
	sort.pressed.connect(sort_palette)
	top.add_child(sort)
	box.add_child(top)
	var grid := GridContainer.new()
	grid.columns = Inventory.PALETTE
	grid.add_theme_constant_override("h_separation", 2)
	box.add_child(grid)
	for i in Inventory.PALETTE:
		var panel := _slot_panel()
		panel.custom_minimum_size = Vector2(SLOT * 0.62, SLOT * 0.62)
		(panel.get_child(0) as Control).custom_minimum_size = Vector2(20, 20)
		(panel.get_child(1) as Label).add_theme_font_size_override("font_size", 10)
		grid.add_child(panel)
		var index := i
		panel.gui_input.connect(func(event: InputEvent) -> void:
			if event is InputEventMouseButton and event.pressed:
				if event.button_index == MOUSE_BUTTON_LEFT:
					click_palette(index)
				elif event.button_index == MOUSE_BUTTON_RIGHT:
					var paint := int(inventory.paints[index].get("material", -1))
					if paint >= 0:
						inventory.build_material = paint
						refresh()
				panel.accept_event())
		palette_views.append({"panel": panel, "icon": panel.get_child(0), "count": panel.get_child(1)})
	return box

## The palette's paints in order of hue (greys after, light to dark),
## the same colors merged, the gaps at the end.
func sort_palette() -> void:
	var by_color := {}
	for swatch in inventory.paints:
		if not swatch.is_empty():
			by_color[int(swatch.material)] = int(by_color.get(int(swatch.material), 0)) + int(swatch.count)
	var order := by_color.keys()
	var rank := func(m: int) -> float:
		var c := Workbench.color_of(m)
		return (2.0 - c.v) if c.s < 0.18 else c.h + c.v * 0.001 - 1.0
	order.sort_custom(func(a: int, b: int) -> bool: return rank.call(a) < rank.call(b))
	var i := 0
	var over := {}
	for m in order:
		var left: int = by_color[m]
		while left > 0 and i < Inventory.PALETTE:
			var put := mini(left, Inventory.STACK)
			inventory.paints[i] = {"material": m, "count": put}
			left -= put
			i += 1
		if left > 0:
			over[m] = left
	while i < Inventory.PALETTE:
		inventory.paints[i] = {}
		i += 1
	for m in over:
		inventory.add_material(m, float(over[m]))  # (no room left: into the slots)
	inventory.changed.emit()
	refresh()

## A click on the palette's swatch p_index (as on a slot; only paint goes there).
func click_palette(p_index: int) -> void:
	if not held.is_empty() and not Inventory.is_paint(int(held.get("material", -1))):
		world._notify("Only paint goes in the palette")
		return
	_click(inventory.paints, p_index)

## The workbench: two slots, and a button for each thing they make.
func _make_bench() -> Control:
	var box := VBoxContainer.new()
	box.add_theme_constant_override("separation", 6)
	var title := Label.new()
	title.text = "Workbench: put materials in, make something of them"
	box.add_child(title)
	var row := HBoxContainer.new()
	row.add_theme_constant_override("separation", 6)
	box.add_child(row)
	for i in Inventory.BENCH:
		var panel := _slot_panel()
		row.add_child(panel)
		var index := i
		panel.gui_input.connect(func(event: InputEvent) -> void:
			if event is InputEventMouseButton and event.pressed and event.button_index == MOUSE_BUTTON_LEFT:
				click_bench(index)
				panel.accept_event())
		bench_views.append({"panel": panel, "icon": panel.get_child(0), "count": panel.get_child(1)})
	var arrow := Label.new()
	arrow.text = "  makes:"
	row.add_child(arrow)
	bench_outcomes = HFlowContainer.new()
	bench_outcomes.custom_minimum_size = Vector2(SLOT * 5, SLOT)
	bench_outcomes.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	row.add_child(bench_outcomes)
	return box

## An empty slot's look: a panel, its icon and its count.
func _slot_panel() -> PanelContainer:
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
	return panel

func _make_slot(p_index: int) -> Control:
	var panel := _slot_panel()
	var icon: TextureRect = panel.get_child(0)
	var count: Label = panel.get_child(1)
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
	var drawing_with := int(held.get("material", -1))
	if drawing_with >= 0:
		brush_label.text = "Drawing with %s (%s m³ on the pointer), brush %d across (wheel)%s" % [world._material_label(drawing_with), Inventory.amount_text(held), brush_size,
			": paint coats what's drawn" if Workbench.is_color(drawing_with) else ""]
	else:
		brush_label.text = "Click a material's slot to pick it up and draw with it"
	held_view.visible = not held.is_empty()
	_show(held_icon, held_count, held)
	for i in palette_views.size():
		var swatch: Dictionary = palette_views[i]
		_show(swatch.icon, swatch.count, inventory.paints[i])
		(swatch.panel as Control).tooltip_text = describe(inventory.paints[i])
		(swatch.panel as Control).self_modulate = Color(0.7, 1.0, 0.75) if int(inventory.paints[i].get("material", -2)) == current_brush() else Color.WHITE
	_refresh_bench()
	var locked := not inventory.canvas_tool.is_empty()
	craft_button.text = "Take it back" if locked else "Craft"
	clear_button.text = "Rub off the paint" if locked else "Rub out all"
	if locked:
		_show_choices({}, "")
		var tool_name := str(SurvivalTools.TOOLS.get(str(inventory.canvas_tool.item), {}).get("name", "tool")).to_lower()
		judged_label.text = "Your %s, to paint: pick up a paint and draw over it (right button: a coat off). Take it back when it's done." % tool_name
		if drawing_with < 0:
			brush_label.text = "Pick up a paint (the palette) to paint the %s" % tool_name
		canvas_view.queue_redraw()
		return
	var judged := Crafting.judge(inventory.canvas, world.material_names)
	var chosen := Crafting.choice(judged, inventory.craft_kind)
	_show_choices(judged, str(chosen.kind))
	var item := Crafting.make_item(chosen, world.material_names)
	if item.is_empty():
		judged_label.text = "Doesn't look like a tool yet." if _cells() > 0 else "Draw a tool here (pick up a material; left button: draw, right: rub out)."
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
		return "%s, %s m³" % [world._material_label(int(p_slot.material)), Inventory.amount_text(p_slot)]
	if not p_slot.has("item"):
		return ""
	if p_slot.item == "thing":
		return "%s (picked up)
In hand: right button takes it out to carry, Q throws it" % str(p_slot.get("name", "Thing"))
	if SurvivalTools.STACKING.has(str(p_slot.item)):
		return "%s x%d: %s" % [SurvivalTools.STACKING[p_slot.item].name, int(p_slot.get("count", 1)), SurvivalTools.STACKING[p_slot.item].get("use", "")]
	if p_slot.item == "brush":
		var brush_tool: Dictionary = SurvivalTools.of_slot(p_slot)
		return "Brush: left button paints the chosen paint or material over the ground (a coat: what's under it stays) or onto a creature, up to %.1f across; right button picks up the paint it's on, if you have some" % brush_tool.max_radius
	if p_slot.item == "queschig_hoog":
		return "Queschig hoog: left button draws the chosen material out of the ground (as a snake hook), right button ties a tether to a creature or object (hold: reel it in; again on nothing: let go)"
	var tool: Dictionary = SurvivalTools.of_slot(p_slot)
	var action: String = tool.get("right", "build")
	var text := "%s: dig size up to %.1f, damage %.1f, right button %s\nDigs soil %.1f, wood %.1f, rock %.1f" % [
		tool.name, tool.max_radius, tool.damage, "blocks" if action == "block" else SurvivalTools.RIGHT_NAMES.get(action, action) + (" the chosen material" if action in ["build", "brick"] else ""),
		tool.power.get("soil", 0.0), tool.power.get("wood", 0.0), tool.power.get("rock", 0.0)]
	if p_slot.has("head"):
		text += "\n%s head, %s handle" % [world._material_label(int(p_slot.head)), world._material_label(int(p_slot.handle))]
	if tool.has("brick"):
		text += "\nLays %ss %d voxels a unit, of the chosen material; which way they lie goes by which way you face" % [str(tool.brick), int(tool.get("unit", 4))]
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
	p_count.text = Inventory.amount_text(p_slot)

# --- Slots ---------------------------------------------------------------------------

## A click on slot p_index: pick up, put down, add to, or swap.
func click_slot(p_index: int) -> void:
	_click(inventory.slots, p_index)

## A click on the workbench's slot p_index (as on any slot).
func click_bench(p_index: int) -> void:
	_click(inventory.bench, p_index)

func _click(p_list: Array[Dictionary], p_index: int) -> void:
	var slot: Dictionary = p_list[p_index]
	if held.is_empty():
		held = slot
		p_list[p_index] = {}
	elif slot.is_empty():
		p_list[p_index] = held
		held = {}
	elif _same_stack(slot, held):
		var most := Inventory.STACK if slot.has("material") else Inventory.stack_of(str(slot.item))
		var put := mini(int(held.count), most - int(slot.count))
		slot.count = int(slot.count) + put
		held.count = int(held.count) - put
		if int(held.count) <= 0:
			held = {}
	else:
		p_list[p_index] = held
		held = slot
	inventory.changed.emit()

## Whether two slots are stacks of the same thing (a material, or a
## stacking item).
static func _same_stack(p_a: Dictionary, p_b: Dictionary) -> bool:
	if p_a.has("material"):
		return p_a.material == p_b.get("material", -2)
	return p_a.has("count") and p_b.has("count") and p_a.get("item", "") == p_b.get("item", "-")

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
	elif held.has("count"):
		var left := inventory.add_items(str(held.item), int(held.count))
		if left > 0:
			held.count = left  # (no room for it all: the rest kept on the pointer)
		else:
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
		var coat := inventory.canvas_paint[i]
		if coat >= 0:
			# (a coat of paint: its color over the cell, a little of the
			# cell showing through at its edge)
			canvas_view.draw_rect(rect.grow(-1.5), Workbench.color_of(coat))
	var line := Color(1, 1, 1, 0.08)
	for k in n + 1:
		canvas_view.draw_line(Vector2(k * CELL, 0), Vector2(k * CELL, n * CELL), line)
		canvas_view.draw_line(Vector2(0, k * CELL), Vector2(n * CELL, k * CELL), line)
	if _canvas_hover.x >= 0:
		# The brush: the cells it covers.
		var cells := _brush_cells(_canvas_hover)
		var lo := Vector2i(n, n)
		var hi := Vector2i(-1, -1)
		for c in cells:
			lo = lo.min(Vector2i(c % n, c / n))
			hi = hi.max(Vector2i(c % n, c / n))
		if hi.x >= 0:
			var drawing_with := int(held.get("material", -1))
			var tint := Color(1, 1, 1, 0.8) if drawing_with >= 0 else Color(1, 1, 1, 0.35)
			canvas_view.draw_rect(Rect2(Vector2(lo) * CELL, Vector2(hi - lo + Vector2i.ONE) * CELL), tint, false, 2.0)

func _canvas_input(event: InputEvent) -> void:
	if event is InputEventMouseButton:
		if event.pressed and event.button_index in [MOUSE_BUTTON_WHEEL_UP, MOUSE_BUTTON_WHEEL_DOWN]:
			# The wheel: the brush's size.
			brush_size = clampi(brush_size + (1 if event.button_index == MOUSE_BUTTON_WHEEL_UP else -1), 1, BRUSH_MOST)
			canvas_view.accept_event()
			refresh()
			return
		if event.pressed and event.button_index in [MOUSE_BUTTON_LEFT, MOUSE_BUTTON_RIGHT]:
			_drawing = 1 if event.button_index == MOUSE_BUTTON_LEFT else -1
			canvas_view.accept_event()  # (not a click outside: that throws out what's held)
			_canvas_at(event.position)
		elif not event.pressed:
			_drawing = 0
	elif event is InputEventMouseMotion:
		var cell := Vector2i((event.position / CELL).floor())
		if cell != _canvas_hover:
			_canvas_hover = cell if cell.x >= 0 and cell.y >= 0 and cell.x < Crafting.SIZE and cell.y < Crafting.SIZE else Vector2i(-1, -1)
			canvas_view.queue_redraw()
		if _drawing != 0:
			_canvas_at(event.position)

## The cells a brush brush_size across covers, at p_cell (canvas indices).
func _brush_cells(p_cell: Vector2i) -> PackedInt32Array:
	var out := PackedInt32Array()
	var from := p_cell - Vector2i.ONE * ((brush_size - 1) / 2)
	for y in brush_size:
		for x in brush_size:
			var c := from + Vector2i(x, y)
			if c.x >= 0 and c.y >= 0 and c.x < Crafting.SIZE and c.y < Crafting.SIZE:
				out.append(c.y * Crafting.SIZE + c.x)
	return out

func _canvas_at(p_position: Vector2) -> void:
	var cell := Vector2i((p_position / CELL).floor())
	if cell.x < 0 or cell.y < 0 or cell.x >= Crafting.SIZE or cell.y >= Crafting.SIZE:
		return
	if _drawing > 0 and SurvivalTools.TOOLS.has(str(held.get("item", ""))):
		put_tool_on_canvas()
		_drawing = 0
		refresh()
		return
	var locked := not inventory.canvas_tool.is_empty()
	for c in _brush_cells(cell):
		if _drawing > 0:
			if locked and held.has("material") and not Inventory.is_paint(int(held.material)):
				world._notify("Only paint goes on a finished tool")
				break
			if held.has("material"):
				if locked and inventory.canvas[c] < 0:
					continue  # (off the tool)
				if not draw_cell(c, int(held.material), locked):
					break
			else:
				if held.is_empty():
					world._notify("Pick up a material first (click its slot), then draw with it")
				break
		elif locked:
			_take_coat(c)
		else:
			rub_out(c)
	refresh()

## The tool on the pointer onto the canvas as it was drawn, to be painted
## (inventory.gd canvas_tool). The canvas has to be empty.
func put_tool_on_canvas() -> bool:
	if _cells() > 0 or not inventory.canvas_tool.is_empty():
		world._notify("Rub out the canvas first: a tool goes on an empty one")
		return false
	var slot := held
	var shape: Dictionary = slot.get("shape", {})
	if shape.is_empty():
		var names: PackedStringArray = world.material_names
		shape = Crafting.template_shape(str(slot.item), int(slot.get("head", names.find("stone"))), int(slot.get("handle", names.find("wood"))))
	var w := int(shape.get("w", 0))
	var h := int(shape.get("h", 0))
	if w <= 0 or w > Crafting.SIZE or h <= 0 or h > Crafting.SIZE:
		world._notify("It doesn't fit on the canvas")
		return false
	var at := Vector2i((Crafting.SIZE - w) / 2, (Crafting.SIZE - h) / 2)
	var cells: PackedInt32Array = shape.cells
	var paint: PackedInt32Array = shape.get("paint", PackedInt32Array())
	for y in h:
		for x in w:
			var c := (at.y + y) * Crafting.SIZE + at.x + x
			inventory.canvas[c] = cells[y * w + x]
			inventory.canvas_paint[c] = paint[y * w + x] if y * w + x < paint.size() else -1
	var kept := slot.duplicate(true)
	kept.shape = shape
	kept.at_x = at.x
	kept.at_y = at.y
	inventory.canvas_tool = kept
	held = {}
	inventory.changed.emit()
	return true

## The tool being painted off the canvas, with its paint: onto the pointer
## if it's free, else into the slots. Returns it ({}: none, or no room).
func take_tool_back() -> Dictionary:
	if inventory.canvas_tool.is_empty():
		return {}
	var item: Dictionary = inventory.canvas_tool.duplicate(true)
	var at := Vector2i(int(item.at_x), int(item.at_y))
	item.erase("at_x")
	item.erase("at_y")
	var shape: Dictionary = item.shape
	var w := int(shape.w)
	var paint := PackedInt32Array()
	paint.resize(w * int(shape.h))
	paint.fill(-1)
	var painted := false
	for y in int(shape.h):
		for x in w:
			var coat := inventory.canvas_paint[(at.y + y) * Crafting.SIZE + at.x + x]
			paint[y * w + x] = coat
			painted = painted or coat >= 0
	if painted:
		shape.paint = paint
	else:
		shape.erase("paint")
	if held.is_empty():
		held = item
	elif not inventory.add_slot(item):
		world._notify("No room for it: put down what's on the pointer")
		return {}
	inventory.canvas.fill(-1)
	inventory.canvas_paint.fill(-1)
	inventory.canvas_tool = {}
	inventory.changed.emit()
	refresh()
	return item

## Draws p_material into a cell: from the stack on the pointer (held),
## while it has that material; else from the slots. A paint over a drawn
## cell (not paint) coats it (PAINT_COST); anything else takes the cell
## (crafting.gd CELL_COST), its old material coming back first. False: not
## enough of it.
func draw_cell(p_cell: int, p_material: int, p_coat_only := false) -> bool:
	if p_material < 0:
		return false
	var coat := Workbench.is_color(p_material) and inventory.canvas[p_cell] >= 0 and (p_coat_only or not Workbench.is_color(inventory.canvas[p_cell]))
	if coat:
		if inventory.canvas_paint[p_cell] == p_material:
			return true
		if not _pay(p_material, PAINT_COST):
			return false
		_take_coat(p_cell)
		inventory.canvas_paint[p_cell] = p_material
		inventory.changed.emit()
		return true
	if inventory.canvas[p_cell] == p_material:
		return true
	if not _pay(p_material, Crafting.CELL_COST):
		return false
	rub_out(p_cell)
	inventory.canvas[p_cell] = p_material
	inventory.changed.emit()
	return true

## Takes p_cost of p_material: from the stack on the pointer if it's that,
## else from the slots. False (and a notice): not enough.
func _pay(p_material: int, p_cost: int) -> bool:
	if int(held.get("material", -1)) == p_material:
		if int(held.count) < p_cost:
			world._notify("Not enough %s on the pointer: a square takes %d" % [world._material_label(p_material), p_cost])
			return false
		held.count = int(held.count) - p_cost
		if int(held.count) <= 0:
			held = {}
		return true
	if inventory.count_of(p_material) < p_cost:
		world._notify("Not enough %s: a square takes %d" % [world._material_label(p_material), p_cost])
		return false
	inventory.take_material(p_material, p_cost)
	return true

## Gives back material (onto the stack on the pointer if it's that, else
## into the slots; what doesn't fit drops at your feet).
func _give_back(p_material: int, p_amount: int) -> void:
	if int(held.get("material", -1)) == p_material and int(held.count) + p_amount <= Inventory.STACK:
		held.count = int(held.count) + p_amount
		return
	var spill := inventory.add_material(p_material, float(p_amount))
	if spill > 0.0:
		world.drops.drop(world.player.global_position + Vector3.UP * world.player_height * 0.5, p_material, spill)

## A cell's coat of paint off, given back.
func _take_coat(p_cell: int) -> void:
	var coat := inventory.canvas_paint[p_cell]
	if coat >= 0:
		inventory.canvas_paint[p_cell] = -1
		_give_back(coat, PAINT_COST)

## Rubs out a cell (and its coat), giving them back.
func rub_out(p_cell: int) -> void:
	_take_coat(p_cell)
	var material := inventory.canvas[p_cell]
	if material < 0:
		return
	inventory.canvas[p_cell] = -1
	_give_back(material, Crafting.CELL_COST)
	inventory.changed.emit()

func clear_canvas() -> void:
	if not inventory.canvas_tool.is_empty():
		for i in inventory.canvas.size():
			_take_coat(i)
		inventory.changed.emit()
		refresh()
		return
	for i in inventory.canvas.size():
		if inventory.canvas[i] >= 0 or inventory.canvas_paint[i] >= 0:
			rub_out(i)
	refresh()

## Makes what the canvas looks like, if it looks like a tool and there's a
## slot for it: the canvas's material goes into it. Returns the item ({}: none).
func craft_now() -> Dictionary:
	var judged := Crafting.judge(inventory.canvas, world.material_names)
	var chosen := Crafting.choice(judged, inventory.craft_kind)
	var item := Crafting.make_item(chosen, world.material_names, inventory.canvas, inventory.canvas_paint)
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
	inventory.canvas_paint.fill(-1)
	inventory.craft_kind = ""
	inventory.changed.emit()
	var made := str(SurvivalTools.TOOLS[item.item].name).to_lower()
	world._notify("Made %s %s (%d%% good)" % ["an" if made[0] in "aeiou" else "a", made, roundi(item.quality * 100.0)])
	return item

# --- The workbench ---------------------------------------------------------------------

func _bench_material(p_index: int) -> int:
	return int(inventory.bench[p_index].get("material", -1))

func _refresh_bench() -> void:
	for i in bench_views.size():
		var view: Dictionary = bench_views[i]
		_show(view.icon, view.count, inventory.bench[i])
		(view.panel as Control).tooltip_text = describe(inventory.bench[i])
	for child in bench_outcomes.get_children():
		bench_outcomes.remove_child(child)
		child.queue_free()
	var outcomes := Workbench.outcomes(_bench_material(0), _bench_material(1), world.material_names)
	var items := inventory.bench.filter(func(b: Dictionary) -> bool: return b.has("item"))
	var others := inventory.bench.filter(func(b: Dictionary) -> bool: return not b.is_empty() and not b.has("item"))
	if items.size() == 1 and others.is_empty():
		outcomes = Workbench.item_outcomes(items[0], world.material_names)
	elif not items.is_empty():
		outcomes = []
	if outcomes.is_empty():
		var none := Label.new()
		none.theme_type_variation = "SmallLabel"
		none.text = "nothing" if not (inventory.bench[0].is_empty() and inventory.bench[1].is_empty()) else "(logs: planks; stone: cobblestone; most things: paint; a tool: taken apart)"
		bench_outcomes.add_child(none)
	for o: Dictionary in outcomes:
		var button := Button.new()
		button.text = str(o.label)
		button.add_theme_font_size_override("font_size", 12)
		button.tooltip_text = "Make it (one of each in the workbench for each); Shift: as many as there are"
		var outcome := o
		button.pressed.connect(func() -> void:
			make_at_bench(outcome, 10000 if Input.is_key_pressed(KEY_SHIFT) else 1))
		bench_outcomes.add_child(button)

## Makes p_outcome (workbench.gd outcomes()) up to p_times, taking one of
## each of its inputs from the workbench's slots each time. Returns how many
## times it made it.
func make_at_bench(p_outcome: Dictionary, p_times := 1) -> int:
	if p_outcome.has("gives"):
		return _take_apart(p_outcome, p_times)
	var made := 0
	while made < p_times:
		var have := true
		for m: int in p_outcome.takes:
			if inventory.bench.all(func(b: Dictionary) -> bool: return int(b.get("material", -1)) != m or int(b.count) <= 0):
				have = false
		if not have:
			break
		var room := true
		if str(p_outcome.item) != "":
			room = inventory.add_items(str(p_outcome.item), int(p_outcome.count)) == 0
		else:
			var spill := inventory.add_material(int(p_outcome.material), float(p_outcome.count))
			if spill > 0.0:
				world.drops.drop(world.player.global_position + Vector3.UP * world.player_height * 0.5, int(p_outcome.material), spill)
		for m: int in p_outcome.takes:
			for b in inventory.bench:
				if int(b.get("material", -1)) == m and int(b.count) > 0:
					b.count = int(b.count) - 1
					break
		for i in inventory.bench.size():
			if inventory.bench[i].has("count") and int(inventory.bench[i].count) <= 0:
				inventory.bench[i] = {}
		made += 1
		if not room:
			world._notify("No room for any more")
			break
	inventory.changed.emit()
	refresh()
	return made

## An item in the workbench taken apart (workbench.gd item_outcomes()): up
## to p_times of it (a stack), what it gives into the inventory (what
## doesn't fit dropped at your feet).
func _take_apart(p_outcome: Dictionary, p_times: int) -> int:
	var made := 0
	while made < p_times:
		var index := -1
		for i in inventory.bench.size():
			if str(inventory.bench[i].get("item", "")) == str(p_outcome.item):
				index = i
				break
		if index < 0:
			break
		var slot: Dictionary = inventory.bench[index]
		if int(slot.get("count", 1)) > 1:
			slot.count = int(slot.count) - 1
		else:
			inventory.bench[index] = {}
		for m: int in p_outcome.gives:
			var spill := inventory.add_material(m, float(p_outcome.gives[m]))
			if spill > 0.0:
				world.drops.drop(world.player.global_position + Vector3.UP * world.player_height * 0.5, m, spill)
		made += 1
	inventory.changed.emit()
	refresh()
	return made
