extends Control
## The on-screen interface over the 3D view, skinned from res://assets/ui/
## (ui_skin.gd; replace a PNG there to change how it looks):
##
## - crosshair (crosshair.png) in the middle;
## - a bar along the bottom: one slot (slot.png) each for the tool, the
##   material, brush radius and strength, symmetry, blocky mode, the
##   selection and undo / redo, with their icons (tool_*.png, stat_*.png);
## - top left, the status panel (panel.png): the current tool's hint, the
##   the connection's status (world.info_label);
## - top right, frames per second, your height (K / L) and, online, the players and traffic;
## - H shows every key (the help panel), Tab held the tool wheel
##   (radial_menu.gd), C the color picker (world.gd's color_panel, added here).
##
## Laid out for a 720-pixel-high window and scaled to the real one.

const Workbench := preload("res://scripts/world/workbench.gd")
const UiSkin := preload("res://scripts/ui/ui_skin.gd")
const RadialMenu := preload("res://scripts/ui/radial_menu.gd")
const Inventory := preload("res://scripts/world/inventory.gd")
const SurvivalTools := preload("res://scripts/world/survival_tools.gd")

const ICON := 32.0  # icon size in the bar, before scaling
const DESIGN_HEIGHT := 720.0

var world: Node  # world.gd

## The material slot was clicked (the color picker), and the help slot;
## on a touch screen, the tool slot (the wheel).
signal color_pressed
signal help_pressed
signal tool_pressed
## On a touch screen (touch_controls.gd): the bar along the top, out of the
## thumbs' way, without its keyboard captions.
var touch_mode := false
var bar: HBoxContainer
const TOUCH_BAR_SCALE := 0.8
var radial: RadialMenu
var help_panel: PanelContainer

var crosshair: TextureRect
var status_panel: PanelContainer
var status_icon: TextureRect
var corner: VBoxContainer
var fps_label: Label
var height_label: Label  # the player's height (K / L, Shift + wheel)
var network_panel: PanelContainer
var network_label: Label

## The bar's slots: name -> {icon: TextureRect, value: Label, caption: Label, panel}
var slots := {}
## Survival mode (world.survival): the hotbar instead of the bar, the
## inventory's first slots (inventory.gd), the one in hand lit; and the
## dig's size beside it.
var hotbar: HBoxContainer
var hotbar_slots: Array[Dictionary] = []  # each {panel, icon: TextureRect, count: Label}
var dig_size_label: Label
var paint_swatch: ColorRect  # the brush's paint (a brush in hand)
## Survival: the player's hit points (player_health.gd), over the hotbar,
## and the screen's red flash as they're hurt.
var health_row: HBoxContainer
var health_bar: ProgressBar
var health_label: Label
var hurt_flash: ColorRect
const STATUS_WIDTH := 560.0
var shown_status := ""
var white: ImageTexture  # the color swatch (tinted)

func _init(p_world: Node) -> void:
	name = "Hud"
	world = p_world
	mouse_filter = Control.MOUSE_FILTER_IGNORE
	theme = UiSkin.make_theme()
	var image := Image.create_empty(4, 4, false, Image.FORMAT_RGBA8)
	image.fill(Color.WHITE)
	white = ImageTexture.create_from_image(image)

	hurt_flash = ColorRect.new()
	hurt_flash.color = Color(0.8, 0.05, 0.02, 0.0)
	hurt_flash.mouse_filter = Control.MOUSE_FILTER_IGNORE
	hurt_flash.set_anchors_preset(Control.PRESET_FULL_RECT)
	add_child(hurt_flash)

	crosshair = TextureRect.new()
	crosshair.texture = UiSkin.texture("crosshair")
	crosshair.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	crosshair.mouse_filter = Control.MOUSE_FILTER_IGNORE
	add_child(crosshair)

	_make_status()
	_make_corner()
	_make_bar()
	_make_hotbar()
	_make_help()

	radial = RadialMenu.new()
	add_child(radial)

