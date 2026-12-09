shader_type spatial;
render_mode unshaded, cull_back, depth_draw_opaque;

// Entities' meshes (imported .glb models: entity.gd): their vertex colours,
// lit as the terrain is (terrain.gdshader): the sun with the terrain's sun
// shadow maps, the sky's ambient light, and haze far off. One material for
// every entity; world.gd copies the terrain's lighting into it each frame.
//
// Vertex colours are linear (as glTF keeps them); painting converts the
// brush's colour to linear before it lays it down (DensityBody3D). Lit too by
// star blocks near by (glow_lights.gdshaderinc).
//
// Painted faces (SculptMesh): one colour each, or a block, drawn with its
// texture projected along the axis the face looks down most, in the model's
// rest space (CUSTOM1: rest position), so it stays put on the model as it
// moves; as big as on the ground. A face's paint is CUSTOM0 on its first
// corner, read flat (the GPU takes a flat value from a face's first
// vertex): rgb its colour, w 0 unpainted (the vertex colours), 1 a colour,
// the block + 2. Star glows,
// sky shows the sky (as on the ground: terrain.gdshader).

#include "res://shaders/sun_map.gdshaderinc"
#include "res://shaders/glow_lights.gdshaderinc"

uniform vec3 sun_direction = vec3(0.45, 0.75, 0.35);
uniform vec3 sun_color : source_color = vec3(1.0, 0.94, 0.82);
uniform vec3 sky_color : source_color = vec3(0.45, 0.62, 0.88);
uniform vec3 horizon_color : source_color = vec3(0.78, 0.84, 0.9);
uniform float ambient_strength : hint_range(0.0, 1.0) = 0.45;
uniform float shade_light : hint_range(0.0, 1.0) = 0.0; // (terrain.gdshader's)
uniform vec4 block_looks[24]; // (terrain.gdshader's: shine, its power, facets, glow)
uniform bool shadows_on = true;
uniform bool sun_shadows_on = true; // (graphics settings: terrain.gdshader's)
// Haze: fully the horizon's colour at this distance (the terrain's view distance).
uniform float haze_far = 3000.0;
// Selected (world.gd): tinted like the selected ground.
instance uniform float highlight = 0.0;
uniform vec3 selection_tint : source_color = vec3(1.0, 0.55, 0.12);
// The terrain's (world.gd copies them).
uniform sampler2DArray block_textures : source_color, filter_nearest_mipmap, repeat_enable;
uniform float texture_size = 8.0;
const int MAT_STAR = 8; // VoxelWorld's
const int MAT_SKY = 9;
const float STAR_SELF = 1.3; // terrain.gdshader's

// Water (world.gd copies the terrain's): what's under the water's surface
// is seen through it, as the terrain's ground is (terrain.gdshader's
// sea_view()): fading into the water's colour the more water's in between.
uniform vec3 water_tint : source_color = vec3(0.24, 0.42, 0.86);
uniform float water_clarity = 7.0;
uniform float water_light = 1.0;
// The surface of the water the camera is in, or -1e9 (it isn't).
uniform float camera_water = -1e9;
// The surface of the water this is in (creature.gd), or -1e9. (A
// multimesh's instances (critters.gd's fish): INSTANCE_CUSTOM.x, in
// entity.gd's "multi" variant.)
instance uniform float water_surface = -1e9;
varying float surface;

varying vec3 world_position;
varying vec3 world_normal;
varying vec3 rest_position; // texture space: world units at rest
varying flat vec4 face_paint;

// Dying (death_effect.gd): the mesh decimated by snapping its vertices to
// a grid this coarse (its own units; faces that collapse vanish), and
// shrunk to nothing by vanish (0 .. 1). Free on the GPU.
instance uniform float decimate = 0.0;
instance uniform float vanish = 0.0;
instance uniform vec4 tint = vec4(0.0);
instance uniform float angry = 0.0;
// Glowing (a frog that ate a starchild, starfolk: critters.gd): rgb its
// light, a how much; it shines by itself.
instance uniform vec4 glow = vec4(0.0);

void vertex() {
	if (decimate > 0.0) {
		VERTEX = floor(VERTEX / decimate + 0.5) * decimate;
	}
	VERTEX *= 1.0 - vanish;
	world_position = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
	world_normal = normalize((MODEL_MATRIX * vec4(NORMAL, 0.0)).xyz);
	rest_position = CUSTOM1.xyz * length(MODEL_MATRIX[0].xyz);
	face_paint = CUSTOM0;
	surface = water_surface; // (the instance's)
}

