extends RefCounted
## The sky as a little solar system (the world's Orbits tab): suns, planets
## and moons on a map (x across, y down, z up out of it: an orbit may be
## tilted off the map's plane), moving either in fixed circles round what they
## orbit, or by real gravity between all of them (n-body: it can turn
## chaotic; bodies that touch merge). One body is the world you stand on
## ("home"); it turns once every orbit_spin seconds, and what's above you
## is worked out from that (day_cycle.gd: the sky, the light, your gravity).
##
## A body (the extras' "orbit_bodies", a Dictionary each):
##   id, name, color, radius (map units), mass
##   parent  the id it starts out orbiting (0: none, it stands at x, y)
##   distance, angle (degrees), clockwise: where on its orbit it starts
##   inclination, node (degrees): the orbit tilted this far off the map's
##           plane, about the line through its parent at angle node (0, 0:
##           flat on the map)
##   x, y, z where a body orbiting nothing is
##   mesh_tilt, mesh_turn (degrees), mesh_spin (seconds a turn; 0: still):
##           a mesh body's (sky_meshes.gd) own orientation
##   shines  a sun: gives light (brightness: 1 is the usual daylight from
##           LIGHT_DISTANCE away; twice as far, a quarter), and colors the
##           sky while it's up (sky_color, horizon_color, sunset_color,
##           ambient)
##   shape   how it looks in the sky (WorldSettings.SKY_BODIES)
##   cloud   a nebula or asteroid field round it (sky_clouds.gd KINDS' id;
##           0: none), of radius cloud_radius (map units) and cloud_color;
##           cloud_tilt, cloud_turn (degrees): a belt's plane tipped off
##           its orbit's; cloud_spin: seconds its pieces take to go round
##           once (0: still)
## Gravity mode starts every body on a circular orbit round its parent, so
## both modes start from the same map; after that, gravity takes over.
##
## Time: t is seconds of the system (the game's, times orbit_speed).

## Gravity's strength (map units, seconds): a planet 400 out from a 1000
## mass sun goes round in about 40 minutes.
const G := 0.44
const LIGHT_DISTANCE := 400.0
const MAX_STEP := 0.1  # seconds of simulation a step, at most
const MAX_STEPS_A_FRAME := 4000

var bodies: Array = []  # the settings (copies, filled in from defaults)
var home_id := 0
var motion := 0  # 0 fixed circles, 1 gravity
var spin := 600.0  # seconds the home world takes to turn once
var spin0 := 0.0  # its turn at t = 0 (radians): it starts in the morning
var t := 0.0
## Gravity's state, a Dictionary per body still there: {id, p (Vector3),
## v, mass, radius}. (Fixed circles: worked out from t.)
var state: Array = []
var _by_id := {}  # id -> settings


static func default_bodies() -> Array:
	return [
		{"id": 1, "name": "Sun", "parent": 0, "x": 0.0, "y": 0.0, "radius": 8.0, "mass": 1000.0, "color": Color(1.0, 0.92, 0.7),
			"shines": true, "brightness": 1.0, "shape": 1,
			"sky_color": Color(0.45, 0.62, 0.88), "horizon_color": Color(0.78, 0.84, 0.9), "sunset_color": Color(0.98, 0.55, 0.32), "ambient": 0.45},
		{"id": 2, "name": "Your world", "parent": 1, "distance": 400.0, "angle": 0.0, "radius": 6.0, "mass": 20.0, "color": Color(0.35, 0.6, 0.4), "shape": 2},
		# (Tilted a little, as ours is: an eclipse only now and then, not every new moon.)
		{"id": 3, "name": "Moon", "parent": 2, "distance": 30.0, "angle": 90.0, "inclination": 5.0, "node": 30.0, "radius": 0.6, "mass": 0.3, "color": Color(0.9, 0.92, 1.0), "shape": 2},
	]


