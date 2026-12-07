extends Control
## The orbits' map (orbits.gd): suns, planets and moons from above, their
## orbits, the trails they leave, and the home world. In the world menu's
## Orbits tab (orbit_editor.gd) it's edited: click a body to pick it, drag
## it to move it (one that orbits something: round it, nearer or farther),
## drag with the right or middle button to look around, the wheel to zoom.
## In the game (M, day_cycle.gd) it shows where everything is now, and
## which way is up from where you stand.
##
## Orbits can be tilted off the map's plane: view_tilt looks at it from
## above (0) round to edge-on (PI / 2), the map's "up" (z) then up the
## screen. Dragging moves a body within its own orbit's plane.

const Orbits := preload("res://scripts/world/orbits.gd")
const SkyClouds := preload("res://scripts/world/sky_clouds.gd")

signal picked(p_id: int)  ## a body clicked (0: none)
signal moved(p_id: int)  ## a body dragged (its settings changed)

var model: Orbits
var editable := false
var live := false  ## the game's: follows its model as it runs
var selected := 0
var bodies: Array = []  ## editing: the extras' body settings (moved in place)
var zoom := 0.5  # pixels per map unit
var pan := Vector2.ZERO  # the (seen) map point at the middle
var view_tilt := 0.0  # radians: 0 from above, PI / 2 from the side
var trails := {}  # id -> Array of Vector3
var _trail_clock := 0.0
var _dragging := 0
var _panning := false
var _fitted := false

const TRAIL_POINTS := 240
const TRAIL_EVERY := 0.1  # seconds (of the screen's) between trail points


func _init() -> void:
	clip_contents = true
	custom_minimum_size = Vector2(200, 200)
	size_flags_horizontal = Control.SIZE_EXPAND_FILL
	size_flags_vertical = Control.SIZE_EXPAND_FILL


## The game's: follows p_model (already running).
func show_live(p_model: Orbits) -> void:
	model = p_model
	live = true
	editable = false


## The editor's: p_model drawn (it runs only while previewing), p_bodies
## the settings dragging changes.
func show_editable(p_model: Orbits, p_bodies: Array) -> void:
	model = p_model
	bodies = p_bodies
	editable = true
	live = false
	clear_trails()


func clear_trails() -> void:
	trails.clear()


func _process(p_delta: float) -> void:
	if model == null or not is_visible_in_tree():
		return
	if not _fitted and size.x > 10.0:
		fit()
	_trail_clock += p_delta
	if _trail_clock >= TRAIL_EVERY:
		_trail_clock = 0.0
		for id in model.ids():
			var trail: Array = trails.get(id, [])
			trail.append(model.position_of(id))
			if trail.size() > TRAIL_POINTS:
				trail = trail.slice(trail.size() - TRAIL_POINTS)
			trails[id] = trail
	queue_redraw()


## Zooms and pans to show every body.
func fit() -> void:
	if model == null or size.x < 10.0:
		return
	_fitted = true
	var box := Rect2()
	var first := true
	for id in model.ids():
		var p := seen(model.position_of(id))
		var r := Vector2.ONE * model.radius_of(id)
		var b := Rect2(p - r, r * 2.0)
		box = b if first else box.merge(b)
		first = false
	if first:
		return
	box = box.grow(maxf(box.size.x, box.size.y) * 0.08 + 10.0)
	zoom = minf(size.x / box.size.x, size.y / box.size.y)
	pan = box.get_center()


## A map point as seen (the view tilted): across, and down the screen.
func seen(p: Vector3) -> Vector2:
	return Vector2(p.x, p.y * cos(view_tilt) - p.z * sin(view_tilt))


func to_screen(p: Vector3) -> Vector2:
	return size * 0.5 + (seen(p) - pan) * zoom


func to_seen(p: Vector2) -> Vector2:
	return (p - size * 0.5) / zoom + pan


