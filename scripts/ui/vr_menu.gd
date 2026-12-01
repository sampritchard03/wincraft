extends Node3D
## The hand menu (VR: vr.gd). A panel held above the menu hand (the left,
## unless left-handed), facing you: Y or the left menu button shows and
## hides it. Point at it with the other hand and pull the trigger to click;
## its stick scrolls. Tabs: the tools with the brush's radius and strength,
## materials and colours, the brush settings (the N menu's own panel,
## brush_panel.gd), and VR's settings.
##
## It's ordinary GUI in a SubViewport, drawn on a quad: the pointer's ray
## meets the quad, and becomes mouse events pushed into the viewport.

const UiSkin := preload("res://scripts/ui/ui_skin.gd")
const BrushPanel := preload("res://scripts/ui/brush_panel.gd")

const PIXELS := Vector2i(920, 700)
const WIDTH := 0.44  # metres
const FONT_SIZE := 22

var vr: Node  # vr.gd
var world: Node  # world.gd
var viewport: SubViewport
var quad: MeshInstance3D
var cursor: MeshInstance3D
## Where the pointer meets the panel (world), or null.
var pointer_point = null
var _pixel := Vector2.ZERO
## The trigger went down on the panel and is still held.
var clicking := false
var _scroll := 0.0

var _tool_buttons := {}  # tool -> Button
var _material_buttons: Array[Button] = []
var _radius: HSlider
var _strength: HSlider
var _radius_label: Label
var _strength_label: Label
var _invert: CheckButton
var _tip: CheckButton
var _status: Label
var _color_picker: ColorPicker
var _brush_panel: Control
var _render_scale: HSlider
var _render_label: Label
var _body: HSlider
var _body_label: Label
var _arm: HSlider
var _arm_label: Label
var _size: HSlider
var _size_label: Label
var _snap: OptionButton
var _left_handed: CheckButton
var _shadows: CheckButton
const SNAP_ANGLES := [0.0, 22.5, 30.0, 45.0, 90.0]


func _init(p_vr: Node) -> void:
	vr = p_vr
	world = p_vr.world
	name = "HandMenu"
	visible = false
	viewport = SubViewport.new()
	viewport.size = PIXELS
	viewport.transparent_bg = false
	viewport.gui_embed_subwindows = true  # (the option lists' popups, in the panel)
	viewport.handle_input_locally = true
	viewport.render_target_update_mode = SubViewport.UPDATE_DISABLED
	add_child(viewport)
	_build()

	quad = MeshInstance3D.new()
	var mesh := QuadMesh.new()
	mesh.size = Vector2(1.0, float(PIXELS.y) / PIXELS.x)
	quad.mesh = mesh
	var mat := StandardMaterial3D.new()
	mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	mat.cull_mode = BaseMaterial3D.CULL_DISABLED
	mat.albedo_texture = viewport.get_texture()
	mat.texture_filter = BaseMaterial3D.TEXTURE_FILTER_LINEAR_WITH_MIPMAPS
	quad.material_override = mat
	quad.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	add_child(quad)

	cursor = MeshInstance3D.new()
	var dot := SphereMesh.new()
	dot.radius = 0.5
	dot.height = 1.0
	cursor.mesh = dot
	var dot_mat := StandardMaterial3D.new()
	dot_mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	dot_mat.albedo_color = Color(1.0, 0.6, 0.2)
	cursor.material_override = dot_mat
	cursor.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	cursor.top_level = true
	cursor.visible = false
	add_child(cursor)


func toggle() -> void:
	visible = not visible
	viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS if visible else SubViewport.UPDATE_DISABLED
	if visible:
		_refresh(true)
		_place()
	else:
		press(false)
		cursor.visible = false
		pointer_point = null


func _process(_delta: float) -> void:
	if not visible:
		return
	_place()
	_refresh(false)


## Above the menu hand, facing the head (in front of the head without
## controllers).
func _place() -> void:
	var s: float = vr.scale
	var to_world: Transform3D = vr.origin.global_transform
	var head: Vector3 = to_world * vr.head.transform.origin
	var hand: XRController3D = vr.controllers[vr._menu_hand()]
	var at: Vector3
	if hand.get_has_tracking_data():
		at = to_world * hand.transform.origin + Vector3.UP * 0.2 * s
		at += (head - at).normalized() * 0.04 * s
	else:
		var forward: Vector3 = -(to_world.basis * vr.head.transform.basis).z
		forward.y = 0.0
		at = head + forward.normalized() * 0.5 * s + Vector3.DOWN * 0.15 * s
	var away := at - head  # (the quad's front, +z, faces the head)
	if away.length() < 1e-4:
		return
	var b := Basis.looking_at(away, Vector3.UP)
	global_transform = Transform3D(b.scaled_local(Vector3.ONE * WIDTH * s), at)


