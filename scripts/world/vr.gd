extends Node
## VR mode: a PC VR headset through OpenXR (made for a Meta Quest 2 on a
## Link cable or Air Link; any OpenXR headset with two controllers works).
##
## Started by launching the game with Godot's `--xr-mode on` (the main
## menu's "VR" button restarts it so: relaunch()). Without a running
## headset, start() returns false and the game is flat as ever.
## `-- --vr-sim` instead: Godot's built-in stereo interface ("Native mobile")
## on the desktop, no headset and no controllers, for testing the stereo
## rendering.
##
## Rendering. The 3D view (world.tscn's Screen/Viewport) renders to the
## headset (use_xr: multiview, both eyes in one pass). The terrain is drawn
## in three passes (terrain_prepass.gdshader marches, terrain_bodies.gdshader
## finds the bodies, terrain.gdshader shades); the first two are ordinary
## viewports, so each eye gets its own pair (the scene's for the left, a
## copy for the right, told apart by the instance uniform vr_pass_eye). All
## of them shoot each pixel's ray from the eye uniforms set here (see
## camera_ray() in terrain_common.gdshaderinc), so they agree exactly.
## OpenXR hands out the eyes' poses and fields of view only on the render
## thread (here: the main thread, while drawing), so they are read just
## after each frame is drawn, and the next frame's eyes are the headset's
## pose then (this frame's, already tracked) times where the eyes sat in
## the head last frame.
##
## Scale: world.player_height voxels are REAL_HEIGHT metres
## (XRServer.world_scale), so 16 voxels tall makes a voxel ~10 cm.
##
## Movement, two ways. The left stick walks (where you look; its click
## jumps). And hands: they collide with the ground and objects; a hand
## touching something stays put, and pushing it moves you the other way
## (push down to rise, back to go forward, off a wall to fly off sideways).
## Let go and you keep the speed you had (a little more, as a jump), and
## fall. Standing up straight your eyes are body_height above the ground
## (lower than in life, so the ground is in reach); crouch and they go
## lower, as they do. Your arms are longer than real ones (arm_length,
## from the shoulders). The right stick's left/right snap-turns.
##
## Sculpting (the right hand; swapped when left-handed): its pointer is the
## crosshair (world.camera takes the hand's aim while the tools run), the
## trigger is the left mouse button (draw, grab, select...), the grip the
## right (carve, or the brush's opposite), the stick changes the radius
## (left / right) and strength (up / down), A undoes and B redoes. "Tip"
## (the hand menu) puts the brush at a point in front of the hand instead
## of where the pointer meets the ground.
##
## Hand menu (vr_menu.gd): Y (or the left menu button) shows it on the left
## hand; point at it with the right hand and pull the trigger to click.

const VRMenu := preload("res://scripts/ui/vr_menu.gd")

const REAL_HEIGHT := 1.7  # metres: world.player_height
const SETTINGS_PATH := "user://vr_settings.cfg"

## The headset's refresh rate to ask for (the highest available up to this).
@export var maximum_refresh_rate := 90.0
## The 3D view's resolution per eye, of what the headset asks for. The
## terrain is ray-marched per pixel: at full resolution a Quest 2 over Link
## (~1830 x 1920 per eye) costs an RTX 2060 ~13 ms a frame for the terrain
## alone; at 0.7 about half that.
var render_scale := 0.7
## Snap turn on the left stick, degrees (0: off).
var snap_degrees := 30.0
## The sculpting hand is the left one.
var left_handed := false
## The brush sits in front of the hand (true) or where its pointer meets
## the ground (false).
var tip_mode := false
## How high your eyes are above the ground standing up straight, metres
## (crouching lowers them from there).
var body_height := 1.0
## How much longer your arms are than real ones (reach from the shoulders).
var arm_length := 1.3
## Every brush the other way (the hand menu's "Opposite": Alt's).
var invert := false

# Movement tuning, in metres and seconds (times `scale` into voxels).
const HAND_RADIUS := 0.06
const BODY_RADIUS := 0.2
const GRAVITY := 9.8
const JUMP_MULTIPLIER := 1.15
const MAX_JUMP_SPEED := 7.5
const VELOCITY_LIMIT := 0.4  # slower than this on letting go: no fling
const UNSTICK_DISTANCE := 0.6  # a hand this far from where it's stuck lets go
const MAX_ARM := 1.5  # a hand farther than this from the head lets go (flung away from it)
const VELOCITY_FRAMES := 6  # frames of movement averaged into the fling
const GROUND_FRICTION := 8.0  # 1/s, sliding on the body
const TIP_DISTANCE := 0.12  # metres in front of the hand, plus the radius
const WALK_SPEED := 2.5  # the stick, full tilt
const WALK_ACCEL := 20.0  # m/s², on the ground
const AIR_ACCEL := 4.0  # m/s², steering in the air
const JUMP_SPEED := 4.0
const STICK_DEADZONE := 0.2
const SHOULDER_DROP := 0.25  # the arms reach from this far below the eyes

var world: Node  # world.gd
var xr: XRInterface
var simulated := false  # --vr-sim
var active := false
var view: SubViewport  # the 3D view (world.camera's)
var origin: XROrigin3D
var head: XRCamera3D
var controllers: Array[XRController3D] = []  # 0 left, 1 right
var scale := 1.0  # voxels per metre (XRServer.world_scale)

# The right eye's march and body passes (the left's are world.gd's).
var right_prepass: SubViewport
var right_bodies: SubViewport
var pass_size := Vector2i.ZERO

