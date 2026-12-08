extends VBoxContainer
## The world menu's Orbits tab (main_menu.gd): the map of suns, planets and
## moons (orbit_map.gd) with buttons to add and remove them, and beside it
## the picked one's settings, in short pages (Body, Orbit, Looks, Light; and
## System: the tab's own rows, given with adopt_system) so it all fits
## without scrolling. Edits the extras in place: "orbit_bodies" (a
## list, orbits.gd) and "orbit_home" (the id of the world you stand on).
## Preview runs the system fast, as the game would (gravity included), to
## see what it does; the game always starts from the map as it's set.

const Orbits := preload("res://scripts/world/orbits.gd")
const OrbitMap := preload("res://scripts/menu/orbit_map.gd")
const WorldSettings := preload("res://scripts/menu/world_settings.gd")
const SkyMeshes := preload("res://scripts/world/sky_meshes.gd")
const SkyClouds := preload("res://scripts/world/sky_clouds.gd")

const PAGES := ["Body", "Orbit", "Looks", "Light", "System"]
## The settings beside the map: at least this wide; their labels this wide.
const PANEL_WIDTH := 500
const LABEL_WIDTH := 190
const PREVIEW_SPEEDS := [["x10", 10.0], ["x100", 100.0], ["x1000", 1000.0]]

var extras: Dictionary
var model := Orbits.new()
var map: OrbitMap
var pages: TabContainer  # the settings beside the map
var props: GridContainer  # the page rows are going into (_row)
var _grids := {}  # page name -> its GridContainer
var _heading: Label  # the picked body's name over the pages
var preview: CheckButton
var preview_speed: OptionButton
var _seen_settings := ""  # the extras' motion and spin as last read


## p_bar: a row to put the buttons in (the tab's top row), or none for their
## own row.
func setup(p_extras: Dictionary, p_bar: HBoxContainer = null) -> void:
	add_theme_constant_override("separation", 6)
	size_flags_vertical = Control.SIZE_EXPAND_FILL
	var bar := HBoxContainer.new()
	bar.add_theme_constant_override("separation", 8)
	bar.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	if p_bar != null:
		p_bar.add_child(bar)
		p_bar.move_child(bar, mini(1, p_bar.get_child_count() - 1))
	else:
		add_child(bar)
	_bar_button(bar, "Add sun", "A star: it gives light, and colors the sky while it's up.", _add.bind("star"))
	_bar_button(bar, "Add planet", "A planet round the picked body (or the first sun).", _add.bind("planet"))
	_bar_button(bar, "Add moon", "A moon round the picked body (or your world).", _add.bind("moon"))
	_bar_button(bar, "Remove", "The picked body (what orbits it orbits what it did).", _remove)
	_bar_button(bar, "You live here", "The picked body is the world you stand on: the sky is what's seen from it.", _make_home)
	_bar_button(bar, "Fit", "Zoom to show them all.", func() -> void: map.fit())
	var spacer := Control.new()
	spacer.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	bar.add_child(spacer)
	preview = CheckButton.new()
	preview.text = "Preview"
	preview.tooltip_text = "Runs the system fast to see what it does (with gravity, it may not stay as you set it). The game starts from the map as set."
	preview.toggled.connect(func(_on: bool) -> void: _rebuild_model())
	bar.add_child(preview)
	preview_speed = OptionButton.new()
	for sp in PREVIEW_SPEEDS:
		preview_speed.add_item(sp[0])
	preview_speed.select(1)
	bar.add_child(preview_speed)

	# The map (and its tilt under it) beside the picked one's settings.
	var split := HSplitContainer.new()
	split.size_flags_vertical = Control.SIZE_EXPAND_FILL
	add_child(split)
	var left := VBoxContainer.new()
	left.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	left.add_theme_constant_override("separation", 4)
	split.add_child(left)
	map = OrbitMap.new()
	map.custom_minimum_size = Vector2(240, 200)
	map.size_flags_vertical = Control.SIZE_EXPAND_FILL
	left.add_child(map)
	var view_row := HBoxContainer.new()
	view_row.add_theme_constant_override("separation", 8)
	left.add_child(view_row)
	var view_label := Label.new()
	view_label.text = "From above"
	view_label.theme_type_variation = "SmallLabel"
	view_row.add_child(view_label)
	var view := HSlider.new()
	view.min_value = 0.0
	view.max_value = 90.0
	view.step = 1.0
	view.scrollable = false
	view.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	view.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	view.tooltip_text = "Tilt the map to see orbits that are tilted off it (dragging moves a body within its own orbit)."
	view.value_changed.connect(func(v: float) -> void:
		map.view_tilt = deg_to_rad(v)
		map.queue_redraw())
	view_row.add_child(view)
	var view_end := Label.new()
	view_end.text = "from the side"
	view_end.theme_type_variation = "SmallLabel"
	view_row.add_child(view_end)
	map.picked.connect(func(_id: int) -> void: _build_props())
	map.moved.connect(func(_id: int) -> void:
		_rebuild_model()
		_build_props())

	var right := VBoxContainer.new()
	right.custom_minimum_size.x = PANEL_WIDTH
	right.add_theme_constant_override("separation", 4)
	split.add_child(right)
	_heading = Label.new()
	_heading.text_overrun_behavior = TextServer.OVERRUN_TRIM_ELLIPSIS
	right.add_child(_heading)
	pages = TabContainer.new()
	pages.size_flags_vertical = Control.SIZE_EXPAND_FILL
	right.add_child(pages)
	for page in PAGES:
		var scroll := ScrollContainer.new()
		scroll.name = page
		scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
		pages.add_child(scroll)
		var grid := GridContainer.new()
		grid.columns = 2
		grid.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		grid.add_theme_constant_override("h_separation", 12)
		grid.add_theme_constant_override("v_separation", 4)
		scroll.add_child(grid)
		_grids[page] = grid
	pages.set_tab_hidden(PAGES.find("System"), true)  # (till adopt_system)
	props = _grids.Body
	set_extras(p_extras)