## The pointer's ray (world): where it meets the panel, as a pixel, sent
## to the panel as the mouse moving there. Null if it misses.
func pointer(p_from: Vector3, p_dir: Vector3):
	pointer_point = null
	cursor.visible = false
	if not visible:
		return null
	var inv := global_transform.affine_inverse()
	var o := inv * p_from
	var d := inv.basis * p_dir
	if absf(d.z) < 1e-6:
		return null
	var t := -o.z / d.z
	if t < 0.0:
		return null
	var local := o + d * t
	var half := Vector2(0.5, 0.5 * float(PIXELS.y) / PIXELS.x)
	if absf(local.x) > half.x or absf(local.y) > half.y:
		if clicking:
			press(false)
		return null
	var pixel := Vector2((local.x / (2.0 * half.x) + 0.5) * PIXELS.x, (0.5 - local.y / (2.0 * half.y)) * PIXELS.y)
	if pixel != _pixel:
		var motion := InputEventMouseMotion.new()
		motion.position = pixel
		motion.global_position = pixel
		motion.relative = pixel - _pixel
		motion.button_mask = MOUSE_BUTTON_MASK_LEFT if clicking else 0
		_pixel = pixel
		viewport.push_input(motion)
	pointer_point = global_transform * local
	cursor.global_transform = Transform3D(Basis().scaled(Vector3.ONE * 0.01 * vr.scale), pointer_point + global_basis.z.normalized() * 0.002 * vr.scale)
	cursor.visible = true
	return pixel


## The trigger, while pointing at the panel: a left click where it points.
func press(p_down: bool) -> void:
	if p_down == clicking:
		return
	clicking = p_down
	var click := InputEventMouseButton.new()
	click.button_index = MOUSE_BUTTON_LEFT
	click.pressed = p_down
	click.position = _pixel
	click.global_position = _pixel
	click.button_mask = MOUSE_BUTTON_MASK_LEFT if p_down else 0
	viewport.push_input(click)


## The stick, while pointing at the panel: the mouse wheel.
func scroll(p_amount: float, p_delta: float) -> void:
	if absf(p_amount) < 0.3:
		_scroll = 0.0
		return
	_scroll += p_amount * p_delta * 8.0
	while absf(_scroll) >= 1.0:
		var up := _scroll > 0.0
		_scroll -= signf(_scroll)
		for down in [true, false]:
			var wheel := InputEventMouseButton.new()
			wheel.button_index = MOUSE_BUTTON_WHEEL_UP if up else MOUSE_BUTTON_WHEEL_DOWN
			wheel.pressed = down
			wheel.position = _pixel
			wheel.global_position = _pixel
			viewport.push_input(wheel)


# --- The panel ---------------------------------------------------------------

func _build() -> void:
	var theme := UiSkin.make_theme()
	theme.default_font_size = FONT_SIZE
	theme.set_constant("icon_max_width", "Button", 36)
	theme.set_constant("icon_max_width", "OptionButton", 28)
	theme.set_constant("icon_max_width", "PopupMenu", 28)
	var root := PanelContainer.new()
	root.theme = theme
	root.size = PIXELS
	root.custom_minimum_size = PIXELS
	viewport.add_child(root)
	var box := VBoxContainer.new()
	root.add_child(box)
	_status = Label.new()
	_status.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_status.custom_minimum_size = Vector2(PIXELS.x - 40, 0)
	box.add_child(_status)
	var tabs := TabContainer.new()
	tabs.size_flags_vertical = Control.SIZE_EXPAND_FILL
	box.add_child(tabs)
	tabs.add_child(_tools_tab())
	tabs.add_child(_materials_tab())
	tabs.add_child(_brush_tab())
	tabs.add_child(_vr_tab())
	for i in tabs.get_tab_count():
		tabs.set_tab_title(i, ["Tools", "Material", "Brush", "VR"][i])


func _scroll_box() -> ScrollContainer:
	var sc := ScrollContainer.new()
	sc.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	return sc