# The eyes: where they sit in the head (from the last frame drawn), and
# their views' edges (tangents: left, right, bottom, top).
var eye_in_head: Array[Transform3D] = [Transform3D(), Transform3D()]
var eye_tangents: Array[Vector4] = [Vector4(-1, 1, -1, 1), Vector4(-1, 1, -1, 1)]
var have_views := false

# Movement state.
var velocity := Vector3.ZERO  # voxels / s, the origin's while flying
var hand_pos: Array[Vector3] = [Vector3.ZERO, Vector3.ZERO]  # where each hand is (world, held out of the ground)
var hand_touching: Array[bool] = [false, false]
var hand_ready: Array[bool] = [false, false]  # hand_pos is valid
var history: Array[Vector3] = []  # recent origin velocities
var on_floor := false
## The head's height standing up straight (the origin's space, metres): the
## highest it has been since the start or the last recenter. 0: not yet.
var standing := 0.0
var jump_asked := false
## Tests: hand positions (in the origin's space, metres) used instead of
## the controllers' (null: the controller's); the head's likewise; the
## walking stick; the tool hand's pointer (world) and buttons ("trigger",
## "grip": held).
var debug_hands: Array = [null, null]
var debug_head = null
var debug_stick = null
var debug_aim = null
var debug_buttons := {}

# Input (edge detection), the tool hand's buttons as world.gd's mouse.
var held := {}  # "trigger", "grip" -> bool (the tool hand's)
var pressed_before := {}
var menu: VRMenu
var laser: MeshInstance3D
var hand_meshes: Array[MeshInstance3D] = []
var pointing_at_menu := false
var turn_ready := true
var focused := false
var status_label: Label


const NO_HEADSET_HELP := """VR didn't start: OpenXR found no headset.

Quest 2 on a PC: open the Meta Quest Link app on the PC (Settings >
General: Meta Quest Link is the active OpenXR runtime), connect the
headset with the Link cable (or Air Link), and in the headset accept
Link so you're in the Link home space. Then press VR again."""

## Whether the main menu offers VR (a desktop build; OpenXR is part of it).
static func can_launch() -> bool:
	return OS.has_feature("pc") and ClassDB.class_exists(&"OpenXRInterface")


## Whether an OpenXR runtime is installed and active on this PC (on
## Windows, the Khronos registry key Meta Quest Link sets when it's made the
## active runtime). Asked once a run.
static var _runtime_found := -1
static func runtime_installed() -> bool:
	if _runtime_found < 0:
		_runtime_found = 0
		if can_launch():
			if OS.get_environment("XR_RUNTIME_JSON") != "":
				_runtime_found = 1
			elif OS.get_name() == "Windows":
				var output := []
				_runtime_found = 1 if OS.execute("reg", ["query", "HKLM\\SOFTWARE\\Khronos\\OpenXR\\1", "/v", "ActiveRuntime"], output) == 0 else 0
			elif FileAccess.file_exists("/etc/xdg/openxr/1/active_runtime.json"):
				_runtime_found = 1
	return _runtime_found == 1


## The question when the game opens (main_menu.gd): whether to ask it,
## and stopping it ("Don't ask again").
const LAUNCH_PATH := "user://vr_launch.cfg"
static func asks_on_start() -> bool:
	var c := ConfigFile.new()
	return c.load(LAUNCH_PATH) != OK or bool(c.get_value("launch", "ask_on_start", true))

static func set_asks_on_start(p_on: bool) -> void:
	var c := ConfigFile.new()
	c.load(LAUNCH_PATH)
	c.set_value("launch", "ask_on_start", p_on)
	c.save(LAUNCH_PATH)


## Starts the game again with OpenXR on (Godot's --xr-mode on), going
## straight into p_world_dir (main_menu.gd: --world). The same rendering
## driver as this run (D3D12 unless the command line said otherwise).
static func relaunch(p_world_dir: String) -> bool:
	var args := PackedStringArray()
	if not OS.has_feature("template"):
		args.append_array(["--path", ProjectSettings.globalize_path("res://")])  # (the editor's binary: this project)
	var given := OS.get_cmdline_args()
	for flag in ["--rendering-driver", "--rendering-method"]:
		var at := given.find(flag)
		if at >= 0 and at + 1 < given.size():
			args.append_array([flag, given[at + 1]])
	args.append_array(["--xr-mode", "on", "--", "--vr-launch", "--world", p_world_dir])
	return OS.create_process(OS.get_executable_path(), args) > 0


## Whether this run was started to be VR (the menu's VR button, or
## --xr-mode on), whether or not a headset was found.
static func was_asked_for() -> bool:
	var given := OS.get_cmdline_args()
	var at := given.find("--xr-mode")
	return "--vr-launch" in OS.get_cmdline_user_args() or (at >= 0 and at + 1 < given.size() and given[at + 1] == "on")


## Whether this run is VR: OpenXR running (`--xr-mode on`, with a headset),
## or --vr-sim.
static func requested() -> bool:
	var openxr := XRServer.find_interface("OpenXR")
	if openxr != null and openxr.is_initialized():
		return true
	return "--vr-sim" in OS.get_cmdline_user_args()


func _init(p_world: Node) -> void:
	world = p_world
	name = "VR"


