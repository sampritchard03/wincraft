shader_type spatial;
render_mode unshaded, cull_front, depth_draw_always;

// A mass of blobs (blob.gd) drawn as metaballs: each blob a shape (a ball,
// a triangular prism, a cube) melted into the ones round it, their colours
// running together where they meet. Ray-marched inside a box round the
// mass (its back faces drawn, so it shows from inside the box too), writing
// the depth of what it hits so the ground and the rest hide it properly.
// Lit as the entities are (entity.gdshader: the sun, the sky, star light,
// the flashlight; world.gd copies the lighting in), and shiny.

#include "res://shaders/glow_lights.gdshaderinc"

uniform vec3 sun_direction = vec3(0.45, 0.75, 0.35);
uniform vec3 sun_color : source_color = vec3(1.0, 0.94, 0.82);
uniform vec3 sky_color : source_color = vec3(0.45, 0.62, 0.88);
uniform vec3 horizon_color : source_color = vec3(0.78, 0.84, 0.9);
uniform float ambient_strength = 0.45;
uniform float haze_far = 3000.0;

const int MAX_PARTS = 32; // blob.gd MAX_MASS
uniform int part_count = 0;
uniform vec4 parts[MAX_PARTS]; // xyz: its middle (world); w: its radius
uniform vec4 looks[MAX_PARTS]; // rgb: its colour (linear); w: its shape (0 ball, 1 prism, 2 cube) + how hurt it shows (the fraction)
uniform vec4 turns[MAX_PARTS]; // how it's turned (a quaternion)
uniform float softs[MAX_PARTS]; // 0: its own shape; 1: a ball (where it's joined to others)
uniform float blend = 2.0; // how far shapes melt into each other (voxels)
uniform vec3 box_min;
uniform vec3 box_max;
uniform float shine = 1.0;

varying vec3 world_position;

void vertex() {
	world_position = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
}

vec3 turn_back(vec4 q, vec3 v) {
	// (by the quaternion's inverse: its conjugate)
	vec3 u = -q.xyz;
	return v + 2.0 * cross(u, cross(u, v) + q.w * v);
}

float part_distance(int i, vec3 p) {
	vec3 l = turn_back(turns[i], p - parts[i].xyz);
	float r = parts[i].w;
	float ball = length(l) - r;
	float shape = floor(looks[i].w + 0.001);
	float d = ball;
	if (shape > 1.5) {
		// A cube, its edges rounded.
		vec3 q = abs(l) - vec3(r * 0.68);
		d = length(max(q, 0.0)) + min(max(q.x, max(q.y, q.z)), 0.0) - r * 0.14;
	} else if (shape > 0.5) {
		// A triangular prism (along its z), rounded.
		vec3 q = abs(l);
		float side = r * 1.05;
		d = max(q.z - r * 0.85, max(q.x * 0.866025 + l.y * 0.5, -l.y) - side * 0.5) - r * 0.12;
	}
	return mix(d, ball, softs[i]);
}

float smooth_min(float a, float b, float k) {
	float h = clamp(0.5 + 0.5 * (b - a) / k, 0.0, 1.0);
	return mix(b, a, h) - k * h * (1.0 - h);
}

float field(vec3 p) {
	float d = 1e9;
	for (int i = 0; i < part_count; i++) {
		d = smooth_min(d, part_distance(i, p), blend);
	}
	return d;
}

// The colour at p: each part's by how near it is (melting into each other
// over the blend), and how hurt the nearest shows.
vec4 colour(vec3 p) {
	vec3 c = vec3(0.0);
	float total = 0.0;
	float flash = 0.0;
	for (int i = 0; i < part_count; i++) {
		float d = max(part_distance(i, p), 0.0) / max(blend, 0.01);
		float w = 1.0 / (1.0 + d * d * d * d * 4.0);
		c += looks[i].rgb * w;
		total += w;
		flash = max(flash, fract(looks[i].w + 0.001) * w);
	}
	return vec4(c / max(total, 1e-4), flash);
}

void fragment() {
	vec3 eye = CAMERA_POSITION_WORLD;
	vec3 rd = normalize(world_position - eye);
	// Into the box (from the eye, or from where the eye is inside it).
	vec3 inv = 1.0 / rd;
	vec3 t0 = (box_min - eye) * inv;
	vec3 t1 = (box_max - eye) * inv;
	vec3 tmin = min(t0, t1);
	vec3 tmax = max(t0, t1);
	float t_in = max(max(max(tmin.x, tmin.y), tmin.z), 0.0);
	float t_out = min(min(tmax.x, tmax.y), tmax.z);
	float t = t_in;
	bool hit = false;
	float scale = max(box_max.x - box_min.x, max(box_max.y - box_min.y, box_max.z - box_min.z));
	for (int s = 0; s < 72; s++) {
		vec3 p = eye + rd * t;
		float d = field(p);
		if (d < 0.01 * (1.0 + t * 0.002)) {
			hit = true;
			break;
		}
		t += max(d * 0.9, 0.004 * scale);
		if (t > t_out) {
			break;
		}
	}
	if (!hit) {
		discard;
	}
	vec3 p = eye + rd * t;
	float e = 0.05;
	vec3 n = normalize(vec3(
		field(p + vec3(e, 0, 0)) - field(p - vec3(e, 0, 0)),
		field(p + vec3(0, e, 0)) - field(p - vec3(0, e, 0)),
		field(p + vec3(0, 0, e)) - field(p - vec3(0, 0, e))));
	vec4 c = colour(p);
	vec3 albedo = c.rgb;
	vec3 sun = normalize(sun_direction);
	float diffuse = max(dot(n, sun), 0.0);
	vec3 sky_light = mix(horizon_color * 0.5, sky_color, 0.5 + 0.5 * n.y) * ambient_strength;
	vec3 lit = albedo * (sun_color * diffuse + sky_light + glow_light_at(p, n) + flashlight_at(p, n));
	// Shiny: a sharp highlight off the sun, and the sky caught at the edges.
	vec3 v = -rd;
	float spot = pow(max(dot(n, normalize(sun + v)), 0.0), 60.0) * diffuse;
	float rim = pow(1.0 - max(dot(n, v), 0.0), 4.0);
	lit += shine * (sun_color * spot * 1.2 + mix(horizon_color, sky_color, 0.5 + 0.5 * n.y) * rim * 0.5 * ambient_strength * 2.0);
	lit = mix(lit, vec3(1.0, 0.35, 0.3), c.a * 0.7);
	float distance = length(p - eye);
	ALBEDO = mix(lit, horizon_color, smoothstep(0.5 * haze_far, haze_far, distance));
	vec4 clip = PROJECTION_MATRIX * VIEW_MATRIX * vec4(p, 1.0);
	DEPTH = clip.z / clip.w;
}