## A new body's settings (p_kind "star", "planet", "moon"), orbiting p_parent.
static func new_body(p_list: Array, p_kind: String, p_parent: int) -> Dictionary:
	var id := 1
	for b in p_list:
		id = maxi(id, int(b.get("id", 0)) + 1)
	var b := {"id": id, "parent": p_parent, "distance": 200.0, "angle": randf() * 360.0, "x": 300.0, "y": 0.0, "z": 0.0, "clockwise": false,
		"inclination": 0.0, "node": 0.0}
	match p_kind:
		"star":
			b.merge({"name": "Star %d" % id, "radius": 6.0, "mass": 600.0, "color": Color(1.0, 0.7, 0.5), "shines": true, "brightness": 0.6, "shape": 1,
				"sky_color": Color(0.6, 0.45, 0.7), "horizon_color": Color(0.9, 0.7, 0.75), "sunset_color": Color(1.0, 0.4, 0.3), "ambient": 0.35})
			if p_parent == 0:
				b.x = 900.0
		"planet":
			b.merge({"name": "Planet %d" % id, "radius": 4.0, "mass": 8.0, "color": Color.from_hsv(randf(), 0.5, 0.8), "shape": 2})
		_:
			b.merge({"name": "Moon %d" % id, "radius": 0.5, "mass": 0.1, "distance": 20.0, "color": Color(0.8, 0.8, 0.85), "shape": 2})
	return b


## The settings with every key there.
static func filled(p_body: Dictionary) -> Dictionary:
	var b := {"id": 0, "name": "Body", "parent": 0, "distance": 100.0, "angle": 0.0, "clockwise": false, "x": 0.0, "y": 0.0, "z": 0.0,
		"inclination": 0.0, "node": 0.0, "mesh_tilt": 0.0, "mesh_turn": 0.0, "mesh_spin": 60.0,
		"radius": 2.0, "mass": 1.0, "color": Color.WHITE, "shines": false, "brightness": 1.0, "shape": 2,
		"sky_color": Color(0.45, 0.62, 0.88), "horizon_color": Color(0.78, 0.84, 0.9), "sunset_color": Color(0.98, 0.55, 0.32), "ambient": 0.45,
		"cloud": 0, "cloud_radius": 40.0, "cloud_color": Color(0.55, 0.4, 0.85), "cloud_tilt": 0.0, "cloud_turn": 0.0, "cloud_spin": 600.0}
	b.merge(p_body, true)
	return b


## From the world's extras.
func setup(p_extras: Dictionary) -> void:
	bodies.clear()
	_by_id.clear()
	var list = p_extras.get("orbit_bodies")
	if not list is Array or (list as Array).is_empty():
		list = default_bodies()
	for b in list:
		if b is Dictionary:
			var f := filled(b)
			bodies.append(f)
			_by_id[int(f.id)] = f
	home_id = int(p_extras.get("orbit_home", 2))
	if not _by_id.has(home_id):
		home_id = int(bodies[0].id) if bodies.size() < 2 else int(bodies[1].id)
	motion = int(p_extras.get("orbit_motion", 0))
	spin = maxf(float(p_extras.get("orbit_spin", 600.0)), 1.0)
	reset()


## Back to the map's layout, t = 0.
func reset() -> void:
	t = 0.0
	state.clear()
	for b in bodies:
		state.append({"id": int(b.id), "p": layout_position(b, 0.0), "v": layout_velocity(b), "mass": float(b.mass), "radius": float(b.radius)})
	# (The whole system holds still: no drifting off the map.)
	var momentum := Vector3.ZERO
	var mass := 0.0
	for s in state:
		momentum += s.v * s.mass
		mass += s.mass
	if mass > 0.0:
		for s in state:
			s.v -= momentum / mass
	# The home world starts turned so its brightest sun is rising.
	spin0 = 0.0
	var star := brightest_star()
	if not star.is_empty():
		var rel: Vector3 = position_of(int(star.id)) - position_of(home_id)
		spin0 = Vector2(rel.x, rel.y).angle() - PI / 2.0 + 0.45


## A string that changes when anything that moves things changes (a saved
## state from different settings isn't used).
func signature() -> String:
	var parts := [motion]
	for b in bodies:
		parts.append([b.id, b.parent, b.distance, b.angle, b.clockwise, b.x, b.y, b.radius, b.mass])
		if float(b.z) != 0.0 or float(b.inclination) != 0.0:
			parts.append([b.z, b.inclination, b.node])  # (old flat maps keep their signature)
	return str(parts).md5_text()


