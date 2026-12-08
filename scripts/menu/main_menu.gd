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
const OrbitEditor := preload("res://scripts/menu/orbit_editor.gd")
const Biomes := preload("res://scripts/world/biomes.gd")
const GAME_SCENE := "res://scenes/game.tscn"

var _screen: Control  # the one shown
var _confirm: ConfirmationDialog
var _notice: AcceptDialog

# The settings screen's world: "" (a new one) or its folder, and its values.
var _editing := ""
var _settings := {}
var _extras := {}
var _name_edit: LineEdit
var _rows: Array = []  # [entry, label, holder, setter(value), reset button, locked]
# The biome being edited: -1 the world's own settings, else its place in
# _extras.biomes (its rows show its values: the world's where it has none).
var _biome := -1
var _biome_pick: OptionButton
var _biome_bar: Control
var _biome_box: VBoxContainer
var _edit_markers: Array = []  # each tab's "Editing: <biome>" (PanelContainer)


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
	_title(box)
	var enter := _button(box, "Enter", _show_worlds, 280)
	enter.custom_minimum_size.y = 56
	enter.add_theme_font_size_override("font_size", 26)
	if VR.can_launch():
		_button(box, "Play in VR", func(): _play_vr(Worlds.last_or_new()), 280).tooltip_text = "The world played last, in a VR headset (Quest over Link / Air Link, or any OpenXR headset)."
	_button(box, "Quit", func(): get_tree().quit(), 280)
	for b in box.get_children():
		if b is Button:
			b.size_flags_horizontal = Control.SIZE_SHRINK_CENTER  # (as wide as they were, under the wide title)
	_set_screen(center)
	enter.grab_focus.call_deferred()


## The game's name: its title picture (TITLE_IMAGE, drawn TITLE_SCALE
## times its size, its pixels kept sharp), or the name in letters if it's
## missing.
const TITLE_IMAGE := "res://assets/ui/title.png"
const TITLE_SCALE := 2.0