void fragment() {
	vec3 sun = normalize(sun_direction);
	vec3 n = normalize(world_normal);
	vec3 albedo = face_paint.w > 0.5 ? face_paint.rgb : COLOR.rgb;
	int kind = face_paint.w > 1.5 ? int(face_paint.w - 2.0 + 0.5) : -1;
	if (kind >= 0) {
		// The face's own axis (it's flat: the same all over it).
		vec3 p = rest_position / texture_size;
		vec3 a = abs(cross(dFdx(rest_position), dFdy(rest_position)));
		vec2 uv = a.x >= a.y && a.x >= a.z ? vec2(p.z, -p.y) : (a.y >= a.z ? vec2(p.x, p.z) : vec2(-p.x, -p.y));
		albedo = texture(block_textures, vec3(uv, float(kind))).rgb;
	}
	// Tinted (creatures: a baby chig's yellow, chiggin.gd): towards tint's
	// colour by its alpha, keeping how light it was (black eyes stay black).
	if (tint.a > 0.0) {
		float light = dot(albedo, vec3(0.299, 0.587, 0.114));
		albedo = mix(albedo, tint.rgb * mix(0.15, 1.0, smoothstep(0.01, 0.12, light)), tint.a);
	}
	// Angry (a creature with no angry shape key or animation of its own yet:
	// creature.gd): a red flush, pulsing.
	if (angry > 0.0) {
		albedo = mix(albedo, vec3(0.9, 0.05, 0.02) * (0.5 + 0.5 * dot(albedo, vec3(0.333))), angry * (0.3 + 0.12 * sin(TIME * 9.0)));
	}
	if (highlight > 0.0) {
		albedo = mix(albedo, selection_tint, (0.45 + 0.12 * sin(TIME * 4.0)) * highlight);
	}
	float diffuse = max(dot(n, sun), 0.0);
	float shadow = 1.0;
	if (shadows_on && sun_shadows_on && diffuse > 0.0 && sun_map_on) {
		// As the terrain's (sun_map_shadow()), less the bodies' own shadows.
		float ndl = max(diffuse, 0.05);
		float slope = min(sqrt(1.0 - ndl * ndl) / ndl, 4.0);
		vec3 p = world_position + n * 0.3;
		bool covered;
		float texel0 = sun_map_extent0 / sun_map_size;
		shadow = sun_map_lookup(0, sun_map_origin0, sun_map_extent0, sun_map_depth0, p, sun, texel0 * (1.0 + slope) + 0.5, true, covered);
		if (!covered) {
			float texel1 = sun_map_extent1 / sun_map_size;
			shadow = sun_map_lookup(1, sun_map_origin1, sun_map_extent1, sun_map_depth1, p, sun, texel1 * (1.0 + slope) + 0.5, true, covered);
		}
	}
	shadow = mix(shadow, 1.0, shade_light);
	vec3 sky_light = mix(horizon_color * 0.5, sky_color, 0.5 + 0.5 * n.y) * ambient_strength;
	vec3 glow_light = glow_light_at(world_position, n);
	vec3 color = albedo * (sun_color * diffuse * shadow + sky_light + glow_light);
	vec4 look = kind >= 0 ? block_looks[clamp(kind, 0, 19)] : vec4(0.0);
	if (look.x > 0.0) {
		// Shine (as the terrain's).
		vec3 v = normalize(CAMERA_POSITION_WORLD - world_position);
		float facing = max(dot(n, v), 0.0);
		float sun_spot = diffuse > 0.0 ? pow(max(dot(n, normalize(sun + v)), 0.0), look.y) * diffuse * shadow : 0.0;
		color += look.x * (sun_color * sun_spot + flashlight_at(world_position, n) * pow(facing, look.y * 0.5) + sky_light * pow(1.0 - facing, 4.0) * 1.5);
	}
	vec3 emitted = vec3(0.0);
	if (glow.a > 0.0) {
		emitted = mix(albedo, glow.rgb, 0.6) * glow.a * 1.5;
		color += emitted;
	}
	if (kind == MAT_STAR) {
		emitted = albedo * STAR_SELF;
		color += emitted;
	} else if (look.w > 0.0) {
		emitted = albedo * look.w;
		color += emitted;
	} else if (kind == MAT_SKY) {
		// As terrain.gdshader's sky(): what's behind it, without the haze.
		vec3 rd = normalize(world_position - CAMERA_POSITION_WORLD);
		vec3 c = mix(horizon_color, sky_color, sqrt(clamp(rd.y, 0.0, 1.0)));
		c = mix(c, horizon_color * 0.6, clamp(-rd.y * 3.0, 0.0, 1.0));
		color = c + sun_color * pow(max(dot(rd, sun), 0.0), 400.0) * 2.0;
		if (highlight > 0.0) {
			color = mix(color, selection_tint, (0.45 + 0.12 * sin(TIME * 4.0)) * highlight);
		}
	}
	float distance = length(world_position - CAMERA_POSITION_WORLD);
	vec3 seen = kind == MAT_SKY ? color : mix(color - emitted, horizon_color, smoothstep(0.5 * haze_far, haze_far, distance)) + emitted * (1.0 - smoothstep(0.85 * haze_far, haze_far, distance));
	// Through water: how much of the view's line to here is in it.
	vec3 cam = CAMERA_POSITION_WORLD;
	float through = 0.0;
	bool from_above = false;
	if (cam.y < camera_water) {
		// (from underwater: all of it up to the surface)
		through = world_position.y <= camera_water ? distance : distance * (camera_water - cam.y) / max(world_position.y - cam.y, 1e-3);
	} else if (world_position.y < surface) {
		through = distance * (surface - world_position.y) / max(cam.y - world_position.y, 1e-3);
		from_above = true;
	}
	if (through > 0.0) {
		vec3 scatter = water_tint * (0.22 + 0.3 * max(sun.y, 0.0)) * water_light;
		seen = mix(scatter, seen, exp(-through * vec3(1.6, 0.75, 0.45) / water_clarity)); // (terrain.gdshader's water_transmission())
		if (from_above) {
			// (and the sky on the surface, more of it looking along it)
			vec3 rd = normalize(world_position - cam);
			float fresnel = 0.02 + 0.98 * pow(1.0 - abs(rd.y), 5.0);
			seen = mix(seen, mix(horizon_color, sky_color, sqrt(clamp(-rd.y, 0.0, 1.0))), fresnel);
		}
	}
	ALBEDO = seen;
}
