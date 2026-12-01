#include "clip_gpu.h"

#include <godot_cpp/classes/rd_sampler_state.hpp>
#include <godot_cpp/classes/rd_shader_source.hpp>
#include <godot_cpp/classes/rd_shader_spirv.hpp>
#include <godot_cpp/classes/rd_texture_format.hpp>
#include <godot_cpp/classes/rd_texture_view.hpp>
#include <godot_cpp/classes/rd_uniform.hpp>
#include <godot_cpp/classes/rendering_server.hpp>
#include <godot_cpp/core/error_macros.hpp>
#include <godot_cpp/variant/typed_array.hpp>

#include <algorithm>
#include <cstring>

using namespace godot;

namespace {

enum Mode {
	MODE_WRITE, // queued blocks into the level
	MODE_FIX_INIT, // a fix's texels next to a crossing of the surface
	MODE_FIX_ROWS, // the squared distance to the crossings, one axis a pass
	MODE_FIX_WRITE, // the result into the level
	MODE_SURFACE, // which bricks of the touched blocks hold surface
	MODE_CHEBYSHEV, // brick distances, one axis a pass
	MODE_COUNT,
};

// The push constants, as ints.
enum Param {
	P_MODE,
	P_FIRST, // first block (write: queued; surface: touched)
	P_THREADS,
	P_UNUSED,
	P_A, // fix: first texel read (world)
	P_N = P_A + 4, // fix: texels read per axis
	P_WA = P_N + 4, // fix: first texel written (world)
	P_WN = P_WA + 4, // fix: texels written per axis
	P_FB = P_WN + 4, // the level's first brick in storage; w: the level
	P_SATURATED = P_FB + 4,
	P_SIZE,
	P_NB,
	P_AXIS,
	P_COUNT,
};

// Every mode in one source, compiled once a mode (MODE): one shader for
// them all ran ~8x slower on an Intel HD 4400 (registers for the largest
// mode). They share bindings, so one uniform set a level does for all. One thread an item (texel, brick), 128 a workgroup.
const char *CLIP_SHADER = R"(
layout(local_size_x = 128, local_size_y = 1, local_size_z = 1) in;
#ifdef READ_IMAGE
// (D3D12: one texture can't be a storage image and a sampled one in the same pass.)
layout(set = 0, binding = 0, rgba8) uniform restrict image3D level_image;
#define LEVEL_FETCH(c) imageLoad(level_image, c)
#else
layout(set = 0, binding = 0, rgba8) uniform restrict writeonly image3D level_image;
#define LEVEL_FETCH(c) texelFetch(level_texture, c, 0)
#endif
layout(set = 0, binding = 1, std430) restrict readonly buffer Origins { ivec4 origins[]; };
layout(set = 0, binding = 2, std430) restrict readonly buffer Texels { uint texels[]; };
layout(set = 0, binding = 3, std430) restrict buffer Dist0 { float dist0[]; };
layout(set = 0, binding = 4, std430) restrict buffer Dist1 { float dist1[]; };
layout(set = 0, binding = 5, std430) restrict readonly buffer Touched { ivec4 touched[]; };
layout(set = 0, binding = 6, std430) restrict buffer Surface { uint surface[]; };
layout(set = 0, binding = 7, std430) restrict buffer Cheb0 { uint cheb0[]; };
layout(set = 0, binding = 8, std430) restrict buffer Cheb1 { uint cheb1[]; };
layout(set = 0, binding = 9, r8) uniform restrict writeonly image2DArray brick_image;
// The level again, for reading: through the sampler (reading an RGBA8
// storage image is done in software on some GPUs: Haswell, ~10x slower).
#ifndef READ_IMAGE
layout(set = 0, binding = 10) uniform sampler3D level_texture;
#endif
layout(push_constant, std430) uniform Params {
	int mode, first, threads, unused;
	ivec4 a, n, wa, wn, fb;
	int saturated, size, nb, axis;
} p;

const float INF = 1e30;
const float CLAMP_TEXELS = 127.0 / 16.0;
const int LIMIT = 127; // DENSITY_LIMIT
const int MAX_BRICK = 8; // ClipGpu::MAX_BRICK_DISTANCE

ivec3 wrap3(ivec3 v, int m) {
	return v - m * ivec3(floor(vec3(v) / float(m)));
}
ivec3 unflatten(int i, ivec3 n) {
	return ivec3(i % n.x, (i / n.x) % n.y, i / (n.x * n.y));
}
int flatten(ivec3 v, ivec3 n) {
	return (v.z * n.y + v.y) * n.x + v.x;
}
// A world texel's density + its flag (edited chunk), from storage.
int density_at(ivec3 w, out bool edited) {
	vec4 t = LEVEL_FETCH(wrap3(w, p.size));
	edited = t.a > 0.5 / 255.0;
	return int(round(t.r * 255.0)) - 128;
}
bool is_clamped(int q, bool edited) {
	return edited && abs(q) >= p.saturated && p.saturated < LIMIT;
}
const int WINDOW = 9; // texels a fix's rows look either way: past the clamp
shared uint brick_surface[2];

void main() {
	int group = int(gl_WorkGroupID.y * gl_NumWorkGroups.x + gl_WorkGroupID.x);
	int local = int(gl_LocalInvocationID.x);
	if (MODE == 4) { // MODE_SURFACE
		// A workgroup two bricks, a thread a row of 8 texels.
		int k = local >> 6;
		int t = local & 63;
		int b = group * 2 + k;
		if (t == 0) {
			brick_surface[k] = 0u;
		}
		barrier();
		ivec3 brick = ivec3(0);
		if (b < p.threads) {
			int sub = b % 8;
			brick = touched[p.first + b / 8].xyz * 2 + ivec3(sub & 1, (sub >> 1) & 1, sub >> 2);
			bool any_surface = false;
			for (int x = 0; x < 8; x++) {
				int q = int(round(LEVEL_FETCH(brick * 8 + ivec3(x, t & 7, t >> 3)).r * 255.0)) - 128;
				any_surface = any_surface || (q > -LIMIT && q < LIMIT);
			}
			if (any_surface) {
				atomicOr(brick_surface[k], 1u);
			}
		}
		barrier();
		if (b < p.threads && t == 0) {
			surface[p.fb.w * p.nb * p.nb * p.nb + flatten(brick, ivec3(p.nb))] = brick_surface[k];
		}
		return;
	}
	int i = group * 128 + local;
	if (i >= p.threads) {
		return;
	}
	if (MODE == 0) { // MODE_WRITE
		int block = p.first + i / 4096;
		ivec3 t = unflatten(i % 4096, ivec3(16));
		imageStore(level_image, origins[block].xyz + t, unpackUnorm4x8(texels[block * 4096 + i % 4096]));
	} else if (MODE == 1) { // MODE_FIX_INIT
		ivec3 l = unflatten(i, p.n.xyz);
		bool edited;
		float here = float(density_at(p.a.xyz + l, edited)) / 16.0;
		float d = INF; // how far along an edge its nearest crossing is
		const ivec3 SIDES[6] = ivec3[](ivec3(-1, 0, 0), ivec3(1, 0, 0), ivec3(0, -1, 0), ivec3(0, 1, 0), ivec3(0, 0, -1), ivec3(0, 0, 1));
		for (int k = 0; k < 6; k++) {
			ivec3 m = l + SIDES[k];
			if (any(lessThan(m, ivec3(0))) || any(greaterThanEqual(m, p.n.xyz))) {
				continue;
			}
			bool e;
			float there = float(density_at(p.a.xyz + m, e)) / 16.0;
			if ((here > 0.0) != (there > 0.0)) {
				d = min(d, here / (here - there));
			}
		}
		dist0[i] = d < INF ? d * d : INF;
	} else if (MODE == 2) { // MODE_FIX_ROWS
		// The least of before + offset^2 along p.axis, within WINDOW. Run
		// along x, y and z in turn (ping-pong: x 0 -> 1, y 1 -> 0, z 0 -> 1)
		// from t^2 at texels next to a crossing t along an edge, it gives
		// the least |p - q|^2 + t_q^2 over them (as far as WINDOW): never
		// more than the squared distance to the nearest crossing (with the
		// crossing's own texel or the one across its edge; their offsets
		// are whole texels), and exactly that where the edge runs across
		// the line to it.
		ivec3 l = unflatten(i, p.n.xyz);
		int at, len, stride;
		if (p.axis == 0) {
			at = l.x;
			len = p.n.x;
			stride = 1;
		} else if (p.axis == 1) {
			at = l.y;
			len = p.n.y;
			stride = p.n.x;
		} else {
			at = l.z;
			len = p.n.z;
			stride = p.n.x * p.n.y;
		}
		float best = INF;
		for (int d = max(-WINDOW, -at); d <= min(WINDOW, len - 1 - at); d++) {
			float before = p.axis == 1 ? dist1[i + d * stride] : dist0[i + d * stride];
			best = min(best, before + float(d * d));
		}
		if (p.axis == 1) {
			dist0[i] = best;
		} else {
			dist1[i] = best;
		}
	} else if (MODE == 3) { // MODE_FIX_WRITE
		// A raw distance stays as it is unless the surface is clearly nearer
		// (near it both are about the same, and the raw one is finer).
		ivec3 w = p.wa.xyz + unflatten(i, p.wn.xyz);
		ivec3 s = wrap3(w, p.size);
		vec4 t = LEVEL_FETCH(s);
		int q = int(round(t.r * 255.0)) - 128;
		float here = float(q) / 16.0;
		float e = min(sqrt(dist1[flatten(w - p.a.xyz, p.n.xyz)]), CLAMP_TEXELS);
		if (!is_clamped(q, t.a > 0.5 / 255.0) && e > abs(here) - 0.25) {
			e = abs(here);
		}
		int r = clamp(int(round(e * 16.0)), 0, LIMIT);
		r = here > 0.0 ? max(r, 1) : -r;
		imageStore(level_image, s, vec4(float(r + 128) / 255.0, t.gba));
	} else { // MODE_CHEBYSHEV
		// The Chebyshev distance to the nearest brick with surface goes
		// axis by axis: along x to the nearest in the row, then the least
		// max(|dy|, that) along y, then the same along z. Bricks across the
		// level's edge (the far side of it in storage) don't count. Only the
		// bricks p.a .. p.a + p.n - 1 (from the level's first) are worked
		// out: those within reach of a changed one.
		// (A vector indexed by a variable isn't supported on every driver.)
		ivec3 dir = p.axis == 0 ? ivec3(1, 0, 0) : (p.axis == 1 ? ivec3(0, 1, 0) : ivec3(0, 0, 1));
		ivec3 from_first = p.a.xyz + unflatten(i, p.n.xyz);
		ivec3 b = wrap3(p.fb.xyz + from_first, p.nb);
		ivec3 lb = from_first * dir;
		int along = lb.x + lb.y + lb.z;
		int base = p.fb.w * p.nb * p.nb * p.nb;
		uint best = uint(MAX_BRICK);
		for (int d = -MAX_BRICK; d <= MAX_BRICK; d++) {
			if (along + d < 0 || along + d >= p.nb) {
				continue;
			}
			int j = base + flatten(wrap3(b + dir * d, p.nb), ivec3(p.nb));
			uint ad = uint(abs(d));
			if (p.axis == 0) {
				if (surface[j] != 0u) {
					best = min(best, ad);
				}
			} else {
				best = min(best, max(ad, p.axis == 1 ? cheb0[j] : cheb1[j]));
			}
		}
		int at = base + flatten(b, ivec3(p.nb));
		if (p.axis == 0) {
			cheb0[at] = best;
		} else if (p.axis == 1) {
			cheb1[at] = best;
		} else {
			imageStore(brick_image, ivec3(b.xy, p.fb.w * p.nb + b.z), vec4(float(best) / 255.0));
		}
	}
}
)";