## The window changed: scale to it, and keep things in their corners.
func fit(p_window: Vector2) -> void:
	var s := clampf(p_window.y / DESIGN_HEIGHT, 0.6, 2.0)
	scale = Vector2(s, s)
	position = Vector2.ZERO
	size = p_window / s
	var cross := 32.0
	crosshair.size = Vector2(cross, cross)
	crosshair.position = size * 0.5 - crosshair.size * 0.5
	if bar != null and touch_mode:
		_place_bar.call_deferred()

## Each frame (world.gd's _sculpt): shows the world's state.
func refresh() -> void:
	if world.survival:
		_refresh_hotbar()
	else:
		_refresh_bar()
	fps_label.text = "%d FPS" % Engine.get_frames_per_second()
	height_label.text = "Height %s" % (("%.1f" % world.player_height) if world.player_height < 10.0 else str(roundi(world.player_height)))
	var online: String = world.network.hud_text() if not world.network.status.is_empty() else ""
	network_label.text = online
	network_panel.visible = not online.is_empty()
	update_status()

func _refresh_bar() -> void:
	var tool_name: String = world.TOOL_NAMES[world.tool]
	_set_slot("tool", UiSkin.texture(UiSkin.tool_icon(tool_name)), tool_name)

	var material := slots.material as Dictionary
	if world.block < world.material_names.size():
		var block_name: String = world.material_names[world.block]
		(material.icon as TextureRect).texture = world.block_icon(world.block)
		(material.icon as TextureRect).self_modulate = Color.WHITE
		(material.value as Label).text = block_name.capitalize()
	else:
		(material.icon as TextureRect).texture = white
		(material.icon as TextureRect).self_modulate = world.paint_color
		(material.value as Label).text = "Color"

	(slots.radius.value as Label).text = "%.1f" % world.brush_radius
	(slots.strength.value as Label).text = "%.1f" % world.brush_strength

	if not world.symmetry_on:
		_set_slot("symmetry", UiSkin.texture("stat_symmetry_off"), "Off")
	elif world.symmetry == world.Symmetry.MIRROR:
		_set_slot("symmetry", UiSkin.texture("stat_symmetry_mirror"), "Mirror")
	else:
		_set_slot("symmetry", UiSkin.texture("stat_symmetry_radial"), "Radial x%d" % world.radial_count)
	_dim("symmetry", not world.symmetry_on)

	var blocky: bool = world.terrain.blocky_size >= 2
	(slots.blocky.value as Label).text = "On" if blocky else "Off"
	_dim("blocky", not blocky)

	var selected: int = world.terrain.get_selected_count()
	(slots.selection.value as Label).text = str(selected)
	_dim("selection", selected == 0)

	(slots.undo.value as Label).text = "%d / %d" % [world.terrain.get_undo_count(), world.terrain.get_redo_count()]

	if touch_mode:
		bar.position.x = (size.x - bar.size.x * bar.scale.x) * 0.5  # (as its values change width)

func _refresh_hotbar() -> void:
	var inventory: Inventory = world.inventory
	for i in hotbar_slots.size():
		var shown := hotbar_slots[i]
		var slot: Dictionary = inventory.slots[i]
		var icon := shown.icon as TextureRect
		var material := int(slot.get("material", -1))
		if material >= 0 and material < world.material_names.size():
			icon.texture = world.block_icon(material)
			icon.self_modulate = Color.WHITE
		elif material >= 0:
			icon.texture = white
			icon.self_modulate = world.terrain.get_material_color(material)
		elif slot.has("item"):
			icon.texture = world.item_models.icon(slot)
			icon.self_modulate = Color.WHITE
		else:
			icon.texture = null
		(shown.count as Label).text = Inventory.amount_text(slot)
		var lit := i == inventory.selected
		(shown.panel as Control).modulate = Color.WHITE if lit else Color(1, 1, 1, 0.6)
		(shown.panel as Control).scale = Vector2.ONE * (1.12 if lit else 1.0)
	dig_size_label.text = ("Size %d of %d" % [int(world.brick_unit()), int(world.survival_tool().unit)]) if world.survival_tool().has("unit") else "Size %.1f" % world.survival_dig_radius()
	var brush_in_hand := str(world.survival_tool().get("left", "")) == "paint"
	var paint: int = world.survival_build_material() if brush_in_hand else -1
	paint_swatch.visible = brush_in_hand
	if brush_in_hand:
		paint_swatch.color = Color(0, 0, 0, 0) if paint < 0 else (Workbench.color_of(paint) if Workbench.is_color(paint) else world.terrain.get_material_color(paint))
		paint_swatch.color.a = 0.0 if paint < 0 else world.paint_opacity
		paint_swatch.tooltip_text = world._material_label(paint) if paint >= 0 else "No paint"
	var health = world.health
	health_bar.max_value = health.MAX_HP
	health_bar.value = health.hp
	health_label.text = "%d / %d" % [ceili(health.hp), int(health.MAX_HP)]