## The map point under a screen point, on the plane through p_origin
## square to p_normal (null: the plane is edge-on to the view).
func to_plane(p_screen: Vector2, p_origin: Vector3, p_normal: Vector3):
	var at := to_seen(p_screen)
	var across := Vector3.RIGHT
	var down := Vector3(0.0, cos(view_tilt), -sin(view_tilt))
	var look := across.cross(down)
	var facing := look.dot(p_normal)
	if absf(facing) < 0.05:
		return null
	var start := across * at.x + down * at.y
	return start + look * ((p_origin - start).dot(p_normal) / facing)


func _body_px(p_id: int) -> float:
	var b := model.settings_of(p_id)
	return maxf(model.radius_of(p_id) * zoom, 6.0 if b.get("shines", false) else 3.5)


func _draw() -> void:
	draw_rect(Rect2(Vector2.ZERO, size), Color(0.02, 0.025, 0.05, 0.95))
	if model == null:
		return
	var font := get_theme_default_font()
	# Orbits (the circles they'd keep without gravity) round where their
	# parent is now.
	if model.motion == 0 or (model.t == 0.0 and not live):
		for id in model.ids():
			var b := model.settings_of(id)
			if model.has_body(int(b.parent)) and int(b.parent) != 0:
				var c := model.position_of(int(b.parent))
				var plane := Orbits.orbit_basis(b)
				var ring := PackedVector2Array()
				for k in 97:
					var a := TAU * k / 96.0
					ring.append(to_screen(c + plane * (Vector3(cos(a), sin(a), 0.0) * float(b.distance))))
				draw_polyline(ring, Color(1, 1, 1, 0.12 if id != selected else 0.35), 1.0, true)
	# Trails.
	for id in trails:
		if not model.has_body(id):
			continue
		var trail: Array = trails[id]
		if trail.size() < 2:
			continue
		var pts := PackedVector2Array()
		for p in trail:
			pts.append(to_screen(p))
		var col: Color = model.settings_of(id).get("color", Color.WHITE)
		col.a = 0.35
		draw_polyline(pts, col, 1.0, true)
	# Clouds round them (sky_clouds.gd): a haze a soft disc, rocks a dotted
	# ring (a belt, in its plane) or circle.
	for id in model.ids():
		var b := model.settings_of(id)
		var kind := SkyClouds.kind(int(b.get("cloud", 0)))
		if kind.is_empty():
			continue
		var c := model.position_of(id)
		var radius := float(b.cloud_radius)
		var col: Color = b.get("cloud_color", Color.WHITE)
		var rim := PackedVector2Array()
		var plane := model.cloud_basis(b, model.t) if str(kind.get("rocks", {}).get("layout", "")) == "belt" else Basis()
		for k in 65:
			var a := TAU * k / 64.0
			rim.append(to_screen(c + plane * (Vector3(cos(a), sin(a), 0.0) * radius)))
		if kind.has("haze"):
			draw_colored_polygon(rim, Color(col.r, col.g, col.b, 0.13))
		if kind.has("rocks"):
			for k in range(0, rim.size() - 1, 2):
				draw_line(rim[k], rim[k + 1], Color(col.r, col.g, col.b, 0.6), 2.0, true)
		else:
			draw_polyline(rim, Color(col.r, col.g, col.b, 0.4), 1.0, true)
	# The bodies.
	for id in model.ids():
		var b := model.settings_of(id)
		var at := to_screen(model.position_of(id))
		var r := _body_px(id)
		var col: Color = b.get("color", Color.WHITE)
		if b.get("shines", false):
			draw_circle(at, r * 2.2, Color(col.r, col.g, col.b, 0.12))
			draw_circle(at, r * 1.5, Color(col.r, col.g, col.b, 0.2))
		draw_circle(at, r, col)
		if id == model.home_id:
			draw_arc(at, r + 4.0, 0.0, TAU, 32, Color(0.5, 1.0, 0.6), 2.0, true)
			if live:
				# Which way is up where you stand (the top of your sky).
				var s := model.spin_angle()
				var up := seen(Vector3(cos(s), sin(s), 0.0))
				up = up.normalized() if up.length() > 0.05 else Vector2.UP
				draw_line(at + up * (r + 4.0), at + up * (r + 26.0), Color(0.5, 1.0, 0.6), 2.0, true)
		if id == selected:
			draw_arc(at, r + 8.0, 0.0, TAU, 32, Color(1, 0.85, 0.3), 2.0, true)
		var label := str(b.get("name", ""))
		if id == model.home_id:
			label += " (you)"
		draw_string(font, at + Vector2(r + 6.0, -r - 2.0), label, HORIZONTAL_ALIGNMENT_LEFT, -1, 14, Color(1, 1, 1, 0.85))
	var note := "Right-drag: look around  Wheel: zoom" + ("  Drag a body: move it" if editable else "")
	if live:
		note = "M: close"
	draw_string(font, Vector2(8, size.y - 8), note, HORIZONTAL_ALIGNMENT_LEFT, -1, 13, Color(1, 1, 1, 0.5))


