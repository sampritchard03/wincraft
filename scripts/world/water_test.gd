extends Node
## A scripted test of the water (run the game with "-- --water-test"): in a
## fresh terrain world, digs a basin below sea level near the coast (it must
## stay dry), then a channel from it to the sea (it must fill to sea level
## within seconds), then pours a little water on a hillside (it must run
## down and settle). Prints what it measured, saves screenshots to
## user://water_test_*.png and quits.

const DIR := "user://water_test"
const SUBTRACT := 1  # SculptTerrain.BRUSH_SUBTRACT

var world: Node
var terrain: SculptTerrain
var sea := 0.0
var report: PackedStringArray = []
var start_point := Vector3.ZERO

func _ready() -> void:
	terrain = world.terrain
	terrain.save_path = DIR
	_remove_dir(ProjectSettings.globalize_path(DIR))
	_run.call_deferred()

func _remove_dir(p_path: String) -> void:
	var dir := DirAccess.open(p_path)
	if dir == null:
		return
	for f in dir.get_files():
		dir.remove(f)
	for d in dir.get_directories():
		_remove_dir(p_path.path_join(d))
	DirAccess.remove_absolute(p_path)

func _log(p_text: String) -> void:
	print("[water-test] " + p_text)
	report.append(p_text)

func _frames(p_count: int) -> void:
	for i in p_count:
		await get_tree().process_frame

func _seconds(p_time: float) -> void:
	var end := Time.get_ticks_msec() + int(p_time * 1000.0)
	while Time.get_ticks_msec() < end:
		await get_tree().process_frame

## The ground's height at a column (from straight above), or NAN.
func _ground(p_x: float, p_z: float) -> float:
	var hit = terrain.raycast(Vector3(p_x, 400.0, p_z), Vector3.DOWN, 900.0)
	return hit.y if hit != null else NAN

func _look(p_from: Vector3, p_at: Vector3) -> void:
	world.camera.global_position = p_from
	world.camera.look_at(p_at)
	world.yaw = world.camera.rotation.y
	world.pitch = world.camera.rotation.x

func _shot(p_name: String) -> void:
	await _frames(3)
	var image: Image = get_viewport().get_texture().get_image()
	var path := "user://water_test_%s.png" % p_name
	image.save_png(path)
	_log("screenshot %s" % ProjectSettings.globalize_path(path))

func _dig(p_points: Array, p_radius: float, p_per_frame: int) -> void:
	terrain.begin_stroke()
	var n := 0
	for p in p_points:
		terrain.apply_brush(p, p_radius, p_radius, SUBTRACT)
		n += 1
		if n % p_per_frame == 0:
			await get_tree().process_frame
	terrain.end_stroke()

func _stats_line() -> String:
	var s: Dictionary = terrain.get_water_stats()
	var bodies: PackedStringArray = []
	for b in s.bodies:
		bodies.append("#%d level %.2f vol %d/%d" % [b.tag, b.level, int(b.volume), b.points])
	return "tracked %d, pages %d, flow %d (awake %d), fills %d, links %d, cpu %.1f MB | update %.2f ms (fill %.2f, flow %.2f), upload %.2f ms | %s" % [
		s.tracked_chunks, s.pages_used, s.flow_points, s.flow_awake, s.fills_pending, s.links, s.cpu_bytes / 1048576.0,
		s.update_ms, s.fill_ms, s.flow_ms, s.upload_ms, ", ".join(bodies)]

## The GPU's time for the 3D view's frames over p_time seconds (mean, worst).
func _gpu_time(p_time: float) -> Vector2:
	var vp_rid: RID = world.camera.get_viewport().get_viewport_rid()
	RenderingServer.viewport_set_measure_render_time(vp_rid, true)
	await _frames(5)
	var sum := 0.0
	var worst := 0.0
	var n := 0
	var end := Time.get_ticks_msec() + int(p_time * 1000.0)
	while Time.get_ticks_msec() < end:
		await get_tree().process_frame
		var g := RenderingServer.viewport_get_measured_render_time_gpu(vp_rid)
		sum += g
		worst = maxf(worst, g)
		n += 1
	return Vector2(sum / maxf(n, 1), worst)

## The sea as the water tracks it: points just under sea level over sea
## floor within p_radius of p_center must be wet (tracking classifies them
## by the open-sky rule, as the renderer did).
func _sea_probes(p_center: Vector3, p_radius: float) -> void:
	var probes := 0
	var wet := 0
	var dry_at: Array = []
	for r in range(0, int(p_radius), 8):
		for k in maxi(1, r / 4):
			var x := p_center.x + cos(TAU * k / maxf(1.0, r / 4.0)) * r
			var z := p_center.z + sin(TAU * k / maxf(1.0, r / 4.0)) * r
			var h := _ground(x, z)
			if is_nan(h) or h > sea - 0.7:
				continue
			probes += 1
			var level: float = terrain.get_water_level(Vector3(x, (h + sea) * 0.5, z))
			if not is_inf(level):
				wet += 1
			elif dry_at.size() < 6:
				dry_at.append([Vector3(snappedf(x, 0.1), snappedf(h, 0.1), snappedf(z, 0.1)), snappedf(terrain.get_density(Vector3(x, (h + sea) * 0.5, z)), 0.01)])
	_log("sea probes within %d of %s: %d of %d wet; dry at %s" % [int(p_radius), p_center, wet, probes, str(dry_at)])