// The most blocks one staging upload carries (16 MB of texels); more are
// written in several.
constexpr int MAX_FLUSH_BLOCKS = 1024;
// A fix reads at most this many texels a side (bigger ones go in pieces):
// its distance buffers stay a few MB.
constexpr int MAX_FIX_WRITTEN = 64;
} // namespace

bool ClipGpu::init(int p_size, int p_levels) {
	release();
	rd = RenderingServer::get_singleton()->get_rendering_device();
	read_image = RenderingServer::get_singleton()->get_current_rendering_driver_name() == "d3d12";
	ERR_FAIL_NULL_V_MSG(rd, false, "ClipGpu: no RenderingDevice (the terrain needs the Mobile or Forward+ renderer).");
	size = p_size;
	levels = p_levels;
	brick_count = p_size / BRICK;
	for (int mode = 0; mode < MODE_COUNT; mode++) {
		Ref<RDShaderSource> source;
		source.instantiate();
		source->set_stage_source(RenderingDevice::SHADER_STAGE_COMPUTE, vformat("#version 450\n#define MODE %d\n", mode) + read_define() + CLIP_SHADER);
		const Ref<RDShaderSPIRV> spirv = rd->shader_compile_spirv_from_source(source);
		const String error = spirv.is_valid() ? spirv->get_stage_compile_error(RenderingDevice::SHADER_STAGE_COMPUTE) : String("no SPIR-V");
		if (!error.is_empty()) {
			release();
			rd = nullptr;
			ERR_FAIL_V_MSG(false, "ClipGpu: " + error);
		}
		shaders[mode] = rd->shader_create_from_spirv(spirv);
		pipelines[mode] = rd->compute_pipeline_create(shaders[mode]);
	}
	Ref<RDSamplerState> sampler_state;
	sampler_state.instantiate(); // (nearest: texelFetch doesn't filter anyway)
	sampler = rd->sampler_create(sampler_state);
	Ref<RDTextureView> view;
	view.instantiate();
	Ref<RDTextureFormat> format;
	format.instantiate();
	format->set_texture_type(RenderingDevice::TEXTURE_TYPE_3D);
	format->set_format(RenderingDevice::DATA_FORMAT_R8G8B8A8_UNORM);
	format->set_width(size);
	format->set_height(size);
	format->set_depth(size);
	format->set_usage_bits(RenderingDevice::TEXTURE_USAGE_SAMPLING_BIT | RenderingDevice::TEXTURE_USAGE_STORAGE_BIT | RenderingDevice::TEXTURE_USAGE_CAN_COPY_FROM_BIT);
	for (int l = 0; l < p_levels; l++) {
		const RID rid = rd->texture_create(format, view);
		ERR_FAIL_COND_V_MSG(!rid.is_valid(), false, "ClipGpu: couldn't make a level's texture.");
		texture_rids.push_back(rid);
		Ref<Texture3DRD> texture;
		texture.instantiate();
		texture->set_texture_rd_rid(rid);
		textures.push_back(texture);
	}
	// Brick distances, all 0 to begin with (no skipping until worked out).
	Ref<RDTextureFormat> brick_format;
	brick_format.instantiate();
	brick_format->set_texture_type(RenderingDevice::TEXTURE_TYPE_2D_ARRAY);
	brick_format->set_format(RenderingDevice::DATA_FORMAT_R8_UNORM);
	brick_format->set_width(brick_count);
	brick_format->set_height(brick_count);
	brick_format->set_array_layers(brick_count * p_levels);
	brick_format->set_usage_bits(RenderingDevice::TEXTURE_USAGE_SAMPLING_BIT | RenderingDevice::TEXTURE_USAGE_STORAGE_BIT | RenderingDevice::TEXTURE_USAGE_CAN_COPY_TO_BIT);
	brick_rid = rd->texture_create(brick_format, view);
	ERR_FAIL_COND_V_MSG(!brick_rid.is_valid(), false, "ClipGpu: couldn't make the brick texture.");
	rd->texture_clear(brick_rid, Color(0, 0, 0, 0), 0, 1, 0, brick_count * p_levels);
	bricks.instantiate();
	bricks->set_texture_rd_rid(brick_rid);
	const int64_t brick_bytes = (int64_t)brick_count * brick_count * brick_count * p_levels * 4;
	surface_buffer = rd->storage_buffer_create((uint32_t)brick_bytes);
	rd->buffer_clear(surface_buffer, 0, (uint32_t)brick_bytes);
	// (Zero, "surface here", until worked out: a pass reads its neighbours'
	// values from before, outside what changed.)
	for (RID &rid : chebyshev_buffers) {
		rid = rd->storage_buffer_create((uint32_t)brick_bytes);
		rd->buffer_clear(rid, 0, (uint32_t)brick_bytes);
	}
	queued_blocks.assign(p_levels, {});
	queued_texels.assign(p_levels, {});
	first_bricks.assign(p_levels, Vector3i());
	fixes.clear();
	sets_stale = true;
	grow(origin_buffer, origin_capacity, 64 * 16);
	grow(texel_buffer, texel_capacity, 64 * BLOCK_TEXELS * 4);
	for (RID &buffer : dist_buffers) {
		int unused = 0;
		grow(buffer, unused, 4096);
	}
	dist_capacity = 4096;
	grow(touched_buffer, touched_capacity, 64 * 16);
	// The brushes' shaders now (compiling them takes a while on some
	// drivers: not at the first dab).
	init_brush();
	return true;
}

