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

// The light falling on a surface at p facing n from all the glow lights
// (nothing in the way).
vec3 glow_light_at(vec3 p, vec3 n) {
	vec3 sum = vec3(0.0);
	for (int i = 0; i < glow_light_count; i++) {
		sum += glow_light_one(i, p, n);
	}
	return sum;
}