## Survival mode on or off: the hotbar, or the creative bar.
func set_survival(p_on: bool) -> void:
	bar.visible = not p_on
	hotbar.visible = p_on
	health_row.visible = p_on

func _make_hotbar() -> void:
	hotbar = HBoxContainer.new()
	hotbar.set_anchors_and_offsets_preset(Control.PRESET_CENTER_BOTTOM)
	hotbar.grow_horizontal = Control.GROW_DIRECTION_BOTH
	hotbar.grow_vertical = Control.GROW_DIRECTION_BEGIN
	hotbar.offset_bottom = -10
	hotbar.add_theme_constant_override("separation", 6)
	hotbar.mouse_filter = Control.MOUSE_FILTER_IGNORE
	hotbar.visible = false
	add_child(hotbar)
	for i in Inventory.HOTBAR:
		var panel := PanelContainer.new()
		panel.add_theme_stylebox_override("panel", UiSkin.box("slot", UiSkin.SLOT_MARGIN, 7.0))
		panel.mouse_filter = Control.MOUSE_FILTER_IGNORE
		panel.custom_minimum_size = Vector2(52, 52)
		panel.pivot_offset = Vector2(26, 52)  # (the one in hand grows upwards)
		hotbar.add_child(panel)
		var icon := _icon(null, 36.0)
		icon.texture_filter = CanvasItem.TEXTURE_FILTER_NEAREST
		panel.add_child(icon)
		var key := Label.new()
		key.theme_type_variation = "SmallLabel"
		key.text = str(i + 1)
		key.size_flags_horizontal = Control.SIZE_SHRINK_BEGIN
		key.size_flags_vertical = Control.SIZE_SHRINK_BEGIN
		panel.add_child(key)
		var count := Label.new()
		count.size_flags_horizontal = Control.SIZE_SHRINK_END
		count.size_flags_vertical = Control.SIZE_SHRINK_END
		count.add_theme_constant_override("outline_size", 4)
		count.add_theme_color_override("font_outline_color", Color.BLACK)
		panel.add_child(count)
		hotbar_slots.append({"panel": panel, "icon": icon, "count": count})
	health_row = HBoxContainer.new()
	health_row.set_anchors_and_offsets_preset(Control.PRESET_CENTER_BOTTOM)
	health_row.grow_horizontal = Control.GROW_DIRECTION_BOTH
	health_row.grow_vertical = Control.GROW_DIRECTION_BEGIN
	health_row.offset_bottom = -76
	health_row.mouse_filter = Control.MOUSE_FILTER_IGNORE
	health_row.visible = false
	health_row.add_theme_constant_override("separation", 8)
	add_child(health_row)
	var heart := Label.new()
	heart.text = "HP"
	heart.add_theme_constant_override("outline_size", 4)
	heart.add_theme_color_override("font_outline_color", Color.BLACK)
	health_row.add_child(heart)
	health_bar = ProgressBar.new()
	health_bar.custom_minimum_size = Vector2(240, 16)
	health_bar.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	health_bar.show_percentage = false
	health_bar.mouse_filter = Control.MOUSE_FILTER_IGNORE
	var back := StyleBoxFlat.new()
	back.bg_color = Color(0.1, 0.02, 0.02, 0.75)
	back.set_corner_radius_all(4)
	back.set_border_width_all(2)
	back.border_color = Color(0, 0, 0, 0.8)
	var fill := StyleBoxFlat.new()
	fill.bg_color = Color(0.86, 0.16, 0.12)
	fill.set_corner_radius_all(4)
	health_bar.add_theme_stylebox_override("background", back)
	health_bar.add_theme_stylebox_override("fill", fill)
	health_row.add_child(health_bar)
	health_label = Label.new()
	health_label.custom_minimum_size.x = 64
	health_label.add_theme_constant_override("outline_size", 4)
	health_label.add_theme_color_override("font_outline_color", Color.BLACK)
	health_row.add_child(health_label)
	var size_panel := PanelContainer.new()
	size_panel.add_theme_stylebox_override("panel", UiSkin.box("slot", UiSkin.SLOT_MARGIN, 7.0))
	size_panel.mouse_filter = Control.MOUSE_FILTER_IGNORE
	hotbar.add_child(size_panel)
	var column := VBoxContainer.new()
	column.add_theme_constant_override("separation", -2)
	size_panel.add_child(column)
	dig_size_label = Label.new()
	dig_size_label.custom_minimum_size.x = 64
	column.add_child(dig_size_label)
	paint_swatch = ColorRect.new()
	paint_swatch.custom_minimum_size = Vector2(64, 6)
	paint_swatch.mouse_filter = Control.MOUSE_FILTER_IGNORE
	paint_swatch.visible = false
	column.add_child(paint_swatch)
	var caption := Label.new()
	caption.theme_type_variation = "SmallLabel"
	caption.text = "Ctrl+wheel"
	column.add_child(caption)

