extends Control
## The title screen (placeholder): Enter -> the worlds (play, copy, edit,
## delete, new) -> a world's settings (world_settings.gd: every tunable
## thing, on tabs). Playing a world opens the game scene on it
## (Worlds.current, which world.gd reads). The game's Esc menu comes back
## here (world.gd quit_to_title()).
##
## Started with --host or --join (network.gd), it goes straight into the
## game: hosting the world played last, or joining. With --world <folder>
## (how "VR" restarts the game in VR: vr.gd), into that world.

const Worlds := preload("res://scripts/menu/worlds.gd")
const WorldSettings := preload("res://scripts/menu/world_settings.gd")
const UiSkin := preload("res://scripts/ui/ui_skin.gd")
const VR := preload("res://scripts/world/vr.gd")
const Features := preload("res://scripts/features/features.gd")
const Spawner := preload("res://scripts/objects/entities/spawner.gd")
const RuleList := preload("res://scripts/menu/rule_list.gd")
const GAME_SCENE := "res://scenes/game.tscn"

var _screen: Control  # the one shown
var _confirm: ConfirmationDialog
var _notice: AcceptDialog

# The settings screen's world: "" (a new one) or its folder, and its values.
var _editing := ""
var _settings := {}
var _extras := {}
var _name_edit: LineEdit
var _rows: Array = []  # [entry, row control, setter(value)]


func _ready() -> void:
	theme = _make_theme()
	get_tree().paused = false
	Input.mouse_mode = Input.MOUSE_MODE_VISIBLE
	var args := OS.get_cmdline_user_args()
	if "--host" in args or "--join" in args:
		_play.call_deferred(Worlds.last_or_new() if "--host" in args else "")
		return
	var vr_failed := VR.was_asked_for() and not VR.requested()
	var world_at := args.find("--world")
	if world_at >= 0 and world_at + 1 < args.size() and not vr_failed:
		_play.call_deferred(args[world_at + 1])
		return
	_background()
	_confirm = ConfirmationDialog.new()
	add_child(_confirm)
	_notice = AcceptDialog.new()
	add_child(_notice)
	if vr_failed:
		_tell.call_deferred(VR.NO_HEADSET_HELP)
	# Back from a game: straight to the worlds.
	if not Worlds.current.is_empty():
		_show_worlds()
	else:
		_show_title()
		if not vr_failed and not VR.requested():
			_offer_vr.call_deferred()


func _make_theme() -> Theme:
	var t := UiSkin.make_theme()
	t.default_font_size = 18
	t.set_constant("icon_max_width", "OptionButton", 20)
	t.set_constant("icon_max_width", "PopupMenu", 20)
	return t


func _background() -> void:
	var gradient := Gradient.new()
	gradient.set_color(0, Color(0.32, 0.5, 0.82))
	gradient.set_color(1, Color(0.8, 0.86, 0.92))
	var texture := GradientTexture2D.new()
	texture.gradient = gradient
	texture.fill_from = Vector2(0, 0)
	texture.fill_to = Vector2(0, 1)
	var rect := TextureRect.new()
	rect.texture = texture
	rect.stretch_mode = TextureRect.STRETCH_SCALE
	rect.set_anchors_preset(Control.PRESET_FULL_RECT)
	add_child(rect)


func _set_screen(p_screen: Control) -> void:
	if _screen != null:
		_screen.queue_free()
	_screen = p_screen
	p_screen.set_anchors_preset(Control.PRESET_FULL_RECT)
	add_child(p_screen)
	move_child(p_screen, 1)  # (above the background, under the dialogs)


func _button(p_parent: Control, p_text: String, p_pressed: Callable, p_width := 0.0) -> Button:
	var b := Button.new()
	b.text = p_text
	if p_width > 0.0:
		b.custom_minimum_size = Vector2(p_width, 0)
	b.pressed.connect(p_pressed)
	p_parent.add_child(b)
	return b


func _label(p_parent: Control, p_text: String, p_size := 0) -> Label:
	var l := Label.new()
	l.text = p_text
	if p_size > 0:
		l.add_theme_font_size_override("font_size", p_size)
	p_parent.add_child(l)
	return l


