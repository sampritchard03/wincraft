extends Node
## The object editor: press M looking at a ball, frog or other body to edit
## it (M again to leave). The body holds still and a panel and timeline
## appear. The usual tools sculpt and paint it.
##
## Parts: an entity's model can be several rigid parts on joints (a body, a
## head, legs: DensityShape), each its own grid. Click a part's name to make
## it the current part (tinted while it is). "New part here" puts a new,
## empty part on the current one with its joint (pivot) where the crosshair
## goes into the body; then "Brush: gives what it's on to the current part"
## moves what you brush over into it (cutting a model into parts). "Pivot
## here" moves the current part's joint to the crosshair, "Merge away" gives
## its solid back to the part it hangs from. "Brush" also picks whether
## brushes sculpt whichever part they're on (adding: the part most solid
## there) or only the current one. Where parts meet they join smoothly.
##
## Animation: the current part's sliders turn (and move) it about its joint;
## each joint is keyed on tracks of its own ("Parts/head" rotation and
## position), with Auto key as you move a slider; I keys every joint that's
## moved (or keyed already) at the current frame, U removes the keys there,
## Y plays / pauses, , and . step a frame (Shift: to the previous / next
## key). Tab frees the mouse for the panels (settings, animations, export).
## "Plays by itself" picks the animation the body plays on its own when not
## being edited (a ball's "ball1", say): it's saved with the world's objects.
##
## The animations live on the body itself, in its AnimationPlayer (made if
## it has none), so a frog's AnimationTree plays what you make here.
##
## Parts and animation are for entities only (entity.gd: balls, frogs,
## chiggins): a plain physics object (P, Ctrl+O, a piece cut off) is loose
## ground, one shape, so for one the editor shows only its sculpting and
## physics settings.
##
## A frog or chiggin (creatures.gd): what's changed here (its shape, parts,
## animations, facing) is this one's own until "Update others" gives it to
## the rest of its kind, or, marked unique, to those of its kind with the
## same unique name.

const BodyAnimation := preload("res://scripts/editor/body_animation.gd")
const PhysicsObject := preload("res://scripts/objects/physics_object.gd")
const Entity := preload("res://scripts/objects/entities/entity.gd")
const Creatures := preload("res://scripts/objects/entities/creatures.gd")

var world: Node  # world.gd
var active := false
var body: DensityBody3D = null
var make_default_button: Button
var notice := ""  # said in the status line for a while
var notice_until := 0

# What the body was like before editing, put back on leaving.
var was_frozen := false
var anim_tree: AnimationTree = null
var tree_was_active := false
var physics_start := Transform3D()  # where "Physics" was turned on

# Animation.
var player: AnimationPlayer = null
var anim_name := ""
var time := 0.0
var playing := false
var auto_key := true
var fps := 12.0

# Drawing the centre of mass.
var lines: MeshInstance3D
var line_mesh: ImmediateMesh

# Panels.
var ui: Control
var side_panel: PanelContainer
var timeline_panel: PanelContainer
var title_label: Label
var help_label: Label
var status_label: Label
var parts_box: VBoxContainer
var part_buttons: Array[Button] = []
var part_name_edit: LineEdit
var sculpt_select: OptionButton
var current_part := 0  # the part the part buttons and sliders act on
## What brushes do: whichever part they're on, the current part only, or
## give what they're on to the current part.
enum Sculpt { ANY, CURRENT, ASSIGN }
var sculpt_mode := Sculpt.ANY
var kept_targets := {}  # body instance id -> [current part, sculpt mode] when it was last closed
var turn_sliders: Array[HSlider] = []  # the current part's joint, degrees about x, y, z
var move_spins: Array[SpinBox] = []  # and moved (its own units)
var plays_select: OptionButton
var physics_check: CheckBox
var voxel_select: OptionButton
## The voxel sizes offered (finer: more detail, but a smaller object fits:
## MAX_SIZE points a side, 64).
const VOXEL_SIZES := [2.0, 1.0, 0.5, 0.25, 0.125]
var auto_com_check: CheckBox
var autokey_check: CheckBox
var anim_select: OptionButton
var anim_name_edit: LineEdit
var length_spin: SpinBox
var fps_spin: SpinBox
var loop_check: CheckBox
var play_button: Button
var timeline: Timeline
var file_dialog: FileDialog
var facing_row: HBoxContainer
var facing_spin: SpinBox
var pitch_row: HBoxContainer
var pitch_spin: SpinBox
var group_row: Container  # Update others, unique (a creature)
var unique_check: CheckBox
var unique_name_edit: LineEdit
var library_before: AnimationLibrary = null  # a creature's animations when it was opened
var updating_ui := false  # filling the panels in: their signals are ignored
var entity_controls: Array[Control] = []  # shown only for an entity (parts, animation)
var plain_label: Label  # shown instead, for a plain physics object
var seen_shape: DensityShape = null
var seen_parts := -1  # its structure version (parts added, renamed...)
## Dragging the centre of mass (not automatic): pressed on its star, it
## follows the crosshair across the plane facing the camera.
var com_dragging := false
var com_drag_normal := Vector3.ZERO
var com_drag_offset := Vector3.ZERO
var com_drag_before := Vector3.ZERO
var com_drag_was_auto := false


func _ready() -> void:
	line_mesh = ImmediateMesh.new()
	lines = MeshInstance3D.new()
	lines.mesh = line_mesh
	lines.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	var material := StandardMaterial3D.new()
	material.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	material.vertex_color_use_as_albedo = true
	material.no_depth_test = true  # shows through the body
	material.render_priority = 2
	lines.material_override = material
	world.brush_preview.get_parent().add_child.call_deferred(lines)
	_make_panels()


# --- Hooks for world.gd -----------------------------------------------------

## Handles an input event first; true if it was the editor's.
func handle_input(event: InputEvent) -> bool:
	if active and event is InputEventMouseButton and event.button_index == MOUSE_BUTTON_LEFT and world._captured():
		if event.pressed and not com_dragging and is_instance_valid(body) and not body.auto_center_of_mass and _aiming_at_com():
			_begin_com_drag()
			return true
		if not event.pressed and com_dragging:
			_end_com_drag()
			return true
	if event is InputEventKey and event.pressed and not event.echo:
		if get_viewport().gui_get_focus_owner() is LineEdit:
			return false
		var key: Key = world._key_of(event)
		if key == KEY_M and not event.ctrl_pressed:
			if active:
				close()
			else:
				open_aimed()
			return true
		if not active or event.ctrl_pressed or event.alt_pressed:
			return false  # (Ctrl+Z, Ctrl+Y... are the world's)
		match key:
			KEY_TAB:
				Input.mouse_mode = Input.MOUSE_MODE_VISIBLE if Input.mouse_mode == Input.MOUSE_MODE_CAPTURED else Input.MOUSE_MODE_CAPTURED
				get_viewport().gui_release_focus()
			KEY_I, KEY_U, KEY_Y, KEY_COMMA, KEY_PERIOD:
				if not _is_entity():
					return false  # (no animation for a plain object)
				match key:
					KEY_I: _insert_keys()
					KEY_U: _delete_keys()
					KEY_Y: _toggle_play()
					KEY_COMMA: _step(-1, event.shift_pressed)
					KEY_PERIOD: _step(1, event.shift_pressed)
			_:
				return false
		return true
	return false