func _run() -> void:
	# Wait for the world (and the view) to be up.
	while not terrain.is_world_open():
		await get_tree().process_frame
	await _frames(10)
	world.move_mode = world.MoveMode.FREECAM  # the camera stays where it's put
	sea = 0.0
	_log("world open; sea level %.1f" % sea)

	# A spot near the coast: low land (a few voxels above the sea) with sea
	# floor 40-90 voxels away and nothing high in between.
	var start: Vector3 = world.camera.global_position
	start_point = start
	_sea_probes(start, 600.0)
	if "--water-bowl" in OS.get_cmdline_user_args():
		await _bowl_test(start, sea)
		_finish()
		return
	if "--water-tool" in OS.get_cmdline_user_args():
		await _tool_test(start, sea)
		_finish()
		return
	if "--water-pool" in OS.get_cmdline_user_args():
		await _pool_test(start, sea)
		_finish()
		return
	if "--water-stress" in OS.get_cmdline_user_args():
		await _stress_test(start, sea)
		_finish()
		return
	if "--water-quick" in OS.get_cmdline_user_args():
		await _pour_test(start, sea)
		_finish()
		return
	var land := Vector3.INF
	var shore := Vector3.INF
	var dirs: Array[Vector2] = []
	for k in 8:
		dirs.append(Vector2.from_angle(TAU * k / 8.0))
	for r in range(0, 1200, 24):
		for k in maxi(1, r / 12):
			var a := TAU * k / maxf(1.0, r / 12.0)
			var x := start.x + cos(a) * r
			var z := start.z + sin(a) * r
			var h := _ground(x, z)
			if is_nan(h) or h < sea + 4.0 or h > sea + 10.0:
				continue
			for d in dirs:
				for dist in range(45, 95, 5):
					var sx := x + d.x * dist
					var sz := z + d.y * dist
					var sh := _ground(sx, sz)
					if is_nan(sh) or sh > sea - 5.0:
						continue
					var ok := true
					for f in range(1, 10):
						var t := float(f) / 10.0
						var mh := _ground(lerpf(x, sx, t), lerpf(z, sz, t))
						if is_nan(mh) or mh > sea + 12.0:
							ok = false
							break
					if ok:
						land = Vector3(x, h, z)
						shore = Vector3(sx, sh, sz)
						break
				if land != Vector3.INF:
					break
			if land != Vector3.INF:
				break
		if land != Vector3.INF:
			break
	if land == Vector3.INF:
		_log("FAIL: no coast found near the start")
		_finish()
		return
	_log("basin at %s (ground %.1f), sea floor at %s (%.1f)" % [land, land.y, shore, shore.y])
	if "--water-reopen" in OS.get_cmdline_user_args():
		await _reopen_test(land, shore)
		_finish()
		return
	var to_sea := Vector3(shore.x - land.x, 0.0, shore.z - land.z).normalized()
	var view := land - to_sea * 55.0 + Vector3.UP * 40.0
	_look(view, land + to_sea * 20.0 + Vector3.DOWN * 8.0)
	await _seconds(1.0)
	await _shot("1_before")

	# The basin: down to 12 below sea level, ~36 across, on dry land.
	_sea_probes(land, 120.0)
	var basin: Array = []
	var floor_y := sea - 12.0
	var y := land.y + 4.0
	while y >= floor_y + 7.0 - 0.01:
		for dx in range(-15, 16, 6):
			for dz in range(-15, 16, 6):
				if Vector2(dx, dz).length() <= 16.0:
					basin.append(Vector3(land.x + dx, y, land.z + dz))
		y -= 4.0
	if y + 4.0 > floor_y + 7.5:  # (the last layer exactly at the floor's)
		for dx in range(-15, 16, 6):
			for dz in range(-15, 16, 6):
				if Vector2(dx, dz).length() <= 16.0:
					basin.append(Vector3(land.x + dx, floor_y + 7.0, land.z + dz))
	var t_dig := Time.get_ticks_msec()
	await _dig(basin, 7.0, 12)
	await _seconds(1.5)
	var bottom := Vector3(land.x + 3.0, floor_y + 2.0, land.z + 3.0)
	var dry_level: float = terrain.get_water_level(bottom)
	_log("basin dug: %d dabs in %d ms; water at its bottom (%.1f): %s; density there %.2f" % [
		basin.size(), Time.get_ticks_msec() - t_dig, bottom.y, "none (dry)" if is_inf(dry_level) else "%.2f" % dry_level,
		terrain.get_density(bottom)])
	_log(_stats_line())
	if not is_inf(dry_level):
		_log("FAIL: the basin isn't dry before the channel")
	await _shot("2_dug")

	# The channel: a trench from the basin's edge to the sea, its floor 4
	# below sea level.
	var channel: Array = []
	var from := land + to_sea * 12.0
	var length := Vector2(shore.x - from.x, shore.z - from.z).length() + 6.0
	var s := 0.0
	while s <= length:
		var c := from + to_sea * s
		for ly in [sea - 2.5, sea + 2.0, sea + 6.5, sea + 11.0]:
			channel.append(Vector3(c.x, ly, c.z))
		s += 3.0
	# From the basin end towards the sea, so the sea comes in at the end.
	var t_channel := Time.get_ticks_msec()
	await _dig(channel, 4.0, 8)
	_log("channel dug: %d dabs in %d ms" % [channel.size(), Time.get_ticks_msec() - t_channel])

	# Filling: the basin's level each frame, and the frames' times.
	var t0 := Time.get_ticks_msec()
	var first_water := -1
	var worst_frame := 0.0
	var frame_sum := 0.0
	var frames := 0
	var last_report := t0
	var filled_ms := -1
	var last_frame := Time.get_ticks_usec()
	var shot_mid := false
	var fill_update := 0.0
	var fill_upload := 0.0
	var fill_finish := 0.0
	var fill_track := 0.0
	var fill_bfs := 0.0
	while Time.get_ticks_msec() - t0 < 40000:
		await get_tree().process_frame
		var now := Time.get_ticks_usec()
		var dt := (now - last_frame) / 1000.0
		last_frame = now
		worst_frame = maxf(worst_frame, dt)
		frame_sum += dt
		frames += 1
		var fs: Dictionary = terrain.get_water_stats()
		fill_update = maxf(fill_update, fs.update_ms)
		fill_upload = maxf(fill_upload, fs.upload_ms)
		fill_finish = maxf(fill_finish, fs.finish_ms)
		fill_track = maxf(fill_track, fs.track_ms)
		fill_bfs = maxf(fill_bfs, fs.fill_ms)
		var level: float = terrain.get_water_level(bottom)
		if not is_inf(level) and first_water < 0:
			first_water = Time.get_ticks_msec() - t0
		if not shot_mid and not is_inf(level) and level > floor_y + 5.0:
			shot_mid = true
			await _shot("3_filling")
		if Time.get_ticks_msec() - last_report >= 1000:
			last_report = Time.get_ticks_msec()
			_log("t=%.1fs level %s | worst this second: update %.2f ms (flood fill %.2f: tracking %.2f, finishing %.2f), upload %.2f ms | %s" % [(last_report - t0) / 1000.0, "dry" if is_inf(level) else "%.2f" % level, fill_update, fill_bfs, fill_track, fill_finish, fill_upload, _stats_line()])
			fill_update = 0.0
			fill_upload = 0.0
			fill_finish = 0.0
			fill_track = 0.0
			fill_bfs = 0.0
		if not is_inf(level) and level >= sea - 0.1:
			filled_ms = Time.get_ticks_msec() - t0
			break
	if filled_ms < 0:
		_log("FAIL: the basin didn't fill to sea level in 40 s (level %s)" % str(terrain.get_water_level(bottom)))
	else:
		_log("FILLED: water arrived %.2f s after the channel, sea level reached at %.2f s; frames: %d, mean %.1f ms, worst %.1f ms" % [
			first_water / 1000.0, filled_ms / 1000.0, frames, frame_sum / maxf(frames, 1), worst_frame])
	await _seconds(1.0)
	_log(_stats_line())
	_sea_probes(land, 120.0)
	# Where the old open-sky rule draws sea but the water doesn't (a debug
	# view paints just those pixels, blue 1): there should be none.
	terrain.material.set_shader_parameter("water_debug", true)
	await _frames(3)
	var dimg: Image = get_viewport().get_texture().get_image()
	terrain.material.set_shader_parameter("water_debug", false)
	var lost := 0
	var looked := 0
	for iy in range(0, dimg.get_height(), 2):
		for ix in range(0, dimg.get_width(), 2):
			looked += 1
			var c := dimg.get_pixel(ix, iy)
			if c.b > 0.99 and c.r < 0.01 and c.g > 0.99:
				lost += 1
	_log("pixels where the old rule drew sea and the water doesn't: %d of %d" % [lost, looked])
	await _shot("4_filled")
	_look(land + Vector3(0, 14, 0) - to_sea * 30.0, land + to_sea * 10.0 + Vector3.DOWN * 4.0)
	await _seconds(0.5)
	await _shot("5_filled_close")
	# What drawing the water costs the GPU here (the old sea instead: off).
	var with_water: Vector2 = await _gpu_time(3.0)
	terrain.material.set_shader_parameter("water_on", false)
	var without: Vector2 = await _gpu_time(3.0)
	terrain.material.set_shader_parameter("water_on", true)
	_log("GPU, 3D view over the filled basin: water %.2f ms (worst %.2f), old sea only %.2f ms (worst %.2f)" % [
		with_water.x, with_water.y, without.x, without.y])

	await _pour_test(land, sea)
	_finish()