func _period(p_body: Dictionary) -> float:
	var parent: Dictionary = _by_id.get(int(p_body.parent), {})
	if parent.is_empty():
		return 0.0
	var r := maxf(float(p_body.distance), 0.01)
	return TAU * sqrt(r * r * r / (G * (float(parent.mass) + float(p_body.mass))))


## A body's orbit's plane: its flat circle (x, y) tilted into place.
static func orbit_basis(p_body: Dictionary) -> Basis:
	return Basis(Vector3.BACK, deg_to_rad(float(p_body.get("node", 0.0)))) * Basis(Vector3.RIGHT, deg_to_rad(float(p_body.get("inclination", 0.0))))


## A body's cloud's own space in the map's (sky_clouds.gd: a belt flat in
## its x, y), turned on by p_t (its pieces going round).
func cloud_basis(p_body: Dictionary, p_t: float) -> Basis:
	var spin := float(p_body.get("cloud_spin", 0.0))
	var turn := TAU * p_t / spin if spin > 0.0 else 0.0
	return orbit_basis(p_body) * Basis(Vector3.BACK, deg_to_rad(float(p_body.get("cloud_turn", 0.0)))) 			* Basis(Vector3.RIGHT, deg_to_rad(float(p_body.get("cloud_tilt", 0.0)))) * Basis(Vector3.BACK, turn)


## Where a body is on its fixed circle at p_t (its parent's, plus its own).
func layout_position(p_body: Dictionary, p_t: float, p_depth := 0) -> Vector3:
	var parent: Dictionary = _by_id.get(int(p_body.parent), {})
	if parent.is_empty() or p_depth > 32:
		return Vector3(float(p_body.x), float(p_body.y), float(p_body.get("z", 0.0)))
	var period := _period(p_body)
	var turn := TAU * p_t / period if period > 0.0 else 0.0
	var angle := deg_to_rad(float(p_body.angle)) + (-turn if p_body.clockwise else turn)
	var flat := Vector3(cos(angle), sin(angle), 0.0) * float(p_body.distance)
	return layout_position(parent, p_t, p_depth + 1) + orbit_basis(p_body) * flat


## Its speed on that circle at t = 0 (and its parent's).
func layout_velocity(p_body: Dictionary, p_depth := 0) -> Vector3:
	var parent: Dictionary = _by_id.get(int(p_body.parent), {})
	if parent.is_empty() or p_depth > 32:
		return Vector3.ZERO
	var period := _period(p_body)
	var speed := TAU * float(p_body.distance) / period if period > 0.0 else 0.0
	var angle := deg_to_rad(float(p_body.angle)) + (-PI / 2.0 if p_body.clockwise else PI / 2.0)
	var along := orbit_basis(p_body) * Vector3(cos(angle), sin(angle), 0.0)
	return layout_velocity(parent, p_depth + 1) + along * speed


func settings_of(p_id: int) -> Dictionary:
	return _by_id.get(p_id, {})


func _state_of(p_id: int) -> Dictionary:
	for s in state:
		if s.id == p_id:
			return s
	return {}


## Whether a body is still there (gravity: it may have merged into another).
func has_body(p_id: int) -> bool:
	return motion == 0 and _by_id.has(p_id) or not _state_of(p_id).is_empty()


func position_of(p_id: int) -> Vector3:
	if motion == 0:
		return layout_position(_by_id[p_id], t) if _by_id.has(p_id) else Vector3.ZERO
	var s := _state_of(p_id)
	return s.p if not s.is_empty() else Vector3.ZERO


func mass_of(p_id: int) -> float:
	if motion == 0:
		return float(_by_id.get(p_id, {}).get("mass", 0.0))
	return float(_state_of(p_id).get("mass", 0.0))


func radius_of(p_id: int) -> float:
	if motion == 0:
		return float(_by_id.get(p_id, {}).get("radius", 0.0))
	return float(_state_of(p_id).get("radius", 0.0))


## The ids of the bodies there now.
func ids() -> Array:
	var out := []
	if motion == 0:
		for b in bodies:
			out.append(int(b.id))
	else:
		for s in state:
			out.append(int(s.id))
	return out


func brightest_star() -> Dictionary:
	var best := {}
	var most := -1.0
	var home := position_of(home_id)
	for id in ids():
		var b: Dictionary = _by_id[id]
		if b.shines and id != home_id:
			var d := maxf(position_of(id).distance_to(home), 0.01)
			var light := float(b.brightness) / (d * d)
			if light > most:
				most = light
				best = b
	return best


