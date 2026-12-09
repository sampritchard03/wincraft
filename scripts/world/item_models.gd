extends Node
## Survival's tools as 3D models: each sculpted from the drawing it was
## crafted from (crafting.gd shape_of(): its cells, smoothed into one
## rounded piece, each part in the material drawn there, or the paint over
## it), thick or thin by what part of the tool a cell is (its head or its
## handle) and what kind of tool it is (THICKNESS): a hammer's head is a
## heavy block, a sword's blade a thin plate. A tool
## not drawn (the starting pickaxe) is its kind's best shape, stone on wood.
##
## Models are kept (by shape), and so are their icons for the inventory:
## each the model drawn small, at an angle, in a viewport of its own
## (ICON_SIZE). Till that's drawn, an icon is the flat drawing.
##
## A model is 1 unit a cell, centred on its middle, the drawing's up its y,
## its thickness along z; world.gd scales it (in hand: _update_held_view();
## dropped: material_drops.gd).
##
## An item whose kind has a "model" (survival_tools.gd: the queschig hoog's
## .glb) is that model instead, painted as its paint file has it
## (model_paint.gd), MODEL_CELLS cells across.
##
## A thing picked up and put in the inventory (carrying.gd: {"item":
## "thing"}) has its icon drawn from what it looked like (render_preview()),
## kept with it (its "icon", a PNG).

const Crafting := preload("res://scripts/world/crafting.gd")
const SurvivalTools := preload("res://scripts/world/survival_tools.gd")
const Entity := preload("res://scripts/objects/entities/entity.gd")
const ShapeBuilder := preload("res://scripts/objects/shape_builder.gd")

const ICON_SIZE := 64
## Each kind's [head, handle] thickness, in cells.
const THICKNESS := {"pickaxe": [1.0, 0.8], "shovel": [0.45, 0.8], "axe": [0.55, 0.8],
	"hammer": [2.2, 0.8], "sword": [0.35, 0.8], "trowel": [0.3, 0.8], "square_trowel": [0.3, 0.8],
	"chisel": [0.45, 0.8], "brush": [1.2, 0.7]}
const DEFAULT_THICKNESS := 0.8
## How light they are facing the light and facing away (the models are
## unshaded: this shades them), and their texture: TEXTURE_CELLS cells
## across a block's texture.
const FRONT := 1.0
const BOTTOM := 0.55
const TEXTURE_CELLS := 4
## The sculpted models (_build()): points a cell, empty points round it,
## and how round its rim is (cells).
const SAMPLES := 3
const PAD := 2
const ROUNDING := 0.18
const MIN_THICKNESS := 0.5  # (thinner: too thin to be seen)
## Where the light on them comes from (their own space: up, right, front).
const LIGHT := Vector3(0.35, 0.75, 0.56)
const GLOW_STICK_COLOR := Color(0.75, 1.0, 0.45)
const Placeholder := preload("res://scripts/objects/entities/placeholder_mesh.gd")
## A model item's size: as wide as a drawing this many cells across.
const MODEL_CELLS := 14.0

var world: Node  # world.gd
var _meshes := {}  # key -> ArrayMesh
var _icons := {}  # key -> ImageTexture
var _looks := {}  # [material, on_top] -> StandardMaterial3D
var _queue: Array = []  # {item, texture} or {node, texture, done} waiting to be drawn
var _drawing := false
var _viewport: SubViewport
var _pivot: MeshInstance3D
var _camera: Camera3D

func _init(p_world: Node) -> void:
	name = "ItemModels"
	world = p_world

func _ready() -> void:
	_viewport = SubViewport.new()
	_viewport.size = Vector2i(ICON_SIZE, ICON_SIZE)
	_viewport.transparent_bg = true
	_viewport.own_world_3d = true
	_viewport.msaa_3d = Viewport.MSAA_4X
	_viewport.render_target_update_mode = SubViewport.UPDATE_DISABLED
	add_child(_viewport)
	_pivot = MeshInstance3D.new()
	_viewport.add_child(_pivot)
	_camera = Camera3D.new()
	_camera.projection = Camera3D.PROJECTION_ORTHOGONAL
	_camera.position = Vector3(0, 0, 100)
	_camera.far = 300.0
	_viewport.add_child(_camera)
	_camera.current = true
	# (things put away are drawn lit: carrying.gd's pictures of ground)
	var light := DirectionalLight3D.new()
	light.rotation = Vector3(-0.9, 0.5, 0.0)
	_viewport.add_child(light)
	var environment := WorldEnvironment.new()
	environment.environment = Environment.new()
	environment.environment.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	environment.environment.ambient_light_color = Color(0.55, 0.55, 0.6)
	environment.environment.background_mode = Environment.BG_CLEAR_COLOR
	_viewport.add_child(environment)

