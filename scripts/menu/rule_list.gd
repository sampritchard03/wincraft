extends VBoxContainer
## An editable list of rules, for the world menu's Features and Entities
## tabs (main_menu.gd): each rule a kind (picked from a dropdown when it's
## added) and its settings, in a box of its own with a Remove button. The
## settings are described like world_settings.gd's SETTINGS (FEATURE_FIELDS,
## ENTITY_FIELDS, PHASE_FIELDS): kinds "float", "int", "bool", "enum", "flags" (any of
## its options ticked; none: its "none" text), "color", "text" (a line of
## text; "only" [key, "set"]: shown once that's filled in), "blocks" (a
## list of block names; none: any) and "biomes" (a list of biome ids, of
## set_biomes()'s; none: everywhere. Hidden while there are no biomes).
##
## The rules are edited in place (the Array given to setup()).

const WorldSettings := preload("res://scripts/menu/world_settings.gd")

var _fields: Array = []
var _kinds: Array = []  # [[label, kind]...]
var _rules: Array = []
var _make_rule: Callable  # (kind) -> a new rule
var _block_icon: Callable  # (block name) -> Texture2D or null
var _list: VBoxContainer
var _add: OptionButton
var _bar: HBoxContainer
var _empty_text := ""
var _biomes: Array = []  # [[name, id]...]: the world's own (id 0) first
## The Up and Down buttons' tip (what the order means).
var move_tip := "Earlier ones get first pick of the ground."


## p_rules: the list to edit (in place). p_make_rule(kind): a new rule's
## settings.
func setup(p_add_text: String, p_empty_text: String, p_kinds: Array, p_fields: Array, p_rules: Array,
		p_make_rule: Callable, p_block_icon: Callable) -> void:
	_fields = p_fields
	_rules = p_rules
	_make_rule = p_make_rule
	_block_icon = p_block_icon
	_empty_text = p_empty_text
	add_theme_constant_override("separation", 10)
	_bar = HBoxContainer.new()
	_bar.add_theme_constant_override("separation", 8)
	add_child(_bar)
	_add = OptionButton.new()
	_add.custom_minimum_size.x = 260
	_bar.add_child(_add)
	var add_button := Button.new()
	add_button.text = p_add_text
	add_button.pressed.connect(func() -> void:
		if _add.selected < 0 or _kinds.is_empty():
			return
		_rules.append(_make_rule.call(_kinds[_add.selected][1]))
		_rebuild())
	_bar.add_child(add_button)
	_list = VBoxContainer.new()
	_list.add_theme_constant_override("separation", 10)
	add_child(_list)
	set_kinds(p_kinds)


## A button beside Add (Import...).
func add_bar_button(p_text: String, p_tip: String, p_pressed: Callable) -> Button:
	var button := Button.new()
	button.text = p_text
	button.tooltip_text = p_tip
	button.pressed.connect(p_pressed)
	_bar.add_child(button)
	return button


func set_kinds(p_kinds: Array, p_select := "") -> void:
	_kinds = p_kinds
	_add.clear()
	for kind in _kinds:
		_add.add_item(kind[0])
		if kind[1] == p_select:
			_add.select(_add.item_count - 1)
	_rebuild()


## The biomes a rule can be limited to ([[name, id]...]).
func set_biomes(p_biomes: Array) -> void:
	_biomes = p_biomes
	_rebuild()


## A different list (Defaults made a new one).
func set_rules(p_rules: Array) -> void:
	_rules = p_rules
	_rebuild()


func _rebuild() -> void:
	for child in _list.get_children():
		child.queue_free()
	if _rules.is_empty():
		var none := Label.new()
		none.text = _empty_text
		none.modulate = Color(1, 1, 1, 0.6)
		_list.add_child(none)
	for i in _rules.size():
		if _rules[i] is Dictionary:
			_list.add_child(_card(_rules[i]))


func _kind_label(p_kind: String) -> String:
	for kind in _kinds:
		if kind[1] == p_kind:
			return kind[0]
	return p_kind.get_file().get_basename().capitalize() + " (missing: not on this computer)"


