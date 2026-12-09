extends Node

## Native terrain (gdextension/src/sculpt_terrain.cpp): endless floating
## islands or Minecraft-like ground (its world_type), edited with
## apply_brush(), saved to its save_path, and drawn by the raymarching shader
## in terrain.gdshader. World settings are on that node.
@export var terrain : SculptTerrain
## Shows the 320x180 SubViewport the 3D view renders into, scaled up to fill
## the window with nearest-neighbour filtering (chunky pixels). The HUD is
## drawn separately at full resolution.
@export var screen : SubViewportContainer
@export var camera : Camera3D
## What G drops (Shift+G switches): which of creatures.gd KINDS.
var creature := 0
## A message shown in the status panel for a moment (notice_until, msec).
var notice := ""
var notice_until := 0
## The march pass (terrain_prepass.gdshader): where each pixel's ray hits
## the terrain, worked out in a pass of its own before the terrain shader
## shades it, at the same size. Its camera is `camera`'s, copied just before
## each frame is drawn (_sync_prepass_camera()): the terrain shader takes
## its hits as they are, so the two must match exactly.
@export var prepass_viewport : SubViewport
## The body pass (terrain_bodies.gdshader): the nearest drawn body each
## pixel's ray hits, likewise in a pass of its own, made by _make_body_pass().
var body_viewport: SubViewport
var body_camera: Camera3D
@export var prepass_camera : Camera3D
## Sphere showing where and how big the brush is.
@export var brush_preview : MeshInstance3D
@export var info_label : Label

@export_group("Controls")
@export var mouse_sensitivity := 0.005
## Flying speed in voxels per second (sprint is 4x).
@export var move_speed := 30.0
@export_range(0.1, 48.0) var brush_radius := 16.0
## Draw / carve: how fast the surface moves at the brush centre, in voxels per
## second. Smooth / flatten: how fast it blends towards the target.
@export_range(0.5, 64.0) var brush_strength := 8.0
## How far away you can sculpt, in voxels.
@export var reach := 300.0
## Player height in voxels (the camera is at the top).
@export var player_height := 16.0
## Player width: the radius of its capsule, in voxels.
@export var player_radius := 3.0
## Voxels per second squared.
@export var gravity := 120.0
## Upward speed a jump starts with, voxels per second.
@export var jump_speed := 69.0  # (about 20 voxels high, as before gravity was halved)


## The player: a capsule of spheres that slides through the terrain's
## density field (DensityCharacter3D, no collision meshes), its feet at its
## origin. Balls and frogs bounce off it; it can stand on them.
var player: DensityCharacter3D
## Physics objects (physics_objects.gd): balls thrown with F, and loose
## pieces (P, Ctrl+O, cut off), saved with the world.
const PhysicsObjects := preload("res://scripts/objects/physics_objects.gd")
var objects: PhysicsObjects
## Frogs and chiggins (creatures.gd): saved with the world, and every one
## of a kind shares its shape and animations.
const Creatures := preload("res://scripts/objects/entities/creatures.gd")
var creatures: Creatures
## Creatures turning up around you (spawner.gd: the world's Entities tab).
const Spawner := preload("res://scripts/objects/entities/spawner.gd")
var spawner: Spawner
## World features (features.gd): trees, mushrooms... given to the terrain's
## generator before the world opens.
const Features := preload("res://scripts/features/features.gd")
const Biomes := preload("res://scripts/world/biomes.gd")
## The saved worlds (the menu's): which one this opens.
const Worlds := preload("res://scripts/menu/worlds.gd")
const PauseMenu := preload("res://scripts/ui/pause_menu.gd")
const MENU_SCENE := "res://scenes/main_menu.tscn"
## The open world's extra settings (world_settings.gd's "extra" ones: sky,
## features, gravity), as apply_extras() applied them.
var world_extras := {}
## Survival mode (the world's "Game mode"): no tools but digging (left
## button) and building (right) with material from the inventory; digging
## drops what it takes (material_drops.gd), and walking up to it picks it
## up. Ctrl + wheel sets the dig's size, the wheel or 1-9 the slot in hand.
var survival := false
const Inventory := preload("res://scripts/world/inventory.gd")
const MaterialDrops := preload("res://scripts/objects/material_drops.gd")
const InventoryScreen := preload("res://scripts/ui/inventory_screen.gd")
var inventory_screen: InventoryScreen  # (E in survival: the slots and the crafting canvas)
var inventory := Inventory.new()
var drops: MaterialDrops
var survival_radius := 2.0
var survival_unit := 8  # a trowel's bricks', a chisel's blocks' size picked (Ctrl + wheel: brick_unit())
const SurvivalTools := preload("res://scripts/world/survival_tools.gd")
const ItemModels := preload("res://scripts/world/item_models.gd")
var item_models: ItemModels  # (survival's tools as 3D models, and their icons)
var held_view: MeshInstance3D  # the tool in hand, in front of the camera
var survival_blocking := false  # a sword held up (the right button)
const PlayerHealth := preload("res://scripts/world/player_health.gd")
var health := PlayerHealth.new(self)  # survival: the player's hit points (made here: loading the player sets them)
const Carrying := preload("res://scripts/world/carrying.gd")
var carrying: Carrying  # survival: E picks up small creatures and objects
const SurvivalHoog := preload("res://scripts/world/survival_hoog.gd")
## Survival: glow sticks thrown (they stick in the ground and glow), bricks
## a trowel lays (and their outline), the workbench's paints.
const GlowSticks := preload("res://scripts/world/glow_sticks.gd")
const WaterFloat := preload("res://scripts/objects/entities/water_float.gd")
const Critters := preload("res://scripts/world/critters.gd")
const Sounds := preload("res://scripts/world/sounds.gd")
const Bricks := preload("res://scripts/world/bricks.gd")
const Workbench := preload("res://scripts/world/workbench.gd")
var glow_sticks: GlowSticks
var critters: Critters  # birds, little worms, starfolk: about by themselves (critters.gd)
var brick_outline: MeshInstance3D
var _brick_right_was := false  # (a trowel in hand: the right button's last frame)
var _paint_debt := 0.0  # painting's part of a unit of paint not taken yet
## How much paint a brush uses: units a second for each voxel squared of its
## size.
const PAINT_RATE := 0.1
var hoog: SurvivalHoog  # survival: the queschig hoog in hand (its hook, its tether)
const DeathEffect := preload("res://scripts/objects/entities/death_effect.gd")
const Creature := preload("res://scripts/objects/entities/creature.gd")
## Crouching (Shift, walking): the eye and the capsule this much of the
## player's height (CROUCH_HEIGHT while held, eased), and slower.
const CROUCH_HEIGHT := 0.66
const CROUCH_SPEED := 0.5
var crouch := 1.0
var entity_distance := 500.0  # graphics: creatures shown this far (voxels) before they're put away (creatures.gd)
var _creative_brush_flags: Array = []  # [shape_with_material, keep_materials] creative had, while survival forces them
const SHAPE_STRENGTH := 8.0  # scraping, smoothing, flattening: the brush's strength
const DROP_COUNT := 50  # Q throws this much of the material in hand (Ctrl + Q: all of it)
const BLOCK_SPEED := 0.5  # walking while blocking
const BLOCK_PUSH := 30.0  # how hard blocking shoves creatures in front off
const SURVIVAL_BUILD_SPEED := 10.0  # how fast building goes (the brush's strength)
const SURVIVAL_DABS := 3  # most dig dabs a frame
## Survival's starting tools, handed out once per player (inventory.kit_given).
const STARTING_TOOLS := ["pickaxe"]
const SURVIVAL_REACH_HEIGHTS := 2.5  # reach, in player heights
## Keys that do nothing in survival (they're creative's: tools, objects,
## symmetry, flying...).
const SURVIVAL_BLOCKED_KEYS := [KEY_C, KEY_R, KEY_N, KEY_T, KEY_ENTER, KEY_KP_ENTER, KEY_BACKSPACE, KEY_P, KEY_B, KEY_F, KEY_G,
	KEY_U, KEY_X, KEY_BRACKETLEFT, KEY_BRACKETRIGHT, KEY_E, KEY_Z, KEY_EQUAL, KEY_KP_ADD, KEY_MINUS, KEY_KP_SUBTRACT,
	KEY_V, KEY_K, KEY_L]
var pause_menu: Control
## Multiplayer (network.gd): hosting or joining, from the command line.
const Network := preload("res://scripts/world/network.gd")
const ModelExport := preload("res://scripts/objects/model_export.gd")
const Entity := preload("res://scripts/objects/entities/entity.gd")
var network: Network
## Touch screen controls (touch_controls.gd): a phone or tablet (or --touch
## on the command line, to try them with the mouse).
const TouchControls := preload("res://scripts/ui/touch_controls.gd")
var touch: TouchControls
## The HUD (hud.gd): the bar of tool / material / brush slots, the status
## panel, the help list (H) and the tool wheel (hold Tab), all skinned from
## res://assets/ui/.
const Hud := preload("res://scripts/ui/hud.gd")
const BrushPanel := preload("res://scripts/ui/brush_panel.gd")
## Graphics settings (graphics.gd: N, the Graphics tab), this computer's.
const Graphics := preload("res://scripts/ui/graphics.gd")
var graphics := {}
var hud: Hud
## The tool wheel's ring, from the top clockwise, with each tool's key (the
## number of presses for a key with several).
const WHEEL_TOOLS := [Tool.DRAW, Tool.INFLATE, Tool.CLAY_STRIPS, Tool.CLAY, Tool.LAYER, Tool.SMOOTH, Tool.PINCH, Tool.FLATTEN, Tool.SCRAPE, Tool.FILL,
		Tool.GRAB, Tool.ROTATE,
		Tool.SCALE, Tool.SNAKE_HOOK, Tool.PAINT, Tool.CLONE, Tool.PAINT_FILL, Tool.SELECT_PAINT, Tool.SELECT_FILL, Tool.SELECT_GEOMETRY, Tool.SELECT_BOX,
		Tool.EXTRUDE, Tool.TRANSFORM, Tool.PHYSICS_GUN, Tool.WATER, Tool.GEOMETRY, Tool.SHAPE]
## The number keys: each picks its first tool, then the next on each press.
## (The wheel's key hints are worked out from these, so they can't fall out
## of step with it.)
const KEY_TOOLS := {
	KEY_1: [Tool.DRAW, Tool.INFLATE, Tool.CLAY_STRIPS, Tool.CLAY, Tool.LAYER],
	KEY_2: [Tool.SMOOTH, Tool.PINCH],
	KEY_3: [Tool.FLATTEN, Tool.SCRAPE, Tool.FILL],
	KEY_4: [Tool.GRAB, Tool.ROTATE, Tool.SCALE],
	KEY_5: [Tool.SNAKE_HOOK],
	KEY_6: [Tool.PAINT, Tool.CLONE, Tool.PAINT_FILL],
	KEY_7: [Tool.SELECT_PAINT, Tool.SELECT_FILL, Tool.SELECT_GEOMETRY, Tool.SELECT_BOX],
	KEY_8: [Tool.EXTRUDE, Tool.TRANSFORM],
	KEY_9: [Tool.PHYSICS_GUN, Tool.WATER],
	KEY_0: [Tool.GEOMETRY, Tool.SHAPE],
}


## The wheel's key hint for each of WHEEL_TOOLS ("1", "1 x2"; "" for none).
func _wheel_keys() -> Array:
	var hints: Array = []
	for t in WHEEL_TOOLS:
		var hint := ""
		for k in KEY_TOOLS:
			var at: int = KEY_TOOLS[k].find(t)
			if at >= 0:
				hint = OS.get_keycode_string(k) + ("" if at == 0 else " x%d" % (at + 1))
		hints.append(hint)
	return hints
var block_icons := {}  # material -> ImageTexture, for the HUD
## Sun shadows from shadow maps (sun_shadows.gd).
const SunShadows := preload("res://scripts/world/sun_shadows.gd")
var sun_shadows: SunShadows
## Day and night (day_cycle.gd: the world's Sky tab), or null before the
## world is ready. Ask time_of_day(), day_phase(), is_night().
const DayCycle := preload("res://scripts/world/day_cycle.gd")
var day_cycle: DayCycle
## VR (vr.gd): a PC headset through OpenXR, when the game was started with
## --xr-mode on (or -- --vr-sim). Null otherwise: everything VR does is
## behind it, so flat play is as it was.
const VR := preload("res://scripts/world/vr.gd")
var vr: VR
var shadows_on := true  # J
var flashlight_on := false  # I
## The flashlight (I): its reach in player heights, its cone's half angle
## (degrees) and its light (linear, times brightness).
const FLASHLIGHT_REACH := 10.0
const FLASHLIGHT_ANGLE := 28.0
const FLASHLIGHT_COLOR := Vector3(1.6, 1.45, 1.2)
## Star light's reach (SculptTerrain.glow_scale), per voxel of the player's
## height: at 42, a fist of star (4^3 voxels) lights about three player
## heights round it.
const GLOW_SCALE_PER_HEIGHT := 1.0 / 12.0
## F1: everything on screen but the world hidden (the HUD layer: crosshair,
## bar, panels; and the brush sphere), for screenshots.
var gui_hidden := false
## F2 cycles the render distance: the terrain's (the most) and halves of it.
const VIEW_DISTANCE_STEPS := [1.0, 0.5, 0.25, 0.125]
var view_step := 0
var max_view_distance := 0.0
## The ball or frog the brush is on this frame (null: the terrain).
var target_body: DensityBody3D = null
## A body being sculpted is held still for the stroke (it would roll away
## from the brush as its shape changed): the body and whether it was frozen.
var held_body: DensityBody3D = null
var held_was_frozen := false
## Grab / snake hook on a body rather than the terrain.
var drag_body: DensityBody3D = null
## Physics gun: the body held (null: none), how far in front of the camera,
## and the point of it that was grabbed (in its own space).
var gun_body: DensityBody3D = null
var gun_distance := 0.0
var gun_point := Vector3.ZERO
## Holding Tab while the physics gun holds a body turns it with the mouse
## (about the view's up and right axes); from then on it's held at that
## turn (gun_basis, world space) rather than left to spin.
var gun_turned := false
var gun_basis := Basis.IDENTITY

## How you get about (V cycles): walking (the player's capsule, gravity,
## collisions), a free camera flying through everything, or one orbiting a
## point (WASD / Space / Shift move the point, Alt + wheel the distance).
## Flying, the capsule rides along under the camera, not touching bodies.
enum MoveMode { WALK, FREECAM, ORBIT }
const MOVE_MODE_NAMES := ["Walking", "Freecam", "Orbit cam"]
var move_mode := MoveMode.WALK
## R: drawing mode. The camera holds still (no looking round, no moving)
## and the mouse moves the crosshair over the view instead; every tool aims
## where the crosshair is (aim_dir()).
var drawing := false
var orbit_pivot := Vector3.ZERO
var orbit_distance := 60.0

## Hoist (Shift + RMB, any tool, walking): holds on to the ground where you
## clicked. While held you're drawn to the point hoist_distance back along
## your line of sight to it, so looking down at it lifts you up, looking
## around swings you round it, and the wheel lets out or takes in the reach.
var hoisting := false
var hoist_anchor := Vector3.ZERO
var hoist_distance := 0.0
## How quickly you're drawn there (per second), and at most how fast, in
## walking speeds.
const HOIST_PULL := 8.0
const HOIST_MAX_SPEED := 6.0
## Select fill acts once per click.
var fill_clicked := false
## Physics objects picked with the selection tools (clicking one; right
## click lets it go). Never at the same time as selected ground: selecting
## either lets the other go. P turns them into ground, Ctrl+P saves one.
var selected_bodies: Array[DensityBody3D] = []
var body_clicked := false
## The file dialog open for Ctrl+P / Ctrl+O, if any.
var file_dialog: FileDialog
var held_shape_before: DensityShape  # the held body's shape before the stroke (for undo)
var held_meshes_before: Array = []  # a mesh model's meshes before the stroke (SculptMesh copies)
var held_mesh_version := 0
## How far the camera trails behind the player's height (see _process).
var camera_lag := 0.0
## Flatten: the plane the current stroke flattens to (set when it starts).
var flatten_point := Vector3.ZERO
var flatten_normal := Vector3.ZERO
var flatten_locked := false
const FLATTEN_NEW_FACE := 50.0  # degrees: a face turned this far from the one flattened is another one
## Snake hook: where the last tendril ended (Shift + click pulls a straight
## one from there to where you click), or null.
var snake_last = null

## Undo history over the terrain and the bodies, newest last: {"terrain":
## true} (SculptTerrain.undo() / redo()), a body sculpt {"body", "before",
## "after", "parts" (bodies split off), "part_shapes", "part_transform"}, a
## selection change {"selection": true}, or a gizmo move of the floating
## piece {"floating", "before", "after"} (transforms). Any of them may carry
## "sel_before" / "sel_after" (SculptTerrain.get_selection_state()) when the
## selection changed with it.
const MAX_HISTORY := 400
var history: Array[Dictionary] = []
var future: Array[Dictionary] = []
var terrain_serial := 0  # SculptTerrain.get_undo_serial() already in history
var sel_state: Array = []  # the selection as history last saw it
var sel_serial := -1  # SculptTerrain.get_selection_serial() of sel_state
var lift_sel_state: Array = []  # the selection before the floating piece was lifted

## Transform (8, twice): the selection lifted out of the terrain as a frozen
## body (`floating`), moved, turned and scaled with a gizmo (T switches),
## put back with Enter (or another tool). Ctrl+C copies the selection,
## Ctrl+V pastes the copy as a new floating one.
enum Gizmo { MOVE, ROTATE, SCALE }
const GIZMO_NAMES := ["Move", "Rotate", "Scale"]
var gizmo_mode := Gizmo.MOVE
var floating: DensityBody3D = null
## Transform on an object or creature (clicked with Transform, no selection
## needed): the gizmo moves and turns it (held still while dragged). One undo
## step per drag: {"moved": body, "before", "after"} (transforms).
var gizmo_body: DensityBody3D = null
var gizmo_body_frozen := false  # its freeze before the drag
var gizmo_handles: Array[MeshInstance3D] = []  # x, y, z
var gizmo_axis := -1  # the handle being dragged (3: free), -1 none
var gizmo_hover := -1
var gizmo_start := Transform3D()  # floating's when the drag began
var gizmo_start_hit := Vector3.ZERO
var gizmo_start_param := 0.0
var gizmo_plane_normal := Vector3.ZERO
var clipboard: DensityShape = null
var clipboard_center := Vector3.ZERO
## Objects and creatures copied (Ctrl+C with them selected): _body_copy()
## each, with its offset from their middle. Pasted ones: {"pasted": [{body,
## parent}]} in the history.
var clipboard_bodies: Array = []
var clipboard_lift := 0.0

## Extrude (8): drag on the selection; it sweeps along the surface's normal.
var extruding := false
var extrude_origin := Vector3.ZERO
var extrude_dir := Vector3.UP
var extrude_last := -1.0
var extrude_whole := false  # Shift when it began: the whole selection, not just the brush's reach

## Geometry (0) and Select geometry (7, three times): points placed with the
## left button (the wheel sets how far in front), dragged by holding on one,
## removed with the right button; the solid round them is previewed. Enter
## builds it (Geometry, of the current material) or selects the ground in it.
var geo_points: Array[Vector3] = []
var geo_markers: Array[MeshInstance3D] = []
var geo_cursor: MeshInstance3D
var geo_preview: DensityBody3D = null
var geo_distance := 40.0
var geo_drag := -1
var geo_drag_distance := 0.0

## Shape (0, twice): press on the ground where one corner goes and drag to
## the opposite one; letting go builds the shape filling that box (of the
## current material), or cuts it out with Shift held. The far corner
## follows the ground under the crosshair until the wheel moves it nearer or
## farther along it. Right click (or Backspace) while dragging gives up.
## Which shape, how it's turned (the box is too: its corners are dragged in
## the turned frame) and whether it's hollow are in N (shape_*). A box
## dragged flat on the ground (no height) is as tall as it is narrow, on
## top of the ground. (Select box drags a box the same way, unturned.)
const SHAPE_KINDS := ["Cube", "Sphere", "Cylinder", "Cone", "Pyramid"]
var shape_kind := 0
var shape_rotation := Vector3.ZERO  # degrees about x, y, z
var shape_hollow := false
var shape_thickness := 2.0  # the hollow shell, voxels
var shape_shown := ""  # what the preview was made for
var box_dragging := false
var box_a := Vector3.ZERO
var box_distance := -1.0  # the far corner's distance along the crosshair (-1: on the ground)
var box_preview: DensityBody3D = null
var box_preview_cut := false
## The shape tool's previews of its symmetry copies (box_preview is the shape itself).
var shape_copy_previews: Array[DensityBody3D] = []
var box_shown := PackedVector3Array()  # the corners the preview was made from

enum Tool { DRAW, SMOOTH, FLATTEN, GRAB, SNAKE_HOOK, PAINT, SELECT_PAINT, SELECT_FILL, PHYSICS_GUN, SELECT_GEOMETRY, EXTRUDE, TRANSFORM, GEOMETRY,
		INFLATE, PINCH, SHAPE, ROTATE, SCALE, LAYER, CLAY_STRIPS, CLONE, SELECT_BOX, PAINT_FILL, SCRAPE, FILL, CLAY, WATER }
const TOOL_NAMES := ["Draw", "Smooth", "Flatten", "Grab", "Snake hook", "Paint", "Select paint", "Select fill", "Physics gun",
		"Select geometry", "Extrude", "Transform", "Geometry", "Inflate", "Pinch", "Shape", "Rotate", "Scale", "Layer", "Clay strips",
		"Clone", "Select box", "Paint fill", "Scrape", "Fill", "Clay", "Water"]
## Tools that never sculpt with the mouse buttons.
const NON_SCULPT_TOOLS := [Tool.SELECT_PAINT, Tool.SELECT_FILL, Tool.PHYSICS_GUN, Tool.SELECT_GEOMETRY, Tool.EXTRUDE, Tool.TRANSFORM, Tool.GEOMETRY,
		Tool.SHAPE, Tool.SELECT_BOX, Tool.PAINT_FILL, Tool.WATER]
## Brushes whose right button does the opposite (deflate, spread, lower,
## scrape) rather than carve. (Alt does the opposite with any brush.)
const INVERTIBLE_TOOLS := [Tool.INFLATE, Tool.PINCH, Tool.LAYER, Tool.CLAY_STRIPS, Tool.CLAY, Tool.SCRAPE, Tool.FILL]
## The brush each tool applies while held (-1: grab and snake hook drag instead).
const TOOL_MODES := [SculptTerrain.BRUSH_ADD, SculptTerrain.BRUSH_SMOOTH, SculptTerrain.BRUSH_FLATTEN, -1, -1, SculptTerrain.BRUSH_PAINT, -1, -1, -1, -1, -1, -1, -1,
		SculptTerrain.BRUSH_INFLATE, SculptTerrain.BRUSH_PINCH, -1, -1, -1, SculptTerrain.BRUSH_LAYER, SculptTerrain.BRUSH_CLAY,
		SculptTerrain.BRUSH_CLONE, -1, -1, SculptTerrain.BRUSH_SCRAPE, SculptTerrain.BRUSH_FILL, SculptTerrain.BRUSH_CLAY_ROUND, -1]
## Flatten flattens to (brush settings, N): the face under the brush, one
## facing the view, or one square to an axis (floors, walls).
enum FlattenPlane { FACE, VIEW, AXIS_X, AXIS_Y, AXIS_Z }
var flatten_plane := FlattenPlane.FACE
## Lazy mouse (0: off .. 1): the brush trails the crosshair on a string this
## many brush radii (x 3) long, for steady strokes.
var lazy_mouse := 0.0
var lazy_point = null  # where the trailing brush is, while stroking
## The wheel eases the brush's radius and strength to where it's turned them.
var smooth_wheel := true
## Freecam bumps into the ground and bodies like walking (no gravity), to try
## out collision while flying (N menu).
var fly_collides := false
var radius_target := -1.0
var strength_target := -1.0
## Shift + click: a straight stroke from where the last one ended.
var stroke_end = null  # the last brush stroke's end (a brush tool's)
var grab_end = null  # the last grab's end
var stroke_last = null  # where the brush was last frame (Clay strips' direction)
## Clone: Ctrl + click sets where it copies from; the first stroke after
## fixes the offset (from there to where that stroke began), kept after.
var clone_source = null
var clone_offset = null
var clone_marker: MeshInstance3D
var brush_panel: Control
var blocky_size_on := 2  # the size B turns blocky mode on at
var box_select_add := true  # Select box: dragged with the left button (adds) or the right (takes away)
const SETTINGS_PATH := "user://brush_settings.cfg"
## The player's size the speeds above are for: shift + wheel scales the
## player, and its width, speed, jump and step with it.
const BASE_PLAYER_HEIGHT := 42.0
## How high a ledge the player steps up onto, at BASE_PLAYER_HEIGHT.
const STEP_HEIGHT := 3.0
## Select fill reaches this many brush radii from where you click (at most
## FILL_MAX voxels): far enough for a whole floating island.
const FILL_RADII := 16.0
const FILL_MAX := 128.0
var tool := Tool.DRAW

## The material Draw builds with and Paint paints: [ and ] cycle, middle
## click picks the one under the crosshair. Names (and textures, in
## res://assets/block/) come from SculptTerrain.get_material_names().
var material_names := PackedStringArray()
var block := 2  # stone; material_names.size() is "Color": paint_color, below

## Colors: after the blocks, [ / ] reach "Color", which Draw builds with and
## Paint paints, like a paint program's brush: paint_color laid over what was
## there with paint_opacity, solid within _paint_hardness() of the radius (the brush strength) and
## fading out beyond (one stroke doesn't build up over itself). C opens
## the picker; middle click on a colored surface picks its color.
var paint_color := Color(0.85, 0.25, 0.2)
var paint_opacity := 1.0
## Scatter (0..1): each voxel's paint varied a little at random, lighter or
## darker (a new pattern each stroke), for speckled stone, grass, skin.
var paint_scatter := 0.0
var paint_seed := 0  # the stroke's pattern
## Paint fill (6, three presses): a click paints the whole surface connected
## to it that's colored like it there, within brush_strength / 32 (an RGB
## distance, as Select fill's RMB: raise the strength to take in more).
var paint_fill_clicked := false
var color_panel: PanelContainer
var scatter_slider: HSlider
var color_picker: ColorPicker
var opacity_slider: HSlider

## Grab / snake hook drag: the brush stays this far from the camera while the
## button is held, so it follows the crosshair.
var dragging := false
var drag_distance := 0.0
var drag_start := Vector3.ZERO  # grab: where it began; snake hook: where the brush is now
var drag_copies: Array[Transform3D] = []  # symmetry copies, fixed for the whole drag
var last_grab_delta := Vector3.INF
## Rotate / scale (4, twice / three times): held on the ground, the view
## holds still and the mouse turns (Shift: rolls about the view) or scales
## (right / up: bigger) what's within the brush radius of where it began.
var twisting := false
var twist_body: DensityBody3D = null  # rotating / scaling a body (held still meanwhile), not the ground
var twist_center := Vector3.ZERO
var twist_hit := Vector3.ZERO  # where the brush is (Scale's centre is in under it)
var twist_copies: Array[Transform3D] = []
var twist_turn := Basis()
var twist_scale := 1.0
var twist_sent := Basis()  # what the terrain has
var twist_view := Basis()  # the camera's when it began (the mouse turns about its axes)
## Snake hook moves in steps of at most this fraction of the radius (and 8
## voxels), at most this many per frame; the rest carries over.
const SNAKE_STEP := 0.5
const SNAKE_STEPS_PER_FRAME := 8

## Symmetry: E places an axis through the camera along the view direction, Q
## removes it, Z switches mirror / radial, + / - change the radial count.
## Mirror reflects across the plane holding the axis and the camera's up
## direction (left <-> right as seen when it was placed).
## E on an object instead fixes the axis to it (symmetry_body), through its
## centre of mass, and it moves and turns with it: along the way a frog or
## chiggin faces (creature.gd, _forward(); its left and right mirrored),
## or for anything else as the view was when E was pressed.
enum Symmetry { MIRROR, RADIAL }
var symmetry_on := false
var symmetry := Symmetry.MIRROR
var radial_count := 4
var axis_origin := Vector3.ZERO
var axis_dir := Vector3.FORWARD
var mirror_normal := Vector3.RIGHT
var symmetry_body: DensityBody3D = null
var symmetry_attached := false  # (a freed symmetry_body reads as null)
var symmetry_local := Transform3D()  # (on symmetry_body) origin: the axis's point; x: axis_dir; y: mirror_normal
var axis_line: MeshInstance3D
var plane_line: MeshInstance3D  # mirror only: shows which way the mirror plane runs
var ghost_previews: Array[MeshInstance3D] = []

## True while a mouse button is sculpting: everything from press to release
## is one undo step. Ctrl+Z undoes, Ctrl+Shift+Z or Ctrl+Y redoes.
var stroking := false

var yaw := 0.0    # radians, 0 = facing -Z, positive turns left
var pitch := 0.0  # radians, positive looks up; kept just short of straight up/down
## True from the click that captured the mouse until that button is released,
## so the capturing click doesn't also sculpt.
var capture_click := false

## Seconds between saves of the camera position (the terrain saves itself).
@export var player_save_interval := 30.0
var player_save_timer := 0.0

func respawn(spawn) -> void:
	camera.position = _find_open_air(spawn)
	if player != null:
		player.global_position = camera.global_position - Vector3.UP * player_height
		player.velocity = Vector3.ZERO
	if vr != null:
		vr.place_head_at(camera.global_position)