## Sets everything up, once the world's camera, passes and player exist.
## False (and nothing done) without a headset.
func start() -> bool:
	var openxr := XRServer.find_interface("OpenXR")
	if openxr != null and openxr.is_initialized():
		xr = openxr
	elif "--vr-sim" in OS.get_cmdline_user_args():
		xr = XRServer.find_interface("Native mobile")
		if xr == null:
			push_warning("VR sim: no 'Native mobile' XR interface in this build")
			return false
		xr.set("k1", 0.0)  # no lens warp: the plain stereo pair
		xr.set("k2", 0.0)
		if not xr.initialize():
			return false
		simulated = true
	else:
		return false
	XRServer.primary_interface = xr
	_load_settings()
	view = world.camera.get_viewport() as SubViewport
	scale = world.player_height / REAL_HEIGHT
	XRServer.world_scale = scale

	origin = XROrigin3D.new()
	origin.name = "VROrigin"
	view.add_child(origin)
	origin.current = true
	head = XRCamera3D.new()
	head.name = "Head"
	head.near = 0.05 * scale
	head.far = world.camera.far
	origin.add_child(head)
	head.current = true
	for side in ["left_hand", "right_hand"]:
		var c := XRController3D.new()
		c.name = side.capitalize().replace(" ", "")
		c.tracker = side
		# (Godot names a tracker's poses after the action map's pose actions
		# minus "_pose": grip_pose -> "grip", aim_pose -> "aim".)
		c.pose = &"grip"
		origin.add_child(c)
		controllers.append(c)
		var mesh := _hand_mesh()
		view.add_child(mesh)  # (in world space: held out of the ground)
		hand_meshes.append(mesh)
	laser = _laser_mesh()
	view.add_child(laser)

	# Stand where the player is, facing the way the camera did.
	var feet: Vector3 = world.player.global_position
	origin.global_transform = Transform3D(Basis(Vector3.UP, world.yaw), feet)
	_set_body_size()

	view.use_xr = true
	view.scaling_3d_scale = render_scale
	# The desktop window no longer shows the view (it can't show a
	# multiview image), but the viewport must keep updating: see-through
	# rather than hidden (hiding a SubViewportContainer stops its viewport).
	world.screen.modulate.a = 0.0
	_use_vr_shaders()
	_make_right_eye_passes()
	world.assume_captured = true  # the tools act without a captured mouse
	DisplayServer.window_set_vsync_mode(DisplayServer.VSYNC_DISABLED)  # the headset paces frames

	RenderingServer.frame_pre_draw.connect(_set_eyes)
	RenderingServer.frame_post_draw.connect(_read_views)
	if xr is OpenXRInterface:
		var o := xr as OpenXRInterface
		o.session_begun.connect(_on_session_begun)
		o.session_focussed.connect(func() -> void: focused = true)
		o.session_visible.connect(func() -> void: focused = false)
		o.session_stopping.connect(func() -> void: focused = false)
		o.pose_recentered.connect(recenter)

	menu = VRMenu.new(self)
	view.add_child(menu)
	_make_status_label()
	active = true
	print("VR: %s running, world scale %.2f voxels/m, render scale %.2f" % [xr.get_name(), scale, render_scale])
	return true


## The highest refresh rate up to maximum_refresh_rate, and physics at the
## same rate (the body moves in physics frames; at another rate it judders).
func _on_session_begun() -> void:
	var o := xr as OpenXRInterface
	var rate := o.display_refresh_rate
	for r in o.get_available_display_refresh_rates():
		if r > rate and r <= maximum_refresh_rate:
			rate = r
	if rate > 0.0:
		if rate != o.display_refresh_rate:
			o.display_refresh_rate = rate
		Engine.physics_ticks_per_second = roundi(rate)
		Engine.max_physics_steps_per_frame = 4
	print("VR: session begun, %.0f Hz, render target %s per eye" % [rate, xr.get_render_target_size()])


# --- Rendering ---------------------------------------------------------------

## The right eye's march and body passes: copies of the left's (world.gd's
## Prepass and Bodies), on the same materials, their quads telling the
## shaders which eye (vr_pass_eye).
func _make_right_eye_passes() -> void:
	var left_prepass: SubViewport = world.prepass_viewport
	var left_bodies: SubViewport = world.body_viewport
	right_bodies = _pass_viewport("BodiesRight", terrain_material("body"))
	right_prepass = _pass_viewport("PrepassRight", terrain_material("prepass"))
	view.add_child(right_bodies)
	right_bodies.add_child(right_prepass)  # (inside it: renders first)
	var body_material: ShaderMaterial = world.terrain.body_material
	body_material.set_shader_parameter("prepass_texture_right", right_prepass.get_texture())
	var material: ShaderMaterial = world.terrain.material
	material.set_shader_parameter("prepass_texture_right", right_prepass.get_texture())
	material.set_shader_parameter("body_texture_right", right_bodies.get_texture())
	# The left eye's quads say so too (0 is the default; set for clarity).
	for vp: SubViewport in [left_prepass, left_bodies]:
		for child in vp.get_children():
			if child is MeshInstance3D:
				child.set_instance_shader_parameter("vr_pass_eye", 0)
	_fit_passes()


func terrain_material(p_which: String) -> ShaderMaterial:
	match p_which:
		"prepass": return world.terrain.prepass_material
		"body": return world.terrain.body_material
	return world.terrain.material