## Whether a screen point is on one of the panels.
func has_point(p_position: Vector2) -> bool:
	return active and (side_panel.get_global_rect().has_point(p_position)
			or (timeline_panel.visible and timeline_panel.get_global_rect().has_point(p_position)))


## Whether the body being edited may have parts and animations.
func _is_entity() -> bool:
	return is_instance_valid(body) and PhysicsObject.body_is_entity(body)

## A frog or chiggin (one of a kind: creatures.gd).
func _is_creature() -> bool:
	return is_instance_valid(body) and body.scene_file_path != "" and not body is DensityCharacter3D


# --- Opening and closing ----------------------------------------------------

func open_aimed() -> void:
	var aimed := DensityBody3D.raycast_bodies(world.camera.global_position, -world.camera.global_basis.z, world.reach)
	if aimed.is_empty() or aimed.body.shape == null:
		return
	open(aimed.body)

func open(p_body: DensityBody3D) -> void:
	if active:
		close()
	world.network.use(p_body)  # (multiplayer: edited here, so simulated here)
	body = p_body
	active = true
	body.set_meta("editing", true)  # (a creature's own script holds off meanwhile)
	was_frozen = body.freeze
	body.freeze = true
	body.linear_velocity = Vector3.ZERO
	body.angular_velocity = Vector3.ZERO
	# Shared again, so the first edit makes it a copy of its own (frogs share
	# one shape; creatures.gd then gives that to every one of the kind).
	body.shape = body.shape
	anim_tree = BodyAnimation.tree_of(body)
	if anim_tree != null:
		tree_was_active = anim_tree.active
		anim_tree.active = false
	player = BodyAnimation.player_of(body, true)
	player.stop()  # (what it plays by itself: on again when the editor closes)
	if not player.has_animation_library(""):
		player.add_animation_library("", AnimationLibrary.new())
	# A creature's animations: a copy of its own while it's edited (the
	# rest of its kind keep theirs until Update others); put back on close
	# if nothing changed.
	library_before = null
	if _is_creature():
		library_before = Creatures.library_of(body)
		Creatures.set_library(body, Creatures.copy_library(library_before))
	var names := player.get_animation_list()
	var plays: String = BodyAnimation.get_plays(body)
	anim_name = plays if plays != "" else (names[0] if not names.is_empty() else "")
	# The part it was left on, if it's been open before.
	var kept: Array = kept_targets.get(body.get_instance_id(), [0, Sculpt.ANY])
	current_part = clampi(kept[0], 0, body.get_part_count() - 1)
	sculpt_mode = kept[1]
	time = 0.0
	playing = false
	physics_check.set_pressed_no_signal(false)
	_show_time()
	ui.visible = true
	_refresh_ui()

func close() -> void:
	if not active:
		return
	_end_com_drag()
	active = false
	ui.visible = false
	line_mesh.clear_surfaces()
	if is_instance_valid(body):
		kept_targets[body.get_instance_id()] = [current_part, sculpt_mode]
		if library_before != null and Creatures.library_dict(Creatures.library_of(body)) == Creatures.library_dict(library_before):
			Creatures.set_library(body, library_before)  # (unchanged: its kind's again)
		library_before = null
		body.remove_meta("editing")
		body.edit_part = -1
		body.assign_part = -1
		body.highlighted_part = -1
		body.freeze = was_frozen
		body.sleeping = false
		if is_instance_valid(player):
			player.stop()
		if anim_tree != null and is_instance_valid(anim_tree):
			anim_tree.active = tree_was_active
		# Back to what it plays by itself (if anything).
		var plays: String = BodyAnimation.get_plays(body)
		if plays != "":
			BodyAnimation.set_plays(body, plays)
		if body.has_method("refresh_animation"):
			body.refresh_animation()  # (a creature's tree, for what was changed here)
	body = null
	Input.mouse_mode = Input.MOUSE_MODE_CAPTURED


# --- Every frame --------------------------------------------------------------

func _process(_delta: float) -> void:
	if not active:
		return
	if not is_instance_valid(body):
		close()
		return
	world.network.use(body)  # (multiplayer: stays with us while edited)
	if playing and is_instance_valid(player):
		if player.is_playing():
			time = player.current_animation_position
		else:
			playing = false
			play_button.text = "Play (Y)"
	# Undo / redo may have swapped the shape (and its parts) under us.
	if body.shape != seen_shape or body.shape.get_structure_version() != seen_parts:
		seen_shape = body.shape
		seen_parts = body.shape.get_structure_version()
		_refresh_ui()
	if playing:
		_show_pose()
	if com_dragging:
		if Input.is_mouse_button_pressed(MOUSE_BUTTON_LEFT) or world.assume_captured:
			_drag_com()
		else:
			_end_com_drag()
	_draw_center_of_mass()
	_update_status()
	timeline.queue_redraw()


# --- Aiming ---------------------------------------------------------------------

## The middle of the body where the crosshair goes through it, or null if
## it misses.
func _aimed_inside():
	var from: Vector3 = world.camera.global_position
	var dir: Vector3 = -world.camera.global_basis.z
	var hit = body.raycast(from, dir, world.reach)
	if hit == null:
		return null
	var t_in := from.distance_to(hit)
	var t_out := t_in
	var step := maxf(body.shape.voxel_size * body.global_basis.x.length() * 0.5, 0.1)
	for i in 400:
		t_out += step
		if body.get_density_at(from + dir * t_out) <= 0.0:
			break
	return from + dir * ((t_in + t_out) * 0.5)


# --- Animation ------------------------------------------------------------------

func _library() -> AnimationLibrary:
	return player.get_animation_library("")

func _anim() -> Animation:
	if anim_name == "" or not player.has_animation(anim_name):
		return null
	return player.get_animation(anim_name)

func _new_animation(p_name := "anim") -> void:
	var anim := Animation.new()
	anim.length = 1.0
	anim.loop_mode = Animation.LOOP_LINEAR
	var unique := p_name
	var n := 2
	while player.has_animation(unique):
		unique = "%s%d" % [p_name, n]
		n += 1
	_library().add_animation(unique, anim)
	anim_name = unique
	time = 0.0
	_show_time()
	_refresh_ui()

## Keys every joint that's moved from rest (or keyed already) at the
## current time.
func _insert_keys() -> void:
	if not _is_entity():
		return
	if _anim() == null:
		_new_animation()
	for k in body.get_part_count():
		_insert_part_keys(k, false)
	timeline.queue_redraw()

## Keys part p_part's joint at the current time: its rotation, and its
## position if it's moved (or keyed already). p_always: even at rest.
func _insert_part_keys(p_part: int, p_always := true) -> void:
	var node := body.get_part_node(p_part)
	if node == null:
		return
	if _anim() == null:
		_new_animation()
	var path := BodyAnimation.part_path(body.shape.get_part_name(p_part))
	var anim := _anim()
	var turned := not node.quaternion.is_equal_approx(Quaternion.IDENTITY)
	var moved := not node.position.is_zero_approx()
	if p_always or turned or anim.find_track(path, Animation.TYPE_ROTATION_3D) >= 0:
		_set_key(anim, path, Animation.TYPE_ROTATION_3D, node.quaternion)
	if moved or anim.find_track(path, Animation.TYPE_POSITION_3D) >= 0:
		_set_key(anim, path, Animation.TYPE_POSITION_3D, node.position)
	timeline.queue_redraw()

