#pragma once

#include <godot_cpp/variant/vector3.hpp>

#include <algorithm>
#include <cmath>
#include <cstdint>

// How the brushes are shaped, for the terrain's and the bodies' alike
// (SculptTerrain::apply_brush(), DensityShape::brush_grid()): the local
// player's brush settings (SculptTerrain's brush_* properties set them).
// Shared, not per object: one player holds one brush. Edits reach other
// players as the changed data, never replayed, so they needn't match there.
namespace godot {

enum BrushFalloff {
	FALLOFF_SMOOTH, // eases out (smoothstep); Draw / Carve stay whole spheres
	FALLOFF_LINEAR, // straight down to the edge
	FALLOFF_SHARP, // strong in the middle, little at the edge ((1 - t)^2)
	FALLOFF_ROUND, // a dome: full most of the way, dropping at the edge
	FALLOFF_CONSTANT, // the same everywhere within the radius
	FALLOFF_COUNT,
};

enum BrushShapeKind {
	BRUSH_SHAPE_SPHERE,
	BRUSH_SHAPE_CUBE, // along the axes (the world's; a body's own)
};

enum FlattenMode {
	FLATTEN_BOTH, // raise what's below the plane and cut what's above
	FLATTEN_FILL, // only raise, up to the plane
	FLATTEN_SCRAPE, // only cut, down to it
};

struct BrushOptions {
	int falloff = FALLOFF_SMOOTH;
	int shape = BRUSH_SHAPE_SPHERE;
	int flatten_mode = FLATTEN_BOTH;
	// Layer: how far it raises the surface (above where it was when the
	// stroke began), voxels.
	float layer_height = 2.0f;
	// Clone: added to a point to find where it copies from (world space;
	// a body's brush takes it into its own).
	Vector3 clone_offset;
	// Clay strips: which way the stroke runs (world space; zero: any).
	Vector3 stroke_direction;
	// Shaping brushes (smooth, flatten, inflate, pinch, layer, grab, snake
	// hook, rotate/scale) build with the brush's material, as Draw does:
	// what they raise takes it, instead of the ground's own being stretched.
	bool shape_with_material = false;
	// Brushes that lay a material (Draw, Clay, and the above with
	// shape_with_material) lay it only where there was air: ground already
	// there keeps its own (draw leaves over a tree, its logs stay logs).
	bool keep_materials = false;
	// Color paint (SculptTerrain::paint_color()) as a coat: only the skin of
	// air over the ground is painted, so what's under it stays its own
	// material (dug, it's that again), except ground already a plain color,
	// which is painted over. The shaders let painted air show over the
	// ground it faces (terrain_common.gdshaderinc material_at()).
	bool paint_layer = false;
	// The brush's material for the tools that take none in their call
	// (warp(), twist()): world.gd sets it; -1 none.
	int material = -1;
	// Counts strokes (SculptTerrain::begin_stroke()): what a body's layer
	// brush measures from is renewed with each.
	uint32_t stroke_serial = 0;
};

inline BrushOptions &brush_options() {
	static BrushOptions options;
	return options;
}

// The brush's weight at t = distance / radius (0 middle, 1 edge).
inline float brush_falloff(float t, int p_falloff) {
	if (t >= 1.0f) {
		return 0.0f;
	}
	t = std::max(t, 0.0f);
	switch (p_falloff) {
		case FALLOFF_LINEAR:
			return 1.0f - t;
		case FALLOFF_SHARP:
			return (1.0f - t) * (1.0f - t);
		case FALLOFF_ROUND:
			return std::sqrt(1.0f - t * t);
		case FALLOFF_CONSTANT:
			return 1.0f;
		default:
			return 1.0f - t * t * (3.0f - 2.0f * t);
	}
}

inline float brush_falloff(float t) {
	return brush_falloff(t, brush_options().falloff);
}

// Inflate: full over the inner half of the brush, then the falloff out to
// its edge (a swelling, not a bump).
inline float inflate_falloff(float t) {
	return brush_falloff(std::max(t - 0.5f, 0.0f) * 2.0f);
}

// The distance the brush measures (from its middle): straight, or for a
// cube the largest along any axis.
inline float brush_distance(const Vector3 &d) {
	if (brush_options().shape == BRUSH_SHAPE_CUBE) {
		return std::max(std::abs(d.x), std::max(std::abs(d.y), std::abs(d.z)));
	}
	return d.length();
}

// Draw / Carve: their weight by the falloff, except with the default
// (smooth) one, where they build whole spheres (cubes) as they always did.
inline float sphere_brush_weight(float t) {
	const int f = brush_options().falloff;
	if (f == FALLOFF_SMOOTH) {
		return 1.0f;
	}
	return brush_falloff(t, f);
}

// Paint's weight at t (0 middle, 1 edge): full inside p_hardness of the
// radius, then the falloff (smooth by default) out to the edge.
inline float paint_weight(float t, float p_hardness) {
	if (t >= 1.0f) {
		return 0.0f;
	}
	const float hard = std::clamp(p_hardness, 0.0f, 0.999f);
	if (t <= hard) {
		return 1.0f;
	}
	return brush_falloff((t - hard) / (1.0f - hard));
}

// Smooth's reach: it averages each point with the points this far away
// (whole voxels, 1 to 8) and half as far (smooth_near()), so a big brush
// smooths big bumps rather than only the voxel-sized ones, and the small
// ones in between too.
inline int smooth_spread(float p_radius) {
	return std::clamp((int)std::floor(p_radius / 6.0f), 1, 8);
}

inline int smooth_near(int p_spread) {
	return std::max(p_spread / 2, 1);
}

// Flatten's change at a point, as fill / scrape only allow.
inline float flatten_limit(float p_before, float p_after) {
	switch (brush_options().flatten_mode) {
		case FLATTEN_FILL:
			return std::max(p_before, p_after);
		case FLATTEN_SCRAPE:
			return std::min(p_before, p_after);
		default:
			return p_after;
	}
}

// Clay strips' footprint: a square in the surface's plane, one side along
// the stroke. Returns (along, across, up) coordinates of d.
inline Vector3 strip_frame(const Vector3 &d, const Vector3 &p_normal, const Vector3 &p_direction) {
	Vector3 along = p_direction - p_normal * p_direction.dot(p_normal);
	if (along.length_squared() < 1e-6f) {
		along = std::abs(p_normal.y) < 0.9f ? Vector3(0, 1, 0).cross(p_normal) : Vector3(1, 0, 0).cross(p_normal);
	}
	along = along.normalized();
	const Vector3 across = p_normal.cross(along);
	return Vector3(d.dot(along), d.dot(across), d.dot(p_normal));
}

} // namespace godot