## The tab's own rows (a two-column grid of label and control) as the System
## page: fitted to the narrower space.
func adopt_system(p_grid: GridContainer) -> void:
	var page: ScrollContainer = pages.get_node("System")
	page.remove_child(_grids.System)
	_grids.System.queue_free()
	p_grid.get_parent().remove_child(p_grid)
	page.add_child(p_grid)
	_grids.System = p_grid
	p_grid.add_theme_constant_override("h_separation", 12)
	p_grid.add_theme_constant_override("v_separation", 2)
	p_grid.child_entered_tree.connect(_fit_label)
	for child in p_grid.get_children():
		_fit_label(child)
	pages.set_tab_hidden(PAGES.find("System"), false)


func _fit_label(p_node: Node) -> void:
	if p_node is Label and p_node.get_index() % 2 == 0:
		(p_node as Label).custom_minimum_size.x = LABEL_WIDTH
		(p_node as Label).autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	elif p_node is Control:
		(p_node as Control).size_flags_vertical = Control.SIZE_SHRINK_CENTER
		# (a long choice is cut short rather than widening the page)
		for pick in p_node.find_children("*", "OptionButton", true, false):
			(pick as OptionButton).fit_to_longest_item = false
			(pick as OptionButton).clip_text = true
			(pick as OptionButton).size_flags_horizontal = Control.SIZE_EXPAND_FILL


## Another extras (Defaults, a template).
func set_extras(p_extras: Dictionary) -> void:
	extras = p_extras
	if not extras.get("orbit_bodies") is Array or (extras.orbit_bodies as Array).is_empty():
		extras["orbit_bodies"] = Orbits.default_bodies()
	if not extras.has("orbit_home"):
		extras["orbit_home"] = 2
	map.selected = 0
	_rebuild_model()
	map.fit()
	_build_props()


func _settings_key() -> String:
	return str([extras.get("orbit_motion", 0), extras.get("orbit_spin", 600.0), extras.get("orbit_home", 2)])


## The model from the settings again (back to the start).
func _rebuild_model() -> void:
	model.setup(extras)
	_seen_settings = _settings_key()
	map.show_editable(model, extras.orbit_bodies)