func _body_at(p_screen: Vector2) -> int:
	var best := 0
	var nearest := 1e9
	for id in model.ids():
		var d := to_screen(model.position_of(id)).distance_to(p_screen)
		if d <= maxf(_body_px(id), 9.0) and d < nearest:
			nearest = d
			best = id
	return best


func _gui_input(event: InputEvent) -> void:
	if model == null:
		return
	if event is InputEventMouseButton:
		var mb := event as InputEventMouseButton
		if mb.button_index in [MOUSE_BUTTON_WHEEL_UP, MOUSE_BUTTON_WHEEL_DOWN] and mb.pressed:
			var before := to_seen(mb.position)
			zoom *= 1.15 if mb.button_index == MOUSE_BUTTON_WHEEL_UP else 1.0 / 1.15
			pan += before - to_seen(mb.position)
			accept_event()
		elif mb.button_index in [MOUSE_BUTTON_RIGHT, MOUSE_BUTTON_MIDDLE]:
			_panning = mb.pressed
			accept_event()
		elif mb.button_index == MOUSE_BUTTON_LEFT and editable:
			if mb.pressed:
				selected = _body_at(mb.position)
				_dragging = selected
				picked.emit(selected)
			else:
				_dragging = 0
			accept_event()
		queue_redraw()
	elif event is InputEventMouseMotion:
		var mm := event as InputEventMouseMotion
		if _panning:
			pan -= mm.relative / zoom
			queue_redraw()
		elif _dragging != 0 and editable:
			_drag_to(_dragging, mm.position)


## Moves a body's settings so it starts under p_screen: one orbiting nothing
## there (at its height); one orbiting something round it in its orbit's
## plane (its distance and angle).
func _drag_to(p_id: int, p_screen: Vector2) -> void:
	for b in bodies:
		if int(b.id) != p_id:
			continue
		var f := Orbits.filled(b)
		var parent := model.settings_of(int(f.parent))
		if parent.is_empty():
			var to = to_plane(p_screen, Vector3(0, 0, float(f.z)), Vector3.BACK)
			if to == null:
				return
			b.x = snappedf(to.x, 1.0)
			b.y = snappedf(to.y, 1.0)
		else:
			var centre := model.layout_position(parent, 0.0)
			var plane := Orbits.orbit_basis(f)
			var to = to_plane(p_screen, centre, plane * Vector3.BACK)
			if to == null:
				return
			var flat: Vector3 = plane.inverse() * (to - centre)
			b.distance = snappedf(maxf(flat.length(), float(parent.radius) + float(f.radius) + 0.5), 0.5)
			b.angle = snappedf(fposmod(rad_to_deg(atan2(flat.y, flat.x)), 360.0), 1.0)
		moved.emit(p_id)
		return