void ClipGpu::release() {
	if (rd == nullptr) {
		return;
	}
	release_brush();
	release_generator();
	for (const RID &set : uniform_sets) {
		if (set.is_valid() && rd->uniform_set_is_valid(set)) {
			rd->free_rid(set);
		}
	}
	uniform_sets.clear();
	for (Ref<Texture3DRD> &texture : textures) {
		texture->set_texture_rd_rid(RID());
	}
	textures.clear();
	if (bricks.is_valid()) {
		bricks->set_texture_rd_rid(RID());
		bricks.unref();
	}
	for (const RID &rid : texture_rids) {
		rd->free_rid(rid);
	}
	texture_rids.clear();
	for (RID *rid : { &brick_rid, &origin_buffer, &texel_buffer, &dist_buffers[0], &dist_buffers[1], &touched_buffer, &surface_buffer,
				 &chebyshev_buffers[0], &chebyshev_buffers[1], &sampler }) {
		if (rid->is_valid()) {
			rd->free_rid(*rid);
			*rid = RID();
		}
	}
	for (int mode = MODE_COUNT - 1; mode >= 0; mode--) {
		for (RID *rid : { &pipelines[mode], &shaders[mode] }) {
			if (rid->is_valid()) {
				rd->free_rid(*rid);
				*rid = RID();
			}
		}
	}
	origin_capacity = texel_capacity = dist_capacity = touched_capacity = 0;
	queued_blocks.clear();
	queued_texels.clear();
	fixes.clear();
	rd = nullptr;
}

