extends PanelContainer
## Settings (N), on two tabs. Brush: how every brush is shaped, and
## Flatten's, Layer's and the stroke's own settings, kept between sessions
## (world.gd, save_brush_settings()). Graphics: graphics.gd's (render
## distance, levels of detail, shadows...), this computer's.
##
##   Falloff     how a brush fades towards its edge: smooth (Draw / Carve
##               build whole balls), linear, sharp, round, constant
##   Shape       sphere or cube (along the world's axes; an object's own)
##   Blocky      results snap to blocks this big (B turns it on and off)
##   Flatten     both ways, fill only (raise up to the plane) or scrape only
##               (cut down to it); to the face under the brush, a plane
##               facing the view, or one square to an axis
##   Layer       how high Layer raises the ground
##   Lazy mouse  the brush trails the crosshair on a string, for steady lines
##   Smooth wheel  the wheel eases the radius and strength
##   Freecam collides  flying bumps into things (to test collision)
##   Shape tool  which shape (cube, sphere, cylinder, cone, pyramid), how
##               it's turned, and whether it's hollow (how thick its shell)
##   Delete all objects (asks again: no undo)

const FALLOFFS := ["Smooth", "Linear", "Sharp", "Round", "Constant"]
const SHAPES := ["Sphere", "Cube"]
const BLOCKY := [0, 2, 3, 4, 6, 8]
const FLATTEN_MODES := ["Both ways", "Fill only (raise up to it)", "Scrape only (cut down to it)"]
const FLATTEN_PLANES := ["The face under the brush", "Facing the view", "Axis: x (a wall)", "Axis: y (a floor)", "Axis: z (a wall)"]

var world: Node  # world.gd
var updating := false
var falloff: OptionButton
var shape: OptionButton
var blocky: OptionButton
var flatten_mode: OptionButton
var flatten_plane: OptionButton
var layer_height: HSlider
var layer_label: Label
var lazy: HSlider
var lazy_label: Label
var smooth_wheel: CheckBox
var fly_collides: CheckBox
var shape_with_material: CheckBox
var keep_materials: CheckBox
var shape_kind: OptionButton
var shape_turn: Array[HSlider] = []
var shape_turn_labels: Array[Label] = []
var shape_hollow: CheckBox
var shape_thickness: HSlider
var shape_thickness_label: Label
const DELETE_ALL_TEXT := "Delete all objects (balls, creatures, pieces)"
var delete_all: Button
var delete_armed := false


