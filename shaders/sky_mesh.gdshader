shader_type spatial;
// A mesh in the sky (sky_meshes.gd, day_cycle.gd): its own color (and
// texture) times the body's, lit by the sun it faces, or glowing (a sun).
// Far off and behind the ground (the sky writes the far plane's depth:
// terrain.gdshader).
render_mode unshaded, cull_disabled, shadows_disabled, fog_disabled, depth_draw_always;

uniform vec4 albedo : source_color = vec4(1.0);
uniform bool has_texture = false;
uniform sampler2D albedo_texture : source_color, filter_nearest_mipmap;
uniform vec4 tint : source_color = vec4(1.0);
uniform vec3 light_dir = vec3(0.0, 1.0, 0.0); // towards the sun (world)
uniform vec3 light_color = vec3(1.0);
uniform float glow = 0.0; // 1: shines by itself
uniform float alpha = 1.0;
uniform bool instance_colors = false; // (a cloud's pieces: sky_clouds.gd, each its own shade)

varying vec3 world_normal;
varying vec3 shade;

void vertex() {
	world_normal = (MODEL_MATRIX * vec4(NORMAL, 0.0)).xyz;
	shade = instance_colors ? COLOR.rgb : vec3(1.0);
}

void fragment() {
	vec3 base = albedo.rgb * tint.rgb * shade;
	if (has_texture) {
		base *= texture(albedo_texture, UV).rgb;
	}
	vec3 n = normalize(world_normal);
	if (!FRONT_FACING) {
		n = -n;
	}
	float lit = max(dot(n, normalize(light_dir)), 0.0);
	ALBEDO = base * mix(vec3(0.08) + lit * light_color, vec3(1.3), glow);
	if (alpha < 0.999) {
		ALPHA = alpha;
	}
}