bool ClipGpu::grow(RID &r_rid, int &r_capacity, int64_t p_bytes) {
	if (r_rid.is_valid() && p_bytes <= r_capacity) {
		return false;
	}
	if (r_rid.is_valid()) {
		rd->free_rid(r_rid);
	}
	r_capacity = (int)std::max<int64_t>(p_bytes, (int64_t)r_capacity * 3 / 2);
	r_rid = rd->storage_buffer_create((uint32_t)r_capacity);
	sets_stale = true;
	return true;
}

void ClipGpu::make_sets() {
	for (const RID &set : uniform_sets) {
		if (set.is_valid() && rd->uniform_set_is_valid(set)) {
			rd->free_rid(set);
		}
	}
	uniform_sets.clear();
	for (const RID &texture : texture_rids) {
		TypedArray<RDUniform> uniforms;
		auto add = [&](RenderingDevice::UniformType p_type, int p_binding, const RID &p_rid) {
			Ref<RDUniform> u;
			u.instantiate();
			u->set_uniform_type(p_type);
			u->set_binding(p_binding);
			u->add_id(p_rid);
			uniforms.push_back(u);
		};
		add(RenderingDevice::UNIFORM_TYPE_IMAGE, 0, texture);
		const RID buffers[] = { origin_buffer, texel_buffer, dist_buffers[0], dist_buffers[1], touched_buffer, surface_buffer, chebyshev_buffers[0], chebyshev_buffers[1] };
		for (int b = 0; b < 8; b++) {
			add(RenderingDevice::UNIFORM_TYPE_STORAGE_BUFFER, b + 1, buffers[b]);
		}
		add(RenderingDevice::UNIFORM_TYPE_IMAGE, 9, brick_rid);
		if (!read_image) {
			Ref<RDUniform> sampled;
			sampled.instantiate();
			sampled->set_uniform_type(RenderingDevice::UNIFORM_TYPE_SAMPLER_WITH_TEXTURE);
			sampled->set_binding(10);
			sampled->add_id(sampler);
			sampled->add_id(texture);
			uniforms.push_back(sampled);
		}
		uniform_sets.push_back(rd->uniform_set_create(uniforms, shaders[0], 0));
	}
	sets_stale = false;
}