func _init(p_world: Node) -> void:
	world = p_world
	name = "BrushPanel"
	visible = false
	var outer := VBoxContainer.new()
	add_child(outer)
	var title := Label.new()
	title.text = "Settings (N closes)"
	outer.add_child(title)
	var tabs := TabContainer.new()
	tabs.focus_mode = Control.FOCUS_NONE
	tabs.get_tab_bar().focus_mode = Control.FOCUS_NONE
	outer.add_child(tabs)
	tabs.tab_changed.connect(func(_i: int) -> void: _place.call_deferred())
	var box := VBoxContainer.new()
	box.name = "Brush"
	tabs.add_child(box)
	var graphics_box := VBoxContainer.new()
	graphics_box.name = "Graphics"
	tabs.add_child(graphics_box)
	_build_graphics(graphics_box)
	falloff = _options(box, "Falloff", FALLOFFS, func(i: int) -> void: world.terrain.brush_falloff = i)
	shape = _options(box, "Shape", SHAPES, func(i: int) -> void:
		world.terrain.brush_shape = i
		world.update_brush_preview_shape())
	var blocky_names := []
	for size in BLOCKY:
		blocky_names.append("Off" if size == 0 else "%d voxels" % size)
	blocky = _options(box, "Blocky (B)", blocky_names, func(i: int) -> void:
		world.terrain.blocky_size = BLOCKY[i]
		if BLOCKY[i] >= 2:
			world.blocky_size_on = BLOCKY[i])
	flatten_mode = _options(box, "Flatten", FLATTEN_MODES, func(i: int) -> void: world.terrain.flatten_mode = i)
	flatten_plane = _options(box, "Flatten to", FLATTEN_PLANES, func(i: int) -> void: world.flatten_plane = i)
	layer_label = Label.new()
	box.add_child(layer_label)
	layer_height = _slider(box, 0.5, 7.5, 0.5, func(v: float) -> void:
		world.terrain.brush_layer_height = v
		layer_label.text = "Layer height: %.1f" % v)
	lazy_label = Label.new()
	box.add_child(lazy_label)
	lazy = _slider(box, 0.0, 1.0, 0.05, func(v: float) -> void:
		world.lazy_mouse = v
		lazy_label.text = "Lazy mouse: %s" % ("off" if v <= 0.0 else "%d%%" % roundi(v * 100.0)))
	smooth_wheel = CheckBox.new()
	smooth_wheel.text = "Smooth wheel (eases radius and strength)"
	smooth_wheel.focus_mode = Control.FOCUS_NONE
	smooth_wheel.toggled.connect(func(on: bool) -> void:
		if not updating:
			world.smooth_wheel = on
			world.save_brush_settings())
	box.add_child(smooth_wheel)
	fly_collides = CheckBox.new()
	fly_collides.text = "Freecam collides (fly into the ground to test it)"
	fly_collides.focus_mode = Control.FOCUS_NONE
	fly_collides.toggled.connect(func(on: bool) -> void:
		if not updating:
			world.set_fly_collides(on)
			world.save_brush_settings())
	box.add_child(fly_collides)
	shape_with_material = CheckBox.new()
	shape_with_material.text = "Shaping brushes use the material slot"
	shape_with_material.tooltip_text = "Smooth, flatten, inflate, pinch, layer, grab, snake hook and rotate build with the selected material, like Draw, instead of stretching the ground's own."
	shape_with_material.focus_mode = Control.FOCUS_NONE
	shape_with_material.toggled.connect(func(on: bool) -> void:
		if not updating:
			world.terrain.brush_shape_with_material = on
			world.save_brush_settings())
	box.add_child(shape_with_material)
	keep_materials = CheckBox.new()
	keep_materials.text = "Keep existing materials (add only onto air)"
	keep_materials.tooltip_text = "Brushes that add material leave ground that is already there its own material: draw leaves over a tree and its logs stay logs."
	keep_materials.focus_mode = Control.FOCUS_NONE
	keep_materials.toggled.connect(func(on: bool) -> void:
		if not updating:
			world.terrain.brush_keep_materials = on
			world.save_brush_settings())
	box.add_child(keep_materials)
	box.add_child(HSeparator.new())
	shape_kind = _options(box, "Shape tool", world.SHAPE_KINDS, func(i: int) -> void: world.shape_kind = i)
	var turn_row := HBoxContainer.new()
	box.add_child(turn_row)
	for axis in 3:
		var holder := VBoxContainer.new()
		holder.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		turn_row.add_child(holder)
		var label := Label.new()
		holder.add_child(label)
		shape_turn_labels.append(label)
		var slider := HSlider.new()
		slider.min_value = -180.0
		slider.max_value = 180.0
		slider.step = 5.0
		slider.focus_mode = Control.FOCUS_NONE
		slider.value_changed.connect(func(v: float) -> void:
			world.shape_rotation[axis] = v
			_show_turn(axis)
			if not updating:
				world.save_brush_settings())
		holder.add_child(slider)
		shape_turn.append(slider)
	var hollow_row := HBoxContainer.new()
	box.add_child(hollow_row)
	shape_hollow = CheckBox.new()
	shape_hollow.text = "Hollow"
	shape_hollow.focus_mode = Control.FOCUS_NONE
	shape_hollow.toggled.connect(func(on: bool) -> void:
		world.shape_hollow = on
		shape_thickness.editable = on
		if not updating:
			world.save_brush_settings())
	hollow_row.add_child(shape_hollow)
	shape_thickness_label = Label.new()
	shape_thickness_label.custom_minimum_size.x = 96
	hollow_row.add_child(shape_thickness_label)
	shape_thickness = HSlider.new()
	shape_thickness.min_value = 1.0
	shape_thickness.max_value = 32.0
	shape_thickness.step = 1.0
	shape_thickness.focus_mode = Control.FOCUS_NONE
	shape_thickness.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	shape_thickness.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	shape_thickness.value_changed.connect(func(v: float) -> void:
		world.shape_thickness = v
		shape_thickness_label.text = "Thickness: %d" % roundi(v)
		if not updating:
			world.save_brush_settings())
	hollow_row.add_child(shape_thickness)
	var keys := Label.new()
	keys.text = "Alt: any brush the other way.  Shift + click: a straight\nstroke from where the last ended (grab: pulls it here)."
	keys.modulate = Color(1, 1, 1, 0.7)
	box.add_child(keys)
	box.add_child(HSeparator.new())
	# Asks again first: there's no undo for it.
	delete_all = Button.new()
	delete_all.focus_mode = Control.FOCUS_NONE
	delete_all.text = DELETE_ALL_TEXT
	delete_all.pressed.connect(func() -> void:
		if not delete_armed:
			delete_armed = true
			delete_all.text = "Click again: delete them all (no undo)"
			get_tree().create_timer(3.0).timeout.connect(func() -> void:
				delete_armed = false
				delete_all.text = DELETE_ALL_TEXT)
			return
		delete_armed = false
		var count: int = world.delete_all_objects()
		delete_all.text = "Deleted %d object%s" % [count, "" if count == 1 else "s"])
	box.add_child(delete_all)