func _ready() -> void:
	var start := Time.get_ticks_msec()
	var layer := info_label.get_parent()  # the HUD CanvasLayer (Hud moves the label into itself)
	hud = Hud.new(self)
	layer.add_child(hud)
	brush_panel = BrushPanel.new(self)
	hud.add_child(brush_panel)
	inventory_screen = InventoryScreen.new(self)
	hud.add_child(inventory_screen)
	load_brush_settings.call_deferred()
	var names: Array = []
	for t in WHEEL_TOOLS:
		names.append(TOOL_NAMES[t])
	hud.radial.setup(WHEEL_TOOLS, names, _wheel_keys())
	hud.color_pressed.connect(toggle_color_panel)
	hud.help_pressed.connect(hud.toggle_help)
	graphics = Graphics.load_settings()
	terrain.clip_size = int(graphics.lod_detail)  # (the clipmap's made as the world opens)
	terrain.clip_levels = int(graphics.lod_levels)
	network = Network.new()
	network.name = "Network"
	network.world = self
	add_child(network)
	network.configure_from_args()
	# Which world: the menu's, or (the game scene started on its own) the
	# one played last.
	if not network.is_joining():
		if Worlds.current.is_empty() and terrain.save_path == Worlds.LEGACY:
			Worlds.current = Worlds.last_or_new()
		if not Worlds.current.is_empty():
			terrain.save_path = Worlds.current
			Worlds.touch(Worlds.current)
			world_extras = Worlds.read_extras(Worlds.current)
	Features.register(terrain, world_extras)  # (part of the world's generation: before it opens)
	if "--water-test" in OS.get_cmdline_user_args():
		# A scripted test of the water (scripts/world/water_test.gd), in a
		# world of its own made afresh.
		var test: Node = load("res://scripts/world/water_test.gd").new()
		test.world = self
		add_child(test)
	Biomes.register(terrain, world_extras)
	apply_extras(world_extras)
	if network.is_joining() and await _join():
		pass  # the host's world is open, and we stand next to the host
	else:
		terrain.open_world()
		_place_at_start()
	yaw = camera.rotation.y
	pitch = camera.rotation.x
	terrain.gravity = gravity  # what the physics bodies fall with
	_make_player()
	add_to_group("world")  # (creatures find it: chiggin.gd)
	add_child(health)
	carrying = Carrying.new(self)
	add_child(carrying)
	hoog = SurvivalHoog.new(self)
	add_child(hoog)
	glow_sticks = GlowSticks.new(self)
	add_child(glow_sticks)
	item_models = ItemModels.new(self)
	add_child(item_models)
	drops = MaterialDrops.new(self)
	camera.get_parent().add_child(drops)
	held_view = MeshInstance3D.new()
	held_view.name = "HeldTool"
	held_view.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	held_view.visible = false
	camera.add_child(held_view)
	brick_outline = MeshInstance3D.new()
	brick_outline.name = "BrickOutline"
	brick_outline.mesh = ImmediateMesh.new()
	brick_outline.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	var outline_look := StandardMaterial3D.new()
	outline_look.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	outline_look.albedo_color = Color(1, 1, 1, 0.9)
	outline_look.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	brick_outline.material_override = outline_look
	brick_outline.visible = false
	camera.get_parent().add_child(brick_outline)
	set_survival(survival)
	objects = PhysicsObjects.new(terrain)
	camera.get_parent().add_child(objects)
	creatures = Creatures.new(self)
	add_child(creatures)
	critters = Critters.new(self)
	camera.get_parent().add_child(critters)
	spawner = Spawner.new(self, world_extras.get("entities", []))
	add_child(spawner)
	if not terrain.save_path.is_empty():
		objects.load_from(_objects_path())
		var saved := ConfigFile.new()
		if saved.load(_objects_path()) == OK:
			creatures.load_from(saved)
			creatures.restore_loaded(player.global_position)
	_finish_ready(start)

## Joining a host: waits for its world settings, opens the same world
## (unsaved: it's the host's) and waits for its edited chunks. Returns false
## if that failed (the caller opens this computer's own world instead).
func _join() -> bool:
	set_process(false)
	set_physics_process(false)
	set_process_input(false)
	network.start_client()
	if network.is_joining():
		await network.settings_received
	if network.is_joining():
		terrain.save_path = ""  # the host's world: don't write it into ours
		terrain.set_world_settings(network.host_settings)
		world_extras = network.host_settings.get("extras", {})
		Features.register(terrain, world_extras)
		Biomes.register(terrain, world_extras)
		apply_extras(world_extras)
		terrain.open_world()
		network.world_opened()
		if not network.synced and network.is_joining():
			await network.joined
	set_process(true)
	set_physics_process(true)
	set_process_input(true)
	if not terrain.is_world_open():
		return false
	respawn(network.host_spawn + Network.JOIN_OFFSET)
	return true

## Where a new session starts: the saved camera, or off the edge of the
## nearest island, looking at it.
func _place_at_start() -> void:
	if not _load_player():
		respawn(world_spawn())
		var island = terrain.find_island(Vector3.ZERO)
		if island != null and not terrain.world_type in [SculptTerrain.WORLD_CLOUDS, SculptTerrain.WORLD_CAVES]:
			camera.look_at(island)

## Where a new player starts (and survival's dead come back): off the edge
## of the island nearest the middle, looking at it; on cloud lands and in
## caves, standing on it (a cloud's top, a cavern's floor). The camera's
## place (at the head).
func world_spawn() -> Vector3:
	var island = terrain.find_island(Vector3.ZERO)
	if island == null:
		return Vector3.ZERO
	var on_top: bool = terrain.world_type in [SculptTerrain.WORLD_CLOUDS, SculptTerrain.WORLD_CAVES]
	return island + (Vector3.UP * (player_height + 2.0) if on_top else Vector3(0, 25, 90))

func _finish_ready(p_start: int) -> void:
	var material: ShaderMaterial = terrain.material
	material_names = SculptTerrain.get_material_names()
	_make_color_panel()
	material.set_shader_parameter("block_textures", _load_block_textures())
	material.set_shader_parameter("block_looks", _block_looks())
	material.set_shader_parameter("water_texture", _load_water_texture())
	material.set_shader_parameter("prepass_texture", prepass_viewport.get_texture())
	prepass_viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	_make_body_pass()
	RenderingServer.frame_pre_draw.connect(_sync_prepass_camera)
	terrain.update_view(camera.global_position)  # builds and uploads the clipmap
	sun_shadows = SunShadows.new(terrain)
	add_child(sun_shadows)
	day_cycle = DayCycle.new(self)
	add_child(day_cycle)
	day_cycle.setup(world_extras, _saved_sky())
	_sync_prepass_camera()
	print("World opened in %d ms" % (Time.get_ticks_msec() - p_start))

	get_viewport().size_changed.connect(_fit_screen)
	_fit_screen()
	apply_graphics()
	_make_symmetry_visuals()
	if VR.requested():
		vr = VR.new(self)
		add_child(vr)
		if not vr.start():
			vr.queue_free()
			vr = null
	if TouchControls.wanted() and vr == null:
		assume_captured = true  # no mouse to capture: the on-screen buttons sculpt
		touch = TouchControls.new(self)
		hud.add_child(touch)
		hud.set_touch_mode(true)
		_fit_screen()
	if network.mode == Network.Mode.HOST:
		network.start_host()
	network.world_ready()

## The block textures as one texture array (a layer per material, in
## material_names order), with mipmaps for distant ground. A missing
## texture becomes magenta.
func _load_block_textures() -> Texture2DArray:
	var images: Array[Image] = []
	var averages := PackedColorArray()
	for name in material_names:
		var path := "res://assets/block/%s.png" % name
		var image: Image = null
		if ResourceLoader.exists(path):
			var texture: Texture2D = load(path)
			image = texture.get_image()
		elif FileAccess.file_exists(path):
			# Not imported yet (the editor hasn't seen it): read the PNG itself.
			image = Image.load_from_file(path)
		if image == null or image.is_empty():
			push_warning("Missing block texture " + path)
			image = Image.create_empty(16, 16, false, Image.FORMAT_RGBA8)
			image.fill(Color.MAGENTA)
		if image.is_compressed():
			image.decompress()
		image.convert(Image.FORMAT_RGBA8)
		if image.get_size() != Vector2i(16, 16):
			image.resize(16, 16, Image.INTERPOLATE_NEAREST)
		averages.append(_average_color(image))
		image.generate_mipmaps()
		images.append(image)
	# Color painting over a block starts from its average color.
	terrain.set_material_colors(averages)
	var array := Texture2DArray.new()
	array.create_from_images(images)
	return array

func _average_color(p_image: Image) -> Color:
	var sum := Color(0, 0, 0, 0)
	for y in p_image.get_height():
		for x in p_image.get_width():
			var c := p_image.get_pixel(x, y)
			sum += Color(c.r * c.a, c.g * c.a, c.b * c.a, c.a)
	return Color(sum.r / sum.a, sum.g / sum.a, sum.b / sum.a) if sum.a > 0.0 else Color.GRAY

## How blocks look beyond their textures (terrain.gdshader's block_looks),
## by name: shine (0..1), how tight its highlight, facets (0: smooth; > 0:
## gem-cut, about this many voxels across; < 0: square, on a grid this
## big), and how bright it glows by itself. Others: plain.
const BLOCK_LOOKS := {
	"stone": [0.0, 1.0, 9.0, 0.0],
	"cobblestone": [0.0, 1.0, 5.0, 0.0],
	"flesh": [0.35, 28.0, 0.0, 0.0],
	"crystal": [0.8, 80.0, 20.0, 0.0],
	"heated_crystal": [0.6, 40.0, 36.0, 0.3],
	"superheated_crystal": [0.5, 20.0, 0.0, 0.85],
	"raw_iron": [0.25, 24.0, 7.0, 0.0],
	"raw_gold": [0.55, 40.0, 7.0, 0.0],
	"coal": [0.05, 6.0, 7.0, 0.0],
	"slime": [0.85, 60.0, 0.0, 0.05],
}

func _block_looks() -> PackedVector4Array:
	var looks := PackedVector4Array()
	looks.resize(24)  # (as many as the shaders tell apart: terrain_common.gdshaderinc's material_at())
	for i in mini(material_names.size(), 24):
		var l: Array = BLOCK_LOOKS.get(material_names[i], [0.0, 1.0, 0.0, 0.0])
		looks[i] = Vector4(l[0], l[1], l[2], l[3])
	return looks

## The sea's ripple texture (grey; the shader tints it), with mipmaps.
func _load_water_texture() -> Texture2D:
	var image := _load_image("res://assets/block/water.png")
	image.generate_mipmaps()
	return ImageTexture.create_from_image(image)

## A material's block texture for the HUD.
func block_icon(p_material: int) -> Texture2D:
	if not block_icons.has(p_material):
		block_icons[p_material] = ImageTexture.create_from_image(_load_image("res://assets/block/%s.png" % material_names[p_material]))
	return block_icons[p_material]

## A 16x16 RGBA image from a texture file (imported or not); magenta if missing.
func _load_image(path: String) -> Image:
	var image: Image = null
	if ResourceLoader.exists(path):
		var texture: Texture2D = load(path)
		image = texture.get_image()
	elif FileAccess.file_exists(path):
		image = Image.load_from_file(path)
	if image == null or image.is_empty():
		push_warning("Missing texture " + path)
		image = Image.create_empty(16, 16, false, Image.FORMAT_RGBA8)
		image.fill(Color.MAGENTA)
	if image.is_compressed():
		image.decompress()
	image.convert(Image.FORMAT_RGBA8)
	return image

## Somewhere near p_near that isn't inside an island: steps upward until well clear.
func _find_open_air(p_near: Vector3) -> Vector3:
	var p := p_near
	for i in 1000:
		if terrain.get_density(p) < -6.0:
			return p
		p.y += 4.0
	return p

func _objects_path() -> String:
	return terrain.save_path.path_join("objects.cfg")

func _player_path() -> String:
	return terrain.save_path.path_join("player.cfg")

## Restores the camera from the last session. Returns false if there is none.
func _load_player() -> bool:
	if terrain.save_path.is_empty():
		return false
	var config := ConfigFile.new()
	if config.load(_player_path()) != OK:
		return false
	camera.position = config.get_value("camera", "position", camera.position)
	camera.rotation = config.get_value("camera", "rotation", camera.rotation)
	var saved_inventory = config.get_value("player", "inventory", {})
	if saved_inventory is Dictionary:
		inventory.from_dict(saved_inventory)
	var saved_health = config.get_value("player", "health", {})
	if saved_health is Dictionary:
		health.from_dict(saved_health)
	return true

## Where in its day and night the world was left (DayCycle.save_state();
## the host's when joining), or {}: a new world's morning.
func _saved_sky() -> Dictionary:
	if network.is_joining() or terrain.save_path.is_empty():
		var sent = network.host_settings.get("sky", {})
		return sent if sent is Dictionary else {"day_time": float(network.host_settings.get("day_time", -1.0))}
	var config := ConfigFile.new()
	if config.load(_player_path()) != OK:
		return {}
	var saved = config.get_value("world", "sky", {})
	if saved is Dictionary and not saved.is_empty():
		return saved
	return {"day_time": float(config.get_value("world", "day_time", -1.0))}

## How far through its day and night the world is (0 .. 1, from the start
## of the first phase), or -1 with no day and night.
func time_of_day() -> float:
	return day_cycle.fraction() if day_cycle != null and day_cycle.on else -1.0

## The phase of day and night now: its kind ("day", "night", "dusk",
## "dawn", "other"), or "" with no day and night.
func day_phase() -> String:
	return day_cycle.phase_name() if day_cycle != null else ""

## The sky now, for what depends on it (spawner.gd): day_cycle.gd sky_now().
func sky_now() -> Dictionary:
	return day_cycle.sky_now() if day_cycle != null else {}

## Whether it's night now (the sun or moon's light dim, or down). Never
## without day and night.
func is_night() -> bool:
	return day_cycle != null and day_cycle.is_night()

## Saves the camera, writing a temporary file first so a crash can't leave a
## half-written one.
func _save_player() -> void:
	if terrain.save_path.is_empty():
		return
	var config := ConfigFile.new()
	config.set_value("camera", "position", camera.position)
	config.set_value("camera", "rotation", camera.rotation)
	config.set_value("player", "inventory", inventory.to_dict())
	config.set_value("player", "health", health.to_dict())
	if day_cycle != null and day_cycle.on:
		config.set_value("world", "day_time", day_cycle.time)
		config.set_value("world", "sky", day_cycle.save_state())
	var path := ProjectSettings.globalize_path(_player_path())
	if config.save(path + ".tmp") == OK:
		DirAccess.rename_absolute(path + ".tmp", path)

func _notification(what: int) -> void:
	if what == NOTIFICATION_APPLICATION_FOCUS_OUT and hud != null and hud.radial.visible:
		_close_radial(false)  # (Tab's release won't come)
	# In the background, a few frames a second will do (the world still runs:
	# physics catches up several ticks a frame), to keep the fans quiet.
	if what == NOTIFICATION_APPLICATION_FOCUS_OUT and vr == null:  # (in VR the window is in the background)
		Engine.max_fps = BACKGROUND_FPS
	elif what == NOTIFICATION_APPLICATION_FOCUS_IN:
		Engine.max_fps = int(graphics.get("max_fps", 0))
	if what == NOTIFICATION_WM_CLOSE_REQUEST:
		_save_player()
		_save_objects()
	elif what == NOTIFICATION_APPLICATION_PAUSED and terrain != null and terrain.is_world_open():
		# A phone: the app may be killed in the background without a close request.
		_save_player()
		_save_objects()
		terrain.save_world()
		if touch != null:
			touch.release_all()
	elif what == NOTIFICATION_WM_GO_BACK_REQUEST:
		# Android's back: closes what's open (application/config/quit_on_go_back is off), else quits.
		if touch == null or not touch.go_back():
			_save_player()
			_save_objects()
			get_tree().quit()

func _save_objects() -> void:
	if not terrain.save_path.is_empty():
		objects.save(_objects_path(), creatures.to_save())

## The body pass: a viewport like the march pass's (Prepass in world.tscn),
## inside the view, so it renders before the view does; the march pass is
## moved inside it in turn, so it renders before the body pass, which stops
## each ray at its terrain hit (bodies behind the ground cost next to nothing).
func _make_body_pass() -> void:
	body_viewport = SubViewport.new()
	body_viewport.name = "Bodies"
	body_viewport.own_world_3d = true
	body_viewport.handle_input_locally = false
	body_viewport.use_hdr_2d = true  # (a float target)
	body_viewport.size = prepass_viewport.size
	body_viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	body_camera = Camera3D.new()
	body_camera.fov = prepass_camera.fov
	body_camera.far = prepass_camera.far
	body_viewport.add_child(body_camera)
	var quad := MeshInstance3D.new()
	var prepass_quad := prepass_viewport.get_node("TerrainView") as MeshInstance3D
	quad.mesh = prepass_quad.mesh  # (the screen-filling quad)
	quad.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	quad.extra_cull_margin = prepass_quad.extra_cull_margin
	var body_material := ShaderMaterial.new()
	body_material.shader = load("res://shaders/terrain_bodies.gdshader")
	quad.material_override = body_material
	body_viewport.add_child(quad)
	camera.get_viewport().add_child(body_viewport)
	body_camera.current = true
	prepass_viewport.reparent(body_viewport)
	body_material.set_shader_parameter("prepass_texture", prepass_viewport.get_texture())
	terrain.body_material = body_material
	terrain.material.set_shader_parameter("body_texture", body_viewport.get_texture())

## The march and body passes' cameras are `camera`, exactly (their hits are
## used as they are): copied just before each frame is drawn. Straight to the
## RenderingServer too: a node's new transform only reaches it when the
## scene tree next flushes transform changes, which is after this frame is
## drawn, so the passes saw the camera a frame late (terrain and bodies
## shifting about while it moved).
func _sync_prepass_camera() -> void:
	if not is_instance_valid(camera) or not camera.is_inside_tree():
		return
	var view := camera.global_transform
	for pass_camera: Camera3D in [prepass_camera, body_camera]:
		if pass_camera == null:
			continue
		pass_camera.global_transform = view
		pass_camera.fov = camera.fov
		RenderingServer.camera_set_transform(pass_camera.get_camera_rid(), view)
		RenderingServer.camera_set_perspective(pass_camera.get_camera_rid(), camera.fov, camera.near, camera.far)

## Scales the low-resolution view up to fill the window, and fits the HUD
## to the window; the color panel (bottom left, above the HUD's bar) shrinks
## if it wouldn't fit. The view keeps its height in pixels (world.tscn's)
## and is as wide as the window's shape needs (a 16:10 tablet, a 20:9
## phone), so it fills the screen without bars or stretched pixels.
var _view_height := 0
func _fit_screen() -> void:
	var window := get_viewport().get_visible_rect().size
	var sub := camera.get_viewport() as SubViewport
	if _view_height == 0:
		_view_height = sub.size.y
	if vr != null:
		pass  # the headset sizes the view and its passes (vr.gd)
	elif window.y > 0.0:
		var width := maxi(roundi(_view_height * window.x / window.y), 1)
		if sub.size.x != width:
			sub.size = Vector2i(width, _view_height)
			screen.size = Vector2(sub.size)
	if prepass_viewport.size != sub.size and vr == null:
		prepass_viewport.size = sub.size  # (the march pass: pixel for pixel)
	if body_viewport != null and body_viewport.size != sub.size and vr == null:
		body_viewport.size = sub.size
	var view := Vector2(screen.size)
	var fit := minf(window.x / view.x, window.y / view.y)
	screen.scale = Vector2(fit, fit)
	screen.position = (window - view * fit) * 0.5

	hud.fit(window)
	if color_panel != null:
		var area := hud.size  # (the HUD's own units: it's scaled to the window)
		var need := color_panel.get_combined_minimum_size()
		color_panel.size = need
		var room := Vector2(area.x - 24.0, area.y - 160.0)
		var scale := minf(1.0, minf(room.x / need.x, room.y / need.y))
		color_panel.scale = Vector2(scale, scale)
		color_panel.position = Vector2(12.0, area.y - 80.0 - need.y * scale)

## Mouse look. The camera's rotation is rebuilt from these angles each time, so
## pitch always tilts around the camera's own right axis whichever way you face.
func _input(event: InputEvent) -> void:
	if touch != null and event is InputEventMouse and not touch.sending:
		return  # touch screen: fingers act through touch_controls.gd (a tap's emulated mouse is the GUI's)
	if hud.radial.visible and _radial_input(event):
		get_viewport().set_input_as_handled()
		return
	if event is InputEventMouseMotion and Input.mouse_mode == play_mouse_mode():
		look_input(event.relative, event.shift_pressed, Input.is_physical_key_pressed(KEY_TAB))
	elif event is InputEventMouseButton and event.pressed:
		if not _captured():
			if hud.has_point(event.position):
				return  # the HUD's (the picker, its clickable slots)
			if event.button_index == MOUSE_BUTTON_LEFT:
				Input.mouse_mode = play_mouse_mode()
				capture_click = true
				get_viewport().gui_release_focus()  # back to playing: keys are hotkeys again
		elif survival and _survival_button(event):
			pass  # (survival's own: the slot in hand, the dig's size)
		elif event.button_index == MOUSE_BUTTON_RIGHT and event.shift_pressed and _begin_hoist():
			pass  # (and not the tool's right button)
		elif tool == Tool.CLONE and event.button_index == MOUSE_BUTTON_LEFT and event.ctrl_pressed:
			_set_clone_source()
		elif event.button_index == MOUSE_BUTTON_LEFT and event.shift_pressed and TOOL_MODES[tool] >= 0 and stroke_end != null:
			_brush_line(stroke_end)
		elif tool == Tool.GRAB and event.button_index == MOUSE_BUTTON_LEFT and event.shift_pressed and grab_end != null:
			_grab_line()
		elif tool == Tool.PHYSICS_GUN and event.button_index in [MOUSE_BUTTON_LEFT, MOUSE_BUTTON_RIGHT]:
			var aimed := DensityBody3D.raycast_bodies(camera.global_position, aim_dir(), reach)
			if not aimed.is_empty():
				var body: DensityBody3D = aimed.body
				network.use(body)  # (multiplayer: it's simulated here while used)
				if event.button_index == MOUSE_BUTTON_RIGHT:
					# Freeze where it is, or let it go again.
					body.freeze = not body.freeze
					body.sleeping = false
				else:
					gun_body = body
					gun_turned = false
					gun_distance = aimed.distance
					gun_point = body.to_local(aimed.position)
		elif tool in [Tool.SHAPE, Tool.SELECT_BOX] and event.button_index in [MOUSE_BUTTON_LEFT, MOUSE_BUTTON_RIGHT]:
			_box_press(event.button_index == MOUSE_BUTTON_LEFT)
		elif tool in [Tool.GEOMETRY, Tool.SELECT_GEOMETRY] and event.button_index in [MOUSE_BUTTON_LEFT, MOUSE_BUTTON_RIGHT]:
			_geometry_click(event.button_index == MOUSE_BUTTON_LEFT)
		elif tool == Tool.SNAKE_HOOK and event.button_index == MOUSE_BUTTON_LEFT and event.shift_pressed and snake_last != null:
			_snake_line()
		elif tool == Tool.TRANSFORM and event.button_index == MOUSE_BUTTON_LEFT:
			_transform_press()
		elif event.button_index == MOUSE_BUTTON_MIDDLE:
			var picked := _material_under_crosshair()
			if picked != -1:
				if picked >= 32768:  # a color
					paint_color = terrain.get_material_color(picked)
					color_picker.color = paint_color
					block = material_names.size()
				elif picked >= 0:
					block = picked
		elif event.button_index == MOUSE_BUTTON_WHEEL_UP or event.button_index == MOUSE_BUTTON_WHEEL_DOWN:
			var step := 1.15 if event.button_index == MOUSE_BUTTON_WHEEL_UP else 1.0 / 1.15
			if hoisting:
				hoist_distance = clampf(hoist_distance * step, 2.0, reach)  # let out / take in
			elif move_mode == MoveMode.ORBIT and event.alt_pressed:
				orbit_distance = clampf(orbit_distance * step, 2.0, reach * 4.0)
			elif event.shift_pressed:
				_set_player_height(player_height * step)  # the player's size, and all that goes with it
			elif gun_body != null:
				gun_distance = clampf(gun_distance * step, 4.0, reach)  # pull in / push out
			elif box_dragging:
				if box_distance < 0.0:
					box_distance = camera.global_position.distance_to(_box_far_corner())
				box_distance = clampf(box_distance * step, 2.0, reach)
			elif tool in [Tool.GEOMETRY, Tool.SELECT_GEOMETRY] and not event.ctrl_pressed:
				if geo_drag >= 0:
					geo_drag_distance = clampf(geo_drag_distance * step, 2.0, reach)
				else:
					geo_distance = clampf(geo_distance * step, 2.0, reach)
			elif event.ctrl_pressed:
				strength_target = clampf((strength_target if strength_target > 0.0 else brush_strength) * step, 0.5, 64.0)
				if not smooth_wheel:
					brush_strength = strength_target
			else:
				radius_target = clampf((radius_target if radius_target > 0.0 else brush_radius) * step, 0.1, 48.0)
				if not smooth_wheel:
					brush_radius = radius_target
	elif survival and event is InputEventKey and event.pressed and event.ctrl_pressed and event.physical_keycode in [KEY_P, KEY_O, KEY_C, KEY_V, KEY_Z, KEY_Y]:
		pass  # (no copying, importing or undoing in survival)
	elif event is InputEventKey and event.pressed and not event.echo and event.ctrl_pressed and event.physical_keycode in [KEY_P, KEY_O, KEY_C, KEY_V]:
		match event.physical_keycode:
			KEY_P: _export_selection()
			KEY_O:
				if event.shift_pressed:
					_import_to_paste()
				else:
					_import_shape()
			KEY_C: _copy_selection()
			KEY_V: _paste()
	elif event is InputEventKey and event.pressed and event.ctrl_pressed and event.physical_keycode in [KEY_Z, KEY_Y]:
		# Echo too, so holding the keys keeps stepping back.
		if not stroking and gizmo_axis < 0:
			if event.physical_keycode == KEY_Y or event.shift_pressed:
				_redo()
			else:
				_undo()
	elif event is InputEventKey and event.pressed and not event.echo:
		if survival and event.physical_keycode == KEY_TAB:
			get_viewport().set_input_as_handled()  # (no tool wheel: and not the GUI's focus-next)
			return
		if event.physical_keycode == KEY_TAB:
			# Held: the tool wheel (_radial_input() picks on release).
			# (Holding a body with the physics gun, Tab turns it instead.)
			if not dragging and not stroking and gizmo_axis < 0 and gun_body == null:
				hud.radial.open(tool)
			get_viewport().set_input_as_handled()  # not the GUI's focus-next
			return
		if get_viewport().gui_get_focus_owner() is LineEdit:
			return  # typing into a field (the picker's, the editor's)
		if survival and _survival_key(event):
			return
		match _key_of(event):
			KEY_C:
				toggle_color_panel()
			KEY_ESCAPE:
				open_pause_menu()
			KEY_F1:
				set_gui_hidden(not gui_hidden)
			KEY_F2:
				cycle_view_distance()
			KEY_R:
				toggle_drawing()
			KEY_H:
				hud.toggle_help()
			KEY_M:
				if day_cycle != null:
					day_cycle.toggle_map()  # (the orbits' map)
			KEY_J:
				# Shadows (and ambient occlusion) off: colours as they are, for painting.
				shadows_on = not shadows_on
				terrain.material.set_shader_parameter("shadows_on", shadows_on)
				_notify("Shadows " + ("on" if shadows_on else "off (J: on again)"))
			KEY_1, KEY_2, KEY_3, KEY_4, KEY_5, KEY_6, KEY_7, KEY_8, KEY_9, KEY_0:
				var cycle: Array = KEY_TOOLS[_key_of(event)]
				if cycle.size() == 1:
					_set_tool(cycle[0])
				else:
					_cycle_tool(cycle)
			KEY_I:
				flashlight_on = not flashlight_on
				_notify("Flashlight " + ("on" if flashlight_on else "off"))
			KEY_N:
				toggle_brush_panel()
			KEY_T:
				gizmo_mode = ((gizmo_mode + 1) % 3) as Gizmo
			KEY_ENTER, KEY_KP_ENTER:
				_confirm(event.shift_pressed)  # Shift: cut the shape out instead
			KEY_BACKSPACE:
				if box_dragging:
					box_dragging = false
				elif tool in [Tool.GEOMETRY, Tool.SELECT_GEOMETRY] and not geo_points.is_empty():
					geo_points.clear()
					_rebuild_geometry()
				else:
					_apply_floating()
					terrain.clear_selection()
					_clear_body_selection()
			KEY_P:
				_selection_to_body()
			KEY_B:
				# Blocky mode: every tool's result snaps to blocks (2 voxels, or
				# the size the brush settings, N, last had).
				terrain.blocky_size = 0 if terrain.blocky_size >= 2 else maxi(blocky_size_on, 2)
				save_brush_settings()
			KEY_F:
				# Made of the selected block, or a random colour when "Color" is.
				var ball_material := block if block < material_names.size() else -1
				objects.throw(camera.global_position, aim_dir(), player.velocity, ball_material)
			KEY_G:
				if event.shift_pressed:
					creature = (creature + 1) % Creatures.KINDS.size()
					_notify("G drops: %s (Shift+G switches)" % Creatures.KINDS[creature].name)
				else:
					_spawn_frog()
			KEY_U when tool == Tool.PHYSICS_GUN:
				_toggle_rest_pose()
			KEY_X:
				# Removes the ball or frog under the crosshair.
				var aimed := DensityBody3D.raycast_bodies(camera.global_position, aim_dir(), reach)
				if not aimed.is_empty():
					_delete_bodies([aimed.body])  # (Ctrl+Z brings it back)
			KEY_BRACKETLEFT: block = posmod(block - 1, material_names.size() + 1)
			KEY_BRACKETRIGHT: block = posmod(block + 1, material_names.size() + 1)
			KEY_E when event.shift_pressed:
				if not dragging:
					mirror_half_from_view()
			KEY_E:
				if not dragging:
					symmetry_on = true
					symmetry_body = null
					symmetry_attached = false
					axis_origin = camera.global_position
					axis_dir = aim_dir()
					mirror_normal = camera.global_basis.x
					_attach_symmetry()
			KEY_Q:
				if not dragging:
					symmetry_on = false
					symmetry_body = null
					symmetry_attached = false
			KEY_Z:
				if not dragging:
					symmetry = Symmetry.RADIAL if symmetry == Symmetry.MIRROR else Symmetry.MIRROR
			KEY_EQUAL, KEY_KP_ADD:
				if not dragging:
					radial_count = mini(radial_count + 1, 16)
			KEY_MINUS, KEY_KP_SUBTRACT:
				if not dragging:
					radial_count = maxi(radial_count - 1, 2)
			KEY_BACKSLASH:
				respawn(camera.position)
			KEY_V:
				_cycle_move_mode()
			KEY_K:
				_set_player_height(player_height + 1)
			KEY_L:
				_set_player_height(player_height - 1)
			KEY_ALT, KEY_CTRL, KEY_META, KEY_SHIFT:
				pass  # (modifiers: held with the mouse)
			_:
				if not _is_action(event):
					print("Unbound key: physical %s, keycode %s, label %s, unicode %d" % [
						OS.get_keycode_string(event.physical_keycode), OS.get_keycode_string(event.keycode),
						OS.get_keycode_string(event.key_label), event.unicode])