## An item's shape (crafting.gd shape_of()): its own, or its kind's.
func shape_of(p_item: Dictionary) -> Dictionary:
	var shape = p_item.get("shape", null)
	if shape is Dictionary and not (shape as Dictionary).is_empty():
		return shape
	var names: PackedStringArray = world.material_names
	var head := maxi(names.find("stone"), 0)
	var handle := names.find("log")
	if handle < 0:
		handle = maxi(names.find("wood"), 0)
	return Crafting.template_shape(str(p_item.get("item", "")), head, handle)

func _key(p_item: Dictionary) -> String:
	if p_item.get("item", "") == "thing":
		return "thing:" + str(p_item.get("tid", ""))
	if SurvivalTools.STACKING.has(str(p_item.get("item", ""))):
		return str(p_item.item)  # (a stack: one model for any count)
	return str(p_item.get("item", "")) + ":" + str(hash(var_to_str(p_item.get("shape", null))))

## An item's model (null if it has none). p_on_top: drawn over everything
## (the one in hand, so the ground in front doesn't hide it).
func mesh(p_item: Dictionary, p_on_top := false) -> ArrayMesh:
	if not p_item.has("item"):
		return null
	if p_item.item == "thing":
		return null  # (things in hand aren't drawn)
	var key := _key(p_item) + (":top" if p_on_top else "")
	if not _meshes.has(key):
		var glb: String = (SurvivalTools.TOOLS.get(str(p_item.item), {}) as Dictionary).get("model", "")
		if p_item.item == "glow_stick":
			_meshes[key] = _glow_stick_mesh(p_on_top)
		elif p_item.item in ["night_worm", "starchild", "bird", "fish"]:
			_meshes[key] = _critter_mesh(str(p_item.item), p_on_top)
		elif p_on_top and glb == "":
			_meshes[key] = _drawn_on_top(mesh(p_item, false))  # (the same, drawn over everything)
		else:
			_meshes[key] = _model_mesh(glb, p_on_top) if glb != "" else _build(str(p_item.item), shape_of(p_item), p_on_top)
	return _meshes[key]


## A model item's mesh: its .glb's (the first mesh in it), painted as its
## paint file has it, MODEL_CELLS across, centred; drawn as entities are.
func _model_mesh(p_glb: String, p_on_top: bool) -> ArrayMesh:
	var scene := load(p_glb) as PackedScene
	if scene == null:
		return ArrayMesh.new()
	var root := scene.instantiate()
	var found := root.find_children("*", "MeshInstance3D", true, false)
	if found.is_empty() or not (found[0] as MeshInstance3D).mesh is ArrayMesh:
		root.free()
		return ArrayMesh.new()
	var instance: MeshInstance3D = found[0]
	var source: ArrayMesh = instance.mesh
	# Painted as it is (the paint goes by where its faces are), then sized.
	var sculpt := SculptMesh.new()
	sculpt.set_mesh(source)
	var paint = Entity.model_paint(p_glb)
	if paint != null and not paint.meshes.is_empty():
		var data = paint.meshes.get(String(instance.name), paint.meshes.values()[0])
		if data is Dictionary:
			sculpt.set_face_paint(data)
	sculpt.commit()
	root.free()
	var painted: ArrayMesh = sculpt.get_output_mesh()
	var box := painted.get_aabb()
	var k := MODEL_CELLS / maxf(box.get_longest_axis_size(), 1e-4)
	var centre := box.get_center()
	var out := ArrayMesh.new()
	for s in painted.get_surface_count():
		var arrays := painted.surface_get_arrays(s)
		var verts: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
		for v in verts.size():
			verts[v] = (verts[v] - centre) * k
		arrays[Mesh.ARRAY_VERTEX] = verts
		if arrays[Mesh.ARRAY_CUSTOM1] is PackedFloat32Array:
			# (its rest places, for block textures: sized the same)
			var rest: PackedFloat32Array = arrays[Mesh.ARRAY_CUSTOM1]
			for i in rest.size():
				rest[i] *= k
			arrays[Mesh.ARRAY_CUSTOM1] = rest
		out.add_surface_from_arrays(painted.surface_get_primitive_type(s), arrays, [], {}, painted.surface_get_format(s))
	var look := Entity.model_material_variant("on_top") if p_on_top else Entity.model_material()
	for s in out.get_surface_count():
		out.surface_set_material(s, look)
	return out

