shader_type spatial;
render_mode unshaded, cull_disabled, depth_draw_never, depth_test_disabled, shadows_disabled;

// The march pass for terrain.gdshader: at the same resolution, each pixel's
// ray marched through the terrain (march(), as terrain.gdshader would) and
// where it hits the surface written out:
// (encode_hit(): see there how), the distance along the ray or "none".
// Why a pass of its own: the march loop's code alone made terrain.gdshader
// several times slower to run, whether or not the loop did much (too big to
// keep its working values in registers: 8 pixels wide and spilling on an
// Intel HD 4400), while this shader, little more than the loop, compiles 16
// wide; with the march moved here the two together take under half the time.
// Must render before the full image (it is a viewport inside that one) into
// a float target (use_hdr_2d), with the same camera and size.

#include "res://shaders/terrain_common.gdshaderinc"

void vertex() {
	POSITION = vec4(VERTEX.xy, 0.0, 1.0);
}

void fragment() {
	// (In VR: this pass's eye, see camera_ray().)
	int eye = vr_eye(int(VIEW_INDEX));
	vec3 ro;
	vec3 rd;
	camera_ray(SCREEN_UV, eye, INV_PROJECTION_MATRIX, INV_VIEW_MATRIX, CAMERA_POSITION_WORLD, ro, rd);
	// As terrain.gdshader's.
	float cone = pixel_cone(eye, PROJECTION_MATRIX, VIEWPORT_SIZE.y);
	float t = march(ro, rd, 0.0, cone);
	ALBEDO = encode_hit(t);
}