func _pour_test(land: Vector3, sea: float) -> void:
	# Pouring: a little water on a hillside above the sea.
	var hill := Vector3.INF
	for r in range(0, 1500, 16):
		for k in maxi(1, r / 10):
			var a := TAU * k / maxf(1.0, r / 10.0)
			var x := land.x + cos(a) * r
			var z := land.z + sin(a) * r
			var h := _ground(x, z)
			if is_nan(h) or h < sea + 20.0 or h > sea + 60.0:
				continue
			var n: Vector3 = terrain.get_normal(Vector3(x, h, z), 3.0)
			if n.y < 0.75 or n.y > 0.97:
				continue  # a slope, not a cliff or a flat
			# The dish goes 9 downhill: on dry land, a little lower.
			var down := Vector3(n.x, 0.0, n.z).normalized()
			var dh := _ground(x + down.x * 9.0, z + down.z * 9.0)
			if is_nan(dh) or dh < sea + 6.0 or dh > h - 1.0:
				continue
			hill = Vector3(x, h, z)
			break
		if hill != Vector3.INF:
			break
	if hill == Vector3.INF:
		_log("FAIL: no hillside found")
		return
	var downhill: Vector3 = terrain.get_normal(hill, 3.0)
	downhill = Vector3(downhill.x, 0.0, downhill.z).normalized()
	# A dish a little way downhill for it to pool in.
	var dish := hill + downhill * 9.0
	dish.y = _ground(dish.x, dish.z)
	await _dig([dish + Vector3.UP * 1.0], 4.5, 1)
	await _seconds(0.5)
	_look(hill - downhill * 6.0 + Vector3.UP * 20.0, dish)
	await _seconds(0.5)
	await _shot("6a_dish")
	# Holding R for a second, aimed at the dish (as a player pours).
	_look(hill - downhill * 6.0 + Vector3.UP * 20.0, dish)
	var held := 0
	for f in 60:
		held += world.pour_at_crosshair()
		await get_tree().process_frame
	await _seconds(1.0)
	var in_dish_r: float = terrain.get_water_level(dish + Vector3.DOWN * 2.5)
	_log("R held for 60 frames at the dish: %d points poured; water level in the dish %s" % [held, "none" if is_inf(in_dish_r) else "%.2f" % in_dish_r])
	await _shot("6c_poured_with_r")
	# A blob in mid-air right in front of the camera first: it must show.
	var eye: Vector3 = world.camera.global_position
	var ahead: Vector3 = -world.camera.global_basis.z
	var blob := eye + ahead * 14.0
	var blob_points: int = terrain.pour_water(blob, 2.5)
	await _frames(2)
	await _shot("6b_blob")
	_log("blob of %d points at %s: water level there %s; stats %s" % [blob_points, blob, str(terrain.get_water_level(blob + Vector3.DOWN * 1.0)), _stats_line()])
	await _seconds(3.0)
	var poured: int = terrain.pour_water(hill + Vector3.UP * 3.5, 3.2)
	_log("poured %d points at %s (ground %.1f)" % [poured, hill + Vector3.UP * 3.0, hill.y])
	var tp := Time.get_ticks_msec()
	var settled_ms := -1
	var worst_pour := 0.0
	var last_frame := Time.get_ticks_usec()
	var last_report := tp
	var shot_flow := false
	var max_update := 0.0
	var max_flow := 0.0
	var max_upload := 0.0
	while Time.get_ticks_msec() - tp < 20000:
		await get_tree().process_frame
		var now := Time.get_ticks_usec()
		worst_pour = maxf(worst_pour, (now - last_frame) / 1000.0)
		last_frame = now
		var st: Dictionary = terrain.get_water_stats()
		max_update = maxf(max_update, st.update_ms)
		max_flow = maxf(max_flow, st.flow_ms)
		max_upload = maxf(max_upload, st.upload_ms)
		if not shot_flow and Time.get_ticks_msec() - tp > 700:
			shot_flow = true
			await _shot("6_flowing")
		if Time.get_ticks_msec() - last_report >= 1000:
			last_report = Time.get_ticks_msec()
			_log("pour t=%.1fs: points %d awake %d volume %.1f, y %d..%d | worst this second: update %.2f ms flow %.2f ms upload %.2f ms" % [
				(last_report - tp) / 1000.0, st.flow_points, st.flow_awake, st.flow_volume, st.flow_min_y, st.flow_max_y, max_update, max_flow, max_upload])
			max_update = 0.0
			max_flow = 0.0
			max_upload = 0.0
		if st.flow_awake == 0 and Time.get_ticks_msec() - tp > 1000:
			settled_ms = Time.get_ticks_msec() - tp
			break
	var end_stats: Dictionary = terrain.get_water_stats()
	_log("pour: %s after %.1f s; %d points of water hold %.1f, from y %d to %d (poured at %.1f, dish floor about %.1f); worst frame %.1f ms" % [
		"settled" if settled_ms >= 0 else "still moving", (settled_ms if settled_ms >= 0 else 20000) / 1000.0,
		end_stats.flow_points, end_stats.flow_volume, end_stats.flow_min_y, end_stats.flow_max_y, hill.y + 3.0, dish.y - 3.5, worst_pour])
	var in_dish: float = terrain.get_water_level(dish + Vector3.DOWN * 2.5)
	_log("water level in the dish: %s" % ("none" if is_inf(in_dish) else "%.2f" % in_dish))
	await _shot("7_pooled")