## Mouse movement (or a touch screen's drag, in mouse pixels): turns what's
## being rotated / scaled, the physics gun's body while p_turn (Tab, or the
## touch screen's Turn button), or else the view. p_roll: Shift (rotating
## rolls about the view).
func look_input(p_relative: Vector2, p_roll: bool, p_turn: bool) -> void:
	if twisting:
		_twist_input(p_relative, p_roll)
	elif gun_body != null and p_turn:
		_turn_gun_body(p_relative)
	elif survival and carrying.body != null and p_turn:
		carrying.turn(p_relative)
	elif not drawing:  # (drawing: the mouse moves the crosshair instead)
		yaw -= p_relative.x * mouse_sensitivity
		pitch = clampf(pitch - p_relative.y * mouse_sensitivity, deg_to_rad(-89.0), deg_to_rad(89.0))
		camera.rotation = Vector3(pitch, yaw, 0.0)

## Mouse buttons and modifier keys as the tools see them: the mouse and
## keyboard's, or on a touch screen the on-screen buttons' (touch_controls.gd).
func _button(p_button: MouseButton) -> bool:
	if touch != null:
		return touch.is_held(p_button)
	if vr != null and vr.is_held(p_button):
		return true  # the sculpting hand's trigger and grip
	return Input.is_mouse_button_pressed(p_button)

func _shift_held() -> bool:
	return Input.is_key_pressed(KEY_SHIFT) or (touch != null and touch.shift)

func _alt_held() -> bool:
	return Input.is_key_pressed(KEY_ALT) or (touch != null and touch.alt) or (vr != null and vr.invert)

## Whether opening a panel frees the mouse (not on a touch screen, where
## there's no captured mouse to free).
func _frees_mouse() -> bool:
	return touch == null

## The color picker (C, or the HUD's material slot): on or off, freeing
## the mouse for it on a screen.
func toggle_color_panel() -> void:
	color_panel.visible = not color_panel.visible
	_fit_screen()
	if _frees_mouse():
		Input.mouse_mode = Input.MOUSE_MODE_VISIBLE if color_panel.visible else play_mouse_mode()
	get_viewport().gui_release_focus()

## While the tool wheel is open: the mouse moves its pointer (not the
## view), letting go of Tab or a click picks the tool, Escape or the right
## button closes it as it was. True if the event was the wheel's.
func _radial_input(event: InputEvent) -> bool:
	if event is InputEventMouseMotion:
		hud.radial.move(event.relative)
		return true
	if event is InputEventKey and event.physical_keycode == KEY_TAB:
		if not event.pressed:
			_close_radial(true)
		return true  # (and its repeats while held)
	if event is InputEventKey and event.pressed and event.physical_keycode == KEY_ESCAPE:
		_close_radial(false)
		return true
	if event is InputEventMouseButton and event.pressed:
		if event.button_index == MOUSE_BUTTON_LEFT:
			_close_radial(true)
			capture_click = true  # (that click doesn't also sculpt)
			return true
		if event.button_index == MOUSE_BUTTON_RIGHT:
			_close_radial(false)
			capture_click = true
			return true
	return false

func _close_radial(p_pick: bool) -> void:
	var picked := hud.radial.close()
	if p_pick and picked >= 0 and picked != tool:
		_set_tool(picked as Tool)

## Which key an event is. Physical keys (positions on a US keyboard) first, so
## hotkeys stay put on other layouts; but some setups (input methods, some
## Wayland compositors) don't report one for every key, so fall back to the
## key code, and for the brackets to the character typed.
func _key_of(event: InputEventKey) -> Key:
	match event.unicode:
		91, 123: return KEY_BRACKETLEFT  # [ {
		93, 125: return KEY_BRACKETRIGHT  # ] }
	if event.physical_keycode != KEY_NONE:
		return event.physical_keycode
	return event.keycode

func _is_action(event: InputEvent) -> bool:
	for action in InputMap.get_actions():
		if not String(action).begins_with("ui_") and event.is_action(action):
			return true
	return false

func _set_tool(p_tool: Tool) -> void:
	_end_drag()
	if tool == Tool.TRANSFORM and p_tool != Tool.TRANSFORM:
		_apply_floating()
		_drop_gizmo_body()
	tool = p_tool
	if tool == Tool.TRANSFORM:
		_lift_selection()
		if floating == null and not selected_bodies.is_empty() and is_instance_valid(selected_bodies[0]):
			_set_gizmo_body(selected_bodies[0])  # (a selected object: that one)

## A key with several tools: the first, or the next if one of them is on.
func _cycle_tool(p_tools: Array) -> void:
	var at := p_tools.find(tool)
	_set_tool(p_tools[(at + 1) % p_tools.size()] if at >= 0 else p_tools[0])

## Middle click: the material (or color, 32768 and up) of what the crosshair
## is on, the ground or an object, whichever is nearer. -1: nothing.
func _material_under_crosshair() -> int:
	var from := camera.global_position
	var dir := aim_dir()
	var hit = terrain.raycast(from, dir, reach)
	var aimed := DensityBody3D.raycast_bodies(from, dir, reach)
	if not aimed.is_empty() and (hit == null or from.distance_to(aimed.position) < from.distance_to(hit)):
		var body: DensityBody3D = aimed.body
		if body.is_mesh_model():
			return body.get_material_at(aimed.position)  # (its face there: painted, or as its model came)
		if body.shape == null:
			return body.material
		# A little inside, so the nearest grid point is solid.
		var inside: Vector3 = aimed.position + dir * 0.6 * _voxel_scale(body)
		var m: int = body.get_material_at(inside)
		return m if m >= 0 else body.material
	if hit != null:
		return terrain.get_block_material(hit)
	return -1

## The water tool: LMB pours water within the brush radius of where you aim,
## RMB (or Alt) takes it away (a lake's water; the sea's is endless). The
## strength is how fast: a point fills in about 4 / strength seconds.
func _water_brush(p_hit, p_delta: float, p_sculpting: bool) -> void:
	if tool != Tool.WATER or p_hit == null or not p_sculpting or dragging or twisting:
		return
	var amount := clampf(brush_strength * p_delta * 0.25, 0.0, 1.0)
	var left := _button(MOUSE_BUTTON_LEFT)
	if left and not _alt_held():
		terrain.pour_water(p_hit, brush_radius, amount)
	elif left or _button(MOUSE_BUTTON_RIGHT):
		terrain.drain_water(p_hit, brush_radius, amount)

## A frame's pouring where the crosshair points (the water test): how many points
## of water it added (0: nothing aimed at within reach).
func pour_at_crosshair() -> int:
	var look := -camera.global_basis.z
	var hit = terrain.raycast(camera.global_position, look, reach)
	if hit == null:
		return 0
	return terrain.pour_water(hit - look * 3.0 + Vector3.UP * 2.0, 1.6)

## E while aiming at an object (nearer than the ground): the symmetry axis
## goes on it, see symmetry_body.
func _attach_symmetry() -> void:
	var from := camera.global_position
	var dir := aim_dir()
	var aimed := DensityBody3D.raycast_bodies(from, dir, reach)
	if aimed.is_empty():
		return
	var hit = terrain.raycast(from, dir, reach)
	if hit != null and from.distance_to(hit) < from.distance_to(aimed.position):
		return
	attach_symmetry_to(aimed.body)

## Fixes the symmetry axis to p_body (see symmetry_body): along where a
## creature faces, or the view.
func attach_symmetry_to(p_body: DensityBody3D) -> void:
	var body := p_body
	symmetry_on = true
	var forward := aim_dir()
	var up := camera.global_basis.y
	if body.has_method("_forward"):
		# A creature: along where it faces, mirrored left to right.
		up = body._up() if body.has_method("_up") else body.global_basis.y.normalized()
		forward = body._forward()
		forward = (forward - up * forward.dot(up)).normalized()
	var side := forward.cross(up).normalized()
	symmetry_body = body
	symmetry_attached = true
	var inverse := body.global_transform.affine_inverse()
	symmetry_local = Transform3D(Basis(inverse.basis * forward, inverse.basis * side, Vector3.ZERO), body.to_local(body.get_global_center_of_mass()))
	_follow_symmetry_body()
	_notify("Symmetry on the %s (E elsewhere: by the view again, Q: off)" % (body.scene_file_path.get_file().get_basename() if body.scene_file_path != "" else "object"))

## Shift+E: the half of the symmetry's object the camera is on, mirrored
## onto the other half (once; Ctrl+Z undoes it).
func mirror_half_from_view() -> void:
	if not symmetry_on or not symmetry_attached or symmetry != Symmetry.MIRROR:
		_notify("Shift+E mirrors an object: put mirror symmetry on it first (E aiming at it)")
		return
	_follow_symmetry_body()
	var right := (camera.global_position - axis_origin).dot(mirror_normal) >= 0.0
	mirror_half(symmetry_body, right)

## Mirrors p_body across its attached mirror plane, keeping the side the
## plane's normal faces (p_keep_positive; for a creature, its right) or the
## other, as one undo step. Returns whether it did.
func mirror_half(p_body: DensityBody3D, p_keep_positive: bool) -> bool:
	if not is_instance_valid(p_body) or p_body.shape == null or p_body != symmetry_body or not symmetry_attached:
		return false
	network.use(p_body)
	var normal := symmetry_local.basis.y * (1.0 if p_keep_positive else -1.0)
	var before: DensityShape = p_body.shape
	var after: DensityShape = before.mirrored(symmetry_local.origin, normal)
	p_body.shape = after
	p_body.sleeping = false
	_push_history({"body": p_body, "before": before, "after": after,
			"part_shapes": [], "part_transform": p_body.global_transform, "parts": []})
	var kept := "right" if p_keep_positive else "left"
	if p_body.has_method("_forward"):
		_notify("Mirrored: its %s side onto its %s (Ctrl+Z undoes)" % [kept, "left" if p_keep_positive else "right"])
	else:
		_notify("Mirrored: the side you're on onto the other (Ctrl+Z undoes)")
	return true

## The axis of an attached symmetry where its object is now.
func _follow_symmetry_body() -> void:
	if not symmetry_attached:
		return
	if not is_instance_valid(symmetry_body) or not symmetry_body.is_inside_tree():
		symmetry_body = null
		symmetry_attached = false
		symmetry_on = false
		return
	var t := symmetry_body.global_transform
	axis_origin = t * symmetry_local.origin
	axis_dir = (t.basis * symmetry_local.basis.x).normalized()
	mirror_normal = (t.basis * symmetry_local.basis.y).normalized()

## The symmetry copies of a brush as transforms (identity first).
func _symmetry_copies() -> Array[Transform3D]:
	var copies: Array[Transform3D] = [Transform3D.IDENTITY]
	if not symmetry_on:
		return copies
	var to_axis := Transform3D(Basis.IDENTITY, -axis_origin)
	var from_axis := Transform3D(Basis.IDENTITY, axis_origin)
	if symmetry == Symmetry.MIRROR:
		var n := mirror_normal
		var reflect := Basis(Vector3.RIGHT - 2.0 * n.x * n, Vector3.UP - 2.0 * n.y * n, Vector3.BACK - 2.0 * n.z * n)
		copies.append(from_axis * Transform3D(reflect, Vector3.ZERO) * to_axis)
	else:
		for i in range(1, radial_count):
			copies.append(from_axis * Transform3D(Basis(axis_dir, TAU * i / radial_count), Vector3.ZERO) * to_axis)
	return copies

## Positions of p_point under each copy, leaving out ones that land on an
## earlier copy (the brush right on the axis or the mirror plane) so they
## don't apply twice. Copies merely near each other are all kept: their
## brushes (and markers) overlap, as they would in Blender. (This used to
## merge copies within a quarter radius, so near the line the mirror
## brush's marker vanished and only one of them applied.)
## Returns the indices of the copies kept.
func _distinct_copies(p_copies: Array[Transform3D], p_point: Vector3) -> PackedInt32Array:
	var kept := PackedInt32Array()
	for i in p_copies.size():
		var q := p_copies[i] * p_point
		var duplicate := false
		for j in kept:
			if (p_copies[j] * p_point).distance_to(q) < 0.05:
				duplicate = true
				break
		if not duplicate:
			kept.append(i)
	return kept

## How big a voxel of p_body is in the world (1: the terrain's). Brushes on
## a body are scaled by it, so the brush covers as many of its voxels as it
## would of the terrain's: a fine-grained object gets a finer brush.
func _voxel_scale(p_body: DensityBody3D) -> float:
	if p_body == null or not is_instance_valid(p_body) or p_body.shape == null:
		return 1.0
	return p_body.shape.get_voxel_size() * absf(p_body.global_basis.get_scale().x)

## The brush's radius in the world on p_body (null: the terrain).
func _radius_on(p_body: DensityBody3D) -> float:
	return brush_radius * _voxel_scale(p_body)

## _distinct_copies() for a body: only the copies whose brush reaches it
## (the axis needn't run through it; a copy off in the air would only grow
## its grid towards nothing). The first (the brush itself) is always kept.
func _body_copies(p_body: DensityBody3D, p_copies: Array[Transform3D], p_point: Vector3) -> PackedInt32Array:
	var kept := PackedInt32Array()
	for i in _distinct_copies(p_copies, p_point):
		if i == 0 or p_body.get_density_at(p_copies[i] * p_point) > -_radius_on(p_body):
			kept.append(i)
	return kept

func _make_symmetry_visuals() -> void:
	var material := StandardMaterial3D.new()
	material.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	material.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	material.albedo_color = Color(0.4, 0.85, 1.0, 0.7)
	var make_line := func(length: float) -> MeshInstance3D:
		var mesh := CylinderMesh.new()
		mesh.top_radius = 0.15
		mesh.bottom_radius = 0.15
		mesh.height = length
		mesh.radial_segments = 6
		mesh.rings = 1
		mesh.material = material
		var line := MeshInstance3D.new()
		line.mesh = mesh
		line.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		line.visible = false
		brush_preview.get_parent().add_child(line)
		return line
	axis_line = make_line.call(2000.0)
	plane_line = make_line.call(60.0)

## Places the axis line (a cylinder's length runs along its Y) and the
## brush's ghost copies.
func _update_symmetry_visuals(p_brush: Variant) -> void:
	axis_line.visible = symmetry_on
	plane_line.visible = symmetry_on and symmetry == Symmetry.MIRROR
	if symmetry_on:
		axis_line.global_transform = Transform3D(_basis_along(axis_dir), axis_origin)
		# In the mirror plane, across the axis, centred where the axis passes
		# nearest the brush (or the camera).
		var near: Vector3 = p_brush if p_brush != null else camera.global_position
		var along := axis_origin + axis_dir * (near - axis_origin).dot(axis_dir)
		plane_line.global_transform = Transform3D(_basis_along(axis_dir.cross(mirror_normal).normalized()), along)
	var copies := _symmetry_copies() if not dragging else drag_copies
	var kept := PackedInt32Array()
	if p_brush != null and brush_preview.visible:
		kept = _distinct_copies(copies, p_brush)
	var count := maxi(kept.size() - 1, 0)
	while ghost_previews.size() < count:
		var ghost := brush_preview.duplicate() as MeshInstance3D
		brush_preview.get_parent().add_child(ghost)
		ghost_previews.append(ghost)
	for i in ghost_previews.size():
		ghost_previews[i].visible = i < count
		if i < count:
			ghost_previews[i].global_position = copies[kept[i + 1]] * p_brush
			ghost_previews[i].scale = brush_preview.scale

## A basis whose Y axis points along p_dir.
func _basis_along(p_dir: Vector3) -> Basis:
	var y := p_dir.normalized()
	var x := y.cross(Vector3.UP if absf(y.y) < 0.99 else Vector3.RIGHT).normalized()
	return Basis(x, y, x.cross(y))

## Frames a second while the window isn't focused.
const BACKGROUND_FPS := 20

## The slowest time (ms) each part of _process took since the last
## take_step_times().
var step_times := {}

## Prints, once a second, the slowest frame and what took the time in it
## (to find hitches; turn off when done).
const PRINT_FRAME_TIMES := true
var _frame_report_time := 0.0
var _frame_worst := 0.0
var _frame_worst_physics := 0.0
var _frame_worst_gpu := 0.0
var _frame_count := 0
var _measuring_gpu := false

func _report_frame_times(delta: float) -> void:
	var vp_rid := camera.get_viewport().get_viewport_rid()
	if not _measuring_gpu:
		_measuring_gpu = true
		RenderingServer.viewport_set_measure_render_time(vp_rid, true)
	_frame_count += 1
	_frame_worst = maxf(_frame_worst, delta * 1000.0)
	_frame_worst_physics = maxf(_frame_worst_physics, Performance.get_monitor(Performance.TIME_PHYSICS_PROCESS) * 1000.0)
	_frame_worst_gpu = maxf(_frame_worst_gpu, RenderingServer.viewport_get_measured_render_time_gpu(vp_rid))
	_frame_report_time += delta
	if _frame_report_time < 1.0:
		return
	var native: Dictionary = terrain.take_view_times()
	var parts: PackedStringArray = []
	for k in native:
		if k != "layers" and native[k] >= 0.5:
			parts.append("%s %.1f" % [k, native[k]])
	print("frames %d, worst %.1f ms | physics %.1f | gpu %.1f | process: %s | update_view: %s | layers %d" % [
		_frame_count, _frame_worst, _frame_worst_physics, _frame_worst_gpu,
		take_step_times(), ", ".join(parts), native["layers"]])
	_frame_report_time = 0.0
	_frame_worst = 0.0
	_frame_worst_physics = 0.0
	_frame_worst_gpu = 0.0
	_frame_count = 0

func _time_step(p_name: String, p_since: int) -> int:
	var now := Time.get_ticks_usec()
	step_times[p_name] = maxf(step_times.get(p_name, 0.0), (now - p_since) / 1000.0)
	return now

func take_step_times() -> String:
	var parts: PackedStringArray = []
	for k in step_times:
		if step_times[k] >= 1.0:
			parts.append("%s %.0f" % [k, step_times[k]])
	step_times.clear()
	return ", ".join(parts)

func _process(delta: float) -> void:
	_follow_symmetry_body()
	_update_biome_sky()
	if day_cycle != null:
		day_cycle.update(delta)
	_update_lights()
	_sync_model_material()
	if not _button(MOUSE_BUTTON_LEFT):
		capture_click = false

	# The camera rides on top of the player (moved in _physics_process).
	# Small ups and downs while walking (steps, rough ground) are eased, so
	# the view glides instead of jolting; anything bigger is followed at once.
	# In VR the headset places it, and the tools aim from the hand (vr.gd).
	if vr != null:
		vr.update(delta)
		vr.aim_camera()
	elif drawing:
		pass  # held still (the player stays put too: see _walk())
	elif move_mode == MoveMode.WALK:
		var eye := player.global_position + Vector3.UP * player_height * crouch
		var off := camera_lag
		if player.is_on_floor() and absf(off) < player.step_height * 2.0:
			off *= exp(-delta * 18.0)
		else:
			off = 0.0
		camera_lag = off
		camera.global_position = eye + Vector3.UP * camera_lag
	else:
		_fly(delta)
	var t := Time.get_ticks_usec()

	_ease_brush(delta)
	_sculpt(delta)
	_update_body_selection()
	t = _time_step("sculpt", t)
	_update_gizmo()
	_update_geometry()
	_update_box()
	t = _time_step("gizmo/geometry/box", t)
	_record_history()
	t = _time_step("history", t)
	if vr != null:
		vr.head_camera()
	terrain.update_view(camera.global_position)  # also sends the drawn bodies to the shader
	t = _time_step("terrain.update_view", t)
	if graphics.get("sun_shadows", true):
		sun_shadows.update(camera.global_position)
	t = _time_step("sun_shadows", t)

	if PRINT_FRAME_TIMES:
		_report_frame_times(delta)

	player_save_timer += delta
	if player_save_timer >= player_save_interval:
		player_save_timer = 0.0
		_save_player()
		_save_objects()

func _physics_process(delta: float) -> void:
	# Bodies (balls, frogs) are stepped by the terrain itself, after this
	# (it is a child of this node); the player moves here.
	_wrap_player()
	# Online, every object stays loaded (each is simulated by one player's
	# computer; see network.gd); only ones that fell out of the world go.
	objects.stream(player.global_position, not network.is_online())

	if vr != null:
		vr.physics_step(delta)  # the hands push the body about
	elif move_mode == MoveMode.WALK:
		_walk(delta)
	elif move_mode == MoveMode.FREECAM and fly_collides:
		_fly_colliding(delta)
	_update_physics_gun(delta)
	if carrying != null:
		carrying.physics_step(delta)
		hoog.physics_step(delta)

## The player's move this physics frame, walking (or hoisting).
func _walk(delta: float) -> void:
	var size_scale := player_height / BASE_PLAYER_HEIGHT
	if hoisting and not _button(MOUSE_BUTTON_RIGHT):
		hoisting = false  # let go: falls from there, keeping the speed it had
	if hoisting:
		# Drawn to hoist_distance back along the line of sight to the hold
		# (camera z points back), no gravity meanwhile; still colliding.
		var eye := player.global_position + Vector3.UP * player_height
		var want := hoist_anchor + camera.global_basis.z * hoist_distance
		player.velocity = ((want - eye) * HOIST_PULL).limit_length(move_speed * size_scale * HOIST_MAX_SPEED)
		player.move_and_slide()
		camera_lag = 0.0
		return
	var facing := -camera.global_basis.z
	facing = Vector3(facing.x, 0.0, facing.z).normalized()
	var side := facing.cross(Vector3.UP)
	var forward: float = Input.get_action_strength("forward") - Input.get_action_strength("back")
	var right: float = Input.get_action_strength("right") - Input.get_action_strength("left")
	if drawing:
		forward = 0.0  # (the camera's held still: the player too)
		right = 0.0
	var speed: float = move_speed * size_scale * (4.0 if Input.is_action_pressed("sprint") else 1.0)
	_update_crouch(delta)
	if crouch < 0.95:
		speed = move_speed * size_scale * CROUCH_SPEED
	if survival_blocking:
		speed *= BLOCK_SPEED
	var walk := (facing * forward + side * right).normalized() * speed + health.knockback
	player.velocity.x = walk.x
	player.velocity.z = walk.z
	if player.is_on_floor():
		player.velocity.y = jump_speed * size_scale if Input.is_action_pressed("jump") and not drawing else 0.0
	else:
		player.velocity.y -= gravity * size_scale * delta  # a big player falls as a small one would, scaled up
	_swim(delta, size_scale)
	if health.knockback.y > 0.0:
		player.velocity.y = maxf(player.velocity.y, health.knockback.y)  # (a hit lifts off the ground)
		health.knockback.y = 0.0
	var feet_before := player.global_position.y
	var falling := player.velocity.y
	player.move_and_slide()
	_footsteps(size_scale)
	if survival:
		health.step(delta, player.is_on_floor(), falling)
	# The camera keeps its height for a moment when the feet jump (see _process).
	camera_lag -= player.global_position.y - feet_before
	if not player.is_on_floor():
		camera_lag = 0.0

## In water (water_float.gd): the player floats, the head out (SWIM_FLOAT
## of them under), slowed as they move through it (SWIM_SPEED as fast).
## Jump held swims up, crouch (Shift) dives.
const SWIM_FLOAT := 0.75
const SWIM_SPEED := 0.55
const SWIM_UP := 0.9
const SWIM_DOWN := 0.8
var swim_wet := 0.0  # how much of the player's under water (0..1)

func _swim(delta: float, p_size: float) -> void:
	var feet := player.global_position
	var level := WaterFloat.level(self, feet + Vector3.UP * player_height * 0.5)
	if level == -INF:
		level = WaterFloat.level(self, feet + Vector3.UP * 0.5)
	swim_wet = 0.0 if level == -INF else clampf((level - feet.y) / (player_height * 0.95), 0.0, 1.0)
	if swim_wet <= 0.0:
		return
	var slow := lerpf(1.0, SWIM_SPEED, swim_wet)
	player.velocity.x *= slow
	player.velocity.z *= slow
	if player.is_on_floor() and swim_wet < 0.4:
		return  # (wading)
	var g := gravity * p_size
	if player.is_on_floor():
		player.velocity.y = maxf(player.velocity.y, 0.0)
		player.velocity.y -= g * delta  # (it wasn't falling there: as if it were)
	var lift := g * swim_wet / SWIM_FLOAT
	if Input.is_action_pressed("jump") and not drawing:
		lift += g * SWIM_UP
	if Input.is_physical_key_pressed(KEY_SHIFT) and not drawing:
		lift -= g * SWIM_DOWN
	player.velocity.y += lift * delta
	player.velocity.y *= exp(-WaterFloat.DRAG * swim_wet * delta)

## Footsteps: one each STEP_LENGTH player heights walked on the ground
## (sounds.gd: by what's underfoot), and one landing from a fall. Sprinting
## (4x as fast), longer strides: SPRINT_STEP_LENGTH (steps 1.5x as often).
const STEP_LENGTH := 0.45
const SPRINT_STEP_LENGTH := 1.2
var _step_walked := 0.0
var _was_on_floor := true
var _step_from := Vector3.INF  # (the feet last frame)

func _footsteps(p_size: float) -> void:
	var on_floor := player.is_on_floor()
	var feet := player.global_position
	if on_floor:
		if _step_from != Vector3.INF:
			_step_walked += Vector2(feet.x - _step_from.x, feet.z - _step_from.z).length()
		var stride := player_height * (SPRINT_STEP_LENGTH if Input.is_action_pressed("sprint") else STEP_LENGTH)
		if _step_walked >= stride or not _was_on_floor:
			_step_walked = 0.0
			Sounds.step(self, feet, p_size)
	else:
		_step_walked = player_height * STEP_LENGTH * 0.6  # (the first step after landing comes soon)
	_was_on_floor = on_floor
	_step_from = feet

## Shift held (walking, not dragging the hoist): crouching, the eye and
## capsule eased down to CROUCH_HEIGHT; let go, back up, if there's room
## over the head.
func _update_crouch(delta: float) -> void:
	var want := CROUCH_HEIGHT if Input.is_physical_key_pressed(KEY_SHIFT) and not drawing and vr == null else 1.0
	if want > crouch:
		var head := player.global_position + Vector3.UP * player_height * crouch
		var room = terrain.raycast(head, Vector3.UP, player_height * (want - crouch) + 0.5)
		if room != null:
			want = crouch  # (a ceiling: stays down)
	crouch = move_toward(crouch, want, delta * 4.0)
	var height := player_height * crouch
	if absf(player.height - height) > 0.01:
		player.height = height

## Freecam / orbit cam, each frame: moves the camera (WASD, Space / Shift
## for up / down, Ctrl 4x), and the player's capsule along under it, so
## loading, wrapping and saving go on as if it walked there.
func _fly(delta: float) -> void:
	if move_mode == MoveMode.FREECAM and fly_collides:
		# The capsule moves (_fly_colliding()); the camera rides on it.
		camera.global_position = player.global_position + Vector3.UP * player_height
		camera_lag = 0.0
		return
	var size_scale := player_height / BASE_PLAYER_HEIGHT
	var speed: float = move_speed * size_scale * 2.0 * (4.0 if Input.is_action_pressed("sprint") else 1.0)
	var forward: float = Input.get_action_strength("forward") - Input.get_action_strength("back")
	var right: float = Input.get_action_strength("right") - Input.get_action_strength("left")
	var up: float = Input.get_action_strength("jump") - Input.get_action_strength("sneak")
	var b := camera.global_basis
	if move_mode == MoveMode.FREECAM:
		# Where you look, and straight up / down.
		var move := -b.z * forward + b.x * right + Vector3.UP * up
		if move.length_squared() > 0.0:
			camera.global_position += move.normalized() * speed * delta
	else:
		# The point moves level with the view (and up / down), faster the
		# farther out it's looked at from.
		var facing := Vector3(-b.z.x, 0.0, -b.z.z).normalized()
		var move := facing * forward + b.x * right + Vector3.UP * up
		if move.length_squared() > 0.0:
			orbit_pivot += move.normalized() * speed * maxf(1.0, orbit_distance / 60.0) * delta
		camera.global_position = orbit_pivot + b.z * orbit_distance
	player.global_position = camera.global_position - Vector3.UP * player_height
	player.velocity = Vector3.ZERO
	camera_lag = 0.0

