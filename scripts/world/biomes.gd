extends RefCounted
## Biomes: regions of a world with settings of their own. A world's extras
## hold them as a list ("biomes"), each:
##   id      for features' and creatures' "In biomes" (stays as the list
##           changes; the world's own settings, the base biome, are 0)
##   name    shown in the world menu
##   color   its swatch there
##   gen     the generator settings it changes (world_settings.gd keys,
##           store "gen"), over the world's own
##   extra   the other settings it changes (store "extra": the sky's)
## Anything it doesn't change follows the world's own settings (the base
## biome). The terrain's generator lays them out and blends them
## (SculptTerrain.set_biomes(): the base is biome 0, then the list's in
## order); the sky follows the biome you're in (world.gd).

const WorldSettings := preload("res://scripts/menu/world_settings.gd")

const MAX := 8  ## biomes besides the world's own (SculptTerrain's limit)
const BASE_NAME := "The world's own"


static func new_biome(p_list: Array, p_name: String, p_color: Color) -> Dictionary:
	var id := 1
	for b in p_list:
		if b is Dictionary:
			id = maxi(id, int(b.get("id", 0)) + 1)
	return {"id": id, "name": p_name, "color": p_color, "gen": {}, "extra": {}}


## [[name, id]...] for the menu's "In biomes" (the base first).
static func choices(p_extras: Dictionary) -> Array:
	var list := [[BASE_NAME, 0]]
	for b in p_extras.get("biomes", []):
		if b is Dictionary:
			list.append([str(b.get("name", "Biome")), int(b.get("id", 0))])
	return list


## A rule's "biomes" (ids) as the generator's biome numbers, a bit each
## (0: everywhere; ids no longer in the list are left out).
static func mask(p_ids, p_extras: Dictionary) -> int:
	if not p_ids is Array or p_ids.is_empty():
		return 0
	var bits := 0
	if p_ids.has(0):
		bits |= 1
	var list: Array = p_extras.get("biomes", [])
	for i in mini(list.size(), MAX):
		if list[i] is Dictionary and p_ids.has(int(list[i].get("id", -1))):
			bits |= 1 << (i + 1)
	return bits if bits != 0 else 1 << 30  # (only biomes that are gone: nowhere)


## Whether biome number p_biome is in a mask() (0: all are).
static func allows(p_mask: int, p_biome: int) -> bool:
	return p_mask == 0 or (p_mask & (1 << p_biome)) != 0


## Each biome's sky, the generator's order (the base first): the "extra"
## settings that blend (the sky's colors and light, the water's), the
## world's but for what the biome changes.
static func skies(p_extras: Dictionary) -> Array:
	var keys := []
	for entry in WorldSettings.SETTINGS:
		if entry.store == "extra" and entry.group == "Sky" and not WorldSettings.is_world_wide(entry):
			keys.append(entry.key)
	var base := {}
	for key in keys:
		if p_extras.has(key):
			base[key] = p_extras[key]
	var list := [base]
	for b in p_extras.get("biomes", []):
		if b is Dictionary and list.size() <= MAX:
			var sky := base.duplicate()
			var own: Dictionary = b.get("extra", {}) if b.get("extra") is Dictionary else {}
			for key in keys:
				if own.has(key):
					sky[key] = own[key]
			list.append(sky)
	return list


## skies() weighted (SculptTerrain.get_biome_weights()): colors and numbers.
static func blend_sky(p_skies: Array, p_weights: PackedFloat32Array) -> Dictionary:
	var out := {}
	for i in mini(p_skies.size(), p_weights.size()):
		var w := p_weights[i]
		if w <= 0.0:
			continue
		for key in p_skies[i]:
			var v = p_skies[i][key]
			if v is Color:
				out[key] = (out[key] if out.has(key) else Color(0, 0, 0)) + v * w
			elif v is float or v is int:
				out[key] = float(out.get(key, 0.0)) + float(v) * w
	return out


## Gives the terrain the world's biomes (before it opens: part of its generation).
static func register(p_terrain: SculptTerrain, p_extras: Dictionary) -> void:
	var list := []
	for biome in p_extras.get("biomes", []):
		if biome is Dictionary and list.size() < MAX:
			list.append(biome.get("gen", {}))
	p_terrain.set_biomes(list)