## A hillside above the sea near p_land (or INF).
func _find_hill(p_land: Vector3, p_sea: float) -> Vector3:
	for r in range(0, 1500, 16):
		for k in maxi(1, r / 10):
			var a := TAU * k / maxf(1.0, r / 10.0)
			var x := p_land.x + cos(a) * r
			var z := p_land.z + sin(a) * r
			var h := _ground(x, z)
			if is_nan(h) or h < p_sea + 20.0 or h > p_sea + 60.0:
				continue
			var n: Vector3 = terrain.get_normal(Vector3(x, h, z), 3.0)
			if n.y < 0.75 or n.y > 0.97:
				continue
			return Vector3(x, h, z)
	return Vector3.INF

## Lots of water: a radius 4 brush held on a hillside for 15 s, then 20 s
## to see it all move on and settle.
func _stress_test(land: Vector3, p_sea: float) -> void:
	var hill := _find_hill(land, p_sea)
	if hill == Vector3.INF:
		_log("FAIL: no hillside found")
		return
	var downhill: Vector3 = terrain.get_normal(hill, 3.0)
	downhill = Vector3(downhill.x, 0.0, downhill.z).normalized()
	_look(hill - downhill * 25.0 + Vector3.UP * 30.0, hill + downhill * 20.0)
	var t0 := Time.get_ticks_msec()
	var last := t0
	var poured := 0
	var worst := 0.0
	var last_frame := Time.get_ticks_usec()
	var mx := {"update": 0.0, "flow": 0.0, "upload": 0.0}
	var steps := 0
	var shot := 0
	while Time.get_ticks_msec() - t0 < 35000:
		var pouring := Time.get_ticks_msec() - t0 < 15000
		if pouring:
			poured += terrain.pour_water(hill + Vector3.UP * 5.0, 4.0)
		await get_tree().process_frame
		var now := Time.get_ticks_usec()
		worst = maxf(worst, (now - last_frame) / 1000.0)
		last_frame = now
		var st: Dictionary = terrain.get_water_stats()
		mx.update = maxf(mx.update, st.update_ms)
		mx.flow = maxf(mx.flow, st.flow_ms)
		mx.upload = maxf(mx.upload, st.upload_ms)
		steps += st.flow_steps
		if Time.get_ticks_msec() - last >= 1000:
			last = Time.get_ticks_msec()
			_log("stress t=%.0fs %s: poured %d | points %d awake %d (waiting %d) steps/s %d volume %.0f y %d..%d | bodies %d pages %d dirty %d | worst: frame %.1f update %.2f flow %.2f upload %.2f" % [
				(last - t0) / 1000.0, "pouring" if pouring else "after", poured, st.flow_points, st.flow_awake, st.flow_waiting, steps, st.flow_volume, st.flow_min_y, st.flow_max_y,
				st.bodies.size(), st.pages_used, st.dirty_chunks, worst, mx.update, mx.flow, mx.upload])
			steps = 0
			worst = 0.0
			mx = {"update": 0.0, "flow": 0.0, "upload": 0.0}
			if int((last - t0) / 1000.0) in [5, 15, 25, 34]:
				shot += 1
				await _shot("s%d" % shot)