## The current part's sliders as its joint has it.
func _show_pose() -> void:
	if not is_instance_valid(body):
		return
	var node := body.get_part_node(current_part)
	updating_ui = true
	var turn := node.rotation_degrees if node != null else Vector3.ZERO
	var at := node.position if node != null else Vector3.ZERO
	for a in turn_sliders.size():
		turn_sliders[a].value = wrapf(turn[a], -180.0, 180.0)
		move_spins[a].value = at[a]
	updating_ui = false

## The current part's joint from its sliders (auto key: keyed).
func _pose_from_sliders() -> void:
	if updating_ui or not is_instance_valid(body):
		return
	var node := body.get_part_node(current_part)
	if node == null:
		return
	node.rotation_degrees = Vector3(turn_sliders[0].value, turn_sliders[1].value, turn_sliders[2].value)
	node.position = Vector3(move_spins[0].value, move_spins[1].value, move_spins[2].value)
	if auto_key:
		_insert_part_keys(current_part)

func _set_key(p_anim: Animation, p_path: NodePath, p_type: Animation.TrackType, p_value) -> void:
	var track := p_anim.find_track(p_path, p_type)
	if track < 0:
		track = p_anim.add_track(p_type)
		p_anim.track_set_path(track, p_path)
	var old := p_anim.track_find_key(track, time, Animation.FIND_MODE_APPROX)
	if old >= 0:
		p_anim.track_remove_key(track, old)
	p_anim.track_insert_key(track, time, p_value)

func _delete_keys() -> void:
	var anim := _anim()
	if anim == null:
		return
	for t in anim.get_track_count():
		var k := anim.track_find_key(t, time, Animation.FIND_MODE_APPROX)
		if k >= 0:
			anim.track_remove_key(t, k)
	_show_time()

func _key_times() -> PackedFloat32Array:
	var times := PackedFloat32Array()
	var anim := _anim()
	if anim == null:
		return times
	for t in anim.get_track_count():
		for k in anim.track_get_key_count(t):
			var at := anim.track_get_key_time(t, k)
			var seen := false
			for s in times:
				if absf(s - at) < 0.001:
					seen = true
					break
			if not seen:
				times.append(at)
	times.sort()
	return times

func _toggle_play() -> void:
	if _anim() == null:
		return
	playing = not playing
	if playing:
		player.play(anim_name)
		player.seek(time, true)
	else:
		player.pause()
	play_button.text = "Pause (Y)" if playing else "Play (Y)"

func _step(p_direction: int, p_to_key: bool) -> void:
	var anim := _anim()
	if anim == null:
		return
	if playing:
		_toggle_play()
	if p_to_key:
		var times := _key_times()
		var next := time
		if p_direction > 0:
			for s in times:
				if s > time + 0.001:
					next = s
					break
		else:
			for i in range(times.size() - 1, -1, -1):
				if times[i] < time - 0.001:
					next = times[i]
					break
		time = next
	else:
		time = clampf((roundf(time * fps) + p_direction) / fps, 0.0, anim.length)
	_show_time()

func scrub(p_time: float) -> void:
	var anim := _anim()
	if anim == null:
		return
	if playing:
		_toggle_play()
	time = clampf(roundf(p_time * fps) / fps, 0.0, anim.length)
	_show_time()

## Poses the body as the animation has it now.
func _show_time() -> void:
	if not is_instance_valid(player) or _anim() == null:
		return
	if player.current_animation != anim_name:
		player.play(anim_name)
	player.seek(time, true)
	if not playing:
		player.pause()
	_show_pose()


# --- Drawing --------------------------------------------------------------------

## How big the centre of mass's star is drawn (world units).
func _com_star_size() -> float:
	return maxf(world.camera.global_position.distance_to(body.get_global_center_of_mass()) * 0.012, 0.6) * 1.4

## Whether the crosshair is on the centre of mass's star.
func _aiming_at_com() -> bool:
	var from: Vector3 = world.camera.global_position
	var dir: Vector3 = -world.camera.global_basis.z
	var com := body.get_global_center_of_mass()
	var along := (com - from).dot(dir)
	return along > 0.0 and (from + dir * along).distance_to(com) < _com_star_size() * 1.2

func _com_plane_hit():
	return Plane(com_drag_normal, body.get_global_center_of_mass()).intersects_ray(world.camera.global_position, -world.camera.global_basis.z)

func _begin_com_drag() -> void:
	com_dragging = true
	com_drag_before = body.center_of_mass
	com_drag_was_auto = body.auto_center_of_mass
	com_drag_normal = -world.camera.global_basis.z
	var hit = _com_plane_hit()
	com_drag_offset = body.get_global_center_of_mass() - hit if hit != null else Vector3.ZERO

func _drag_com() -> void:
	if not is_instance_valid(body):
		com_dragging = false
		return
	var hit = Plane(com_drag_normal, body.to_global(body.center_of_mass)).intersects_ray(world.camera.global_position, -world.camera.global_basis.z)
	if hit == null:
		return
	body.center_of_mass = body.to_local(hit + com_drag_offset)
	body.auto_center_of_mass = false

func _end_com_drag() -> void:
	if not com_dragging:
		return
	com_dragging = false
	if is_instance_valid(body) and not body.center_of_mass.is_equal_approx(com_drag_before):
		world._push_history({"com": body, "before": com_drag_before, "before_auto": com_drag_was_auto, "after": body.center_of_mass})
	_refresh_ui()

## The centre of mass: a magenta star (dimmer while it's automatic; white
## while the crosshair's on it, to drag it, or it's being dragged).
func _draw_center_of_mass() -> void:
	line_mesh.clear_surfaces()
	line_mesh.surface_begin(Mesh.PRIMITIVE_LINES)
	var com := body.get_global_center_of_mass()
	var color := Color(1.0, 0.3, 0.9) if not body.auto_center_of_mass else Color(0.8, 0.45, 0.75)
	if not body.auto_center_of_mass and (com_dragging or _aiming_at_com()):
		color = Color(1.0, 0.95, 1.0)
	var size := _com_star_size()
	for axis in [Vector3(1, 1, 0), Vector3(1, -1, 0), Vector3(0, 1, 1), Vector3(0, 1, -1), Vector3(1, 0, 1), Vector3(1, 0, -1)]:
		var a: Vector3 = com - axis.normalized() * size
		var b: Vector3 = com + axis.normalized() * size
		line_mesh.surface_set_color(color)
		line_mesh.surface_add_vertex(a)
		line_mesh.surface_set_color(color)
		line_mesh.surface_add_vertex(b)
	# Which way it faces (a frog or chiggin): an arrow from the centre of mass.
	if body.has_method("_forward"):
		var forward: Vector3 = body._forward().normalized()
		var length := size * 6.0
		var tip := com + forward * length
		var up: Vector3 = body._up() if body.has_method("_up") else body.global_basis.y.normalized()
		var side := forward.cross(up).normalized() * size
		for to in [com, tip - forward * size * 1.5 + side, tip - forward * size * 1.5 - side]:
			line_mesh.surface_set_color(Color(1.0, 0.85, 0.1))
			line_mesh.surface_add_vertex(tip if to != com else to)
			line_mesh.surface_set_color(Color(1.0, 0.85, 0.1))
			line_mesh.surface_add_vertex(to if to != com else tip)
		# Its up (tilted with the facing): a shorter blue line.
		line_mesh.surface_set_color(Color(0.3, 0.6, 1.0))
		line_mesh.surface_add_vertex(com)
		line_mesh.surface_set_color(Color(0.3, 0.6, 1.0))
		line_mesh.surface_add_vertex(com + up * length * 0.6)
	line_mesh.surface_end()


