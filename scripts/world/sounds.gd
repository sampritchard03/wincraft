extends RefCounted
## Sound effects: footsteps (the player's and every creature's) and the
## ground breaking as it's dug, each by the material it's on or digging.
##
## Each material can have its own step and break sound (STEPS, BREAKS: block
## name -> .ogg). One with none uses the default (DEFAULT_STEP,
## DEFAULT_BREAK: the grass ones, for now). Add a material's own by putting
## its line in the table.
##
## Played where they happen (an AudioStreamPlayer3D, freed when it's done),
## heard out to HEAR_DISTANCE player heights; at most MAX_PLAYING at once
## (more are skipped), each a little higher or lower than the last.

const DEFAULT_STEP := "res://assets/sounds/grass_walk.ogg"
const DEFAULT_BREAK := "res://assets/sounds/grass_break.ogg"
## Block name -> its own sound (none yet: the defaults).
const STEPS := {}
const BREAKS := {}

## Heard this far (player heights), at full loudness within one.
const HEAR_DISTANCE := 24.0
const MAX_PLAYING := 24
## Seconds between break sounds while digging on.
const BREAK_EVERY := 0.22
const STEP_DB := -8.0
const BREAK_DB := -4.0

static var _streams := {}
static var _players: Array = []  # the ones playing (or freed since)
static var _last_break := -1e9


static func _stream(p_path: String) -> AudioStream:
	if not _streams.has(p_path):
		_streams[p_path] = load(p_path) if ResourceLoader.exists(p_path) else null
	return _streams[p_path]


## The step sound for the block named p_block ("" for unknown).
static func step_sound(p_block: String) -> AudioStream:
	return _stream(STEPS.get(p_block, DEFAULT_STEP))


static func break_sound(p_block: String) -> AudioStream:
	return _stream(BREAKS.get(p_block, DEFAULT_BREAK))


## The block's name at p_at in p_world's ground ("" if none).
static func block_at(p_world: Node, p_at: Vector3) -> String:
	if p_world == null or p_world.terrain == null:
		return ""
	var id: int = p_world.terrain.get_block_material(p_at)
	var names: PackedStringArray = p_world.material_names
	return names[id] if id >= 0 and id < names.size() else ""


## Plays p_stream at p_at (in p_world, a player of its size hearing it).
static func play_at(p_world: Node, p_stream: AudioStream, p_at: Vector3, p_db := 0.0, p_pitch := 1.0) -> void:
	if p_stream == null or p_world == null:
		return
	_players = _players.filter(func(n): return is_instance_valid(n))
	if _players.size() >= MAX_PLAYING:
		return
	var height: float = p_world.player_height
	# The 3D view is its own world (the Screen's SubViewport): sounds go in
	# there, and that viewport is the one listening.
	var camera: Camera3D = p_world.camera
	if camera == null or not camera.is_inside_tree():
		return
	if camera.global_position.distance_to(p_at) > height * HEAR_DISTANCE:
		return
	var view := camera.get_viewport()
	if not view.audio_listener_enable_3d:
		view.audio_listener_enable_3d = true
	var player := AudioStreamPlayer3D.new()
	player.stream = p_stream
	player.volume_db = p_db
	player.pitch_scale = p_pitch * randf_range(0.9, 1.1)
	player.unit_size = height
	player.max_distance = height * HEAR_DISTANCE
	player.attenuation_model = AudioStreamPlayer3D.ATTENUATION_INVERSE_DISTANCE
	view.add_child(player)
	player.global_position = p_at
	_players.append(player)
	player.finished.connect(player.queue_free)
	player.play()


## A footstep at p_feet (on whatever's there). p_size: the walker's size
## (1 a player's): bigger ones sound deeper.
static func step(p_world: Node, p_feet: Vector3, p_size := 1.0) -> void:
	var block := block_at(p_world, p_feet + Vector3.DOWN * 0.5)
	play_at(p_world, step_sound(block), p_feet, STEP_DB + clampf(log(p_size) * 4.0, -10.0, 6.0), clampf(1.0 / sqrt(maxf(p_size, 0.05)), 0.6, 1.8))


## The ground breaking at p_at as it's dug (now and then, while it's dug on).
static func dig(p_world: Node, p_at: Vector3, p_block: String) -> void:
	var now := Time.get_ticks_msec() * 0.001
	if now - _last_break < BREAK_EVERY:
		return
	_last_break = now
	play_at(p_world, break_sound(p_block), p_at, BREAK_DB)
