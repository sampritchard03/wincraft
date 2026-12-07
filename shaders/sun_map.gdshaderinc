// The sun's shadow maps' uniforms and lookup, shared by the terrain
// (terrain_shadow.gdshaderinc) and the entities' meshes (entity.gdshader).

// Sun shadow maps (sun_shadows.gd, terrain_sun_map.gdshader): for each texel
// of a square facing the sun, how far its ray from sun_map_origin went before
// meeting the ground (/ sun_map_depth), and past a sky ceiling under that,
// where the light is let in again and how far it then goes. Map 0 is fine and near the camera, map
// 1 coarse and wide. Off (sun_map_on false) until both have been drawn.
uniform bool sun_map_on = false;
uniform sampler2D sun_map0 : filter_nearest;
uniform sampler2D sun_map1 : filter_nearest;
uniform vec3 sun_map_origin0;
uniform vec3 sun_map_origin1;
uniform float sun_map_extent0 = 256.0;
uniform float sun_map_extent1 = 1536.0;
uniform float sun_map_depth0 = 512.0;
uniform float sun_map_depth1 = 1500.0;
uniform vec3 sun_map_right;
uniform vec3 sun_map_up;
uniform float sun_map_size = 512.0;
// The sun's direction the maps were drawn for (sun_shadows.gd): the light's
// own (sun_direction) may move on every frame while they're drawn again.
uniform vec3 sun_map_dir = vec3(0.45, 0.75, 0.35);

// A map texel's depth (0..1 of its map's depth): 12 bits, the high 8 in
// red and the low 4 in green's high half (terrain_sun_map.gdshader).
float sun_map_depth(vec4 p_texel) {
	float g = floor(p_texel.g * 255.0 + 0.5);
	return (floor(p_texel.r * 255.0 + 0.5) * 16.0 + floor(g / 16.0)) / 4095.0;
}

// How much light got through leaves on the way to that depth (green's low
// half, 0..15).
float sun_map_leaf_light(vec4 p_texel) {
	return mod(floor(p_texel.g * 255.0 + 0.5), 16.0) / 15.0;
}

// How lit a point t along a texel's ray (with p_bias of slack) is: before
// its first hit (less what leaves on the way took, if p_leaves), or past a
// sky ceiling (blue: where the light comes in again, alpha: where it next
// meets the ground; terrain_sun_map.gdshader).
float sun_map_lit(vec4 p_texel, float p_depth, float t, float p_bias, bool p_leaves) {
	if (t - p_bias <= sun_map_depth(p_texel) * p_depth) {
		return p_leaves ? sun_map_leaf_light(p_texel) : 1.0;
	}
	return t + p_bias >= p_texel.b * p_depth && t - p_bias <= p_texel.a * p_depth ? 1.0 : 0.0;
}

// One map's verdict at p (1 lit, 0 shadow, between at an edge): four texels
// around it compared and blended (so edges are smooth, not texel squares).
// r_covered: whether p is inside the map at all. p_leaves: whether leaves
// in the way shade it (not for leaves themselves: see sun_shadow()).
// (p_map picks sun_map0 or sun_map1 here, rather than the sampler being
// passed in: Mali's compiler got the sampler argument wrong, darkening
// everything.)
float sun_map_lookup(int p_map, vec3 p_origin, float p_extent, float p_depth, vec3 p, vec3 sun, float p_bias, bool p_leaves, out bool r_covered) {
	vec3 rel = p - p_origin;
	vec2 uv = vec2(dot(rel, sun_map_right), dot(rel, sun_map_up)) / p_extent + 0.5;
	float t = -dot(rel, normalize(sun_map_dir)); // how far along its texel's ray p is (sun: unused, the light's)
	r_covered = all(greaterThan(uv, vec2(0.01))) && all(lessThan(uv, vec2(0.99))) && t > 0.0 && t < p_depth;
	if (!r_covered) {
		return 1.0;
	}
	vec2 texel = uv * sun_map_size - 0.5;
	vec2 b = floor(texel);
	vec2 f = texel - b;
	ivec2 c = ivec2(b);
	int last = int(sun_map_size) - 1;
	float lit[4];
	for (int k = 0; k < 4; k++) {
		ivec2 q = clamp(c + ivec2(k & 1, k >> 1), ivec2(0), ivec2(last));
		vec4 texel = p_map == 0 ? texelFetch(sun_map0, q, 0) : texelFetch(sun_map1, q, 0);
		lit[k] = sun_map_lit(texel, p_depth, t, p_bias, p_leaves);
	}
	return mix(mix(lit[0], lit[1], f.x), mix(lit[2], lit[3], f.x), f.y);
}
