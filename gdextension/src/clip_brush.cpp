#include "clip_gpu.h"

#include <godot_cpp/classes/rd_shader_source.hpp>
#include <godot_cpp/classes/rd_shader_spirv.hpp>
#include <godot_cpp/classes/rd_texture_format.hpp>
#include <godot_cpp/classes/rd_texture_view.hpp>
#include <godot_cpp/classes/rd_uniform.hpp>
#include <godot_cpp/core/error_macros.hpp>
#include <godot_cpp/variant/typed_array.hpp>

#include <algorithm>
#include <cstring>

// Brush dabs on the GPU: SculptTerrain::apply_brush() done on level 0's
// copy, pass by pass as the CPU does it there (read its comments for the
// why of each rule): the brush blends each point of the dab's box towards
// its target, the distances are worked out again from the surface (here
// exactly, from the crossings, as the coarse levels' fix does), and each
// point keeps its old value unless the brush changed it or the repair found
// it clearly wrong. The CPU takes the result in a few frames later.

using namespace godot;

namespace {

enum BrushPass {
	PASS_SNAP, // blocks seen first this stroke: their values as the stroke found them
	PASS_BRUSH, // the brush itself, over the read box
	PASS_SEED, // squared distance to the surface at points next to it
	PASS_ROWS, // the squared distances, one axis a pass
	PASS_TILES, // which 8^3 tiles are within reach of one the brush changed
	PASS_COMMIT, // the result into level 0 (and the readback)
	PASS_COUNT,
};

// The GPU's copy of a Dab (std430).
struct GpuDab {
	int32_t lo[4]; // w: mode
	int32_t n[4]; // the box's size; w: material (-1 none)
	int32_t rlo[4]; // w: falloff
	int32_t rn[4]; // w: shape
	int32_t clone[4]; // w: flatten mode
	int32_t misc[4]; // x: first result, y: redistance, z: first snap block, w: snap blocks
	float center[4]; // w: radius
	float plane_point[4]; // w: strength
	float plane_normal[4]; // w: blend
	float surface_normal[4]; // w: layer
	float stroke_direction[4]; // w: clay depth
	float extra[4]; // x: pinch, y: smooth's spread
	uint32_t ids[4]; // x: the dab's serial (tiles it brushed hold it), y: lay flags
};
static_assert(sizeof(GpuDab) == 208, "std430 layout");

const char *BRUSH_SHADER = R"(
layout(local_size_x = 128, local_size_y = 1, local_size_z = 1) in;
#ifdef READ_IMAGE
layout(set = 0, binding = 0, rgba8) uniform restrict image3D level_image;
#define LEVEL_FETCH(c) imageLoad(level_image, c)
#else
layout(set = 0, binding = 0, rgba8) uniform restrict writeonly image3D level_image;
layout(set = 0, binding = 1) uniform sampler3D level_texture; // (level 0 again, for reading)
#define LEVEL_FETCH(c) texelFetch(level_texture, c, 0)
#endif
layout(set = 0, binding = 2, r32ui) uniform restrict uimage3D stroke_image;
layout(set = 0, binding = 13, r16ui) uniform restrict uimage3D stroke_material_image;
struct Dab {
	ivec4 lo, n, rlo, rn, clone, misc;
	vec4 center, plane_point, plane_normal, surface_normal, stroke_direction, extra;
	uvec4 ids;
};
layout(set = 0, binding = 3, std430) restrict readonly buffer Dabs { Dab dabs[]; };
layout(set = 0, binding = 4, std430) restrict readonly buffer Snaps { ivec4 snaps[]; };
layout(set = 0, binding = 5, std430) restrict buffer Before { float before[]; };
layout(set = 0, binding = 6, std430) restrict buffer After { float after[]; };
layout(set = 0, binding = 7, std430) restrict buffer Mat { uint mat[]; }; // material (G | B << 8) | 1 << 16 where brushed
// The nearest seed so far (see PASS_ROWS): squared distance << 15 | offset.
layout(set = 0, binding = 8, std430) restrict buffer G0 { uint g0[]; };
layout(set = 0, binding = 9, std430) restrict buffer G1 { uint g1[]; };
// Per 8^3 tile of the read box: the serial of the last dab that brushed a
// point in it, and of the last that had one within reach of it.
layout(set = 0, binding = 10, std430) restrict buffer Tiles { uint tiles[]; };
layout(set = 0, binding = 11, std430) restrict buffer TileReach { uint tile_reach[]; };
layout(set = 0, binding = 12, std430) restrict writeonly buffer Result { uint result[]; };
layout(push_constant, std430) uniform Params {
	ivec4 a; // pass, dab, threads, axis
	ivec4 b; // x: level size; rows: y the line's length, z lines a workgroup
	ivec4 c; // rows: the lines (read box points) along the other two axes: first, count, first, count
} p;

#define D dabs[p.a.y]
const float INF = 1e30;
const float C = 127.0 / 16.0; // DENSITY_CLAMP
const int WINDOW = 8; // the rows look this far: farther is more than C
const int MAX_SIDE = 256; // ClipGpu::MAX_DAB_SIDE
// A nearest seed, packed so the least uint is the nearest: its squared
// distance (in 1/1024, below 64: past C anyway) above, its offset from the
// point below (5 bits an axis, + 8).
const uint FAR = 65535u << 15;
const uint NO_OFFSET = 8u | (8u << 5) | (8u << 10);
uint pack_seed(float g, uint offset) {
	return g < 64.0 ? (uint(g * 1024.0) << 15) | offset : FAR;
}
const uint BRUSHED = 0x10000u;

ivec3 wrap3(ivec3 v) {
	return v - p.b.x * ivec3(floor(vec3(v) / float(p.b.x)));
}
ivec3 unflatten(int i, ivec3 n) {
	return ivec3(i % n.x, (i / n.x) % n.y, i / (n.x * n.y));
}
int flatten(ivec3 v, ivec3 n) {
	return (v.z * n.y + v.y) * n.x + v.x;
}
// A read box point's tile.
int tile_of(ivec3 l) {
	return flatten(l / 8, (D.rn.xyz + 7) / 8);
}
vec4 texel(ivec3 w) {
	return LEVEL_FETCH(wrap3(w));
}
int stored_of(vec4 t) {
	return int(round(t.r * 255.0)) - 128;
}
uint material_of(vec4 t) {
	return uint(round(t.g * 255.0)) | (uint(round(t.b * 255.0)) << 8);
}
// A point's density as this stroke has it: its exact value while that is
// still what's stored, else the stored one.
float value(ivec3 w) {
	int q = stored_of(texel(w));
	uint s = imageLoad(stroke_image, wrap3(w)).r;
	float e = float(int(s << 16) >> 16) / 2048.0;
	return int(roundEven(e * 16.0)) == q ? e : float(q) / 16.0;
}
float falloff(float t, int f) {
	if (t >= 1.0) {
		return 0.0;
	}
	t = max(t, 0.0);
	if (f == 1) {
		return 1.0 - t;
	} else if (f == 2) {
		return (1.0 - t) * (1.0 - t);
	} else if (f == 3) {
		return sqrt(1.0 - t * t);
	} else if (f == 4) {
		return 1.0;
	}
	return 1.0 - t * t * (3.0 - 2.0 * t);
}
// The stroke's start value at a point (as Layer has it), and between points.
float start_at(ivec3 w) {
	return float(int((imageLoad(stroke_image, wrap3(w)).r >> 16) & 255u) - 128) / 16.0;
}
float start_sample(vec3 q) {
	ivec3 i0 = ivec3(floor(q));
	vec3 f = q - vec3(i0);
	float x00 = mix(start_at(i0), start_at(i0 + ivec3(1, 0, 0)), f.x);
	float x10 = mix(start_at(i0 + ivec3(0, 1, 0)), start_at(i0 + ivec3(1, 1, 0)), f.x);
	float x01 = mix(start_at(i0 + ivec3(0, 0, 1)), start_at(i0 + ivec3(1, 0, 1)), f.x);
	float x11 = mix(start_at(i0 + ivec3(0, 1, 1)), start_at(i0 + ivec3(1, 1, 1)), f.x);
	return mix(mix(x00, x10, f.y), mix(x01, x11, f.y), f.z);
}
// Grab: how far (0..1) the material at d - delta * s (from the centre) has
// moved, less s: its roots are where what lands on d came from.
float grab_h(vec3 d, vec3 delta, float s, float r, int f, bool cube) {
	vec3 e = d - delta * s;
	float dist = cube ? max(abs(e.x), max(abs(e.y), abs(e.z))) : length(e);
	return falloff(dist / r, f) - s;
}
float sample_before(vec3 q) {
	ivec3 lo = D.rlo.xyz, hi = D.rlo.xyz + D.rn.xyz - 1;
	vec3 c = clamp(q, vec3(lo), vec3(hi) - 0.001);
	ivec3 i0 = ivec3(floor(c));
	ivec3 i1 = min(i0 + 1, hi);
	vec3 f = c - vec3(i0);
	float x00 = mix(value(i0), value(ivec3(i1.x, i0.y, i0.z)), f.x);
	float x10 = mix(value(ivec3(i0.x, i1.y, i0.z)), value(ivec3(i1.x, i1.y, i0.z)), f.x);
	float x01 = mix(value(ivec3(i0.x, i0.y, i1.z)), value(ivec3(i1.x, i0.y, i1.z)), f.x);
	float x11 = mix(value(ivec3(i0.x, i1.y, i1.z)), value(i1), f.x);
	return mix(mix(x00, x10, f.y), mix(x01, x11, f.y), f.z);
}
// Whether a point raised from v to a takes the dab's material: what it
// builds, and the air just outside (lay flag 2: only where there was air).
bool lays(float v, float a) {
	return a > v + 1e-4 && a > -2.0 && ((D.ids.y & 2u) == 0u || v <= 0.0);
}
// The material at q: of the solid point of the 8 round it nearest the
// surface (the nearest point alone is often air, holding stone: see
// solid_material_near() on the CPU). p_start: as the stroke found them
// (a grab's earlier frames have written over what's there now).
uint solid_material_near(vec3 q, bool p_start) {
	ivec3 lo = D.rlo.xyz, hi = D.rlo.xyz + D.rn.xyz - 1;
	ivec3 i0 = ivec3(floor(q));
	ivec3 at = clamp(ivec3(round(q)), lo, hi);
	float best = INF;
	for (int k = 0; k < 8; k++) {
		ivec3 c = clamp(i0 + ivec3(k & 1, (k >> 1) & 1, (k >> 2) & 1), lo, hi);
		float v = p_start ? start_at(c) : value(c);
		if (v > 0.0 && v < best) {
			best = v;
			at = c;
		}
	}
	return p_start ? imageLoad(stroke_material_image, wrap3(at)).r : material_of(texel(at));
}
vec3 strip_frame(vec3 d, vec3 nrm, vec3 dir) {
	vec3 along = dir - nrm * dot(dir, nrm);
	if (dot(along, along) < 1e-6) {
		along = abs(nrm.y) < 0.9 ? cross(vec3(0.0, 1.0, 0.0), nrm) : cross(vec3(1.0, 0.0, 0.0), nrm);
	}
	along = normalize(along);
	vec3 across = cross(nrm, along);
	return vec3(dot(d, along), dot(d, across), dot(d, nrm));
}

// Where the surface crosses near read box point l (the after values), as
// redistance() on the CPU finds it: along an edge from it, or nearer, the
// value over the slope along the gradient. False if it's not next to it.
bool crossing(ivec3 l, out vec3 r_point, out float r_distance) {
	const ivec3 SIDES[6] = ivec3[](ivec3(-1, 0, 0), ivec3(1, 0, 0), ivec3(0, -1, 0), ivec3(0, 1, 0), ivec3(0, 0, -1), ivec3(0, 0, 1));
	ivec3 rn = D.rn.xyz;
	int i = flatten(l, rn);
	float v = after[i];
	float best = INF;
	r_point = vec3(l);
	for (int k = 0; k < 6; k++) {
		ivec3 m = l + SIDES[k];
		if (any(lessThan(m, ivec3(0))) || any(greaterThanEqual(m, rn))) {
			continue;
		}
		float there = after[flatten(m, rn)];
		if ((v > 0.0) != (there > 0.0)) {
			float t = v / (v - there);
			if (t < best) {
				best = t;
				r_point = vec3(l) + t * vec3(SIDES[k]);
			}
		}
	}
	if (best < INF && all(greaterThan(l, ivec3(0))) && all(lessThan(l, rn - 1))) {
		vec3 g = vec3(after[i + 1] - after[i - 1], after[flatten(l + ivec3(0, 1, 0), rn)] - after[flatten(l - ivec3(0, 1, 0), rn)],
						 after[flatten(l + ivec3(0, 0, 1), rn)] - after[flatten(l - ivec3(0, 0, 1), rn)]) *
				0.5;
		float gl = length(g);
		if (gl > 1e-3 && abs(v) / gl < best) {
			best = abs(v) / gl;
			r_point = vec3(l) - v * g / (gl * gl);
		}
	}
	r_distance = best;
	return best < INF;
}

// PASS_ROWS: a workgroup 16 whole lines along the axis, side by side,
// read into shared memory once (with WINDOW of "far" each end). Along each, the
// nearest seed by its squared distance plus the square of how far along
// the line it is, from the last axis' (x g0 -> g1, y g1 -> g0, z g0 ->
// g1): after all three, the seed whose |p - q|^2 + d_q^2 is least (q the
// seed, d_q its distance to the surface), with its offset, so the
// distance can be measured to its crossing itself (PASS_COMMIT): from the
// square alone it came out up to a voxel short where the crossing lies
// beyond q. Only the lines the next axes read: x every one, y those in
// the edit box's x, z those in its x and y. A workgroup with nothing
// nearer than C (most: the surface is a sheet through the box) just
// passes on "far".
shared uint line_g[(MAX_SIDE + 16) * 16];
shared uint any_near;

void rows() {
	int group = int(gl_WorkGroupID.y * gl_NumWorkGroups.x + gl_WorkGroupID.x);
	int local = int(gl_LocalInvocationID.x);
	int len = p.b.y;
	int axis = p.a.w;
	ivec3 rn = D.rn.xyz;
	int stride = axis == 0 ? 1 : (axis == 1 ? rn.x : rn.x * rn.y);
	// The other two axes' strides (in read box points).
	int stride_a = axis == 0 ? rn.x : 1;
	int stride_b = axis == 2 ? rn.x : rn.x * rn.y;
	// 16 lines a workgroup, side by side; a thread one of them, every 8th
	// element along it (shared: element at of line k at (at + WINDOW) * 16 + k).
	int k = local & 15;
	int line = group * 16 + k;
	bool live = line < p.c.y * p.c.w;
	int base = (p.c.x + line % p.c.y) * stride_a + (p.c.z + line / p.c.y) * stride_b;
	if (local == 0) {
		any_near = 0u;
	}
	for (int pad = local >> 4; pad < 2 * WINDOW; pad += 8) {
		int at = pad < WINDOW ? pad - WINDOW : len + pad - WINDOW;
		line_g[(at + WINDOW) * 16 + k] = FAR;
	}
	barrier();
	for (int at = local >> 4; at < len; at += 8) {
		uint g = FAR;
		if (live) {
			g = axis == 1 ? g1[base + at * stride] : g0[base + at * stride];
		}
		line_g[(at + WINDOW) * 16 + k] = g;
		if (g < FAR) {
			any_near = 1u;
		}
	}
	barrier();
	if (!live) {
		return;
	}
	bool near = any_near != 0u;
	// d^2 added to the squared distance, d to this axis' offset (8 so far:
	// only this pass moves along it) in one: the packed value is ordered.
	// (Never past 2^32, even from FAR; anything from FAR, or past 64,
	// stays at least FAR.)
	int shift = axis * 5;
	for (int at = local >> 4; at < len; at += 8) {
		uint best = FAR;
		if (near) {
			int middle = (at + WINDOW) * 16 + k;
			for (int d = -WINDOW; d <= WINDOW; d++) {
				best = min(best, line_g[middle + d * 16] + ((uint(d * d) << 25) + uint(d << shift)));
			}
			best = min(best, FAR);
		}
		if (axis == 1) {
			g0[base + at * stride] = best;
		} else {
			g1[base + at * stride] = best;
		}
	}
}

void main() {
	if (PASS == 3) {
		rows();
		return;
	}
	int i = int((gl_WorkGroupID.y * gl_NumWorkGroups.x + gl_WorkGroupID.x) * 128u + gl_LocalInvocationID.x);
	if (i >= p.a.z) {
		return;
	}
	const ivec3 SIDES[6] = ivec3[](ivec3(-1, 0, 0), ivec3(1, 0, 0), ivec3(0, -1, 0), ivec3(0, 1, 0), ivec3(0, 0, -1), ivec3(0, 0, 1));
	if (PASS == 0) { // PASS_SNAP
		ivec3 s = snaps[D.misc.z + i / 4096].xyz * 16 + unflatten(i % 4096, ivec3(16));
		int q = stored_of(LEVEL_FETCH(s));
		imageStore(stroke_image, s, uvec4((uint(q + 128) << 16) | (uint(q * 128) & 0xFFFFu)));
		imageStore(stroke_material_image, s, uvec4(material_of(LEVEL_FETCH(s))));
	} else if (PASS == 1) { // PASS_BRUSH
		ivec3 w = D.rlo.xyz + unflatten(i, D.rn.xyz);
		vec4 t = texel(w);
		float v = value(w);
		uint m = material_of(t);
		float a = v;
		ivec3 e = w - D.lo.xyz;
		if (all(greaterThanEqual(e, ivec3(0))) && all(lessThan(e, D.n.xyz))) {
			int mode = D.lo.w, f = D.rlo.w, material = D.n.w;
			float r = D.center.w, s = D.plane_point.w;
			vec3 pos = vec3(w);
			vec3 d = pos - D.center.xyz;
			float dist = D.rn.w == 1 ? max(abs(d.x), max(abs(d.y), abs(d.z))) : length(d);
			float weight = falloff(dist / r, f);
			if (mode == 0 || mode == 1) { // Draw, Carve: whole spheres with the smooth falloff
				float sw = f == 0 ? 1.0 : weight;
				float target = mode == 0 ? max(v, min(r - dist, C)) : min(v, max(dist - r, -C));
				a = v + (target - v) * D.plane_normal.w * sw;
				if (mode == 0 && material >= 0 && lays(v, a)) {
					m = uint(material);
				}
			} else if (mode == 2) { // Smooth
				float sum = v;
				int h = max(int(D.extra.y), 1), g = max(h / 2, 1);
				for (int k = 0; k < 6; k++) {
					sum += value(w + SIDES[k] * h) + value(w + SIDES[k] * g);
				}
				a = clamp(v + (sum / 13.0 - v) * clamp(s * weight, -0.5, 1.0), -C, C);
			} else if (mode == 3) { // Flatten
				float target = clamp(-dot(pos - D.plane_point.xyz, D.plane_normal.xyz), -C, C);
				float moved = clamp(v + (target - v) * clamp(s * weight, -0.5, 1.0), -C, C);
				a = D.clone.w == 1 ? max(v, moved) : (D.clone.w == 2 ? min(v, moved) : moved);
			} else if (mode == 4) { // Paint
				if (dist <= r && abs(v) < 2.5) {
					m = uint(material);
				}
			} else if (mode == 5) { // Inflate
				if (abs(v) < C) {
					a = clamp(v + s * falloff(max(dist / r - 0.5, 0.0) * 2.0, f), -C, C);
				}
			} else if (mode == 6) { // Pinch
				if (weight > 0.0) {
					vec3 along = D.surface_normal.xyz * dot(d, D.surface_normal.xyz);
					vec3 q = D.center.xyz + along + (d - along) * (1.0 + D.extra.x * weight);
					a = sample_before(q);
					m = solid_material_near(q, false);
				}
			} else if (mode == 7) { // Layer
				float start = float(int((imageLoad(stroke_image, wrap3(w)).r >> 16) & 255u) - 128) / 16.0;
				float layer = D.surface_normal.w;
				bool unknown = layer > 0.0 ? start <= -C + 0.01 : start >= C - 0.01;
				if (weight > 0.0 && !unknown) {
					float target = clamp(start + layer * weight, -C, C);
					float moved = v + (target - v) * min(abs(s), 1.0);
					a = s >= 0.0 ? max(v, moved) : min(v, moved);
				}
			} else if (mode == 8) { // Clay strips
				vec3 l = strip_frame(d, D.surface_normal.xyz, D.stroke_direction.xyz);
				float sw = falloff(max(abs(l.x), abs(l.y)) / r, f);
				if (sw > 0.0 && abs(l.z) < r) {
					float target = clamp(D.stroke_direction.w - l.z, -C, C);
					float moved = v + (target - v) * min(abs(s) * sw, 1.0);
					a = s >= 0.0 ? max(v, moved) : min(v, moved);
					if (material >= 0 && lays(v, a)) {
						m = uint(material);
					}
				}
			} else if (mode == 12) { // Clay (round)
				if (weight > 0.0) {
					float target = clamp(D.stroke_direction.w - dot(d, D.surface_normal.xyz), -C, C);
					float moved = v + (target - v) * min(abs(s) * weight, 1.0);
					a = s >= 0.0 ? max(v, moved) : min(v, moved);
					if (material >= 0 && lays(v, a)) {
						m = uint(material);
					}
				}
			} else if (mode == 13) { // Grab (SculptTerrain::warp(), as there)
				vec3 delta = D.plane_normal.xyz;
				float dd = dot(delta, delta);
				float tt = dd > 0.0 ? clamp(dot(d, delta) / dd, 0.0, 1.0) : 0.0;
				bool cube = D.rn.w == 1;
				float cull = cube ? r * 1.7321 : r;
				vec3 off = d - delta * tt;
				float best = -INF;
				vec3 from = pos;
				bool moved = false;
				if (dot(off, off) < cull * cull) {
					float s0 = 0.0, h0 = grab_h(d, delta, 0.0, r, f, cube);
					if (h0 <= 0.0) {
						best = start_at(w);
					}
					for (int k = 1; k <= 12; k++) {
						float s1 = float(k) / 12.0, h1 = grab_h(d, delta, s1, r, f, cube);
						if ((h0 > 0.0) != (h1 > 0.0)) {
							float ga = s0, gb = s1;
							for (int it = 0; it < 8; it++) {
								float gm = (ga + gb) * 0.5;
								if ((grab_h(d, delta, gm, r, f, cube) > 0.0) == (h0 > 0.0)) {
									ga = gm;
								} else {
									gb = gm;
								}
							}
							vec3 q = pos - delta * ((ga + gb) * 0.5);
							float sv = start_sample(q);
							if (sv > best) {
								best = sv;
								from = q;
							}
							moved = true;
						}
						s0 = s1;
						h0 = h1;
					}
				}
				float start = start_at(w);
				a = clamp(moved ? best : start, -C, C);
				if ((D.ids.y & 1u) != 0u && material >= 0 && lays(start, a)) {
					m = uint(material);
				} else if (moved) {
					m = solid_material_near(from, true);
				}
			} else if (mode == 9) { // Clone
				if (weight > 0.0) {
					vec4 source = texel(w + D.clone.xyz);
					float sv = float(stored_of(source)) / 16.0;
					a = v + (sv - v) * min(abs(s) * weight, 1.0);
					if (weight > 0.3 && sv > -2.5) {
						m = material_of(source);
					}
				}
			}
			// Ground raised where there was air: the material of the ground
			// next to it nearest the surface.
			bool shaping = mode == 2 || mode == 3 || mode == 5 || mode == 6 || mode == 7;
			bool grows = mode == 2 || mode == 3 || mode == 5 || mode == 7 || ((mode == 8 || mode == 12) && material < 0);
			if (shaping && (D.ids.y & 1u) != 0u && material >= 0) {
				// Building with the brush's material (shape_with_material).
				if (lays(v, a)) {
					m = uint(material);
				}
			} else if (grows && v <= 0.0 && a > 0.0) {
				float best = INF;
				for (int k = 0; k < 6; k++) {
					float there = value(w + SIDES[k]);
					if (there > 0.0 && there < best) {
						best = there;
						m = material_of(texel(w + SIDES[k]));
					}
				}
			}
		}
		before[i] = v;
		after[i] = a;
		bool brushed = abs(a - v) > 1e-5;
		mat[i] = m | (brushed ? BRUSHED : 0u);
		if (brushed) {
			atomicMax(tiles[tile_of(w - D.rlo.xyz)], D.ids.x);
		}
	} else if (PASS == 2) { // PASS_SEED
		vec3 point;
		float d;
		g0[i] = crossing(unflatten(i, D.rn.xyz), point, d) ? pack_seed(d * d, NO_OFFSET) : FAR;
	} else if (PASS == 4) { // PASS_TILES
		// Within reach (ceil(C) + 1 = 9 points, Chebyshev) of a brushed
		// point, a tile at a time: two tiles either way always is (and
		// sometimes more than 9: a little more is repaired than on the CPU).
		ivec3 tn = (D.rn.xyz + 7) / 8;
		ivec3 t = unflatten(i, tn);
		bool reach = false;
		for (int z = max(t.z - 2, 0); z <= min(t.z + 2, tn.z - 1); z++) {
			for (int y = max(t.y - 2, 0); y <= min(t.y + 2, tn.y - 1); y++) {
				for (int x = max(t.x - 2, 0); x <= min(t.x + 2, tn.x - 1); x++) {
					reach = reach || tiles[flatten(ivec3(x, y, z), tn)] == D.ids.x;
				}
			}
		}
		tile_reach[i] = reach ? D.ids.x : 0u;
	} else { // PASS_COMMIT
		ivec3 w = D.lo.xyz + unflatten(i, D.n.xyz);
		int ri = flatten(w - D.rlo.xyz, D.rn.xyz);
		float b = before[ri], a = after[ri];
		uint m = mat[ri];
		bool brushed = (m & BRUSHED) != 0u;
		bool repaired = D.misc.y != 0;
		if (repaired) {
			// The distance to the nearest seed's crossing.
			float e = C;
			uint seed = g1[ri];
			if (seed < FAR) {
				ivec3 l = w - D.rlo.xyz;
				ivec3 q = l + ivec3(int(seed & 31u), int((seed >> 5) & 31u), int((seed >> 10) & 31u)) - 8;
				vec3 point;
				float unused;
				if (crossing(q, point, unused)) {
					e = min(length(vec3(l) - point), C);
				}
			}
			a = a > 0.0 ? e : -e;
		}
		bool ghost = (a > 0.0) == (b > 0.0) && abs(b) < 4.5 && abs(a) > abs(b) * 1.5 + 0.25;
		float steps;
		if (brushed) {
			steps = roundEven(a * 16.0);
		} else if (repaired && tile_reach[tile_of(w - D.rlo.xyz)] == D.ids.x && ((a > 0.0) != (b > 0.0) || abs(a) < abs(b) - 0.125 || ghost)) {
			steps = roundEven(a * 16.0);
		} else {
			steps = roundEven(b * 16.0);
		}
		int q = int(clamp(steps, -127.0, 127.0));
		ivec3 s = wrap3(w);
		vec4 t = LEVEL_FETCH(s);
		uint material = m & 0xFFFFu;
		bool changed = q != stored_of(t) || material != material_of(t);
		if (changed) {
			imageStore(level_image, s, vec4(float(q + 128), float(material & 255u), float(material >> 8), 255.0) / 255.0);
		}
		if (brushed) {
			uint old = imageLoad(stroke_image, s).r;
			imageStore(stroke_image, s, uvec4((old & 0xFFFF0000u) | (uint(int(round(clamp(a, -C, C) * 2048.0))) & 0xFFFFu)));
		}
		result[D.misc.x + i] = uint(q + 128) | (material << 8) | (changed ? 1u << 24 : 0u);
	}
}
)";

} // namespace

