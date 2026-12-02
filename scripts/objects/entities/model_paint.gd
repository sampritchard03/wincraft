extends Resource
## The in-game paint of a .glb model (colours and blocks on its faces,
## SculptMesh face paint), kept in a file beside it: <name>_paint.res next
## to <name>.glb. An entity made from the .glb is painted with it as it
## loads (entity.gd); Ctrl+P on an entity saves both.
##
## Made in Blender, painted in the game: the .glb keeps the shape (and its
## vertex colours, skeleton, animations), this the paint. Each face takes
## the paint of the saved face nearest it, so a model changed a little in
## Blender since keeps its paint where the faces are much where they were.

## Its meshes' paint by the MeshInstance3D's name: SculptMesh.get_face_paint().
@export var meshes := {}


## The paint file for a .glb at p_glb.
static func path_for(p_glb: String) -> String:
	return p_glb.get_basename() + "_paint.res"
