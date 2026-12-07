extends Node
## Survival's tools as 3D models: each made of the drawing it was crafted
## from (crafting.gd shape_of(): its cells, each a little block of the
## material drawn there), thick or thin by what part of the tool a cell is
## (its head or its handle) and what kind of tool it is (THICKNESS): a
## hammer's head is a heavy block, a sword's blade a thin plate. A tool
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

const ICON_SIZE := 64
## Each kind's [head, handle] thickness, in cells.
const THICKNESS := {"pickaxe": [1.0, 0.8], "shovel": [0.45, 0.8], "axe": [0.55, 0.8],
	"hammer": [2.2, 0.8], "sword": [0.35, 0.8]}
const DEFAULT_THICKNESS := 0.8
## How light each face is (the models are unshaded: their faces shade
## them), and their texture: TEXTURE_CELLS cells across a block's texture.
const FRONT := 1.0
const BACK := 0.72
const TOP := 0.92
const BOTTOM := 0.55
const SIDE := 0.8
const TEXTURE_CELLS := 4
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

## The model: a block for each drawn cell, as thick as its part (THICKNESS),
## the faces nothing covers, one surface per material.
func _build(p_kind: String, p_shape: Dictionary, p_on_top: bool) -> ArrayMesh:
	var out := ArrayMesh.new()
	if p_shape.is_empty():
		return out
	var w: int = p_shape.w
	var h: int = p_shape.h
	var cells: PackedInt32Array = p_shape.cells
	var roles: PackedByteArray = p_shape.roles
	var thick: Array = THICKNESS.get(p_kind, [DEFAULT_THICKNESS, DEFAULT_THICKNESS])
	var depth := func(x: int, y: int) -> float:
		if x < 0 or y < 0 or x >= w or y >= h or cells[y * w + x] < 0:
			return 0.0
		var role := roles[y * w + x] if y * w + x < roles.size() else 0
		return float(thick[0]) if role == 1 else (float(thick[1]) if role == 2 else DEFAULT_THICKNESS)
	var tools := {}  # material -> SurfaceTool
	for y in h:
		for x in w:
			var material := cells[y * w + x]
			if material < 0:
				continue
			if not tools.has(material):
				var st := SurfaceTool.new()
				st.begin(Mesh.PRIMITIVE_TRIANGLES)
				tools[material] = st
			var st: SurfaceTool = tools[material]
			var d: float = depth.call(x, y)
			# Its box: x across, y up (the drawing's rows go down), z through.
			var lo := Vector3(x - w * 0.5, h * 0.5 - y - 1.0, -d * 0.5)
			var hi := Vector3(x + 1 - w * 0.5, h * 0.5 - y, d * 0.5)
			var uv := Vector2(posmod(x, TEXTURE_CELLS), posmod(y, TEXTURE_CELLS)) / TEXTURE_CELLS
			var span := 1.0 / TEXTURE_CELLS
			_face(st, Vector3(lo.x, lo.y, hi.z), Vector3(hi.x, lo.y, hi.z), Vector3(hi.x, hi.y, hi.z), Vector3(lo.x, hi.y, hi.z), FRONT, uv, span)
			_face(st, Vector3(hi.x, lo.y, lo.z), Vector3(lo.x, lo.y, lo.z), Vector3(lo.x, hi.y, lo.z), Vector3(hi.x, hi.y, lo.z), BACK, uv, span)
			# Sides: where the cell next to it is thinner (or none).
			if depth.call(x, y - 1) < d:
				_face(st, Vector3(lo.x, hi.y, hi.z), Vector3(hi.x, hi.y, hi.z), Vector3(hi.x, hi.y, lo.z), Vector3(lo.x, hi.y, lo.z), TOP, uv, span)
			if depth.call(x, y + 1) < d:
				_face(st, Vector3(lo.x, lo.y, lo.z), Vector3(hi.x, lo.y, lo.z), Vector3(hi.x, lo.y, hi.z), Vector3(lo.x, lo.y, hi.z), BOTTOM, uv, span)
			if depth.call(x + 1, y) < d:
				_face(st, Vector3(hi.x, lo.y, hi.z), Vector3(hi.x, lo.y, lo.z), Vector3(hi.x, hi.y, lo.z), Vector3(hi.x, hi.y, hi.z), SIDE, uv, span)
			if depth.call(x - 1, y) < d:
				_face(st, Vector3(lo.x, lo.y, lo.z), Vector3(lo.x, lo.y, hi.z), Vector3(lo.x, hi.y, hi.z), Vector3(lo.x, hi.y, lo.z), SIDE, uv, span)
	for material in tools:
		(tools[material] as SurfaceTool).commit(out)
		out.surface_set_material(out.get_surface_count() - 1, _look(material, p_on_top))
	return out

## A quad a, b, c, d (counter-clockwise seen from outside), lit p_light.
func _face(p_st: SurfaceTool, a: Vector3, b: Vector3, c: Vector3, d: Vector3, p_light: float, p_uv: Vector2, p_span: float) -> void:
	var color := Color(p_light, p_light, p_light)
	var uvs := [p_uv + Vector2(0, p_span), p_uv + Vector2(p_span, p_span), p_uv + Vector2(p_span, 0), p_uv]
	var corners := [a, b, c, d]
	for i in [0, 2, 1, 0, 3, 2]:  # (Godot's front faces wind clockwise)
		p_st.set_color(color)
		p_st.set_uv(uvs[i])
		p_st.add_vertex(corners[i])

func _look(p_material: int, p_on_top: bool) -> StandardMaterial3D:
	var key := [p_material, p_on_top]
	if _looks.has(key):
		return _looks[key]
	var look := StandardMaterial3D.new()
	look.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	look.vertex_color_use_as_albedo = true
	if p_material < world.material_names.size():
		look.albedo_texture = world.block_icon(p_material)
		look.texture_filter = BaseMaterial3D.TEXTURE_FILTER_NEAREST
	else:
		look.albedo_color = world.terrain.get_material_color(p_material)
	if p_on_top:
		look.no_depth_test = true
		look.render_priority = 10
	_looks[key] = look
	return look