# --- Panels -----------------------------------------------------------------------

func _make_panels() -> void:
	ui = Control.new()
	ui.set_anchors_preset(Control.PRESET_FULL_RECT)
	ui.mouse_filter = Control.MOUSE_FILTER_IGNORE
	ui.visible = false
	world.hud.add_child.call_deferred(ui)

	# Settings: on the right.
	side_panel = PanelContainer.new()
	side_panel.anchor_left = 1.0
	side_panel.anchor_right = 1.0
	side_panel.offset_left = -296
	side_panel.offset_right = -8
	side_panel.offset_top = 72
	side_panel.grow_horizontal = Control.GROW_DIRECTION_BEGIN
	# Down to just above the timeline (it'd go under it, unclickable, with
	# many keys), scrolling when there's more.
	side_panel.anchor_bottom = 1.0
	side_panel.offset_bottom = -166
	ui.add_child(side_panel)
	var scroll := ScrollContainer.new()
	scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	side_panel.add_child(scroll)
	var box := VBoxContainer.new()
	box.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	scroll.add_child(box)
	title_label = Label.new()
	box.add_child(title_label)
	plain_label = _label("A plain physics object: one shape, no parts or animation (those are for entities: balls, frogs, chiggins)")
	plain_label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	box.add_child(plain_label)
	var parts_label := _label("Parts (click a name: the current part, tinted)")
	box.add_child(parts_label)
	parts_box = VBoxContainer.new()
	box.add_child(parts_box)
	var part_row := HBoxContainer.new()
	box.add_child(part_row)
	_button(part_row, "New part here", _add_part).tooltip_text = "A new, empty part on the current one, its joint where the crosshair goes into the body; brushes then give it what they're on"
	_button(part_row, "Pivot here", _pivot_here).tooltip_text = "Moves the current part's joint (what it turns about) to where the crosshair goes into the body"
	_button(part_row, "Merge away", _remove_part).tooltip_text = "Takes the current part away: its solid joins the part it hangs from"
	part_name_edit = LineEdit.new()
	part_name_edit.placeholder_text = "Name the current part (Enter)"
	part_name_edit.text_submitted.connect(func(t: String) -> void:
		_rename_part(t)
		part_name_edit.text = ""
		part_name_edit.release_focus())
	box.add_child(part_name_edit)
	var sculpt_label := _label("Brush")
	box.add_child(sculpt_label)
	sculpt_select = OptionButton.new()
	sculpt_select.focus_mode = Control.FOCUS_NONE
	sculpt_select.add_item("Sculpts the part it's on", Sculpt.ANY)
	sculpt_select.add_item("Sculpts the current part only", Sculpt.CURRENT)
	sculpt_select.add_item("Gives what it's on to the current part", Sculpt.ASSIGN)
	sculpt_select.item_selected.connect(func(i: int) -> void:
		if not updating_ui and is_instance_valid(body):
			sculpt_mode = sculpt_select.get_item_id(i) as Sculpt
			_apply_sculpt_target())
	box.add_child(sculpt_select)
	var pose_label := _label("Current part's joint: turn (degrees) and move")
	box.add_child(pose_label)
	var pose_box := VBoxContainer.new()
	box.add_child(pose_box)
	turn_sliders.clear()
	move_spins.clear()
	for axis in ["X", "Y", "Z"]:
		var row := HBoxContainer.new()
		pose_box.add_child(row)
		row.add_child(_label(axis))
		var slider := HSlider.new()
		slider.min_value = -180.0
		slider.max_value = 180.0
		slider.step = 1.0
		slider.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		slider.focus_mode = Control.FOCUS_NONE
		slider.value_changed.connect(func(_v: float) -> void: _pose_from_sliders())
		row.add_child(slider)
		turn_sliders.append(slider)
		var spin := _spin(row, -64.0, 64.0, 0.25, func(_v: float) -> void: _pose_from_sliders())
		spin.tooltip_text = "Moves the part along its %s" % axis.to_lower()
		move_spins.append(spin)
	var pose_row := HBoxContainer.new()
	pose_box.add_child(pose_row)
	_button(pose_row, "Rest", _rest_part).tooltip_text = "The current part back to how it is at rest"
	_button(pose_row, "Key part", func() -> void: _insert_part_keys(current_part)).tooltip_text = "Keys the current part's joint at this frame"
	physics_check = _check(box, "Physics on (test it; off puts it back)", _set_physics)
	auto_com_check = _check(box, "Auto centre of mass", func(on: bool) -> void:
		if is_instance_valid(body):
			body.auto_center_of_mass = on)
	auto_com_check.tooltip_text = "Off: drag the magenta star (aim at it, hold the left button) to move the centre of mass"
	_button(box, "Centre of mass at the crosshair", _set_com_here)
	facing_row = HBoxContainer.new()
	box.add_child(facing_row)
	facing_row.add_child(_label("Faces (degrees, the yellow arrow)"))
	facing_spin = _spin(facing_row, -180.0, 180.0, 1.0, _set_facing)
	facing_spin.tooltip_text = "Turns which way a frog or chiggin thinks it's facing (this one; Update others: the rest of its kind): for a model made facing another way"
	for turn in [-90, 90]:
		_button(facing_row, "%+d" % turn, func() -> void:
			if is_instance_valid(body) and body.get("facing_offset") != null:
				facing_spin.value = wrapf(body.facing_offset + turn, -180.0, 180.0))
	pitch_row = HBoxContainer.new()
	box.add_child(pitch_row)
	pitch_row.add_child(_label("Tilts (degrees up, the blue line its up)"))
	pitch_spin = _spin(pitch_row, -90.0, 90.0, 1.0, _set_pitch)
	pitch_spin.tooltip_text = "Tilts which way it faces up (+) or down, its up with it (this one; Update others: the rest of its kind): for a model made leaning. It stands upright by its up"
	for tilt in [-45, 45]:
		_button(pitch_row, "%+d" % tilt, func() -> void:
			if is_instance_valid(body) and body.get("facing_pitch") != null:
				pitch_spin.value = clampf(body.facing_pitch + tilt, -90.0, 90.0))
	group_row = VBoxContainer.new()
	box.add_child(group_row)
	var update_button := _button(group_row, "Update others", _update_others)
	update_button.tooltip_text = "Gives this one's shape, parts, animations and facing to the rest of its kind (those not unique), or, if it's unique, to those of its kind with its unique name. Until then, what's changed here is this one's alone. Ctrl+Z undoes"
	unique_check = _check(group_row, "Is unique", func(on: bool) -> void:
		if is_instance_valid(body):
			Creatures.set_unique(body, on, unique_name_edit.text)
			_refresh_ui())
	unique_check.tooltip_text = "Update others on the rest of its kind leaves this one as it is"
	unique_name_edit = LineEdit.new()
	unique_name_edit.placeholder_text = "Unique name (Enter)"
	unique_name_edit.tooltip_text = "Update others on this one updates the others of its kind with this name (none if it's blank)"
	var set_name := func(t: String) -> void:
		if is_instance_valid(body):
			Creatures.set_unique(body, true, t)
	unique_name_edit.text_submitted.connect(func(t: String) -> void:
		set_name.call(t)
		unique_name_edit.release_focus())
	unique_name_edit.text_changed.connect(set_name)
	group_row.add_child(unique_name_edit)
	autokey_check = _check(box, "Auto key the joint sliders", func(on: bool) -> void: auto_key = on)
	autokey_check.set_pressed_no_signal(true)
	# (Here, not along the bottom: that row is full.)
	var plays_label := _label("Plays by itself (when not editing)")
	box.add_child(plays_label)
	plays_select = OptionButton.new()
	plays_select.focus_mode = Control.FOCUS_NONE
	plays_select.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	plays_select.clip_text = true
	plays_select.item_selected.connect(func(i: int) -> void:
		if updating_ui or not is_instance_valid(body):
			return
		# Kept as the body's own: it starts when the editor closes (and
		# whenever the body is loaded again).
		var chosen := "" if i == 0 else plays_select.get_item_text(i)
		if chosen == "":
			body.remove_meta(BodyAnimation.META)
		else:
			body.set_meta(BodyAnimation.META, chosen))
	box.add_child(plays_select)
	entity_controls = [parts_label, parts_box, part_row, part_name_edit, sculpt_label, sculpt_select,
			pose_label, pose_box, autokey_check, plays_label, plays_select]
	var voxel_row := HBoxContainer.new()
	box.add_child(voxel_row)
	var voxel_label := Label.new()
	voxel_label.text = "Voxel size"
	voxel_row.add_child(voxel_label)
	voxel_select = OptionButton.new()
	voxel_select.focus_mode = Control.FOCUS_NONE
	voxel_select.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	voxel_select.tooltip_text = "How fine its voxels are (the brush is measured in them). Finer: more detail, but at most 64 a side, so a big object stays coarser"
	voxel_select.item_selected.connect(func(i: int) -> void:
		if not updating_ui:
			set_voxel_size(voxel_select.get_item_metadata(i)))
	voxel_row.add_child(voxel_select)
	var mirror_row := HBoxContainer.new()
	box.add_child(mirror_row)
	var mirror_label := Label.new()
	mirror_label.text = "Mirror"
	mirror_row.add_child(mirror_label)
	for keep_right in [false, true]:
		var mirror_button := _button(mirror_row, "Left onto right" if not keep_right else "Right onto left", func() -> void: _mirror(keep_right))
		mirror_button.tooltip_text = "Once: cuts it in half at the mirror symmetry's plane (E on it; a creature's runs down its middle) and makes the other half this half's mirror image (a part on this side, a leg say, gets a mirror-image twin on the other), so symmetry lines up. Ctrl+Z undoes. (Shift+E in the world: the side you're looking from)"
	var files := HBoxContainer.new()
	box.add_child(files)
	_button(files, "Import model", _import_model).tooltip_text = "Replaces this one's model with a saved shape (.res): its parts, by name, are what the animations move"
	_button(files, "Export model", _export_model)
	_button(files, "Export scene", _export_scene)
	make_default_button = _button(files, "Make game default", _make_default)
	make_default_button.tooltip_text = "A frog or chiggin: every one, in every world, starts out with this shape, these parts and these animations (writes the game's files)"

	# Animation: along the bottom.
	timeline_panel = PanelContainer.new()
	timeline_panel.anchor_top = 1.0
	timeline_panel.anchor_bottom = 1.0
	timeline_panel.anchor_right = 1.0
	timeline_panel.grow_vertical = Control.GROW_DIRECTION_BEGIN
	timeline_panel.offset_top = -150
	timeline_panel.offset_left = 8
	timeline_panel.offset_right = -8
	timeline_panel.offset_bottom = -8
	ui.add_child(timeline_panel)
	var rows := VBoxContainer.new()
	timeline_panel.add_child(rows)
	var top := HBoxContainer.new()
	rows.add_child(top)
	anim_select = OptionButton.new()
	anim_select.custom_minimum_size.x = 140
	anim_select.item_selected.connect(func(i: int) -> void:
		if updating_ui:
			return
		anim_name = anim_select.get_item_text(i)
		time = 0.0
		_show_time()
		_refresh_ui())
	top.add_child(anim_select)
	_button(top, "New", func() -> void: _new_animation())
	anim_name_edit = LineEdit.new()
	anim_name_edit.placeholder_text = "Rename (Enter)"
	anim_name_edit.custom_minimum_size.x = 120
	anim_name_edit.text_submitted.connect(func(t: String) -> void:
		var wanted := t.strip_edges()
		if _anim() != null and wanted != "" and not player.has_animation(wanted):
			_library().rename_animation(anim_name, wanted)
			if BodyAnimation.get_plays(body) == anim_name:
				body.set_meta(BodyAnimation.META, wanted)
			anim_name = wanted
		anim_name_edit.text = ""
		anim_name_edit.release_focus()
		_refresh_ui())
	top.add_child(anim_name_edit)
	_button(top, "Delete", func() -> void:
		if _anim() != null:
			if playing:
				_toggle_play()
			player.stop()
			if BodyAnimation.get_plays(body) == anim_name:
				body.remove_meta(BodyAnimation.META)
			_library().remove_animation(anim_name)
			var names := player.get_animation_list()
			anim_name = names[0] if not names.is_empty() else ""
			_refresh_ui())
	top.add_child(_label("  Length"))
	length_spin = _spin(top, 0.1, 30.0, 0.05, func(v: float) -> void:
		if _anim() != null:
			_anim().length = v)
	top.add_child(_label("FPS"))
	fps_spin = _spin(top, 1.0, 60.0, 1.0, func(v: float) -> void: fps = v)
	fps_spin.value = fps
	loop_check = _check(top, "Loop", func(on: bool) -> void:
		if _anim() != null:
			_anim().loop_mode = Animation.LOOP_LINEAR if on else Animation.LOOP_NONE)
	play_button = _button(top, "Play (Y)", _toggle_play)
	_button(top, "Key (I)", _insert_keys)
	_button(top, "Delete key (U)", _delete_keys)
	_button(top, "Export anim", _export_animation)
	_button(top, "Import anim", _import_animation)
	timeline = Timeline.new()
	timeline.editor = self
	timeline.custom_minimum_size = Vector2(0, 44)
	rows.add_child(timeline)
	status_label = Label.new()
	rows.add_child(status_label)
	help_label = Label.new()
	help_label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	help_label.text = "The usual tools sculpt and paint the body.   M: leave   I: key the joints   U: delete key   Y: play   , .: frame (Shift: key)   Tab: mouse for these panels"
	rows.add_child(help_label)