## Freecam with fly_collides, each physics frame: flies the capsule as
## _fly() would the camera, but sliding along whatever it runs into.
func _fly_colliding(delta: float) -> void:
	var size_scale := player_height / BASE_PLAYER_HEIGHT
	var speed: float = move_speed * size_scale * 2.0 * (4.0 if Input.is_action_pressed("sprint") else 1.0)
	var forward: float = Input.get_action_strength("forward") - Input.get_action_strength("back")
	var right: float = Input.get_action_strength("right") - Input.get_action_strength("left")
	var up: float = Input.get_action_strength("jump") - Input.get_action_strength("sneak")
	if drawing:
		forward = 0.0
		right = 0.0
		up = 0.0
	var b := camera.global_basis
	var move := -b.z * forward + b.x * right + Vector3.UP * up
	player.velocity = move.normalized() * speed if move.length_squared() > 0.0 else Vector3.ZERO
	player.move_and_slide()

## Flying collides (N menu): see fly_collides.
func set_fly_collides(p_on: bool) -> void:
	fly_collides = p_on
	if player != null:
		player.collide_with_bodies = _player_collides_with_bodies()
		player.velocity = Vector3.ZERO

func _player_collides_with_bodies() -> bool:
	return move_mode == MoveMode.WALK or (move_mode == MoveMode.FREECAM and fly_collides)

## V: walking -> freecam -> orbit cam -> walking.
func _cycle_move_mode() -> void:
	hoisting = false
	move_mode = ((move_mode + 1) % MOVE_MODE_NAMES.size()) as MoveMode
	player.collide_with_bodies = _player_collides_with_bodies()
	camera_lag = 0.0
	match move_mode:
		MoveMode.ORBIT:
			# Round what's under the crosshair (or a way in front).
			var look := aim_dir()
			var hit = terrain.raycast(camera.global_position, look, reach)
			orbit_distance = maxf(camera.global_position.distance_to(hit), 2.0) if hit != null else 60.0 * player_height / BASE_PLAYER_HEIGHT
			orbit_pivot = camera.global_position + look * orbit_distance
		MoveMode.WALK:
			player.velocity = Vector3.ZERO
			# Not inside the ground: up out of it if the camera was.
			if terrain.get_density(player.global_position + Vector3.UP * player_height * 0.5) > -1.0:
				respawn(camera.position)
	_notify("%s (V switches)" % MOVE_MODE_NAMES[move_mode])

## Shift + RMB: takes hold of the ground under the crosshair (walking).
## False if there's none, so the click goes to the tool.
func _begin_hoist() -> bool:
	if move_mode != MoveMode.WALK:
		return false
	var hit = terrain.raycast(camera.global_position, aim_dir(), reach)
	if hit == null:
		return false
	hoisting = true
	hoist_anchor = hit
	hoist_distance = maxf(camera.global_position.distance_to(hit), 2.0)
	return true

## Tab + mouse with the physics gun: turns the held body about the view's
## up axis (left / right) and right axis (up / down), the near side
## following the mouse.
func _turn_gun_body(p_relative: Vector2) -> void:
	if not gun_turned:
		gun_basis = gun_body.global_basis.orthonormalized()
		gun_turned = true
	var b := camera.global_basis
	gun_basis = (Basis(b.y, p_relative.x * mouse_sensitivity) * Basis(b.x, p_relative.y * mouse_sensitivity) * gun_basis).orthonormalized()

## The world wraps around in x and z every world_size voxels. Coordinates
## are kept within about half that of 0 (where float precision is best) by
## moving the player back a whole world size once they go past the half way
## line (a little past it, so walking along the line doesn't flip back and
## forth). Everything around moves with them, to the same place on the
## wrapping world, so nothing visibly changes.
func _wrap_player() -> void:
	var size := float(terrain.get_world_size())
	var limit := size * 0.5 + 64.0
	var offset := Vector3.ZERO
	var p := player.global_position
	if absf(p.x) > limit:
		offset.x = -roundf(p.x / size) * size
	if absf(p.z) > limit:
		offset.z = -roundf(p.z / size) * size
	if offset == Vector3.ZERO:
		return
	_end_drag()  # a drag in progress is in the old coordinates
	camera.global_position += offset
	if vr != null:
		vr.shift(offset)
	terrain.shift_origin(Vector3i(offset))  # moves every DensityBody3D too (the player, balls, frogs)
	if drops != null:
		drops.shift(offset)
	axis_origin += offset
	for i in geo_points.size():
		geo_points[i] += offset  # (the preview body moves itself)
	hoist_anchor += offset
	orbit_pivot += offset

## The color picker (C): an RGB picker with an opacity slider (the brush's
## strength sets how hard Paint's edge is).
func _make_color_panel() -> void:
	color_panel = PanelContainer.new()
	color_panel.visible = false
	var box := VBoxContainer.new()
	color_panel.add_child(box)
	color_picker = ColorPicker.new()
	color_picker.edit_alpha = false  # opacity is the brush's, below
	# Compact: no swatches, screen sampler or mode switcher.
	color_picker.presets_visible = false
	color_picker.sampler_visible = false
	color_picker.color_modes_visible = false
	color_picker.color = paint_color
	color_picker.color_changed.connect(func(c: Color) -> void:
		paint_color = c
		block = material_names.size())
	box.add_child(color_picker)
	opacity_slider = _add_slider(box, "Opacity", paint_opacity, func(v: float) -> void: paint_opacity = v)
	scatter_slider = _add_slider(box, "Scatter", paint_scatter, func(v: float) -> void: paint_scatter = v)
	hud.add_child(color_panel)

func _add_slider(p_box: VBoxContainer, p_name: String, p_value: float, p_changed: Callable) -> HSlider:
	var label := Label.new()
	label.text = p_name
	p_box.add_child(label)
	var slider := HSlider.new()
	slider.min_value = 0.0
	slider.max_value = 1.0
	slider.step = 0.01
	slider.value = p_value
	slider.custom_minimum_size.x = 240
	slider.value_changed.connect(p_changed)
	p_box.add_child(slider)
	return slider

func _make_player() -> void:
	player = DensityCharacter3D.new()
	player.name = "Player"
	player.radius = player_radius
	player.height = player_height
	player.floor_max_angle = deg_to_rad(50.0)
	player.floor_snap_length = player_radius
	player.step_height = STEP_HEIGHT
	camera.get_parent().add_child(player)
	_set_player_height(player_height)  # its width and step, for its size
	player.global_position = camera.global_position - Vector3.UP * player_height

## A world's extra settings (world_settings.gd: "extra"): the sky's and the
## light's colors, the sun, the water, gravity. Missing ones keep the scene's.
## Before the world is ready (the sun's shadows follow sun_direction).
func apply_extras(p_extras: Dictionary) -> void:
	var material: ShaderMaterial = terrain.material
	for pair in [["sky_color", "sky_color"], ["horizon_color", "horizon_color"], ["sun_color", "sun_color"],
			["ambient", "ambient_strength"], ["shade_light", "shade_light"], ["water_tint", "water_tint"], ["water_clarity", "water_clarity"]]:
		if p_extras.has(pair[0]):
			var value = p_extras[pair[0]]
			if value is Color:
				value = Vector3(value.r, value.g, value.b)  # (vec3 uniforms)
			material.set_shader_parameter(pair[1], value)
	if p_extras.has("sun_height") or p_extras.has("sun_turn"):
		var up := deg_to_rad(float(p_extras.get("sun_height", 52.7)))
		var turn := deg_to_rad(float(p_extras.get("sun_turn", 37.9)))
		material.set_shader_parameter("sun_direction", Vector3(cos(up) * cos(turn), sin(up), cos(up) * sin(turn)))
	if p_extras.has("gravity"):
		gravity = float(p_extras.gravity)
		if terrain.is_world_open():
			terrain.gravity = gravity
	if day_cycle != null:
		day_cycle.sky_changed(p_extras)  # (day and night set the sky's colors: a biome's tint them)
	var wants_survival := int(p_extras.get("game_mode", 0)) == 1
	if wants_survival != survival:
		if player != null:
			set_survival(wants_survival)
		else:
			survival = wants_survival  # (set_survival() once the player's made)

## The sky of the biome you're in: each biome's (Biomes.skies()) weighted
## by how much of it there is where the camera is, so it fades across
## borders as the ground does.
var _biome_skies: Array = []
var _biome_skies_of = null  # the extras they're from
var _biome_sky_weights := PackedFloat32Array()

func _update_biome_sky() -> void:
	if not terrain.is_world_open() or terrain.get_biome_count() <= 1:
		return
	if not is_same(_biome_skies_of, world_extras):
		_biome_skies_of = world_extras
		_biome_skies = Biomes.skies(world_extras)
		_biome_sky_weights = PackedFloat32Array()
	var weights := terrain.get_biome_weights(camera.global_position)
	if weights == _biome_sky_weights:
		return
	_biome_sky_weights = weights
	apply_extras(Biomes.blend_sky(_biome_skies, weights))

## The terrain's lighting (sun, sky, its sun shadow maps) copied into the
## material entities' meshes are drawn with (entity.gd, entity.gdshader),
## so they're lit as the ground is.
const MODEL_LIGHTING := ["sun_direction", "sun_color", "sky_color", "horizon_color", "ambient_strength", "shade_light", "block_looks", "shadows_on", "sun_shadows_on",
		"sun_map_on", "sun_map0", "sun_map1", "sun_map_origin0", "sun_map_origin1", "sun_map_extent0", "sun_map_extent1",
		"sun_map_depth0", "sun_map_depth1", "sun_map_right", "sun_map_up", "sun_map_size", "sun_map_dir",
		"glow_light_count", "glow_lights", "glow_light_colors", "flashlight_color", "flashlight", "flashlight_dir",
		"block_textures", "texture_size", "water_tint", "water_clarity", "water_light"]
## Star light's reach for the player's size, and the flashlight (from the
## eye, along the aim) to the terrain's and bodies' materials (the entities'
## get it in _sync_model_material()).
func _update_lights() -> void:
	if not terrain.is_world_open():
		return
	var glow := player_height * GLOW_SCALE_PER_HEIGHT
	if absf(terrain.get_glow_scale() - glow) > 0.01:
		terrain.set_glow_scale(glow)
	var materials: Array = [terrain.material]
	if terrain.get_body_material() != null:
		materials.append(terrain.get_body_material())
	var color := FLASHLIGHT_COLOR if flashlight_on else Vector3.ZERO
	var from := camera.global_position
	var reach := player_height * FLASHLIGHT_REACH
	var dir := aim_dir()
	for m in materials:
		m.set_shader_parameter("flashlight_color", color)
		if flashlight_on:
			m.set_shader_parameter("flashlight", Vector4(from.x, from.y, from.z, reach))
			m.set_shader_parameter("flashlight_dir", Vector4(dir.x, dir.y, dir.z, cos(deg_to_rad(FLASHLIGHT_ANGLE))))

func _sync_model_material() -> void:
	var from: ShaderMaterial = terrain.material
	var to: ShaderMaterial = Entity.model_material()
	for key in MODEL_LIGHTING:
		to.set_shader_parameter(key, from.get_shader_parameter(key))
	to.set_shader_parameter("haze_far", terrain.view_distance)
	# (the water the camera is in: what's seen is seen through it)
	var cam_water := -1e9
	if terrain.is_world_open() and camera != null:
		var l: float = terrain.get_water_level(camera.global_position)
		if l != -INF and l > camera.global_position.y:
			cam_water = l
	to.set_shader_parameter("camera_water", cam_water)
	var variants: Dictionary = Entity.model_material_variants()
	for kind in variants:
		var variant: ShaderMaterial = variants[kind]
		for key in MODEL_LIGHTING:
			variant.set_shader_parameter(key, from.get_shader_parameter(key))
		variant.set_shader_parameter("haze_far", terrain.view_distance if kind != "icon" else 1e9)
		variant.set_shader_parameter("camera_water", cam_water if kind != "icon" else -1e9)
		if kind == "icon":
			variant.set_shader_parameter("shadows_on", false)
			variant.set_shader_parameter("flashlight_color", Vector3.ZERO)
			variant.set_shader_parameter("glow_light_count", 0)

## The pause menu (Esc): resume, or quit to the title. Pauses the game when
## playing alone (with others the world goes on).
func open_pause_menu() -> void:
	if pause_menu == null:
		var layer := CanvasLayer.new()
		layer.layer = 10  # (over the HUD, and shown when F1 hides it)
		add_child(layer)
		pause_menu = PauseMenu.new(self)
		layer.add_child(pause_menu)
	if hud.radial.visible:
		_close_radial(false)
	pause_menu.open()

## Saves everything and goes back to the title screen.
func quit_to_title() -> void:
	get_tree().paused = false
	if terrain.is_world_open() and not terrain.save_path.is_empty():
		_save_player()
		_save_objects()
		Worlds.touch(terrain.save_path)
	if network.mode != Network.Mode.OFFLINE:
		multiplayer.multiplayer_peer = null  # (leaves the game, or ends hosting it)
	Input.mouse_mode = Input.MOUSE_MODE_VISIBLE
	get_tree().change_scene_to_file(MENU_SCENE)  # (the terrain saves its ground as it leaves)

## Hides (or shows again) the HUD layer and the brush sphere.
func set_gui_hidden(p_hidden: bool) -> void:
	gui_hidden = p_hidden
	(hud.get_parent() as CanvasLayer).visible = not p_hidden
	if p_hidden:
		brush_preview.visible = false

## The graphics settings (graphics.gd) as they are now: all but the
## clipmap's size, which _ready() set before the world opened.
func apply_graphics() -> void:
	var g := graphics
	max_view_distance = float(g.render_distance)
	# (creatures: shown this far before they're put away; posed out to there)
	entity_distance = float(g.get("entity_distance", 500.0))
	Creature.animate_limit = entity_distance
	view_step = 0
	terrain.view_distance = max_view_distance
	var material: ShaderMaterial = terrain.material
	material.set_shader_parameter("sun_shadows_on", bool(g.sun_shadows))
	material.set_shader_parameter("star_shadows_on", bool(g.star_shadows))
	material.set_shader_parameter("ao_on", bool(g.ambient_occlusion))
	material.set_shader_parameter("texture_size", float(g.texture_scale))
	_sync_model_material()
	var sub := camera.get_viewport()
	sub.screen_space_aa = Viewport.SCREEN_SPACE_AA_FXAA if g.fxaa else Viewport.SCREEN_SPACE_AA_DISABLED
	DisplayServer.window_set_vsync_mode(DisplayServer.VSYNC_ENABLED if g.vsync else DisplayServer.VSYNC_DISABLED)
	Engine.max_fps = int(g.max_fps)
	if vr == null:
		camera.fov = float(g.fov)
		if _view_height != int(g.resolution):
			_view_height = int(g.resolution)
			_fit_screen()

## The next render distance (F2): the full one, then half, a quarter, an
## eighth, then the full one again.
func cycle_view_distance() -> void:
	if max_view_distance <= 0.0:
		max_view_distance = terrain.view_distance
	view_step = (view_step + 1) % VIEW_DISTANCE_STEPS.size()
	terrain.view_distance = max_view_distance * VIEW_DISTANCE_STEPS[view_step]
	_notify("Render distance: %d voxels (%d%%)  F2: next" % [roundi(terrain.view_distance), roundi(VIEW_DISTANCE_STEPS[view_step] * 100.0)])

func _notify(p_text: String) -> void:
	notice = p_text
	notice_until = Time.get_ticks_msec() + 2500

## U with the physics gun: the frozen entity held (or else aimed at) to its
## rest pose (its skeleton's bind pose: a T-pose), or back to its pose.
func _toggle_rest_pose() -> void:
	var body: DensityBody3D = gun_body if is_instance_valid(gun_body) else null
	if body == null:
		var aimed := DensityBody3D.raycast_bodies(camera.global_position, aim_dir(), reach)
		body = aimed.body if not aimed.is_empty() else null
	if body == null or not body.has_method("set_rest_pose"):
		_notify("U: aim at a frozen creature (RMB freezes it)")
		return
	if not body.freeze:
		_notify("U: freeze it first (RMB), then U for its rest pose")
		return
	if not body.set_rest_pose(not body.rest_posed):
		_notify("U: it has no skeleton to pose")
		return
	_notify("Rest pose (U: back to its pose)" if body.rest_posed else "Back to its pose (U: rest pose)")

## The creature Shift+G last picked (creatures.gd KINDS), dropped where the
## crosshair points.
func _spawn_frog() -> void:
	var hit = terrain.raycast(camera.global_position, aim_dir(), reach)
	var spawn: Vector3 = hit + Vector3.UP * 20.0 if hit != null else camera.global_position + aim_dir() * 30.0
	var kind: String = Creatures.KINDS[creature % Creatures.KINDS.size()].scene
	if Creatures.is_critter(kind):
		# (a critter: critters.gd; a bird's a little flock)
		if hit != null:
			critters.spawn_kind(kind, hit, {"critter:bird": 3, "critter:fish": 4}.get(kind, 1), true)
		return
	var scene := load(kind) as PackedScene
	if scene != null:
		creatures.spawn(scene, spawn, randf() * TAU)

## Whether the mouse is the game's (captured), so the buttons sculpt.
## assume_captured: as if it were (a headless test run can't capture it).
var assume_captured := false
func _captured() -> bool:
	return assume_captured or Input.mouse_mode == play_mouse_mode()

## The mouse while playing: captured (it turns the view), or in drawing
## mode kept in the window and hidden (the crosshair follows it instead).
func play_mouse_mode() -> Input.MouseMode:
	return Input.MOUSE_MODE_CONFINED_HIDDEN if drawing else Input.MOUSE_MODE_CAPTURED

## Which way the tools aim from the camera: through the crosshair (the
## view's middle, or in drawing mode wherever the mouse has put it).
func aim_dir() -> Vector3:
	if drawing and touch == null:
		return camera.project_ray_normal(cursor_in_view())
	return -camera.global_basis.z

## The mouse, in the low-resolution view's pixels.
func cursor_in_view() -> Vector2:
	var at := (get_viewport().get_mouse_position() - screen.position) / screen.scale.x
	return at.clamp(Vector2.ZERO, Vector2(camera.get_viewport().size))

## R: drawing mode on / off (see drawing).
func toggle_drawing() -> void:
	var playing := _captured()
	drawing = not drawing
	camera_lag = 0.0
	if playing:
		Input.mouse_mode = play_mouse_mode()
		if drawing:
			# The crosshair starts where it was, in the middle.
			Input.warp_mouse(screen.position + screen.size * screen.scale * 0.5)
	_notify("Drawing mode: the camera holds still, the mouse moves the crosshair (R: off)" if drawing else "Drawing mode off")

func _sculpt(delta: float) -> void:
	var look := aim_dir()
	var sculpting := _captured() and not capture_click and not hud.radial.visible and not hoisting
	var held := sculpting and _button(MOUSE_BUTTON_LEFT)
	var pressing := held or (sculpting and _button(MOUSE_BUTTON_RIGHT))
	if tool in [Tool.PHYSICS_GUN, Tool.TRANSFORM, Tool.GEOMETRY, Tool.SELECT_GEOMETRY, Tool.SHAPE, Tool.WATER]:
		pressing = false  # these don't sculpt
	if pressing and not stroking:
		terrain.begin_stroke()
		paint_seed += 1
	elif stroking and not pressing:
		terrain.end_stroke()
		_release_held_body()
		terrain.clear_flatten_plane()
		flatten_locked = false
	stroking = pressing
	var hit = null
	if dragging:
		if held:
			hit = _drag(camera.global_position + look * drag_distance)
		else:
			_end_drag()
	if twisting:
		if held:
			hit = _twist()
		else:
			_end_twist()
	target_body = null
	if survival:
		hit = _survival_aim(look)
	elif not dragging and not twisting:
		hit = terrain.raycast(camera.global_position, look, reach)
		# A body (ball, frog) in front of the ground is sculpted instead.
		var nearest: float = reach if hit == null else camera.global_position.distance_to(hit)
		var aimed := DensityBody3D.raycast_bodies(camera.global_position, look, nearest)
		if not aimed.is_empty():
			target_body = aimed.body
			hit = aimed.position
		if target_body != null and pressing and held_body == null and (TOOL_MODES[tool] >= 0 or tool in [Tool.GRAB, Tool.SNAKE_HOOK, Tool.ROTATE, Tool.SCALE, Tool.PAINT_FILL]):
			_hold_body(target_body)
		if hit != null and held and (tool == Tool.GRAB or tool == Tool.SNAKE_HOOK):
			_begin_drag(hit)
		elif hit != null and held and tool in [Tool.ROTATE, Tool.SCALE]:
			_begin_twist(hit)
	if vr != null and vr.tip_mode and not dragging and not twisting and tool not in NON_SCULPT_TOOLS:
		# VR, "brush at hand": the brush is in front of the hand, touching
		# ground or not (held_body etc. above went by the pointer's hit).
		hit = vr.tip_point()
		target_body = null
	brush_preview.visible = hit != null and not gui_hidden
	if hit != null:
		brush_preview.global_position = hit
		brush_preview.scale = Vector3.ONE * (survival_dig_radius() if survival else _radius_on(target_body))
	if survival:
		_survival_sculpt(hit, sculpting, delta)
		info_label.text = _tool_hint()
		hud.refresh()
		return

	# Multiplayer: a body being sculpted or dragged stays with us meanwhile.
	if held_body != null:
		network.use(held_body)
	if drag_body != null:
		network.use(drag_body)
	_select(hit, sculpting)
	_paint_fill(hit, held)
	_extrude(hit, held)
	_water_brush(hit, delta, sculpting)
	var mode := -1
	var inverted := false
	if tool in NON_SCULPT_TOOLS:
		pass  # not a sculpting tool
	elif hit != null and sculpting and not dragging and not twisting:
		if _button(MOUSE_BUTTON_RIGHT):
			mode = TOOL_MODES[tool] if tool in INVERTIBLE_TOOLS else SculptTerrain.BRUSH_SUBTRACT
			inverted = tool in INVERTIBLE_TOOLS
		elif held and TOOL_MODES[tool] >= 0:
			mode = TOOL_MODES[tool]
		# Alt: the opposite, with any brush (Draw carves, Carve draws, Smooth
		# sharpens, Flatten pushes away from its plane, Layer lowers...).
		if mode >= 0 and _alt_held():
			if mode == SculptTerrain.BRUSH_ADD:
				mode = SculptTerrain.BRUSH_SUBTRACT
			elif mode == SculptTerrain.BRUSH_SUBTRACT:
				mode = SculptTerrain.BRUSH_ADD
			else:
				inverted = not inverted
	if mode < 0 or not stroking:
		lazy_point = null
		stroke_last = null
	elif lazy_mouse > 0.0:
		hit = _lazy(hit)
		brush_preview.global_position = hit
	if mode >= 0:
		if mode == SculptTerrain.BRUSH_CLONE and clone_source != null and clone_offset == null:
			clone_offset = clone_source - hit  # (the first stroke after Ctrl + click: kept after)
		# Clay strips lay their strips along the stroke.
		if stroke_last != null and hit.distance_to(stroke_last) > 0.05:
			terrain.brush_stroke_direction = (hit - stroke_last).normalized()
		stroke_last = hit
		_dab(hit, target_body, brush_strength * delta * (-1.0 if inverted else 1.0), mode)
		stroke_end = hit
	_update_clone_marker(hit if TOOL_MODES[tool] == SculptTerrain.BRUSH_CLONE else null)
	_update_symmetry_visuals(hit)

	info_label.text = _tool_hint()
	hud.refresh()

## One dab of the brush at p_hit, with its symmetry copies: on p_body if
## given (the copies that reach it), else the terrain. p_strength < 0: the
## brush's opposite (deflate, sharpen, lower...).
## The material slot's material id (a block, or the paint color's).
func _slot_material() -> int:
	return SculptTerrain.color_to_material(paint_color) if block == material_names.size() else block

func _dab(p_hit: Vector3, p_body: DensityBody3D, p_strength: float, p_mode: int) -> void:
	var coloring := block == material_names.size()
	var material: int = _slot_material()
	var copies := _symmetry_copies()
	if p_mode == SculptTerrain.BRUSH_FLATTEN:
		_pick_flatten_plane(p_hit, p_body)
	# Each copy copies from (and lays strips along) its own mirror of it.
	var offset: Vector3 = clone_offset if clone_offset != null else Vector3.ZERO
	var direction := terrain.brush_stroke_direction
	var indices := _body_copies(p_body, copies, p_hit) if p_body != null else _distinct_copies(copies, p_hit)
	for i in indices:
		var at: Vector3 = copies[i] * p_hit
		terrain.brush_clone_offset = copies[i].basis * offset
		terrain.brush_stroke_direction = copies[i].basis * direction
		var planed := p_mode == SculptTerrain.BRUSH_FLATTEN and flatten_locked
		if p_body != null:
			# In its voxels: the radius, and the strength (a distance for
			# some brushes, which the body turns into its voxels).
			var k := _voxel_scale(p_body)
			# (Flattening a body to its own face: its own surface's, each dab.)
			if planed and flatten_plane != FlattenPlane.FACE:
				p_body.set_flatten_plane(copies[i] * flatten_point, copies[i].basis * flatten_normal)
			if p_mode == SculptTerrain.BRUSH_PAINT and coloring:
				p_body.paint_color(at, brush_radius * k, paint_color, paint_opacity, _paint_hardness(), paint_scatter, paint_seed)
			else:
				p_body.apply_brush(at, brush_radius * k, p_strength * k, p_mode, material)
			p_body.clear_flatten_plane()
		elif p_mode == SculptTerrain.BRUSH_PAINT and coloring:
			terrain.paint_color(at, brush_radius, paint_color, paint_opacity, _paint_hardness(), paint_scatter, paint_seed)
		else:
			if planed:
				terrain.set_flatten_plane(copies[i] * flatten_point, copies[i].basis * flatten_normal)
			terrain.apply_brush(at, brush_radius, p_strength, p_mode, material)
	terrain.brush_clone_offset = offset
	terrain.brush_stroke_direction = direction

## Flatten's plane, picked where the stroke begins (flatten_plane): the face
## under the brush (moving onto another face, turned well away past a
## corner, flattens that one; Shift keeps the first), the view, or square to
## an axis (facing the side the ground there faces).
func _pick_flatten_plane(p_hit: Vector3, p_body: DensityBody3D) -> void:
	var here := _surface_normal(p_hit, p_body)
	match flatten_plane:
		FlattenPlane.FACE:
			if not flatten_locked or (not _shift_held() and here.angle_to(flatten_normal) > deg_to_rad(FLATTEN_NEW_FACE)):
				flatten_locked = true
				flatten_point = p_hit
				flatten_normal = here
		_:
			if not flatten_locked:
				flatten_locked = true
				flatten_point = p_hit
				if flatten_plane == FlattenPlane.VIEW:
					flatten_normal = camera.global_basis.z
				else:
					var axis: Vector3 = [Vector3.RIGHT, Vector3.UP, Vector3.BACK][flatten_plane - FlattenPlane.AXIS_X]
					flatten_normal = axis if axis.dot(here) >= 0.0 else -axis

## The surface's outward normal at a point (the general lie of it, over half
## the brush): the terrain's, or a body's.
func _surface_normal(p_point: Vector3, p_body: DensityBody3D) -> Vector3:
	if p_body == null:
		return terrain.area_normal(p_point, brush_radius)
	var h := maxf(_radius_on(p_body) * 0.5, 0.5 * _voxel_scale(p_body))
	var gradient := Vector3(
			p_body.get_density_at(p_point + Vector3(h, 0, 0)) - p_body.get_density_at(p_point - Vector3(h, 0, 0)),
			p_body.get_density_at(p_point + Vector3(0, h, 0)) - p_body.get_density_at(p_point - Vector3(0, h, 0)),
			p_body.get_density_at(p_point + Vector3(0, 0, h)) - p_body.get_density_at(p_point - Vector3(0, 0, h)))
	return -gradient.normalized() if gradient.length_squared() > 1e-10 else Vector3.UP

## Where a line from p_from (along p_dir, up to p_length) meets p_body, or
## the terrain if null. null if it doesn't.
func _surface_along(p_from: Vector3, p_dir: Vector3, p_length: float, p_body: DensityBody3D):
	if p_body != null:
		var aimed := DensityBody3D.raycast_bodies(p_from, p_dir, p_length)
		return aimed.position if not aimed.is_empty() and aimed.body == p_body else null
	return terrain.raycast(p_from, p_dir, p_length)

## Lazy mouse: the brush trails the crosshair's p_hit on a string (lazy_mouse
## x 3 brush radii), kept on the surface as seen from the camera.
func _lazy(p_hit: Vector3) -> Vector3:
	if lazy_point == null:
		lazy_point = p_hit
		return p_hit
	var length := lazy_mouse * _radius_on(target_body) * 3.0
	var d: Vector3 = p_hit - lazy_point
	if d.length() > length:
		lazy_point += d.normalized() * (d.length() - length)
	var from := camera.global_position
	var on = _surface_along(from, (lazy_point - from).normalized(), from.distance_to(lazy_point) + _radius_on(target_body) * 2.0, target_body)
	if on != null:
		lazy_point = on
	return lazy_point