## The status panel shows only while it has something to say.
func update_status() -> void:
	var info: Label = world.info_label
	status_panel.visible = not info.text.is_empty()
	if status_panel.visible and info.text != shown_status:
		# One line if it fits in STATUS_WIDTH, else wrapped to that.
		shown_status = info.text
		var width := info.get_theme_font("font").get_multiline_string_size(info.text, HORIZONTAL_ALIGNMENT_LEFT, -1,
				info.get_theme_font_size("font_size")).x
		info.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
		info.custom_minimum_size.x = minf(ceilf(width) + 2.0, STATUS_WIDTH)
		status_panel.reset_size()

func toggle_help() -> void:
	help_panel.visible = not help_panel.visible

func _process(_delta: float) -> void:
	update_status()  # (the connection sets it too)
	crosshair.visible = not radial.visible
	hurt_flash.color.a = world.health.flash * 0.35 if world.survival else 0.0
	# Drawing mode (R): the crosshair is where the mouse is.
	var at := size * 0.5
	if world.drawing and Input.mouse_mode == Input.MOUSE_MODE_CONFINED_HIDDEN:
		at = get_local_mouse_position()
	crosshair.position = at - crosshair.size * 0.5


# --- Building it ----------------------------------------------------------------------

func _make_status() -> void:
	status_panel = PanelContainer.new()
	status_panel.position = Vector2(12, 10)
	status_panel.mouse_filter = Control.MOUSE_FILTER_IGNORE
	add_child(status_panel)
	var row := HBoxContainer.new()
	row.add_theme_constant_override("separation", 8)
	status_panel.add_child(row)
	status_icon = _icon(UiSkin.texture("stat_info"), 24.0)
	status_icon.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	row.add_child(status_icon)
	# The scene's Info label lives here now: the world and
	# the connection write their messages into it.
	var info: Label = world.info_label
	info.get_parent().remove_child(info)
	info.remove_theme_color_override("font_outline_color")
	info.remove_theme_constant_override("outline_size")
	info.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	row.add_child(info)
	status_panel.visible = false