void ClipGpu::dispatch(int64_t p_list, int p_level, int p_mode, int64_t p_threads, const int32_t *p_params) {
	dispatch_groups(p_list, p_level, p_mode, p_threads, (p_threads + 127) / 128, p_params);
}

void ClipGpu::dispatch_groups(int64_t p_list, int p_level, int p_mode, int64_t p_threads, int64_t p_groups, const int32_t *p_params) {
	if (p_threads <= 0) {
		return;
	}
	PackedByteArray bytes;
	bytes.resize(P_COUNT * 4);
	int32_t *out = (int32_t *)bytes.ptrw();
	memcpy(out, p_params, P_COUNT * 4);
	out[P_MODE] = p_mode;
	out[P_THREADS] = (int32_t)p_threads;
	out[P_SIZE] = size;
	out[P_NB] = brick_count;
	out[P_FB + 3] = p_level;
	rd->compute_list_bind_compute_pipeline(p_list, pipelines[p_mode]);
	rd->compute_list_bind_uniform_set(p_list, uniform_sets[p_level], 0);
	rd->compute_list_set_push_constant(p_list, bytes, (uint32_t)bytes.size());
	const int64_t x = std::min<int64_t>(p_groups, 1024);
	rd->compute_list_dispatch(p_list, (uint32_t)x, (uint32_t)((p_groups + x - 1) / x), 1);
	rd->compute_list_add_barrier(p_list);
}

