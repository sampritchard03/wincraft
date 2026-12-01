shader_type spatial;
render_mode unshaded, cull_back, depth_draw_opaque;

// Entities' meshes (imported .glb models: entity.gd): their vertex colours,
// lit as the terrain is (terrain.gdshader): the sun with the terrain's sun
// shadow maps, the sky's ambient light, and haze far off. One material for
// every entity; world.gd copies the terrain's lighting into it each frame.
//
// Vertex colours are linear (as glTF keeps them); painting converts the
// brush's colour to linear before it lays it down (DensityBody3D).

#include "res://shaders/sun_map.gdshaderinc"

uniform vec3 sun_direction = vec3(0.45, 0.75, 0.35);
uniform vec3 sun_color : source_color = vec3(1.0, 0.94, 0.82);
uniform vec3 sky_color : source_color = vec3(0.45, 0.62, 0.88);
uniform vec3 horizon_color : source_color = vec3(0.78, 0.84, 0.9);
uniform float ambient_strength : hint_range(0.0, 1.0) = 0.45;
uniform bool shadows_on = true;
// Haze: fully the horizon's colour at this distance (the terrain's view distance).
uniform float haze_far = 3000.0;
// Selected (world.gd): tinted like the selected ground.
instance uniform float highlight = 0.0;
uniform vec3 selection_tint : source_color = vec3(1.0, 0.55, 0.12);

varying vec3 world_position;
varying vec3 world_normal;

void vertex() {
	world_position = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
	world_normal = normalize((MODEL_MATRIX * vec4(NORMAL, 0.0)).xyz);
}

void fragment() {
	vec3 sun = normalize(sun_direction);
	vec3 n = normalize(world_normal);
	vec3 albedo = COLOR.rgb;
	if (highlight > 0.0) {
		albedo = mix(albedo, selection_tint, (0.45 + 0.12 * sin(TIME * 4.0)) * highlight);
	}
	float diffuse = max(dot(n, sun), 0.0);
	float shadow = 1.0;
	if (shadows_on && diffuse > 0.0 && sun_map_on) {
		// As the terrain's (sun_map_shadow()), less the bodies' own shadows.
		float ndl = max(diffuse, 0.05);
		float slope = min(sqrt(1.0 - ndl * ndl) / ndl, 4.0);
		vec3 p = world_position + n * 0.3;
		bool covered;
		float texel0 = sun_map_extent0 / sun_map_size;
		shadow = sun_map_lookup(0, sun_map_origin0, sun_map_extent0, sun_map_depth0, p, sun, texel0 * (1.0 + slope) + 0.5, covered);
		if (!covered) {
			float texel1 = sun_map_extent1 / sun_map_size;
			shadow = sun_map_lookup(1, sun_map_origin1, sun_map_extent1, sun_map_depth1, p, sun, texel1 * (1.0 + slope) + 0.5, covered);
		}
	}
	vec3 sky_light = mix(horizon_color * 0.5, sky_color, 0.5 + 0.5 * n.y) * ambient_strength;
	vec3 color = albedo * (sun_color * diffuse * shadow + sky_light);
	float distance = length(world_position - CAMERA_POSITION_WORLD);
	ALBEDO = mix(color, horizon_color, smoothstep(0.5 * haze_far, haze_far, distance));
}