## Shift + click with a brush: a straight stroke from p_from (where the last
## ended) to the crosshair, laid along the surface, as one undo step.
const LINE_DAB := 1.0 / 30.0  # each dab's strength, in seconds of holding the brush
func _brush_line(p_from: Vector3) -> void:
	var from := camera.global_position
	var look := aim_dir()
	var to = terrain.raycast(from, look, reach)
	var body: DensityBody3D = null
	var aimed := DensityBody3D.raycast_bodies(from, look, reach if to == null else from.distance_to(to))
	if not aimed.is_empty():
		body = aimed.body
		to = aimed.position
	if to == null:
		return
	capture_click = true  # (the click isn't a stroke of its own too)
	var mode: int = TOOL_MODES[tool]
	var inverted := _alt_held()
	if inverted and mode == SculptTerrain.BRUSH_ADD:
		mode = SculptTerrain.BRUSH_SUBTRACT
		inverted = false
	if mode == SculptTerrain.BRUSH_CLONE and clone_source != null and clone_offset == null:
		clone_offset = clone_source - p_from
	if to.distance_to(p_from) > 0.01:
		terrain.brush_stroke_direction = (to - p_from).normalized()
	terrain.begin_stroke()
	if body != null:
		_hold_body(body)
	flatten_locked = false
	var spacing := maxf(_radius_on(body) * 0.25, 0.5 * _voxel_scale(body))
	var steps := maxi(ceili(p_from.distance_to(to) / spacing), 1)
	for k in steps + 1:
		var q: Vector3 = p_from.lerp(to, float(k) / steps)
		var on = _surface_along(from, (q - from).normalized(), from.distance_to(q) + _radius_on(body) * 2.0, body)
		_dab(on if on != null else q, body, brush_strength * LINE_DAB * (-1.0 if inverted else 1.0), mode)
	_release_held_body()
	terrain.end_stroke()
	terrain.clear_flatten_plane()
	flatten_locked = false
	stroke_end = to

## Shift + click with Grab: the ground where the last grab ended pulled
## to the crosshair, in one go.
func _grab_line() -> void:
	var from := camera.global_position
	var look := aim_dir()
	var to = terrain.raycast(from, look, reach)
	if to == null:
		to = from + look * from.distance_to(grab_end)
	capture_click = true
	var copies := _symmetry_copies()
	var centers := PackedVector3Array()
	var deltas := PackedVector3Array()
	for i in _distinct_copies(copies, grab_end):
		centers.append(copies[i] * grab_end)
		deltas.append(copies[i].basis * (to - grab_end))
	terrain.begin_stroke()
	terrain.begin_grab()
	terrain.brush_material = _slot_material()
	terrain.warp(centers, deltas, brush_radius, true)
	terrain.end_grab()
	terrain.end_stroke()
	grab_end = to

## Ctrl + click with Clone: copies from here (the next stroke fixes where to).
func _set_clone_source() -> void:
	var from := camera.global_position
	var look := aim_dir()
	var hit = terrain.raycast(from, look, reach)
	var aimed := DensityBody3D.raycast_bodies(from, look, reach if hit == null else from.distance_to(hit))
	if not aimed.is_empty():
		hit = aimed.position
	capture_click = true
	if hit == null:
		return
	clone_source = hit
	clone_offset = null
	_notify("Clone: copies from here; where your next stroke begins gets what's here")

## Clone's marker: where the brush copies from (or the source, before the
## first stroke).
func _update_clone_marker(p_hit) -> void:
	if clone_marker == null:
		clone_marker = MeshInstance3D.new()
		var mesh := SphereMesh.new()
		mesh.radius = 1.0
		mesh.height = 2.0
		var look := StandardMaterial3D.new()
		look.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
		look.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
		look.albedo_color = Color(1.0, 0.55, 0.15, 0.35)
		look.no_depth_test = true
		mesh.material = look
		clone_marker.mesh = mesh
		brush_preview.get_parent().add_child(clone_marker)
	clone_marker.visible = p_hit != null and clone_source != null
	if clone_marker.visible:
		clone_marker.global_position = p_hit + clone_offset if clone_offset != null else clone_source
		clone_marker.scale = Vector3.ONE * maxf(_radius_on(target_body) * 0.3, 0.5 * _voxel_scale(target_body))

## The wheel eases the radius and strength to what it's set them to.
func _ease_brush(delta: float) -> void:
	var k := 1.0 - exp(-delta * 14.0)
	if radius_target > 0.0:
		brush_radius = lerpf(brush_radius, radius_target, k) if smooth_wheel else radius_target
		if absf(brush_radius - radius_target) < 0.01:
			brush_radius = radius_target
			radius_target = -1.0
	if strength_target > 0.0:
		brush_strength = lerpf(brush_strength, strength_target, k) if smooth_wheel else strength_target
		if absf(brush_strength - strength_target) < 0.01:
			brush_strength = strength_target
			strength_target = -1.0

## The brush settings panel (N): on or off, freeing the mouse for it.
## Removes every object in the world: balls, creatures, cut-off pieces,
## imports, near or put away far off (not the floating piece, which is still
## part of the ground). Other players see them go too (network.gd notices).
## Ctrl+Z brings them all back. Returns how many went.
func delete_all_objects() -> int:
	var count := objects.unloaded.size()
	var unloaded := objects.unloaded.duplicate()
	objects.unloaded.clear()
	var list: Array = []
	for parent in [objects, camera.get_parent()]:
		for b in parent.get_children():
			if b is DensityBody3D and not b is DensityCharacter3D and b.pickable and b != floating \
					and not b.has_meta("net_avatar") and not b.is_queued_for_deletion():
				list.append(b)
	count += list.size()
	_delete_bodies(list, unloaded)
	return count

## Takes bodies out of the world as one undo step (X, Delete all objects):
## kept out of the tree, not freed, so Ctrl+Z puts them back as they were
## (p_unloaded: put-away objects' entries that went with them). They're
## freed once the step falls out of the history.
func _delete_bodies(p_bodies: Array, p_unloaded: Array = []) -> void:
	var entry := {"deleted": [], "unloaded": p_unloaded}
	for b in p_bodies:
		if not is_instance_valid(b) or not b.is_inside_tree() or b.is_queued_for_deletion():
			continue
		_take_out(b)
		entry.deleted.append({"body": b, "parent": b.get_parent()})
	for r in entry.deleted:
		r.parent.remove_child(r.body)
	if not entry.deleted.is_empty() or not p_unloaded.is_empty():
		_push_history(entry)

## Lets go of a body about to leave the world (physics gun, brush,
## selection, transform).
func _take_out(p_body: DensityBody3D) -> void:
	if p_body == held_body:
		_release_held_body()
	if p_body == gun_body:
		gun_body = null
	if p_body == gizmo_body:
		_drop_gizmo_body()
	if p_body in selected_bodies:
		_select_body(p_body, false)
	p_body.highlighted = false
	objects.bodies.erase(p_body)

func _undelete(p_entry: Dictionary) -> void:
	for r in p_entry.deleted:
		if not is_instance_valid(r.body) or r.body.is_inside_tree():
			continue
		var b: DensityBody3D = r.body
		var parent: Node = r.parent if is_instance_valid(r.parent) else objects
		# (A new object to the other players: network.gd gives it a new id.)
		for meta in ["net_id", "net_owner", "net_sim", "net_shape"]:
			b.remove_meta(meta)
		parent.add_child(b)
		if parent == objects:
			objects.bodies.append(b)
		b.sleeping = false
	objects.unloaded.append_array(p_entry.unloaded)

## Frees what an undo step kept that nothing can bring back now (out of
## the world, and no step left in the history deleted it).
func _forget_entry(p_entry: Dictionary) -> void:
	for r in p_entry.get("deleted", []) + p_entry.get("pasted", []):
		if not is_instance_valid(r.body) or r.body.is_inside_tree():
			continue
		var held := false
		for e in history:
			for other in e.get("deleted", []) + e.get("pasted", []):
				held = held or other.body == r.body
		if not held:
			r.body.free()

func toggle_brush_panel() -> void:
	brush_panel.visible = not brush_panel.visible
	if brush_panel.visible:
		brush_panel.refresh()
	if _frees_mouse():
		Input.mouse_mode = Input.MOUSE_MODE_VISIBLE if brush_panel.visible else play_mouse_mode()
	get_viewport().gui_release_focus()

## The brush preview's shape: a ball, or a cube for the cube brush.
func update_brush_preview_shape() -> void:
	if terrain.brush_shape == 1:
		if not brush_preview.mesh is BoxMesh:
			var box := BoxMesh.new()
			box.size = Vector3.ONE * 2.0
			brush_preview.set_meta("sphere_mesh", brush_preview.mesh)
			brush_preview.mesh = box
	elif brush_preview.has_meta("sphere_mesh"):
		brush_preview.mesh = brush_preview.get_meta("sphere_mesh")
		brush_preview.remove_meta("sphere_mesh")

## The brush settings (N), kept between sessions.
func save_brush_settings() -> void:
	var config := ConfigFile.new()
	config.set_value("brush", "falloff", terrain.brush_falloff)
	config.set_value("brush", "shape", terrain.brush_shape)
	config.set_value("brush", "blocky", terrain.blocky_size)
	config.set_value("brush", "blocky_on", blocky_size_on)
	config.set_value("brush", "flatten_mode", terrain.flatten_mode)
	config.set_value("brush", "flatten_plane", flatten_plane)
	config.set_value("brush", "layer_height", terrain.brush_layer_height)
	config.set_value("brush", "lazy_mouse", lazy_mouse)
	config.set_value("brush", "smooth_wheel", smooth_wheel)
	config.set_value("brush", "fly_collides", fly_collides)
	# (survival forces both: what's saved is creative's own, kept aside meanwhile)
	var flags := _creative_brush_flags if not _creative_brush_flags.is_empty() else [terrain.brush_shape_with_material, terrain.brush_keep_materials]
	config.set_value("brush", "shape_with_material", flags[0])
	config.set_value("brush", "keep_materials", flags[1])
	config.set_value("shape", "kind", shape_kind)
	config.set_value("shape", "rotation", shape_rotation)
	config.set_value("shape", "hollow", shape_hollow)
	config.set_value("shape", "thickness", shape_thickness)
	config.save(SETTINGS_PATH)

func load_brush_settings() -> void:
	var config := ConfigFile.new()
	if config.load(SETTINGS_PATH) != OK:
		return
	terrain.brush_falloff = config.get_value("brush", "falloff", 0)
	terrain.brush_shape = config.get_value("brush", "shape", 0)
	terrain.blocky_size = config.get_value("brush", "blocky", 0)
	blocky_size_on = config.get_value("brush", "blocky_on", 2)
	terrain.flatten_mode = config.get_value("brush", "flatten_mode", 0)
	flatten_plane = config.get_value("brush", "flatten_plane", FlattenPlane.FACE)
	terrain.brush_layer_height = config.get_value("brush", "layer_height", 2.0)
	lazy_mouse = config.get_value("brush", "lazy_mouse", 0.0)
	smooth_wheel = config.get_value("brush", "smooth_wheel", true)
	set_fly_collides(config.get_value("brush", "fly_collides", false))
	terrain.brush_shape_with_material = config.get_value("brush", "shape_with_material", false)
	terrain.brush_keep_materials = config.get_value("brush", "keep_materials", false)
	if survival and terrain.is_inside_tree():
		# (creative's, kept aside: survival's own stay on: set_survival())
		_creative_brush_flags = [terrain.brush_shape_with_material, terrain.brush_keep_materials]
		terrain.brush_shape_with_material = false
		terrain.brush_keep_materials = true
	shape_kind = config.get_value("shape", "kind", 0)
	shape_rotation = config.get_value("shape", "rotation", Vector3.ZERO)
	shape_hollow = config.get_value("shape", "hollow", false)
	shape_thickness = config.get_value("shape", "thickness", 2.0)
	update_brush_preview_shape()

func _begin_drag(p_hit: Vector3) -> void:
	dragging = true
	drag_start = p_hit
	drag_distance = camera.global_position.distance_to(p_hit)
	drag_copies = _symmetry_copies()
	last_grab_delta = Vector3.INF
	drag_body = target_body
	if drag_body != null:
		# Symmetry on a body too: the copies that start on it.
		var on_body: Array[Transform3D] = []
		for i in _body_copies(drag_body, drag_copies, p_hit):
			on_body.append(drag_copies[i])
		drag_copies = on_body
		if tool == Tool.GRAB:
			drag_body.begin_grab()
	elif tool == Tool.GRAB:
		terrain.begin_grab()

func _end_drag() -> void:
	_end_twist()
	if dragging and tool == Tool.SNAKE_HOOK and drag_body == null:
		snake_last = drag_start
	if dragging and tool == Tool.GRAB:
		if drag_body == null:
			grab_end = camera.global_position + aim_dir() * drag_distance  # (Shift + click pulls on from here)
		if drag_body != null:
			if is_instance_valid(drag_body):
				drag_body.end_grab()
		else:
			terrain.end_grab()
	dragging = false
	drag_body = null
	_release_held_body()

## Moves the dragged brush towards p_target. Returns where the brush is now.
func _drag(p_target: Vector3) -> Vector3:
	var kept := _distinct_copies(drag_copies, drag_start)
	if tool == Tool.GRAB:
		# Every frame re-applies the whole move since the grab began.
		var delta := p_target - drag_start
		if delta.distance_to(last_grab_delta) > 0.05:
			last_grab_delta = delta
			var centers := PackedVector3Array()
			var deltas := PackedVector3Array()
			for i in kept:
				centers.append(drag_copies[i] * drag_start)
				deltas.append(drag_copies[i].basis * delta)
			if drag_body != null:
				if is_instance_valid(drag_body):
					drag_body.warp_copies(centers, deltas, _radius_on(drag_body), true)
				return p_target
			terrain.brush_material = _slot_material()
			terrain.warp(centers, deltas, brush_radius, true)
		return p_target
	# Snake hook: pulls material along in short steps.
	var max_step := minf(_radius_on(drag_body) * SNAKE_STEP, 8.0 * _voxel_scale(drag_body))
	for step_index in SNAKE_STEPS_PER_FRAME:
		var move := p_target - drag_start
		if move.length() < 0.05:
			break
		var step := move.limit_length(max_step)
		drag_start += step
		var centers := PackedVector3Array()
		var deltas := PackedVector3Array()
		for i in kept:
			centers.append(drag_copies[i] * drag_start)
			deltas.append(drag_copies[i].basis * step)
		if drag_body != null:
			if is_instance_valid(drag_body):
				drag_body.warp_copies(centers, deltas, _radius_on(drag_body), false)
			continue
		terrain.brush_material = _slot_material()
		terrain.warp(centers, deltas, brush_radius, false)
	return drag_start

func _begin_twist(p_hit: Vector3) -> void:
	twisting = true
	twist_center = p_hit
	twist_copies = []
	twist_body = target_body
	var copies := _symmetry_copies()
	var kept := _distinct_copies(copies, p_hit) if twist_body == null else _body_copies(twist_body, copies, p_hit)
	for i in kept:
		twist_copies.append(copies[i])
	# Scale: about the middle of what's solid under the brush, not the point
	# on its surface: about a point on a flat surface, shrinking only moved
	# it along itself, so did nothing (and growing only did something by
	# folding material over itself). A leg or a head shrinks to its own middle.
	twist_hit = p_hit
	if tool == Tool.SCALE:
		twist_center = _solid_middle(p_hit, twist_body, _radius_on(twist_body))
	twist_turn = Basis()
	twist_scale = 1.0
	twist_sent = Basis()
	twist_view = camera.global_basis.orthonormalized()
	if twist_body != null:
		twist_body.begin_grab()
	else:
		terrain.begin_grab()

## The middle of the solid within p_radius of p_point (p_body's, or the
## terrain's if null): 7 samples across. Just in under the surface if none is.
func _solid_middle(p_point: Vector3, p_body: DensityBody3D, p_radius: float) -> Vector3:
	var sum := Vector3.ZERO
	var count := 0
	for x in range(-3, 4):
		for y in range(-3, 4):
			for z in range(-3, 4):
				var d := Vector3(x, y, z) / 3.0
				if d.length_squared() > 1.0:
					continue
				var q := p_point + d * p_radius
				var density: float = p_body.get_density_at(q) if p_body != null else terrain.get_density(q)
				if density > 0.0:
					sum += q
					count += 1
	if count == 0:
		return p_point - _surface_normal(p_point, p_body) * p_radius * 0.4
	return sum / count

func _end_twist() -> void:
	if twisting:
		if twist_body != null:
			if is_instance_valid(twist_body):
				twist_body.end_grab()
			_release_held_body()  # (split off what it cut loose; undo)
		else:
			terrain.end_grab()
	twisting = false
	twist_body = null

## The mouse while rotating or scaling (the view holds still meanwhile).
func _twist_input(p_relative: Vector2, p_roll: bool) -> void:
	if tool == Tool.SCALE:
		twist_scale = clampf(twist_scale * exp((p_relative.x - p_relative.y) * 0.004), 0.1, 6.0)
		return
	var turn := 0.008
	if p_roll:
		twist_turn = Basis(-twist_view.z, -p_relative.x * turn) * twist_turn
	else:
		twist_turn = Basis(twist_view.y, p_relative.x * turn) * twist_turn
		twist_turn = Basis(twist_view.x, p_relative.y * turn) * twist_turn
	twist_turn = twist_turn.orthonormalized()

## Re-applies the whole turn / scale since the twist began (from the
## terrain as it was then). Returns where the brush is.
func _twist() -> Vector3:
	var change := twist_turn.scaled(Vector3.ONE * twist_scale)
	if not change.is_equal_approx(twist_sent):
		twist_sent = change
		var centers := PackedVector3Array()
		var bases := []
		for copy in twist_copies:
			centers.append(copy * twist_center)
			bases.append(copy.basis * change * copy.basis.inverse())
		if twist_body != null:
			if is_instance_valid(twist_body):
				twist_body.twist(centers, bases, _radius_on(twist_body))
		else:
			terrain.brush_material = _slot_material()
			terrain.twist(centers, bases, brush_radius)
	return twist_hit

## Holds a body still while it's sculpted (see held_body).
func _hold_body(p_body: DensityBody3D) -> void:
	network.use(p_body)  # (multiplayer: sculpted here, so simulated here)
	held_body = p_body
	held_was_frozen = p_body.freeze
	p_body.freeze = true
	if p_body.is_mesh_model():
		held_meshes_before = p_body.snapshot_meshes()
		held_mesh_version = p_body.get_mesh_version()
		return
	# Shared again, so the stroke edits a copy and this one stays as it was.
	held_shape_before = p_body.shape
	p_body.shape = held_shape_before

## Ends a stroke on a body: lets it go, splits off parts the stroke cut
## loose (each its own body), and records it for undo.
func _release_held_body() -> void:
	if held_body != null and is_instance_valid(held_body):
		held_body.freeze = held_was_frozen
		held_body.sleeping = false  # its new shape may not rest as it is
		if held_body.is_mesh_model():
			if held_body.get_mesh_version() != held_mesh_version:
				held_body.refresh_mesh_hull()
				_push_history({"body": held_body, "meshes_before": held_meshes_before, "meshes_after": held_body.snapshot_meshes(), "parts": []})
			held_meshes_before = []
		elif held_body.shape != held_shape_before:
			var part_shapes := held_body.split_disconnected()
			var entry := {"body": held_body, "before": held_shape_before, "after": held_body.shape,
					"part_shapes": part_shapes, "part_transform": held_body.global_transform, "parts": []}
			_spawn_parts(entry)
			_push_history(entry)
	held_body = null

## The bodies of a split entry's parts, placed as the body was.
func _spawn_parts(p_entry: Dictionary) -> void:
	var parts: Array = []
	var from: DensityBody3D = p_entry.body
	for part_shape in p_entry.part_shapes:
		var part := objects.add_shape_body(part_shape, Vector3.ZERO)
		part.global_transform = p_entry.part_transform
		if is_instance_valid(from):
			part.linear_velocity = from.linear_velocity
		parts.append(part)
	p_entry.parts = parts

func _push_history(p_entry: Dictionary) -> void:
	history.append(p_entry)
	var dropped: Array = future.duplicate()
	future.clear()
	if history.size() > MAX_HISTORY:
		dropped.append(history.pop_front())
	for e in dropped:
		_forget_entry(e)

## Terrain strokes and selection changes since last time join the history.
## A selection change that came with a terrain stroke (placing a piece,
## extruding, P) goes with it as one step; one made with the mouse waits
## until the buttons are up (a select paint stroke is one step). While a
## piece floats, the selection waits for it to be placed (or the lift undone).
func _record_history(p_force := false) -> void:
	if sel_serial < 0:
		_sync_selection()
	var before_count := history.size()
	_record_terrain_history()
	var serial: int = terrain.get_selection_serial()
	if serial == sel_serial or floating != null:
		return
	if not p_force and (_button(MOUSE_BUTTON_LEFT) or _button(MOUSE_BUTTON_RIGHT)):
		return
	var state: Array = terrain.get_selection_state()
	if history.size() > before_count:
		history.back().sel_before = sel_state
		history.back().sel_after = state
	else:
		_push_history({"selection": true, "sel_before": sel_state, "sel_after": state})
	sel_state = state
	sel_serial = serial

## History's idea of the selection is what it is now.
func _sync_selection() -> void:
	sel_state = terrain.get_selection_state()
	sel_serial = terrain.get_selection_serial()

func _set_selection(p_state: Array) -> void:
	if not p_state.is_empty():
		terrain.set_selection_state(p_state)
	_sync_selection()

## Terrain strokes that ended since last time join the history.
func _record_terrain_history() -> void:
	var serial: int = terrain.get_undo_serial()
	while terrain_serial < serial:
		terrain_serial += 1
		_push_history({"terrain": true})

## Ctrl+Z / Ctrl+Y: the newest terrain, body, selection or transform edit,
## whichever it was. While a piece floats, they step through its moves; past
## the first, Ctrl+Z puts it back where it was lifted from.
func _undo() -> void:
	if floating != null:
		if not history.is_empty() and history.back().get("floating") == floating:
			var move: Dictionary = history.pop_back()
			floating.global_transform = move.before
			future.append(move)
		else:
			_cancel_lift()
		return
	_record_history(true)
	if history.is_empty():
		return
	var entry: Dictionary = history.pop_back()
	if entry.has("terrain"):
		terrain.undo()
	elif entry.has("body") and is_instance_valid(entry.body):
		if entry.has("meshes_before"):
			entry.body.restore_meshes(entry.meshes_before)
		else:
			entry.body.shape = entry.before
		entry.body.sleeping = false
		for part in entry.parts:
			if is_instance_valid(part):
				objects.remove(part)
		entry.parts = []
	elif entry.has("deleted"):
		_undelete(entry)
	elif entry.has("moved"):
		if is_instance_valid(entry.moved):
			entry.moved.global_transform = entry.before
			entry.moved.sleeping = false
	elif entry.has("pasted"):
		for r in entry.pasted:
			if is_instance_valid(r.body) and r.body.is_inside_tree():
				_take_out(r.body)
				r.body.get_parent().remove_child(r.body)
	if entry.has("sel_before"):
		_set_selection(entry.sel_before)
	future.append(entry)

func _redo() -> void:
	if future.is_empty():
		return
	if floating != null:
		# Only the floating piece's own moves, while it floats.
		if future.back().get("floating") == floating:
			var move: Dictionary = future.pop_back()
			floating.global_transform = move.after
			history.append(move)
		return
	var entry: Dictionary = future.pop_back()
	if entry.has("terrain"):
		terrain.redo()
	elif entry.has("body") and is_instance_valid(entry.body):
		if entry.has("meshes_after"):
			entry.body.restore_meshes(entry.meshes_after)
		else:
			entry.body.shape = entry.after
			_spawn_parts(entry)
		entry.body.sleeping = false
	elif entry.has("deleted"):
		var gone: Array = []
		for r in entry.deleted:
			if is_instance_valid(r.body) and r.body.is_inside_tree():
				_take_out(r.body)
				gone.append(r.body)
		for b in gone:
			b.get_parent().remove_child(b)
		for e in entry.unloaded:
			objects.unloaded.erase(e)
	elif entry.has("moved"):
		if is_instance_valid(entry.moved):
			entry.moved.global_transform = entry.after
			entry.moved.sleeping = false
	elif entry.has("pasted"):
		_undelete({"deleted": entry.pasted, "unloaded": []})
	if entry.has("sel_after"):
		_set_selection(entry.sel_after)
	history.append(entry)

## Drops the floating piece's moves from the history (it's been placed).
func _forget_floating_moves() -> void:
	history = history.filter(func(e: Dictionary) -> bool: return not e.has("floating"))
	future = future.filter(func(e: Dictionary) -> bool: return not e.has("floating"))

## Ctrl+Z on a floating piece with no moves left: it goes back into the
## ground where it was lifted from, selected as it was (a pasted copy just
## goes away).
func _cancel_lift() -> void:
	floating.queue_free()
	floating = null
	gizmo_axis = -1
	_forget_floating_moves()
	var serial: int = terrain.get_undo_serial()
	terrain.set_stroke_held(false)
	terrain.end_stroke()
	if terrain.get_undo_serial() > serial:
		terrain.undo()  # the lift's carve
	terrain_serial = terrain.get_undo_serial()
	future.clear()  # (the terrain's redo now holds the lift, not what these were)
	_set_selection(lift_sel_state)

## The selection tools: Select paint selects ground under the brush (right
## button deselects); Select fill, once per click, the solid connected to
## where you click, or (right button) just what's coloured like it, within
## brush_strength / 32 (an RGB distance: raise the strength to take more).
func _select(p_hit, p_sculpting: bool) -> void:
	var left := p_sculpting and _button(MOUSE_BUTTON_LEFT)
	var right := p_sculpting and _button(MOUSE_BUTTON_RIGHT)
	if not (left or right):
		fill_clicked = false
	if not (left or right):
		body_clicked = false
	if target_body != null and tool in [Tool.SELECT_PAINT, Tool.SELECT_FILL]:
		if (left or right) and not body_clicked:
			body_clicked = true
			_select_body(target_body, left)
		return
	if p_hit == null or body_clicked:
		return  # (body_clicked: a click that began on a body)
	if (left or right) and not selected_bodies.is_empty():
		_clear_body_selection()  # (ground and bodies aren't selected together)
	if tool == Tool.SELECT_PAINT and (left or right):
		terrain.select_sphere(p_hit, brush_radius, left)
	elif tool == Tool.SELECT_FILL and (left or right) and not fill_clicked:
		fill_clicked = true
		var radius := minf(brush_radius * FILL_RADII, FILL_MAX)
		if left:
			terrain.select_connected(p_hit, radius, true)
		else:
			terrain.select_similar(p_hit, radius, brush_strength / 32.0, true)

## Paint fill, once per click: at p_hit and its symmetry copies, on the
## aimed object (the copies that land on it) or the ground, with the block
## or color Draw builds with (a color at paint_opacity, scattered).
func _paint_fill(p_hit, p_held: bool) -> void:
	if tool != Tool.PAINT_FILL or not p_held:
		paint_fill_clicked = false
		return
	if p_hit == null or paint_fill_clicked:
		return
	paint_fill_clicked = true
	var coloring := block == material_names.size()
	var material: int = -1 if coloring else block
	var threshold := brush_strength / 32.0
	var copies := _symmetry_copies()
	var indices := _body_copies(target_body, copies, p_hit) if target_body != null else _distinct_copies(copies, p_hit)
	for i in indices:
		var at: Vector3 = copies[i] * p_hit
		if target_body != null:
			target_body.paint_fill(at, threshold, material, paint_color, paint_opacity, paint_scatter, paint_seed)
		else:
			terrain.paint_fill(at, minf(brush_radius * FILL_RADII, FILL_MAX), threshold, material, paint_color, paint_opacity, paint_scatter, paint_seed)

func _select_body(p_body: DensityBody3D, p_on: bool) -> void:
	if p_on:
		terrain.clear_selection()
		if not p_body in selected_bodies:
			selected_bodies.append(p_body)
		p_body.highlighted = true
	else:
		selected_bodies.erase(p_body)
		p_body.highlighted = false

func _clear_body_selection() -> void:
	for b in selected_bodies:
		if is_instance_valid(b):
			b.highlighted = false
	selected_bodies.clear()

## Drops selected bodies that are gone, and all of them once ground is
## selected (by any tool).
func _update_body_selection() -> void:
	for i in range(selected_bodies.size() - 1, -1, -1):
		if not is_instance_valid(selected_bodies[i]) or not selected_bodies[i].is_inside_tree():
			selected_bodies.remove_at(i)
	if not selected_bodies.is_empty() and terrain.has_selection():
		_clear_body_selection()

## P with bodies selected: each becomes ground where it is (selected, to
## move on with), and goes. Its grid is lined up with the terrain's (and
## turned square to it when it's nearly so), so no detail is lost to
## resampling. Ctrl+Z takes the ground away again, but doesn't bring the
## body back.
func _bodies_to_terrain() -> void:
	terrain.begin_stroke()
	for body in selected_bodies:
		if not is_instance_valid(body) or body.shape == null:
			continue
		network.use(body)
		terrain.stamp_shape(body.shape, _snapped_transform(body), -1, true)
		body.highlighted = false
		objects.remove(body)
	terrain.end_stroke()
	selected_bodies.clear()

func _snapped_transform(p_body: DensityBody3D) -> Transform3D:
	var t := p_body.global_transform
	var sc := t.basis.get_scale()
	var rot := t.basis.orthonormalized()
	# Within 10 degrees of square to the world: square.
	var square := Basis()
	var ok := true
	for a in 3:
		var column := rot[a]
		var axis := Vector3.ZERO
		var biggest := column.abs().max_axis_index()
		axis[biggest] = signf(column[biggest])
		ok = ok and column.angle_to(axis) < deg_to_rad(10.0)
		square[a] = axis
	if ok and absf(square.determinant() - 1.0) < 0.01:
		rot = square
	var uniform := sc.x if is_equal_approx(sc.x, sc.y) and is_equal_approx(sc.y, sc.z) else 0.0
	if uniform > 0.0 and absf(uniform - roundf(uniform)) < 0.05:
		sc = Vector3.ONE * maxf(roundf(uniform), 1.0)  # (whole sizes: voxel for voxel)
	var b := Basis(rot[0] * sc.x, rot[1] * sc.y, rot[2] * sc.z)
	# The shape's first grid point on a whole voxel of the terrain.
	var first := b * p_body.shape.get_origin()
	return Transform3D(b, (t.origin + first).round() - first)