void ClipGpu::queue_blocks(int p_level, const std::vector<Vector3i> &p_blocks, const std::vector<uint32_t> &p_texels, const std::vector<uint8_t> &p_generate, const Vector3i &p_origin) {
	ERR_FAIL_INDEX(p_level, (int)queued_blocks.size());
	ERR_FAIL_COND(p_texels.size() != p_blocks.size() * BLOCK_TEXELS || p_generate.size() != p_blocks.size());
	if (p_level == 0) {
		forget_snaps(p_blocks);
	}
	std::vector<Vector3i> &blocks = queued_blocks[p_level];
	blocks.insert(blocks.end(), p_blocks.begin(), p_blocks.end());
	std::vector<uint32_t> &texels = queued_texels[p_level];
	texels.insert(texels.end(), p_texels.begin(), p_texels.end());
	for (size_t i = 0; i < p_blocks.size(); i++) {
		if (p_generate[i]) {
			gen_blocks.push_back({ p_level, p_blocks[i], block_world(p_blocks[i], p_origin), true });
		}
	}
}

void ClipGpu::queue_generated(int p_level, const std::vector<Vector3i> &p_blocks, const Vector3i &p_origin) {
	ERR_FAIL_INDEX(p_level, (int)queued_blocks.size());
	if (p_level == 0) {
		forget_snaps(p_blocks);
	}
	for (const Vector3i &b : p_blocks) {
		gen_blocks.push_back({ p_level, b, block_world(b, p_origin), false });
	}
}

Vector3i ClipGpu::block_world(const Vector3i &p_block, const Vector3i &p_origin) const {
	Vector3i w;
	for (int a = 0; a < 3; a++) {
		w[a] = p_origin[a] + (((p_block[a] * BLOCK - p_origin[a]) % size) + size) % size;
	}
	return w;
}

void ClipGpu::queue_fix(int p_level, const Vector3i &p_lo, const Vector3i &p_hi, const Vector3i &p_read_lo, const Vector3i &p_read_hi, int p_saturated) {
	ERR_FAIL_INDEX(p_level, levels);
	// In pieces of at most MAX_FIX_WRITTEN a side (whole blocks), each
	// reading round itself.
	for (int z = p_lo.z; z <= p_hi.z; z += MAX_FIX_WRITTEN) {
		for (int y = p_lo.y; y <= p_hi.y; y += MAX_FIX_WRITTEN) {
			for (int x = p_lo.x; x <= p_hi.x; x += MAX_FIX_WRITTEN) {
				Fix fix;
				fix.level = p_level;
				fix.lo = Vector3i(x, y, z);
				fix.hi = (fix.lo + Vector3i(MAX_FIX_WRITTEN - 1, MAX_FIX_WRITTEN - 1, MAX_FIX_WRITTEN - 1)).min(p_hi);
				fix.read_lo = (fix.lo - Vector3i(FIX_MARGIN, FIX_MARGIN, FIX_MARGIN)).max(p_read_lo);
				fix.read_hi = (fix.hi + Vector3i(FIX_MARGIN, FIX_MARGIN, FIX_MARGIN)).min(p_read_hi);
				fix.saturated = p_saturated;
				fixes.push_back(fix);
			}
		}
	}
}

void ClipGpu::set_first_brick(int p_level, const Vector3i &p_storage_brick) {
	ERR_FAIL_INDEX(p_level, levels);
	first_bricks[p_level] = p_storage_brick;
}