func _process(p_delta: float) -> void:
	if map == null or not is_visible_in_tree():
		return
	if _settings_key() != _seen_settings:
		_rebuild_model()  # (the tab's rows changed the motion)
	if preview.button_pressed:
		model.advance(p_delta * float(PREVIEW_SPEEDS[preview_speed.selected][1]))


func _bar_button(p_bar: HBoxContainer, p_text: String, p_tip: String, p_pressed: Callable) -> void:
	var b := Button.new()
	b.text = p_text
	b.tooltip_text = p_tip
	b.pressed.connect(p_pressed)
	p_bar.add_child(b)


func _body(p_id: int) -> Dictionary:
	for b in extras.orbit_bodies:
		if int(b.id) == p_id:
			return b
	return {}


func _add(p_kind: String) -> void:
	var parent := map.selected
	if parent == 0 or _body(parent).is_empty():
		parent = int(extras.orbit_home) if p_kind == "moon" else 0
		if p_kind == "planet":
			for b in extras.orbit_bodies:
				if b.get("shines", false):
					parent = int(b.id)
					break
	if p_kind == "star":
		parent = 0 if map.selected == 0 else parent
	var body := Orbits.new_body(extras.orbit_bodies, p_kind, parent)
	if parent != 0:
		var p := _body(parent)
		body.distance = maxf(float(body.distance), float(p.get("radius", 1.0)) * 4.0)
	extras.orbit_bodies.append(body)
	map.selected = int(body.id)
	_rebuild_model()
	_build_props()


func _remove() -> void:
	var b := _body(map.selected)
	if b.is_empty() or (extras.orbit_bodies as Array).size() <= 1:
		return
	for other in extras.orbit_bodies:
		if int(other.get("parent", 0)) == int(b.id):
			other.parent = int(b.get("parent", 0))
			if int(other.parent) == 0:
				var at := model.layout_position(Orbits.filled(other), 0.0)
				other.x = at.x
				other.y = at.y
	extras.orbit_bodies.erase(b)
	if int(extras.orbit_home) == int(b.id):
		extras.orbit_home = int(extras.orbit_bodies[0].id)
	map.selected = 0
	_rebuild_model()
	_build_props()


func _make_home() -> void:
	if not _body(map.selected).is_empty():
		extras.orbit_home = map.selected
		_rebuild_model()
		_build_props()


## The bodies p_id may orbit: not itself, nor anything that (in the end)
## orbits it.
func _parent_choices(p_id: int) -> Array:
	var out := [["Nothing (stays put)", 0]]
	for b in extras.orbit_bodies:
		var id := int(b.id)
		var k := id
		var loops := false
		for i in 64:
			if k == p_id:
				loops = true
				break
			k = int(_body(k).get("parent", 0))
			if k == 0:
				break
		if not loops:
			out.append([str(b.get("name", "Body")), id])
	return out


