shader_type spatial;
render_mode unshaded, cull_disabled, depth_draw_always, shadows_disabled;

// Raymarches the SculptTerrain density clipmap. Drawn on a quad that covers
// the screen; each pixel steps along its view ray through the finest clipmap
// level that contains the current point, then shades the hit with a sun
// shadow ray and ambient occlusion through the same data. The physics
// bodies' spheres (DensityBody3D) are drawn here too, lit the same way.
// Writes depth so ordinary meshes (the brush preview) sit in the scene.
//
// Where each pixel's ray hits the terrain comes from terrain_prepass.gdshader
// (the march pass), which marches them all first, in a pass of its own (see
// there why); this shader shades what it found.

#include "res://shaders/terrain_common.gdshaderinc"
#include "res://shaders/terrain_shadow.gdshaderinc"
#include "res://shaders/glow_lights.gdshaderinc"

// Blocks drawn their own way (voxel_world.h's BlockMaterial).
const int MAT_STAR = 8; // glows (and lights what's round it: glow_lights.gdshaderinc)
const int MAT_SKY = 9; // shows the sky, as if the world weren't there
const float STAR_SELF = 1.3; // how bright star shows by itself

// The march pass's results (see terrain_prepass.gdshader, decode_hit()).
uniform sampler2D prepass_texture : filter_nearest;
// The body pass's (terrain_bodies.gdshader, decode_body_hit()).
uniform sampler2D body_texture : filter_nearest;
#ifdef VR_STEREO
// In VR the passes are per eye: the right eye's (the left's are the above).
uniform sampler2D prepass_texture_right : filter_nearest;
uniform sampler2D body_texture_right : filter_nearest;
#endif

uniform vec3 sun_direction = vec3(0.45, 0.75, 0.35);
uniform vec3 sun_color : source_color = vec3(1.0, 0.94, 0.82);
uniform vec3 sky_color : source_color = vec3(0.45, 0.62, 0.88);
uniform vec3 horizon_color : source_color = vec3(0.78, 0.84, 0.9);
// Block textures, one layer per material (SculptTerrain.get_material_names()
// order), 16 texels per voxel. Set by world.gd.
uniform sampler2DArray block_textures : source_color, filter_nearest_mipmap, repeat_enable;

// The sea (terrain worlds): still water at sea_level wherever open air
// there has nothing solid straight above it (so caves and overhangs stay
// dry, while a pit dug below sea level in the open fills).
uniform bool has_sea = false;
uniform float sea_level = 0.0;
uniform vec3 water_tint : source_color = vec3(0.24, 0.42, 0.86);
// Light through water falls to 1/e over this many voxels: how far down the
// sea floor shows, and how far you can see underwater.
uniform float water_clarity = 7.0;
// Ripples on the surface (res://assets/block/water.png, set by world.gd).
uniform sampler2D water_texture : filter_nearest_mipmap, repeat_enable;
uniform float ambient_strength : hint_range(0.0, 1.0) = 0.45;
// Off (J in the game, for painting): no sun shadows or ambient occlusion,
// so colours read as they are.
uniform bool shadows_on = true;
// The graphics settings' (N, Graphics; world.gd): each of them on its own
// (shadows_on, J, turns all of them off).
uniform bool sun_shadows_on = true;
uniform bool ao_on = true;
uniform bool star_shadows_on = true;

// The selection (SculptTerrain.select_*()): a mask over its bounding box,
// a texel per selection_cell points from selection_origin, layer = z.
uniform bool selection_on = false;
uniform sampler2DArray selection_mask : filter_nearest;
uniform vec3 selection_origin;
uniform float selection_cell = 1.0;
uniform vec3 selection_dims;
uniform vec3 selection_tint : source_color = vec3(1.0, 0.55, 0.12);

// Whether the terrain at p (normal n) is selected: the lattice point just
// inside the surface.
bool selected_at(vec3 p, vec3 n) {
	vec3 q = floor((floor(p - n * 0.6 + 0.5) - selection_origin) / selection_cell);
	if (any(lessThan(q, vec3(0.0))) || any(greaterThanEqual(q, selection_dims))) {
		return false;
	}
	return texelFetch(selection_mask, ivec3(q), 0).r > 0.5;
}