bool ClipGpu::init_brush() {
	if (brush_pipelines[0].is_valid()) {
		return true;
	}
	for (int pass = 0; pass < PASS_COUNT; pass++) {
		Ref<RDShaderSource> source;
		source.instantiate();
		source->set_stage_source(RenderingDevice::SHADER_STAGE_COMPUTE, vformat("#version 450\n#define PASS %d\n", pass) + read_define() + BRUSH_SHADER);
		const Ref<RDShaderSPIRV> spirv = rd->shader_compile_spirv_from_source(source);
		const String error = spirv.is_valid() ? spirv->get_stage_compile_error(RenderingDevice::SHADER_STAGE_COMPUTE) : String("no SPIR-V");
		if (!error.is_empty()) {
			release_brush();
			ERR_FAIL_V_MSG(false, "ClipGpu brush: " + error);
		}
		brush_shaders[pass] = rd->shader_create_from_spirv(spirv);
		brush_pipelines[pass] = rd->compute_pipeline_create(brush_shaders[pass]);
	}
	return true;
}

bool ClipGpu::make_stroke_texture() {
	if (stroke_rid.is_valid()) {
		return true;
	}
	if (!brush_pipelines[0].is_valid()) {
		return false;
	}
	Ref<RDTextureFormat> format;
	format.instantiate();
	format->set_texture_type(RenderingDevice::TEXTURE_TYPE_3D);
	format->set_format(RenderingDevice::DATA_FORMAT_R32_UINT);
	format->set_width(size);
	format->set_height(size);
	format->set_depth(size);
	format->set_usage_bits(RenderingDevice::TEXTURE_USAGE_STORAGE_BIT | RenderingDevice::TEXTURE_USAGE_CAN_COPY_TO_BIT);
	Ref<RDTextureView> view;
	view.instantiate();
	stroke_rid = rd->texture_create(format, view);
	ERR_FAIL_COND_V_MSG(!stroke_rid.is_valid(), false, "ClipGpu brush: couldn't make the stroke texture.");
	rd->texture_clear(stroke_rid, Color(0, 0, 0, 0), 0, 1, 0, 1);
	format->set_format(RenderingDevice::DATA_FORMAT_R16_UINT);
	stroke_material_rid = rd->texture_create(format, view);
	ERR_FAIL_COND_V_MSG(!stroke_material_rid.is_valid(), false, "ClipGpu brush: couldn't make the stroke material texture.");
	rd->texture_clear(stroke_material_rid, Color(0, 0, 0, 0), 0, 1, 0, 1);
	const int nblocks = size / BLOCK;
	snap_serial.assign((size_t)nblocks * nblocks * nblocks, 0);
	brush_set_stale = true;
	return true;
}