func _build_props() -> void:
	for page in ["Body", "Orbit", "Looks", "Light"]:
		for child in _grids[page].get_children():
			child.queue_free()
	var b := _body(map.selected)
	for page in ["Orbit", "Looks", "Light"]:
		pages.set_tab_hidden(PAGES.find(page), b.is_empty())
	if b.is_empty():
		_heading.text = "Nothing picked"
		props = _grids.Body
		var hint := Label.new()
		hint.text = "Click a body on the map to change it."
		hint.modulate = Color(1, 1, 1, 0.6)
		props.add_child(hint)
		return
	_heading.text = str(b.get("name", "Body")) + ("  (you live here)" if int(b.id) == int(extras.orbit_home) else "")
	props = _grids.Body
	var f := Orbits.filled(b)
	b.merge(f, false)  # (every key there, for the controls)
	var name_edit := LineEdit.new()
	name_edit.text = str(b.name)
	name_edit.custom_minimum_size.x = 220
	name_edit.text_changed.connect(func(t: String) -> void:
		b.name = t
		_heading.text = t + ("  (you live here)" if int(b.id) == int(extras.orbit_home) else "")
		_changed(false))
	_row("Name", "", name_edit)
	_color_row(b, "color", "Color", "On the map, and in the sky.")
	_number_row(b, "radius", "Size (radius)", 0.05, 200.0, 0.05, "Bigger: bigger in the sky (and touching sooner, under gravity).")
	_number_row(b, "mass", "Mass", 0.001, 100000.0, 0.001, "How hard it pulls: what orbits it goes round faster, and with gravity it tugs on everything. Your world's mass and size set how heavy you are.")
	props = _grids.Orbit
	var parents := _parent_choices(int(b.id))
	var parent_pick := OptionButton.new()
	for p in parents:
		parent_pick.add_item(p[0])
		if int(p[1]) == int(b.parent):
			parent_pick.select(parent_pick.item_count - 1)
	parent_pick.item_selected.connect(func(i: int) -> void:
		var at := model.position_of(int(b.id))
		b.parent = int(parents[i][1])
		if int(b.parent) == 0:
			b.x = snappedf(at.x, 1.0)
			b.y = snappedf(at.y, 1.0)
		_changed(true))
	_row("Orbits", "What it goes round (its orbit's time follows from that one's mass and the distance). With gravity, where it starts going round.", parent_pick)
	if int(b.parent) != 0:
		_number_row(b, "distance", "Distance", 0.5, 20000.0, 0.5, "From what it orbits (map units).")
		_number_row(b, "angle", "Starts at (degrees)", 0.0, 360.0, 1.0, "Where round its orbit it starts.")
		_check_row(b, "clockwise", "Goes clockwise", "")
		_number_row(b, "inclination", "Orbit tilt (degrees)", 0.0, 180.0, 0.5, "How far its orbit is tilted off the map's plane (0: flat on it; 90: straight up and down; over 90: tilted past upright, going round the other way). Tilted orbits pass over and under the others: eclipses only now and then.")
		_number_row(b, "node", "Tilted about (degrees)", 0.0, 360.0, 1.0, "Which way the tilt leans: the line through what it orbits, at this angle on the map, that the orbit tips about.")
	else:
		_number_row(b, "x", "Place: across", -20000.0, 20000.0, 1.0, "")
		_number_row(b, "y", "Place: down", -20000.0, 20000.0, 1.0, "")
		_number_row(b, "z", "Place: up (off the map)", -20000.0, 20000.0, 1.0, "")
	props = _grids.Looks
	var shape := OptionButton.new()
	for o in WorldSettings.SKY_BODIES:
		shape.add_item(o[0])
		if int(o[1]) == int(b.shape):
			shape.select(shape.item_count - 1)
	shape.item_selected.connect(func(i: int) -> void:
		b.shape = WorldSettings.SKY_BODIES[i][1]
		_changed(false))
	shape.item_selected.connect(func(_i: int) -> void: _build_props.call_deferred())
	_row("In the sky it looks like", "Moon: a ball lit from the side (it has phases). The meshes: sky_meshes.gd's list (add more there).", shape)
	if SkyMeshes.is_mesh(int(b.shape)):
		_number_row(b, "mesh_tilt", "Mesh: tilt (degrees)", -180.0, 180.0, 1.0, "Tips the mesh's up (its +Y, out of the map to start with) over.")
		_number_row(b, "mesh_turn", "Mesh: turn (degrees)", -180.0, 180.0, 1.0, "Which way it tips over, round the map's up.")
		_number_row(b, "mesh_spin", "Mesh: turns once every (seconds)", 0.0, 3600.0, 1.0, "How fast it spins round its own up (0: it doesn't).")
	var clouds := SkyClouds.choices()
	var cloud_pick := OptionButton.new()
	for c in clouds:
		cloud_pick.add_item(c[0])
		if int(c[1]) == int(b.cloud):
			cloud_pick.select(cloud_pick.item_count - 1)
	cloud_pick.item_selected.connect(func(i: int) -> void:
		b.cloud = int(clouds[i][1])
		_changed(true))
	_row("Cloud round it", "A nebula or asteroid field that goes with it (sky_clouds.gd's list: add more there). Inside a haze, the sky looks like its inside: a blue one round a water world, and near it your world's under water. With the sky showing Nothing, it's a cloud on its own.", cloud_pick)
	if int(b.cloud) != 0:
		_number_row(b, "cloud_radius", "Cloud: size (radius)", 0.5, 20000.0, 0.5, "Map units, from the body's middle. Your world within this of it: you're inside the cloud.")
		_color_row(b, "cloud_color", "Cloud: color", "The haze's, and the sky's inside it (rocks: a tint).")
		if SkyClouds.kind(int(b.cloud)).has("rocks"):
			_number_row(b, "cloud_tilt", "Cloud: tilt (degrees)", -180.0, 180.0, 1.0, "A belt's plane tipped off the body's orbit.")
			_number_row(b, "cloud_turn", "Cloud: tilted about (degrees)", -180.0, 180.0, 1.0, "Which way the tilt leans.")
			_number_row(b, "cloud_spin", "Cloud: goes round once every (seconds)", 0.0, 36000.0, 1.0, "How fast its pieces go round (0: they don't).")
	props = _grids.Light
	_check_row(b, "shines", "Shines (a sun)", "It gives light, and colors the sky while it's up.")
	if b.shines:
		_number_row(b, "brightness", "Brightness", 0.0, 20.0, 0.01, "1: the usual daylight from %d away (twice as far: a quarter)." % int(Orbits.LIGHT_DISTANCE))
		_color_row(b, "sky_color", "Its day sky", "")
		_color_row(b, "horizon_color", "Its horizon and haze", "")
		_color_row(b, "sunset_color", "Its sunset", "The horizon while it's rising or setting.")
		_number_row(b, "ambient", "Its sky light", 0.0, 1.0, 0.01, "How much its sky lights everything, shadows too.")