func _ask(p_text: String, p_ok: String, p_then: Callable) -> void:
	_confirm.dialog_text = p_text
	_confirm.ok_button_text = p_ok
	for c in _confirm.confirmed.get_connections():
		_confirm.confirmed.disconnect(c.callable)
	_confirm.confirmed.connect(p_then, CONNECT_ONE_SHOT)
	_confirm.popup_centered()


func _tell(p_text: String) -> void:
	_notice.dialog_text = p_text
	_notice.popup_centered()


# --- Title -----------------------------------------------------------------

func _show_title() -> void:
	var center := CenterContainer.new()
	var box := VBoxContainer.new()
	box.add_theme_constant_override("separation", 18)
	center.add_child(box)
	var title := _label(box, "WINCRAFT", 72)
	title.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	var enter := _button(box, "Enter", _show_worlds, 280)
	enter.custom_minimum_size.y = 56
	enter.add_theme_font_size_override("font_size", 26)
	if VR.can_launch():
		_button(box, "Play in VR", func(): _play_vr(Worlds.last_or_new()), 280).tooltip_text = "The world played last, in a VR headset (Quest over Link / Air Link, or any OpenXR headset)."
	_button(box, "Quit", func(): get_tree().quit(), 280)
	_set_screen(center)
	enter.grab_focus.call_deferred()


## When the game opens on a PC with VR set up (an OpenXR runtime: Meta
## Quest Link), asks whether to play in VR; yes restarts it in VR, in the
## world played last (vr.gd, relaunch()). "Don't ask again" stops it (the
## title's "Play in VR" and the worlds' "VR" buttons stay).
func _offer_vr() -> void:
	if not VR.can_launch() or not VR.asks_on_start() or not VR.runtime_installed():
		return
	var dialog := ConfirmationDialog.new()
	dialog.title = "VR"
	dialog.ok_button_text = "Play in VR"
	dialog.cancel_button_text = "Not now"
	var box := VBoxContainer.new()
	var text := Label.new()
	text.text = """Play in VR?

Connect the headset first (Quest: the Link cable or Air Link,
and accept Link in the headset). The game starts again in VR,
in the world you played last."""
	box.add_child(text)
	var never := CheckBox.new()
	never.text = "Don't ask again (\"Play in VR\" stays on the title screen)"
	box.add_child(never)
	dialog.add_child(box)
	dialog.confirmed.connect(func() -> void:
		VR.set_asks_on_start(not never.button_pressed)
		_play_vr(Worlds.last_or_new()))
	dialog.canceled.connect(func() -> void:
		VR.set_asks_on_start(not never.button_pressed))
	add_child(dialog)
	dialog.popup_centered()


# --- Worlds -----------------------------------------------------------------

func _show_worlds() -> void:
	var margin := MarginContainer.new()
	for side in ["left", "right", "top", "bottom"]:
		margin.add_theme_constant_override("margin_" + side, 40)
	var column := VBoxContainer.new()
	column.add_theme_constant_override("separation", 12)
	margin.add_child(column)
	_label(column, "Worlds", 40)

	var scroll := ScrollContainer.new()
	scroll.size_flags_vertical = Control.SIZE_EXPAND_FILL
	scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	column.add_child(scroll)
	var list := VBoxContainer.new()
	list.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	list.add_theme_constant_override("separation", 8)
	scroll.add_child(list)

	var worlds := Worlds.list()
	if worlds.is_empty():
		_label(list, "No worlds yet: make one with New world.")
	var first: Button = null
	for w in worlds:
		var panel := PanelContainer.new()
		list.add_child(panel)
		var row := HBoxContainer.new()
		row.add_theme_constant_override("separation", 8)
		panel.add_child(row)
		var text := VBoxContainer.new()
		text.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		row.add_child(text)
		_label(text, w.name, 22)
		var info := _label(text, _describe(w))
		info.theme_type_variation = "SmallLabel"
		var play := _button(row, "Play", _play.bind(w.dir), 90)
		if first == null:
			first = play
		if VR.can_launch():
			_button(row, "VR", _play_vr.bind(w.dir), 60).tooltip_text = "Play in a VR headset (Quest over Link / Air Link, or any OpenXR headset)."
		_button(row, "Copy", _copy.bind(w), 80)
		_button(row, "Edit", _show_editor.bind(w.dir), 80)
		_button(row, "Delete", _delete.bind(w), 90)

	var bottom := HBoxContainer.new()
	bottom.add_theme_constant_override("separation", 10)
	column.add_child(bottom)
	var create := _button(bottom, "New world", _show_editor.bind(""), 200)
	_button(bottom, "Back", _show_title, 120)
	_set_screen(margin)
	(first if first != null else create).grab_focus.call_deferred()