void ClipGpu::release_brush() {
	if (rd == nullptr) {
		return;
	}
	if (brush_set.is_valid() && rd->uniform_set_is_valid(brush_set)) {
		rd->free_rid(brush_set);
	}
	brush_set = RID();
	for (RID *rid : { &stroke_rid, &stroke_material_rid, &dab_buffer, &snap_buffer, &result_buffer, &brush_buffers[0], &brush_buffers[1], &brush_buffers[2], &brush_buffers[3],
				 &brush_buffers[4], &brush_buffers[5], &brush_buffers[6] }) {
		if (rid->is_valid()) {
			rd->free_rid(*rid);
			*rid = RID();
		}
	}
	for (int pass = PASS_COUNT - 1; pass >= 0; pass--) {
		for (RID *rid : { &brush_pipelines[pass], &brush_shaders[pass] }) {
			if (rid->is_valid()) {
				rd->free_rid(*rid);
				*rid = RID();
			}
		}
	}
	dab_capacity = snap_capacity = result_capacity = brush_capacity = 0;
	dabs.clear();
	dab_snaps.clear();
	snap_serial.clear();
	flushed_result_bytes = 0;
	brush_set_stale = true;
}

void ClipGpu::begin_stroke() {
	stroke_serial++;
}

bool ClipGpu::queue_dab(const Dab &p_dab) {
	ERR_FAIL_COND_V(rd == nullptr || texture_rids.empty(), false);
	if (!make_stroke_texture()) {
		return false;
	}
	// The blocks it reads that this stroke hasn't yet: their values as it
	// found them, first.
	const int nblocks = size / BLOCK;
	std::vector<Vector3i> snaps;
	Vector3i b0, b1;
	for (int a = 0; a < 3; a++) {
		b0[a] = (int)std::floor((double)p_dab.read_lo[a] / BLOCK);
		b1[a] = (int)std::floor((double)p_dab.read_hi[a] / BLOCK);
	}
	for (int z = b0.z; z <= b1.z; z++) {
		for (int y = b0.y; y <= b1.y; y++) {
			for (int x = b0.x; x <= b1.x; x++) {
				const Vector3i s(((x % nblocks) + nblocks) % nblocks, ((y % nblocks) + nblocks) % nblocks, ((z % nblocks) + nblocks) % nblocks);
				uint32_t &serial = snap_serial[((size_t)s.z * nblocks + s.y) * nblocks + s.x];
				if (serial != stroke_serial) {
					serial = stroke_serial;
					snaps.push_back(s);
				}
			}
		}
	}
	dabs.push_back(p_dab);
	dab_snaps.push_back(std::move(snaps));
	return true;
}