// Edited chunks store open air as at most DENSITY_CLAMP (127/16) voxels from
// a surface, at every level, though it may be much farther. To shadows and
// ambient occlusion that would look like a surface just out of reach all
// over an edited chunk, darkening it once coarse levels (whose samples reach
// farther than that) are used there. So distances approaching that limit
// count less and less as a nearby surface.
const float EDITED_AIR = 127.0 / 16.0;
float nearby(float d) {
	return 1.0 - smoothstep(EDITED_AIR - 2.0, EDITED_AIR - 0.05, -d);
}


vec3 normal_at(vec3 p, float scale) {
	float e = 0.5 * scale;
	vec3 g = vec3(0.0);
	for (int k = 0; k < 4; k++) {
		vec3 dir = tetra_direction(k);
		g += dir * density_only(p + dir * e);
	}
	// Density grows into the solid. If the samples can't tell (all equal),
	// fall back to facing up rather than a NaN that shades as garbage.
	float len = length(g);
	return len > 1e-6 ? -g / len : vec3(0.0, 1.0, 0.0);
}

float ambient_occlusion(vec3 p, vec3 n, float scale) {
	float occlusion = 0.0;
	float weight = 1.0;
	for (int i = 1; i <= 3; i++) {
		float h = float(i) * 1.5 * scale;
		float d = density_only(p + n * h);
		if (d > 0.0 && abs(material_at(p + n * h).x - float(MAT_SKY)) < 0.5) {
			d = -h; // sky lets the sky's light through
		}
		occlusion += weight * nearby(d) * clamp(h + d, 0.0, h) / h; // how much closer the surface is than h
		weight *= 0.6;
	}
	return clamp(1.0 - 0.35 * occlusion, 0.0, 1.0);
}

// Voxels one repeat of a block texture (and the sea's ripples) covers.
uniform float texture_size = 8.0;

// A block texture projected along the axis the surface faces most (blending
// only where two are close, so the pixel art stays crisp). p_footprint: how
// wide a pixel is there, in voxels, which picks the mip level.
vec3 block_albedo(vec3 p_position, vec3 n, int block, float p_footprint) {
	// One texture (16 texels) across texture_size voxels, wrapped to one
	// repeat here, so the coordinates stay small however far from the origin
	// (kinder to a mobile GPU's texture unit). The mip level is explicit, so
	// the wrap leaves no seam.
	vec3 p = fract(p_position / texture_size);
	float lod = max(log2(p_footprint * 16.0 / texture_size), 0.0);
	vec3 w = pow(abs(n), vec3(8.0));
	w /= w.x + w.y + w.z;
	float layer = float(block);
	vec3 c = vec3(0.0);
	if (w.x > 0.01) {
		c += w.x * textureLod(block_textures, vec3(p.z * sign(n.x), -p.y, layer), lod).rgb;
	}
	if (w.y > 0.01) {
		c += w.y * textureLod(block_textures, vec3(p.x, p.z * sign(n.y), layer), lod).rgb;
	}
	if (w.z > 0.01) {
		c += w.z * textureLod(block_textures, vec3(-p.x * sign(n.z), -p.y, layer), lod).rgb;
	}
	return c;
}

// How much of star light i reaches p (1 all .. 0 none): a ray to the light
// through the terrain, soft at the edges of what's in the way (how near the
// ray passes to it, over how far along it is). Star and sky let the light
// through; it stops short of the light's own lump (its radius, w of its
// colour).
const int STAR_SHADOW_STEPS = 32;
float star_visibility(vec3 p, int i, float scale) {
	vec3 to = glow_lights[i].xyz - p;
	float length_to = length(to);
	vec3 dir = to / max(length_to, 0.001);
	float end = length_to - glow_light_colors[i].w - 1.0;
	float lit = 1.0;
	float t = 1.5 * scale;
	for (int k = 0; k < STAR_SHADOW_STEPS && t < end; k++) {
		vec3 q = p + dir * t;
		float s;
		float far;
		float d = density(q, s, far);
		if (d > 0.0) {
			float m = material_at(q).x;
			if (abs(m - float(MAT_STAR)) >= 0.5 && abs(m - float(MAT_SKY)) >= 0.5) {
				return 0.0;
			}
			t += max(d * 0.6, 0.5 * s);
			continue;
		}
		if (t >= 3.0 * scale) {
			lit = min(lit, 6.0 * -d / t);
		}
		t += max(step_length(d, far, s), 0.25 * s + 0.02 * t);
	}
	return clamp(lit, 0.0, 1.0);
}

