extends Control
## The pause menu (Esc in the game, world.gd open_pause_menu()): Resume
## (or Esc again), Quit to title, Quit the game. Pauses the game while open
## when playing alone; with others (hosting, joined) the world goes on.

const UiSkin := preload("res://scripts/ui/ui_skin.gd")

var world: Node
var _resume: Button


func _init(p_world: Node) -> void:
	world = p_world
	name = "PauseMenu"
	process_mode = Node.PROCESS_MODE_ALWAYS  # (works while the game is paused)
	set_anchors_preset(Control.PRESET_FULL_RECT)
	theme = UiSkin.make_theme()
	visible = false

	var shade := ColorRect.new()
	shade.color = Color(0, 0, 0, 0.45)
	shade.set_anchors_preset(Control.PRESET_FULL_RECT)
	add_child(shade)

	var center := CenterContainer.new()
	center.set_anchors_preset(Control.PRESET_FULL_RECT)
	add_child(center)
	var panel := PanelContainer.new()
	center.add_child(panel)
	var box := VBoxContainer.new()
	box.add_theme_constant_override("separation", 10)
	panel.add_child(box)
	var title := Label.new()
	title.text = "Paused"
	title.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	title.add_theme_font_size_override("font_size", 28)
	box.add_child(title)
	_resume = _button(box, "Resume", close)
	_button(box, "Quit to title", func(): world.quit_to_title())
	_button(box, "Quit game", _quit_game)


func _button(p_parent: Control, p_text: String, p_pressed: Callable) -> Button:
	var b := Button.new()
	b.text = p_text
	b.custom_minimum_size = Vector2(260, 44)
	b.pressed.connect(p_pressed)
	p_parent.add_child(b)
	return b


func open() -> void:
	visible = true
	if world.network.mode == world.Network.Mode.OFFLINE:
		get_tree().paused = true
	Input.mouse_mode = Input.MOUSE_MODE_VISIBLE
	_resume.grab_focus()


func close() -> void:
	visible = false
	get_tree().paused = false
	if world.touch == null:
		Input.mouse_mode = world.play_mouse_mode()


func _input(event: InputEvent) -> void:
	if visible and event is InputEventKey and event.pressed and not event.echo and event.physical_keycode == KEY_ESCAPE:
		close()
		get_viewport().set_input_as_handled()


func _quit_game() -> void:
	get_tree().paused = false
	# As closing the window does: world.gd saves on the close request.
	world.propagate_notification(NOTIFICATION_WM_CLOSE_REQUEST)
	get_tree().quit()
