// Star light: the light star blocks (MAT_STAR) give off, shared by the
// terrain (terrain.gdshader: ground and bodies) and the entities' meshes
// (entity.gdshader). SculptTerrain gathers the star near the camera into
// point lights, brighter and reaching farther the more of it there is, and
// sends the MAX_GLOW_LIGHTS that light the most here each frame
// (bind_glow_lights()). On the ground they cast shadows (terrain.gdshader:
// star_visibility(), a ray to each light through the terrain; star and sky
// let it through); on entities' meshes their light isn't blocked.

const int MAX_GLOW_LIGHTS = 32; // SculptTerrain::MAX_GLOW_LIGHTS
uniform int glow_light_count = 0;
uniform vec4 glow_lights[MAX_GLOW_LIGHTS]; // xyz: world position; w: range (voxels)
uniform vec4 glow_light_colors[MAX_GLOW_LIGHTS]; // rgb: linear color times brightness; w: the lump's radius (voxels)

// The light falling on a surface at p facing n from glow light i (nothing in the way).
vec3 glow_light_one(int i, vec3 p, vec3 n) {
	vec3 to = glow_lights[i].xyz - p;
	float range = glow_lights[i].w;
	float d2 = dot(to, to);
	if (d2 >= range * range) {
		return vec3(0.0);
	}
	{
		float d = sqrt(d2);
		float x = d / range;
		float window = (1.0 - x * x) * (1.0 - x * x); // to 0 at its range
		float size = 0.25 * range; // half as bright this far off
		float falloff = window / (1.0 + d2 / (size * size));
		// Wrapped a little: a light in the middle of a lump still lights
		// the lump's own surface round it.
		float facing = clamp(dot(n, to / max(d, 0.001)) * 0.75 + 0.25, 0.0, 1.0);
		return glow_light_colors[i].rgb * falloff * facing;
	}
}

// The flashlight (world.gd, I): a cone of light from the camera. Its light
// isn't blocked (from the eye, what it could be blocked from isn't seen).
uniform vec3 flashlight_color = vec3(0.0); // linear color times brightness; 0: off
uniform vec4 flashlight = vec4(0.0); // xyz: where it is; w: its reach (voxels)
uniform vec4 flashlight_dir = vec4(0.0, 0.0, -1.0, 0.9); // xyz: where it points; w: cos of its cone's half angle

vec3 flashlight_at(vec3 p, vec3 n) {
	if (flashlight_color == vec3(0.0)) {
		return vec3(0.0);
	}
	vec3 to = flashlight.xyz - p;
	float d = length(to);
	float range = flashlight.w;
	if (d >= range) {
		return vec3(0.0);
	}
	vec3 l = to / max(d, 0.001);
	// Bright in the middle, soft to the cone's edge.
	float c = dot(-l, flashlight_dir.xyz);
	float cone = smoothstep(flashlight_dir.w, mix(flashlight_dir.w, 1.0, 0.6), c);
	if (cone <= 0.0) {
		return vec3(0.0);
	}
	float x = d / range;
	float window = (1.0 - x * x) * (1.0 - x * x);
	float size = 0.3 * range;
	float falloff = window / (1.0 + d * d / (size * size));
	return flashlight_color * cone * falloff * max(dot(n, l), 0.0);
}

// The light falling on a surface at p facing n from all the glow lights
// (nothing in the way), and the flashlight.
vec3 glow_light_at(vec3 p, vec3 n) {
	vec3 sum = flashlight_at(p, n);
	for (int i = 0; i < glow_light_count; i++) {
		sum += glow_light_one(i, p, n);
	}
	return sum;
}