void ClipGpu::forget_snaps(const std::vector<Vector3i> &p_blocks) {
	if (snap_serial.empty()) {
		return;
	}
	const int nblocks = size / BLOCK;
	for (const Vector3i &b : p_blocks) {
		snap_serial[((size_t)b.z * nblocks + b.y) * nblocks + b.x] = 0;
	}
}

void ClipGpu::prepare_dabs(std::vector<Vector3i> &r_touched, std::vector<uint8_t> &r_seen) {
	flushed_result_bytes = 0;
	if (dabs.empty()) {
		return;
	}
	int64_t read_most = 1, results = 0, snap_count = 0;
	std::vector<GpuDab> gpu(dabs.size());
	for (size_t k = 0; k < dabs.size(); k++) {
		const Dab &d = dabs[k];
		const Vector3i n = d.hi - d.lo + Vector3i(1, 1, 1);
		const Vector3i rn = d.read_hi - d.read_lo + Vector3i(1, 1, 1);
		read_most = std::max(read_most, (int64_t)rn.x * rn.y * rn.z);
		GpuDab &g = gpu[k];
		memset(&g, 0, sizeof(g));
		for (int a = 0; a < 3; a++) {
			g.lo[a] = d.lo[a];
			g.n[a] = n[a];
			g.rlo[a] = d.read_lo[a];
			g.rn[a] = rn[a];
			g.clone[a] = d.clone_shift[a];
			g.center[a] = d.center[a];
			g.plane_point[a] = d.plane_point[a];
			g.plane_normal[a] = d.plane_normal[a];
			g.surface_normal[a] = d.surface_normal[a];
			g.stroke_direction[a] = d.stroke_direction[a];
		}
		g.lo[3] = d.mode;
		g.n[3] = d.material;
		g.rlo[3] = d.falloff;
		g.rn[3] = d.shape;
		g.clone[3] = d.flatten_mode;
		g.misc[0] = (int32_t)results;
		g.misc[1] = d.redistance ? 1 : 0;
		g.misc[2] = (int32_t)snap_count;
		g.misc[3] = (int32_t)dab_snaps[k].size();
		g.center[3] = d.radius;
		g.plane_point[3] = d.strength;
		g.plane_normal[3] = d.blend;
		g.surface_normal[3] = d.layer;
		g.stroke_direction[3] = d.clay_depth;
		g.extra[0] = d.pinch_k;
		g.extra[1] = (float)d.spread;
		g.ids[0] = ++dab_serial;
		g.ids[1] = (uint32_t)d.lay_flags;
		results += (int64_t)n.x * n.y * n.z;
		snap_count += (int64_t)dab_snaps[k].size();
		// The level 0 blocks it may write, for the bricks.
		const int nblocks = size / BLOCK;
		for (int z = (int)std::floor((double)d.lo.z / BLOCK); z <= (int)std::floor((double)d.hi.z / BLOCK); z++) {
			for (int y = (int)std::floor((double)d.lo.y / BLOCK); y <= (int)std::floor((double)d.hi.y / BLOCK); y++) {
				for (int x = (int)std::floor((double)d.lo.x / BLOCK); x <= (int)std::floor((double)d.hi.x / BLOCK); x++) {
					const Vector3i s(((x % nblocks) + nblocks) % nblocks, ((y % nblocks) + nblocks) % nblocks, ((z % nblocks) + nblocks) % nblocks);
					uint8_t &seen = r_seen[((size_t)s.z * nblocks + s.y) * nblocks + s.x];
					if (!seen) {
						seen = 1;
						r_touched.push_back(s);
					}
				}
			}
		}
	}
	grow(dab_buffer, dab_capacity, (int64_t)gpu.size() * sizeof(GpuDab));
	grow(snap_buffer, snap_capacity, std::max<int64_t>(snap_count, 1) * 16);
	grow(result_buffer, result_capacity, results * 4);
	if (read_most * 4 > brush_capacity) {
		for (int b = 0; b < 5; b++) {
			int unused = 0;
			grow(brush_buffers[b], unused, read_most * 4);
		}
		brush_capacity = (int)(read_most * 4);
	}
	// The tiles: a read box is at most MAX_DAB_SIDE a side.
	constexpr int64_t TILE_BYTES = (int64_t)(MAX_DAB_SIDE / 8) * (MAX_DAB_SIDE / 8) * (MAX_DAB_SIDE / 8) * 4;
	for (int b = 5; b < 7; b++) {
		if (!brush_buffers[b].is_valid()) {
			int unused = 0;
			grow(brush_buffers[b], unused, TILE_BYTES);
			rd->buffer_clear(brush_buffers[b], 0, (uint32_t)TILE_BYTES);
		}
	}
	if (sets_stale || brush_set_stale || !brush_set.is_valid()) {
		// (grow() only marks the levels' sets stale.)
		if (brush_set.is_valid() && rd->uniform_set_is_valid(brush_set)) {
			rd->free_rid(brush_set);
		}
		TypedArray<RDUniform> uniforms;
		auto add = [&](RenderingDevice::UniformType p_type, int p_binding, const RID &p_rid) {
			Ref<RDUniform> u;
			u.instantiate();
			u->set_uniform_type(p_type);
			u->set_binding(p_binding);
			u->add_id(p_rid);
			uniforms.push_back(u);
		};
		add(RenderingDevice::UNIFORM_TYPE_IMAGE, 0, texture_rids[0]);
		if (!read_image) {
			Ref<RDUniform> sampled;
			sampled.instantiate();
			sampled->set_uniform_type(RenderingDevice::UNIFORM_TYPE_SAMPLER_WITH_TEXTURE);
			sampled->set_binding(1);
			sampled->add_id(sampler);
			sampled->add_id(texture_rids[0]);
			uniforms.push_back(sampled);
		}
		add(RenderingDevice::UNIFORM_TYPE_IMAGE, 2, stroke_rid);
		add(RenderingDevice::UNIFORM_TYPE_IMAGE, 13, stroke_material_rid);
		add(RenderingDevice::UNIFORM_TYPE_STORAGE_BUFFER, 3, dab_buffer);
		add(RenderingDevice::UNIFORM_TYPE_STORAGE_BUFFER, 4, snap_buffer);
		for (int b = 0; b < 7; b++) {
			add(RenderingDevice::UNIFORM_TYPE_STORAGE_BUFFER, 5 + b, brush_buffers[b]);
		}
		add(RenderingDevice::UNIFORM_TYPE_STORAGE_BUFFER, 12, result_buffer);
		brush_set = rd->uniform_set_create(uniforms, brush_shaders[0], 0);
		brush_set_stale = false;
	}
	PackedByteArray bytes;
	bytes.resize((int64_t)gpu.size() * sizeof(GpuDab));
	memcpy(bytes.ptrw(), gpu.data(), bytes.size());
	rd->buffer_update(dab_buffer, 0, (uint32_t)bytes.size(), bytes);
	if (snap_count > 0) {
		PackedByteArray snap_bytes;
		snap_bytes.resize(snap_count * 16);
		int32_t *o = (int32_t *)snap_bytes.ptrw();
		for (const std::vector<Vector3i> &list : dab_snaps) {
			for (const Vector3i &b : list) {
				*o++ = b.x;
				*o++ = b.y;
				*o++ = b.z;
				*o++ = 0;
			}
		}
		rd->buffer_update(snap_buffer, 0, (uint32_t)snap_bytes.size(), snap_bytes);
	}
	flushed_result_bytes = results * 4;
}