func _describe(p_world: Dictionary) -> String:
	var s: Dictionary = p_world.settings
	var kind: String = WorldSettings.KIND_NAMES.get(int(s.get("world_type", 1)), "?")
	if int(s.get("world_type", 1)) == WorldSettings.TERRAIN and int(s.get("cloud_layers", 0)) > 0:
		kind += " + cloud lands"
	var played := "never played"
	if int(p_world.played) > 0:
		played = "played " + Time.get_datetime_string_from_unix_time(int(p_world.played) + _utc_offset(), true)
	return "%s  ·  seed %s  ·  size %s  ·  %s" % [kind, str(s.get("seed", "?")), str(s.get("world_size", "?")), played]


## Seconds local time is ahead of UTC.
func _utc_offset() -> int:
	return int(Time.get_unix_time_from_datetime_dict(Time.get_datetime_dict_from_system()) - Time.get_unix_time_from_system())


func _play(p_dir: String) -> void:
	Worlds.current = p_dir
	get_tree().change_scene_to_file(GAME_SCENE)


## VR: OpenXR only starts with the game, so (unless it's running already)
## the game starts again with it on, straight into this world.
func _play_vr(p_dir: String) -> void:
	if VR.requested():
		_play(p_dir)
	elif VR.relaunch(p_dir):
		get_tree().quit()
	else:
		_tell("Couldn't restart the game in VR.")


func _copy(p_world: Dictionary) -> void:
	Worlds.copy(p_world.dir, "%s (copy)" % p_world.name)
	_show_worlds()


func _delete(p_world: Dictionary) -> void:
	_ask("Delete \"%s\"?\n\nIts folder goes to the recycle bin, so it can be restored from there." % p_world.name, "Delete", func():
		var error := Worlds.delete(p_world.dir)
		if error != OK:
			_tell("Couldn't delete it (%s)." % error_string(error))
		if Worlds.current == p_world.dir:
			Worlds.current = ""
		_show_worlds())


# --- A world's settings --------------------------------------------------