func _card(p_rule: Dictionary) -> Control:
	var panel := PanelContainer.new()
	var box := VBoxContainer.new()
	box.add_theme_constant_override("separation", 6)
	panel.add_child(box)
	var head := HBoxContainer.new()
	box.add_child(head)
	var title := Label.new()
	title.text = _kind_label(str(p_rule.get("kind", "")))
	title.add_theme_font_size_override("font_size", 22)
	title.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	head.add_child(title)
	for move in [[-1, "Up"], [1, "Down"]]:
		var b := Button.new()
		b.text = move[1]
		b.tooltip_text = move_tip
		b.pressed.connect(func() -> void:
			var at := _rules.find(p_rule)
			var to: int = at + move[0]
			if at >= 0 and to >= 0 and to < _rules.size():
				_rules.remove_at(at)
				_rules.insert(to, p_rule)
				_rebuild())
		head.add_child(b)
	var remove := Button.new()
	remove.text = "Remove"
	remove.pressed.connect(func() -> void:
		_rules.erase(p_rule)
		_rebuild())
	head.add_child(remove)
	var grid := GridContainer.new()
	grid.columns = 2
	grid.add_theme_constant_override("h_separation", 16)
	grid.add_theme_constant_override("v_separation", 6)
	box.add_child(grid)
	var rows := []  # [field, label, holder]
	var refresh := func() -> void:
		for row in rows:
			var shown: bool = WorldSettings.field_applies(row[0], p_rule) and (row[0].kind != "biomes" or _biomes.size() > 1)
			row[1].visible = shown
			row[2].visible = shown
	for field in _fields:
		var row := _field_row(grid, field, p_rule, refresh)
		rows.append([field, row[0], row[1]])
	refresh.call()
	return panel