func _make_corner() -> void:
	corner = VBoxContainer.new()
	corner.set_anchors_and_offsets_preset(Control.PRESET_TOP_RIGHT)
	corner.grow_horizontal = Control.GROW_DIRECTION_BEGIN
	corner.offset_right = -12
	corner.offset_top = 10
	corner.alignment = BoxContainer.ALIGNMENT_BEGIN
	corner.mouse_filter = Control.MOUSE_FILTER_IGNORE
	add_child(corner)
	var fps_panel := PanelContainer.new()
	fps_panel.size_flags_horizontal = Control.SIZE_SHRINK_END
	corner.add_child(fps_panel)
	var row := HBoxContainer.new()
	fps_panel.add_child(row)
	row.add_child(_icon(UiSkin.texture("stat_fps"), 22.0))
	fps_label = Label.new()
	row.add_child(fps_label)
	var height_panel := PanelContainer.new()
	height_panel.size_flags_horizontal = Control.SIZE_SHRINK_END
	height_panel.tooltip_text = "Your height in voxels (K / L, or Shift + wheel)"
	corner.add_child(height_panel)
	height_label = Label.new()
	height_panel.add_child(height_label)
	network_panel = PanelContainer.new()
	network_panel.size_flags_horizontal = Control.SIZE_SHRINK_END
	network_panel.visible = false
	corner.add_child(network_panel)
	var net_row := HBoxContainer.new()
	network_panel.add_child(net_row)
	var players := _icon(UiSkin.texture("stat_players"), 22.0)
	players.size_flags_vertical = Control.SIZE_SHRINK_BEGIN
	net_row.add_child(players)
	network_label = Label.new()
	network_label.theme_type_variation = "SmallLabel"
	network_label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	network_label.custom_minimum_size.x = 340
	net_row.add_child(network_label)

func _make_bar() -> void:
	bar = HBoxContainer.new()
	bar.set_anchors_and_offsets_preset(Control.PRESET_CENTER_BOTTOM)
	bar.grow_horizontal = Control.GROW_DIRECTION_BOTH
	bar.grow_vertical = Control.GROW_DIRECTION_BEGIN
	bar.offset_bottom = -10
	bar.add_theme_constant_override("separation", 6)
	bar.mouse_filter = Control.MOUSE_FILTER_IGNORE
	add_child(bar)
	_add_slot(bar, "tool", "tool_draw", "Tab: wheel", 96.0)
	_add_slot(bar, "material", "", "[ ]  C: color", 80.0)
	(slots.material.icon as TextureRect).texture_filter = CanvasItem.TEXTURE_FILTER_NEAREST
	_add_slot(bar, "radius", "stat_radius", "Wheel")
	_add_slot(bar, "strength", "stat_strength", "Ctrl+wheel")
	_add_slot(bar, "symmetry", "stat_symmetry_off", "E  Q  Z", 72.0)
	_add_slot(bar, "blocky", "stat_blocky", "B")
	_add_slot(bar, "selection", "stat_selection", "Backspace")
	_add_slot(bar, "undo", "stat_undo", "Ctrl+Z / Y")
	_add_slot(bar, "help", "stat_help", "H")
	(slots.help.value as Label).text = "Keys"
	_clickable("material", color_pressed)
	_clickable("help", help_pressed)
	_clickable("tool", tool_pressed)

## A slot that does something when clicked (with the mouse free).
func _clickable(p_name: String, p_signal: Signal) -> void:
	var panel := slots[p_name].panel as PanelContainer
	panel.mouse_filter = Control.MOUSE_FILTER_STOP
	panel.mouse_default_cursor_shape = Control.CURSOR_POINTING_HAND
	panel.gui_input.connect(func(event: InputEvent) -> void:
		if event is InputEventMouseButton and event.pressed and event.button_index == MOUSE_BUTTON_LEFT:
			p_signal.emit()
			panel.accept_event())

## Touch screen layout on or off (see touch_mode).
func set_touch_mode(p_on: bool) -> void:
	touch_mode = p_on
	for slot in slots.values():
		(slot.caption as Label).visible = not p_on
	(slots.help.panel as Control).visible = not p_on  # (the key list)
	radial.hints = [] if p_on else radial.hints  # (no keys to show)
	bar.scale = Vector2.ONE * (TOUCH_BAR_SCALE if p_on else 1.0)
	if p_on:
		bar.set_anchors_and_offsets_preset(Control.PRESET_CENTER_TOP)
		bar.grow_vertical = Control.GROW_DIRECTION_END
		bar.offset_top = 6
	else:
		bar.set_anchors_and_offsets_preset(Control.PRESET_CENTER_BOTTOM)
		bar.grow_vertical = Control.GROW_DIRECTION_BEGIN
		bar.offset_bottom = -10
	bar.grow_horizontal = Control.GROW_DIRECTION_BOTH
	_place_bar.call_deferred()