# --- Graphics ----------------------------------------------------------------

const Graphics := preload("res://scripts/ui/graphics.gd")
var _graphics_setters: Array = []  # [key, setter(value)]


func _build_graphics(p_box: VBoxContainer) -> void:
	var grid := GridContainer.new()
	grid.columns = 2
	grid.add_theme_constant_override("h_separation", 12)
	p_box.add_child(grid)
	for entry in Graphics.SETTINGS:
		var label := Label.new()
		label.text = entry.label + (" *" if entry.get("on_open", false) else "")
		label.tooltip_text = entry.get("tip", "")
		label.mouse_filter = Control.MOUSE_FILTER_PASS
		grid.add_child(label)
		var holder := HBoxContainer.new()
		holder.custom_minimum_size.x = 280
		holder.tooltip_text = label.tooltip_text
		grid.add_child(holder)
		var key: String = entry.key
		var changed := func(v) -> void:
			if updating:
				return
			world.graphics[key] = v
			world.apply_graphics()
			Graphics.save_settings(world.graphics)
		match entry.kind:
			"float", "int":
				var slider := HSlider.new()
				slider.min_value = entry.min
				slider.max_value = entry.max
				slider.step = entry.step
				slider.focus_mode = Control.FOCUS_NONE
				slider.size_flags_horizontal = Control.SIZE_EXPAND_FILL
				slider.size_flags_vertical = Control.SIZE_SHRINK_CENTER
				var shown := Label.new()
				shown.custom_minimum_size.x = 60
				var is_int: bool = entry.kind == "int"
				var describe := func(v: float) -> String:
					if key == "max_fps" and v <= 0.0:
						return "none"
					return str(int(v)) if is_int or v == roundf(v) else "%.2f" % v
				slider.value_changed.connect(func(v: float) -> void:
					shown.text = describe.call(v)
					changed.call(int(v) if is_int else v))
				holder.add_child(slider)
				holder.add_child(shown)
				_graphics_setters.append([key, func(v) -> void:
					slider.set_value_no_signal(float(v))
					shown.text = describe.call(float(v))])
			"bool":
				var check := CheckBox.new()
				check.text = "On"
				check.focus_mode = Control.FOCUS_NONE
				check.toggled.connect(func(on: bool) -> void: changed.call(on))
				holder.add_child(check)
				_graphics_setters.append([key, func(v) -> void: check.set_pressed_no_signal(bool(v))])
			"enum":
				var option := OptionButton.new()
				option.focus_mode = Control.FOCUS_NONE
				option.size_flags_horizontal = Control.SIZE_EXPAND_FILL
				for o in entry.options:
					option.add_item(o[0])
				option.item_selected.connect(func(i: int) -> void: changed.call(entry.options[i][1]))
				holder.add_child(option)
				_graphics_setters.append([key, func(v) -> void:
					for i in entry.options.size():
						if entry.options[i][1] == int(v):
							option.select(i)])
	var note := Label.new()
	note.text = "* Takes effect the next time a world opens."
	note.modulate = Color(1, 1, 1, 0.7)
	p_box.add_child(note)
	var reset := Button.new()
	reset.text = "Defaults"
	reset.focus_mode = Control.FOCUS_NONE
	reset.pressed.connect(func() -> void:
		world.graphics = Graphics.defaults()
		world.apply_graphics()
		Graphics.save_settings(world.graphics)
		refresh())
	p_box.add_child(reset)