func _title(p_parent: Control) -> void:
	var texture: Texture2D = load(TITLE_IMAGE) if ResourceLoader.exists(TITLE_IMAGE) else null
	if texture == null:
		_label(p_parent, "SCULPTICA", 72).horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
		return
	var image := TextureRect.new()
	image.texture = texture
	image.texture_filter = CanvasItem.TEXTURE_FILTER_NEAREST
	image.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	image.stretch_mode = TextureRect.STRETCH_KEEP_ASPECT_CENTERED
	image.custom_minimum_size = texture.get_size() * TITLE_SCALE
	p_parent.add_child(image)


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
	WorldSettings.upgrade_extras(_extras)
	_rows.clear()
	_edit_markers.clear()
	_biome = -1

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
	# A template: every tab set for one kind of world (WorldSettings.TEMPLATES).
	var template_label := _label(name_row, "Template")
	template_label.custom_minimum_size.x = 100
	template_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_RIGHT
	var templates := OptionButton.new()
	templates.add_item("Pick one...")
	for t in WorldSettings.TEMPLATES:
		templates.add_item(t)
	templates.tooltip_text = "Every tab set for one kind of world (Sculptica: the usual). Then change what you like."
	templates.item_selected.connect(func(p_index: int) -> void:
		if p_index > 0:
			_apply_template(templates.get_item_text(p_index))
			templates.select(0))
	name_row.add_child(templates)

	if not p_dir.is_empty():
		var note := _label(column, "Changes reshape the ground you haven't edited; edited ground stays as it is (Reset terrain edits makes it all new).")
		note.theme_type_variation = "SmallLabel"
		note.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART

	# Which settings the tabs show: the world's own, or a biome's.
	var biome_bar := HBoxContainer.new()
	biome_bar.add_theme_constant_override("separation", 10)
	column.add_child(biome_bar)
	_biome_bar = biome_bar
	_label(biome_bar, "Editing").custom_minimum_size.x = 80
	_biome_pick = OptionButton.new()
	_biome_pick.custom_minimum_size.x = 280
	_biome_pick.tooltip_text = "The world's own settings, or a biome's: a biome has the world's settings but for what you change while it's picked here (marked; Reset puts one back)."
	_biome_pick.item_selected.connect(func(p_index: int) -> void: _edit_biome(p_index - 1))
	biome_bar.add_child(_biome_pick)
	var biome_note := _label(biome_bar, "")
	biome_note.theme_type_variation = "SmallLabel"
	biome_note.name = "Note"
	biome_note.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	biome_note.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART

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
		# Top of the tab: which biome is being edited (hidden for the
		# world's own), and its Randomize.
		var bar := HBoxContainer.new()
		bar.add_theme_constant_override("separation", 10)
		holder.add_child(bar)
		var marker := PanelContainer.new()
		marker.tooltip_text = "This tab shows the biome's settings: changes go to it only. Pick the world's own under Editing to change the whole world's."
		var marker_label := Label.new()
		marker_label.name = "Text"
		marker.add_child(marker_label)
		bar.add_child(marker)
		_edit_markers.append(marker)
		var bar_spacer := Control.new()
		bar_spacer.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		bar.add_child(bar_spacer)
		if not group in WorldSettings.LIST_GROUPS and group != "World":
			# Just this tab's settings somewhere random (Surprise me: all of them).
			var randomize_button := _button(bar, "Randomize " + group.to_lower(), _surprise.bind(group), 0)
			randomize_button.tooltip_text = "This tab's settings somewhere random; the other tabs stay as they are."
		var grid := GridContainer.new()
		grid.columns = 2
		grid.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		grid.add_theme_constant_override("h_separation", 16)
		grid.add_theme_constant_override("v_separation", 8)
		holder.add_child(grid)
		grids[group] = grid
		if group == "Biomes":
			_biome_box = VBoxContainer.new()
			_biome_box.add_theme_constant_override("separation", 8)
			holder.add_child(_biome_box)
			holder.move_child(_biome_box, grid.get_index())
		elif group == "Features":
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
		elif group == "Sky":
			# Day and night's phases (day_cycle.gd), under the tab's rows.
			_phase_box = VBoxContainer.new()
			_phase_box.add_theme_constant_override("separation", 8)
			holder.add_child(_phase_box)
			_label(_phase_box, "Day and night: the phases, in order, round and round", 22)
			_phase_list = RuleList.new()
			_phase_list.move_tip = "The phases come in this order, then start again from the top."
			_phase_box.add_child(_phase_list)
			_phase_list.setup("Add phase", "No phases: a day, then a night.",
					WorldSettings.PHASE_KINDS, WorldSettings.PHASE_FIELDS, _extras.day_phases, WorldSettings.new_phase, _block_icon)
		elif group == "Orbits":
			# The map of suns, planets and moons (orbit_editor.gd) filling the
			# tab (no scrolling), its buttons in the top row, the tab's rows its
			# System page.
			scroll.vertical_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
			holder.size_flags_vertical = Control.SIZE_EXPAND_FILL
			holder.add_theme_constant_override("separation", 6)
			bar_spacer.visible = false
			_orbit_editor = OrbitEditor.new()
			holder.add_child(_orbit_editor)
			_orbit_editor.setup(_extras, bar)
			_orbit_editor.adopt_system(grid)
	for entry in WorldSettings.SETTINGS:
		_add_row(grids[entry.group], entry)
	_rebuild_biomes()
	_refresh_rows()

	var bottom := HBoxContainer.new()
	bottom.add_theme_constant_override("separation", 10)
	column.add_child(bottom)
	_button(bottom, "Create" if p_dir.is_empty() else "Save", _save_editor, 140)
	_button(bottom, "Cancel", _show_worlds, 120)
	var spacer := Control.new()
	spacer.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	bottom.add_child(spacer)
	_button(bottom, "Surprise me", _surprise.bind(""), 150).tooltip_text = "Every setting on every tab somewhere random (try it a few times; each tab's Randomize does just that tab)."
	_button(bottom, "Defaults", _reset_defaults, 120).tooltip_text = "Every setting back to the usual for this kind of world (keeps the seed and the kind)."
	if not p_dir.is_empty():
		var reset := _button(bottom, "Reset terrain edits", _reset_edits, 200)
		reset.tooltip_text = "Undo every change to the ground: it's all generated again."
		reset.disabled = not Worlds.has_edits(p_dir)
	_set_screen(margin)