## An item's icon: its model drawn small (the flat drawing till it is).
func icon(p_item: Dictionary) -> Texture2D:
	var key := _key(p_item)
	if _icons.has(key):
		return _icons[key]
	if p_item.get("item", "") == "thing":
		# (drawn as it was put away: its own picture, or a blank till it's drawn)
		var image: Image = null
		if p_item.get("icon") is PackedByteArray and not (p_item.icon as PackedByteArray).is_empty():
			image = Image.new()
			if image.load_png_from_buffer(p_item.icon) != OK:
				image = null
		if image == null:
			image = Image.create_empty(ICON_SIZE, ICON_SIZE, false, Image.FORMAT_RGBA8)
			image.fill_rect(Rect2i(16, 16, 32, 32), Color(0.6, 0.55, 0.5, 0.8))
		var drawn := ImageTexture.create_from_image(image)
		_icons[key] = drawn
		return drawn
	var texture := ImageTexture.create_from_image(_flat_icon(shape_of(p_item)))
	_icons[key] = texture
	_queue.append({"item": p_item, "texture": texture})
	if not _drawing:
		_draw_icons()
	return texture


## Draws p_node (a picture of a thing: meshes, made for this; freed after)
## as a thing's icon: p_done gets the image (and the texture p_item shows,
## icon(), is it from then).
func render_preview(p_item: Dictionary, p_node: Node3D, p_done: Callable) -> void:
	var texture := icon(p_item) as ImageTexture
	_queue.append({"node": p_node, "texture": texture, "done": p_done})
	if not _drawing:
		_draw_icons()

## The drawing, flat, as an icon (till the model's drawn).
func _flat_icon(p_shape: Dictionary) -> Image:
	var image := Image.create_empty(ICON_SIZE, ICON_SIZE, false, Image.FORMAT_RGBA8)
	if p_shape.is_empty():
		return image
	var w: int = p_shape.w
	var h: int = p_shape.h
	var cell := floori(float(ICON_SIZE) / maxi(w, h))
	var corner := (Vector2i(ICON_SIZE, ICON_SIZE) - Vector2i(w, h) * cell) / 2
	for y in h:
		for x in w:
			var material: int = p_shape.cells[y * w + x]
			var paint: PackedInt32Array = p_shape.get("paint", PackedInt32Array())
			if material >= 0 and y * w + x < paint.size() and paint[y * w + x] >= 0:
				material = paint[y * w + x]
			if material >= 0:
				image.fill_rect(Rect2i(corner + Vector2i(x, y) * cell, Vector2i(cell, cell)), _color_of(material))
	return image

## A material's color (a block's: the middle of its texture).
func _color_of(p_material: int) -> Color:
	if p_material < world.material_names.size():
		var image: Image = world.block_icon(p_material).get_image()
		return image.get_pixel(image.get_width() / 2, image.get_height() / 2) if image != null else Color.GRAY
	return world.terrain.get_material_color(p_material)

## Draws the waiting icons, one a frame, each into its texture.
func _draw_icons() -> void:
	_drawing = true
	while not _queue.is_empty():
		var next: Dictionary = _queue.pop_front()
		var node: Node3D = next.get("node")
		var box: AABB
		if node != null:
			# A thing: seen from a little above, turned to show its side.
			_pivot.mesh = null
			_viewport.add_child(node)
			node.basis = Basis(Vector3.RIGHT, 0.45) * Basis(Vector3.UP, 0.6) * node.basis
			box = _bounds(node)
			_camera.size = maxf(box.size.x, box.size.y) * 1.12
		else:
			var model := mesh(next.item)
			if model == null:
				continue
			_pivot.mesh = model
			# Lying corner to corner, head up and right, turned a little to show
			# its thickness.
			_pivot.basis = Basis(Vector3.UP, 0.45) * Basis(Vector3.BACK, -PI / 4.0)
			box = _pivot.transform * model.get_aabb()
			_camera.size = maxf(box.size.x, box.size.y) * 1.08
		_camera.position = Vector3(box.get_center().x, box.get_center().y, box.end.z + 100)
		_viewport.render_target_update_mode = SubViewport.UPDATE_ONCE
		await RenderingServer.frame_post_draw
		if not is_inside_tree():
			break
		var image := _viewport.get_texture().get_image()
		if node != null:
			node.queue_free()
		if image != null and not image.is_empty():
			image.convert(Image.FORMAT_RGBA8)
			(next.texture as ImageTexture).set_image(image)
			if next.get("done") is Callable:
				(next.done as Callable).call(image)
	_drawing = false