## A cup built on flat land (a ring wall drawn up from the ground): water
## poured in must stay in it.
func _bowl_test(land: Vector3, p_sea: float) -> void:
	var flat := Vector3.INF
	for r in range(240, 1500, 16):
		for k in maxi(1, r / 10):
			var a := TAU * k / maxf(1.0, r / 10.0)
			var x := land.x + cos(a) * r
			var z := land.z + sin(a) * r
			var h := _ground(x, z)
			if is_nan(h) or h < p_sea + 6.0 or h > p_sea + 50.0:
				continue
			if terrain.get_normal(Vector3(x, h, z), 6.0).y < 0.98:
				continue
			flat = Vector3(x, h, z)
			break
		if flat != Vector3.INF:
			break
	_look(flat + Vector3(-16.0, 22.0, -16.0), flat + Vector3(0.0, 2.0, 0.0))
	await _seconds(1.0)
	for col in [Vector2i(0, 0), Vector2i(7, 0)]:
		var line := ""
		for yy in range(roundi(flat.y) - 4, roundi(flat.y) + 5):
			line += "%d:%.1f " % [yy, terrain.get_density(Vector3(roundi(flat.x) + col.x, yy, roundi(flat.z) + col.y))]
		_log("before, column +%s (ground by raycast %.2f): %s" % [col, _ground(roundi(flat.x) + col.x, roundi(flat.z) + col.y), line])
	var wall_probe := flat + Vector3(7.0, 3.0, 0.0)
	var d0: float = terrain.get_density(wall_probe)
	# A solid base (overlapping spheres over a disc), then a ring wall on it.
	var dabs: Array = []
	for y in [-1.0, 1.0]:
		for dz in range(-10, 11, 2):
			for dx in range(-10, 11, 2):
				if Vector2(dx, dz).length() <= 10.0:
					dabs.append(flat + Vector3(dx, y, dz))
	for y in [3.0, 5.0, 7.0, 9.0]:
		for k in 36:
			var a := TAU * k / 36.0
			dabs.append(flat + Vector3(cos(a) * 7.5, y, sin(a) * 7.5))
	if "--cpu-brushes" in OS.get_cmdline_user_args():
		terrain.gpu_brushes = false
	if "--dab-check" in OS.get_cmdline_user_args():
		# Do brush dabs reach the world (what physics and the water read)?
		for series in [[1, 30, false], [2, 40, false], [1, 30, true]]:
			var per_frame: int = series[0]
			var base := flat + Vector3(24.0 + per_frame * 7.0 + (14.0 if series[2] else 0.0), 1.0, 0.0)
			var spots: Array = []
			for k in series[1]:
				spots.append(base + Vector3(0.0, 0.0, (k - series[1] / 2) * 2.0))
			if series[2]:
				spots.reverse()
			terrain.begin_stroke()
			var m := 0
			for p in spots:
				terrain.apply_brush(p, 2.5, 2.5, 0)
				m += 1
				if m % per_frame == 0:
					await get_tree().process_frame
			terrain.end_stroke()
			await _frames(30)
			var bad: PackedStringArray = []
			for p in spots:
				var d: float = terrain.get_density(p)
				if d < 1.0:
					bad.append("#%d:%.2f" % [spots.find(p), d])
			_log("dab check, %d a frame: %d of %d centres not solid %s (batches waited for so far: %d)" % [per_frame, bad.size(), spots.size(), str(bad), terrain.get_stats().get("gpu_late_reads", -1)])
	terrain.begin_stroke()
	var n := 0
	for p in dabs:
		terrain.apply_brush(p, 2.5, 2.5, 0)
		n += 1
		if n % 14 == 0:
			await get_tree().process_frame
	terrain.end_stroke()
	await _seconds(1.0)
	_log("cup at %s: wall density %.2f -> %.2f; inside floor density %.2f" % [flat, d0, terrain.get_density(wall_probe), terrain.get_density(flat + Vector3(0.0, -0.6, 0.0))])
	await _shot("b1_cup")
	var cx := roundi(flat.x)
	var cz := roundi(flat.z)
	for col in [Vector2i(0, 0), Vector2i(4, 0), Vector2i(7, 0), Vector2i(10, 0)]:
		var line := ""
		for yy in range(roundi(flat.y) - 8, roundi(flat.y) + 9):
			line += "%d:%.1f " % [yy, terrain.get_density(Vector3(cx + col.x, yy, cz + col.y))]
		_log("column +%s: %s" % [col, line])
	var t0 := Time.get_ticks_msec()
	var last := t0
	var shots := {3: "b2_pouring", 8: "b3_after", 15: "b4_later"}
	while Time.get_ticks_msec() - t0 < 16000:
		var t := (Time.get_ticks_msec() - t0) / 1000.0
		if t < 3.0:
			terrain.pour_water(flat + Vector3(0.0, 6.0, 0.0), 3.5, clampf(8.0 * get_process_delta_time() * 0.25, 0.0, 1.0))
		await get_tree().process_frame
		if Time.get_ticks_msec() - last >= 1000:
			last = Time.get_ticks_msec()
			var st: Dictionary = terrain.get_water_stats()
			var outside := 0
			for k in 24:
				var a := TAU * k / 24.0
				for rr in [11.0, 14.0]:
					var q := flat + Vector3(cos(a) * rr, 0.0, sin(a) * rr)
					var g := _ground(q.x, q.z)
					if not is_inf(terrain.get_water_level(Vector3(q.x, g + 0.6, q.z))):
						outside += 1
			var sec := int(round((last - t0) / 1000.0))
			_log("cup t=%ds: inside level %s | outside wet probes %d/48 | flow %d (vol %.0f, y %d..%d) awake %d | bodies %s" % [sec,
				str(snappedf(terrain.get_water_level(flat + Vector3(0.0, 0.6, 0.0)), 0.01)), outside, st.flow_points, st.flow_volume, st.flow_min_y, st.flow_max_y, st.flow_awake, _bodies_line(st)])
			if shots.has(sec):
				await _shot(shots[sec])
			if sec in [1, 3, 8]:
				# Where the water is: inside the cup, in its wall, outside.
				var zones := {"in": [], "wall": [], "out": []}
				for yy in range(roundi(flat.y) - 8, roundi(flat.y) + 10):
					for zz in range(-14, 15):
						for xx in range(-14, 15):
							var q := Vector3(roundi(flat.x) + xx, yy, roundi(flat.z) + zz)
							if is_inf(terrain.get_water_level(q)):
								continue
							var r := Vector2(q.x - flat.x, q.z - flat.z).length()
							zones["in" if r < 4.5 else ("wall" if r < 9.5 else "out")].append(q)
				for zname in zones:
					var list: Array = zones[zname]
					var ys := {}
					for q in list:
						ys[int(q.y)] = ys.get(int(q.y), 0) + 1
					_log("  t=%d %s: %d wet points by height %s%s" % [sec, zname, list.size(), str(ys), "" if list.is_empty() else " e.g. %s (density %.2f)" % [list[0], terrain.get_density(list[0])]])