func _label(p_text: String) -> Label:
	var label := Label.new()
	label.text = p_text
	return label

func _button(p_box: Container, p_text: String, p_pressed: Callable) -> Button:
	var button := Button.new()
	button.text = p_text
	button.focus_mode = Control.FOCUS_NONE  # keys stay hotkeys
	button.pressed.connect(p_pressed)
	p_box.add_child(button)
	return button

func _check(p_box: Container, p_text: String, p_toggled: Callable) -> CheckBox:
	var check := CheckBox.new()
	check.text = p_text
	check.focus_mode = Control.FOCUS_NONE
	check.toggled.connect(func(on: bool) -> void:
		if not updating_ui:
			p_toggled.call(on))
	p_box.add_child(check)
	return check

func _slider(p_box: Container, p_text: String, p_min: float, p_max: float, p_changed: Callable) -> HSlider:
	p_box.add_child(_label(p_text))
	var slider := HSlider.new()
	slider.min_value = p_min
	slider.max_value = p_max
	slider.step = (p_max - p_min) / 100.0
	slider.focus_mode = Control.FOCUS_NONE
	slider.value_changed.connect(func(v: float) -> void:
		if not updating_ui:
			p_changed.call(v))
	p_box.add_child(slider)
	return slider

func _spin(p_box: Container, p_min: float, p_max: float, p_step: float, p_changed: Callable) -> SpinBox:
	var spin := SpinBox.new()
	spin.min_value = p_min
	spin.max_value = p_max
	spin.step = p_step
	spin.value_changed.connect(func(v: float) -> void:
		if not updating_ui:
			p_changed.call(v))
	p_box.add_child(spin)
	return spin

