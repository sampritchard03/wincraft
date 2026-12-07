extends RefCounted
## Graphics settings (N, the Graphics tab: brush_panel.gd), this computer's
## own, kept in PATH and applied by world.gd (apply_graphics()). Each entry
## is like world_settings.gd's: key, label, kind ("float", "int", "bool",
## "enum" with options), min / max / step, default, tip; "on_open": only
## takes effect when a world next opens (the clipmap is made then).

const PATH := "user://graphics.cfg"

const SETTINGS := [
	{"key": "render_distance", "label": "Render distance", "kind": "float", "min": 128.0, "max": 4096.0, "step": 32.0, "default": 3488.0,
		"tip": "Voxels to the haze at the edge of the world (no farther than the detail levels reach). F2 steps down from it."},
	{"key": "resolution", "label": "Resolution", "kind": "enum", "default": 288,
		"options": [["288 pixels tall (chunky)", 288], ["360", 360], ["432", 432], ["540", 540], ["720", 720], ["1080", 1080]],
		"tip": "How many pixels tall the world is drawn (the HUD is always sharp). More is smoother and slower."},
	{"key": "lod_detail", "label": "Detail of each level", "kind": "enum", "default": 256, "on_open": true,
		"options": [["Low (128)", 128], ["Medium (192)", 192], ["High (256)", 256], ["Very high (320)", 320]],
		"tip": "Texels across each level of detail: less is faster and blurrier at a distance (and reaches less far). Very high keeps full detail a quarter farther out, but needs about twice the video memory of High (around 1 GB)."},
	{"key": "lod_levels", "label": "Levels of detail", "kind": "int", "min": 3, "max": 8, "step": 1, "default": 5, "on_open": true,
		"tip": "Each level reaches twice as far as the last, half as finely: fewer levels can't see as far."},
	{"key": "entity_distance", "label": "Creature distance", "kind": "float", "min": 200.0, "max": 2000.0, "step": 50.0, "default": 500.0,
		"tip": "Voxels away that creatures are still shown before they're put away (beyond where the ground's simulated they hold still till you come nearer). Farther costs a little more."},
	{"key": "sun_shadows", "label": "Sun shadows", "kind": "bool", "default": true},
	{"key": "star_shadows", "label": "Star light shadows", "kind": "bool", "default": true,
		"tip": "Star light blocked by the ground (a ray to each light from every pixel near one)."},
	{"key": "ambient_occlusion", "label": "Ambient occlusion", "kind": "bool", "default": true,
		"tip": "Darker in nooks and corners."},
	{"key": "fxaa", "label": "Smooth edges (FXAA)", "kind": "bool", "default": false},
	{"key": "vsync", "label": "VSync", "kind": "bool", "default": true},
	{"key": "max_fps", "label": "Frame rate limit", "kind": "int", "min": 0, "max": 240, "step": 10, "default": 0,
		"tip": "Frames a second at most (0: no limit)."},
	{"key": "texture_scale", "label": "Texture scale", "kind": "float", "min": 1.0, "max": 64.0, "step": 1.0, "default": 8.0,
		"tip": "Voxels one repeat of a block's texture covers (on the ground and on creatures): bigger, larger and smoother patterns."},
	{"key": "fov", "label": "Field of view", "kind": "float", "min": 50.0, "max": 120.0, "step": 1.0, "default": 70.0,
		"tip": "Degrees from the top of the view to the bottom (not in VR)."},
]


static func defaults() -> Dictionary:
	var d := {}
	for entry in SETTINGS:
		d[entry.key] = entry.default
	return d


static func load_settings() -> Dictionary:
	var d := defaults()
	var config := ConfigFile.new()
	if config.load(PATH) == OK:
		for entry in SETTINGS:
			d[entry.key] = config.get_value("graphics", entry.key, d[entry.key])
	return d


static func save_settings(p_settings: Dictionary) -> void:
	var config := ConfigFile.new()
	for key in p_settings:
		config.set_value("graphics", key, p_settings[key])
	config.save(PATH)