// The star light on a surface at p facing n, with shadows.
vec3 glow_light_shadowed(vec3 p, vec3 n, float scale) {
	vec3 sum = vec3(0.0);
	vec3 start = p + n * 0.5 * scale;
	for (int i = 0; i < glow_light_count; i++) {
		vec3 light = glow_light_one(i, p, n);
		if (max(light.r, max(light.g, light.b)) > 0.003) {
			sum += light * star_visibility(start, i, scale);
		}
	}
	return sum;
}

// The topmost ground's height at a column position, interpolated between
// the four columns around it (so shorelines are smooth curves).
// Whether nothing solid is straight above p, as far as the clipmap knows:
// a march straight up until it leaves the terrain (or runs out of steps,
// which counts as open).
const int SKY_STEPS = 48;
bool open_sky(vec3 p) {
	float t = 0.5;
	for (int i = 0; i < SKY_STEPS; i++) {
		float s;
		float far;
		float d = density(p + vec3(0.0, t, 0.0), s, far);
		if (d > 0.0) {
			return false;
		}
		t += max(step_length(d, far, s), 0.5 * s + 0.02 * t);
	}
	return true;
}

// Water at p (on or below sea level): open air with open sky above.
bool in_sea(vec3 p) {
	return density_only(p) < 0.0 && open_sky(p);
}

// How much light gets through p_distance voxels of water, per colour: red
// fades fastest, blue slowest (so shallows look turquoise, depths blue).
vec3 water_transmission(float p_distance) {
	vec3 absorb = vec3(1.6, 0.75, 0.45);
	return exp(-p_distance * absorb / water_clarity);
}

// The sky's colour in a direction, without the sun.
vec3 sky_base(vec3 rd) {
	vec3 c = mix(horizon_color, sky_color, sqrt(clamp(rd.y, 0.0, 1.0)));
	return mix(c, horizon_color * 0.6, clamp(-rd.y * 3.0, 0.0, 1.0));
}

vec3 sky(vec3 rd, vec3 sun) {
	return sky_base(rd) + sun_color * pow(max(dot(rd, sun), 0.0), 400.0) * 2.0;
}

// What a ray sees, given what it hits otherwise (t_ground, -1 for sky, and
// its colour), once the sea is added. From above: the surface (where the
// ray meets sea_level, exactly), reflecting the sky over the ground below,
// which fades into the water's colour with depth. From underwater: fog up to
// the ground or the surface. r_t_seen: distance for the haze (-1 = none).
vec3 sea_view(vec3 ro, vec3 rd, float t_ground, vec3 ground_color, vec3 sun, float cone, inout float r_t_seen) {
	vec3 scatter = water_tint * (0.22 + 0.3 * max(sun.y, 0.0)); // light the water itself sends back
	if (ro.y < sea_level) {
		if (!in_sea(ro)) {
			return ground_color; // below sea level but dry (a cave)
		}
		float t_surface = rd.y > 0.0 ? (sea_level - ro.y) / rd.y : 1e6;
		bool ground_first = t_ground >= 0.0 && t_ground <= t_surface;
		r_t_seen = -1.0;
		vec3 beyond = ground_first ? ground_color : scatter * 2.0; // the surface from below: bright
		return mix(scatter, beyond, water_transmission(ground_first ? t_ground : t_surface));
	}
	if (rd.y >= 0.0) {
		return ground_color;
	}
	float t_sea = (sea_level - ro.y) / rd.y;
	if (t_ground >= 0.0 && t_ground <= t_sea) {
		// The ray hit ground before reaching the surface. Ground hits are
		// only as close as about a pixel's width, so over shallow water a
		// ray can "hit" the sea floor just short of the surface. If the
		// ray then carries on to the surface through air, that's what
		// happened; ground in between means land in front of the water.
		if (t_sea - t_ground > 4.0 * HIT_LIMIT) {
			return ground_color;
		}
		for (int k = 1; k <= 3; k++) {
			if (density_only(ro + rd * mix(t_ground, t_sea, float(k) / 4.0)) > 0.0) {
				return ground_color;
			}
		}
	}
	vec3 q = ro + rd * t_sea;
	float scale;
	float unused;
	float d = density(q, scale, unused);
	if (d >= 0.0 || !open_sky(q)) {
		return ground_color; // the ground rises through sea level here, or the sea is roofed over
	}
	// How much water the ray crosses: as far as it goes to the ground below,
	// and at least what the distance from q down to the nearest ground
	// (the density there) says, followed along the view as if the bottom
	// were level. The second is smooth where hits are rough (far away).
	float through = t_ground < 0.0 ? 1e3 : max(t_ground - t_sea, -d / max(-rd.y, 0.15));
	vec3 below = mix(scatter, ground_color, water_transmission(through));
	// The water texture as ripples, at the blocks' scale (see texture_size).
	float lod = max(log2(cone * t_sea * 16.0 / texture_size), 0.0);
	float ripple = textureLod(water_texture, fract(q.xz / texture_size), lod).r;  // (wrapped: see block_albedo())
	below *= 0.7 + 0.7 * ripple;
	float fresnel = 0.02 + 0.98 * pow(1.0 - abs(rd.y), 5.0);
	r_t_seen = t_sea;
	return mix(below, sky(reflect(rd, vec3(0.0, 1.0, 0.0)), sun), fresnel);
}