## A row for one setting: [label, holder].
func _field_row(p_grid: GridContainer, p_field: Dictionary, p_rule: Dictionary, p_refresh: Callable) -> Array:
	var label := Label.new()
	label.text = p_field.label
	label.tooltip_text = p_field.get("tip", "")
	label.mouse_filter = Control.MOUSE_FILTER_PASS
	label.custom_minimum_size.x = 300
	p_grid.add_child(label)
	var holder := HBoxContainer.new()
	holder.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	holder.tooltip_text = label.tooltip_text
	p_grid.add_child(holder)
	var key: String = p_field.key
	var set_value := func(v) -> void:
		p_rule[key] = v
		p_refresh.call()
	match p_field.kind:
		"float", "int":
			var is_int: bool = p_field.kind == "int"
			var slider := HSlider.new()
			slider.min_value = p_field.min
			slider.max_value = p_field.max
			slider.step = p_field.step
			slider.scrollable = false
			slider.size_flags_horizontal = Control.SIZE_EXPAND_FILL
			slider.size_flags_vertical = Control.SIZE_SHRINK_CENTER
			var spin := SpinBox.new()
			spin.min_value = p_field.min
			spin.max_value = p_field.max
			spin.step = p_field.step
			spin.allow_greater = true
			spin.allow_lesser = true
			spin.custom_minimum_size.x = 110
			var v := float(p_rule.get(key, p_field.get("default", p_field.min)))  # (a rule from before the field: its default)
			slider.set_value_no_signal(v)
			spin.set_value_no_signal(v)
			slider.value_changed.connect(func(x: float) -> void:
				spin.set_value_no_signal(x)
				set_value.call(int(x) if is_int else x))
			spin.value_changed.connect(func(x: float) -> void:
				slider.set_value_no_signal(x)
				set_value.call(int(x) if is_int else x))
			holder.add_child(slider)
			holder.add_child(spin)
		"text":
			var edit := LineEdit.new()
			edit.custom_minimum_size.x = 260
			edit.text = str(p_rule.get(key, p_field.get("default", "")))
			edit.placeholder_text = "(none)"
			edit.text_changed.connect(func(t: String) -> void: set_value.call(t.strip_edges()))
			holder.add_child(edit)
		"bool":
			var check := CheckBox.new()
			check.text = "On"
			check.button_pressed = bool(p_rule.get(key, false))
			check.toggled.connect(func(on: bool) -> void: set_value.call(on))
			holder.add_child(check)
		"enum":
			var option := OptionButton.new()
			for o in p_field.options:
				option.add_item(o[0])
				if o[1] == int(p_rule.get(key, 0)):
					option.select(option.item_count - 1)
			option.item_selected.connect(func(i: int) -> void: set_value.call(p_field.options[i][1]))
			holder.add_child(option)
		"color":
			var picker := ColorPickerButton.new()
			picker.edit_alpha = false
			picker.custom_minimum_size = Vector2(120, 30)
			picker.color = p_rule.get(key, Color.WHITE) if p_rule.get(key) is Color else Color.WHITE
			picker.color_changed.connect(func(c: Color) -> void: set_value.call(c))
			holder.add_child(picker)
		"blocks":
			var button := MenuButton.new()
			button.flat = false
			button.custom_minimum_size.x = 260
			var popup := button.get_popup()
			popup.hide_on_checkable_item_selection = false
			var names := SculptTerrain.get_material_names()
			var chosen: Array = p_rule.get(key, [])
			for i in names.size():
				var icon = _block_icon.call(names[i])
				if icon != null:
					popup.add_icon_check_item(icon, names[i].capitalize(), i)
				else:
					popup.add_check_item(names[i].capitalize(), i)
				popup.set_item_checked(i, chosen.has(names[i]))
			var describe := func() -> void:
				var list: Array = p_rule.get(key, [])
				var shown := []
				for n in list:
					shown.append(str(n).capitalize())
				button.text = "Any block" if shown.is_empty() else ", ".join(shown)
			describe.call()
			popup.id_pressed.connect(func(id: int) -> void:
				var at := popup.get_item_index(id)
				popup.set_item_checked(at, not popup.is_item_checked(at))
				var list := []
				for j in names.size():
					if popup.is_item_checked(j):
						list.append(names[j])
				set_value.call(list)
				describe.call())
			holder.add_child(button)
		"biomes":
			var button := MenuButton.new()
			button.flat = false
			button.custom_minimum_size.x = 260
			var popup := button.get_popup()
			popup.hide_on_checkable_item_selection = false
			var chosen: Array = p_rule.get(key, [])
			for b in _biomes:
				popup.add_check_item(b[0], b[1])
				popup.set_item_checked(popup.item_count - 1, chosen.has(b[1]))
			var describe := func() -> void:
				var shown := []
				for b in _biomes:
					if (p_rule.get(key, []) as Array).has(b[1]):
						shown.append(b[0])
				button.text = "Everywhere" if shown.is_empty() else ", ".join(shown)
			describe.call()
			popup.id_pressed.connect(func(id: int) -> void:
				var at := popup.get_item_index(id)
				popup.set_item_checked(at, not popup.is_item_checked(at))
				var list := []
				for j in popup.item_count:
					if popup.is_item_checked(j):
						list.append(popup.get_item_id(j))
				set_value.call(list)
				describe.call())
			holder.add_child(button)
		"flags":
			# Any of the field's options ([[label, value]...]) ticked; none:
			# its "none" text.
			var button := MenuButton.new()
			button.flat = false
			button.custom_minimum_size.x = 260
			var popup := button.get_popup()
			popup.hide_on_checkable_item_selection = false
			var options: Array = p_field.options
			var chosen: Array = p_rule.get(key, [])
			for i in options.size():
				popup.add_check_item(options[i][0], i)
				popup.set_item_checked(i, chosen.has(options[i][1]))
			var describe := func() -> void:
				var shown := []
				for o in options:
					if (p_rule.get(key, []) as Array).has(o[1]):
						shown.append(o[0])
				button.text = str(p_field.get("none", "Any")) if shown.is_empty() else ", ".join(shown)
			describe.call()
			popup.id_pressed.connect(func(id: int) -> void:
				var at := popup.get_item_index(id)
				popup.set_item_checked(at, not popup.is_item_checked(at))
				var list := []
				for j in options.size():
					if popup.is_item_checked(j):
						list.append(options[j][1])
				set_value.call(list)
				describe.call())
			holder.add_child(button)
	return [label, holder]