func _changed(p_rebuild_props: bool) -> void:
	_rebuild_model()
	if p_rebuild_props:
		_build_props.call_deferred()


func _row(p_label: String, p_tip: String, p_control: Control) -> void:
	var label := Label.new()
	label.text = p_label
	label.tooltip_text = p_tip
	label.mouse_filter = Control.MOUSE_FILTER_PASS
	label.custom_minimum_size.x = LABEL_WIDTH
	label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	props.add_child(label)
	p_control.tooltip_text = p_tip
	p_control.size_flags_horizontal = Control.SIZE_EXPAND_FILL if p_control is HBoxContainer else Control.SIZE_SHRINK_BEGIN
	props.add_child(p_control)


func _number_row(p_body: Dictionary, p_key: String, p_label: String, p_min: float, p_max: float, p_step: float, p_tip: String) -> void:
	var holder := HBoxContainer.new()
	var slider := HSlider.new()
	slider.min_value = p_min
	slider.max_value = p_max
	slider.step = p_step
	slider.exp_edit = p_min > 0.0 and p_max / p_min > 1000.0
	slider.scrollable = false
	slider.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	slider.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	slider.custom_minimum_size.x = 100
	var spin := SpinBox.new()
	spin.min_value = p_min
	spin.max_value = p_max
	spin.step = p_step
	spin.custom_minimum_size.x = 100
	var v := float(p_body.get(p_key, p_min))
	slider.set_value_no_signal(v)
	spin.set_value_no_signal(v)
	var set_value := func(x: float) -> void:
		p_body[p_key] = x
		_changed(false)
	slider.value_changed.connect(func(x: float) -> void:
		spin.set_value_no_signal(x)
		set_value.call(x))
	spin.value_changed.connect(func(x: float) -> void:
		slider.set_value_no_signal(x)
		set_value.call(x))
	holder.add_child(slider)
	holder.add_child(spin)
	_row(p_label, p_tip, holder)


func _color_row(p_body: Dictionary, p_key: String, p_label: String, p_tip: String) -> void:
	var picker := ColorPickerButton.new()
	picker.edit_alpha = false
	picker.custom_minimum_size = Vector2(120, 30)
	picker.color = p_body.get(p_key, Color.WHITE)
	picker.color_changed.connect(func(c: Color) -> void:
		p_body[p_key] = c
		_changed(false))
	_row(p_label, p_tip, picker)


func _check_row(p_body: Dictionary, p_key: String, p_label: String, p_tip: String) -> void:
	var check := CheckBox.new()
	check.text = "On"
	check.button_pressed = bool(p_body.get(p_key, false))
	check.toggled.connect(func(on: bool) -> void:
		p_body[p_key] = on
		_changed(true))
	_row(p_label, p_tip, check)