## P: the selection becomes a physics object (taken out of the terrain:
## Ctrl+Z puts the ground back, but not the object away); with bodies
## selected, they become ground instead.
func _selection_to_body() -> void:
	if not selected_bodies.is_empty():
		_bodies_to_terrain()
		return
	if not terrain.has_selection():
		return
	var shape: DensityShape = terrain.selection_to_shape(true)
	terrain.clear_selection()
	if shape != null:
		objects.add_shape_body(shape, terrain.get_selection_center())

## The physics gun (tool 9): the held body is pulled towards the point
## gun_distance in front of the camera (the wheel moves it), spinning down;
## letting go throws it with the speed it has. A frozen one just moves there.
func _update_physics_gun(p_delta: float) -> void:
	if gun_body == null:
		return
	if not is_instance_valid(gun_body) or tool != Tool.PHYSICS_GUN or not _button(MOUSE_BUTTON_LEFT):
		gun_body = null
		return
	network.use(gun_body)  # (multiplayer: stays with us while held)
	var target := camera.global_position + aim_dir() * gun_distance
	if gun_body.freeze:
		if gun_turned:
			gun_body.global_basis = gun_basis * Basis.from_scale(gun_body.global_basis.get_scale())
		gun_body.global_position += target - gun_body.to_global(gun_point)
	else:
		var point := gun_body.to_global(gun_point)
		gun_body.linear_velocity = (target - point) * 12.0 + Vector3.UP * gravity * gun_body.gravity_scale * p_delta
		if gun_turned:
			# Spun towards the turn it's held at (the grabbed point is pulled
			# back to the crosshair meanwhile).
			var q := (gun_basis * gun_body.global_basis.orthonormalized().inverse()).get_rotation_quaternion()
			if q.w < 0.0:
				q = -q
			var angle := q.get_angle()
			gun_body.angular_velocity = q.get_axis() * angle * 12.0 if angle > 1e-4 else Vector3.ZERO
		else:
			gun_body.angular_velocity *= 0.85

## Where Ctrl+P and Ctrl+O start: handmade features' shapes
## (handmade_feature.gd) are kept there.
const FEATURE_SHAPES_DIR := "res://assets/features/"

## Ctrl+P: saves the selected object (or the selected ground) as a file,
## asking which kind first:
##   - a density shape (.res): what a plain object, a handmade feature
##     (scripts/features/handmade/) or Ctrl+O uses;
##   - a model (.glb), for Blender: an entity's model as it is now (its
##     sculpting, skeleton and animations; its paint in a <name>_paint.res
##     beside it, model_paint.gd), or a density shape's
##     surface with its colours (its parts as bones, its animations baked
##     onto them: model_export.gd). An entity's model can only be a .glb.
func _export_selection() -> void:
	var body: DensityBody3D = selected_bodies[0] if not selected_bodies.is_empty() and is_instance_valid(selected_bodies[0]) else null
	if body == null and not terrain.has_selection():
		return
	if body != null and body.is_mesh_model():
		_export_glb(body, null)
		return
	var shape: DensityShape = body.shape.duplicate_shape() if body != null else terrain.selection_to_shape(false)
	if shape == null:
		return
	_ask_export_kind(func(p_glb: bool) -> void:
		if p_glb:
			_export_glb(body, shape)
			return
		_open_file_dialog(FileDialog.FILE_MODE_SAVE_FILE, func(path: String) -> void:
			var error := ResourceSaver.save(shape, path)
			if error != OK:
				push_error("Couldn't save %s: %s" % [path, error_string(error)])
			else:
				_notify("Saved %s" % path.get_file()), ["*.res, *.tres ; Density shapes"]))

## Asks whether to save as a density shape or a .glb model; p_chosen(glb).
func _ask_export_kind(p_chosen: Callable) -> void:
	var dialog := ConfirmationDialog.new()
	dialog.title = "Export as"
	dialog.dialog_text = "Save it as a model for Blender (.glb), or as a density shape (.res)?"
	dialog.ok_button_text = "Model (.glb)"
	dialog.add_button("Density shape (.res)", true, "res")
	dialog.confirmed.connect(func() -> void:
		dialog.queue_free()
		p_chosen.call(true))
	dialog.custom_action.connect(func(_action: StringName) -> void:
		dialog.hide()
		dialog.queue_free()
		p_chosen.call(false))
	dialog.canceled.connect(dialog.queue_free)
	hud.add_child(dialog)
	Input.mouse_mode = Input.MOUSE_MODE_VISIBLE
	dialog.popup_centered()

## Saves a .glb: p_body's model (an entity), or p_shape's surface (with
## p_body's animations, if it's an old density creature that has them).
func _export_glb(p_body: DensityBody3D, p_shape: DensityShape) -> void:
	var root: Node3D
	if p_body != null and p_body.has_method("export_model"):
		root = p_body.export_model()  # (a chiggin: its hoog and shape keys kept)
	elif p_body != null and p_body.is_mesh_model():
		root = ModelExport.scene_from_model(p_body)
	else:
		var animator: AnimationPlayer = p_body.get_node_or_null("AnimationPlayer") if p_body != null else null
		root = ModelExport.scene_from_shape(p_shape, animator)
	if root == null:
		_notify("Nothing to save: it has no surface")
		return
	_open_file_dialog(FileDialog.FILE_MODE_SAVE_FILE, func(path: String) -> void:
		if path.get_extension().to_lower() != "glb":
			path += ".glb"
		var error := ModelExport.save_glb(root, path)
		root.queue_free()
		if error != OK:
			push_error("Couldn't save %s: %s" % [path, error_string(error)])
			return
		# An entity's paint beside it (none: any paint file there goes, so
		# old paint doesn't come back on it).
		var paint_path := Entity.ModelPaint.path_for(path)
		var paint = p_body.make_model_paint() if p_body != null and p_body.is_mesh_model() else null
		if paint != null:
			error = ResourceSaver.save(paint, paint_path)
			if error != OK:
				push_error("Couldn't save %s: %s" % [paint_path, error_string(error)])
		elif FileAccess.file_exists(paint_path):
			DirAccess.remove_absolute(paint_path)
		Entity.forget_model_paint(path)
		Entity.forget_model_paint(ProjectSettings.localize_path(path))
		_notify("Saved %s" % path.get_file() + (" and its paint" if paint != null else "")), ["*.glb ; Models (glTF)"])

## Ctrl+O: drops a saved shape (.res: a plain object) or a model (.glb: an
## entity of it, sculpted as a mesh) in front of you.
func _import_shape() -> void:
	_open_file_dialog(FileDialog.FILE_MODE_OPEN_FILE, func(path: String) -> void:
		var at := camera.global_position + aim_dir() * 30.0
		if path.get_extension().to_lower() in ["glb", "gltf"]:
			var body := objects.add_model(path)
			if body == null:
				push_error("Couldn't read the model %s" % path)
				return
			body.global_position = at
			return
		var shape := load(path) as DensityShape
		if shape == null:
			push_error("%s isn't a density shape" % path)
			return
		objects.add_shape_body(shape.duplicate_shape(), at), ["*.res, *.tres, *.glb, *.gltf ; Shapes and models"])

func _open_file_dialog(p_mode: FileDialog.FileMode, p_chosen: Callable, p_filters := ["*.res, *.tres ; Density shapes"]) -> void:
	if file_dialog != null:
		file_dialog.queue_free()
	file_dialog = FileDialog.new()
	file_dialog.file_mode = p_mode
	file_dialog.access = FileDialog.ACCESS_FILESYSTEM
	file_dialog.filters = PackedStringArray(p_filters)
	file_dialog.current_dir = ProjectSettings.globalize_path(FEATURE_SHAPES_DIR)
	file_dialog.use_native_dialog = true
	file_dialog.file_selected.connect(p_chosen)
	hud.add_child(file_dialog)
	Input.mouse_mode = Input.MOUSE_MODE_VISIBLE
	file_dialog.popup_centered_ratio(0.6)

## The tool in hand (survival_tools.gd: an item's, or the hand).
func survival_tool() -> Dictionary:
	return SurvivalTools.of_slot(inventory.held())

## The dig's size: the one picked (Ctrl + wheel), up to what the tool in
## hand can do (switching to a smaller tool shrinks it; back, it's back).
func survival_dig_radius() -> float:
	return clampf(survival_radius, SurvivalTools.MIN_RADIUS, survival_tool().max_radius)

## Digging something the tool in hand can't: says so (now and then).
func _survival_too_hard() -> void:
	if Time.get_ticks_msec() >= notice_until:
		_notify("Too hard to dig with %s" % ("your hands" if survival_tool() == SurvivalTools.HAND else "a " + str(survival_tool().name).to_lower()))

## A material's name, for hints: a block's, or "Color".
func _material_label(p_material: int) -> String:
	if Workbench.is_color(p_material):
		return Workbench.paint_name(p_material) + " paint"
	return material_names[p_material].capitalize() if p_material >= 0 and p_material < material_names.size() else "Color"

## Survival's inventory screen (E): on or off, freeing the mouse for it.
func toggle_inventory_screen() -> void:
	inventory_screen.toggle()
	if _frees_mouse():
		Input.mouse_mode = Input.MOUSE_MODE_VISIBLE if inventory_screen.visible else play_mouse_mode()
	get_viewport().gui_release_focus()

## Survival mode on or off: only digging and building, with the inventory.
func set_survival(p_on: bool) -> void:
	survival = p_on
	# Survival's brushes keep what's already there its own material
	# ("Keep existing materials" on): else building a little of a soft
	# material against hard ground would turn it soft to dig. And they
	# shape the ground's own (except the queschig hoog's: survival_hoog.gd).
	if survival and _creative_brush_flags.is_empty():
		_creative_brush_flags = [terrain.brush_shape_with_material, terrain.brush_keep_materials]
	elif not survival and not _creative_brush_flags.is_empty():
		terrain.brush_shape_with_material = _creative_brush_flags[0]
		terrain.brush_keep_materials = _creative_brush_flags[1]
		_creative_brush_flags = []
	if survival:
		terrain.brush_shape_with_material = false
		terrain.brush_keep_materials = true
		if not inventory.kit_given:
			for item in STARTING_TOOLS:
				inventory.add_item(item)
			inventory.kit_given = true
		_set_tool(Tool.DRAW)
		symmetry_on = false
		terrain.blocky_size = 0
		if move_mode != MoveMode.WALK:
			move_mode = MoveMode.WALK
			camera.global_position = player.global_position + Vector3.UP * player_height
	hud.set_survival(survival)
	if not survival:
		survival_blocking = false
		health.reset()
		carrying.put_down()
		hoog.let_go()
		if held_view != null:
			held_view.visible = false
		if brick_outline != null:
			brick_outline.visible = false
	if not survival and inventory_screen.visible:
		toggle_inventory_screen()

## Whether some of a material would fit in the inventory (blobs aren't
## drawn in when it wouldn't).
func inventory_has_room(p_material: int) -> bool:
	for slot in inventory.slots:
		if slot.is_empty() or (slot.get("material", -1) == p_material and int(slot.count) < Inventory.STACK):
			return true
	return false

## What the crosshair is on in survival: the ground within reach. (Creatures
## and other objects in the way stop it: hitting them comes later.)
func _survival_aim(p_look: Vector3):
	var survival_reach := player_height * SURVIVAL_REACH_HEIGHTS
	var hit = terrain.raycast(camera.global_position, p_look, survival_reach)
	var nearest: float = survival_reach if hit == null else camera.global_position.distance_to(hit)
	var aimed := DensityBody3D.raycast_bodies(camera.global_position, p_look, nearest)
	survival_target = null
	survival_aimed = null
	survival_critter = {}
	if carrying.body != null and not aimed.is_empty() and aimed.body == carrying.body:
		aimed = {}  # (what's carried doesn't get in the way)
	# Creatures with parts that aren't bodies (a big worm's segments:
	# hit_spheres()) are aimed at by those too.
	var sphere_hit := aim_spheres(camera.global_position, p_look, nearest if aimed.is_empty() else camera.global_position.distance_to(aimed.position))
	if not sphere_hit.is_empty():
		aimed = sphere_hit
	# A little critter in front of it all: E picks it up (critters.gd).
	if critters != null:
		survival_critter = critters.aimed(camera.global_position, p_look, nearest if aimed.is_empty() else camera.global_position.distance_to(aimed.position))
	if not aimed.is_empty():
		survival_aimed = aimed.body  # (any body: E picks it up, the hoog tethers it)
		survival_aimed_point = aimed.position
		if aimed.body.has_method("hurt"):
			survival_target = aimed.body  # (a creature: hit, not dug)
			survival_target_point = aimed.position
		return null
	return hit

## The nearest of the "hit_spheres" group's spheres (each node's
## hit_spheres(): [middle, radius] each) along p_dir from p_from within
## p_reach: {"body": its node, "position": where}, or {}.
func aim_spheres(p_from: Vector3, p_dir: Vector3, p_reach: float) -> Dictionary:
	var best := p_reach
	var out := {}
	for node in get_tree().get_nodes_in_group("hit_spheres"):
		if not node.has_method("hit_spheres") or node == carrying.body:
			continue
		for sphere in node.hit_spheres():
			var to: Vector3 = sphere[0] - p_from
			var along := to.dot(p_dir)
			if along < 0.0 or along - sphere[1] > best:
				continue
			var off2 := to.length_squared() - along * along
			var r2: float = sphere[1] * sphere[1]
			if off2 > r2:
				continue
			var t := along - sqrt(r2 - off2)
			if t < best and t >= 0.0:
				best = t
				out = {"body": node, "position": p_from + p_dir * t}
	return out

## Survival: the creature the crosshair is on, within reach (null: none),
## and where on it.
var survival_target: DensityBody3D = null
var survival_target_point := Vector3.ZERO
var survival_aimed: DensityBody3D = null  # any body the crosshair's on (a creature or an object)
var survival_critter := {}  # a little critter the crosshair's on (critters.gd aimed()): E picks it up
var survival_aimed_point := Vector3.ZERO
var _hit_wait := 0.0  # till the tool in hand can hit again

## A hit on a creature with the tool in hand: it's hurt (by the tool's
## damage), knocked back, and cut (the tool's gash: a short line of carved
## dabs across the swing, painted flesh). Killed, it leaves its drops.
func _survival_hit(p_body: DensityBody3D, p_point: Vector3) -> void:
	var tool_now := survival_tool()
	_hit_wait = float(tool_now.hit_time)
	network.use(p_body)
	var look := (p_point - camera.global_position).normalized()
	var gash: Array = tool_now.gash
	if not gash.is_empty() and p_body.is_mesh_model():
		var k := _voxel_scale(p_body)
		# Across the swing: sideways to the view, tipped a little at random.
		var across := camera.global_basis.x.rotated(look, randf_range(-0.7, 0.7))
		var length: float = gash[0]
		var width: float = gash[1]
		var count := maxi(2, ceili(length / (width * 0.5)))
		var flesh := material_names.find("flesh")
		var cut_points := []
		for i in count:
			var at := p_point + across * length * (float(i) / (count - 1) - 0.5)
			cut_points.append(at)
			p_body.apply_brush(at, width * k, float(gash[2]) * k, SculptTerrain.BRUSH_SUBTRACT)
			if flesh >= 0:
				p_body.apply_brush(at, width * 1.3 * k, 8.0 * k, SculptTerrain.BRUSH_PAINT, flesh)
		# Cut where a queschig's hoog is: it comes off (chiggin.gd).
		if p_body.has_method("cut_at"):
			var off = p_body.cut_at(cut_points, width * k)
			if off is Vector3:
				_drop_hoog(off, (look + Vector3.UP).normalized() * player_height * 0.8)
				_notify("The hoog came off!")
	var squash: Array = tool_now.get("squash", [])
	if not squash.is_empty() and p_body.is_mesh_model():
		# A giant hammer's blow: flattened onto a plane a way in from where
		# it landed, facing the blow.
		var size := carrying.size(p_body)
		var plane_at := p_point + look * size * float(squash[1])
		p_body.set_flatten_plane(plane_at, -look)
		var was_mode: int = terrain.flatten_mode
		terrain.flatten_mode = 2  # (only pressed in: a dent, the far side kept)
		for i in 4:
			p_body.apply_brush(p_point + look * size * 0.1, size * float(squash[0]), size * 2.0, SculptTerrain.BRUSH_FLATTEN)
		p_body.clear_flatten_plane()
		terrain.flatten_mode = was_mode
	_swing = 1.0
	var push := (look + Vector3.UP * 0.5).normalized() * 4.0 * sqrt(float(tool_now.damage)) * float(tool_now.get("push", 1.0))
	if p_body.hurt(float(tool_now.damage), push, player):
		_survival_kill(p_body, p_point)

## A hit on a little critter (critters.gd ITEMS: aimed()'s): it's killed,
## and leaves its remains (critters.gd REMAINS) as a blob.
func _survival_hit_critter(p_aimed: Dictionary) -> void:
	_hit_wait = float(survival_tool().hit_time)
	_swing = 1.0
	var entry: Dictionary = p_aimed.get("entry", {})
	var at: Vector3 = entry.get("p", camera.global_position)
	if not critters.take(p_aimed):
		return
	var remains: Array = Critters.REMAINS.get(str(p_aimed.kind), [])
	var material := material_names.find(str(remains[0])) if not remains.is_empty() else -1
	if material >= 0:
		drops.drop(at, material, float(remains[1]))
	Sounds.play_at(self, Sounds.break_sound("slime" if p_aimed.kind == "night_worm" else ""), at, 0.0, 1.3)
	survival_critter = {}

## A creature killed: what it leaves (its drops, else its paint where it
## was hit: creature.gd) falls out as blobs, and it's gone.
func _survival_kill(p_body: DensityBody3D, p_point: Vector3) -> void:
	var leaves: Dictionary = p_body.get("drops") if p_body.get("drops") is Dictionary else {}
	var at := p_body.global_position + Vector3.UP * player_height * 0.25
	if leaves.is_empty():
		var material: int = p_body.get_material_at(p_point)
		if material < 0:
			material = material_names.find("flesh")
		drops.drop(at, material, p_body.MEAT_DEFAULT)
	for block_name in leaves:
		var material := material_names.find(block_name)
		if material >= 0:
			drops.drop(at, material, float(leaves[block_name]))
	if p_body.get("hooked") == true:
		_drop_hoog(at, Vector3.UP * player_height * 0.6)  # (a queschig's hoog: it's yours)
	if carrying.body == p_body:
		carrying.put_down()
	DeathEffect.from_body(p_body, p_body.get_parent())  # (its look, decimated away)
	_take_out(p_body)
	p_body.queue_free()

## A thing in hand (carrying.gd: a creature or object put away) taken out,
## to carry.
func _take_out_thing() -> void:
	var slot := inventory.held()
	var at := camera.global_position + aim_dir() * player_height * 0.6
	var made := carrying.bring_out(slot, at)
	if made == null:
		_notify("It can't come out")
		return
	inventory.slots[inventory.selected] = {}
	inventory.changed.emit()
	carrying.pick_up(made)

## A queschig's hoog, off it: an item on the ground (survival_hoog.gd).
func _drop_hoog(p_at: Vector3, p_velocity: Vector3) -> void:
	drops.drop_item(p_at, {"item": "queschig_hoog"}, p_velocity, 0.6)

## One frame of survival's digging (left button) or building (right).
## Digging drops what the dab took, each material as much as it lost;
## building lays the material in hand and takes from the inventory what
## the dab added (and won't start without some).
## The right button: what the tool in hand does with it (survival_tools.gd
## "right"), or with material in hand, building with it.
func _survival_sculpt(p_hit, p_sculpting: bool, delta: float) -> void:
	_hit_wait -= delta
	survival_blocking = false
	var left := p_sculpting and _button(MOUSE_BUTTON_LEFT)
	var right := p_sculpting and not left and _button(MOUSE_BUTTON_RIGHT)
	var action := survival_right_action()
	hoog.draw_rope()
	brick_outline.visible = false  # (shown again below while a trowel's aimed)
	if carrying.body != null:
		# Carrying: the buttons throw it or put it away (carrying.gd).
		carrying.update(p_sculpting and _button(MOUSE_BUTTON_LEFT), p_sculpting and _button(MOUSE_BUTTON_RIGHT), delta)
		_update_held_view(delta)
		return
	var raw_right := p_sculpting and _button(MOUSE_BUTTON_RIGHT)
	if inventory.held().get("item", "") == "thing":
		# A thing in hand: the right button takes it out, to carry.
		if raw_right and not _thing_right_was:
			_take_out_thing()
		_thing_right_was = raw_right
		_update_held_view(delta)
		return
	_thing_right_was = raw_right
	# A critter in hand (a night worm, a starchild): the right button lets
	# one go where you aim (critters.gd).
	var held_kind := str(inventory.held().get("item", ""))
	if Critters.ITEMS.has(held_kind):
		if raw_right and not _critter_right_was:
			_let_go_critter(held_kind, p_hit)
		_critter_right_was = raw_right
		_update_held_view(delta)
		return
	_critter_right_was = raw_right
	# A glow stick in hand: the right button throws one (glow_sticks.gd).
	glow_sticks.update(raw_right and glow_sticks.in_hand())
	if glow_sticks.in_hand():
		right = false
	# A trowel: the right button lays a brick where its outline shows; a
	# chisel cuts a block out (bricks.gd).
	_update_brick_outline(p_hit if action == "brick" or action == "chisel" else null)
	if action == "brick" or action == "chisel":
		if raw_right and not _brick_right_was and p_hit != null:
			if action == "brick":
				_lay_brick(p_hit)
			else:
				_chisel(p_hit)
		_brick_right_was = raw_right
		right = false
	var paints := str(survival_tool().get("left", "")) == "paint"
	if hoog.in_hand():
		# The hoog: hits creatures, hooks the ground, tethers (survival_hoog.gd).
		var hit_now := left and survival_target != null
		if hit_now and _hit_wait <= 0.0:
			_survival_hit(survival_target, survival_target_point)
		hoog.update(p_hit if stroking else null, left and not hit_now, raw_right, survival_aimed, survival_aimed_point, delta)
		_update_held_view(delta)
		_digging_now = false
		return
	if right and action == "block":
		survival_blocking = true
		_survival_block(delta)
	elif not survival_critter.is_empty() and left and not paints:
		if _hit_wait <= 0.0:
			_survival_hit_critter(survival_critter)
	elif survival_target != null and left:
		if paints:
			_paint_body(survival_target, survival_target_point, delta)
		elif _hit_wait <= 0.0:
			_survival_hit(survival_target, survival_target_point)
	elif p_hit != null and stroking and (left or right):
		_digging_now = true
		if left and paints:
			_survival_paint(p_hit, delta)
		elif left and str(survival_tool().get("left", "")) == "smooth_bricks":
			# (a trowel: the seams between bricks, and holes, filled in)
			_survival_shape(p_hit, "fill", delta, true)
		elif left:
			_survival_dab(p_hit, true, delta)
		elif action == "build":
			_survival_dab(p_hit, false, delta, survival_build_material())
		elif action == "pick_paint":
			_pick_paint(p_hit)
		else:
			_survival_shape(p_hit, action, delta)
	_update_held_view(delta)
	_digging_now = false

## The size of the trowel in hand's bricks (the chisel's blocks): the one
## picked (Ctrl + wheel, in steps of 2 voxels), up to its blade's ("unit").
func brick_unit() -> float:
	var most := maxi(int(survival_tool().get("unit", 4)), 2)
	return float(clampi(survival_unit - survival_unit % 2, 2, most))

## Where a brick would go now (bricks.gd place(); a chisel's block, cut();
## {} with nothing aimed at), for the trowel or chisel in hand.
func brick_placement(p_hit) -> Dictionary:
	if p_hit == null:
		return {}
	var tool_now := survival_tool()
	var unit := brick_unit()
	if str(tool_now.get("right", "")) == "chisel":
		return Bricks.cut(p_hit, terrain.get_normal(p_hit, 1.0), unit)
	return Bricks.place(str(tool_now.get("brick", "brick")), p_hit, terrain.get_normal(p_hit, 1.0), aim_dir(), unit)

## The outline of where a brick would go (p_hit null: none).
func _update_brick_outline(p_hit) -> void:
	var placed := brick_placement(p_hit)
	brick_outline.visible = not placed.is_empty() and not gui_hidden
	if placed.is_empty():
		return
	brush_preview.visible = false  # (the outline shows instead)
	var lines: ImmediateMesh = brick_outline.mesh
	lines.clear_surfaces()
	lines.surface_begin(Mesh.PRIMITIVE_LINES)
	for p in Bricks.outline(placed):
		lines.surface_add_vertex(p)
	lines.surface_end()
	var ok := _can_cut(placed) if placed.get("cut", false) else _can_lay(placed)
	(brick_outline.material_override as StandardMaterial3D).albedo_color = Color(1, 1, 1, 0.9) if ok else Color(1, 0.35, 0.3, 0.9)

## Whether the chisel in hand can cut the block placed so: what's there
## isn't too hard for it.
func _can_cut(p_placed: Dictionary) -> bool:
	var under := terrain.get_block_material((p_placed.bounds as AABB).get_center())
	if under < 0:
		return true
	return SurvivalTools.dig_rate(survival_tool(), under, material_names) > 0.0

## A chisel's right button: the block its outline shows cut out, what was
## in it dropped (as digging's), each material as much as it lost. Again
## once it's had time (the harder what's there, the longer).
func _chisel(p_hit: Vector3) -> bool:
	if _hit_wait > 0.0:
		return false
	var placed := brick_placement(p_hit)
	if placed.is_empty():
		return false
	var center: Vector3 = (placed.bounds as AABB).get_center()
	var under := terrain.get_block_material(center)
	var rate := SurvivalTools.dig_rate(survival_tool(), under, material_names) if under >= 0 else 1.0
	if rate <= 0.0:
		_survival_too_hard()
		return false
	var reach_out: float = (placed.bounds as AABB).size.length() * 0.5 + 2.0
	var before: Dictionary = terrain.measure_solid(center, reach_out)
	Bricks.carve(terrain, placed)
	var after: Dictionary = terrain.measure_solid(center, reach_out)
	var out := (camera.global_position - center).normalized()
	var took := 0.0
	for id in before:
		var lost: float = float(before[id]) - float(after.get(id, 0.0))
		if lost > 0.0:
			took += lost
			drops.drop(center + out * (placed.bounds as AABB).size.x, int(id), lost)
	if took > 0.0:
		Sounds.dig(self, center, material_names[under] if under >= 0 and under < material_names.size() else "")
	_hit_wait = float(survival_tool().hit_time) / clampf(rate, 0.25, 4.0)
	_swing = 1.0
	return true

## Whether a brick placed so could be laid: material enough for it, and
## nobody in the way.
func _can_lay(p_placed: Dictionary) -> bool:
	var material := survival_build_material()
	if material < 0 or inventory.count_of(material) < ceili(p_placed.volume):
		return false
	var feet := player.global_position
	var me := AABB(feet - Vector3(player.radius, 0.0, player.radius), Vector3(player.radius * 2.0, player.height, player.radius * 2.0))
	return not me.intersects((p_placed.bounds as AABB).grow(-0.2))

## A trowel's right button: a brick laid where its outline shows, of the
## chosen material, paid for (what it really added).
func _lay_brick(p_hit: Vector3) -> bool:
	var placed := brick_placement(p_hit)
	if placed.is_empty():
		return false
	var material := survival_build_material()
	if material < 0:
		_notify("Nothing to lay bricks of: pick a material (right click it in the inventory)")
		return false
	if inventory.count_of(material) < ceili(placed.volume):
		_notify("Not enough %s for a brick: it takes %d" % [_material_label(material), ceili(placed.volume)])
		return false
	if not _can_lay(placed):
		_notify("You're in the way")
		return false
	var center: Vector3 = (placed.bounds as AABB).get_center()
	var reach_out: float = (placed.bounds as AABB).size.length() * 0.5 + 2.0
	var before: Dictionary = terrain.measure_solid(center, reach_out)
	Bricks.lay(terrain, placed, material)
	var after: Dictionary = terrain.measure_solid(center, reach_out)
	var added := 0.0
	for id in after:
		added += float(after[id])
	for id in before:
		added -= float(before[id])
	inventory.take_material(material, ceili(maxf(added, 0.0)))
	_swing = 1.0
	return true

## The brush's paint: the chosen material (a paint, or any material: its
## color), and its color.
func _brush_paint() -> Array:
	var paint := survival_build_material()
	if paint < 0:
		return [-1, Color.WHITE]
	return [paint, Workbench.color_of(paint) if Workbench.is_color(paint) else terrain.get_material_color(paint)]

## Pays for p_delta seconds of painting at the brush's size. False: no
## paint left.
func _pay_paint(p_paint: int, p_delta: float) -> bool:
	if p_paint < 0 or inventory.count_of(p_paint) <= 0:
		if Time.get_ticks_msec() >= notice_until:
			_notify("No paint: make some at the workbench (E), and right click it to paint with it")
		return false
	var radius := survival_dig_radius()
	_paint_debt += PAINT_RATE * radius * radius * p_delta * paint_opacity
	var whole := int(floor(_paint_debt))
	if whole > 0:
		inventory.take_material(p_paint, whole)
		_paint_debt -= whole
	return true

## A brush's left button on the ground: a coat of the paint over it (the
## ground under it stays what it is: brush_paint_layer).
func _survival_paint(p_at: Vector3, delta: float) -> void:
	var paint := _brush_paint()
	if not _pay_paint(paint[0], delta):
		return
	terrain.brush_paint_layer = true
	terrain.paint_color(p_at, survival_dig_radius(), paint[1], paint_opacity, 0.5, maxf(paint_scatter, 0.04), paint_seed)
	terrain.brush_paint_layer = false