void ClipGpu::flush() {
	if (rd == nullptr) {
		return;
	}
	int64_t total = 0;
	for (const std::vector<Vector3i> &blocks : queued_blocks) {
		total += (int64_t)blocks.size();
	}
	if (total == 0 && fixes.empty() && dabs.empty() && gen_blocks.empty()) {
		return;
	}
	// The blocks each level's bricks are worked out again for: those written
	// and those fixed (each once).
	const int nblocks = size / BLOCK;
	std::vector<std::vector<Vector3i>> touched(levels);
	{
		std::vector<uint8_t> seen((size_t)nblocks * nblocks * nblocks);
		for (int l = 0; l < levels; l++) {
			std::fill(seen.begin(), seen.end(), 0);
			auto touch = [&](const Vector3i &p_block) {
				uint8_t &s = seen[((size_t)p_block.z * nblocks + p_block.y) * nblocks + p_block.x];
				if (!s) {
					s = 1;
					touched[l].push_back(p_block);
				}
			};
			for (const Vector3i &b : queued_blocks[l]) {
				touch(b);
			}
			for (const GenBlock &g : gen_blocks) {
				if (g.level == l) {
					touch(g.block);
				}
			}
			for (const Fix &fix : fixes) {
				if (fix.level != l) {
					continue;
				}
				for (int z = fix.lo.z; z <= fix.hi.z; z += BLOCK) {
					for (int y = fix.lo.y; y <= fix.hi.y; y += BLOCK) {
						for (int x = fix.lo.x; x <= fix.hi.x; x += BLOCK) {
							const Vector3i w(x, y, z);
							Vector3i s;
							for (int a = 0; a < 3; a++) {
								s[a] = (((w[a] % size) + size) % size) / BLOCK;
							}
							touch(s);
						}
					}
				}
			}
			if (l == 0) {
				prepare_dabs(touched[0], seen);
			}
		}
	}
	int64_t touched_total = 0;
	int64_t dist_bytes = 4096;
	for (const std::vector<Vector3i> &t : touched) {
		touched_total += (int64_t)t.size();
	}
	for (const Fix &fix : fixes) {
		const Vector3i n = fix.read_hi - fix.read_lo + Vector3i(1, 1, 1);
		dist_bytes = std::max(dist_bytes, (int64_t)n.x * n.y * n.z * 4);
	}
	grow(touched_buffer, touched_capacity, std::max<int64_t>(touched_total, 1) * 16);
	if (grow(dist_buffers[0], dist_capacity, dist_bytes)) {
		int unused = 0;
		grow(dist_buffers[1], unused, dist_capacity);
	}
	const int64_t write_blocks = std::min<int64_t>(total, MAX_FLUSH_BLOCKS);
	grow(origin_buffer, origin_capacity, std::max<int64_t>(write_blocks, 1) * 16);
	grow(texel_buffer, texel_capacity, std::max<int64_t>(write_blocks, 1) * BLOCK_TEXELS * 4);
	if (sets_stale) {
		make_sets();
	}
	int32_t params[P_COUNT] = {};
	// 1. The blocks, MAX_FLUSH_BLOCKS an upload.
	PackedByteArray origins, texels;
	std::vector<std::pair<int, int64_t>> runs; // (level, blocks) in the staging buffers, in order
	int64_t staged = 0;
	auto write_staged = [&]() {
		if (staged == 0) {
			return;
		}
		rd->buffer_update(origin_buffer, 0, (uint32_t)(staged * 16), origins);
		rd->buffer_update(texel_buffer, 0, (uint32_t)(staged * BLOCK_TEXELS * 4), texels);
		const int64_t list = rd->compute_list_begin();
		int64_t first = 0;
		for (const auto &[l, count] : runs) {
			params[P_FIRST] = (int32_t)first;
			dispatch(list, l, MODE_WRITE, count * BLOCK_TEXELS, params);
			first += count;
		}
		rd->compute_list_end();
		runs.clear();
		staged = 0;
	};
	origins.resize(write_blocks * 16);
	texels.resize(write_blocks * BLOCK_TEXELS * 4);
	for (int l = 0; l < levels; l++) {
		const std::vector<Vector3i> &blocks = queued_blocks[l];
		for (size_t b = 0; b < blocks.size(); b++) {
			if (staged == write_blocks) {
				write_staged();
			}
			int32_t *o = (int32_t *)origins.ptrw() + staged * 4;
			o[0] = blocks[b].x * BLOCK;
			o[1] = blocks[b].y * BLOCK;
			o[2] = blocks[b].z * BLOCK;
			o[3] = 0;
			memcpy(texels.ptrw() + staged * BLOCK_TEXELS * 4, queued_texels[l].data() + b * BLOCK_TEXELS, BLOCK_TEXELS * 4);
			if (runs.empty() || runs.back().first != l) {
				runs.emplace_back(l, 0);
			}
			runs.back().second++;
			staged++;
		}
		queued_blocks[l].clear();
		queued_texels[l].clear();
	}
	write_staged();
	// 2 and 3 in one list.
	PackedByteArray touched_bytes;
	touched_bytes.resize(std::max<int64_t>(touched_total, 1) * 16);
	{
		int32_t *o = (int32_t *)touched_bytes.ptrw();
		for (const std::vector<Vector3i> &t : touched) {
			for (const Vector3i &b : t) {
				*o++ = b.x;
				*o++ = b.y;
				*o++ = b.z;
				*o++ = 0;
			}
		}
	}
	rd->buffer_update(touched_buffer, 0, (uint32_t)touched_bytes.size(), touched_bytes);
	const bool generate = prepare_generation();
	const int64_t list = rd->compute_list_begin();
	if (generate) {
		run_generation(list);
	}
	for (const Fix &fix : fixes) {
		const Vector3i n = fix.read_hi - fix.read_lo + Vector3i(1, 1, 1);
		const Vector3i wn = fix.hi - fix.lo + Vector3i(1, 1, 1);
		for (int a = 0; a < 3; a++) {
			params[P_A + a] = fix.read_lo[a];
			params[P_N + a] = n[a];
			params[P_WA + a] = fix.lo[a];
			params[P_WN + a] = wn[a];
		}
		params[P_SATURATED] = fix.saturated;
		const int64_t read = (int64_t)n.x * n.y * n.z;
		dispatch(list, fix.level, MODE_FIX_INIT, read, params);
		for (int axis = 0; axis < 3; axis++) {
			params[P_AXIS] = axis;
			dispatch(list, fix.level, MODE_FIX_ROWS, read, params);
		}
		dispatch(list, fix.level, MODE_FIX_WRITE, (int64_t)wn.x * wn.y * wn.z, params);
	}
	fixes.clear();
	run_dabs(list);
	int64_t first = 0;
	for (int l = 0; l < levels; l++) {
		if (touched[l].empty()) {
			continue;
		}
		params[P_FIRST] = (int32_t)first;
		// (A workgroup two bricks.)
		const int64_t touched_bricks = (int64_t)touched[l].size() * 8;
		dispatch_groups(list, l, MODE_SURFACE, touched_bricks, (touched_bricks + 1) / 2, params);
		first += (int64_t)touched[l].size();
		for (int a = 0; a < 3; a++) {
			params[P_FB + a] = first_bricks[l][a];
		}
		// The bricks within MAX_BRICK_DISTANCE of a touched one (counted from
		// the level's first brick: storage wraps, the level doesn't).
		Vector3i lo(brick_count, brick_count, brick_count), hi(-1, -1, -1);
		for (const Vector3i &block : touched[l]) {
			for (int a = 0; a < 3; a++) {
				const int from_first = (((block[a] * 2 - first_bricks[l][a]) % brick_count) + brick_count) % brick_count;
				lo[a] = std::min(lo[a], from_first);
				hi[a] = std::max(hi[a], from_first + 1);
			}
		}
		const Vector3i reach(MAX_BRICK_DISTANCE, MAX_BRICK_DISTANCE, MAX_BRICK_DISTANCE);
		lo = (lo - reach).maxi(0);
		hi = (hi + reach).mini(brick_count - 1);
		const Vector3i n = hi - lo + Vector3i(1, 1, 1);
		for (int a = 0; a < 3; a++) {
			params[P_A + a] = lo[a];
			params[P_N + a] = n[a];
		}
		for (int axis = 0; axis < 3; axis++) {
			params[P_AXIS] = axis;
			dispatch(list, l, MODE_CHEBYSHEV, (int64_t)n.x * n.y * n.z, params);
		}
	}
	rd->compute_list_end();
}
