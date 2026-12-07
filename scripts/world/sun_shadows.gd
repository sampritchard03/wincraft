extends Node
## Sun shadows from two shadow maps instead of a ray to the sun from every
## pixel of every frame (which was about a quarter of the frame on a laptop
## GPU).
##
## Each map is a square of the plane facing the sun, centred near the
## camera: terrain_sun_map.gdshader marches one ray per texel from above it
## along the light, and stores how far it got before meeting the ground. The
## terrain shader then needs only four texel reads a pixel
## (terrain_shadow.gdshaderinc, sun_map_shadow()). Map 0 is small and sharp
## (NEAR_EXTENT voxels across), map 1 wide and coarse, reaching past where
## shadows fade out (terrain.gdshader: 300 to 700 voxels).
##
## A map is drawn again only when the camera has moved a snap step from its
## centre (the steps are whole texels, so shadows don't crawl as it moves) or
## the terrain changed (SculptTerrain.get_edit_serial(); at most every
## EDIT_DELAY). Each map has two buffers: the terrain shader reads one while
## the other is drawn, STRIPS frames for a whole map (a whole map in one
## frame was a ~14 ms hitch on a laptop GPU), and then they swap. One map is
## drawn at a time.
##
## A moving sun (day and night: day_cycle.gd, request_sun()): once it has
## turned SUN_STEP from the maps' direction, both maps are drawn again for
## the new one, and only then do both maps and the direction they're looked
## up along (sun_map_dir) switch together. The light itself (sun_direction)
## moves smoothly on its own.

const SIZE := 512  # texels a side
const STRIPS := 4  # frames to draw one map
const NEAR_EXTENT := 256.0  # voxels across (0.5 a texel)
const FAR_EXTENT := 1536.0  # (3 a texel)
const NEAR_STEP := 32.0  # the camera moves this far from the centre: draw again
const FAR_STEP := 192.0
## How far above the camera (towards the sun) each map's rays start; they
## go twice that: occluders and receivers within that band count.
const NEAR_HEIGHT := 300.0
const FAR_HEIGHT := 800.0
const EDIT_DELAY := [0.1, 1.0]  # seconds between redraws for edits (near, far)
## Steps a texel's ray may take (near, far): the far map's rays go 1600
## voxels, much of it through the fine levels near the camera.
const MAX_STEPS := [200, 480]

var terrain: SculptTerrain
var terrain_material: ShaderMaterial
var sun := Vector3.UP
var right := Vector3.RIGHT
var up := Vector3.FORWARD

class Cascade:
	var viewports: Array[SubViewport] = []  # two buffers
	var materials: Array[ShaderMaterial] = []
	var front := -1  # the buffer the terrain reads (-1: none yet)
	var extent: float
	var step: float
	var height: float
	var centre := Vector3.INF  # of the map being drawn, or last drawn
	var serial := -1  # the terrain's edit serial it was drawn from
	var started_at := -100.0
	var strip := -1  # the next strip of the back buffer to draw (-1: idle)

var cascades: Array[Cascade] = []
## The sun turns this far (radians) before the maps are drawn for it again.
const SUN_STEP := 0.004
var _pending_sun := Vector3.ZERO  # where the sun is now (ZERO: where the maps are)
var _sun_job := -1  # the map being drawn for a new sun (0, 1), or -1

func _init(p_terrain: SculptTerrain) -> void:
	name = "SunShadows"
	terrain = p_terrain
	terrain_material = terrain.material