func _pass_viewport(p_name: String, p_material: ShaderMaterial) -> SubViewport:
	var vp := SubViewport.new()
	vp.name = p_name
	vp.own_world_3d = true
	vp.handle_input_locally = false
	vp.use_hdr_2d = true  # (a float target)
	vp.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	var cam := Camera3D.new()
	cam.far = world.camera.far
	vp.add_child(cam)
	var quad := MeshInstance3D.new()
	var model := world.prepass_viewport.get_node("TerrainView") as MeshInstance3D
	quad.mesh = model.mesh  # the screen-filling quad
	quad.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	quad.extra_cull_margin = model.extra_cull_margin
	quad.material_override = p_material
	vp.add_child(quad)
	quad.set_instance_shader_parameter("vr_pass_eye", 1)
	cam.current = true
	return vp


## The passes are the size the headset's view renders at (each eye).
func _fit_passes() -> void:
	var target := xr.get_render_target_size()
	var size := Vector2i(maxi(int(target.x * render_scale), 2), maxi(int(target.y * render_scale), 2))
	if size == pass_size:
		return
	pass_size = size
	for vp: SubViewport in [world.prepass_viewport, world.body_viewport, right_prepass, right_bodies]:
		vp.size = size


func set_render_scale(p_scale: float) -> void:
	render_scale = clampf(p_scale, 0.3, 1.2)
	view.scaling_3d_scale = render_scale
	_fit_passes()
	save_settings()


## The terrain's three shaders, swapped for copies compiled with VR_STEREO
## (the eyes' rays: see terrain_common.gdshaderinc). Flat play never
## compiles the VR code, so it runs exactly as before. (A material keeps
## its parameters when its shader changes.)
func _use_vr_shaders() -> void:
	for which in ["main", "prepass", "body"]:
		var m := terrain_material(which)
		if m != null and m.shader != null:
			m.shader = stereo_shader(m.shader)


## A copy of p_shader with VR_STEREO defined.
static func stereo_shader(p_shader: Shader) -> Shader:
	var copy := Shader.new()
	copy.code = "#define VR_STEREO\n" + p_shader.code
	return copy


## Before each frame is drawn: the eyes' rays for the shaders. The head's
## pose is this frame's (tracked before the game's frame ran); where the
## eyes sit in it and their fields of view, the last frame's.
func _set_eyes() -> void:
	if not active or not is_instance_valid(origin):
		return
	_fit_passes()
	var to_world := origin.global_transform * head.transform
	var positions := PackedVector3Array()
	var xs := PackedVector3Array()
	var ys := PackedVector3Array()
	var zs := PackedVector3Array()
	var tangents: Array[Vector4] = []
	for v in 2:
		var eye := to_world * _eye_in_head(v)
		positions.append(eye.origin)
		xs.append(eye.basis.x.normalized())
		ys.append(eye.basis.y.normalized())
		zs.append(eye.basis.z.normalized())
		tangents.append(eye_tangents[v])
	for which in ["main", "prepass", "body"]:
		var m := terrain_material(which)
		if m == null:
			continue
		m.set_shader_parameter("vr_eye_position", positions)
		m.set_shader_parameter("vr_eye_x", xs)
		m.set_shader_parameter("vr_eye_y", ys)
		m.set_shader_parameter("vr_eye_z", zs)
		m.set_shader_parameter("vr_eye_tangents", tangents)


func _eye_in_head(p_view: int) -> Transform3D:
	if have_views:
		return eye_in_head[p_view]
	# Until the first frame is drawn: eyes 6.4 cm apart, straight ahead.
	return Transform3D(Basis(), Vector3((-0.032 if p_view == 0 else 0.032) * scale, 0.0, 0.0))


## After each frame is drawn (still on the render thread, which OpenXR
## needs): where the eyes were in the head, and their fields of view.
func _read_views() -> void:
	if not active or not is_instance_valid(head):
		return
	if xr is OpenXRInterface and not (xr as OpenXRInterface).is_initialized():
		return
	var head_local := head.transform
	# (OpenXR's fields of view are fixed; the simulator's depend on the
	# aspect, which the renderer takes from the render target.)
	var size := xr.get_render_target_size()
	var aspect := size.x / maxf(size.y, 1.0)
	for v in 2:
		var eye_local := xr.get_transform_for_view(v, Transform3D())
		eye_in_head[v] = head_local.affine_inverse() * eye_local
		var p := xr.get_projection_for_view(v, aspect, head.near, head.far)
		eye_tangents[v] = tangents_of(p)
	have_views = true


## A projection's edges as tangents (left, right, bottom, top): where its
## clip space's edges are, at unit distance in front.
static func tangents_of(p_projection: Projection) -> Vector4:
	var inv := p_projection.inverse()
	var lb := inv * Vector4(-1.0, -1.0, 0.5, 1.0)
	var rt := inv * Vector4(1.0, 1.0, 0.5, 1.0)
	var a := Vector3(lb.x, lb.y, lb.z) / lb.w
	var b := Vector3(rt.x, rt.y, rt.z) / rt.w
	return Vector4(a.x / -a.z, b.x / -b.z, a.y / -a.z, b.y / -b.z)


# --- Each frame (from world.gd) -------------------------------------------