## The box round every mesh under p_node (world space: the viewport's).
func _bounds(p_node: Node3D) -> AABB:
	var box := AABB()
	var any := false
	for mesh: MeshInstance3D in p_node.find_children("*", "MeshInstance3D", true, false):
		if mesh.mesh == null:
			continue
		var b := mesh.global_transform * mesh.mesh.get_aabb()
		box = box.merge(b) if any else b
		any = true
	return box

## Whether every icon asked for has been drawn (for tests).
func icons_done() -> bool:
	return _queue.is_empty() and not _drawing

## The model, sculpted: the drawing seen as a soft-edged outline (its
## cells blurred: corners round off, and lines join where they touch),
## pushed out to its parts' thickness (THICKNESS) and rounded over at its
## rim, then made into a smooth surface (a DensityShape's,
## make_mesh_arrays()): SAMPLES points a cell. One surface per material
## (each cell's own, or the coat of paint over it).
func _build(p_kind: String, p_shape: Dictionary, p_on_top: bool) -> ArrayMesh:
	var out := ArrayMesh.new()
	if p_shape.is_empty():
		return out
	var w: int = p_shape.w
	var h: int = p_shape.h
	var cells: PackedInt32Array = p_shape.cells
	var roles: PackedByteArray = p_shape.roles
	var paint: PackedInt32Array = p_shape.get("paint", PackedInt32Array())
	var thick: Array = THICKNESS.get(p_kind, [DEFAULT_THICKNESS, DEFAULT_THICKNESS])
	var s := SAMPLES
	var nx := w * s + PAD * 2
	var ny := h * s + PAD * 2
	# The outline (1 in a drawn cell) and thickness, at each point across.
	var drawn := PackedFloat32Array()
	drawn.resize(nx * ny)
	var depth := PackedFloat32Array()
	depth.resize(nx * ny)
	var cell_at := PackedInt32Array()  # (the drawn cell nearest each point)
	cell_at.resize(nx * ny)
	var thickest := 0.0
	for r in ny:
		for i in nx:
			var u := (i - PAD + 0.5) / s
			var v := (r - PAD + 0.5) / s
			var cx := floori(u)
			var cy := floori(v)
			var k := r * nx + i
			cell_at[k] = _nearest_cell(cells, w, h, u, v)
			if cx >= 0 and cy >= 0 and cx < w and cy < h and cells[cy * w + cx] >= 0:
				var role := roles[cy * w + cx] if cy * w + cx < roles.size() else 0
				var d: float = float(thick[0]) if role == 1 else (float(thick[1]) if role == 2 else DEFAULT_THICKNESS)
				d = maxf(d, MIN_THICKNESS)
				drawn[k] = 1.0
				depth[k] = d
				thickest = maxf(thickest, d)
	var soft := _blur(drawn, nx, ny)
	var soft_depth := _blur(depth, nx, ny)
	var nz := ceili(thickest * s) + PAD * 2 + 1
	nz += 1 - nz % 2  # (odd: a point at its middle, so a thin blade has one)
	var mid := (nz - 1) * 0.5
	var density := PackedFloat32Array()
	density.resize(nx * ny * nz)
	var materials := PackedInt32Array()
	materials.resize(nx * ny * nz)
	var at := 0
	for kz in nz:
		var zc := absf(kz - mid) / s  # (cells from its middle, through it)
		for j in ny:
			var r := ny - 1 - j  # (the drawing's rows go down; y goes up)
			for i in nx:
				var k := r * nx + i
				var f: float = soft[k]
				# In from its outline (about: the blur's slope), and in from
				# its faces, the two rounded together at its rim.
				var across := (f - 0.5) * 0.85
				var thickness := soft_depth[k] / maxf(f, 0.05)
				var through := thickness * 0.5 - zc
				density[at] = _soft_min(across, through, ROUNDING) * s
				var c := cell_at[k]
				var material := cells[c] if c >= 0 else 0
				if c >= 0 and c < paint.size() and paint[c] >= 0:
					material = paint[c]
				materials[at] = maxi(material, 0)
				at += 1
	var origin := Vector3(-w * 0.5 - (PAD - 0.5) / s, -h * 0.5 - (PAD - 0.5) / s, -mid / s)
	var shape := ShapeBuilder._make(Vector3i(nx, ny, nz), origin, 1.0 / s, density, materials)
	var arrays: Array = shape.make_mesh_arrays()
	if arrays.is_empty():
		return out
	var vertices: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
	var normals: PackedVector3Array = arrays[Mesh.ARRAY_NORMAL]
	var indices: PackedInt32Array = arrays[Mesh.ARRAY_INDEX]
	# Each vertex lit by its facing (the models are unshaded: this shades
	# them), and each triangle into its material's surface.
	var shade := PackedColorArray()
	shade.resize(vertices.size())
	var vertex_material := PackedInt32Array()
	vertex_material.resize(vertices.size())
	for v in vertices.size():
		var n := normals[v].normalized()
		var lit := clampf(n.dot(LIGHT.normalized()), 0.0, 1.0)
		var l := lerpf(BOTTOM, FRONT, lit * 0.8 + clampf(n.z, 0.0, 1.0) * 0.2)
		shade[v] = Color(l, l, l)
		vertex_material[v] = shape.get_material_at(vertices[v] - n * (0.5 / s))
	var tools := {}  # material -> SurfaceTool
	for t in range(0, indices.size(), 3):
		var a := indices[t]
		var b := indices[t + 1]
		var c := indices[t + 2]
		var material := vertex_material[a]
		if vertex_material[b] == vertex_material[c]:
			material = vertex_material[b]  # (the one most of its corners have)
		if not tools.has(material):
			var st := SurfaceTool.new()
			st.begin(Mesh.PRIMITIVE_TRIANGLES)
			tools[material] = st
		var st: SurfaceTool = tools[material]
		for corner in [a, b, c]:
			st.set_color(shade[corner])
			st.set_normal(normals[corner])
			st.add_vertex(vertices[corner])
	for material in tools:
		(tools[material] as SurfaceTool).commit(out)
		out.surface_set_material(out.get_surface_count() - 1, _look(material, p_on_top))
		out.surface_set_name(out.get_surface_count() - 1, str(material))
	return out