func _ready() -> void:
	_set_basis((terrain_material.get_shader_parameter("sun_direction") as Vector3).normalized())
	var shader: Shader = load("res://shaders/terrain_sun_map.gdshader")
	var extra: Array = []
	for i in 2:
		var c := Cascade.new()
		c.extent = NEAR_EXTENT if i == 0 else FAR_EXTENT
		c.step = NEAR_STEP if i == 0 else FAR_STEP
		c.height = NEAR_HEIGHT if i == 0 else FAR_HEIGHT
		for b in 2:
			var view := SubViewport.new()
			view.name = "SunMap%d%s" % [i, "ab"[b]]
			view.size = Vector2i(SIZE, SIZE)
			view.disable_3d = true
			# 8 bits a channel, the depth split over two, and where a sky
			# ceiling lets the light in again in blue and alpha
			# (terrain_sun_map.gdshader: transparent, so alpha is kept).
			view.use_hdr_2d = false
			view.transparent_bg = true
			view.render_target_clear_mode = SubViewport.CLEAR_MODE_NEVER  # strips keep the rest
			view.render_target_update_mode = SubViewport.UPDATE_DISABLED
			var rect := ColorRect.new()
			rect.size = Vector2(SIZE, SIZE)
			var material := ShaderMaterial.new()
			material.shader = shader
			material.set_shader_parameter("map_right", right)
			material.set_shader_parameter("map_up", up)
			material.set_shader_parameter("sun_dir", sun)
			material.set_shader_parameter("map_extent", c.extent)
			material.set_shader_parameter("map_depth", c.height * 2.0)
			material.set_shader_parameter("max_steps", MAX_STEPS[i])
			rect.material = material
			view.add_child(rect)
			add_child(view)
			c.viewports.append(view)
			c.materials.append(material)
			extra.append(material)
		cascades.append(c)
		terrain_material.set_shader_parameter("sun_map_extent%d" % i, c.extent)
		terrain_material.set_shader_parameter("sun_map_depth%d" % i, c.height * 2.0)
	terrain_material.set_shader_parameter("sun_map_right", right)
	terrain_material.set_shader_parameter("sun_map_up", up)
	terrain_material.set_shader_parameter("sun_map_dir", sun)
	terrain_material.set_shader_parameter("sun_map_size", float(SIZE))
	terrain_material.set_shader_parameter("sun_map_on", false)
	terrain.set_extra_materials(extra)  # they read the clipmap too

func _set_basis(p_sun: Vector3) -> void:
	sun = p_sun
	right = Vector3.UP.cross(sun).normalized() if absf(sun.y) < 0.99 else Vector3.RIGHT
	up = sun.cross(right).normalized()

## The buffer of c that isn't shown (the one drawn next).
func _back(c: Cascade) -> int:
	return 1 - c.front if c.front >= 0 else 0

## The sun has moved (towards it, normalized): the maps follow it in
## update(), and the terrain's sun direction with them.
func request_sun(p_sun: Vector3) -> void:
	_pending_sun = p_sun if p_sun.angle_to(sun) >= SUN_STEP else Vector3.ZERO

## The sun is here now, the maps (and the terrain's light) at once: for
## when update() isn't being called (sun shadows off), or a jump. The maps
## are drawn again when update() is next called.
func set_sun_now(p_sun: Vector3) -> void:
	_set_basis(p_sun)
	_pending_sun = Vector3.ZERO
	_sun_job = -1
	for c in cascades:
		c.front = -1
		c.strip = -1
		c.centre = Vector3.INF
		for m in c.materials:
			_set_map_basis(m)
	terrain_material.set_shader_parameter("sun_direction", sun)
	terrain_material.set_shader_parameter("sun_map_dir", sun)
	terrain_material.set_shader_parameter("sun_map_right", right)
	terrain_material.set_shader_parameter("sun_map_up", up)
	terrain_material.set_shader_parameter("sun_map_on", false)

func _set_map_basis(p_material: ShaderMaterial) -> void:
	p_material.set_shader_parameter("map_right", right)
	p_material.set_shader_parameter("map_up", up)
	p_material.set_shader_parameter("sun_dir", sun)

