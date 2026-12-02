#pragma once

#include <godot_cpp/variant/vector2.hpp>
#include <godot_cpp/variant/vector3.hpp>

#include <algorithm>
#include <cmath>

// The shape tool's solids (SculptTerrain::stamp_primitive(), and its preview,
// DensityShape::make_primitive()): a density (> 0 inside; about the distance
// to the surface, in the same units as the point) for a point of the solid's
// own space, centred on its middle, h its half sizes along x, y and z.
namespace godot {

enum PrimitiveKind {
	PRIMITIVE_CUBE,
	PRIMITIVE_SPHERE, // an ellipsoid when the sides differ
	PRIMITIVE_CYLINDER, // along y
	PRIMITIVE_CONE, // its point at +y, a round base at -y
	PRIMITIVE_PYRAMID, // its point at +y, a square base at -y
	PRIMITIVE_COUNT,
};

// The distance to a 2D segment.
inline float primitive_segment(const Vector2 &p, const Vector2 &a, const Vector2 &b) {
	const Vector2 ab = b - a;
	const float t = std::clamp((p - a).dot(ab) / std::max(ab.length_squared(), 1e-12f), 0.0f, 1.0f);
	return (p - (a + ab * t)).length();
}

// An ellipse's (or ellipsoid's) distance, roughly (Inigo Quilez's bound).
inline float primitive_ellipse(float x, float y, float a, float b) {
	const float k0 = std::sqrt((x / a) * (x / a) + (y / b) * (y / b));
	const float k1 = std::sqrt((x / (a * a)) * (x / (a * a)) + (y / (b * b)) * (y / (b * b)));
	return k1 > 1e-12f ? k0 * (k0 - 1.0f) / k1 : -std::min(a, b);
}

inline float primitive_density(int p_kind, const Vector3 &p, const Vector3 &p_half) {
	const Vector3 h = p_half.max(Vector3(0.5f, 0.5f, 0.5f));
	switch (p_kind) {
		case PRIMITIVE_SPHERE: {
			const Vector3 a = p / h, b = p / (h * h);
			const float k0 = a.length(), k1 = b.length();
			return k1 > 1e-12f ? -k0 * (k0 - 1.0f) / k1 : std::min({ h.x, h.y, h.z });
		}
		case PRIMITIVE_CYLINDER: {
			const float dr = primitive_ellipse(p.x, p.z, h.x, h.z), dy = std::abs(p.y) - h.y;
			const float outside = Vector2(std::max(dr, 0.0f), std::max(dy, 0.0f)).length() + std::min(std::max(dr, dy), 0.0f);
			return -outside;
		}
		case PRIMITIVE_CONE: {
			// In (distance from the axis, height): the triangle (0, -H),
			// (R, -H), (0, H); an oval base read as a circle of the smaller.
			const float R = std::min(h.x, h.z), H = h.y;
			const float rho = std::sqrt((p.x / h.x) * (p.x / h.x) + (p.z / h.z) * (p.z / h.z)) * R;
			const Vector2 q(rho, p.y);
			const float d = std::min(primitive_segment(q, Vector2(0, -H), Vector2(R, -H)), primitive_segment(q, Vector2(R, -H), Vector2(0, H)));
			const bool inside = p.y >= -H && rho * 2.0f * H <= R * (H - p.y);
			return inside ? d : -d;
		}
		case PRIMITIVE_PYRAMID: {
			const float H = h.y;
			const float sx = (std::abs(p.x) * 2.0f * H + (p.y - H) * h.x) / std::sqrt(4.0f * H * H + h.x * h.x);
			const float sz = (std::abs(p.z) * 2.0f * H + (p.y - H) * h.z) / std::sqrt(4.0f * H * H + h.z * h.z);
			return -std::max({ -p.y - H, sx, sz });
		}
		default: { // cube
			const Vector3 q = p.abs() - h;
			const float outside = q.max(Vector3()).length() + std::min(std::max({ q.x, q.y, q.z }), 0.0f);
			return -outside;
		}
	}
}

// Hollow (p_thickness > 0): only a shell that thick inside the surface.
inline float primitive_shell(int p_kind, const Vector3 &p, const Vector3 &p_half, float p_thickness) {
	const float d = primitive_density(p_kind, p, p_half);
	return p_thickness > 0.0f ? std::min(d, p_thickness - d) : d;
}

} // namespace godot