## Keeps the (scaled) bar centred: anchors centre it at full size.
func _place_bar() -> void:
	bar.reset_size()
	var width := bar.size.x * bar.scale.x
	bar.position.x = (size.x - width) * 0.5
	if touch_mode:
		bar.position.y = 6.0
		status_panel.position = Vector2(12, 6.0 + bar.size.y * bar.scale.y + 8.0)
	else:
		status_panel.position = Vector2(12, 10)

## Whether a point (in the HUD's viewport) is on one of its panels.
func has_point(p_point: Vector2) -> bool:
	var parts: Array = [status_panel, help_panel, world.color_panel, world.brush_panel, world.inventory_screen]
	parts.append_array(corner.get_children())
	for slot in slots.values():
		parts.append(slot.panel)
	for part in parts:
		var control := part as Control
		if control != null and control.is_visible_in_tree() and control.get_global_rect().has_point(p_point):
			return true
	return false

## p_width: the text's room, so the bar doesn't shift as values change.
func _add_slot(p_bar: HBoxContainer, p_name: String, p_icon: String, p_caption: String, p_width := 0.0) -> void:
	var panel := PanelContainer.new()
	panel.add_theme_stylebox_override("panel", UiSkin.box("slot", UiSkin.SLOT_MARGIN, 7.0))
	panel.mouse_filter = Control.MOUSE_FILTER_IGNORE
	p_bar.add_child(panel)
	var row := HBoxContainer.new()
	row.add_theme_constant_override("separation", 6)
	panel.add_child(row)
	var icon := _icon(UiSkin.texture(p_icon) if not p_icon.is_empty() else white, ICON)
	icon.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	row.add_child(icon)
	var column := VBoxContainer.new()
	column.custom_minimum_size.x = p_width
	column.add_theme_constant_override("separation", -2)
	row.add_child(column)
	var value := Label.new()
	column.add_child(value)
	var caption := Label.new()
	caption.theme_type_variation = "SmallLabel"
	caption.text = p_caption
	column.add_child(caption)
	slots[p_name] = {"panel": panel, "icon": icon, "value": value, "caption": caption}

func _set_slot(p_name: String, p_icon: Texture2D, p_value: String) -> void:
	var slot := slots[p_name] as Dictionary
	(slot.icon as TextureRect).texture = p_icon
	(slot.value as Label).text = p_value

func _dim(p_name: String, p_off: bool) -> void:
	(slots[p_name].panel as Control).modulate = Color(1, 1, 1, 0.55) if p_off else Color.WHITE

func _icon(p_texture: Texture2D, p_size: float) -> TextureRect:
	var icon := TextureRect.new()
	icon.texture = p_texture
	icon.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	icon.stretch_mode = TextureRect.STRETCH_KEEP_ASPECT_CENTERED
	icon.custom_minimum_size = Vector2(p_size, p_size)
	icon.mouse_filter = Control.MOUSE_FILTER_IGNORE
	return icon