func _tools_tab() -> Control:
	var sc := _scroll_box()
	var box := VBoxContainer.new()
	box.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	sc.add_child(box)
	var grid := GridContainer.new()
	grid.columns = 4
	box.add_child(grid)
	for t in world.WHEEL_TOOLS:
		var tool_name: String = world.TOOL_NAMES[t]
		var b := Button.new()
		b.text = tool_name
		b.icon = UiSkin.texture(UiSkin.tool_icon(tool_name))
		b.toggle_mode = true
		b.focus_mode = Control.FOCUS_NONE
		b.custom_minimum_size = Vector2(212, 52)
		b.alignment = HORIZONTAL_ALIGNMENT_LEFT
		b.pressed.connect(func() -> void:
			world._set_tool(t)
			_refresh(true))
		grid.add_child(b)
		_tool_buttons[t] = b
	_radius_label = Label.new()
	box.add_child(_radius_label)
	_radius = _slider(box, 1.0, 48.0, 0.5, func(v: float) -> void:
		world.brush_radius = v
		world.radius_target = -1.0)
	_strength_label = Label.new()
	box.add_child(_strength_label)
	_strength = _slider(box, 0.5, 64.0, 0.5, func(v: float) -> void:
		world.brush_strength = v
		world.strength_target = -1.0)
	var row := HBoxContainer.new()
	box.add_child(row)
	_button(row, "Undo", func() -> void: world._undo())
	_button(row, "Redo", func() -> void: world._redo())
	_invert = _toggle(row, "Opposite (Alt)", func(on: bool) -> void: vr.invert = on)
	_tip = _toggle(row, "Brush at hand", func(on: bool) -> void:
		vr.tip_mode = on
		vr.save_settings())
	var keys := Label.new()
	keys.theme_type_variation = "SmallLabel"
	keys.add_theme_font_size_override("font_size", 18)
	keys.text = "Trigger: use the tool.  Grip: the opposite (carve).  Stick: radius / strength.\nA: undo.  B: redo.  Left stick: turn.  Y: this menu."
	box.add_child(keys)
	return _named(sc, "Tools")


func _materials_tab() -> Control:
	var sc := _scroll_box()
	var box := VBoxContainer.new()
	box.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	sc.add_child(box)
	var grid := GridContainer.new()
	grid.columns = 5
	box.add_child(grid)
	var names: PackedStringArray = world.material_names
	for i in names.size() + 1:
		var b := Button.new()
		b.toggle_mode = true
		b.focus_mode = Control.FOCUS_NONE
		b.custom_minimum_size = Vector2(168, 52)
		b.alignment = HORIZONTAL_ALIGNMENT_LEFT
		if i < names.size():
			b.text = names[i].capitalize()
			b.icon = world.block_icon(i)
		else:
			b.text = "Color"
		b.pressed.connect(func() -> void:
			world.block = i
			_refresh(true))
		grid.add_child(b)
		_material_buttons.append(b)
	var label := Label.new()
	label.text = "Color (when \"Color\" is picked):"
	box.add_child(label)
	_color_picker = ColorPicker.new()
	_color_picker.presets_visible = false
	_color_picker.sampler_visible = false
	_color_picker.color_modes_visible = false
	_color_picker.edit_alpha = false
	_color_picker.color = world.paint_color
	_color_picker.color_changed.connect(func(c: Color) -> void:
		world.paint_color = c
		if world.color_picker != null:
			world.color_picker.color = c)
	box.add_child(_color_picker)
	return _named(sc, "Material")


func _brush_tab() -> Control:
	var sc := _scroll_box()
	# The N menu's panel itself (it places itself in its parent: a holder).
	var holder := Control.new()
	_brush_panel = BrushPanel.new(world)
	_brush_panel.visible = true
	holder.add_child(_brush_panel)
	sc.add_child(holder)
	return _named(sc, "Brush")


