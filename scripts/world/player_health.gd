extends Node
## Survival: the player's hit points. Hurt by what attacks (queschigs:
## chiggin.gd) and by long falls; back slowly once unhurt a while; at none,
## back to the world's spawn (what's in the inventory is kept), full again.
##
## A sword held up (world.gd survival_blocking: the right button) stops a
## hit from in front all but BLOCKED_TAKES of it, and knocks the attacker
## back (BLOCK_KNOCK) instead of the player.
##
## Hits knock the player along (knockback, which world.gd's _walk() adds to
## walking and lets fade). The HUD shows the hit points (hud.gd) and
## flashes red with each hurt (flash).

const MAX_HP := 20.0
const REGEN := 0.5  # hit points a second, once unhurt REGEN_WAIT
const REGEN_WAIT := 6.0
const INVULNERABLE := 0.5  # seconds after a hit when another does nothing
const BLOCKED_TAKES := 0.15  # of a hit stopped by a sword
const BLOCK_ANGLE := 0.3  # how far in front (the dot of look and the way to it) a block covers
const BLOCK_KNOCK := 9.0  # how hard a blocked attacker's knocked back (player heights a second)
## Falling: a fall up to SAFE_FALL jump heights hurts nothing; each jump's
## height past it, FALL_HURT.
const SAFE_FALL := 3.0
const FALL_HURT := 2.0

var world: Node  # world.gd
var hp := MAX_HP
var knockback := Vector3.ZERO  # (world units a second: _walk() adds it, fading)
var flash := 0.0  # 1 as it's hurt, fading (hud.gd)
var deaths := 0
var _since_hurt := 1e9
var _fall_speed := 0.0  # the fastest it's fallen since last on the ground

signal hurt_taken(amount: float, blocked: bool)
signal died


func _init(p_world: Node) -> void:
	name = "PlayerHealth"
	world = p_world


## Hurt by p_amount from something at p_from (null: no direction, a fall),
## knocked along p_push (world units a second). Returns what it took
## (0: blocked all, or too soon after the last hit). p_attacker (a body) is
## knocked back if a sword blocks it.
func hurt(p_amount: float, p_from = null, p_push := Vector3.ZERO, p_attacker: Node3D = null) -> float:
	if not world.survival or p_amount <= 0.0 or hp <= 0.0:
		return 0.0
	if _since_hurt < INVULNERABLE:
		return 0.0
	var blocked := false
	if p_from is Vector3 and world.survival_blocking:
		var to: Vector3 = (p_from as Vector3) - world.camera.global_position
		to.y *= 0.3  # (low or high, it's still in front)
		if to.length_squared() > 1e-6 and to.normalized().dot(world.aim_dir()) > BLOCK_ANGLE:
			blocked = true
	var taken := p_amount * (BLOCKED_TAKES if blocked else 1.0)
	if blocked:
		p_push *= 0.2
		if p_attacker is DensityBody3D:
			var away: Vector3 = p_attacker.global_position - world.camera.global_position
			away = Vector3(away.x, 0.0, away.z).normalized() + Vector3.UP * 0.4
			(p_attacker as DensityBody3D).apply_central_impulse(away * BLOCK_KNOCK * world.player_height * 0.25 * (p_attacker as DensityBody3D).mass)
	hp = maxf(hp - taken, 0.0)
	_since_hurt = 0.0
	knockback += p_push
	flash = 1.0 if not blocked else 0.35
	hurt_taken.emit(taken, blocked)
	if hp <= 0.0:
		_die()
	return taken


## Each physics frame (world.gd _walk(), walking in survival): p_on_floor,
## p_vertical (its speed up). A landing after a long fall hurts.
func step(p_delta: float, p_on_floor: bool, p_vertical: float) -> void:
	_since_hurt += p_delta
	if hp > 0.0 and hp < MAX_HP and _since_hurt > REGEN_WAIT:
		hp = minf(hp + REGEN * p_delta, MAX_HP)
	flash = maxf(flash - p_delta * 2.5, 0.0)
	knockback = knockback.move_toward(Vector3.ZERO, knockback.length() * 6.0 * p_delta + world.player_height * p_delta)
	if not p_on_floor:
		_fall_speed = maxf(_fall_speed, -p_vertical)
		return
	if _fall_speed > 0.0:
		# How many jumps high it fell from (v^2 / 2g against a jump's).
		var size_scale: float = world.player_height / world.BASE_PLAYER_HEIGHT
		var jump: float = world.jump_speed * size_scale
		var heights := (_fall_speed * _fall_speed) / (jump * jump)
		_fall_speed = 0.0
		if heights > SAFE_FALL and world.survival:
			_since_hurt = INVULNERABLE  # (a fall isn't stopped by the last hit's grace)
			hurt(roundf((heights - SAFE_FALL) * FALL_HURT))


func _die() -> void:
	deaths += 1
	died.emit()
	world._notify("You died: back at the start")
	world.survival_blocking = false
	world.respawn(world.world_spawn())
	hp = MAX_HP
	knockback = Vector3.ZERO
	_fall_speed = 0.0
	_since_hurt = 1e9


## Back to full (a new world, or leaving survival).
func reset() -> void:
	hp = MAX_HP
	knockback = Vector3.ZERO
	flash = 0.0
	_fall_speed = 0.0


func to_dict() -> Dictionary:
	return {"hp": hp}


func from_dict(p_saved: Dictionary) -> void:
	hp = clampf(float(p_saved.get("hp", MAX_HP)), 1.0, MAX_HP)