## Call each frame with the camera position (after the terrain's update_view).
func update(p_camera: Vector3) -> void:
	var now := Time.get_ticks_msec() / 1000.0
	var serial := terrain.get_edit_serial()
	for c in cascades:
		for view in c.viewports:
			view.render_target_update_mode = SubViewport.UPDATE_DISABLED
	if _sun_job >= 0:
		_step_sun_job()
		return
	if _pending_sun != Vector3.ZERO and cascades.all(func(c: Cascade) -> bool: return c.strip < 0):
		_start_sun_job(p_camera, now, serial)
		_step_sun_job()
		return
	# A map being drawn: its next strip, or (all drawn last frame) swap it in.
	for i in cascades.size():
		var c := cascades[i]
		if c.strip < 0:
			continue
		var back := _back(c)
		if c.strip >= STRIPS:
			c.front = back
			c.strip = -1
			terrain_material.set_shader_parameter("sun_map%d" % i, c.viewports[back].get_texture())
			terrain_material.set_shader_parameter("sun_map_origin%d" % i, c.centre + sun * c.height)
			terrain_material.set_shader_parameter("sun_map_on", cascades[0].front >= 0 and cascades[1].front >= 0)
			continue
		var material := c.materials[back]
		material.set_shader_parameter("band_lo", float(c.strip) / STRIPS)
		material.set_shader_parameter("band_hi", float(c.strip + 1) / STRIPS if c.strip + 1 < STRIPS else 2.0)
		c.viewports[back].render_target_update_mode = SubViewport.UPDATE_ONCE
		c.strip += 1
		return  # one strip a frame
	# Nothing being drawn: start the first map that needs it.
	for i in cascades.size():
		var c := cascades[i]
		var centre := _snapped_centre(p_camera, c.step)
		var moved := c.centre == Vector3.INF or (centre - c.centre).length() > 0.5
		var edited: bool = serial != c.serial and now - c.started_at >= EDIT_DELAY[i]
		if not (moved or edited):
			continue
		c.centre = centre
		c.serial = serial
		c.started_at = now
		c.strip = 0
		var back := _back(c)
		c.materials[back].set_shader_parameter("map_origin", centre + sun * c.height)
		return

## Both maps drawn again for the pending sun (one strip a frame, as
## always), then swapped in together with the terrain's sun direction.
func _start_sun_job(p_camera: Vector3, p_now: float, p_serial: int) -> void:
	_set_basis(_pending_sun)
	_pending_sun = Vector3.ZERO
	for c in cascades:
		for m in c.materials:
			_set_map_basis(m)
		c.centre = _snapped_centre(p_camera, c.step)
		c.serial = p_serial
		c.started_at = p_now
		c.materials[_back(c)].set_shader_parameter("map_origin", c.centre + sun * c.height)
	_sun_job = 0
	cascades[0].strip = 0

func _step_sun_job() -> void:
	var c := cascades[_sun_job]
	if c.strip >= STRIPS:
		c.strip = -1
		if _sun_job == 0:
			_sun_job = 1
			c = cascades[1]
			c.strip = 0
		else:
			_sun_job = -1
			for i in cascades.size():
				var d := cascades[i]
				d.front = _back(d)
				terrain_material.set_shader_parameter("sun_map%d" % i, d.viewports[d.front].get_texture())
				terrain_material.set_shader_parameter("sun_map_origin%d" % i, d.centre + sun * d.height)
			terrain_material.set_shader_parameter("sun_map_dir", sun)  # (the light's own moves on its own: day_cycle.gd)
			terrain_material.set_shader_parameter("sun_map_right", right)
			terrain_material.set_shader_parameter("sun_map_up", up)
			terrain_material.set_shader_parameter("sun_map_on", true)
			return
	var back := _back(c)
	var material := c.materials[back]
	material.set_shader_parameter("band_lo", float(c.strip) / STRIPS)
	material.set_shader_parameter("band_hi", float(c.strip + 1) / STRIPS if c.strip + 1 < STRIPS else 2.0)
	c.viewports[back].render_target_update_mode = SubViewport.UPDATE_ONCE
	c.strip += 1

## The camera's position on the sun's plane snapped to the step (a whole
## number of texels of either map), and along the sun to the same.
func _snapped_centre(p_camera: Vector3, p_step: float) -> Vector3:
	var a := snappedf(p_camera.dot(right), p_step)
	var b := snappedf(p_camera.dot(up), p_step)
	var c := snappedf(p_camera.dot(sun), p_step)
	return right * a + up * b + sun * c