## Start of world.gd's _process: input, the hands, the menu.
func update(delta: float) -> void:
	if world.player_height / REAL_HEIGHT != scale:
		_set_scale()
	_read_buttons()
	var menu_hand := _menu_hand()
	var tool_hand := _tool_hand()
	var tool_c := controllers[tool_hand]
	var menu_c := controllers[menu_hand]

	# (The menu hand's stick walks: physics_step(); its click jumps.)
	if _just_pressed(menu_hand, "primary_click"):
		jump_asked = true
	if _just_pressed(menu_hand, "by_button") or _just_pressed(menu_hand, "menu_button"):
		menu.toggle()

	# The pointer: the menu first, then the world.
	var aim := aim_transform()
	var menu_hit = menu.pointer(aim.origin, -aim.basis.z) if menu.visible else null
	pointing_at_menu = menu_hit != null
	var stick := tool_c.get_vector2("primary") if tool_c.get_has_tracking_data() else Vector2.ZERO
	if pointing_at_menu:
		menu.press(_held(tool_hand, "trigger"))
		menu.scroll(stick.y, delta)
	else:
		menu.press(false)
		# The tool hand's stick: left/right snap-turns (about the head),
		# up/down changes the radius (multiplied, so small brushes change
		# finely and big ones quickly; the strength is in the hand menu).
		if snap_degrees > 0.0:
			if turn_ready and absf(stick.x) > 0.7 and absf(stick.x) > absf(stick.y):
				_snap_turn(-signf(stick.x) * deg_to_rad(snap_degrees))
				turn_ready = false
			elif absf(stick.x) < 0.3:
				turn_ready = true
		if absf(stick.y) > 0.25 and absf(stick.y) > absf(stick.x):
			world.brush_radius = clampf(world.brush_radius * exp(stick.y * 1.2 * delta), 1.0, 48.0)
			world.radius_target = -1.0
		if _just_pressed(tool_hand, "ax_button") and not world.stroking:
			world._undo()
		if _just_pressed(tool_hand, "by_button") and not world.stroking:
			world._redo()
	held["trigger"] = _held(tool_hand, "trigger") and not pointing_at_menu and not menu.clicking
	held["grip"] = _held(tool_hand, "grip") and not pointing_at_menu
	_update_hand_meshes()
	_update_status()


## world.gd's mouse buttons, from the tool hand.
func is_held(p_button: MouseButton) -> bool:
	match p_button:
		MOUSE_BUTTON_LEFT: return held.get("trigger", false)
		MOUSE_BUTTON_RIGHT: return held.get("grip", false)
	return false


## Where the tools aim from: the tool hand's pointer (its aim pose), or the
## head's view without controllers (the simulator).
func aim_transform() -> Transform3D:
	if debug_aim != null:
		return debug_aim
	var c := controllers[_tool_hand()]
	if not c.get_has_tracking_data():
		return origin.global_transform * head.transform
	var tracker := XRServer.get_tracker(c.tracker) as XRPositionalTracker
	var pose: XRPose = tracker.get_pose(&"aim") if tracker != null else null
	var local: Transform3D = pose.get_adjusted_transform() if pose != null and pose.has_tracking_data else c.transform
	local.origin = _extend(local.origin)  # (from the long-armed hand)
	return origin.global_transform * local


## The brush in front of the tool hand (tip mode).
func tip_point() -> Vector3:
	var aim := aim_transform()
	return aim.origin - aim.basis.z * (TIP_DISTANCE * scale + world.brush_radius)


## Before the tools run (world.gd's _process): world.camera is the tool
## hand's pointer, so everything that aims from it aims from the hand.
func aim_camera() -> void:
	var aim := aim_transform()
	world.camera.global_transform = Transform3D(aim.basis.orthonormalized(), aim.origin)


## After the tools: world.camera is the head again (level: no roll), for
## the clipmap's centre, the sun's shadows, saving and the keyboard.
func head_camera() -> void:
	var t := origin.global_transform * head.transform
	var forward := -t.basis.z
	if absf(forward.normalized().y) > 0.99:
		forward = -t.basis.y
	world.camera.global_transform = Transform3D(Basis.looking_at(forward, Vector3.UP), t.origin)
	laser.visible = false
	if debug_aim == null and not controllers[_tool_hand()].get_has_tracking_data():
		return  # (no pointer: the simulator, or the controller asleep)
	var aim := aim_transform()
	var end = menu.pointer_point if pointing_at_menu else (world.brush_preview.global_position if world.brush_preview.visible and not tip_mode else null)
	if end != null:
		_place_laser(aim.origin, end)


# --- Movement ----------------------------------------------------------------