## The centre of mass where the crosshair goes through the body (it stops
## being automatic).
func _set_facing(p_degrees: float) -> void:
	if not is_instance_valid(body) or body.get("facing_offset") == null:
		return
	body.facing_offset = p_degrees  # (a creature: this one, until Update others)

func _set_pitch(p_degrees: float) -> void:
	if not is_instance_valid(body) or body.get("facing_pitch") == null:
		return
	body.facing_pitch = p_degrees

## Update others (creatures.gd, update_others()), as one undo step.
func _update_others() -> void:
	if not _is_creature():
		return
	var kind := body.scene_file_path.get_file().get_basename()
	if Creatures.is_unique(body) and Creatures.unique_name_of(body) == "":
		notice = "Unique with no name: nothing to update (give it a unique name)"
	else:
		var entry: Dictionary = world.creatures.update_others(body)
		world._push_history(entry)
		if entry.library != null:
			library_before = entry.library  # (what it has now is the same as theirs)
		var count: int = entry.members.size()
		if Creatures.is_unique(body):
			notice = "Updated %d other %s named %s" % [count, kind, Creatures.unique_name_of(body)]
		else:
			notice = "Updated %d other %s (and the kind: new ones start so)" % [count, kind]
	notice_until = Time.get_ticks_msec() + 8000

func _set_com_here() -> void:
	if not is_instance_valid(body):
		return
	var inside = _aimed_inside()
	if inside == null:
		return
	body.center_of_mass = body.to_local(inside)
	body.auto_center_of_mass = false
	_refresh_ui()

func _set_physics(p_on: bool) -> void:
	if not is_instance_valid(body):
		return
	if p_on:
		physics_start = body.global_transform
		body.freeze = false
		body.sleeping = false
	else:
		body.freeze = true
		body.linear_velocity = Vector3.ZERO
		body.angular_velocity = Vector3.ZERO
		body.global_transform = physics_start

func _refresh_ui() -> void:
	if not active or not is_instance_valid(body):
		return
	updating_ui = true
	var shape: DensityShape = body.shape
	var parts := shape.get_part_count()
	current_part = clampi(current_part, 0, parts - 1)
	var entity := _is_entity()
	title_label.text = "Object editor: %s   (%s)" % [body.name, ("%d parts" % parts if parts > 1 else "one part") if entity else "plain object"]
	plain_label.visible = not entity
	for control in entity_controls:
		control.visible = entity
	timeline_panel.visible = entity
	if not entity:
		sculpt_mode = Sculpt.ANY
		current_part = 0
	facing_row.visible = body.get("facing_offset") != null
	if facing_row.visible:
		facing_spin.set_value_no_signal(body.facing_offset)
	pitch_row.visible = body.get("facing_pitch") != null
	if pitch_row.visible:
		pitch_spin.set_value_no_signal(body.facing_pitch)
	group_row.visible = _is_creature()
	if group_row.visible:
		unique_check.set_pressed_no_signal(Creatures.is_unique(body))
		unique_name_edit.visible = Creatures.is_unique(body)
		if unique_name_edit.get_viewport() == null or not unique_name_edit.has_focus():
			unique_name_edit.text = Creatures.unique_name_of(body)
	# Its voxel size (one not offered is listed too, as it is).
	voxel_select.clear()
	var sizes: Array = VOXEL_SIZES.duplicate()
	var own: float = shape.get_voxel_size()
	if not sizes.any(func(v: float) -> bool: return is_equal_approx(v, own)):
		sizes.append(own)
		sizes.sort()
		sizes.reverse()
	for v in sizes:
		voxel_select.add_item(_voxel_text(v))
		voxel_select.set_item_metadata(voxel_select.item_count - 1, v)
		if is_equal_approx(v, own):
			voxel_select.select(voxel_select.item_count - 1)
	sculpt_select.select(sculpt_select.get_item_index(sculpt_mode))
	# A row per part (indented as it hangs from its parent): its name
	# (click: the current part).
	for child in parts_box.get_children():
		child.queue_free()
	part_buttons.clear()
	for k in parts:
		var depth := 0
		var up := shape.get_part_parent(k)
		while up >= 0 and depth < 16:
			depth += 1
			up = shape.get_part_parent(up)
		var name_button := Button.new()
		name_button.text = "    ".repeat(depth) + shape.get_part_name(k)
		name_button.alignment = HORIZONTAL_ALIGNMENT_LEFT
		name_button.toggle_mode = true
		name_button.button_pressed = k == current_part
		name_button.focus_mode = Control.FOCUS_NONE
		name_button.clip_text = true
		name_button.tooltip_text = "Make %s the current part" % shape.get_part_name(k)
		var picked := k
		name_button.pressed.connect(func() -> void: _set_current_part(picked))
		parts_box.add_child(name_button)
		part_buttons.append(name_button)
	_apply_sculpt_target()
	_show_pose()
	auto_com_check.set_pressed_no_signal(body.auto_center_of_mass)
	anim_select.clear()
	var names := player.get_animation_list()
	for i in names.size():
		anim_select.add_item(names[i])
		if names[i] == anim_name:
			anim_select.select(i)
	var anim := _anim()
	if anim != null:
		length_spin.value = anim.length
		loop_check.set_pressed_no_signal(anim.loop_mode != Animation.LOOP_NONE)
	plays_select.clear()
	plays_select.add_item("(nothing)")
	var plays: String = BodyAnimation.get_plays(body)
	for i in names.size():
		plays_select.add_item(names[i])
		if names[i] == plays:
			plays_select.select(i + 1)
	updating_ui = false

## (In place: a slider being dragged stays.)
func _set_current_part(p_part: int) -> void:
	current_part = p_part
	for k in part_buttons.size():
		part_buttons[k].set_pressed_no_signal(k == current_part)
	_apply_sculpt_target()
	_show_pose()

## Brushes do what "Brush" says; the current part is tinted.
func _apply_sculpt_target() -> void:
	if not is_instance_valid(body):
		return
	var parts := body.get_part_count()
	body.edit_part = current_part if sculpt_mode == Sculpt.CURRENT and parts > 1 else -1
	body.assign_part = current_part if sculpt_mode == Sculpt.ASSIGN and parts > 1 else -1
	body.highlighted_part = current_part if parts > 1 and _is_entity() else -1

## The current part back to rest (auto key: keyed so).
func _rest_part() -> void:
	var node := body.get_part_node(current_part) if is_instance_valid(body) else null
	if node == null:
		return
	node.transform = Transform3D.IDENTITY
	_show_pose()
	if auto_key:
		_insert_part_keys(current_part)