func _show_editor(p_dir: String) -> void:
	_editing = p_dir
	var name_text := "New world"
	if p_dir.is_empty():
		_settings = WorldSettings.default_settings()
		_extras = WorldSettings.default_extras()
	else:
		_settings = Worlds.read_settings(p_dir)
		_extras = WorldSettings.default_extras()
		var saved := Worlds.read_extras(p_dir)
		WorldSettings.upgrade_extras(saved)  # (its trees and mushrooms switches: Features list entries)
		_extras.merge(saved, true)
		name_text = Worlds.read_info(p_dir).name
	_rows.clear()

	var margin := MarginContainer.new()
	for side in ["left", "right", "top", "bottom"]:
		margin.add_theme_constant_override("margin_" + side, 32)
	var column := VBoxContainer.new()
	column.add_theme_constant_override("separation", 10)
	margin.add_child(column)
	_label(column, "New world" if p_dir.is_empty() else "Edit world", 34)

	var name_row := HBoxContainer.new()
	column.add_child(name_row)
	_label(name_row, "Name").custom_minimum_size.x = 80
	_name_edit = LineEdit.new()
	_name_edit.text = name_text
	_name_edit.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	name_row.add_child(_name_edit)

	if not p_dir.is_empty():
		var note := _label(column, "Changes reshape the ground you haven't edited; edited ground stays as it is (Reset terrain edits makes it all new).")
		note.theme_type_variation = "SmallLabel"
		note.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART

	var tabs := TabContainer.new()
	tabs.size_flags_vertical = Control.SIZE_EXPAND_FILL
	column.add_child(tabs)
	_tabs = tabs
	var grids := {}
	for group in WorldSettings.GROUPS:
		var scroll := ScrollContainer.new()
		scroll.name = group
		scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
		tabs.add_child(scroll)
		var holder := VBoxContainer.new()
		holder.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		holder.add_theme_constant_override("separation", 12)
		scroll.add_child(holder)
		var grid := GridContainer.new()
		grid.columns = 2
		grid.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		grid.add_theme_constant_override("h_separation", 16)
		grid.add_theme_constant_override("v_separation", 8)
		holder.add_child(grid)
		grids[group] = grid
		if group == "Features":
			_feature_list = RuleList.new()
			holder.add_child(_feature_list)
			_feature_list.setup("Add feature", "No features: the ground as it's generated. Pick one above and Add it.",
					Features.kinds(), WorldSettings.FEATURE_FIELDS, _extras.features, Features.new_rule, _block_icon)
			_feature_list.add_bar_button("Import feature...", "A density shape (.res: Ctrl+P on a selection or object saves one) as a feature for every world.", _import_feature)
		elif group == "Entities":
			_entity_list = RuleList.new()
			holder.add_child(_entity_list)
			_entity_list.setup("Add entity", "No entities spawn: only what you drop (G). Pick one above and Add it.",
					Spawner.KINDS, WorldSettings.ENTITY_FIELDS, _extras.entities, Spawner.new_rule, _block_icon)
	for entry in WorldSettings.SETTINGS:
		_add_row(grids[entry.group], entry)
	_refresh_rows()

	var bottom := HBoxContainer.new()
	bottom.add_theme_constant_override("separation", 10)
	column.add_child(bottom)
	_button(bottom, "Create" if p_dir.is_empty() else "Save", _save_editor, 140)
	_button(bottom, "Cancel", _show_worlds, 120)
	var spacer := Control.new()
	spacer.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	bottom.add_child(spacer)
	_button(bottom, "Surprise me", _surprise, 150).tooltip_text = "Every setting somewhere random (try it a few times)."
	_button(bottom, "Defaults", _reset_defaults, 120).tooltip_text = "Every setting back to the usual for this kind of world (keeps the seed and the kind)."
	if not p_dir.is_empty():
		var reset := _button(bottom, "Reset terrain edits", _reset_edits, 200)
		reset.tooltip_text = "Undo every change to the ground: it's all generated again."
		reset.disabled = not Worlds.has_edits(p_dir)
	_set_screen(margin)


var _tabs: TabContainer  # the editor's (a tab with nothing that applies is hidden)
var _feature_list: RuleList
var _entity_list: RuleList
var _import_dialog: FileDialog


## Import feature: a density shape file, copied in for every world (Features.import_shape()).
func _import_feature() -> void:
	if _import_dialog == null:
		_import_dialog = FileDialog.new()
		_import_dialog.file_mode = FileDialog.FILE_MODE_OPEN_FILE
		_import_dialog.access = FileDialog.ACCESS_FILESYSTEM
		_import_dialog.filters = PackedStringArray(["*.res, *.tres ; Density shapes"])
		_import_dialog.title = "Import a density shape as a feature"
		_import_dialog.size = Vector2i(900, 600)
		add_child(_import_dialog)
		_import_dialog.file_selected.connect(func(path: String) -> void:
			var error := []
			var kind := Features.import_shape(path, error)
			if kind.is_empty():
				_tell(error[0] if not error.is_empty() else "Couldn't import that.")
				return
			if _feature_list != null and is_instance_valid(_feature_list):
				_feature_list.set_kinds(Features.kinds(), kind)
				_extras.features.append(Features.new_rule(kind))
				_feature_list.set_rules(_extras.features))
	_import_dialog.popup_centered()


func _value(p_entry: Dictionary):
	var target: Dictionary = _settings if p_entry.store == "gen" else _extras
	return target.get(p_entry.key, p_entry.default)


func _set_value(p_entry: Dictionary, p_value) -> void:
	var target: Dictionary = _settings if p_entry.store == "gen" else _extras
	target[p_entry.key] = p_value
	if p_entry.key == "world_type":
		WorldSettings.apply_kind_defaults(_settings, int(p_value))
		_reload_rows.call_deferred()
	if p_entry.key in WorldSettings.deciding_keys():
		_refresh_rows.call_deferred()