## A physics frame (world.gd's _physics_process, instead of walking): the
## hands push the body, which falls, slides and stops on things.
func physics_step(delta: float) -> void:
	var dt := maxf(delta, 1e-4)
	var player: DensityCharacter3D = world.player
	var to_world := origin.global_transform
	# (The body hangs from the head as if standing up straight: see
	# _standing_head_local(). The real head, for the arms' reach.)
	var head_now := to_world * _standing_head_local()
	var head_real := to_world * _head_local()

	# The stick: walking, where the head looks. Hands don't hold on then.
	var walk := _walk_velocity(to_world)
	var walking := walk != Vector3.ZERO

	# The hands: each one that touches holds still, and the body moves
	# instead; the move both ask for, averaged when both do.
	var moves: Array[Vector3] = []
	var touching_any := false
	for i in 2:
		if not _hand_tracked(i):
			hand_ready[i] = false
			hand_touching[i] = false
			continue
		var target := to_world * _hand_local(i)
		if not hand_ready[i]:
			hand_pos[i] = target
			hand_ready[i] = true
		if walking or not _hand_collides(i):
			continue
		# (A nudge down keeps a resting hand touching.)
		var travel := target - hand_pos[i] + Vector3.DOWN * 2.0 * GRAVITY * scale * dt * dt
		var hit = _sweep(hand_pos[i], travel, -1)
		if hit != null:
			# Stuck: the body moves so the hand stays (where it touched first).
			var stay: Vector3 = hand_pos[i] if hand_touching[i] else hit
			moves.append(stay - target)
			touching_any = true
	var move := Vector3.ZERO
	for m in moves:
		move += m
	if moves.size() > 1:
		move /= moves.size()

	if touching_any:
		velocity = Vector3.ZERO  # (set from the movement below)
	else:
		velocity += Vector3.DOWN * GRAVITY * scale * dt
		var level := Vector3(velocity.x, 0.0, velocity.z)
		if walking:
			level = level.move_toward(walk, (WALK_ACCEL if on_floor else AIR_ACCEL) * scale * dt)
		elif on_floor:
			level *= exp(-GROUND_FRICTION * dt)
		velocity.x = level.x
		velocity.z = level.z
		if jump_asked and on_floor:
			velocity.y = JUMP_SPEED * scale
		move = velocity * dt
	jump_asked = false

	# The body: a capsule hanging below the head (also following the head
	# as you walk about the room), stopped by the ground and objects.
	var want_feet := head_now + move - Vector3.UP * body_height * scale
	var from_feet := player.global_position
	player.velocity = (want_feet - from_feet) / dt
	player.move_and_slide()
	var blocked := player.global_position - want_feet
	on_floor = player.is_on_floor()
	origin.global_position += move + blocked
	if blocked.length() > 1e-4:
		var n := blocked.normalized()
		if velocity.dot(n) < 0.0:
			velocity -= n * velocity.dot(n)  # (no speed into what stopped it)
	if on_floor and velocity.y < 0.0:
		velocity.y = 0.0

	# How the body moved (not counting walking about the room), for the
	# speed kept on letting go.
	history.append((move + blocked) / dt)
	if history.size() > VELOCITY_FRAMES:
		history.pop_front()
	var average := Vector3.ZERO
	for h in history:
		average += h
	average /= history.size()

	# The hands again, from where the body is now: each goes where it's
	# tracked, unless something's in the way (then it stops there, touching).
	to_world = origin.global_transform
	var any_touching := false
	for i in 2:
		if not hand_ready[i]:
			continue
		var target := to_world * _hand_local(i)
		if walking or not _hand_collides(i):
			hand_pos[i] = target
			hand_touching[i] = false
			continue
		var hit = _sweep(hand_pos[i], target - hand_pos[i], i)
		var was := hand_touching[i]
		if hit != null:
			hand_pos[i] = hit
			hand_touching[i] = true
		else:
			hand_pos[i] = target
			hand_touching[i] = false
		# Pulled well away from where it's stuck (or too far out): free.
		if hand_touching[i] and (target.distance_to(hand_pos[i]) > UNSTICK_DISTANCE * scale or target.distance_to(head_real) > MAX_ARM * arm_length * scale):
			hand_pos[i] = target
			hand_touching[i] = false
		if hand_touching[i] and not was:
			controllers[i].trigger_haptic_pulse(&"haptic", 0.0, 0.3, 0.04, 0.0)
		any_touching = any_touching or hand_touching[i]

	# Letting go (or pushing hard): the body keeps the hands' speed.
	if not walking and (any_touching or touching_any):
		if average.length() > VELOCITY_LIMIT * scale:
			velocity = average * JUMP_MULTIPLIER
			if velocity.length() > MAX_JUMP_SPEED * scale:
				velocity = velocity.normalized() * MAX_JUMP_SPEED * scale
		else:
			velocity = Vector3.ZERO


## A hand's way from p_from along p_travel: where it stops touching
## something (the ground or an object), or null if nothing's in the way
## (or it moves away from what it touches). p_hand >= 0: an object in the
## way is pushed (the hand's last sweep each frame).
func _sweep(p_from: Vector3, p_travel: Vector3, p_hand: int):
	var r := HAND_RADIUS * scale
	var touch := -r  # the density (about minus the distance) where the hand's sphere meets the ground
	var skin := 0.2 * r  # a hand this much farther is still touching
	var length := p_travel.length()
	var terrain: SculptTerrain = world.terrain
	var d0 := terrain.get_density(p_from)
	if d0 > touch - skin:
		# Touching (or in) the ground already: stuck while it would still
		# touch where it's going, or goes into the ground (sliding along
		# it holds too: that's how you run); lifted off, free.
		if length < 1e-5:
			return p_from
		if terrain.get_density(p_from + p_travel) > touch - skin:
			return p_from
		var n := _ground_normal(p_from)
		return p_from if p_travel.dot(n) < 0.0 else null
	if length < 1e-5:
		return null
	var dir := p_travel / length
	# Sphere-trace (the density is about the distance to the ground), then
	# narrow down where it first touches.
	var t := 0.0
	var outside := 0.0
	var hit = null
	for _step in 32:
		var d := terrain.get_density(p_from + dir * t)
		if d > touch:
			var lo := outside
			var hi := t
			for _k in 8:
				var mid := (lo + hi) * 0.5
				if terrain.get_density(p_from + dir * mid) > touch:
					hi = mid
				else:
					lo = mid
			hit = p_from + dir * lo
			break
		if t >= length:
			break
		outside = t
		t = minf(t + maxf((touch - d) * 0.8, r * 0.25), length)
	# Objects (balls, frogs, pieces): the first one in the way.
	var limit := length + r if hit == null else p_from.distance_to(hit) + r
	var aimed := DensityBody3D.raycast_bodies(p_from, dir, limit)
	if not aimed.is_empty():
		var at: Vector3 = aimed.position - dir * r
		var body := aimed.body as DensityBody3D
		if body != null and p_hand >= 0:
			# A push: what the hand's moving at, into it.
			var speed := length / maxf(get_physics_process_delta_time(), 1e-4)
			body.apply_central_impulse(dir * minf(speed, 20.0 * scale) * 0.05 * body.mass)
		return at
	return hit