## Changes a copy of the body's shape with p_change (given the copy), as one undo step.
func _change_shape(p_change: Callable) -> void:
	if not is_instance_valid(body):
		return
	var before: DensityShape = body.shape
	var after: DensityShape = before.duplicate_shape()
	p_change.call(after)
	body.shape = after
	world._push_history({"body": body, "before": before, "after": after,
			"part_shapes": [], "part_transform": body.global_transform, "parts": []})
	_refresh_ui()

## Where the crosshair goes into the body, in part p_part's own space
## (as its joint has it now), or null.
func _aimed_in_part(p_part: int):
	var inside = _aimed_inside()
	if inside == null:
		notice = "Aim at the body (the crosshair on it)"
		notice_until = Time.get_ticks_msec() + 5000
		return null
	return body.get_part_transform(p_part).affine_inverse() * body.to_local(inside)

## A new part on the current one, its joint where the crosshair goes into
## the body; made current, brushes giving it what they're on.
func _add_part() -> void:
	if not _is_entity():
		return
	if body.get_part_count() >= 16:
		notice = "At most 16 parts"
		notice_until = Time.get_ticks_msec() + 5000
		return
	var at = _aimed_in_part(current_part)
	if at == null:
		return
	var parent := current_part
	var added := [-1]
	_change_shape(func(s: DensityShape) -> void: added[0] = s.add_part("part", parent, at))
	if added[0] < 0:
		return
	current_part = added[0]
	sculpt_mode = Sculpt.ASSIGN
	_refresh_ui()
	notice = "New part %s: brush over what belongs to it, then name it" % body.shape.get_part_name(current_part)
	notice_until = Time.get_ticks_msec() + 10000

## The current part's joint to where the crosshair goes into the body (the
## part stays where it is).
func _pivot_here() -> void:
	if not is_instance_valid(body):
		return
	if current_part == 0:
		notice = "The root part has no joint of its own: pick another part"
		notice_until = Time.get_ticks_msec() + 5000
		return
	var at = _aimed_in_part(body.shape.get_part_parent(current_part))
	if at == null:
		return
	var k := current_part
	_change_shape(func(s: DensityShape) -> void: s.move_part_pivot(k, at))

## The current part goes, its solid joining the part it hangs from.
func _remove_part() -> void:
	if not is_instance_valid(body) or current_part == 0:
		return
	var k := current_part
	var part_name := body.shape.get_part_name(k)
	var parent := body.shape.get_part_parent(k)
	_change_shape(func(s: DensityShape) -> void: s.remove_part(k, true))
	BodyAnimation.remove_part_tracks(body, part_name)
	current_part = parent
	_refresh_ui()

func _rename_part(p_name: String) -> void:
	if not is_instance_valid(body) or p_name.strip_edges() == "":
		return
	var k := current_part
	var old := body.shape.get_part_name(k)
	var got := [old]
	_change_shape(func(s: DensityShape) -> void: got[0] = s.set_part_name(k, p_name))
	BodyAnimation.rename_part_tracks(body, old, got[0])

func _update_status() -> void:
	var anim := _anim()
	var frame := roundi(time * fps)
	status_label.text = "%s   frame %d / %d (%.2f s)   current part: %s" % [anim_name if anim != null else "(no animation: I keys one)", frame,
			roundi(anim.length * fps) if anim != null else 0, time, body.shape.get_part_name(current_part)]
	if Time.get_ticks_msec() < notice_until:
		status_label.text += "      " + notice
	world.info_label.text = "Object editor - %d parts   %d FPS" % [body.shape.get_part_count(), Engine.get_frames_per_second()]


# --- Files --------------------------------------------------------------------------

func _open_dialog(p_mode: FileDialog.FileMode, p_filter: String, p_chosen: Callable) -> void:
	if file_dialog != null:
		file_dialog.queue_free()
	file_dialog = FileDialog.new()
	file_dialog.file_mode = p_mode
	file_dialog.access = FileDialog.ACCESS_FILESYSTEM
	file_dialog.filters = PackedStringArray([p_filter])
	file_dialog.current_dir = ProjectSettings.globalize_path("res://")
	file_dialog.use_native_dialog = true
	file_dialog.file_selected.connect(p_chosen)
	ui.add_child(file_dialog)
	Input.mouse_mode = Input.MOUSE_MODE_VISIBLE
	file_dialog.popup_centered_ratio(0.6)

func _save(p_resource: Resource, p_path: String) -> void:
	var error := ResourceSaver.save(p_resource, p_path)
	if error != OK:
		push_error("Couldn't save %s: %s" % [p_path, error_string(error)])

## A creature's kind (creatures.gd): its scene's files take this shape and
## these animations, so every one starts out so, in every world.
func _make_default() -> void:
	if body.scene_file_path == "":
		notice = "Only for a frog or chiggin (something with a scene of its own): Export scene makes one"
	else:
		if not Creatures.is_unique(body):
			_update_others()  # (the rest of its kind here too: as they'd start)
		notice = world.creatures.save_as_default(body)
	notice_until = Time.get_ticks_msec() + 8000

## The shape with its parts (load it with Ctrl+O, or set it as a body's shape).
func _export_model() -> void:
	var shape: DensityShape = body.shape.duplicate_shape()
	_open_dialog(FileDialog.FILE_MODE_SAVE_FILE, "*.res ; Density shape", func(path: String) -> void: _save(shape, path))

## Replaces the body's model with a saved shape (an export, a Ctrl+P), as one
## undo step. Its parts are what the animations move, by name.
func _import_model() -> void:
	_open_dialog(FileDialog.FILE_MODE_OPEN_FILE, "*.res, *.tres ; Density shape", import_model_from)

func import_model_from(path: String) -> void:
	var loaded := load(path) as DensityShape
	if loaded == null or not is_instance_valid(body):
		notice = "%s isn't a density shape" % path.get_file()
		notice_until = Time.get_ticks_msec() + 8000
		return
	var before: DensityShape = body.shape
	var after: DensityShape = loaded.duplicate_shape()
	if not _is_entity():
		after = PhysicsObject.conform_shape(after)  # (one shape: no parts; its voxel size kept)
	body.shape = after
	world._push_history({"body": body, "before": before, "after": after,
			"part_shapes": [], "part_transform": body.global_transform, "parts": []})
	current_part = mini(current_part, after.get_part_count() - 1)
	notice = "Imported %s" % path.get_file()
	notice_until = Time.get_ticks_msec() + 8000
	_refresh_ui()

static func _voxel_text(p_size: float) -> String:
	return ("%.3f" % p_size).rstrip("0").rstrip(".")

## Samples the body's shape again at p_size (its parts too), as one undo
## step. A shape too big for that many voxels gets the finest that fits.
## The mirror buttons: the symmetry put on it first if it isn't (mirror,
## along where a creature faces, or the view).
func _mirror(p_keep_right: bool) -> void:
	if not is_instance_valid(body) or body.shape == null:
		return
	if world.symmetry_body != body or not world.symmetry_attached:
		world.attach_symmetry_to(body)
	world.symmetry = 0  # (world.gd Symmetry.MIRROR)
	world.mirror_half(body, p_keep_right)
	_refresh_ui()