func _options(p_box: VBoxContainer, p_label: String, p_items: Array, p_chosen: Callable) -> OptionButton:
	var row := HBoxContainer.new()
	p_box.add_child(row)
	var label := Label.new()
	label.text = p_label
	label.custom_minimum_size.x = 96
	row.add_child(label)
	var options := OptionButton.new()
	options.focus_mode = Control.FOCUS_NONE
	options.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	for item in p_items:
		options.add_item(item)
	options.item_selected.connect(func(i: int) -> void:
		if not updating:
			p_chosen.call(i)
			world.save_brush_settings())
	row.add_child(options)
	return options


func _slider(p_box: VBoxContainer, p_min: float, p_max: float, p_step: float, p_changed: Callable) -> HSlider:
	var slider := HSlider.new()
	slider.min_value = p_min
	slider.max_value = p_max
	slider.step = p_step
	slider.custom_minimum_size.x = 280
	slider.focus_mode = Control.FOCUS_NONE
	slider.value_changed.connect(func(v: float) -> void:
		p_changed.call(v)
		if not updating:
			world.save_brush_settings())
	p_box.add_child(slider)
	return slider


## Shows the settings as they are now (B, or a loaded file, may have changed them).
func refresh() -> void:
	updating = true
	var t: SculptTerrain = world.terrain
	falloff.select(t.brush_falloff)
	shape.select(t.brush_shape)
	var at := BLOCKY.find(t.blocky_size)
	blocky.select(at if at >= 0 else 1)
	flatten_mode.select(t.flatten_mode)
	flatten_plane.select(world.flatten_plane)
	layer_height.value = t.brush_layer_height
	layer_label.text = "Layer height: %.1f" % t.brush_layer_height
	lazy.value = world.lazy_mouse
	lazy_label.text = "Lazy mouse: %s" % ("off" if world.lazy_mouse <= 0.0 else "%d%%" % roundi(world.lazy_mouse * 100.0))
	smooth_wheel.button_pressed = world.smooth_wheel
	fly_collides.button_pressed = world.fly_collides
	shape_with_material.button_pressed = t.brush_shape_with_material
	keep_materials.button_pressed = t.brush_keep_materials
	shape_kind.select(world.shape_kind)
	for axis in 3:
		shape_turn[axis].value = world.shape_rotation[axis]
		_show_turn(axis)
	shape_hollow.button_pressed = world.shape_hollow
	shape_thickness.value = world.shape_thickness
	shape_thickness.editable = world.shape_hollow
	shape_thickness_label.text = "Thickness: %d" % roundi(world.shape_thickness)
	for pair in _graphics_setters:
		pair[1].call(world.graphics.get(pair[0], 0))
	updating = false
	_place()


func _show_turn(p_axis: int) -> void:
	shape_turn_labels[p_axis].text = "Turn %s: %d°" % ["xyz"[p_axis], roundi(world.shape_rotation[p_axis])]


## Sized to what it shows (the tabs differ) and kept on the right.
func _place() -> void:
	reset_size()
	var area: Vector2 = get_parent().size if get_parent() is Control else Vector2(1280, 720)
	position = Vector2(area.x - size.x - 12.0, 64.0)