func _ground_normal(p_point: Vector3) -> Vector3:
	var terrain: SculptTerrain = world.terrain
	var e := 0.5
	var g := Vector3(
		terrain.get_density(p_point + Vector3(e, 0, 0)) - terrain.get_density(p_point - Vector3(e, 0, 0)),
		terrain.get_density(p_point + Vector3(0, e, 0)) - terrain.get_density(p_point - Vector3(0, e, 0)),
		terrain.get_density(p_point + Vector3(0, 0, e)) - terrain.get_density(p_point - Vector3(0, 0, e)))
	return -g.normalized() if g.length() > 1e-6 else Vector3.UP  # (density grows into the ground)


## The stick's walking velocity (voxels/s, level): where the head looks.
func _walk_velocity(p_to_world: Transform3D) -> Vector3:
	var s: Vector2
	if debug_stick != null:
		s = debug_stick
	else:
		var c := controllers[_menu_hand()]
		if not c.get_has_tracking_data():
			return Vector3.ZERO
		s = c.get_vector2("primary")
	if s.length() < STICK_DEADZONE:
		return Vector3.ZERO
	s = s.normalized() * minf((s.length() - STICK_DEADZONE) / (1.0 - STICK_DEADZONE), 1.0)
	var look := (p_to_world.basis * head.transform.basis).orthonormalized()
	var forward := -look.z
	forward.y = 0.0
	if forward.length() < 0.1:
		forward = look.y  # (looking straight down: the top of the head's way)
		forward.y = 0.0
	if forward.length() < 1e-4:
		return Vector3.ZERO
	forward = forward.normalized()
	var right := Vector3(-forward.z, 0.0, forward.x)
	return (right * s.x + forward * s.y) * WALK_SPEED * scale


## Whether a hand collides: not the tool hand while it sculpts.
func _hand_collides(p_hand: int) -> bool:
	return not (p_hand == _tool_hand() and (held.get("trigger", false) or held.get("grip", false)))


func _hand_tracked(p_hand: int) -> bool:
	return debug_hands[p_hand] != null or controllers[p_hand].get_has_tracking_data()


## Where a hand's collision sphere is, in the origin's space: a little in
## front of the grip (the knuckles), or the test's; out on the long arm.
func _hand_local(p_hand: int) -> Vector3:
	if debug_hands[p_hand] != null:
		return _extend(debug_hands[p_hand] * scale)
	var c := controllers[p_hand]
	return _extend(c.transform * (Vector3(0.0, 0.0, -0.04) * scale))


## A point held in the real hand (the origin's space), where the long arm
## puts it: arm_length times as far from the shoulders.
func _extend(p_local: Vector3) -> Vector3:
	var shoulders := _head_local() + Vector3.DOWN * SHOULDER_DROP * scale
	return shoulders + (p_local - shoulders) * arm_length


## The head in the origin's space (voxels), or the test's.
func _head_local() -> Vector3:
	return debug_head * scale if debug_head != null else head.transform.origin


## The head standing up straight: where it is across, at its standing
## height (the origin's space). The body hangs from this, not the head, so
## crouching lowers the eyes instead of lifting the body.
func _standing_head_local() -> Vector3:
	var h := _head_local()
	if standing <= 0.0 or h.y > standing * scale:
		standing = minf(h.y / scale, 2.5)  # (the highest yet; recenter() starts over)
	return Vector3(h.x, standing * scale, h.z)


## Recenter (the hand menu; or the headset's own): faces the headset
## forward again and takes its height now as standing up straight.
func recenter() -> void:
	XRServer.center_on_hmd(XRServer.RESET_BUT_KEEP_TILT, true)
	standing = 0.0


func _snap_turn(p_angle: float) -> void:
	var pivot := origin.global_transform * head.transform.origin
	var turn := Transform3D(Basis(Vector3.UP, p_angle), Vector3.ZERO)
	var t := origin.global_transform
	t.origin -= pivot
	t = turn * t
	t.origin += pivot
	origin.global_transform = t
	velocity = turn.basis * velocity
	for i in 2:
		hand_ready[i] = false  # (the hands jump with the view: no sweep)
		hand_touching[i] = false


## world.gd moved everything (crossing the world's edge): the origin too.
func shift(p_offset: Vector3) -> void:
	origin.global_position += p_offset
	for i in 2:
		hand_pos[i] += p_offset


## Moves the player (world.gd's respawn(), with the head at p_eye).
func place_head_at(p_eye: Vector3) -> void:
	var head_now := origin.global_transform * _standing_head_local()
	origin.global_position += p_eye - head_now
	velocity = Vector3.ZERO
	for i in 2:
		hand_ready[i] = false
		hand_touching[i] = false
	world.player.global_position = p_eye - Vector3.UP * body_height * scale


func _set_scale() -> void:
	scale = world.player_height / REAL_HEIGHT
	XRServer.world_scale = scale
	head.near = 0.05 * scale
	_set_body_size()
	for i in 2:
		hand_ready[i] = false


## The body capsule (world.player) for VR: body_height long from the head
## down, BODY_RADIUS wide; no floor snapping (the head decides its height).
func _set_body_size() -> void:
	var player: DensityCharacter3D = world.player
	player.radius = maxf(BODY_RADIUS * scale, 0.5)
	player.height = maxf(body_height * scale, player.radius * 2.0 + 0.5)
	player.floor_snap_length = 0.0
	player.step_height = 0.15 * scale