## A brush's left button on a creature or object: painted there.
func _paint_body(p_body: DensityBody3D, p_at: Vector3, delta: float) -> void:
	var paint := _brush_paint()
	if not _pay_paint(paint[0], delta):
		return
	var radius := survival_dig_radius()
	if p_body.is_mesh_model():
		network.use(p_body)
		var k := _voxel_scale(p_body)
		p_body.apply_brush(p_at, radius * k, 8.0 * k, SculptTerrain.BRUSH_PAINT, int(paint[0]))
	else:
		p_body.paint_color(p_at, radius, paint[1], paint_opacity, 0.5, paint_scatter, paint_seed)

## A brush's right button: the paint under it picked up (the coat over the
## ground, else the ground's own), if there's some of it in the inventory.
func _pick_paint(p_at: Vector3) -> void:
	var look := aim_dir()
	var found := -1
	for k in [1.2, 0.8, 0.4]:
		var m := terrain.get_block_material(p_at - look * k)
		if Workbench.is_color(m):
			found = m
			break
	if found < 0:
		found = terrain.get_block_material(p_at + look * 0.5)
	if found < 0 or found == inventory.build_material:
		return
	if inventory.count_of(found) > 0:
		inventory.build_material = found
		_notify("Painting with %s" % ("this paint" if Workbench.is_color(found) else _material_label(found)))
	elif Time.get_ticks_msec() >= notice_until:
		_notify("You've none of that %s" % ("paint" if Workbench.is_color(found) else _material_label(found).to_lower()))

## What the right button does now: survival_tools.gd's "right" for the
## tool in hand ("build" with material in hand).
func survival_right_action() -> String:
	if inventory.held_material() >= 0:
		return "build"
	if glow_sticks != null and glow_sticks.in_hand():
		return "throw"
	return str(survival_tool().get("right", "build"))

## What building lays: the material in hand, else the one chosen
## (inventory.gd chosen_material()).
func survival_build_material() -> int:
	var held_now := inventory.held_material()
	return held_now if held_now >= 0 else inventory.chosen_material()

func _survival_dab(p_at: Vector3, p_digging: bool, delta: float, p_material := -1) -> void:
	var digging := p_digging
	var dug_block := -1
	var material := -1 if digging else p_material
	if not digging and (material < 0 or inventory.count_of(material) <= 0):
		return
	var at := p_at
	var radius := survival_dig_radius()
	var strength := SURVIVAL_BUILD_SPEED
	if digging:
		# How fast the tool in hand gets through what's there; centred a
		# little inside the surface, so holding the button tunnels on in.
		var look := (at - camera.global_position).normalized()
		dug_block = terrain.get_block_material(at + look * 0.5)
		var rate := SurvivalTools.dig_rate(survival_tool(), dug_block, material_names)
		if rate <= 0.0:
			_survival_too_hard()
			return
		# What the tool may take this frame (_dig_budget, in voxels): a dab
		# only once there's some, and it costs what it really took.
		var volume := SurvivalTools.dig_volume(rate, radius)
		_dig_budget = minf(_dig_budget + volume * delta, volume * 0.25)
		if _dig_budget <= 0.0:
			return
		strength = SurvivalTools.DAB_STRENGTH * radius / delta  # (times delta below: per dab)
		at += look * radius * 0.4
	if digging:
		# (Up to SURVIVAL_DABS a frame while there's budget: a small dig
		# takes little a dab, and would fall behind its tool's speed.)
		var out := (at - camera.global_position).normalized() * -1.0  # (the blob sits in front of the hole)
		for dab in SURVIVAL_DABS:
			if _dig_budget <= 0.0:
				break
			var before: Dictionary = terrain.measure_solid(at, radius + 1.0)
			terrain.apply_brush(at, radius, strength * delta, SculptTerrain.BRUSH_SUBTRACT)
			var after: Dictionary = terrain.measure_solid(at, radius + 1.0)
			var took := 0.0
			for id in before:
				var lost: float = float(before[id]) - float(after.get(id, 0.0))
				if lost > 0.0:
					took += lost
					drops.drop(at + out * radius * 1.4, int(id), lost)
			_dig_budget -= took
			if took < 0.01:
				break  # (nothing more to take here)
			Sounds.dig(self, at, material_names[dug_block] if dug_block >= 0 and dug_block < material_names.size() else "")
	else:
		var before: Dictionary = terrain.measure_solid(at, radius + 1.0)
		terrain.apply_brush(at, radius, strength * delta, SculptTerrain.BRUSH_ADD, material)
		var after: Dictionary = terrain.measure_solid(at, radius + 1.0)
		# What it added in all (building also relabels the ground it lays
		# against: grass under new dirt turns dirt, which costs nothing).
		var added := 0.0
		for id in after:
			added += float(after[id])
		for id in before:
			added -= float(before[id])
		_build_debt += maxf(added, 0.0)
		var whole := int(floor(_build_debt))
		if whole > 0:
			inventory.take_material(material, whole)
			_build_debt -= whole
var _thing_right_was := false  # (a thing in hand: the right button's last frame)
var _critter_right_was := false  # (a critter in hand: the same)

## Lets one p_kind critter go from the stack in hand: on the ground where
## the crosshair is (p_hit), else a little ahead.
func _let_go_critter(p_kind: String, p_hit) -> void:
	var at: Vector3
	if p_hit is Vector3:
		at = p_hit
	else:
		at = camera.global_position + aim_dir() * player_height * 1.5
		var below = terrain.raycast(at, Vector3.DOWN, player_height * 3.0)
		if below == null and p_kind == "night_worm":
			_notify("Aim at the ground to let it go")
			return
		if below != null and p_kind == "night_worm":
			at = below
	if inventory.remove_items(p_kind, 1) <= 0:
		return
	critters.spawn_kind(p_kind, at, 1, true)
var _dig_budget := 0.0  # voxels the tool in hand may dig yet (_survival_dab())
var _build_debt := 0.0  # building's part of a unit not taken from the inventory yet
var _shape_debt := {}  # material -> shaping's part of a unit not taken yet (_survival_shape())
var _digging_now := false  # (this frame: the held tool's swaying)
var _swing := 0.0  # 1 a hit, down to 0 (the held tool's swing)
var _sway := 0.0

## The right button's scraping, smoothing or flattening with the tool in
## hand, at its dig's size, as fast as it digs what's there. What it takes
## off is dropped (as digging's), and what it fills in is taken from the
## inventory (of the material it filled with, while there's any).
## p_bricks: a trowel's left button: filling the seams between bricks and
## holes in them, at the bricks' size, whatever they're of.
func _survival_shape(p_at: Vector3, p_action: String, delta: float, p_bricks := false) -> void:
	var radius := maxf(brick_unit() * 0.75, SurvivalTools.MIN_RADIUS) if p_bricks else survival_dig_radius()
	var look := (p_at - camera.global_position).normalized()
	var under := terrain.get_block_material(p_at + look * 0.5)
	var rate := 1.0 if p_bricks else SurvivalTools.dig_rate(survival_tool(), under, material_names)
	if rate <= 0.0:
		_survival_too_hard()
		return
	var volume := SurvivalTools.dig_volume(rate, radius)
	_dig_budget = minf(_dig_budget + volume * delta, volume * 0.25)
	if _dig_budget <= 0.0:
		return
	var mode: int = {"scrape": SculptTerrain.BRUSH_SCRAPE, "smooth": SculptTerrain.BRUSH_SMOOTH,
		"flatten": SculptTerrain.BRUSH_FLATTEN, "fill": SculptTerrain.BRUSH_FILL}.get(p_action, SculptTerrain.BRUSH_SMOOTH)
	if mode == SculptTerrain.BRUSH_FLATTEN:
		# Onto the face it began on (till the button's let go: _sculpt()).
		if not flatten_locked:
			flatten_locked = true
			flatten_point = p_at
			flatten_normal = terrain.area_normal(p_at, radius)
		terrain.set_flatten_plane(flatten_point, flatten_normal)
	var before: Dictionary = terrain.measure_solid(p_at, radius + 1.0)
	terrain.apply_brush(p_at, radius, SHAPE_STRENGTH * delta, mode, under)
	var after: Dictionary = terrain.measure_solid(p_at, radius + 1.0)
	var moved := 0.0
	var out := -look
	for id in before:
		var lost: float = float(before[id]) - float(after.get(id, 0.0))
		if lost > 0.0:
			moved += lost
			drops.drop(p_at + out * radius * 1.4, int(id), lost)
	for id in after:
		var gained: float = float(after[id]) - float(before.get(id, 0.0))
		if gained > 0.0:
			moved += gained
			_shape_debt[id] = float(_shape_debt.get(id, 0.0)) + gained
			var whole := int(floor(_shape_debt[id]))
			if whole > 0:
				inventory.take_material(int(id), whole)  # (what isn't there: free)
				_shape_debt[id] -= whole
	_dig_budget -= moved

## A sword held up (the right button): creatures in front, near, are shoved
## off. (Walking's slower meanwhile: _walk().) A hit from in front is
## mostly stopped meanwhile (player_health.gd hurt()).
func _survival_block(delta: float) -> void:
	var look := aim_dir()
	for body in creatures.all():
		var to := body.global_position - camera.global_position
		var distance := to.length()
		if distance < player_height * 1.2 and to.normalized().dot(look) > 0.3:
			var away := Vector3(to.x, 0.0, to.z).normalized() + Vector3.UP * 0.3
			body.apply_central_impulse(away * BLOCK_PUSH * body.mass * delta)

## The tool in hand, drawn in front of the camera (its model:
## item_models.gd), swinging as it hits and swaying as it digs; held across
## while blocking.
func _update_held_view(delta: float) -> void:
	var slot := inventory.held()
	var show := survival and slot.has("item") and not gui_hidden and (vr == null) and carrying.body == null
	held_view.visible = show
	if not show:
		return
	held_view.mesh = item_models.mesh(slot, true)
	_swing = maxf(_swing - delta * 3.0, 0.0)
	_sway = _sway + delta * 12.0 if _digging_now else 0.0
	var hs := player_height / 16.0
	var cell := 0.036 * hs
	var at := Vector3(0.55, -0.45, -1.1) * hs
	var turn := Basis(Vector3.BACK, 0.45) * Basis(Vector3.UP, -1.0)  # (leaning in, head up, side on)
	var swing := sin(_swing * PI) * 1.1 + (sin(_sway) * 0.25 if _digging_now else 0.0)
	turn = Basis(Vector3.RIGHT, -swing) * turn
	if survival_blocking:
		at = Vector3(0.1, -0.35, -1.0) * hs
		turn = Basis(Vector3.BACK, PI * 0.5 - 0.15) * Basis(Vector3.UP, -0.3)
	held_view.transform = Transform3D(turn.scaled(Vector3.ONE * cell), at)

## Q in survival: throws the material in hand (DROP_COUNT of it; Ctrl: the
## whole stack) or the tool in hand, ahead.
func survival_drop(p_all: bool) -> void:
	var slot := inventory.held()
	if slot.is_empty():
		return
	if slot.has("item"):
		inventory.slots[inventory.selected] = {}
		throw_out(slot)
		inventory.changed.emit()
		return
	else:
		var count := int(slot.count) if p_all else mini(DROP_COUNT, int(slot.count))
		slot.count = int(slot.count) - count
		if int(slot.count) <= 0:
			inventory.slots[inventory.selected] = {}
		throw_out({"material": slot.material, "count": count})
	inventory.changed.emit()

## Throws a slot's worth (taken out of the inventory already) ahead of the
## player, onto the ground (material_drops.gd).
func throw_out(p_slot: Dictionary) -> void:
	var look := -camera.global_basis.z
	var at := camera.global_position + look * player_height * 0.3
	var velocity := look * player_height * 1.5 + Vector3.UP * player_height * 0.5
	if p_slot.get("item", "") == "thing":
		# (a creature or object: itself again, thrown)
		var made := carrying.bring_out(p_slot, at)
		if made != null:
			made.linear_velocity = velocity
		return
	if p_slot.has("item"):
		drops.drop_item(at, p_slot, velocity, MaterialDrops.THROW_WAIT)
	elif int(p_slot.get("count", 0)) > 0:
		drops.drop(at, int(p_slot.material), float(p_slot.count), velocity, MaterialDrops.THROW_WAIT)

## Survival's mouse buttons: the wheel picks the slot in hand (Ctrl: the
## dig's size), middle click the slot with the material under the
## crosshair. Returns whether it took the button.
func _survival_button(event: InputEventMouseButton) -> bool:
	match event.button_index:
		MOUSE_BUTTON_WHEEL_UP, MOUSE_BUTTON_WHEEL_DOWN:
			if event.shift_pressed:
				return true  # (the player's size: creative's)
			var up := event.button_index == MOUSE_BUTTON_WHEEL_UP
			if event.alt_pressed and str(survival_tool().get("left", "")) == "paint":
				# A brush: Alt+wheel its opacity, Ctrl+Alt+wheel its scatter
				# (creative's paint settings, the same ones).
				if event.ctrl_pressed:
					paint_scatter = clampf(snappedf(paint_scatter + (0.1 if up else -0.1), 0.1), 0.0, 1.0)
					_notify("Brush scatter %d%%" % roundi(paint_scatter * 100.0))
				else:
					paint_opacity = clampf(snappedf(paint_opacity + (0.1 if up else -0.1), 0.1), 0.1, 1.0)
					_notify("Brush opacity %d%%" % roundi(paint_opacity * 100.0))
				return true
			if event.ctrl_pressed and survival_tool().has("unit"):
				# (a trowel's bricks, a chisel's blocks: snapped to the grid's
				# sizes it can do, 2 voxels to its blade's)
				survival_unit = clampi(int(brick_unit()) + (2 if up else -2), 2, int(survival_tool().unit))
				_notify("Size %d voxels (of %d)" % [survival_unit, int(survival_tool().unit)])
			elif event.ctrl_pressed:
				var step := maxf(0.5, snappedf(survival_dig_radius() * 0.1, 0.5))
				survival_radius = clampf(survival_dig_radius() + (step if up else -step), SurvivalTools.MIN_RADIUS, survival_tool().max_radius)
			else:
				inventory.select(inventory.selected + (-1 if up else 1))
			return true
		MOUSE_BUTTON_MIDDLE:
			var picked := _material_under_crosshair()
			if picked >= 0 and inventory.count_of(picked) > 0:
				inventory.build_material = picked  # (what a shovel builds with)
			for i in Inventory.HOTBAR:
				if picked >= 0 and inventory.slots[i].get("material", -1) == picked:
					inventory.select(i)
			return true
	return false

## Survival's keys: 1-9 pick the slot in hand; creative's tool keys do
## nothing. Returns whether it took the key.
func _survival_key(event: InputEventKey) -> bool:
	var key := _key_of(event)
	if key == KEY_E and not inventory_screen.visible:
		# E: puts down what's carried, picks up what's aimed at (small
		# enough), else the inventory (carrying.gd).
		if carrying.body != null:
			carrying.put_down()
			return true
		if not survival_critter.is_empty():
			# A little critter (a night worm, a starchild): into the inventory.
			if inventory.add_items(survival_critter.kind, 1) > 0:
				_notify("No room for it")
			elif critters.take(survival_critter):
				_notify("Picked up a %s" % str(Critters.ITEMS[survival_critter.kind]).to_lower())
			else:
				inventory.remove_items(survival_critter.kind, 1)
			survival_critter = {}
			return true
		if survival_aimed != null and is_instance_valid(survival_aimed) and GlowSticks.is_stick(survival_aimed):
			glow_sticks.pick_up(survival_aimed)
			return true
		if survival_aimed != null and is_instance_valid(survival_aimed) and carrying.can_carry(survival_aimed):
			carrying.pick_up(survival_aimed)
			return true
	if key == KEY_E or (key == KEY_ESCAPE and inventory_screen.visible):
		toggle_inventory_screen()
		return true
	if inventory_screen.visible:
		if key == KEY_Q:
			inventory_screen.drop_hovered(event.ctrl_pressed)
			return true
		return key not in [KEY_F1, KEY_H]  # (the screen's open: keys are its)
	if key == KEY_Q:
		survival_drop(event.ctrl_pressed)
		return true
	if key >= KEY_1 and key <= KEY_9:
		inventory.select(key - KEY_1)
		return true
	if key == KEY_0:
		return true
	return key in SURVIVAL_BLOCKED_KEYS

## The player's size (shift + wheel, K / L): its capsule, speed, jump and
## step all scale with its height.
func _set_player_height(p_height: float) -> void:
	player_height = clampf(p_height, 2.0, 400.0)
	var size_scale := player_height / BASE_PLAYER_HEIGHT
	player.radius = maxf(player_radius * size_scale, 0.5)
	player.height = player_height
	player.floor_snap_length = player_radius * size_scale
	player.step_height = STEP_HEIGHT * size_scale

func _tool_hint() -> String:
	var hint := _key_hint()
	return touch.reword(hint) if touch != null else hint

func _key_hint() -> String:
	if Time.get_ticks_msec() < notice_until:
		return notice
	if survival:
		if carrying.body != null:
			var wind := " (winding up: %d%%)" % roundi(carrying.charge * 100.0) if carrying.charge >= 0.0 else ""
			return "Carrying %s: hold the left button and let go to throw it%s, right button puts it in the inventory, Tab + mouse turns it, E puts it down" % [
				carrying.thing_name(carrying.body).to_lower(), wind]
		var aimed_text := ""
		if survival_aimed != null and is_instance_valid(survival_aimed):
			var what := "Glow stick" if GlowSticks.is_stick(survival_aimed) else carrying.thing_name(survival_aimed)
			if survival_aimed.get("hp") != null:
				what += " (%d / %d)" % [ceili(float(survival_aimed.hp)), roundi(float(survival_aimed.max_hp))]
			if survival_aimed.get("asleep") == true:
				what += ", asleep"
			aimed_text = what + (": E picks it up. " if carrying.can_carry(survival_aimed) or GlowSticks.is_stick(survival_aimed) else ". ")
		if not survival_critter.is_empty():
			aimed_text = "%s: E picks it up, the left button kills it. " % Critters.ITEMS[survival_critter.kind]
		var slot_now := inventory.held()
		if slot_now.get("item", "") == "thing":
			return aimed_text + "Holding %s (picked up): right button takes it out to carry, Q throws it" % str(slot_now.get("name", "a thing")).to_lower()
		if hoog.in_hand():
			var building_now := inventory.chosen_material()
			var tether := "right button on nothing lets go of the tether, hold it to reel in" if hoog.tether_body != null else "right button ties a tether to a creature or object"
			return aimed_text + "Queschig hoog: left button draws %s out of the ground (size %.1f: Ctrl+wheel), %s. Q: throw, E: inventory" % [
				_material_label(building_now) if building_now >= 0 else "material (none yet)", survival_dig_radius(), tether]
		if Critters.ITEMS.has(str(slot_now.get("item", ""))):
			return aimed_text + "%s (%d): right button lets one go where you aim. E: inventory" % [Critters.ITEMS[slot_now.item], int(slot_now.get("count", 0))]
		if glow_sticks.in_hand():
			return aimed_text + "Glow sticks (%d): right button throws one (it sticks where it lands, and glows), E on one picks it up. Q: throw them all, E: inventory" % int(slot_now.get("count", 0))
		var tool_kind := survival_tool()
		if str(tool_kind.get("left", "")) == "paint":
			var paint_now := survival_build_material()
			return aimed_text + "Brush: left button paints %s over the ground (a coat: the ground stays what it is) or onto a creature (size %.1f of %.1f: Ctrl+wheel; opacity %d%%: Alt+wheel; scatter %d%%: Ctrl+Alt+wheel), right button picks up the paint it's on. E: inventory (the workbench makes paint)" % [
				("this paint (%.2f m³)" % (inventory.count_of(paint_now) / float(Inventory.UNITS_PER_METER)) if Workbench.is_color(paint_now) else "%s (%.2f m³)" % [_material_label(paint_now), inventory.count_of(paint_now) / float(Inventory.UNITS_PER_METER)]) if paint_now >= 0 else "(no paint yet)",
				survival_dig_radius(), float(tool_kind.max_radius), roundi(paint_opacity * 100.0), roundi(paint_scatter * 100.0)]
		if tool_kind.has("brick"):
			var brick_of := survival_build_material()
			return aimed_text + "%s: right button lays a %s of %s (%d voxels a unit, of %d: Ctrl+wheel) where the outline shows, turned the way you face; left button fills the seams and holes in bricks. Right click a material in the inventory (E) to lay another" % [
				str(tool_kind.name), str(tool_kind.brick), ("%s (%.2f m³)" % [_material_label(brick_of), inventory.count_of(brick_of) / float(Inventory.UNITS_PER_METER)]) if brick_of >= 0 else "material (none yet)", int(brick_unit()), int(tool_kind.get("unit", 4))]
		if str(tool_kind.get("right", "")) == "chisel":
			return aimed_text + "Chisel: right button cuts out the block the outline shows (%d voxels across, of %d: Ctrl+wheel; on the bricks' grid), left button digs. Q: throw, E: inventory and crafting" % [int(brick_unit()), int(tool_kind.get("unit", 4))]
		var held := inventory.held_material()
		if held >= 0:
			return aimed_text + "Survival: left button digs (by hand), right builds with %s (%.2f m³ left). 1-9 / wheel: slot, Ctrl+wheel: size, Q: throw, E: inventory and crafting" % [_material_label(held), inventory.count_of(held) / float(Inventory.UNITS_PER_METER)]
		var action := survival_right_action()
		var right := "right blocks" if action == "block" else "right %s" % SurvivalTools.RIGHT_NAMES.get(action, action)
		if action == "build":
			var building := survival_build_material()
			right += " " + (("%s (middle click: another)" % _material_label(building)) if building >= 0 else "material (none yet)")
		return aimed_text + "Survival: %s: left button digs, %s (size %.1f of %.1f: Ctrl+wheel). Q: throw, E: inventory and crafting" % [
			str(survival_tool().name), right, survival_dig_radius(), survival_tool().max_radius]
	match tool:
		Tool.EXTRUDE:
			if terrain.has_selection():
				return "Extrude: drag on the selection, out or back in (within the brush radius; Shift: all of it; strength %.0f: how straight-sided)" % brush_strength
			return "Extrude: drag the ground under the brush out (a column; low strength: a cone) or back in (strength %.0f)" % brush_strength
		Tool.PHYSICS_GUN:
			return "Physics gun: LMB hold and drag (wheel: nearer / farther, Tab: turn it), RMB freeze / unfreeze, U on a frozen creature: rest pose / back"
		Tool.SNAKE_HOOK:
			return "Snake hook: Shift + click pulls a straight one from where the last ended"
		Tool.FLATTEN:
			var to: String = ["the face under the brush (onto another face: that one; Shift keeps the first)", "a plane facing you",
					"a wall across x", "a floor", "a wall across z"][flatten_plane]
			var how: String = ["", ", only filling up to it", ", only scraping down to it"][terrain.flatten_mode]
			return "Flatten: to %s%s (Alt: away from it; N: plane and mode)" % [to, how]
		Tool.ROTATE:
			return "Rotate: hold on the ground or an object and move the mouse (Shift: roll about the view)"
		Tool.SCALE:
			return "Scale: hold on the ground or an object and move the mouse (right / up: bigger, left / down: smaller)"
		Tool.INFLATE:
			return "Inflate: swells everything under the brush evenly, each part out along its own normal (thin parts get fatter all round; RMB: shrinks)"
		Tool.PINCH:
			return "Pinch: pulls the surface into a crease (RMB: spreads it)"
		Tool.SHAPE:
			var what := "%s%s" % [SHAPE_KINDS[shape_kind], (", hollow %.0f thick" % shape_thickness) if shape_hollow else ""]
			if shape_rotation != Vector3.ZERO:
				what += ", turned %d / %d / %d" % [roundi(shape_rotation.x), roundi(shape_rotation.y), roundi(shape_rotation.z)]
			if box_dragging:
				var size: Vector3 = _shape_placement()[1]
				return "%s %d x %d x %d: let go to %s (wheel: far corner nearer / farther, RMB: give up)" % [what, roundi(size.x), roundi(size.y), roundi(size.z),
					"cut it out" if _shift_held() else "build it (Shift: cut it out)"]
			return "Shape (%s): drag corner to corner (Shift when you let go: cut it out; N: shape, turn, hollow)" % what
		Tool.SELECT_BOX:
			if box_dragging:
				var size := _box_size()
				return "Select box %d x %d x %d: let go to %s (wheel: far corner nearer / farther, the other button: give up)" % [size.x, size.y, size.z,
					"select what's inside" if box_select_add else "deselect what's inside"]
			return "Select box: drag corner to corner, LMB selects what's inside (ground, or objects), RMB deselects"
		Tool.LAYER:
			return "Layer: raises the ground %.1f above where it was, however often you go over it (RMB / Alt: lowers; N: height)" % terrain.brush_layer_height
		Tool.CLAY_STRIPS:
			return "Clay strips: builds flat strips along the stroke, layer on layer (RMB / Alt: scrapes)"
		Tool.CLAY:
			return "Clay: builds up round dabs to just above the surface, filling dips first (RMB / Alt: scrapes)"
		Tool.SCRAPE:
			return "Scrape: cuts the bumps down to the surface's average under the brush (RMB / Alt: fills)"
		Tool.FILL:
			return "Fill: raises the dips up to the surface's average under the brush (RMB / Alt: scrapes)"
		Tool.CLONE:
			if clone_source == null:
				return "Clone: Ctrl + click where to copy from, then paint it on somewhere else"
			return "Clone: copies from %s (Ctrl + click: from somewhere else)" % ("the orange ball" if clone_offset != null else "where you Ctrl + clicked, to where you begin")
		Tool.DRAW:
			return "Draw (RMB / Alt: carve; Shift + click: a straight stroke from the last; N: brush settings)"
		Tool.SMOOTH:
			return "Smooth (Alt: sharpen; Shift + click: a straight stroke from the last)"
		Tool.PAINT:
			return "Paint (strength %.0f: how hard its edge is; Shift + click: a straight stroke from the last; C: color, scatter)" % brush_strength
		Tool.WATER:
			return "Water: LMB pours within the brush radius (strength: how fast), RMB / Alt takes it away; it runs downhill, pools in hollows and spills over their rims"
		Tool.PAINT_FILL:
			return "Paint fill: click paints the surface colored like where you click (strength %.0f: how alike; C: color, scatter)" % brush_strength
		Tool.GRAB:
			return "Grab: drag the ground (Shift + click: pulls where the last grab ended to here)"
		Tool.TRANSFORM:
			if floating == null and _gizmo_target() != null:
				return "Transform (%s, T switches; objects move and turn): drag a handle, or the object freely; click another to switch" % GIZMO_NAMES[gizmo_mode]
			if floating == null:
				return "Transform: click an object to move it, or select ground first"
			return "Transform (%s, T switches): drag a handle (or anywhere, freely); Enter places it, Shift+Enter cuts its shape out" % GIZMO_NAMES[gizmo_mode]
		Tool.GEOMETRY, Tool.SELECT_GEOMETRY:
			return "%d points (LMB place on the ground / drag, RMB remove, wheel: drag distance %.0f, Backspace clears): Enter %s" % [
				geo_points.size(), geo_distance, "builds the solid, Shift+Enter cuts it out" if tool == Tool.GEOMETRY else "selects the ground inside"]
	return ""

## Enter: places a transformed selection, or builds / selects with the
## geometry tool's points.
func _confirm(p_cut := false) -> void:
	if floating != null:
		if p_cut:
			# The floating shape's form taken out of the terrain where it is
			# (and the floating piece itself let go).
			terrain.carve_shape(floating.shape, floating.global_transform)
			floating.queue_free()
			floating = null
			_forget_floating_moves()
			gizmo_axis = -1
			terrain.set_stroke_held(false)
			terrain.end_stroke()
		else:
			_apply_floating()
	elif tool in [Tool.GEOMETRY, Tool.SELECT_GEOMETRY] and geo_preview != null:
		if tool == Tool.GEOMETRY:
			terrain.begin_stroke()
			if p_cut:
				terrain.carve_shape(geo_preview.shape, geo_preview.global_transform)
			else:
				terrain.stamp_shape(geo_preview.shape, geo_preview.global_transform, _current_material(), false)
			terrain.end_stroke()
		else:
			terrain.select_inside_shape(geo_preview.shape, geo_preview.global_transform, true)
		geo_points.clear()
		_rebuild_geometry()

## What Draw builds with: the block, or the paint colour.
func _current_material() -> int:
	return block if block < material_names.size() else SculptTerrain.color_to_material(paint_color)

# --- Transform ----------------------------------------------------------------

## Lifts the selection out of the terrain as `floating` (one undo step with
## placing it again).
func _lift_selection() -> void:
	if floating != null or not terrain.has_selection():
		return
	terrain.set_stroke_held(false)
	terrain.end_stroke()
	_record_history(true)
	lift_sel_state = sel_state
	terrain.begin_stroke()
	terrain.set_stroke_held(true)
	var shape: DensityShape = terrain.selection_to_shape(true)
	terrain.clear_selection()
	_make_floating(shape, terrain.get_selection_center())

func _make_floating(p_shape: DensityShape, p_position: Vector3) -> void:
	floating = DensityBody3D.new()
	floating.shape = p_shape
	floating.drawn = true
	floating.freeze = true
	floating.collide_with_bodies = false
	floating.pickable = false
	camera.get_parent().add_child(floating)
	floating.global_position = p_position

## Puts the floating selection into the terrain where it is now (selected).
func _apply_floating() -> void:
	if floating == null:
		return
	# On whole voxels (and square turns, whole sizes, when near them), so it
	# goes back point for point, as it was copied.
	terrain.stamp_shape(floating.shape, _snapped_transform(floating), -1, true)
	floating.queue_free()
	floating = null
	_forget_floating_moves()
	gizmo_axis = -1
	terrain.set_stroke_held(false)
	terrain.end_stroke()