## A built model (_build()) again, its surfaces drawn over everything (the
## one in hand): the same mesh data, other looks.
func _drawn_on_top(p_mesh: ArrayMesh) -> ArrayMesh:
	var out := ArrayMesh.new()
	for s in p_mesh.get_surface_count():
		out.add_surface_from_arrays(p_mesh.surface_get_primitive_type(s), p_mesh.surface_get_arrays(s))
		out.surface_set_material(s, _look(int(p_mesh.surface_get_name(s)), true))
	return out

## The drawn cell nearest a point (u, v: in cells, from the drawing's top
## left): its own, else the nearest round it (-1: none near).
static func _nearest_cell(p_cells: PackedInt32Array, p_w: int, p_h: int, p_u: float, p_v: float) -> int:
	var best := -1
	var best_d := INF
	for dy in range(-1, 2):
		for dx in range(-1, 2):
			var cx := floori(p_u) + dx
			var cy := floori(p_v) + dy
			if cx < 0 or cy < 0 or cx >= p_w or cy >= p_h or p_cells[cy * p_w + cx] < 0:
				continue
			var d := Vector2(cx + 0.5 - p_u, cy + 0.5 - p_v).length_squared()
			if d < best_d:
				best_d = d
				best = cy * p_w + cx
	return best

## A grid of p_nx x p_ny blurred (a little: a 5-point binomial each way).
static func _blur(p_grid: PackedFloat32Array, p_nx: int, p_ny: int) -> PackedFloat32Array:
	const WEIGHTS := [1.0 / 16.0, 4.0 / 16.0, 6.0 / 16.0, 4.0 / 16.0, 1.0 / 16.0]
	var across := PackedFloat32Array()
	across.resize(p_grid.size())
	for y in p_ny:
		for x in p_nx:
			var sum := 0.0
			for k in 5:
				var xx := clampi(x + k - 2, 0, p_nx - 1)
				sum += p_grid[y * p_nx + xx] * WEIGHTS[k]
			across[y * p_nx + x] = sum
	var out := PackedFloat32Array()
	out.resize(p_grid.size())
	for y in p_ny:
		for x in p_nx:
			var sum := 0.0
			for k in 5:
				var yy := clampi(y + k - 2, 0, p_ny - 1)
				sum += across[yy * p_nx + x] * WEIGHTS[k]
			out[y * p_nx + x] = sum
	return out

