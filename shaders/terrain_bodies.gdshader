shader_type spatial;
render_mode unshaded, cull_disabled, depth_draw_never, depth_test_disabled, shadows_disabled, fog_disabled;

// The body pass for terrain.gdshader: at the same resolution, the nearest
// drawn body (DensityBody3D: sphere clusters, and grids marched through the
// atlas) each pixel's ray hits before the terrain does, written out
// (encode_body_hit()). The march pass renders first (its viewport is inside
// this one's): rays stop at its terrain hit, so a body behind the ground
// costs one bounding-sphere test. A pass of its
// own for the same reason as the march pass (terrain_prepass.gdshader): the
// grids' march, in terrain.gdshader, made all of it slower to run, creatures
// or not. Must render before the full image (it is a viewport inside that
// one) into a float target (use_hdr_2d), with the same camera and size.

#include "res://shaders/terrain_common.gdshaderinc"
#include "res://shaders/terrain_shadow.gdshaderinc"

// The march pass's terrain hits (terrain_prepass.gdshader, decode_hit()).
// In VR, a march pass per eye: the right eye's in prepass_texture_right.
uniform sampler2D prepass_texture : filter_nearest;
#ifdef VR_STEREO
uniform sampler2D prepass_texture_right : filter_nearest;
#endif

void vertex() {
	POSITION = vec4(VERTEX.xy, 0.0, 1.0);
}

void fragment() {
	int eye = vr_eye(int(VIEW_INDEX));
	vec3 ro;
	vec3 rd;
	camera_ray(SCREEN_UV, eye, INV_PROJECTION_MATRIX, INV_VIEW_MATRIX, CAMERA_POSITION_WORLD, ro, rd);
#ifdef VR_STEREO
	vec3 hit = eye == 0
			? texelFetch(prepass_texture, pass_pixel(FRAGCOORD.xy, SCREEN_UV, textureSize(prepass_texture, 0)), 0).rgb
			: texelFetch(prepass_texture_right, pass_pixel(FRAGCOORD.xy, SCREEN_UV, textureSize(prepass_texture_right, 0)), 0).rgb;
#else
	vec3 hit = texelFetch(prepass_texture, ivec2(FRAGCOORD.xy), 0).rgb;
#endif
	float t_ground = decode_hit(hit);
	float limit = t_ground < 0.0 ? view_distance() : t_ground;
	float t_sphere;
	int sphere = trace_spheres(ro, rd, t_sphere);
	if (sphere >= 0 && t_sphere > limit) {
		sphere = -1; // (behind the ground)
	}
	float t_grid = sphere >= 0 ? t_sphere : limit;
	int grid = trace_grids(ro, rd, t_grid);
	if (grid >= 0) {
		ALBEDO = encode_body_hit(t_grid, BODY_GRID_IDS + float(grid));
	} else if (sphere >= 0) {
		ALBEDO = encode_body_hit(t_sphere, float(sphere));
	} else {
		ALBEDO = encode_body_hit(-1.0, 0.0);
	}
}