void ClipGpu::run_dabs(int64_t p_list) {
	auto run = [&](int p_pass, int p_dab, int64_t p_threads, int p_axis, int64_t p_groups = 0, const int32_t *p_rows = nullptr) {
		if (p_threads <= 0) {
			return;
		}
		PackedByteArray bytes;
		bytes.resize(48);
		int32_t *out = (int32_t *)bytes.ptrw();
		memset(out, 0, 48);
		out[0] = p_pass;
		out[1] = p_dab;
		out[2] = (int32_t)p_threads;
		out[3] = p_axis;
		out[4] = size;
		if (p_rows != nullptr) {
			out[5] = p_rows[0];
			out[6] = p_rows[1];
			memcpy(out + 8, p_rows + 2, 4 * 4);
		}
		rd->compute_list_bind_compute_pipeline(p_list, brush_pipelines[p_pass]);
		rd->compute_list_bind_uniform_set(p_list, brush_set, 0);
		rd->compute_list_set_push_constant(p_list, bytes, (uint32_t)bytes.size());
		const int64_t groups = p_groups > 0 ? p_groups : (p_threads + 127) / 128;
		const int64_t x = std::min<int64_t>(groups, 1024);
		rd->compute_list_dispatch(p_list, (uint32_t)x, (uint32_t)((groups + x - 1) / x), 1);
		rd->compute_list_add_barrier(p_list);
	};
	for (size_t k = 0; k < dabs.size(); k++) {
		const Dab &d = dabs[k];
		const Vector3i n = d.hi - d.lo + Vector3i(1, 1, 1);
		const Vector3i rn = d.read_hi - d.read_lo + Vector3i(1, 1, 1);
		const Vector3i e0 = d.lo - d.read_lo; // the edit box in the read box
		const int64_t read = (int64_t)rn.x * rn.y * rn.z;
		run(PASS_SNAP, (int)k, (int64_t)dab_snaps[k].size() * BLOCK_TEXELS, 0);
		run(PASS_BRUSH, (int)k, read, 0);
		if (d.redistance) {
			run(PASS_SEED, (int)k, read, 0);
			// Lines along each axis: x all of them, y those in the edit
			// box's x, z those in its x and y.
			const int32_t ranges[3][4] = { { 0, rn.y, 0, rn.z }, { e0.x, n.x, 0, rn.z }, { e0.x, n.x, e0.y, n.y } };
			for (int axis = 0; axis < 3; axis++) {
				const int64_t lines = (int64_t)ranges[axis][1] * ranges[axis][3];
				const int32_t rows[6] = { rn[axis], 16, ranges[axis][0], ranges[axis][1], ranges[axis][2], ranges[axis][3] };
				run(PASS_ROWS, (int)k, lines * rn[axis], axis, (lines + 15) / 16, rows);
			}
			const Vector3i tn = (rn + Vector3i(7, 7, 7)) / 8;
			run(PASS_TILES, (int)k, (int64_t)tn.x * tn.y * tn.z, 0);
		}
		run(PASS_COMMIT, (int)k, (int64_t)n.x * n.y * n.z, 0);
	}
	dabs.clear();
	dab_snaps.clear();
}

RID ClipGpu::read_results(const Callable &p_callback) {
	if (rd == nullptr || flushed_result_bytes == 0) {
		return RID();
	}
	const uint32_t bytes = (uint32_t)flushed_result_bytes;
	flushed_result_bytes = 0;
	const RID buffer = rd->storage_buffer_create(bytes);
	rd->buffer_copy(result_buffer, buffer, 0, 0, bytes);
	rd->buffer_get_data_async(buffer, p_callback, 0, bytes);
	return buffer;
}

PackedByteArray ClipGpu::read_results_now(const RID &p_results) {
	ERR_FAIL_COND_V(rd == nullptr || !p_results.is_valid(), PackedByteArray());
	return rd->buffer_get_data(p_results);
}

void ClipGpu::free_results(const RID &p_results) {
	if (rd != nullptr && p_results.is_valid()) {
		rd->free_rid(p_results);
	}
}