func set_body_height(p_metres: float) -> void:
	body_height = clampf(p_metres, 0.4, 2.0)
	_set_body_size()
	save_settings()


func set_arm_length(p_times: float) -> void:
	arm_length = clampf(p_times, 1.0, 2.5)
	save_settings()


# --- Input -------------------------------------------------------------------

func _tool_hand() -> int:
	return 0 if left_handed else 1


func _menu_hand() -> int:
	return 1 if left_handed else 0


func _held(p_hand: int, p_action: String) -> bool:
	if p_hand == _tool_hand() and debug_buttons.has(p_action):
		return debug_buttons[p_action]
	var c := controllers[p_hand]
	if not c.get_has_tracking_data():
		return false
	match p_action:
		"trigger", "grip":
			# Some hysteresis, so a half-pull doesn't flicker.
			var key := "%d%s" % [p_hand, p_action]
			var v := c.get_float(p_action)
			var on: bool = v > (0.35 if pressed_before.get(key + "_held", false) else 0.6)
			pressed_before[key + "_held"] = on
			return on
	return c.is_button_pressed(p_action)


var _buttons_now := {}
var _buttons_last := {}

func _read_buttons() -> void:
	_buttons_last = _buttons_now
	_buttons_now = {}
	for i in 2:
		var c := controllers[i]
		for b in ["ax_button", "by_button", "menu_button", "primary_click"]:
			_buttons_now["%d%s" % [i, b]] = c.get_has_tracking_data() and c.is_button_pressed(b)


func _just_pressed(p_hand: int, p_button: String) -> bool:
	var key := "%d%s" % [p_hand, p_button]
	return _buttons_now.get(key, false) and not _buttons_last.get(key, false)


# --- Looks -------------------------------------------------------------------

func _hand_mesh() -> MeshInstance3D:
	var m := MeshInstance3D.new()
	var sphere := SphereMesh.new()
	sphere.radius = 1.0
	sphere.height = 2.0
	sphere.radial_segments = 16
	sphere.rings = 8
	m.mesh = sphere
	var mat := StandardMaterial3D.new()
	mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	mat.albedo_color = Color(0.95, 0.85, 0.7)
	m.material_override = mat
	m.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	return m


func _laser_mesh() -> MeshInstance3D:
	var m := MeshInstance3D.new()
	var box := BoxMesh.new()
	box.size = Vector3(1.0, 1.0, 1.0)
	m.mesh = box
	var mat := StandardMaterial3D.new()
	mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	mat.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	mat.albedo_color = Color(1.0, 0.95, 0.7, 0.5)
	m.material_override = mat
	m.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	m.visible = false
	return m


func _place_laser(p_from: Vector3, p_to: Vector3) -> void:
	var length := p_from.distance_to(p_to)
	if length < 1e-3:
		return
	var thick := 0.004 * scale
	var dir := (p_to - p_from) / length
	var up := Vector3.UP if absf(dir.y) < 0.99 else Vector3.RIGHT
	var b := Basis.looking_at(dir, up)
	b = b.scaled_local(Vector3(thick, thick, length))
	laser.global_transform = Transform3D(b, (p_from + p_to) * 0.5)
	laser.visible = true


func _update_hand_meshes() -> void:
	for i in 2:
		var m := hand_meshes[i]
		m.visible = hand_ready[i] or controllers[i].get_has_tracking_data()
		var at := hand_pos[i] if hand_ready[i] else origin.global_transform * _hand_local(i)
		m.global_transform = Transform3D(Basis().scaled(Vector3.ONE * HAND_RADIUS * scale), at)
		var mat := m.material_override as StandardMaterial3D
		mat.albedo_color = Color(0.6, 0.9, 1.0) if hand_touching[i] else Color(0.95, 0.85, 0.7)


## The desktop window: says the view is in the headset.
func _make_status_label() -> void:
	status_label = Label.new()
	status_label.add_theme_font_size_override("font_size", 28)
	status_label.position = Vector2(24, 120)
	world.hud.add_child(status_label)


func _update_status() -> void:
	if status_label == null:
		return
	var mode: String = "simulated (--vr-sim)" if simulated else String(xr.get_name())
	status_label.text = "VR: %s. The view is in the headset.\nRender scale %.2f, %d FPS" % [mode, render_scale, Engine.get_frames_per_second()]


# --- Settings ----------------------------------------------------------------

func _load_settings() -> void:
	var c := ConfigFile.new()
	if c.load(SETTINGS_PATH) != OK:
		return
	render_scale = c.get_value("vr", "render_scale", render_scale)
	snap_degrees = c.get_value("vr", "snap_degrees", snap_degrees)
	left_handed = c.get_value("vr", "left_handed", left_handed)
	tip_mode = c.get_value("vr", "tip_mode", tip_mode)
	body_height = c.get_value("vr", "body_height", body_height)
	arm_length = c.get_value("vr", "arm_length", arm_length)


func save_settings() -> void:
	var c := ConfigFile.new()
	c.set_value("vr", "render_scale", render_scale)
	c.set_value("vr", "snap_degrees", snap_degrees)
	c.set_value("vr", "left_handed", left_handed)
	c.set_value("vr", "tip_mode", tip_mode)
	c.set_value("vr", "body_height", body_height)
	c.set_value("vr", "arm_length", arm_length)
	c.save(SETTINGS_PATH)