func _vr_tab() -> Control:
	var sc := _scroll_box()
	var box := VBoxContainer.new()
	box.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	sc.add_child(box)
	_render_label = Label.new()
	box.add_child(_render_label)
	_render_scale = _slider(box, 0.3, 1.2, 0.05, func(v: float) -> void: vr.set_render_scale(v))
	_body_label = Label.new()
	box.add_child(_body_label)
	_body = _slider(box, 0.4, 2.0, 0.05, func(v: float) -> void: vr.set_body_height(v))
	_arm_label = Label.new()
	box.add_child(_arm_label)
	_arm = _slider(box, 1.0, 2.5, 0.05, func(v: float) -> void: vr.set_arm_length(v))
	_size_label = Label.new()
	box.add_child(_size_label)
	_size = _slider(box, 4.0, 160.0, 1.0, func(v: float) -> void: world._set_player_height(v))
	var row := HBoxContainer.new()
	box.add_child(row)
	var label := Label.new()
	label.text = "Snap turn"
	row.add_child(label)
	_snap = OptionButton.new()
	_snap.focus_mode = Control.FOCUS_NONE
	for a in SNAP_ANGLES:
		_snap.add_item("Off" if a == 0.0 else "%s degrees" % str(a))
	_snap.item_selected.connect(func(i: int) -> void:
		vr.snap_degrees = SNAP_ANGLES[i]
		vr.save_settings())
	row.add_child(_snap)
	_left_handed = _toggle(box, "Left-handed (sculpt with the left hand)", func(on: bool) -> void:
		vr.left_handed = on
		vr.save_settings())
	_shadows = _toggle(box, "Shadows", func(on: bool) -> void:
		world.shadows_on = on
		world.terrain.material.set_shader_parameter("shadows_on", on))
	var row2 := HBoxContainer.new()
	box.add_child(row2)
	_button(row2, "Render distance", func() -> void: world.cycle_view_distance())
	_button(row2, "Recenter", vr.recenter)
	_button(row2, "Respawn", func() -> void: world.respawn(world.camera.position))
	_button(row2, "Quit game", func() -> void:
		world._save_player()
		world._save_objects()
		world.terrain.save_world()
		world.get_tree().quit())
	return _named(sc, "VR")


func _named(p_control: Control, p_name: String) -> Control:
	p_control.name = p_name
	return p_control


func _slider(p_box: Container, p_min: float, p_max: float, p_step: float, p_changed: Callable) -> HSlider:
	var slider := HSlider.new()
	slider.min_value = p_min
	slider.max_value = p_max
	slider.step = p_step
	slider.custom_minimum_size = Vector2(600, 40)
	slider.focus_mode = Control.FOCUS_NONE
	slider.value_changed.connect(p_changed)
	p_box.add_child(slider)
	return slider


func _button(p_box: Container, p_text: String, p_pressed: Callable) -> Button:
	var b := Button.new()
	b.text = p_text
	b.focus_mode = Control.FOCUS_NONE
	b.custom_minimum_size = Vector2(0, 52)
	b.pressed.connect(p_pressed)
	p_box.add_child(b)
	return b


func _toggle(p_box: Container, p_text: String, p_toggled: Callable) -> CheckButton:
	var b := CheckButton.new()
	b.text = p_text
	b.focus_mode = Control.FOCUS_NONE
	b.toggled.connect(p_toggled)
	p_box.add_child(b)
	return b


## Shows the settings as they are (the keyboard, the sticks or a loaded file
## may have changed them). p_all: the brush panel too (on opening).
func _refresh(p_all: bool) -> void:
	for t in _tool_buttons:
		(_tool_buttons[t] as Button).set_pressed_no_signal(t == world.tool)
	for i in _material_buttons.size():
		_material_buttons[i].set_pressed_no_signal(i == world.block)
	if not clicking:
		_radius.set_value_no_signal(world.brush_radius)
		_strength.set_value_no_signal(world.brush_strength)
		_render_scale.set_value_no_signal(vr.render_scale)
		_body.set_value_no_signal(vr.body_height)
		_arm.set_value_no_signal(vr.arm_length)
		_size.set_value_no_signal(world.player_height)
	_radius_label.text = "Radius: %.1f voxels" % world.brush_radius
	_strength_label.text = "Strength: %.1f" % world.brush_strength
	_render_label.text = "Render scale: %.2f (lower: faster, blurrier)" % vr.render_scale
	_body_label.text = "Eye height: %.2f m above the ground, standing straight (crouch to go lower)" % vr.body_height
	_arm_label.text = "Arm length: %.2fx your real arms" % vr.arm_length
	_size_label.text = "Your size: %d voxels tall (1 voxel = %.0f cm)" % [roundi(world.player_height), 100.0 / vr.scale]
	_invert.set_pressed_no_signal(vr.invert)
	_tip.set_pressed_no_signal(vr.tip_mode)
	_left_handed.set_pressed_no_signal(vr.left_handed)
	_shadows.set_pressed_no_signal(world.shadows_on)
	_snap.select(maxi(SNAP_ANGLES.find(vr.snap_degrees), 0))
	var notice: String = world.notice if Time.get_ticks_msec() < world.notice_until else ""
	var hint: String = world.info_label.text
	_status.text = "%s   radius %.1f, strength %.1f\n%s" % [world.TOOL_NAMES[world.tool], world.brush_radius, world.brush_strength, notice if not notice.is_empty() else hint.get_slice("\n", 0)]
	if p_all:
		_brush_panel.refresh()
		_brush_panel.position = Vector2.ZERO
		(_brush_panel.get_parent() as Control).custom_minimum_size = _brush_panel.size