func _add_row(p_grid: GridContainer, p_entry: Dictionary) -> void:
	var label := Label.new()
	label.text = p_entry.label
	label.tooltip_text = p_entry.get("tip", "")
	label.mouse_filter = Control.MOUSE_FILTER_PASS
	label.custom_minimum_size.x = 300
	p_grid.add_child(label)
	var holder := HBoxContainer.new()
	holder.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	holder.tooltip_text = label.tooltip_text
	p_grid.add_child(holder)
	var locked: bool = p_entry.get("create_only", false) and not _editing.is_empty()
	var setter: Callable
	match p_entry.kind:
		"float", "int":
			var slider := HSlider.new()
			slider.min_value = p_entry.min
			slider.max_value = p_entry.max
			slider.step = p_entry.step
			slider.scrollable = false  # (the wheel scrolls the page, not the setting under the mouse)
			slider.size_flags_horizontal = Control.SIZE_EXPAND_FILL
			slider.size_flags_vertical = Control.SIZE_SHRINK_CENTER
			var spin := SpinBox.new()
			spin.min_value = p_entry.min
			spin.max_value = p_entry.max
			spin.step = p_entry.step
			spin.allow_greater = true
			spin.allow_lesser = true
			spin.custom_minimum_size.x = 110
			holder.add_child(slider)
			holder.add_child(spin)
			var is_int: bool = p_entry.kind == "int"
			setter = func(v):
				slider.set_value_no_signal(float(v))
				spin.set_value_no_signal(float(v))
			slider.value_changed.connect(func(v):
				spin.set_value_no_signal(v)
				_set_value(p_entry, int(v) if is_int else v))
			spin.value_changed.connect(func(v):
				slider.set_value_no_signal(v)
				_set_value(p_entry, int(v) if is_int else v))
			slider.editable = not locked
			spin.editable = not locked
		"bool":
			var check := CheckBox.new()
			check.text = "On"
			holder.add_child(check)
			setter = func(v): check.set_pressed_no_signal(bool(v))
			check.toggled.connect(func(on): _set_value(p_entry, on))
			check.disabled = locked
		"enum":
			var option := OptionButton.new()
			for o in p_entry.options:
				option.add_item(o[0])
			holder.add_child(option)
			setter = func(v):
				for i in p_entry.options.size():
					if p_entry.options[i][1] == int(v):
						option.select(i)
			option.item_selected.connect(func(i): _set_value(p_entry, p_entry.options[i][1]))
			option.disabled = locked
		"seed":
			var edit := LineEdit.new()
			edit.size_flags_horizontal = Control.SIZE_EXPAND_FILL
			holder.add_child(edit)
			setter = func(v): edit.text = str(v)
			edit.text_changed.connect(func(t):
				_set_value(p_entry, int(t) if t.is_valid_int() else hash(t)))  # (words make a seed too)
			var random := Button.new()
			random.text = "Random"
			random.pressed.connect(func():
				var v := randi()
				edit.text = str(v)
				_set_value(p_entry, v))
			holder.add_child(random)
		"block":
			var option := OptionButton.new()
			var names := SculptTerrain.get_material_names()
			for i in names.size():
				var icon := _block_icon(names[i])
				if icon != null:
					option.add_icon_item(icon, names[i].capitalize(), i)
				else:
					option.add_item(names[i].capitalize(), i)
			option.add_item("A color...", names.size())
			option.custom_minimum_size.x = 190
			holder.add_child(option)
			var picker := ColorPickerButton.new()
			picker.custom_minimum_size = Vector2(80, 0)
			picker.edit_alpha = false
			holder.add_child(picker)
			setter = func(v):
				var id := int(v)
				if id & 0x8000:
					option.select(names.size())
					picker.color = Color((id >> 10 & 31) / 31.0, (id >> 5 & 31) / 31.0, (id & 31) / 31.0)
					picker.visible = true
				else:
					option.select(clampi(id, 0, names.size() - 1))
					picker.visible = false
			option.item_selected.connect(func(i):
				picker.visible = i == names.size()
				_set_value(p_entry, SculptTerrain.color_to_material(picker.color) if i == names.size() else i))
			picker.color_changed.connect(func(c): _set_value(p_entry, SculptTerrain.color_to_material(c)))
		"color":
			var picker := ColorPickerButton.new()
			picker.custom_minimum_size = Vector2(120, 32)
			picker.edit_alpha = false
			holder.add_child(picker)
			setter = func(v): picker.color = v if v is Color else Color(v.x, v.y, v.z)
			picker.color_changed.connect(func(c): _set_value(p_entry, c))
	setter.call(_value(p_entry))
	_rows.append([p_entry, label, holder, setter])