var _tabs: TabContainer  # the editor's (a tab with nothing that applies is hidden)
var _feature_list: RuleList
var _entity_list: RuleList
var _phase_list: RuleList  # the Sky tab's day and night
var _orbit_editor: OrbitEditor  # the Orbits tab's map
var _phase_box: VBoxContainer  # it and its heading (only with day and night on, editing the world's own)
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
	var own = _biome_changes(p_entry)
	if own != null and own.has(p_entry.key):
		return own[p_entry.key]
	return _base_value(p_entry)


## The world's own value (what a biome follows).
func _base_value(p_entry: Dictionary):
	var target: Dictionary = _settings if p_entry.store == "gen" else _extras
	return target.get(p_entry.key, p_entry.default)


## The edited biome's changes where p_entry's would be (null: the world's
## own are being edited, or it's one of the whole world's).
func _biome_changes(p_entry: Dictionary):
	if _biome < 0 or _biome >= _biome_list().size() or WorldSettings.is_world_wide(p_entry):
		return null
	var b: Dictionary = _biome_list()[_biome]
	var store := "gen" if p_entry.store == "gen" else "extra"
	if not b.get(store) is Dictionary:
		b[store] = {}
	return b[store]


func _biome_list() -> Array:
	if not _extras.get("biomes") is Array:
		_extras["biomes"] = []
	return _extras.biomes


func _set_value(p_entry: Dictionary, p_value) -> void:
	var own = _biome_changes(p_entry)
	if own != null:
		# A biome keeps only what differs from the world's.
		if p_value == _base_value(p_entry):
			own.erase(p_entry.key)
		else:
			own[p_entry.key] = p_value
		_mark_rows.call_deferred()
		if p_entry.key in WorldSettings.deciding_keys():
			_refresh_rows.call_deferred()
		return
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
	# (A biome's: back to the world's own.)
	var reset := Button.new()
	reset.text = "Reset"
	reset.tooltip_text = "Back to the world's own setting."
	reset.visible = false
	reset.pressed.connect(func() -> void:
		var own = _biome_changes(p_entry)
		if own != null:
			own.erase(p_entry.key)
		setter.call(_value(p_entry))
		_refresh_rows())
	holder.add_child(reset)
	_rows.append([p_entry, label, holder, setter, reset, locked])


## Shows only the rows that apply (a ground world's or the islands', a
## feature's when it's on).
func _refresh_rows() -> void:
	var has_biomes := not _biome_list().is_empty()
	for row in _rows:
		var entry: Dictionary = row[0]
		var shown: bool = WorldSettings.applies(entry, _value) and (entry.group != "Biomes" or has_biomes)
		row[1].visible = shown
		row[2].visible = shown
	if _phase_box != null and is_instance_valid(_phase_box):
		_phase_box.visible = bool(_extras.get("day_cycle", false)) and int(_extras.get("sky_mode", 0)) == 0 and _biome < 0
	_mark_rows()
	if _tabs != null and is_instance_valid(_tabs):
		for i in _tabs.get_tab_count():
			if _tabs.get_tab_control(i).name in WorldSettings.LIST_GROUPS:
				continue  # (lists: always there)
			var any := false
			for row in _rows:
				if row[0].group == _tabs.get_tab_control(i).name and row[1].visible:
					any = true
			_tabs.set_tab_hidden(i, not any)


## Marks the edited biome's changes (and greys out what's the whole
## world's while a biome is being edited).
func _mark_rows() -> void:
	_update_edit_markers()
	for row in _rows:
		var entry: Dictionary = row[0]
		var own = _biome_changes(entry)
		var changed: bool = own != null and own.has(entry.key)
		row[1].text = ("* " if changed else "") + entry.label
		row[1].modulate = Color(1.0, 0.85, 0.45) if changed else Color.WHITE
		row[4].visible = changed
		var shared := _biome >= 0 and WorldSettings.is_world_wide(entry)
		_set_enabled(row[2], not row[5] and not shared)
		row[2].modulate.a = 0.45 if shared else 1.0