func set_voxel_size(p_size: float) -> void:
	if not is_instance_valid(body) or body.shape == null:
		return
	var before: DensityShape = body.shape
	if is_equal_approx(before.get_voxel_size(), p_size):
		return
	var after: DensityShape = before.resampled(p_size)
	body.shape = after
	world._push_history({"body": body, "before": before, "after": after,
			"part_shapes": [], "part_transform": body.global_transform, "parts": []})
	var got := after.get_voxel_size()
	notice = "Voxel size %s" % _voxel_text(got) + ("" if is_equal_approx(got, p_size) else
			" (too big for %s: at most 64 voxels a side)" % _voxel_text(p_size))
	notice_until = Time.get_ticks_msec() + 8000
	_refresh_ui()

func _export_animation() -> void:
	var anim := _anim()
	if anim == null:
		return
	var copy := anim.duplicate(true)
	_open_dialog(FileDialog.FILE_MODE_SAVE_FILE, "*.tres, *.res ; Animation", func(path: String) -> void: _save(copy, path))

func _import_animation() -> void:
	_open_dialog(FileDialog.FILE_MODE_OPEN_FILE, "*.tres, *.res, *.anim ; Animation", func(path: String) -> void:
		var anim := load(path) as Animation
		if anim == null:
			push_error("%s isn't an animation" % path)
			return
		var base := path.get_file().get_basename().validate_node_name()
		var unique := base
		var n := 2
		while player.has_animation(unique):
			unique = "%s%d" % [base, n]
			n += 1
		_library().add_animation(unique, anim.duplicate(true))
		anim_name = unique
		time = 0.0
		_show_time()
		_refresh_ui())

## A scene of its own: the body (shape, physics settings) and an
## AnimationPlayer with every animation, ready to instance.
func _export_scene() -> void:
	_open_dialog(FileDialog.FILE_MODE_SAVE_FILE, "*.tscn ; Scene", export_scene_to)

func export_scene_to(path: String) -> void:
		var root: DensityBody3D = Entity.new()  # (dropped from its scene, it's a creature: an entity)
		root.name = path.get_file().get_basename().validate_node_name()
		root.shape = body.shape.duplicate_shape()
		for property in ["mass", "bounce", "friction", "gravity_scale", "linear_damp", "angular_damp", "rolling_resistance",
				"auto_material_properties", "auto_center_of_mass", "center_of_mass", "collide_with_bodies", "drawn", "color", "material"]:
			root.set(property, body.get(property))
		var animator := AnimationPlayer.new()
		animator.name = "AnimationPlayer"
		var lib := AnimationLibrary.new()
		for anim_key in player.get_animation_list():
			lib.add_animation(anim_key, player.get_animation(anim_key).duplicate(true))
		animator.add_animation_library("", lib)
		root.add_child(animator)
		animator.owner = root
		var packed := PackedScene.new()
		var error := packed.pack(root)
		if error == OK:
			_save(packed, path)
		else:
			push_error("Couldn't pack the scene: %s" % error_string(error))
		root.free()


## The timeline: a tick per frame, a diamond per key, the current frame's
## line; click or drag to move through it. Dragging a diamond moves its keys
## (every track's at that time) to another frame; keys it passes over come
## back as it moves on, and the one it's let go on is replaced.
class Timeline extends Control:
	var editor  # object_editor.gd
	var moving_from := -1.0  # the dragged keys' time when the drag began (-1: scrubbing)
	var moving_to := -1.0
	var before: Array = []  # every track's keys when the drag began: [[time, value, transition], ...] per track

	func _draw() -> void:
		var w := size.x
		var h := size.y
		draw_rect(Rect2(Vector2.ZERO, size), Color(0.08, 0.08, 0.1, 0.9))
		var anim: Animation = editor._anim()
		if anim == null or anim.length <= 0.0:
			draw_string(get_theme_default_font(), Vector2(8, h * 0.6), "No animation yet: turn a part with its sliders (or press I, or New)")
			return
		var fps: float = editor.fps
		var frames := roundi(anim.length * fps)
		for f in frames + 1:
			var x := f / fps / anim.length * w
			var major := f % int(maxf(fps, 1.0)) == 0
			draw_line(Vector2(x, h * (0.45 if major else 0.7)), Vector2(x, h), Color(1, 1, 1, 0.5 if major else 0.2))
		for t in editor._key_times():
			var x: float = t / anim.length * w
			var c := Vector2(x, h * 0.3)
			var r := 6.0 if moving_from >= 0.0 and absf(t - moving_to) < 0.001 else 5.0
			var color := Color(1, 1, 1) if r > 5.0 else Color(1, 0.8, 0.2)
			draw_colored_polygon(PackedVector2Array([c + Vector2(0, -r), c + Vector2(r, 0), c + Vector2(0, r), c + Vector2(-r, 0)]), color)
		var px: float = editor.time / anim.length * w
		draw_line(Vector2(px, 0), Vector2(px, h), Color(0.3, 0.8, 1.0), 2.0)

	func _gui_input(event: InputEvent) -> void:
		var anim: Animation = editor._anim()
		if anim == null:
			return
		var w := maxf(size.x, 1.0)
		if event is InputEventMouseButton and event.button_index == MOUSE_BUTTON_LEFT:
			if event.pressed:
				moving_from = _key_at(anim, event.position)
				if moving_from >= 0.0:
					moving_to = moving_from
					before = _keys_of(anim)
					editor.scrub(moving_from)
				else:
					editor.scrub(clampf(event.position.x / w, 0.0, 1.0) * anim.length)
			else:
				moving_from = -1.0
				before = []
			accept_event()
			queue_redraw()
		elif event is InputEventMouseMotion and event.button_mask & MOUSE_BUTTON_MASK_LEFT:
			var at := clampf(event.position.x / w, 0.0, 1.0) * anim.length
			if moving_from >= 0.0:
				var fps: float = editor.fps
				var to := clampf(roundf(at * fps) / fps, 0.0, anim.length)
				if absf(to - moving_to) > 0.0005:
					moving_to = to
					_move_keys(anim, moving_from, to)
					editor.scrub(to)
			else:
				editor.scrub(at)
			accept_event()
			queue_redraw()

	## The time of the key diamond under p_point, or -1.
	func _key_at(p_anim: Animation, p_point: Vector2) -> float:
		if p_point.y > size.y * 0.65:
			return -1.0
		var best := -1.0
		var best_d := 8.0
		for t in editor._key_times():
			var d := absf(t / p_anim.length * size.x - p_point.x)
			if d < best_d:
				best_d = d
				best = t
		return best

	func _keys_of(p_anim: Animation) -> Array:
		var all := []
		for track in p_anim.get_track_count():
			var keys := []
			for k in p_anim.track_get_key_count(track):
				keys.append([p_anim.track_get_key_time(track, k), p_anim.track_get_key_value(track, k), p_anim.track_get_key_transition(track, k)])
			all.append(keys)
		return all

	## Every track as it was when the drag began, but with its keys at
	## p_from at p_to instead (over any there).
	func _move_keys(p_anim: Animation, p_from: float, p_to: float) -> void:
		for track in mini(p_anim.get_track_count(), before.size()):
			for k in range(p_anim.track_get_key_count(track) - 1, -1, -1):
				p_anim.track_remove_key(track, k)
			var moved = null
			for key in before[track]:
				if absf(key[0] - p_from) < 0.001:
					moved = key
			for key in before[track]:
				if moved != null and (key == moved or absf(key[0] - p_to) < 0.001):
					continue  # (the moved key, and whatever it's on now)
				p_anim.track_insert_key(track, key[0], key[1], key[2])
			if moved != null:
				p_anim.track_insert_key(track, p_to, moved[1], moved[2])