## Shows only the rows that apply (a ground world's or the islands', a
## feature's when it's on).
func _refresh_rows() -> void:
	for row in _rows:
		var entry: Dictionary = row[0]
		var shown := WorldSettings.applies(entry, _value)
		row[1].visible = shown
		row[2].visible = shown
	if _tabs != null and is_instance_valid(_tabs):
		for i in _tabs.get_tab_count():
			if _tabs.get_tab_control(i).name in WorldSettings.LIST_GROUPS:
				continue  # (lists: always there)
			var any := false
			for row in _rows:
				if row[0].group == _tabs.get_tab_control(i).name and row[1].visible:
					any = true
			_tabs.set_tab_hidden(i, not any)


## Every control from the values (after Surprise me or Defaults).
func _reload_rows() -> void:
	for row in _rows:
		row[3].call(_value(row[0]))
	_refresh_rows()


func _block_icon(p_name: String) -> Texture2D:
	var path := "res://assets/block/%s.png" % p_name
	if ResourceLoader.exists(path):
		return load(path)
	return null


func _surprise() -> void:
	var rng := RandomNumberGenerator.new()
	rng.randomize()
	var keep := {}
	for entry in WorldSettings.SETTINGS:
		if entry.get("create_only", false) or entry.key == "world_type":
			keep[entry.key] = _value(entry)
	WorldSettings.surprise(_settings, _extras, rng)
	_settings.merge(keep, true)
	_reload_rows()


func _reset_defaults() -> void:
	var seed_value = _settings.get("seed", 1)
	var kind := int(_settings.get("world_type", WorldSettings.TERRAIN))
	var keep := {"world_type": kind}
	if not _editing.is_empty():
		for entry in WorldSettings.SETTINGS:
			if entry.get("create_only", false):
				keep[entry.key] = _value(entry)
	_settings.merge(WorldSettings.default_settings(), true)
	_settings.merge(keep, true)
	_settings.seed = seed_value
	WorldSettings.apply_kind_defaults(_settings, kind)
	_extras = WorldSettings.default_extras()
	if _feature_list != null:
		_feature_list.set_rules(_extras.features)
		_entity_list.set_rules(_extras.entities)
	_reload_rows()


func _save_editor() -> void:
	var world_name := _name_edit.text.strip_edges()
	if world_name.is_empty():
		world_name = "New world"
	if float(_settings.get("max_radius", 100.0)) < float(_settings.get("min_radius", 20.0)):
		_settings.max_radius = _settings.min_radius
	if _editing.is_empty():
		Worlds.create(world_name, _settings, _extras)
	else:
		var changed := _settings.duplicate()
		for entry in WorldSettings.SETTINGS:
			if entry.get("create_only", false):
				changed.erase(entry.key)  # (a world's size can't change)
		Worlds.write_settings(_editing, changed)
		var info := Worlds.read_info(_editing)
		info.name = world_name
		info.extras = _extras
		Worlds.write_info(_editing, info)
	_show_worlds()


func _reset_edits() -> void:
	var dir := _editing
	_ask("Reset every edit to the ground of \"%s\"?\n\nAll of it is generated again with these settings (objects, creatures and where you are stay). The edits go to the recycle bin." % _name_edit.text, "Reset", func():
		_save_editor_settings_only(dir)
		var error := Worlds.reset_edits(dir)
		if error != OK:
			_tell("Couldn't reset the edits (%s)." % error_string(error))
		_show_editor(dir))


## Keeps what's been changed on the screen across the reset's reload.
func _save_editor_settings_only(p_dir: String) -> void:
	var changed := _settings.duplicate()
	for entry in WorldSettings.SETTINGS:
		if entry.get("create_only", false):
			changed.erase(entry.key)
	Worlds.write_settings(p_dir, changed)
	var info := Worlds.read_info(p_dir)
	info.name = _name_edit.text.strip_edges() if not _name_edit.text.strip_edges().is_empty() else info.name
	info.extras = _extras
	Worlds.write_info(p_dir, info)