## Ctrl+C: the selected ground, or else the selected objects and creatures
## (or, with nothing selected, the one under the crosshair).
func _copy_selection() -> void:
	_update_body_selection()
	if terrain.has_selection():
		clipboard = terrain.selection_to_shape(false)
		clipboard_center = terrain.get_selection_center()
		clipboard_bodies = []
		return
	var bodies: Array = selected_bodies.duplicate()
	if bodies.is_empty():
		var aimed := DensityBody3D.raycast_bodies(camera.global_position, aim_dir(), reach)
		if not aimed.is_empty() and not aimed.body is DensityCharacter3D:
			bodies = [aimed.body]
	var copied: Array = []
	var center := Vector3.ZERO
	for b in bodies:
		if is_instance_valid(b) and (b.shape != null or b.is_mesh_model()) and b != floating:
			copied.append(_body_copy(b))
			center += b.global_position
	if copied.is_empty():
		return
	center /= copied.size()
	var lift := 0.0  # half the biggest one's size: pasted that far up off the ground
	for c in copied:
		c.offset = c.position - center
		lift = maxf(lift, c.size * 0.5)
	clipboard_bodies = copied
	clipboard_lift = lift
	_notify("Copied %d object%s (Ctrl+V pastes at the crosshair)" % [copied.size(), "" if copied.size() == 1 else "s"])

## All a body needs to be made again (Ctrl+V): as it's saved.
func _body_copy(p_body: DensityBody3D) -> Dictionary:
	var c := {"position": p_body.global_position, "basis": p_body.global_basis, "frozen": p_body.freeze,
			"pose": p_body.get_part_pose()}
	c["size"] = p_body.get_bound_radius() * 2.0
	if p_body.scene_file_path != "":
		c["scene"] = p_body.scene_file_path
		c["own"] = creatures.own_entry(p_body)
	else:
		var entry: Dictionary = objects.entry_of(p_body)
		entry.velocity = Vector3.ZERO
		entry.spin = Vector3.ZERO
		entry.sleeping = false
		c["entry"] = entry
	return c

## Ctrl+V with objects copied: copies of them at the crosshair (laid out as
## they were), selected; one undo step takes them away again.
func _paste_bodies() -> void:
	var look := aim_dir()
	var hit = terrain.raycast(camera.global_position, look, reach)
	var at: Vector3 = (hit + Vector3.UP * (clipboard_lift + 1.0)) if hit != null else camera.global_position + look * maxf(30.0, clipboard_lift * 3.0)
	_clear_body_selection()
	terrain.clear_selection()
	var made: Array = []
	for c in clipboard_bodies:
		var body: DensityBody3D = null
		var position: Vector3 = at + c.offset
		if c.has("scene"):
			var scene := load(c.scene) as PackedScene
			if scene == null:
				continue
			body = creatures.spawn(scene, position)
			creatures.restore_own(body, c.own)
		else:
			body = objects.restore(c.entry, position)
		if body == null:
			continue
		body.global_transform = Transform3D(c.basis, position)
		body.freeze = c.frozen
		body.set_part_pose(c.pose)
		body.linear_velocity = Vector3.ZERO
		body.angular_velocity = Vector3.ZERO
		body.sleeping = false
		made.append({"body": body, "parent": body.get_parent()})
		_select_body(body, true)
	if not made.is_empty():
		_push_history({"pasted": made})
		_notify("Pasted %d object%s" % [made.size(), "" if made.size() == 1 else "s"])

## A copy of the clipboard where it was copied from, floating, to transform
## (objects copied: _paste_bodies()).
func _paste() -> void:
	if not clipboard_bodies.is_empty():
		_paste_bodies()
		return
	if clipboard == null:
		return
	_apply_floating()
	terrain.set_stroke_held(false)
	terrain.end_stroke()
	_record_history(true)
	lift_sel_state = sel_state
	terrain.clear_selection()
	terrain.begin_stroke()
	terrain.set_stroke_held(true)
	_make_floating(clipboard.duplicate_shape(), clipboard_center)
	_end_drag()
	tool = Tool.TRANSFORM

## The gizmo's handles: an axis each (rings when rotating), scaled to stay
## the same size on screen, along the world's axes (the body's own when
## scaling).
func _update_gizmo() -> void:
	if gizmo_handles.is_empty():
		for i in 3:
			var handle := MeshInstance3D.new()
			handle.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
			var material := StandardMaterial3D.new()
			material.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
			material.no_depth_test = true  # always visible, through the piece
			material.render_priority = 1
			handle.material_override = material
			brush_preview.get_parent().add_child(handle)
			gizmo_handles.append(handle)
	var target := _gizmo_target()
	var show := target != null
	for i in 3:
		gizmo_handles[i].visible = show
	if not show:
		gizmo_axis = -1
		return
	var origin := target.global_position
	var length := _gizmo_length()
	var axes := _gizmo_axes()
	if gizmo_axis < 0:
		gizmo_hover = _gizmo_pick()
	for i in 3:
		var handle := gizmo_handles[i]
		var color := [Color(1, 0.25, 0.25), Color(0.3, 1, 0.3), Color(0.35, 0.5, 1)][i] as Color
		if i == gizmo_axis or (gizmo_axis < 0 and i == gizmo_hover):
			color = Color(1, 0.9, 0.2)
		(handle.material_override as StandardMaterial3D).albedo_color = color
		if gizmo_mode == Gizmo.ROTATE:
			if not handle.mesh is TorusMesh:
				var torus := TorusMesh.new()
				torus.rings = 32
				torus.ring_segments = 6
				handle.mesh = torus
			(handle.mesh as TorusMesh).inner_radius = length * 0.94
			(handle.mesh as TorusMesh).outer_radius = length
			handle.global_transform = Transform3D(_basis_along(axes[i]), origin)
		else:
			if not handle.mesh is CylinderMesh:
				var line := CylinderMesh.new()
				line.radial_segments = 6
				line.rings = 1
				handle.mesh = line
			var mesh := handle.mesh as CylinderMesh
			mesh.height = length
			mesh.top_radius = length * (0.08 if gizmo_mode == Gizmo.SCALE else 0.03)  # a block end for scale
			mesh.bottom_radius = length * 0.03
			handle.global_transform = Transform3D(_basis_along(axes[i]), origin + axes[i] * length * 0.5)
	# Dragging.
	if gizmo_axis >= 0:
		if not _button(MOUSE_BUTTON_LEFT):
			gizmo_axis = -1
			if target == floating and not floating.global_transform.is_equal_approx(gizmo_start):
				_push_history({"floating": floating, "before": gizmo_start, "after": floating.global_transform})
			elif target == gizmo_body:
				_end_body_drag()
		else:
			_gizmo_drag()

## What the gizmo moves: the transform tool's floating piece, or the
## object clicked with it.
func _gizmo_target() -> Node3D:
	if tool != Tool.TRANSFORM:
		return null
	if floating != null:
		return floating
	if gizmo_body != null and (not is_instance_valid(gizmo_body) or not gizmo_body.is_inside_tree()):
		gizmo_body = null
	return gizmo_body

## Transform, left click: a handle of what the gizmo has, or an object
## (which it takes, dragged freely from there), or nothing (lets it go).
func _transform_press() -> void:
	if floating != null:
		_gizmo_press()
		return
	if _gizmo_target() != null and _gizmo_pick() >= 0:
		_gizmo_press()
		return
	var aimed := DensityBody3D.raycast_bodies(camera.global_position, aim_dir(), reach)
	var body: DensityBody3D = aimed.get("body") as DensityBody3D if not aimed.is_empty() else null
	if body == null or not body.pickable or body is DensityCharacter3D or body.has_meta("net_avatar"):
		_drop_gizmo_body()
		return
	_set_gizmo_body(body)
	_gizmo_press()

func _set_gizmo_body(p_body: DensityBody3D) -> void:
	if p_body == gizmo_body:
		return
	_drop_gizmo_body()
	gizmo_body = p_body
	p_body.highlighted = true

func _drop_gizmo_body() -> void:
	if gizmo_body == null:
		return
	if is_instance_valid(gizmo_body):
		if gizmo_axis >= 0:
			_end_body_drag()
		gizmo_body.highlighted = gizmo_body in selected_bodies
	gizmo_body = null
	gizmo_axis = -1

## A drag of gizmo_body ended: let go where it is (one undo step).
func _end_body_drag() -> void:
	gizmo_axis = -1
	if not is_instance_valid(gizmo_body):
		return
	gizmo_body.freeze = gizmo_body_frozen
	gizmo_body.linear_velocity = Vector3.ZERO
	gizmo_body.angular_velocity = Vector3.ZERO
	gizmo_body.sleeping = false
	if not gizmo_body.global_transform.is_equal_approx(gizmo_start):
		_push_history({"moved": gizmo_body, "before": gizmo_start, "after": gizmo_body.global_transform})

func _gizmo_length() -> float:
	return maxf(camera.global_position.distance_to(_gizmo_target().global_position) * 0.18, 2.0)

func _gizmo_axes() -> Array[Vector3]:
	if gizmo_mode == Gizmo.SCALE:
		var b := _gizmo_target().global_basis
		return [b.x.normalized(), b.y.normalized(), b.z.normalized()]
	# A creature: along where it faces (red: forward, green: its up, tilted
	# with its facing), so it turns about its own axes.
	var body := _gizmo_target() as DensityBody3D
	if body != null and body == gizmo_body and body.has_method("_forward"):
		var up: Vector3 = body.call("_up") if body.has_method("_up") else body.global_basis.y.normalized()
		var forward: Vector3 = body.call("_forward")
		forward = (forward - up * forward.dot(up)).normalized()
		if up.is_finite() and forward.is_finite() and forward.length_squared() > 0.5:
			return [forward, up, forward.cross(up)]
	return [Vector3.RIGHT, Vector3.UP, Vector3.BACK]

## The handle under the crosshair, or -1.
func _gizmo_pick() -> int:
	var from := camera.global_position
	var dir := aim_dir()
	if _gizmo_target() == null:
		return -1
	var origin := _gizmo_target().global_position
	var length := _gizmo_length()
	var axes := _gizmo_axes()
	var best := -1
	var best_distance := length * 0.12
	for i in 3:
		var miss: float
		if gizmo_mode == Gizmo.ROTATE:
			# The ring: where the ray meets its plane, how far from the circle.
			var hit = Plane(axes[i], origin).intersects_ray(from, dir)
			if hit == null:
				continue
			miss = absf((hit as Vector3).distance_to(origin) - length * 0.97)
		else:
			var s := _line_param(origin, axes[i], from, dir)
			s = clampf(s, 0.0, length)
			var point := origin + axes[i] * s
			miss = (point - from).cross(dir).length()  # distance from the ray
		if miss < best_distance:
			best_distance = miss
			best = i
	return best

## Where along the line p_origin + p_axis * s the ray comes closest: s.
func _line_param(p_origin: Vector3, p_axis: Vector3, p_from: Vector3, p_dir: Vector3) -> float:
	var w := p_origin - p_from
	var b := p_axis.dot(p_dir)
	var denominator := 1.0 - b * b
	if denominator < 1e-6:
		return 0.0
	return (b * p_dir.dot(w) - p_axis.dot(w)) / denominator

func _gizmo_press() -> void:
	var target := _gizmo_target()
	if target == null:
		return
	if target == gizmo_body and gizmo_mode == Gizmo.SCALE:
		_notify("Objects move and turn (T switches); scaling is for a lifted selection")
		return
	gizmo_axis = _gizmo_pick()
	if gizmo_axis < 0:
		gizmo_axis = 3  # free: in the plane facing the camera
	gizmo_start = target.global_transform
	if target == gizmo_body:
		network.use(gizmo_body)  # (multiplayer: moved here, so simulated here)
		gizmo_body_frozen = gizmo_body.freeze
		gizmo_body.freeze = true
	var from := camera.global_position
	var dir := aim_dir()
	var origin := target.global_position
	var axes := _gizmo_axes()
	if gizmo_axis == 3 or gizmo_mode == Gizmo.ROTATE:
		gizmo_plane_normal = dir if gizmo_axis == 3 else axes[gizmo_axis]
		var hit = Plane(gizmo_plane_normal, origin).intersects_ray(from, dir)
		if hit == null:
			# Facing the plane edge on: use the plane facing the camera.
			gizmo_plane_normal = dir
			hit = Plane(dir, origin).intersects_ray(from, dir)
		gizmo_start_hit = hit if hit != null else origin
	else:
		gizmo_start_param = _line_param(origin, axes[gizmo_axis], from, dir)

func _gizmo_drag() -> void:
	var floating := _gizmo_target()
	var from := camera.global_position
	var dir := aim_dir()
	var origin := gizmo_start.origin
	var axes := _gizmo_axes()
	if gizmo_mode == Gizmo.SCALE:
		axes = [gizmo_start.basis.x.normalized(), gizmo_start.basis.y.normalized(), gizmo_start.basis.z.normalized()]
	if gizmo_axis == 3 or gizmo_mode == Gizmo.ROTATE:
		var hit = Plane(gizmo_plane_normal, origin).intersects_ray(from, dir)
		if hit == null:
			return
		var p: Vector3 = hit
		match gizmo_mode:
			Gizmo.MOVE:
				floating.global_position = origin + (p - gizmo_start_hit)
			Gizmo.ROTATE:
				var a := gizmo_start_hit - origin
				var b := p - origin
				if a.length() > 0.01 and b.length() > 0.01:
					var angle := a.signed_angle_to(b, gizmo_plane_normal)
					floating.global_transform = Transform3D(Basis(gizmo_plane_normal, angle) * gizmo_start.basis, origin)
			Gizmo.SCALE:
				# Free: all axes together, by how far from the middle.
				var ratio := p.distance_to(origin) / maxf(gizmo_start_hit.distance_to(origin), 0.01)
				floating.global_transform = Transform3D(gizmo_start.basis.scaled(Vector3.ONE * clampf(ratio, 0.05, 20.0)), origin)
		return
	var s := _line_param(origin, axes[gizmo_axis], from, dir)
	match gizmo_mode:
		Gizmo.MOVE:
			floating.global_position = origin + axes[gizmo_axis] * (s - gizmo_start_param)
		Gizmo.SCALE:
			var factor := clampf(s / gizmo_start_param, 0.05, 20.0) if absf(gizmo_start_param) > 0.01 else 1.0
			var v := Vector3.ONE
			v[gizmo_axis] = factor
			floating.global_transform = Transform3D(gizmo_start.basis * Basis.from_scale(v), origin)

# --- Extrude ------------------------------------------------------------------

## Extrude (8): press on the selection and drag; the selection sweeps out
## along the surface's normal where you pressed (or in, dragging back), as
## far as the crosshair's ray comes nearest that line. Only the selection
## within the brush's radius moves, fading out towards its edge, like a
## grab; hold Shift when pressing to move all of it.
func _extrude(p_hit, p_held: bool) -> void:
	if tool != Tool.EXTRUDE or not p_held:
		if extruding:
			terrain.end_extrude()
			extruding = false
		return
	var from := camera.global_position
	var dir := aim_dir()
	if not extruding:
		if p_hit == null or target_body != null:
			return
		if terrain.has_selection():
			if not terrain.begin_extrude():
				return
			extrude_whole = _shift_held()
		else:
			# Nothing selected: the surface under the brush.
			if not terrain.begin_extrude_at(p_hit, brush_radius):
				return
			extrude_whole = false
		extruding = true
		extrude_origin = p_hit
		extrude_dir = terrain.get_normal(p_hit, maxf(2.0, brush_radius * 0.5))
		extrude_last = -1.0
	# Out along the normal, or (dragging back) in. (Each change rewrites the
	# whole sweep: not for every tenth of a voxel on a big brush.)
	var distance := _line_param(extrude_origin, extrude_dir, from, dir)
	if absf(distance - extrude_last) > maxf(0.1, brush_radius / 96.0):
		extrude_last = distance
		terrain.extrude(extrude_dir, distance, extrude_origin, 0.0 if extrude_whole else brush_radius, strength_fraction())

## The brush's strength as 0..1 (0.5 to 64, evenly in doublings): how rigid
## Extrude's pull is, how hard Paint's edge is.
func strength_fraction() -> float:
	return clampf(log(brush_strength / 0.5) / log(128.0), 0.0, 1.0)

## Paint's hardness (full strength inside this much of the radius): the
## brush's strength.
func _paint_hardness() -> float:
	return minf(strength_fraction(), 0.98)

# --- Geometry -----------------------------------------------------------------

func _geometry_click(p_left: bool) -> void:
	var aimed := _aimed_geo_point()
	if p_left:
		if aimed >= 0:
			geo_drag = aimed
			geo_drag_distance = camera.global_position.distance_to(geo_points[aimed])
		else:
			geo_points.append(_geo_place())
			_rebuild_geometry()
	elif aimed >= 0:
		geo_points.remove_at(aimed)
		_rebuild_geometry()

## The placed point under the crosshair (a little generous), or -1.
func _aimed_geo_point() -> int:
	var from := camera.global_position
	var dir := aim_dir()
	var best := -1
	var best_angle := 0.03  # radians
	for i in geo_points.size():
		var to := geo_points[i] - from
		var angle := dir.angle_to(to)
		var size := maxf(1.2 / maxf(to.length(), 0.1), 0.015)  # the marker's angular size
		if angle < maxf(best_angle, size) and (best < 0 or angle < best_angle):
			best_angle = angle
			best = i
	return best

func _update_geometry() -> void:
	var on := tool in [Tool.GEOMETRY, Tool.SELECT_GEOMETRY]
	if geo_cursor == null:
		geo_cursor = _geo_marker(Color(1, 1, 1, 0.6))
	geo_cursor.visible = on and geo_drag < 0
	geo_cursor.global_position = _geo_place()
	for m in geo_markers:
		m.visible = on
	if geo_preview != null:
		geo_preview.visible = on
	if geo_drag >= 0:
		if not on or not _button(MOUSE_BUTTON_LEFT) or geo_drag >= geo_points.size():
			geo_drag = -1
		else:
			var to := camera.global_position + aim_dir() * geo_drag_distance
			if to.distance_to(geo_points[geo_drag]) > 0.05:
				geo_points[geo_drag] = to
				_rebuild_geometry()
	for i in geo_markers.size():
		if i < geo_points.size():
			geo_markers[i].global_position = geo_points[i]

func _geo_marker(p_color: Color) -> MeshInstance3D:
	var marker := MeshInstance3D.new()
	var sphere := SphereMesh.new()
	sphere.radius = 0.8
	sphere.height = 1.6
	sphere.radial_segments = 10
	sphere.rings = 5
	marker.mesh = sphere
	var material := StandardMaterial3D.new()
	material.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	material.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	material.no_depth_test = true
	material.albedo_color = p_color
	marker.material_override = material
	marker.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	brush_preview.get_parent().add_child(marker)
	return marker

## Markers for the points, and the solid round them as a preview body.
func _rebuild_geometry() -> void:
	while geo_markers.size() < geo_points.size():
		geo_markers.append(_geo_marker(Color(1, 0.85, 0.2)))
	while geo_markers.size() > geo_points.size():
		geo_markers.pop_back().queue_free()
	if geo_points.is_empty():
		if geo_preview != null:
			geo_preview.queue_free()
			geo_preview = null
		return
	if geo_preview == null:
		geo_preview = DensityBody3D.new()
		geo_preview.drawn = true
		geo_preview.freeze = true
		geo_preview.collide_with_bodies = false
		geo_preview.pickable = false
		camera.get_parent().add_child(geo_preview)
	# Selecting previews in a plain colour; building, in what it'll be made of.
	var material := _current_material() if tool == Tool.GEOMETRY else SculptTerrain.color_to_material(Color(0.3, 0.8, 1.0))
	geo_preview.global_transform = Transform3D.IDENTITY  # the hull is in world space
	geo_preview.shape = DensityShape.make_hull(PackedVector3Array(geo_points), material)

## Where a new geometry point goes: on the ground under the crosshair, or
## geo_distance ahead if there's none.
func _geo_place() -> Vector3:
	var look := aim_dir()
	var hit = terrain.raycast(camera.global_position, look, reach)
	return hit if hit != null else camera.global_position + look * geo_distance

## Shift + click with the snake hook: a straight tendril from where the last
## one ended to the ground under the crosshair (or as far ahead), and the
## next starts there.
func _snake_line() -> void:
	var look := aim_dir()
	var hit = terrain.raycast(camera.global_position, look, reach)
	var from: Vector3 = snake_last
	var to: Vector3 = hit if hit != null else camera.global_position + look * camera.global_position.distance_to(from)
	capture_click = true  # this click doesn't start a drag
	terrain.begin_stroke()
	dragging = true
	drag_body = null
	drag_start = from
	drag_copies = _symmetry_copies()
	for i in 64:
		if drag_start.distance_to(to) < 0.05:
			break
		_drag(to)
	dragging = false
	terrain.end_stroke()
	snake_last = to

## Ctrl+Shift+O: a saved shape (an export, a frog's...) pasted in front of
## you to place (Enter) or cut out (Shift+Enter) with the transform tool.
func _import_to_paste() -> void:
	_open_file_dialog(FileDialog.FILE_MODE_OPEN_FILE, func(path: String) -> void:
		var shape := load(path) as DensityShape
		if shape == null:
			push_error("%s isn't a density shape" % path)
			return
		clipboard = shape
		clipboard_bodies = []
		var look := aim_dir()
		var hit = terrain.raycast(camera.global_position, look, reach)
		clipboard_center = hit if hit != null else camera.global_position + look * 30.0
		_paste())

# --- Box ----------------------------------------------------------------------

## LMB: the first corner, where the crosshair meets the ground. (Select
## box: RMB too, taking away from the selection.)
func _box_press(p_left: bool) -> void:
	if tool == Tool.SELECT_BOX:
		if box_dragging:
			box_dragging = false  # (the other button: give up)
			return
		box_select_add = p_left
	elif not p_left:
		box_dragging = false  # (RMB: give up)
		return
	var hit = terrain.raycast(camera.global_position, aim_dir(), reach)
	box_a = hit if hit != null else camera.global_position + aim_dir() * geo_distance
	box_distance = -1.0
	box_dragging = true

## Where the far corner is: on the ground under the crosshair, or (once the
## wheel has moved it) that far along it.
func _box_far_corner() -> Vector3:
	var from := camera.global_position
	var look := aim_dir()
	if box_distance < 0.0:
		var hit = terrain.raycast(from, look, reach)
		return hit if hit != null else from + look * from.distance_to(box_a)
	return from + look * box_distance

## The box's lowest and highest corners, on whole voxels, at least one thick.
func _box_bounds() -> AABB:
	var b := _box_far_corner()
	var lo := box_a.min(b).round()
	var hi := box_a.max(b).round()
	for a in 3:
		if hi[a] - lo[a] < 1.0:
			hi[a] = lo[a] + 1.0
	return AABB(lo, hi - lo)

func _box_size() -> Vector3i:
	return Vector3i(_box_bounds().size)

func _box_corners() -> PackedVector3Array:
	var box := _box_bounds()
	var corners := PackedVector3Array()
	for i in 8:
		corners.append(box.get_endpoint(i))
	return corners

## The shape tool's box: [its placement (turned, at its middle), its size
## along its own axes]. The two corners are taken into the turned frame; a
## side with no length (dragged flat) is as long as the shorter of the
## others, standing out of the ground on the side the ground faces.
func _shape_placement() -> Array:
	var basis := Basis.from_euler(shape_rotation * (PI / 180.0))
	var to_local := basis.inverse()
	var a := to_local * box_a
	var b := to_local * _box_far_corner()
	var lo := a.min(b)
	var hi := a.max(b)
	var size := hi - lo
	var middle := (lo + hi) * 0.5
	var longest := maxf(size.x, maxf(size.y, size.z))
	for axis in 3:
		if size[axis] < 2.0:
			var others := []
			for k in 3:
				if k != axis and size[k] >= 2.0:
					others.append(size[k])
			var length: float = others.min() if not others.is_empty() else maxf(longest, 4.0)
			var out := (to_local * terrain.get_normal(box_a, 2.0))[axis]
			middle[axis] += (length * 0.5 - 0.5) * (1.0 if out >= 0.0 else -1.0)
			size[axis] = length
	return [Transform3D(basis, basis * middle), size]

func _shape_thickness() -> float:
	return shape_thickness if shape_hollow else 0.0

## The shape's placement under each symmetry copy (the shape's own first),
## leaving out copies that land on an earlier one. A mirror copy turns the
## frame inside out: its own x is flipped back, so it's a plain turn (every
## shape kind is the same either side of its x: the mirror image is itself).
func _shape_copy_placements(p_place: Transform3D) -> Array[Transform3D]:
	var copies := _symmetry_copies()
	var out: Array[Transform3D] = []
	for i in _distinct_copies(copies, p_place.origin):
		var t: Transform3D = copies[i] * p_place
		if t.basis.determinant() < 0.0:
			t.basis.x = -t.basis.x
		out.append(t)
	return out

func _apply_box(p_cut: bool) -> void:
	var placed := _shape_placement()
	terrain.begin_stroke()  # (one undo step, copies and all)
	for place in _shape_copy_placements(placed[0]):
		terrain.stamp_primitive(shape_kind, place, placed[1], _shape_thickness(), _current_material(), p_cut)
	terrain.end_stroke()

func _free_shape_copy_previews() -> void:
	for b in shape_copy_previews:
		if is_instance_valid(b):
			b.queue_free()
	shape_copy_previews.clear()

## Select box, let go: the ground inside the box selected (p_add) or not
## any more. Bodies whose middles are inside are selected instead when no
## ground is (the two aren't selected together).
func _apply_box_select(p_add: bool) -> void:
	var box := _box_bounds()
	var shape := DensityShape.make_hull(_box_corners(), 0)
	var before := terrain.get_selected_count()
	terrain.select_inside_shape(shape, Transform3D.IDENTITY, p_add)
	if not p_add:
		for b in selected_bodies.duplicate():
			if is_instance_valid(b) and box.has_point(b.global_position):
				_select_body(b, false)
		return
	if terrain.get_selected_count() > before:
		_clear_body_selection()
		return
	for b in camera.get_parent().get_children():
		if b is DensityBody3D and not b is DensityCharacter3D and b != box_preview and b.pickable and box.has_point(b.global_position):
			_select_body(b, true)

## While dragging a box: it's previewed as a body (rebuilt when it
## changes), and built (or cut out) when the button is let go.
func _update_box() -> void:
	if box_dragging and (not tool in [Tool.SHAPE, Tool.SELECT_BOX] or not _captured()):
		box_dragging = false
	var box_button := MOUSE_BUTTON_LEFT if tool != Tool.SELECT_BOX or box_select_add else MOUSE_BUTTON_RIGHT
	if box_dragging and not _button(box_button):
		box_dragging = false
		if tool == Tool.SELECT_BOX:
			_apply_box_select(box_select_add)
		else:
			_apply_box(_shift_held())
	if not box_dragging:
		if box_preview != null:
			box_preview.queue_free()
			box_preview = null
			box_shown = PackedVector3Array()
			shape_shown = ""
		_free_shape_copy_previews()
		return
	var corners := _box_corners()
	# (Select box: shown as a selection would be, or red taking away.)
	var cut := _shift_held() if tool == Tool.SHAPE else not box_select_add
	if tool == Tool.SHAPE:
		_update_shape_preview(cut)
		return
	var changed := corners.size() != box_shown.size() or cut != box_preview_cut
	for i in mini(corners.size(), box_shown.size()):
		changed = changed or corners[i].distance_to(box_shown[i]) > 0.05
	if not changed:
		return
	box_shown = corners
	box_preview_cut = cut
	if box_preview == null:
		box_preview = DensityBody3D.new()
		box_preview.drawn = true
		box_preview.freeze = true
		box_preview.collide_with_bodies = false
		box_preview.pickable = false
		camera.get_parent().add_child(box_preview)
		box_preview.global_transform = Transform3D.IDENTITY  # the hull is in world space
	# A cut previews in red; a box in what it'll be made of.
	var material := SculptTerrain.color_to_material(Color(0.95, 0.25, 0.2)) if cut else _current_material()
	if tool == Tool.SELECT_BOX and not cut:
		material = SculptTerrain.color_to_material(Color(0.3, 0.7, 1.0))
	box_preview.shape = DensityShape.make_hull(corners, material)

## The shape tool's preview: the shape itself, placed (made again when the
## box, the settings or Shift change).
func _update_shape_preview(p_cut: bool) -> void:
	var placed := _shape_placement()
	var place: Transform3D = placed[0]
	var size: Vector3 = placed[1]
	var places := _shape_copy_placements(place)
	var key := "%s|%s|%d|%.2f|%s|%d" % [place.origin.snapped(Vector3.ONE * 0.1), size.snapped(Vector3.ONE * 0.1), shape_kind, _shape_thickness(), shape_rotation, int(p_cut) * 1000 + _current_material()]
	for t in places:  # (symmetry changing moves the copies)
		key += "|%s" % t.origin.snapped(Vector3.ONE * 0.1)
	if key == shape_shown:
		return
	shape_shown = key
	if box_preview == null:
		box_preview = DensityBody3D.new()
		box_preview.drawn = true
		box_preview.freeze = true
		box_preview.collide_with_bodies = false
		box_preview.pickable = false
		camera.get_parent().add_child(box_preview)
	var material := SculptTerrain.color_to_material(Color(0.95, 0.25, 0.2)) if p_cut else _current_material()
	box_preview.shape = DensityShape.make_primitive(shape_kind, size, _shape_thickness(), material)
	box_preview.global_transform = place
	# The symmetry copies, the same shape where each puts it.
	while shape_copy_previews.size() < places.size() - 1:
		var b := DensityBody3D.new()
		b.drawn = true
		b.freeze = true
		b.collide_with_bodies = false
		b.pickable = false
		camera.get_parent().add_child(b)
		shape_copy_previews.append(b)
	while shape_copy_previews.size() > places.size() - 1:
		shape_copy_previews.pop_back().queue_free()
	for i in shape_copy_previews.size():
		shape_copy_previews[i].shape = box_preview.shape
		shape_copy_previews[i].global_transform = places[i + 1]