void vertex() {
	// The quad (2x2) covers the screen whatever the camera does.
	POSITION = vec4(VERTEX.xy, 0.0, 1.0);
}

vec3 srgb_to_linear(vec3 c) {
	return mix(c / 12.92, pow((c + 0.055) / 1.055, vec3(2.4)), step(vec3(0.04045), c));
}

void fragment() {
	// In VR (multiview) VIEW_INDEX is the eye: its rays (see camera_ray()).
	int eye = vr_eye(int(VIEW_INDEX));
	vec3 ro;
	vec3 rd;
	camera_ray(SCREEN_UV, eye, INV_PROJECTION_MATRIX, INV_VIEW_MATRIX, CAMERA_POSITION_WORLD, ro, rd);
	vec3 sun = normalize(sun_direction);

	// Projection [1][1] = 1 / tan(fov / 2): a pixel spans 2 / ([1][1] * height).
	float cone = pixel_cone(eye, PROJECTION_MATRIX, VIEWPORT_SIZE.y);
	// Where the ray hits the terrain (-1: it doesn't): the march pass's answer.
	// The physics bodies (DensityBody3D, drawn): the nearest the body pass
	// found (terrain_bodies.gdshader), if nearer than the ground.
#ifdef VR_STEREO
	vec3 hit;
	vec3 body_hit;
	if (eye == 0) {
		ivec2 at = pass_pixel(FRAGCOORD.xy, SCREEN_UV, textureSize(prepass_texture, 0));
		hit = texelFetch(prepass_texture, at, 0).rgb;
		body_hit = texelFetch(body_texture, at, 0).rgb;
	} else {
		ivec2 at = pass_pixel(FRAGCOORD.xy, SCREEN_UV, textureSize(prepass_texture_right, 0));
		hit = texelFetch(prepass_texture_right, at, 0).rgb;
		body_hit = texelFetch(body_texture_right, at, 0).rgb;
	}
#else
	vec3 hit = texelFetch(prepass_texture, ivec2(FRAGCOORD.xy), 0).rgb;
	vec3 body_hit = texelFetch(body_texture, ivec2(FRAGCOORD.xy), 0).rgb;
#endif
	float t = decode_hit(hit);
	float body_id;
	float t_body = decode_body_hit(body_hit, body_id);
	int sphere = -1;
	int grid = -1;
	if (t_body >= 0.0 && (t < 0.0 || t_body < t)) {
		t = t_body;
		if (body_id >= BODY_GRID_IDS) {
			grid = int(body_id - BODY_GRID_IDS + 0.5);
		} else {
			sphere = int(body_id + 0.5);
		}
	}

	vec3 color; // what the ray sees, before haze
	float t_seen = t; // how far that is, for the haze (-1: none)
	if (t < 0.0) {
		color = sky(rd, sun);
		DEPTH = 0.0; // the far plane (depth is reversed)
	} else {
		vec3 p = ro + rd * t;
		float scale;
		float unused;
		density(p, scale, unused);
		vec3 n;
		vec3 albedo;
		vec4 material;
		vec3 texture_position = p; // where block textures are projected from
		int part = -1; // the grid body's part it's on
		if (sphere >= 0) {
			n = (p - body_spheres[sphere].xyz) / body_spheres[sphere].w;
			vec4 look = body_colors[sphere];
			material = look.w >= 0.0 ? vec4(look.w, 0.0, 0.0, 0.0) : vec4(-1.0, look.rgb);
		} else if (grid >= 0) {
			n = grid_normal(grid, p);
			// A little inside, so the solid side decides; the part most
			// solid there gives the material.
			vec3 inside = p - n * 0.1 * grid_voxel(grid);
			part = grid_part_at(grid, inside);
			vec3 q = grid_point(part, inside);
			material = grid_material(part, q);
			// In the part's own frame, so its textures turn with it.
			texture_position = q * grid_part[part].z;
		} else {
			n = normal_at(p, scale);
			// A little inside the surface, so the solid side decides.
			material = material_at(p - n * 0.1 * scale);
		}
		if (material.x >= 0.0) {
			vec3 texture_normal = n;
			if (part >= 0) {
				texture_normal = normalize(vec3(dot(grid_rows0[part].xyz, n), dot(grid_rows1[part].xyz, n), dot(grid_rows2[part].xyz, n)));
			}
			albedo = block_albedo(texture_position, texture_normal, int(material.x + 0.5), cone * t);
		} else {
			// A painted color (in the same space as the textures' texels, so
			// paint over a block matches its average).
			albedo = srgb_to_linear(material.yzw); // (block textures arrive linear: source_color)
		}

		int block = material.x >= 0.0 ? int(material.x + 0.5) : -1;
		bool selected = (selection_on && grid < 0 && sphere < 0 && selected_at(p, n)) || (part >= 0 && grid_part[part].w > 0.5);
		if (selected) {
			// Tinted, with a slow pulse so it reads as a selection, not paint.
			albedo = mix(albedo, selection_tint, 0.45 + 0.12 * sin(TIME * 4.0));
		}
		if (block == MAT_SKY) {
			// A window on the sky: what's past it is never seen, and no haze
			// (the sky has none).
			color = sky(rd, sun);
			if (selected) {
				color = mix(color, selection_tint, 0.45 + 0.12 * sin(TIME * 4.0));
			}
			t_seen = -1.0;
		} else {
		float diffuse = max(dot(n, sun), 0.0);
		// Sun shadows fade out far away: there islands are only a few coarse
		// texels across, and their self-shadowing is noise (haze is taking
		// over by then anyway), and past the fade no shadow ray is cast. In
		// voxels: tied to clip_reach, the fade moved past the view distance
		// when the clipmap grew, and every pixel paid for a shadow ray.
		float shadow_fade = smoothstep(300.0, 700.0, t);
		float shadow = 0.0;
		if (!shadows_on || !sun_shadows_on) {
			shadow = 1.0;
		} else if (diffuse > 0.0) {
			shadow = shadow_fade < 1.0 ? mix(sun_map_on ? sun_map_shadow(p, n, sun, scale) : sun_shadow(p, n, sun, scale), 1.0, shadow_fade) : 1.0;
		}
		float ao = shadows_on && ao_on ? ambient_occlusion(p, n, scale) * body_occlusion(p, n, sphere, grid) : 1.0;
		vec3 sky_light = mix(horizon_color * 0.5, sky_color, 0.5 + 0.5 * n.y) * ambient_strength;
		vec3 glow_light = glow_light_count > 0 ? (shadows_on && star_shadows_on ? glow_light_shadowed(p, n, scale) : glow_light_at(p, n)) : vec3(0.0);
		color = albedo * (sun_color * diffuse * shadow + sky_light * ao + glow_light);
		if (block == MAT_STAR) {
			color += albedo * STAR_SELF; // lit by itself, in shade or by night
		}
		}

		// (Multiview: VIEW_MATRIX is the centre camera's, and each eye's
		// PROJECTION_MATRIX takes it from there.)
		vec4 clip = PROJECTION_MATRIX * VIEW_MATRIX * vec4(p, 1.0);
		DEPTH = clip.z / clip.w;
	}
	if (has_sea) {
		color = sea_view(ro, rd, t, color, sun, cone, t_seen);
	}
	// Haze towards the sky behind, fully opaque at the view distance.
	float far_view = view_distance();
	ALBEDO = t_seen < 0.0 ? color : mix(color, sky_base(rd), smoothstep(0.5 * far_view, far_view, t_seen));
}