## The home world's turn now (radians).
func spin_angle() -> float:
	return spin0 + TAU * t / spin


## Runs the system on p_seconds.
func advance(p_seconds: float) -> void:
	if motion == 0:
		t += p_seconds
		return
	var left := p_seconds
	var steps := 0
	while left > 1e-6 and steps < MAX_STEPS_A_FRAME:
		var dt := minf(_safe_step(), left)
		_step(dt)
		t += dt
		left -= dt
		steps += 1
	t += left  # (only if it ran out of steps)


## A step short enough for the closest, fastest pair.
func _safe_step() -> float:
	var dt := MAX_STEP
	for i in state.size():
		for j in range(i + 1, state.size()):
			var a: Dictionary = state[i]
			var b: Dictionary = state[j]
			var d := maxf(a.p.distance_to(b.p), 1e-3)
			var m := maxf(a.mass + b.mass, 1e-6)
			dt = minf(dt, 0.02 * sqrt(d * d * d / (G * m)))
	return maxf(dt, 1e-4)


func _accelerations() -> Array:
	var acc := []
	acc.resize(state.size())
	acc.fill(Vector3.ZERO)
	for i in state.size():
		for j in range(i + 1, state.size()):
			var a: Dictionary = state[i]
			var b: Dictionary = state[j]
			var rel: Vector3 = b.p - a.p
			var d2 := maxf(rel.length_squared(), 1e-4)
			var pull := rel / sqrt(d2) * G / d2
			acc[i] += pull * b.mass
			acc[j] -= pull * a.mass
	return acc


## One leapfrog step (kick, drift, kick), then merges what touches.
func _step(p_dt: float) -> void:
	var acc := _accelerations()
	for i in state.size():
		state[i].v += acc[i] * p_dt * 0.5
		state[i].p += state[i].v * p_dt
	acc = _accelerations()
	for i in state.size():
		state[i].v += acc[i] * p_dt * 0.5
	_merge()


## Bodies that touch become one: their masses and momentum together, the
## bigger's look (the home world always survives as itself).
func _merge() -> void:
	var i := 0
	while i < state.size():
		var j := i + 1
		var merged := false
		while j < state.size():
			var a: Dictionary = state[i]
			var b: Dictionary = state[j]
			if a.p.distance_to(b.p) < a.radius + b.radius:
				var keep := a
				var lose := b
				if b.id == home_id or (a.id != home_id and b.mass > a.mass):
					keep = b
					lose = a
				var mass: float = a.mass + b.mass
				keep.p = (a.p * a.mass + b.p * b.mass) / maxf(mass, 1e-6)
				keep.v = (a.v * a.mass + b.v * b.mass) / maxf(mass, 1e-6)
				keep.radius = pow(pow(a.radius, 3.0) + pow(b.radius, 3.0), 1.0 / 3.0)
				keep.mass = mass
				state.erase(lose)
				merged = true
				break
			j += 1
		if not merged:
			i += 1


## For saving (and sending to those joining).
func save_state() -> Dictionary:
	var list := []
	for s in state:
		list.append([s.id, s.p.x, s.p.y, s.p.z, s.v.x, s.v.y, s.v.z, s.mass, s.radius])
	return {"t": t, "sig": signature(), "state": list}


## A saved state, if it's from these settings (else the layout, at its t).
func load_state(p_saved: Dictionary) -> void:
	if p_saved.is_empty():
		return
	t = float(p_saved.get("t", 0.0))
	if motion == 1 and p_saved.get("sig", "") == signature() and p_saved.get("state") is Array:
		state.clear()
		for s in p_saved.state:
			if s.size() >= 9:
				state.append({"id": int(s[0]), "p": Vector3(s[1], s[2], s[3]), "v": Vector3(s[4], s[5], s[6]), "mass": float(s[7]), "radius": float(s[8])})
			else:  # (saved when orbits were flat)
				state.append({"id": int(s[0]), "p": Vector3(s[1], s[2], 0.0), "v": Vector3(s[3], s[4], 0.0), "mass": float(s[5]), "radius": float(s[6])})
	elif motion == 1:
		t = 0.0  # (different settings: from the map again)