func _mouse(p_button: MouseButton, p_pressed: bool) -> void:
	var event := InputEventMouseButton.new()
	event.button_index = p_button
	event.pressed = p_pressed
	event.position = get_viewport().get_visible_rect().size * 0.5
	Input.parse_input_event(event)

## The water tool as a player uses it: picked, held down (LMB) on flat
## land for 3 s, then RMB for 3 s.
func _tool_test(land: Vector3, p_sea: float) -> void:
	var flat := Vector3.INF
	for r in range(0, 1500, 16):
		for k in maxi(1, r / 10):
			var a := TAU * k / maxf(1.0, r / 10.0)
			var x := land.x + cos(a) * r
			var z := land.z + sin(a) * r
			var h := _ground(x, z)
			if is_nan(h) or h < p_sea + 12.0 or h > p_sea + 50.0:
				continue
			if terrain.get_normal(Vector3(x, h, z), 4.0).y < 0.97:
				continue
			flat = Vector3(x, h, z)
			break
		if flat != Vector3.INF:
			break
	world.assume_captured = true
	world._set_tool(world.Tool.WATER)
	world.brush_radius = 5.0
	_look(flat + Vector3(-14.0, 18.0, -14.0), flat)
	await _seconds(0.5)
	_log("tool %s, hint: %s" % [world.TOOL_NAMES[world.tool], world._tool_hint()])
	_mouse(MOUSE_BUTTON_LEFT, true)
	await _seconds(3.0)
	_mouse(MOUSE_BUTTON_LEFT, false)
	var st: Dictionary = terrain.get_water_stats()
	_log("after 3 s of LMB: flow %d points (volume %.0f), bodies %s; level at the aim %s" % [st.flow_points, st.flow_volume, _bodies_line(st), str(terrain.get_water_level(flat + Vector3.UP * 0.5))])
	await _shot("t1_poured")
	await _seconds(2.0)
	st = terrain.get_water_stats()
	_log("2 s later: flow %d points (volume %.0f), bodies %s" % [st.flow_points, st.flow_volume, _bodies_line(st)])
	await _shot("t2_settled")
	_mouse(MOUSE_BUTTON_RIGHT, true)
	await _seconds(3.0)
	_mouse(MOUSE_BUTTON_RIGHT, false)
	await _seconds(0.5)
	st = terrain.get_water_stats()
	_log("after 3 s of RMB: flow %d points (volume %.0f), bodies %s" % [st.flow_points, st.flow_volume, _bodies_line(st)])
	await _shot("t3_drained")