## The smaller of a and b, rounded where they meet (over p_k).
static func _soft_min(a: float, b: float, p_k: float) -> float:
	var t := clampf(0.5 + 0.5 * (b - a) / p_k, 0.0, 1.0)
	return lerpf(b, a, t) - p_k * t * (1.0 - t)

## A glow stick's model: a little rod, glowing (unshaded, bright), lying
## corner to corner as a drawing's would.
func _glow_stick_mesh(p_on_top: bool) -> ArrayMesh:
	var capsule := CapsuleMesh.new()
	capsule.radius = 0.7
	capsule.height = 7.0
	capsule.radial_segments = 10
	capsule.rings = 4
	var arrays := capsule.get_mesh_arrays()
	var verts: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
	for i in verts.size():
		verts[i] = Basis(Vector3.BACK, -PI / 4.0) * verts[i]
	arrays[Mesh.ARRAY_VERTEX] = verts
	var out := ArrayMesh.new()
	out.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	var look := StandardMaterial3D.new()
	look.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	look.albedo_color = GLOW_STICK_COLOR
	if p_on_top:
		look.no_depth_test = true
		look.render_priority = 10
	out.surface_set_material(0, look)
	return out

## A critter picked up (critters.gd ITEMS): a placeholder of it, its
## colours (vertex colours, linear) drawn flat; a starchild glowing.
func _critter_mesh(p_kind: String, p_on_top: bool) -> ArrayMesh:
	var tool := Placeholder.begin()
	if p_kind == "night_worm":
		for k in 6:
			var a := float(k) * 0.55
			Placeholder.ball(tool, Vector3(k * 0.9 - 2.2, sin(a) * 0.6, 0.0), 0.65 - k * 0.04, Color(0.85, 0.45, 0.5), 0.0, 0, 5, 8)
	elif p_kind == "bird":
		Placeholder.ball(tool, Vector3.ZERO, 1.0, Color(0.35, 0.3, 0.28), 0.0, 0, 6, 8)
		Placeholder.ball(tool, Vector3(1.0, 0.6, 0.0), 0.6, Color(0.35, 0.3, 0.28), 0.0, 0, 5, 8)
		Placeholder.spike(tool, Vector3(1.5, 0.6, 0.0), Vector3(2.2, 0.5, 0.0), 0.2, Color(0.95, 0.7, 0.2))
		Placeholder.spike(tool, Vector3(-0.6, 0.2, 0.0), Vector3(-1.8, 0.5, 0.0), 0.5, Color(0.3, 0.25, 0.22))
	elif p_kind == "fish":
		Placeholder.ball(tool, Vector3.ZERO, 1.0, Color(0.55, 0.65, 0.75), 0.0, 0, 6, 8)
		Placeholder.ball(tool, Vector3(1.2, 0.0, 0.0), 0.75, Color(0.55, 0.65, 0.75), 0.0, 0, 5, 8)
		Placeholder.spike(tool, Vector3(-0.8, 0.0, 0.0), Vector3(-2.2, 0.0, 0.0), 0.7, Color(0.45, 0.55, 0.68))
	else:
		Placeholder.ball(tool, Vector3.ZERO, 1.0, Color(1.0, 0.95, 0.7), 0.0, 0, 6, 8)
		for k in 5:
			var dir := Vector3(cos(k * TAU / 5.0), sin(k * TAU / 5.0), 0.0)
			Placeholder.spike(tool, dir * 0.6, dir * 2.4, 0.4, Color(1.0, 0.9, 0.5))
	var out := Placeholder.finish(tool)
	var look := StandardMaterial3D.new()
	look.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	look.vertex_color_use_as_albedo = true
	if p_on_top:
		look.no_depth_test = true
		look.render_priority = 10
	out.surface_set_material(0, look)
	return out

func _look(p_material: int, p_on_top: bool) -> StandardMaterial3D:
	var key := [p_material, p_on_top]
	if _looks.has(key):
		return _looks[key]
	var look := StandardMaterial3D.new()
	look.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	look.vertex_color_use_as_albedo = true
	if p_material < world.material_names.size():
		# (its block's texture, laid over it from all three sides)
		look.albedo_texture = world.block_icon(p_material)
		look.texture_filter = BaseMaterial3D.TEXTURE_FILTER_NEAREST
		look.uv1_triplanar = true
		look.uv1_triplanar_sharpness = 4.0
		look.uv1_scale = Vector3.ONE / TEXTURE_CELLS
	else:
		look.albedo_color = world.terrain.get_material_color(p_material)
	if p_on_top:
		look.no_depth_test = true
		look.render_priority = 10
	_looks[key] = look
	return look