const HELP := [
	["Tools", ""],
	["Tab (hold)", "Tool wheel: point at a tool, let go to pick it (holding with the physics gun: turn it with the mouse)"],
	["U (physics gun)", "A frozen creature (RMB freezes it) to its rest pose (T-pose), and back"],
	["1 - 0", "Draw / Inflate / Clay strips / Layer, Smooth / Pinch, Flatten, Grab / Rotate / Scale, Snake hook, Paint / Clone / Paint fill, Select (paint / fill / geometry / box), Extrude / Transform, Physics gun, Geometry / Box (Shift: cut)"],
	["LMB / RMB", "Sculpt / carve (Inflate, Pinch, Layer, Clay strips: the opposite)"],
	["Alt + LMB", "Any brush the other way (Draw carves, Smooth sharpens, Flatten pushes away...)"],
	["Shift + click", "A straight stroke from where the last ended (Grab: pulls that spot to here)"],
	["Ctrl + click", "Clone: where to copy from"],
	["N", "Brush settings: falloff, sphere / cube, blocky, Flatten's plane and mode, Layer height, lazy mouse; and Delete all objects"],
	["Wheel", "Brush radius (Ctrl: strength, Shift: your size)"],
	["Enter / Backspace", "Confirm (Shift+Enter: cut out) / clear the selection or points"],
	["T", "Transform: move / rotate / scale"],
	["Material", ""],
	["[  ]", "Previous / next material (the last is Color)"],
	["Middle click", "Pick the material or color under the crosshair (the ground or an object)"],
	["C", "Color picker, opacity and scatter (speckles the paint; the brush strength sets the edge's hardness)"],
	["Paint fill (6 x3)", "Click: paints the surface colored like it there (strength: how alike the colors it takes in)"],
	["Symmetry", ""],
	["E / Q", "Symmetry axis along the view (on an object: fixed to it, along where a creature faces) / remove it"],
	["Shift+E", "Mirror symmetry on an object: the half you're looking from mirrored onto the other (once)"],
	["Transform (8)", "Click an object or creature to move or turn it (no selection needed); Ctrl+Z undoes"],
	["Z,  + / -", "Mirror or radial, radial count"],
	["Selection", ""],
	["P", "Selection to a physics object (selected objects: back to ground)"],
	["Select tools on an object", "Select it (RMB: let it go); not with ground"],
	["Ctrl+C / Ctrl+V", "Copy / paste the selection, or the selected objects (pasted at the crosshair)"],
	["Ctrl+P / Ctrl+O", "Export the selection or selected object (a density shape, or a .glb model for Blender) / import a shape or .glb model (Ctrl+Shift+O: import a shape to paste)"],
	["World", ""],
	["F / G / X", "Throw a ball / drop a creature / remove the one aimed at (Ctrl+Z brings it back)"],
	["Water (9 twice)", "LMB pours water within the brush radius, RMB takes it away; it runs downhill, pools, spills over rims"],
	["Shift+G", "Which creature G drops (frog, chiggin, doggle...)"],
	["B", "Blocky mode (its size: N)"],
	["J", "Shadows on / off (for painting)"],
	["I", "Flashlight on / off (lights where you aim)"],
	["F1", "Hide / show everything on screen but the world (for screenshots)"],
	["F2", "Render distance: full, 1/2, 1/4, 1/8"],
	["R", "Drawing mode: the camera holds still and the mouse moves the crosshair, to sculpt with"],
	["Ctrl+Z / Ctrl+Y", "Undo / redo (Ctrl+Shift+Z too)"],
	["K / L", "Grow / shrink"],
	["V", "Walk / freecam / orbit cam (WASD, Space / Shift: up / down; orbit: Alt+wheel zooms)"],
	["Shift+RMB (hold)", "Hoist: hold on to the ground and swing up by looking at it (wheel: reach)"],
	["\\", "Respawn"],
	["H", "This list"],
]

func _make_help() -> void:
	help_panel = PanelContainer.new()
	help_panel.set_anchors_and_offsets_preset(Control.PRESET_CENTER)
	help_panel.grow_horizontal = Control.GROW_DIRECTION_BOTH
	help_panel.grow_vertical = Control.GROW_DIRECTION_BOTH
	help_panel.mouse_filter = Control.MOUSE_FILTER_IGNORE
	help_panel.visible = false
	add_child(help_panel)
	var grid := GridContainer.new()
	grid.columns = 2
	grid.add_theme_constant_override("h_separation", 16)
	help_panel.add_child(grid)
	for row in HELP:
		var key := Label.new()
		key.text = row[0]
		var what := Label.new()
		what.text = row[1]
		if row[1].is_empty():
			key.add_theme_color_override("font_color", Color(1.0, 0.86, 0.47))  # a heading
		else:
			key.theme_type_variation = "SmallLabel"
			what.theme_type_variation = "SmallLabel"
			what.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
			what.custom_minimum_size.x = 460
		grid.add_child(key)
		grid.add_child(what)