## A world dug before the water saw it (saved, then opened again, which
## forgets the water): a pit below sea level must still be dry, a canal
## from the sea wet; a part of the canal dammed off from the sea can be
## drained with the water tool, the open sea can't.
func _reopen_test(land: Vector3, shore: Vector3) -> void:
	var to_sea := Vector3(shore.x - land.x, 0.0, shore.z - land.z).normalized()
	var side := Vector3(-to_sea.z, 0.0, to_sea.x)
	_look(land - to_sea * 30.0 + Vector3.UP * 45.0, land + to_sea * 25.0 + Vector3.DOWN * 8.0)
	await _seconds(1.0)
	var pit: Array = []
	var y := land.y + 2.0
	while y >= sea - 4.0:
		for dx in range(-6, 7, 4):
			for dz in range(-6, 7, 4):
				if Vector2(dx, dz).length() <= 7.0:
					pit.append(Vector3(land.x + dx, y, land.z + dz))
		y -= 3.0
	await _dig(pit, 5.0, 8)
	var from := land + to_sea * 17.0
	var canal: Array = []
	var length := Vector2(shore.x - from.x, shore.z - from.z).length() + 6.0
	var s := 0.0
	while s <= length:
		var c := from + to_sea * s
		for ly in [sea - 3.0, sea + 1.5, sea + 6.0, sea + 10.5]:
			canal.append(Vector3(c.x, ly, c.z))
		s += 3.0
	await _dig(canal, 3.5, 8)
	await _seconds(6.0)
	var pit_bottom := Vector3(land.x, sea - 6.0, land.z)
	var canal_end := from + to_sea * 3.0 + Vector3(0.0, sea - 2.0 - from.y, 0.0)
	var canal_mid := from + to_sea * 12.0 + Vector3(0.0, sea - 2.0 - from.y, 0.0)
	_log("dug this session: pit bottom (density %.2f) water %s, canal end %s, canal middle %s" % [
		terrain.get_density(pit_bottom), str(terrain.get_water_level(pit_bottom)), str(terrain.get_water_level(canal_end)), str(terrain.get_water_level(canal_mid))])
	await _shot("r0_dug")
	terrain.save_world()
	terrain.open_world()
	await _seconds(4.0)
	var st: Dictionary = terrain.get_water_stats()
	_log("opened again: pit bottom water %s (must be dry), canal end %s, canal middle %s (must be wet) | tracked %d" % [
		str(terrain.get_water_level(pit_bottom)), str(terrain.get_water_level(canal_end)), str(terrain.get_water_level(canal_mid)), st.tracked_chunks])
	await _shot("r1_reopened")
	# A dam across the canal near its land end: that end is cut off.
	var dam: Array = []
	var at := from + to_sea * 8.0
	var dy := sea - 5.0
	while dy <= sea + 4.0:
		for k in range(-8, 9, 2):
			dam.append(Vector3(at.x, dy, at.z) + side * k)
		dy += 2.0
	terrain.begin_stroke()
	for p in dam:
		terrain.apply_brush(p, 2.5, 2.5, 0)
	terrain.end_stroke()
	await _seconds(1.0)
	_log("dammed: canal end %s, canal middle %s" % [str(terrain.get_water_level(canal_end)), str(terrain.get_water_level(canal_mid))])
	var line := ""
	for k in range(-8, 9, 2):
		var q := Vector3(at.x, sea - 3.0, at.z) + side * k
		line += "%.1f " % terrain.get_density(q)
	var along := ""
	for k in range(0, 16, 1):
		var q := from + to_sea * k + Vector3(0.0, sea - 3.0 - from.y, 0.0)
		along += "%d:%.1f/%s " % [k, terrain.get_density(q), "w" if not is_inf(terrain.get_water_level(q)) else "-"]
	_log("dam densities across at sea-3: %s | along the canal from its end: %s" % [line, along])
	for sec in 4:
		var t_end := Time.get_ticks_msec() + 1000
		while Time.get_ticks_msec() < t_end:
			terrain.drain_water(canal_end, 4.0, clampf(16.0 * get_process_delta_time() * 0.25, 0.0, 1.0))
			terrain.drain_water(canal_mid, 4.0, clampf(16.0 * get_process_delta_time() * 0.25, 0.0, 1.0))
			await get_tree().process_frame
		st = terrain.get_water_stats()
		_log("draining %ds: canal end %s (cut off: must go down), canal middle %s (the open sea: stays) | bodies %s" % [
			sec + 1, str(terrain.get_water_level(canal_end)), str(terrain.get_water_level(canal_mid)), _bodies_line(st)])
	await _shot("r2_drained")
	# Out at sea: the open sea doesn't drain.
	var out := Vector3.INF
	for r in range(0, 2000, 32):
		for k in maxi(1, r / 16):
			var a := TAU * k / maxf(1.0, r / 16.0)
			var x := start_point.x + cos(a) * r
			var z := start_point.z + sin(a) * r
			var h := _ground(x, z)
			if not is_nan(h) and h < sea - 12.0:
				out = Vector3(x, sea - 2.0, z)
				break
		if out != Vector3.INF:
			break
	if out == Vector3.INF:
		_log("no deep water found")
		return
	_look(out + Vector3(-20.0, 30.0, -20.0), out)
	await _seconds(1.0)
	var before: float = terrain.get_water_level(out)
	var t_out := Time.get_ticks_msec() + 3000
	while Time.get_ticks_msec() < t_out:
		terrain.drain_water(out, 6.0, clampf(16.0 * get_process_delta_time() * 0.25, 0.0, 1.0))
		await get_tree().process_frame
	st = terrain.get_water_stats()
	_log("out at sea %s: level %s before 3 s of draining, %s after (the open sea: must stay) | bodies %s" % [out, str(before), str(terrain.get_water_level(out)), _bodies_line(st)])