## Each tab's marker: the biome being edited, in its colour (none for the
## world's own).
func _update_edit_markers() -> void:
	var list := _biome_list()
	var b: Dictionary = list[_biome] if _biome >= 0 and _biome < list.size() else {}
	var color: Color = b.get("color", Color.WHITE) if b.get("color") is Color else Color.WHITE
	for marker in _edit_markers:
		if not is_instance_valid(marker):
			continue
		marker.visible = not b.is_empty()
		if b.is_empty():
			continue
		var style := StyleBoxFlat.new()
		style.bg_color = Color(color, 0.3)
		style.border_color = color
		style.set_border_width_all(2)
		style.set_corner_radius_all(6)
		style.content_margin_left = 12
		style.content_margin_right = 12
		style.content_margin_top = 4
		style.content_margin_bottom = 4
		marker.add_theme_stylebox_override("panel", style)
		marker.get_node("Text").text = "Editing biome: %s" % str(b.get("name", "Biome"))


## Turns a row's controls on or off.
func _set_enabled(p_holder: Control, p_on: bool) -> void:
	for c in p_holder.get_children():
		if c is BaseButton:
			c.disabled = not p_on
		elif c is Range:
			c.editable = p_on
		elif c is LineEdit:
			c.editable = p_on


## Edits a biome's settings (p_index in _extras.biomes; -1: the world's own).
func _edit_biome(p_index: int) -> void:
	_biome = p_index if p_index < _biome_list().size() else -1
	if _biome_pick != null:
		_biome_pick.select(_biome + 1)
	var note: Label = _biome_bar.get_node("Note")
	note.text = "" if _biome < 0 else "Changes go to this biome only (marked). Greyed out: the whole world's."
	_reload_rows()


## The Biomes tab's list, the Editing picker and the lists' "In biomes".
func _rebuild_biomes() -> void:
	var list := _biome_list()
	if _biome >= list.size():
		_biome = -1
	for child in _biome_box.get_children():
		child.queue_free()
	var bar := HBoxContainer.new()
	bar.add_theme_constant_override("separation", 10)
	_biome_box.add_child(bar)
	var add := _button(bar, "Add biome", func() -> void:
		var hue := randf()
		var b := Biomes.new_biome(list, "Biome %d" % (list.size() + 1), Color.from_hsv(hue, 0.55, 0.85))
		list.append(b)
		_rebuild_biomes()
		_edit_biome(list.size() - 1), 160)
	add.disabled = list.size() >= Biomes.MAX
	add.tooltip_text = "A new biome: the world's settings to start with; then change what you like on any tab while it's picked under Editing (up to %d)." % Biomes.MAX
	var help := _label(bar, "No biomes: the world is all one. A biome is a part of the world with its own ground, blocks, sky, features and creatures." if list.is_empty()
			else "Each biome follows the world's own settings but for what it changes. Pick one under Editing (above) to change it.")
	help.theme_type_variation = "SmallLabel"
	help.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	help.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	for i in list.size():
		var b: Dictionary = list[i]
		var row := HBoxContainer.new()
		row.add_theme_constant_override("separation", 10)
		_biome_box.add_child(row)
		var swatch := ColorPickerButton.new()
		swatch.custom_minimum_size = Vector2(48, 32)
		swatch.edit_alpha = false
		swatch.color = b.get("color", Color.WHITE) if b.get("color") is Color else Color.WHITE
		swatch.color_changed.connect(func(c: Color) -> void:
			b.color = c
			_biome_pick.set_item_icon(i + 1, _swatch(c))
			_update_edit_markers())
		row.add_child(swatch)
		var name_edit := LineEdit.new()
		name_edit.text = str(b.get("name", "Biome"))
		name_edit.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		name_edit.text_changed.connect(func(t: String) -> void:
			b.name = t
			_biome_pick.set_item_text(i + 1, t)
			_update_edit_markers())
		name_edit.focus_exited.connect(_update_rule_biomes)
		row.add_child(name_edit)
		_button(row, "Edit", _edit_biome.bind(i), 90).tooltip_text = "Show this biome's settings on the tabs."
		var copy := _button(row, "Copy", func() -> void:
			var c: Dictionary = Biomes.new_biome(list, str(b.get("name", "Biome")) + " copy", b.color)
			c.gen = (b.get("gen", {}) as Dictionary).duplicate(true)
			c.extra = (b.get("extra", {}) as Dictionary).duplicate(true)
			list.append(c)
			_rebuild_biomes(), 90)
		copy.disabled = list.size() >= Biomes.MAX
		_button(row, "Remove", func() -> void:
			_ask("Remove the biome \"%s\"?" % str(b.get("name", "")), "Remove", func() -> void:
				var at := list.find(b)
				if at < 0:
					return
				list.remove_at(at)
				if _biome == at:
					_biome = -1
				elif _biome > at:
					_biome -= 1
				_rebuild_biomes()
				_edit_biome(_biome)), 110)
	# The picker.
	_biome_pick.clear()
	_biome_pick.add_item(Biomes.BASE_NAME)
	for b in list:
		_biome_pick.add_icon_item(_swatch(b.get("color", Color.WHITE) if b.get("color") is Color else Color.WHITE), str(b.get("name", "Biome")))
	_biome_pick.select(_biome + 1)
	_biome_bar.visible = not list.is_empty()
	_update_rule_biomes()
	_refresh_rows()