## The bodies' state, short.
func _bodies_line(p_stats: Dictionary) -> String:
	var parts: PackedStringArray = []
	for b in p_stats.bodies:
		parts.append("#%d level %.2f vol %.0f/%d%s%s" % [b.tag, b.level, b.volume, b.points, " spills" if b.spills else "", " full" if b.full else ""])
	return "[" + ", ".join(parts) + "]"

## The water brush into a pit dug in flat land: the water must become a
## lake (a body), then spill over the pit's rim when it's full, and drain.
func _pool_test(land: Vector3, p_sea: float) -> void:
	var flat := Vector3.INF
	for r in range(0, 1500, 16):
		for k in maxi(1, r / 10):
			var a := TAU * k / maxf(1.0, r / 10.0)
			var x := land.x + cos(a) * r
			var z := land.z + sin(a) * r
			var h := _ground(x, z)
			if is_nan(h) or h < p_sea + 12.0 or h > p_sea + 50.0:
				continue
			if terrain.get_normal(Vector3(x, h, z), 4.0).y < 0.97:
				continue
			flat = Vector3(x, h, z)
			break
		if flat != Vector3.INF:
			break
	if flat == Vector3.INF:
		_log("FAIL: no flat land found")
		return
	_look(flat + Vector3(-22.0, 26.0, -22.0), flat + Vector3(0.0, -4.0, 0.0))
	await _seconds(0.5)
	# A pit about 20 across and 10 deep (dug from the top down).
	var dabs: Array = []
	var y := flat.y + 3.0
	while y >= flat.y - 6.0:
		for dx in range(-8, 9, 4):
			for dz in range(-8, 9, 4):
				if Vector2(dx, dz).length() <= 9.0:
					dabs.append(Vector3(flat.x + dx, y, flat.z + dz))
		y -= 3.0
	var d_before: float = terrain.get_density(flat + Vector3.DOWN * 3.0)
	await _dig(dabs, 6.0, 8)
	await _seconds(0.5)
	_log("density 3 under the pit's top: %.2f before, %.2f after (%d dabs, first %s)" % [d_before, terrain.get_density(flat + Vector3.DOWN * 3.0), dabs.size(), dabs[0]])
	var bottom := _ground(flat.x, flat.z)
	_log("pit dug at %s: ground %.1f, bottom %.1f" % [flat, flat.y, bottom])
	_look(flat + Vector3(-22.0, 26.0, -22.0), flat + Vector3(0.0, -4.0, 0.0))
	await _seconds(0.3)
	await _shot("p1_pit")
	var t0 := Time.get_ticks_msec()
	var last := t0
	var poured := 0
	var drained := 0
	var worst := 0.0
	var last_frame := Time.get_ticks_usec()
	var mx := {"update": 0.0, "flow": 0.0, "pool": 0.0}
	var shots := {3: "p2_filling", 8: "p3_full", 16: "p4_spilling", 22: "p5_drained"}
	while Time.get_ticks_msec() - t0 < 23000:
		var t := (Time.get_ticks_msec() - t0) / 1000.0
		var phase := "pouring" if t < 16.0 else "draining"
		# As the water tool does at its default strength and radius 5 (a point
		# a second... per brush_strength / 4).
		var amount := clampf(8.0 * get_process_delta_time() * 0.25, 0.0, 1.0)
		if t < 16.0:
			poured += terrain.pour_water(Vector3(flat.x, bottom + 1.0, flat.z), 5.0, amount)
		else:
			drained += terrain.drain_water(Vector3(flat.x, bottom + 1.0, flat.z), 7.0, amount * 2.0)
		await get_tree().process_frame
		var now := Time.get_ticks_usec()
		worst = maxf(worst, (now - last_frame) / 1000.0)
		last_frame = now
		var st: Dictionary = terrain.get_water_stats()
		mx.update = maxf(mx.update, st.update_ms)
		mx.flow = maxf(mx.flow, st.flow_ms)
		mx.pool = maxf(mx.pool, st.pool_ms)
		if Time.get_ticks_msec() - last >= 1000:
			last = Time.get_ticks_msec()
			var sec := int(round((last - t0) / 1000.0))
			_log("pool t=%ds %s: poured %d drained %d | flow %d awake %d vol %.0f | pools %d cand %d drying %d | level at pit %s | bodies %s | worst: frame %.1f update %.2f flow %.2f pool %.2f" % [
				sec, phase, poured, drained, st.flow_points, st.flow_awake, st.flow_volume, st.pools_pending, st.pool_candidates, st.drying,
				str(snappedf(terrain.get_water_level(Vector3(flat.x, bottom + 1.0, flat.z)), 0.01)), _bodies_line(st), worst, mx.update, mx.flow, mx.pool])
			worst = 0.0
			mx = {"update": 0.0, "flow": 0.0, "pool": 0.0}
			if shots.has(sec):
				await _shot(shots[sec])

func _finish() -> void:
	var f := FileAccess.open("user://water_test_report.txt", FileAccess.WRITE)
	if f != null:
		f.store_string("\n".join(report) + "\n")
	_log("report %s" % ProjectSettings.globalize_path("user://water_test_report.txt"))
	await _frames(2)
	get_tree().quit()