func _update_rule_biomes() -> void:
	var choices := Biomes.choices(_extras)
	for list in [_feature_list, _entity_list]:
		if list != null and is_instance_valid(list):
			list.set_biomes(choices)


func _swatch(p_color: Color) -> Texture2D:
	var image := Image.create(16, 16, false, Image.FORMAT_RGB8)
	image.fill(p_color)
	return ImageTexture.create_from_image(image)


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


## Surprise me (every tab), or a tab's Randomize (p_group: just it).
func _surprise(p_group := "") -> void:
	var rng := RandomNumberGenerator.new()
	rng.randomize()
	if _biome >= 0:
		# A biome's: its settings somewhere random, kept as its changes.
		var gen := _settings.duplicate(true)
		var extra := _extras.duplicate(true)
		for entry in WorldSettings.SETTINGS:
			var into: Dictionary = gen if entry.store == "gen" else extra
			into[entry.key] = _value(entry)
		WorldSettings.surprise(gen, extra, rng, p_group)
		for entry in WorldSettings.SETTINGS:
			if WorldSettings.is_world_wide(entry) or entry.get("create_only", false):
				continue
			var from: Dictionary = gen if entry.store == "gen" else extra
			_set_value(entry, from.get(entry.key, entry.default))
		_reload_rows()
		return
	var keep := {}
	for entry in WorldSettings.SETTINGS:
		if entry.get("create_only", false) or entry.key == "world_type":
			keep[entry.key] = _value(entry)
	WorldSettings.surprise(_settings, _extras, rng, p_group)
	_settings.merge(keep, true)
	_reload_rows()


## A template's settings (WorldSettings.TEMPLATES) over the defaults,
## keeping the seed (and an existing world's size and height).
func _apply_template(p_name: String) -> void:
	var template: Dictionary = WorldSettings.TEMPLATES[p_name]
	var seed_value = _settings.get("seed", 1)
	var keep := {}
	if not _editing.is_empty():
		for entry in WorldSettings.SETTINGS:
			if entry.get("create_only", false):
				keep[entry.key] = _value(entry)
	_settings.merge(WorldSettings.default_settings(), true)
	var kind := int(template.gen.get("world_type", WorldSettings.TERRAIN))
	_settings.world_type = kind
	WorldSettings.apply_kind_defaults(_settings, kind)
	_settings.merge(template.gen, true)
	_settings.merge(keep, true)
	_settings.seed = seed_value
	var features: Array = _extras.get("features", [])
	var entities: Array = _extras.get("entities", [])
	var biomes: Array = _biome_list()
	var phases: Array = _extras.get("day_phases", WorldSettings.default_phases())
	var orbit_keep := {}
	for key in ["orbit_bodies", "orbit_home"]:
		if _extras.has(key):
			orbit_keep[key] = _extras[key]
	_extras = WorldSettings.default_extras()
	_extras.merge(template.extra, true)
	_extras.features = features  # (the lists stay)
	_extras.entities = entities
	_extras.biomes = biomes
	_extras.day_phases = phases
	_extras.merge(orbit_keep, true)  # (the map stays too)
	if _orbit_editor != null and is_instance_valid(_orbit_editor):
		_orbit_editor.set_extras(_extras)
	_reload_rows()


func _reset_defaults() -> void:
	if _biome >= 0:
		# A biome's: all of it the world's own again.
		var b: Dictionary = _biome_list()[_biome]
		b.gen = {}
		b.extra = {}
		_reload_rows()
		return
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
		_phase_list.set_rules(_extras.day_phases)
		_orbit_editor.set_extras(_extras)
	_biome = -1
	_rebuild_biomes()
	_edit_biome(-1)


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
