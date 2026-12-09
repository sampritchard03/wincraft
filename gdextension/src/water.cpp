#include "water.h"

#include "parallel.h"

#include <godot_cpp/classes/rd_shader_source.hpp>
#include <godot_cpp/classes/rd_shader_spirv.hpp>
#include <godot_cpp/classes/rd_texture_format.hpp>
#include <godot_cpp/classes/rd_texture_view.hpp>
#include <godot_cpp/classes/rd_uniform.hpp>
#include <godot_cpp/classes/rendering_server.hpp>
#include <godot_cpp/core/error_macros.hpp>
#include <godot_cpp/variant/array.hpp>
#include <godot_cpp/variant/packed_float32_array.hpp>
#include <godot_cpp/variant/packed_vector4_array.hpp>
#include <godot_cpp/variant/typed_array.hpp>
#include <godot_cpp/variant/utility_functions.hpp>

#include <algorithm>
#include <cmath>
#include <cstring>
#include <limits>

using namespace godot;

namespace {

using Clock = std::chrono::steady_clock;

// Ground for the water: a little more than the density's zero. Drawn
// surfaces close up seams and slits narrower than a pixel (where a brush
// stroke meets the ground, a thin wall) that the points either side see as
// air: water ran through them, out of any bowl.
constexpr int8_t SOLID_ABOVE = -6; // (in 1/16 voxel: within 0.375 of the surface)
bool solid(int8_t p_density) {
	return p_density > SOLID_ABOVE;
}

double ms_since(Clock::time_point p_start) {
	return std::chrono::duration<double, std::milli>(Clock::now() - p_start).count();
}

// Water through a link: points a second per portal point, per square root
// of a voxel of drop (water falling h runs out at ~sqrt(2gh)). Tuned so a
// basin of tens of thousands of points fills through a channel a few
// points across in a few seconds.
constexpr double FLOW_SPEED = 40.0;
constexpr size_t MAX_PORTAL = 256; // portal points kept a link
// A region whose water would come to at most this many points joins its
// body at once (digging under water, widening a lake); bigger ones fill.
constexpr double INSTANT_POINTS = 4096.0;
// A flood fill goes no farther than this from where it began, nor past
// this many points (the rest stays dry): below sea level the terrain's caves
// run on for thousands of chunks.
constexpr int MAX_FILL_REACH = 160;
constexpr int POOL_FILL_REACH = 24; // (from a pool: see finish_fill())
constexpr size_t MAX_FILL_POINTS = 1500000;
// Filling also goes at least this fast: a body fills from empty in at most
// about this long, however big (a gameplay rule, not physics: the sea
// flooding a cave system shouldn't take minutes).
constexpr double FILL_SECONDS = 5.0;
constexpr double FILL_BUDGET_MS = 2.0; // a frame's flood filling, at most
constexpr double FLOW_BUDGET_MS = 1.5; // a tick of flowing water, at most
constexpr double TICK = 1.0 / 30.0; // flowing water's steps
constexpr int MAX_TICKS_PER_FRAME = 2;
constexpr float FLOW_MIN = 0.004f; // less than this dries up
constexpr float FLOW_SPREAD_MIN = 0.08f; // a film thinner than this stays put (unless it can run downhill)
constexpr float FLOW_MOVE_MIN = 0.01f; // smaller exchanges aren't worth waking for
constexpr float FLOW_DRAWN = 0.02f; // less isn't drawn
constexpr float DRY_STEP = 0.004f; // a film at rest dries this much a visit...
constexpr double DRY_INTERVAL = 0.1; // ... this often (at most 4096 points a visit)
// Pools: water at rest at least this deep (resting on something) is tried;
// at least this much water in a hollow makes one; a pool's flood goes no
// farther than this from where it began, nor past this many points.
constexpr float POOL_REST = 0.25f;
constexpr double MIN_POOL = 12.0;
constexpr int MAX_POOL_REACH = 128;
constexpr size_t MAX_POOL_POINTS = 400000;
constexpr double POOL_BUDGET_MS = 1.0; // a frame's pool flooding, at most
constexpr int EDITED_REACH = 320; // edited chunks this near the view are tracked (see track_edited_near())
constexpr int MAX_POCKET_REACH = 192; // sea a drain reaches this far through is the open sea
constexpr size_t MAX_POCKET_POINTS = 600000;
constexpr size_t MAX_SPILLS = 16; // places a full body spills over its rim from
constexpr double MAX_EXCESS = 400.0; // water a full body keeps waiting to spill, at most
constexpr int PAGE_UPLOAD_BUDGET = 16; // pages a frame (32 KB each)
constexpr double PACK_BUDGET_MS = 1.5; // packing chunks for the GPU, a frame (at least one)
constexpr int WATERFALL_POINTS = 24; // portal points a filling link pours from
constexpr int PAGE_WORDS = Water::POINTS / 4;

const Vector3i SIDES[6] = { Vector3i(-1, 0, 0), Vector3i(1, 0, 0), Vector3i(0, -1, 0), Vector3i(0, 1, 0), Vector3i(0, 0, -1), Vector3i(0, 0, 1) };
const Vector3i ACROSS[4] = { Vector3i(1, 0, 0), Vector3i(0, 0, 1), Vector3i(-1, 0, 0), Vector3i(0, 0, -1) };

// Two modes: 0 writes table entries, 1 writes atlas pages (a thread four
// points). Every binding is used by both, so one uniform set does.
const char *WATER_SHADER = R"(
layout(local_size_x = 64, local_size_y = 1, local_size_z = 1) in;
layout(set = 0, binding = 0, r16f) uniform restrict writeonly image3D table_image;
layout(set = 0, binding = 1, r8) uniform restrict writeonly image3D atlas_image;
layout(set = 0, binding = 2, std430) restrict readonly buffer Entries { ivec4 entries[]; };
layout(set = 0, binding = 3, std430) restrict readonly buffer Words { uint words[]; };
layout(set = 0, binding = 4, std430) restrict readonly buffer Origins { ivec4 origins[]; };
layout(push_constant, std430) uniform Params {
	int count, unused0, unused1, unused2;
} p;

void main() {
	int i = int(gl_WorkGroupID.y * gl_NumWorkGroups.x + gl_WorkGroupID.x) * 64 + int(gl_LocalInvocationID.x);
	if (i >= p.count) {
		return;
	}
	if (MODE == 0) {
		imageStore(table_image, entries[i].xyz, vec4(float(entries[i].w))); // (exact: under 2048)
	} else {
		int page = i / 8192;
		int first = (i % 8192) * 4;
		uint w = words[i];
		ivec3 o = origins[page].xyz;
		for (int k = 0; k < 4; k++) {
			int at = first + k;
			imageStore(atlas_image, o + ivec3(at & 31, (at >> 5) & 31, at >> 10), vec4(float((w >> (8 * k)) & 255u) / 255.0));
		}
	}
}
)";

} // namespace

// --- Bodies -----------------------------------------------------------------

void Water::Body::add(int p_y, int p_count) {
	if (rows.empty()) {
		y0 = p_y;
		rows.assign(1, 0);
	}
	if (p_y < y0) {
		rows.insert(rows.begin(), (size_t)(y0 - p_y), 0);
		y0 = p_y;
	}
	if (p_y >= y0 + (int)rows.size()) {
		rows.resize((size_t)(p_y - y0 + 1), 0);
	}
	rows[p_y - y0] += p_count;
	cells += p_count;
}

float Water::Body::level_for(double p_volume) const {
	double left = std::max(p_volume, 0.0);
	for (size_t i = 0; i < rows.size(); i++) {
		const double n = rows[i];
		if (n <= 0.0) {
			continue;
		}
		if (left < n) {
			return (float)((y0 + (int)i) - 0.5 + left / n);
		}
		left -= n;
	}
	return (float)(y0 + (int)rows.size()) - 0.5f;
}

double Water::Body::volume_below(float p_level) const {
	double v = 0.0;
	for (size_t i = 0; i < rows.size(); i++) {
		const float bottom = (float)(y0 + (int)i) - 0.5f;
		if (p_level <= bottom) {
			break;
		}
		v += rows[i] * std::min(1.0, (double)(p_level - bottom));
	}
	return v;
}

// --- Setup -----------------------------------------------------------------

void Water::open(VoxelWorld *p_world) {
	close();
	world = p_world;
	const IslandSettings &s = world->get_settings();
	has_sea = world->has_generated_water();
	ground_tops.open(world);
	sea_level = s.sea_level;
	world_size = world->world_size();
	y_min = world->y_min();
	y_max = world->y_max();
	chunk_y0 = floor_div(y_min, C);
	table_size = Vector3i(world_size / C, floor_div(y_max - 1, C) - chunk_y0 + 1, world_size / C);
}

void Water::close() {
	world = nullptr;
	ground_tops.close();
	chunks.clear();
	dirty_list.clear();
	for (Body &b : bodies) {
		b = Body();
	}
	links.clear();
	fills.clear();
	retags.clear();
	sky_cache.clear();
	flow.clear();
	active.clear();
	next_active.clear();
	carry.clear();
	drying.clear();
	pool_candidates.clear();
	pools.clear();
	pockets.clear();
	ocean_until.clear();
	edited_queue.clear();
	edited_scan_clock = 0.0;
	has_view = false;
	cached_track = nullptr;
	cached_flow = nullptr;
	forget_densities();
	flow_cells = 0;
	tick_time = 0.0;
	free_pages.clear();
	for (int p = ATLAS_PAGES * ATLAS_PAGES * ATLAS_PAGES - 1; p >= 0; p--) {
		free_pages.push_back(p);
	}
}

// --- Tracking ----------------------------------------------------------------

Water::WChunk &Water::track(const Vector3i &p_key) {
	if (cached_track != nullptr && p_key == cached_track_key) {
		return *cached_track;
	}
	auto it = chunks.find(p_key);
	if (it != chunks.end()) {
		cached_track_key = p_key;
		cached_track = &it->second;
		return it->second;
	}
	const Clock::time_point track_start = Clock::now();
	WChunk &w = chunks[p_key];
	w.tag.assign(POINTS, TAG_DRY);
	w.solid.assign(POINTS / 64, 0);
	{
		int8_t u;
		const int8_t *d = world->chunk_densities(p_key, u);
		if (d == nullptr) {
			std::fill(w.solid.begin(), w.solid.end(), solid(u) ? ~0ull : 0ull);
		} else {
			for (int i = 0; i < POINTS; i++) {
				if (solid(d[i])) {
					w.solid[i >> 6] |= 1ull << (i & 63);
				}
			}
		}
	}
	// The sea: air below sea level under open sky as generated. (Dug out
	// since, it's dry: see seed_dug().)
	if (has_sea && (float)(p_key.y * C) - 0.5f < sea_level) {
		const std::vector<int16_t> &tops = sky_tops(p_key);
		int8_t u;
		const int8_t *d = world->chunk_densities(p_key, u);
		for (int z = 0; z < C; z++) {
			for (int x = 0; x < C; x++) {
				const int top = tops[z * C + x];
				for (int y = C - 1; y >= 0; y--) {
					const int wy = p_key.y * C + y;
					if (wy <= top || (float)wy - 0.5f >= sea_level) {
						if (wy <= top) {
							break;
						}
						continue;
					}
					const int i = (z * C + y) * C + x;
					if (!solid(d != nullptr ? d[i] : u)) {
						w.tag[i] = TAG_SEA;
					}
				}
			}
		}
	}
	if (has_sea && (float)(p_key.y * C) - 0.5f < sea_level && world->chunk_edited(p_key)) {
		seed_dug(p_key, w);
	}
	mark_dirty(p_key);
	track_ms_frame += ms_since(track_start);
	cached_track_key = p_key;
	cached_track = &w;
	return w;
}

bool Water::sky_step(const Vector3i &p_key, Clock::time_point p_deadline) {
	Sky &sky = sky_cache[Vector3i(p_key.x, 0, p_key.z)];
	if (sky.next == INT32_MAX) {
		sky.tops.assign(C * C, INT16_MIN);
		sky.left = C * C;
		// From the highest chunk the generator puts anything in (the sea
		// is the generator's: under open sky as generated, whatever has
		// been built over it or dug since).
		const int top_chunk = floor_div(y_max - 1, C);
		sky.next = std::min(top_chunk, floor_div((int)std::ceil(world->generated_column_top(p_key.x, p_key.z)), C));
	}
	while (sky.next >= chunk_y0 && sky.left > 0) {
		const Vector3i chunk(p_key.x, sky.next, p_key.z);
		if ((world->chunk_needs_loading(chunk) || world->chunk_edited(chunk)) && Clock::now() >= p_deadline) {
			return false;
		}
		int8_t u;
		const int8_t *d = generated_at(chunk, sky_buffer, u);
		sky.next--;
		if (d == nullptr && !solid(u)) {
			continue; // all air
		}
		for (int z = 0; z < C; z++) {
			for (int x = 0; x < C; x++) {
				int16_t &top = sky.tops[z * C + x];
				if (top != INT16_MIN) {
					continue;
				}
				for (int y = C - 1; y >= 0; y--) {
					if (solid(d != nullptr ? d[(z * C + y) * C + x] : u)) {
						top = (int16_t)(chunk.y * C + y);
						sky.left--;
						break;
					}
				}
			}
		}
	}
	sky.left = 0;
	sky.next = chunk_y0 - 1;
	return true;
}

const int8_t *Water::generated_at(const Vector3i &p_chunk, std::vector<int8_t> &r_buffer, int8_t &r_uniform) const {
	if (!world->chunk_edited(p_chunk)) {
		return world->chunk_densities(p_chunk, r_uniform); // (the same)
	}
	return world->generated_densities(p_chunk, r_buffer, r_uniform) ? r_buffer.data() : nullptr;
}

void Water::seed_dug(const Vector3i &p_key, WChunk &r_chunk) {
	// Air dug out of ground that was there (in a save from before this
	// session, so nothing saw it dug) next to the sea: the sea flows in, at
	// once (as it would have when it was dug). Within the chunk, and from
	// neighbours already tracked.
	int8_t gu;
	const int8_t *g = generated_at(p_key, track_buffer, gu);
	int8_t u;
	const int8_t *d = world->chunk_densities(p_key, u);
	const Vector3i base(p_key.x * C, p_key.y * C, p_key.z * C);
	std::vector<Vector3i> seeds;
	for (int z = 0; z < C; z++) {
		for (int y = 0; y < C; y++) {
			const int wy = base.y + y;
			if ((float)wy - 0.5f >= sea_level) {
				break;
			}
			for (int x = 0; x < C; x++) {
				const int i = (z * C + y) * C + x;
				if (r_chunk.tag[i] != TAG_DRY || solid(d != nullptr ? d[i] : u) || !solid(g != nullptr ? g[i] : gu)) {
					continue; // (only dug-out air)
				}
				const Vector3i p = base + Vector3i(x, y, z);
				for (const Vector3i &s : SIDES) {
					const Vector3i n = p + s;
					if (!in_world_y(n.y)) {
						continue;
					}
					const Vector3i nk = key_of(n);
					uint8_t t;
					if (nk == p_key) {
						t = r_chunk.tag[local_of(n)];
					} else {
						auto it = chunks.find(nk);
						if (it == chunks.end()) {
							continue;
						}
						t = it->second.tag[local_of(n)];
					}
					if (resolve(t) == TAG_SEA) {
						seeds.push_back(p);
						break;
					}
				}
			}
		}
	}
	if (!seeds.empty()) {
		Fill fill;
		fill.source = TAG_SEA;
		fill.seeds = std::move(seeds);
		fill.instant = true;
		fills.push_back(std::move(fill));
	}
}

void Water::track_edited_near(Clock::time_point p_deadline) {
	// Every so often (or having moved): edited chunks below sea level near
	// the view not tracked yet, nearest last (taken from the back).
	if (has_view && (edited_scan_clock <= 0.0 || view_point.distance_to(scanned_at) > 64.0f)) {
		edited_scan_clock = 2.0;
		scanned_at = view_point;
		const Vector3i v((int)view_point.x, (int)view_point.y, (int)view_point.z);
		std::vector<Vector3i> found;
		world->edited_chunks_in(Vector3i(v.x - EDITED_REACH, y_min, v.z - EDITED_REACH), Vector3i(v.x + EDITED_REACH, (int)std::ceil(sea_level), v.z + EDITED_REACH), found);
		edited_queue.clear();
		for (const Vector3i &c : found) {
			if (c.y < chunk_y0 || c.y >= chunk_y0 + table_size.y || (float)(c.y * C) - 0.5f >= sea_level) {
				continue;
			}
			if (chunks.find(key_of(c * C)) == chunks.end()) {
				edited_queue.push_back(c);
			}
		}
		const Vector3 at = view_point;
		std::sort(edited_queue.begin(), edited_queue.end(), [&](const Vector3i &a, const Vector3i &b) {
			return (Vector3(a * C) - at).length_squared() > (Vector3(b * C) - at).length_squared();
		});
	}
	bool first = true;
	while (!edited_queue.empty() && (first || Clock::now() < p_deadline)) {
		const Vector3i c = edited_queue.back();
		edited_queue.pop_back();
		const Vector3i key = key_of(c * C);
		if (chunks.find(key) != chunks.end()) {
			continue;
		}
		track(key);
		first = false;
	}
}

void Water::run_pockets(Clock::time_point p_deadline) {
	int steps = 0;
	while (!pockets.empty()) {
		Pocket &pk = pockets.front();
		bool ocean = false;
		while (pk.head < pk.queue.size() && !ocean) {
			if ((++steps & 63) == 0 && Clock::now() >= p_deadline) {
				return;
			}
			const Vector3i c = pk.queue[pk.head++];
			for (const Vector3i &s : SIDES) {
				const Vector3i m = c + s;
				if (!in_world_y(m.y)) {
					continue;
				}
				const Vector3i k = key_of(m);
				if (chunks.find(k) == chunks.end() && Clock::now() >= p_deadline) {
					pk.head--; // (tracking it can take a while: next frame)
					return;
				}
				WChunk &w = track(k);
				const int i = local_of(m);
				if (w.is_solid(i) || resolve(w.tag[i]) != TAG_SEA) {
					continue;
				}
				const int64_t id = ((int64_t)(m.y - y_min) << 40) ^ ((int64_t)(m.z & 0xFFFFF) << 20) ^ (int64_t)(m.x & 0xFFFFF);
				if (!pk.seen.insert(id).second) {
					continue;
				}
				const Vector3i off = (m - pk.origin).abs();
				if (std::max(off.x, off.z) > MAX_POCKET_REACH || pk.queue.size() >= MAX_POCKET_POINTS) {
					ocean = true; // (the open sea: it isn't drained)
					break;
				}
				pk.queue.push_back(m);
			}
		}
		if (ocean) {
			ocean_until[key_of(pk.origin)] = clock + 10.0;
		} else {
			// Cut off from the open sea: a lake of its own now, which can be
			// drained like any other.
			const int t = new_body();
			if (t >= 0) {
				Body &b = bodies[t];
				b.pool = true;
				for (const Vector3i &p : pk.queue) {
					const Vector3i k = key_of(p);
					track(k).tag[local_of(p)] = (uint8_t)t;
					mark_dirty(k);
					b.grow_box(p);
					b.add(p.y, 1);
				}
				b.cap = sea_level;
				b.volume = b.volume_below(sea_level);
				b.level = sea_level;
			}
		}
		pockets.pop_front();
	}
}

const std::vector<int16_t> &Water::sky_tops(const Vector3i &p_key) {
	sky_step(p_key, Clock::time_point::max());
	return sky_cache[Vector3i(p_key.x, 0, p_key.z)].tops;
}

void Water::mark_dirty(const Vector3i &p_key) {
	auto it = chunks.find(p_key);
	if (it != chunks.end() && !it->second.dirty) {
		it->second.dirty = true;
		dirty_list.push_back(p_key);
	}
}

uint8_t Water::tag_at(const Vector3i &p) {
	if (!in_world_y(p.y)) {
		return TAG_DRY;
	}
	return track(key_of(p)).tag[local_of(p)];
}

int8_t Water::density_at(const Vector3i &p) const {
	const Vector3i key = key_of(p);
	if (key != cached_density_key) {
		cached_density = world->chunk_densities(key, cached_uniform);
		cached_density_key = key;
	}
	return cached_density != nullptr ? cached_density[local_of(p)] : cached_uniform;
}

void Water::before_edit(const Vector3i &p_min, const Vector3i &p_max) {
	if (world == nullptr) {
		return;
	}
	forget_densities();
	const Vector3i lo = p_min - Vector3i(1, 1, 1), hi = p_max + Vector3i(1, 1, 1);
	for (int cz = lo.z >> 5; cz <= hi.z >> 5; cz++) {
		for (int cy = std::max(lo.y >> 5, chunk_y0); cy <= std::min(hi.y >> 5, chunk_y0 + table_size.y - 1); cy++) {
			for (int cx = lo.x >> 5; cx <= hi.x >> 5; cx++) {
				track(key_of(Vector3i(cx * C, cy * C, cz * C)));
			}
		}
	}
}

void Water::before_edit_chunk(const Vector3i &p_chunk) {
	if (world != nullptr && p_chunk.y >= chunk_y0 && p_chunk.y < chunk_y0 + table_size.y) {
		track(key_of(p_chunk * C));
	}
}

void Water::after_edit(const Vector3i &p_min, const Vector3i &p_max) {
	if (world == nullptr) {
		return;
	}
	forget_densities();
	const Vector3i lo = p_min - Vector3i(1, 1, 1), hi = p_max + Vector3i(1, 1, 1);
	std::vector<Vector3i> candidates; // dry air in the box
	for (int cz = lo.z >> 5; cz <= hi.z >> 5; cz++) {
		for (int cy = std::max(lo.y >> 5, chunk_y0); cy <= std::min(hi.y >> 5, chunk_y0 + table_size.y - 1); cy++) {
			for (int cx = lo.x >> 5; cx <= hi.x >> 5; cx++) {
				const Vector3i base(cx * C, cy * C, cz * C);
				const Vector3i key = key_of(base);
				WChunk &w = track(key); // (if nothing tracked it before the edit: from now on)
				int8_t u;
				const int8_t *d = world->chunk_densities(key, u);
				auto fit = flow.find(key);
				FlowChunk *f = fit != flow.end() && fit->second.wet > 0 ? &fit->second : nullptr;
				const Vector3i a = lo.max(base), b = hi.min(base + Vector3i(C - 1, C - 1, C - 1));
				for (int z = a.z; z <= b.z; z++) {
					for (int y = a.y; y <= b.y; y++) {
						for (int x = a.x; x <= b.x; x++) {
							const Vector3i p(x, y, z);
							const int i = local_of(p);
							uint8_t &t = w.tag[i];
							const bool now_solid = solid(d != nullptr ? d[i] : u);
							w.set_solid(i, now_solid);
							if (now_solid) {
								// Filled in: a body's region shrinks (its water
								// rises), flowing water there is pushed out (lost).
								if (is_body(t)) {
									Body &body = bodies[resolve(t)];
									body.add(y, -1);
									body.level = body.level_for(body.volume);
								}
								if (t != TAG_PENDING && t != TAG_POOLING) {
									t = TAG_DRY;
								}
								if (f != nullptr && f->amount[i] > 0.0f) {
									f->amount[i] = 0.0f;
									f->wet--;
									flow_cells--;
								}
							} else {
								if (t == TAG_DRY) {
									candidates.push_back(p);
								}
								if (f != nullptr && f->amount[i] > 0.0f) {
									wake(wrap(p));
								}
							}
						}
					}
				}
				mark_dirty(key);
			}
		}
	}
	// Dry air next to a body's region (below the most it can rise to) is
	// flood filled from there.
	std::unordered_map<int, std::vector<Vector3i>> seeds;
	for (const Vector3i &p : candidates) {
		for (const Vector3i &s : SIDES) {
			const Vector3i n = p + s;
			if (!in_world_y(n.y)) {
				continue;
			}
			const int t = tag_at(n);
			if (is_water_tag(t) && (float)p.y - 0.5f < cap_of(t)) {
				seeds[resolve(t)].push_back(p);
				// Air next to flowing water may let it through now.
				wake(wrap(n));
				break;
			}
		}
		// (Flowing water above new air falls into it.)
		wake(wrap(p + Vector3i(0, 1, 0)));
	}
	for (auto &[t, list] : seeds) {
		Fill fill;
		fill.source = t;
		fill.seeds = std::move(list);
		fills.push_back(std::move(fill));
	}
}

// --- Flood fills -------------------------------------------------------------

int Water::new_body() {
	for (int t = FIRST_BODY; t < MAX_TAGS; t++) {
		if (!bodies[t].used && bodies[t].alias < 0) {
			bodies[t] = Body();
			bodies[t].used = true;
			return t;
		}
	}
	return -1;
}

void Water::print_verbose_overflow(size_t p_points) {
	UtilityFunctions::print(vformat("Water: a flood fill stopped at its limits (%d points, %d voxels from where it began); beyond stays dry.", (int64_t)p_points, MAX_FILL_REACH));
}

void Water::run_fills(Clock::time_point p_deadline) {
	Vector3i cached_key(INT32_MIN, INT32_MIN, INT32_MIN);
	WChunk *cw = nullptr;
	// Points the chunk of p up; false if that would mean tracking or
	// loading one (slow: generating a chunk takes milliseconds) and the
	// time is up.
	auto select = [&](const Vector3i &p) {
		const Vector3i k = key_of(p);
		if (cw == nullptr || k != cached_key) {
			const bool fresh = chunks.find(k) == chunks.end();
			if ((fresh || world->chunk_needs_loading(k)) && Clock::now() >= p_deadline) {
				return false;
			}
			if (fresh && has_sea && (float)(k.y * C) - 0.5f < sea_level && !sky_step(k, p_deadline)) {
				return false; // (its sky is being worked out: more next frame)
			}
			cached_key = k;
			cw = &track(k);
		}
		return true;
	};
	int steps = 0;
	while (!fills.empty()) {
		Fill &f = fills.front();
		if (!f.started) {
			f.started = true;
			if (!is_water_tag(f.source)) {
				fills.pop_front();
				continue;
			}
			f.source = resolve(f.source);
			f.cap = cap_of(f.source);
			// From a pool, only a little way: farther, it's found a way out
			// (see finish_fill()).
			f.reach = f.source != TAG_SEA && bodies[f.source].pool ? POOL_FILL_REACH : MAX_FILL_REACH;
			if (!f.seeds.empty()) {
				f.origin = f.seeds[0];
			}
			for (const Vector3i &s : f.seeds) {
				if (!in_world_y(s.y)) {
					continue;
				}
				cw = &track(key_of(s));
				cached_key = key_of(s);
				const int i = local_of(s);
				uint8_t &t = cw->tag[i];
				if (t == TAG_DRY && !cw->is_solid(i) && (float)s.y - 0.5f < f.cap) {
					t = TAG_PENDING;
					f.queue.push_back(s);
					f.region.grow_box(s);
					f.region.add(s.y, 1);
				}
			}
			f.seeds = std::vector<Vector3i>();
		}
		while (f.head < f.queue.size()) {
			if ((++steps & 63) == 0 && Clock::now() >= p_deadline) {
				return; // more next frame
			}
			const Vector3i c = f.queue[f.head++];
			for (const Vector3i &s : SIDES) {
				const Vector3i m = c + s;
				if (!in_world_y(m.y)) {
					continue;
				}
				if (!select(m)) {
					f.head--; // (this point again next frame: what it found stays found)
					return;
				}
				const int i = local_of(m);
				uint8_t &t = cw->tag[i];
				if (t == TAG_DRY) {
					const Vector3i off = (m - f.origin).abs();
					if (std::max(off.x, std::max(off.y, off.z)) > f.reach) {
						f.overflow = true;
						continue;
					}
					if (f.queue.size() < MAX_FILL_POINTS && (float)m.y - 0.5f < f.cap && !cw->is_solid(i)) {
						t = TAG_PENDING;
						f.queue.push_back(m);
						f.region.grow_box(m);
						f.region.add(m.y, 1);
						if (f.queue.size() >= MAX_FILL_POINTS) {
							f.overflow = true;
						}
					}
				} else if (t != TAG_PENDING && is_water_tag(t)) {
					std::vector<Vector3i> &contact = f.contacts[resolve(t)];
					if (contact.size() < MAX_PORTAL) {
						contact.push_back(c);
					}
				}
			}
		}
		if (f.target < 0) {
			const Clock::time_point finish_start = Clock::now();
			finish_fill(f);
			finish_ms_max = std::max(finish_ms_max, ms_since(finish_start));
		}
		// Its points get their tag, a slice a frame.
		{
			Vector3i cached(INT32_MIN, INT32_MIN, INT32_MIN);
			WChunk *w = nullptr;
			for (; f.tagged < f.queue.size(); f.tagged++) {
				if ((f.tagged & 2047) == 0 && Clock::now() >= p_deadline) {
					return;
				}
				const Vector3i &p = f.queue[f.tagged];
				const Vector3i k = key_of(p);
				if (w == nullptr || k != cached) {
					cached = k;
					w = &track(k);
					mark_dirty(k);
				}
				uint8_t &t = w->tag[local_of(p)];
				if (t == TAG_PENDING) {
					t = (uint8_t)f.target;
				}
			}
		}
		fills.pop_front();
		cw = nullptr; // (bodies' tags may have changed under the cache's chunk)
	}
}

void Water::finish_fill(Fill &r_fill) {
	r_fill.target = TAG_DRY;
	if (r_fill.queue.empty()) {
		return;
	}
	const int source = resolve(r_fill.source);
	if (!is_water_tag(source)) {
		r_fill.target = TAG_DRY;
		return;
	}
	if (r_fill.overflow && source != TAG_SEA && bodies[source].pool) {
		// An edit opened a pool up to somewhere open (it reached the
		// fill's limit): it drains out through the gap, down to its
		// lowest point, as flowing water (run_overflow()), rather than
		// filling all the land below its level. The region stays dry.
		Body &b = bodies[source];
		std::vector<Vector3i> gap(r_fill.queue.begin(), r_fill.queue.begin() + (std::ptrdiff_t)std::min<size_t>(r_fill.queue.size(), 64));
		std::sort(gap.begin(), gap.end(), [](const Vector3i &a, const Vector3i &c) { return a.y < c.y; });
		b.spills.clear();
		for (size_t i = 0; i < gap.size() && b.spills.size() < MAX_SPILLS; i++) {
			b.spills.push_back(gap[i]);
		}
		b.has_spill = true;
		b.full = false;
		b.cap = std::min(b.cap, (float)gap[0].y - 0.5f);
		return;
	}
	if (r_fill.overflow) {
		print_verbose_overflow(r_fill.queue.size());
	}
	Body &region = r_fill.region;
	// Water it would take to bring it up to the source's level now.
	const double wanted = region.volume_below(level_of(source));
	int target = source;
	if (wanted > INSTANT_POINTS && !r_fill.instant) {
		const int t = new_body();
		if (t >= 0) {
			target = t;
			Body &b = bodies[t];
			b = std::move(region);
			b.used = true;
			b.volume = 0.0;
			b.cap = r_fill.cap;
			b.level = b.level_for(0.0);
		}
	}
	r_fill.target = target; // (its points are tagged a slice a frame: run_fills())
	if (target == source && source != TAG_SEA) {
		// The region joins the body: its water spreads into it.
		Body &b = bodies[source];
		for (size_t i = 0; i < region.rows.size(); i++) {
			b.add(region.y0 + (int)i, region.rows[i]);
		}
		b.lo = b.lo.min(region.lo);
		b.hi = b.hi.max(region.hi);
		b.level = b.level_for(b.volume);
	}
	filled_total += (int64_t)r_fill.queue.size();
	auto it = r_fill.contacts.find(source);
	if (target != source && it != r_fill.contacts.end()) {
		add_link(source, target, it->second);
	}
	for (auto &[t, portal] : r_fill.contacts) {
		if (t != source && t != target && is_water_tag(t)) {
			add_link(t, target, portal);
		}
	}
}

void Water::add_link(int p_a, int p_b, const std::vector<Vector3i> &p_portal) {
	if (p_a == p_b || p_portal.empty()) {
		return;
	}
	Link *link = nullptr;
	for (Link &l : links) {
		if ((l.a == p_a && l.b == p_b) || (l.a == p_b && l.b == p_a)) {
			link = &l;
			break;
		}
	}
	if (link == nullptr) {
		links.push_back(Link());
		link = &links.back();
		link->a = p_a;
		link->b = p_b;
		link->portal_min = INT32_MAX;
	}
	for (const Vector3i &p : p_portal) {
		if (link->portal.size() >= MAX_PORTAL) {
			break;
		}
		link->portal.push_back(p);
		link->portal_min = std::min(link->portal_min, p.y);
	}
}

void Water::run_retags(Clock::time_point p_deadline) {
	while (!retags.empty()) {
		Retag &r = retags.front();
		while (r.next < r.chunks.size()) {
			if (Clock::now() >= p_deadline) {
				return;
			}
			const Vector3i key = r.chunks[r.next++];
			auto it = chunks.find(key);
			if (it == chunks.end()) {
				continue;
			}
			for (uint8_t &t : it->second.tag) {
				if (t == r.from) {
					t = (uint8_t)r.to;
				}
			}
			mark_dirty(key);
		}
		retags.pop_front();
	}
}

void Water::merge(int p_into, int p_from) {
	Body &from = bodies[p_from];
	// Its points keep their tag for now (it resolves to p_into: see
	// alias); they're retagged a few chunks a frame (run_retags()).
	Retag r;
	r.from = p_from;
	r.to = p_into;
	for (int cz = from.lo.z >> 5; cz <= from.hi.z >> 5; cz++) {
		for (int cy = std::max(from.lo.y >> 5, chunk_y0); cy <= std::min(from.hi.y >> 5, chunk_y0 + table_size.y - 1); cy++) {
			for (int cx = from.lo.x >> 5; cx <= from.hi.x >> 5; cx++) {
				const Vector3i key = key_of(Vector3i(cx * C, cy * C, cz * C));
				if (chunks.find(key) != chunks.end()) {
					r.chunks.push_back(key);
				}
			}
		}
	}
	retags.push_back(std::move(r));
	if (p_into != TAG_SEA) {
		Body &into = bodies[p_into];
		for (size_t i = 0; i < from.rows.size(); i++) {
			into.add(from.y0 + (int)i, from.rows[i]);
		}
		into.volume += from.volume;
		into.cap = std::max(into.cap, from.cap);
		into.has_spill = false; // (worked out again: run_overflow())
		into.full = false;
		into.lo = into.lo.min(from.lo);
		into.hi = into.hi.max(from.hi);
		into.level = into.level_for(into.volume);
	}
	for (Fill &f : fills) {
		if (f.source == p_from) {
			f.source = p_into;
		}
	}
	std::vector<Link> kept;
	for (Link &l : links) {
		if (l.a == p_from) {
			l.a = p_into;
		}
		if (l.b == p_from) {
			l.b = p_into;
		}
		if (l.a == l.b) {
			continue;
		}
		bool duplicate = false;
		for (Link &k : kept) {
			if ((k.a == l.a && k.b == l.b) || (k.a == l.b && k.b == l.a)) {
				for (const Vector3i &p : l.portal) {
					if (k.portal.size() < MAX_PORTAL) {
						k.portal.push_back(p);
					}
				}
				k.portal_min = std::min(k.portal_min, l.portal_min);
				duplicate = true;
				break;
			}
		}
		if (!duplicate) {
			kept.push_back(std::move(l));
		}
	}
	links = std::move(kept);
	const Vector3i lo = from.lo, hi = from.hi;
	from = Body();
	from.alias = p_into;
	from.lo = lo;
	from.hi = hi;
	for (Body &b : bodies) {
		if (!b.used && b.alias == p_from) {
			b.alias = p_into; // (an older alias of the one merged)
		}
	}
}

void Water::run_links(double p_delta) {
	std::vector<std::pair<int, int>> merges;
	for (Link &l : links) {
		l.flowing = false;
		l.rate = 0.0f;
		if (!is_water_tag(l.a) || !is_water_tag(l.b)) {
			continue;
		}
		const bool a_higher = level_of(l.a) >= level_of(l.b);
		const int high = a_higher ? l.a : l.b, low = a_higher ? l.b : l.a;
		const float lh = level_of(high), ll = level_of(low);
		const float sill = (float)l.portal_min - 0.5f;
		if (lh <= sill + 0.01f) {
			continue; // the higher one's water doesn't reach the opening
		}
		if (lh - ll < 0.05f && ll > sill) {
			merges.emplace_back(high == TAG_SEA || low == TAG_SEA ? TAG_SEA : (bodies[high].cells >= bodies[low].cells ? high : low),
					high == TAG_SEA || low == TAG_SEA ? (high == TAG_SEA ? low : high) : (bodies[high].cells >= bodies[low].cells ? low : high));
			continue;
		}
		const float head = lh - std::max(ll, sill);
		if (head <= 0.0f) {
			continue;
		}
		Body *h = high == TAG_SEA ? nullptr : &bodies[high];
		Body *lb = low == TAG_SEA ? nullptr : &bodies[low];
		double q = FLOW_SPEED * (double)std::min(l.portal.size(), MAX_PORTAL) * std::sqrt((double)head) * p_delta;
		if (lb != nullptr) {
			// At least enough to fill it in FILL_SECONDS (from empty to the
			// higher one's level), however big it is.
			q = std::max(q, (lb->volume_below(lh) / FILL_SECONDS + 20.0) * p_delta);
		}
		// Not past level: about half the gap each step, either side.
		if (lb != nullptr) {
			q = std::min(q, 0.5 * (lb->volume_below(lh) - lb->volume) + 1.0);
		}
		if (h != nullptr) {
			q = std::min(q, h->volume);
			if (lb != nullptr) {
				q = std::min(q, 0.5 * (h->volume - h->volume_below(ll)) + 1.0);
			}
		}
		if (q <= 0.0) {
			continue;
		}
		double direct = q;
		// Filling: a waterfall of flowing water from the portal (part of the
		// same water: it joins the body when it lands).
		if (low == l.b && lb != nullptr) {
			int poured = 0;
			for (const Vector3i &p : l.portal) {
				if (poured >= WATERFALL_POINTS || direct < 1.0) {
					break;
				}
				const float bottom = (float)p.y - 0.5f;
				if (bottom < ll || bottom >= lh || solid(density_at(p))) {
					continue;
				}
				const Vector3i w = wrap(p);
				const float add = 1.0f - flow_get(w);
				if (add > 0.05f) {
					flow_add(w, add);
					wake(w);
					direct -= add;
				}
				poured++;
			}
			direct = std::max(direct, 0.0);
		}
		if (h != nullptr) {
			h->volume -= q;
			h->level = h->level_for(h->volume);
		}
		if (lb != nullptr) {
			lb->volume += direct;
			lb->level = lb->level_for(lb->volume);
		}
		l.flowing = low == l.b;
		l.rate = (float)(q / std::max(p_delta, 1e-6));
	}
	for (const auto &[into, from] : merges) {
		if (is_water_tag(into) && is_water_tag(from) && into != from) {
			merge(into, from);
		}
	}
}

// --- Flowing water ------------------------------------------------------------

Water::FlowChunk *Water::flow_chunk(const Vector3i &p_wrapped, bool p_create) {
	const Vector3i key = key_of(p_wrapped);
	if (cached_flow != nullptr && key == cached_flow_key) {
		return cached_flow;
	}
	auto it = flow.find(key);
	if (it == flow.end()) {
		if (!p_create) {
			return nullptr;
		}
		FlowChunk &f = flow[key];
		f.amount.assign(POINTS, 0.0f);
		f.queued.assign(POINTS, 0);
		f.box_lo = Vector3i(C, C, C); // (none drawn until packed)
		f.box_hi = Vector3i(-1, -1, -1);
		it = flow.find(key);
	}
	// (A map's elements stay put as it grows: the pointer stays good.)
	cached_flow_key = key;
	cached_flow = &it->second;
	return cached_flow;
}

double Water::room_in(int p_tag) const {
	p_tag = resolve(p_tag);
	if (p_tag == TAG_SEA || !is_body(p_tag)) {
		return 1e30;
	}
	const Body &b = bodies[p_tag];
	if (b.has_spill) {
		return std::max(0.0, b.volume_below(b.cap) + 2.0 * (double)b.spilled - b.volume);
	}
	if (b.full) {
		return std::max(0.0, (double)b.cells - b.volume);
	}
	return 1e30; // (it grows)
}

float Water::flow_get(const Vector3i &p_wrapped) {
	const FlowChunk *f = flow_chunk(p_wrapped, false);
	return f != nullptr ? f->amount[local_of(p_wrapped)] : 0.0f;
}

void Water::flow_add(const Vector3i &p_wrapped, float p_amount) {
	if (!in_world_y(p_wrapped.y)) {
		return;
	}
	FlowChunk *f = flow_chunk(p_wrapped, true);
	const int i = local_of(p_wrapped);
	float &a = f->amount[i];
	const bool was = a > 0.0f;
	a += p_amount;
	if (a <= FLOW_MIN) {
		a = 0.0f;
		if (was) {
			f->wet--;
			flow_cells--;
		}
	} else if (!was) {
		f->wet++;
		flow_cells++;
	}
	f->queued[i] &= (uint8_t)~FLAG_TRIED; // (it changed: it may make a pool now)
	const Vector3i key = key_of(p_wrapped);
	WChunk &w = track(key);
	if (!w.dirty) {
		w.dirty = true;
		dirty_list.push_back(key);
	}
}

void Water::wake(const Vector3i &p_wrapped) {
	if (!in_world_y(p_wrapped.y)) {
		return;
	}
	FlowChunk *f = flow_chunk(p_wrapped, false);
	if (f == nullptr) {
		return;
	}
	const int i = local_of(p_wrapped);
	if (f->amount[i] <= 0.0f || (f->queued[i] & FLAG_QUEUED)) {
		return;
	}
	f->queued[i] |= FLAG_QUEUED;
	next_active.push_back(wrap(p_wrapped));
}

void Water::wake_around(const Vector3i &p_wrapped) {
	wake(p_wrapped);
	for (const Vector3i &s : SIDES) {
		wake(p_wrapped + s);
	}
}

void Water::flow_tick(Clock::time_point p_deadline) {
	// What the last tick had no time for goes first, then what woke since:
	// everything gets its turn, however much water is moving.
	active.swap(carry);
	carry.clear();
	active.insert(active.end(), next_active.begin(), next_active.end());
	next_active.clear();
	for (const Vector3i &p : active) {
		if (FlowChunk *f = flow_chunk(p, false)) {
			f->queued[local_of(p)] &= (uint8_t)~FLAG_QUEUED;
		}
	}
	static int turn = 0;
	turn = (turn + 1) & 3;
	size_t k = 0;
	for (; k < active.size(); k++) {
		if ((k & 127) == 127 && Clock::now() >= p_deadline) {
			break;
		}
		flow_step(active[k], turn);
	}
	flow_steps += (int64_t)k;
	for (; k < active.size(); k++) {
		const Vector3i &p = active[k];
		FlowChunk *f = flow_chunk(p, false);
		if (f == nullptr) {
			continue;
		}
		uint8_t &q = f->queued[local_of(p)];
		if (f->amount[local_of(p)] > 0.0f && !(q & FLAG_QUEUED)) {
			q |= FLAG_QUEUED;
			carry.push_back(p);
		}
	}
}

void Water::flow_step(const Vector3i &p, int p_turn) {
	FlowChunk *f = flow_chunk(p, false);
	if (f == nullptr) {
		return;
	}
	const int i = local_of(p);
	float a = f->amount[i];
	if (a <= 0.0f) {
		return;
	}
	const float start = a;
	const int t = tag_at(p);
	if (wet(t, p.y)) {
		// It reached a body's water: joins it, as much as fits; the rest
		// rises to the top (a body at its cap: it stays flowing water there).
		const float m = take(t, a);
		const float rest = a - m;
		const Vector3i up(p.x, p.y + 1, p.z);
		const float rise = in_world_y(up.y) && !solid(density_at(up)) ? std::min(rest, 1.0f - flow_get(up)) : 0.0f;
		if (rise > 0.0f) {
			flow_add(up, rise);
			wake(up);
		}
		if (m + rise > 0.0f) {
			flow_add(p, -(m + rise));
			wake_around(p);
		}
		return;
	}
	// Falls, as much as there's room for below.
	bool resting = true; // (on ground, or on water that's full)
	const Vector3i below(p.x, p.y - 1, p.z);
	if (in_world_y(below.y) && !solid(density_at(below))) {
		const int tb = tag_at(below);
		if (wet(tb, below.y)) {
			a -= take(tb, a); // (a body at its cap: it rests on it)
		} else {
			const float b = flow_get(below);
			const float m = std::min(a, 1.0f - b);
			if (m > FLOW_MIN * 0.25f) {
				flow_add(below, m);
				a -= m;
				wake(below);
			}
			resting = b + m >= 0.99f;
		}
	}
	// The rest runs over any edge next to it (a neighbour it can fall
	// from, or a body's water), all of it, shared between them: so water
	// runs down slopes as streams. Else it levels out with lower
	// neighbours, if there's more than a film of it (a turn that changes
	// each tick picks who's first: no drift).
	if (a > FLOW_MIN) {
		Vector3i edge[4], lower[4];
		float lower_b[4];
		int edges = 0, lowers = 0;
		for (int s = 0; s < 4; s++) {
			const Vector3i n = p + ACROSS[(s + p_turn) & 3];
			if (solid(density_at(n))) {
				continue;
			}
			const int tn = tag_at(n);
			if (wet(tn, n.y)) {
				if (room_in(tn) > 0.0) {
					edge[edges++] = n;
					continue;
				}
			} else {
				const Vector3i under(n.x, n.y - 1, n.z);
				const int tu = in_world_y(under.y) && !solid(density_at(under)) ? tag_at(under) : -1;
				if (tu >= 0 && (wet(tu, under.y) ? room_in(tu) > 0.0 : flow_get(under) < 0.99f)) {
					edge[edges++] = n;
					continue;
				}
			}
			if (wet(tn, n.y)) {
				continue; // (a body at its cap: no farther that way)
			}
			const float b = flow_get(n);
			if (b < a - FLOW_MOVE_MIN) {
				lower[lowers] = n;
				lower_b[lowers++] = b;
			}
		}
		if (edges > 0) {
			const float share = a / (float)edges;
			for (int e = 0; e < edges; e++) {
				const Vector3i &n = edge[e];
				const int tn = tag_at(n);
				if (wet(tn, n.y)) {
					a -= take(tn, share);
					continue;
				}
				const float m = std::min(share, 1.0f - flow_get(n));
				if (m > 0.0f) {
					flow_add(n, m);
					a -= m;
					wake(n);
				}
			}
		} else if (lowers > 0 && a > FLOW_SPREAD_MIN) {
			// All of them to the same height (leaving out any already above it).
			bool in[4] = { true, true, true, true };
			float level = a;
			for (int round = 0; round < 4; round++) {
				float sum = a;
				int n = 1;
				for (int l = 0; l < lowers; l++) {
					if (in[l]) {
						sum += lower_b[l];
						n++;
					}
				}
				level = sum / (float)n;
				bool changed = false;
				for (int l = 0; l < lowers; l++) {
					if (in[l] && lower_b[l] >= level) {
						in[l] = false;
						changed = true;
					}
				}
				if (!changed) {
					break;
				}
			}
			for (int l = 0; l < lowers; l++) {
				const float m = level - lower_b[l];
				if (in[l] && m > 0.0f) {
					flow_add(lower[l], m);
					a -= m;
					wake(lower[l]);
				}
			}
		}
	}
	if (a != start) {
		flow_add(p, a - start);
		wake_around(p);
		return;
	}
	// At rest: a film dries up; more, resting on something, may be a pool.
	uint8_t &q = f->queued[i];
	if (a < FLOW_SPREAD_MIN) {
		if (!(q & FLAG_DRYING)) {
			q |= FLAG_DRYING;
			drying.push_back(wrap(p));
		}
	} else if (resting && a >= POOL_REST && !(q & (FLAG_CANDIDATE | FLAG_TRIED))) {
		q |= FLAG_CANDIDATE;
		pool_candidates.push_back(wrap(p));
	}
}

void Water::run_drying() {
	const size_t n = std::min<size_t>(drying.size(), 4096);
	for (size_t k = 0; k < n; k++) {
		const Vector3i p = drying.front();
		drying.pop_front();
		FlowChunk *f = flow_chunk(p, false);
		if (f == nullptr) {
			continue;
		}
		const int i = local_of(p);
		f->queued[i] &= (uint8_t)~FLAG_DRYING;
		const float a = f->amount[i];
		if (a <= 0.0f || a >= FLOW_SPREAD_MIN || (f->queued[i] & FLAG_QUEUED)) {
			continue; // (it moved on, or more came)
		}
		flow_add(p, -std::min(a, DRY_STEP));
		if (f->amount[i] > 0.0f) {
			f->queued[i] |= FLAG_DRYING;
			drying.push_back(p);
		}
	}
}

int Water::pour(const Vector3 &p_center, float p_radius, float p_amount) {
	if (world == nullptr || p_amount <= 0.0f) {
		return 0;
	}
	forget_densities();
	p_amount = std::min(p_amount, 1.0f);
	int count = 0;
	const float r2 = p_radius * p_radius;
	const Vector3i lo((int)std::floor(p_center.x - p_radius), (int)std::floor(p_center.y - p_radius), (int)std::floor(p_center.z - p_radius));
	const Vector3i hi((int)std::ceil(p_center.x + p_radius), (int)std::ceil(p_center.y + p_radius), (int)std::ceil(p_center.z + p_radius));
	for (int z = lo.z; z <= hi.z; z++) {
		for (int y = std::max(lo.y, y_min); y <= std::min(hi.y, y_max - 1); y++) {
			for (int x = lo.x; x <= hi.x; x++) {
				if ((Vector3((float)x, (float)y, (float)z) - p_center).length_squared() > r2) {
					continue;
				}
				const Vector3i p(x, y, z);
				if (solid(density_at(p))) {
					continue;
				}
				const int t = tag_at(p);
				if (wet(t, y) && take(t, p_amount) > 0.0f) {
					count++;
					continue; // (a body at its cap: it's poured as flowing water, on top)
				}
				const float add = std::min(p_amount, 1.0f - flow_get(p));
				if (add > 0.001f) {
					flow_add(p, add);
					wake(p);
					count++;
				}
			}
		}
	}
	return count;
}

int Water::drain(const Vector3 &p_center, float p_radius, float p_amount) {
	if (world == nullptr || p_amount <= 0.0f) {
		return 0;
	}
	forget_densities();
	int count = 0;
	const float r2 = p_radius * p_radius;
	const Vector3i lo((int)std::floor(p_center.x - p_radius), (int)std::floor(p_center.y - p_radius), (int)std::floor(p_center.z - p_radius));
	const Vector3i hi((int)std::ceil(p_center.x + p_radius), (int)std::ceil(p_center.y + p_radius), (int)std::ceil(p_center.z + p_radius));
	for (int z = lo.z; z <= hi.z; z++) {
		for (int y = std::max(lo.y, y_min); y <= std::min(hi.y, y_max - 1); y++) {
			for (int x = lo.x; x <= hi.x; x++) {
				if ((Vector3((float)x, (float)y, (float)z) - p_center).length_squared() > r2) {
					continue;
				}
				const Vector3i p(x, y, z);
				if (solid(density_at(p))) {
					continue;
				}
				const float a = flow_get(p);
				if (a > 0.0f) {
					flow_add(p, -std::min(a, p_amount));
					wake_around(p);
					count++;
					continue;
				}
				const int t = tag_at(p);
				if (wet(t, y) && resolve(t) != TAG_SEA) {
					absorb(t, -p_amount);
					count++;
				} else if (wet(t, y) && pockets.empty()) {
					// The sea: if this part is cut off from the open sea, it
					// becomes a lake (run_pockets()), then drains.
					auto it = ocean_until.find(key_of(p));
					if (it == ocean_until.end() || it->second < clock) {
						Pocket pk;
						pk.origin = p;
						pk.queue.push_back(p);
						pockets.push_back(std::move(pk));
					}
				}
			}
		}
	}
	return count;
}

// --- Pools ---------------------------------------------------------------------

namespace {
bool higher(const Vector3i &a, const Vector3i &b) {
	return a.y > b.y; // (std::push_heap with this: the lowest on top)
}
} // namespace

void Water::start_pool(const Vector3i &p_seed) {
	// From the bottom of the water there.
	Vector3i s = p_seed;
	while (true) {
		const Vector3i b(s.x, s.y - 1, s.z);
		if (!in_world_y(b.y) || solid(density_at(b))) {
			break;
		}
		if (flow_get(b) < 0.99f) {
			return; // (still falling)
		}
		s = b;
	}
	WChunk &w = track(key_of(s));
	uint8_t &t = w.tag[local_of(s)];
	if (t != TAG_DRY) {
		return; // (some body's region already, or being flood filled)
	}
	t = TAG_POOLING;
	Pool pool;
	pool.origin = s;
	pool.heap.push_back(s);
	pools.push_back(std::move(pool));
}

void Water::start_growth(int p_body) {
	Body &b = bodies[p_body];
	if (b.rows.empty()) {
		b.full = true;
		return;
	}
	const int top = b.y0 + (int)b.rows.size() - 1;
	Pool pool;
	pool.body = p_body;
	pool.level = top;
	// From dry air next to its top layer: above it, and beside it.
	for (int z = b.lo.z; z <= b.hi.z; z++) {
		for (int x = b.lo.x; x <= b.hi.x; x++) {
			const Vector3i p(x, top, z);
			if (resolve(tag_at(p)) != p_body) {
				continue;
			}
			const Vector3i around[5] = { p + Vector3i(0, 1, 0), p + Vector3i(1, 0, 0), p + Vector3i(-1, 0, 0), p + Vector3i(0, 0, 1), p + Vector3i(0, 0, -1) };
			for (const Vector3i &n : around) {
				if (!in_world_y(n.y)) {
					continue;
				}
				WChunk &w = track(key_of(n));
				const int i = local_of(n);
				if (w.tag[i] == TAG_DRY && !w.is_solid(i)) {
					w.tag[i] = TAG_POOLING;
					pool.heap.push_back(n);
					std::push_heap(pool.heap.begin(), pool.heap.end(), higher);
				}
			}
		}
	}
	if (pool.heap.empty()) {
		b.full = true; // roofed over: nowhere to go
		return;
	}
	pool.origin = pool.heap.front();
	pools.push_back(std::move(pool));
}

void Water::cancel_pool(Pool &r_pool) {
	auto restore = [&](const std::vector<Vector3i> &p_points) {
		for (const Vector3i &p : p_points) {
			WChunk &w = track(key_of(p));
			uint8_t &t = w.tag[local_of(p)];
			if (t == TAG_POOLING) {
				t = TAG_DRY;
				mark_dirty(key_of(p));
			}
		}
	};
	restore(r_pool.taken);
	restore(r_pool.heap);
	// Its water stays flowing; it's not tried again until it changes.
	for (const Vector3i &p : r_pool.taken) {
		if (FlowChunk *f = flow_chunk(p, false)) {
			f->queued[local_of(p)] |= FLAG_TRIED;
		}
	}
}

void Water::finish_pool(Pool &r_pool, bool p_spilled, int p_below, const Vector3i &p_spill) {
	// What it keeps: what it took below p_below (the rim's height, when it
	// found a way down).
	std::vector<Vector3i> kept;
	double water = 0.0;
	for (const Vector3i &p : r_pool.taken) {
		if (p.y < p_below && track(key_of(p)).tag[local_of(p)] == TAG_POOLING) {
			kept.push_back(p);
			water += flow_get(p);
		}
	}
	int target = r_pool.body;
	if (target < 0 && water >= MIN_POOL && !kept.empty()) {
		target = new_body();
		if (target >= 0) {
			bodies[target].volume = 0.0;
			bodies[target].pool = true;
		}
	}
	if (target < 0) {
		cancel_pool(r_pool);
		return;
	}
	Body &b = bodies[target];
	for (const Vector3i &p : kept) {
		const Vector3i key = key_of(p);
		WChunk &w = track(key);
		w.tag[local_of(p)] = (uint8_t)target;
		mark_dirty(key);
		b.grow_box(p);
		b.add(p.y, 1);
		const float a = flow_get(p);
		if (a > 0.0f) {
			flow_add(p, -a);
		}
		wake(p + Vector3i(0, 1, 0)); // (water above falls in now)
	}
	// The rest goes back to dry.
	std::vector<Vector3i> rest;
	for (const Vector3i &p : r_pool.taken) {
		if (p.y >= p_below) {
			rest.push_back(p);
		}
	}
	r_pool.taken = std::move(rest);
	cancel_pool(r_pool);
	b.volume += water;
	b.full = false;
	if (p_spilled && p_below == INT32_MAX) {
		// Nowhere farther to go (roofed over): full at the top of its region.
		b.cap = (float)(b.y0 + (int)b.rows.size()) - 0.5f;
		b.has_spill = false;
		b.full = true;
	} else if (p_spilled) {
		b.cap = (float)p_below - 0.5f;
		b.has_spill = p_spill.y != INT32_MIN;
		b.spills.clear();
		if (b.has_spill) {
			// Where it goes over: the ways down it found (the heap's points
			// below the rim), a few of them.
			b.spills.push_back(p_spill);
			for (const Vector3i &h : r_pool.heap) {
				if (b.spills.size() >= MAX_SPILLS) {
					break;
				}
				if (h.y < p_below && h != p_spill) {
					b.spills.push_back(h);
				}
			}
		}
		b.full = !b.has_spill; // (at its limits: no farther)
	} else {
		b.cap = (float)(b.y0 + (int)b.rows.size()) - 0.5f;
		b.has_spill = false;
	}
	b.level = std::min(b.level_for(b.volume), b.has_spill || b.full ? b.cap : 1e9f);
}

void Water::run_pools(Clock::time_point p_deadline) {
	int steps = 0;
	while (true) {
		if (pools.empty()) {
			// The next candidate that's still water at rest.
			while (!pool_candidates.empty() && pools.empty()) {
				const Vector3i p = pool_candidates.back();
				pool_candidates.pop_back();
				FlowChunk *f = flow_chunk(p, false);
				if (f == nullptr) {
					continue;
				}
				uint8_t &q = f->queued[local_of(p)];
				q &= (uint8_t)~FLAG_CANDIDATE;
				if (f->amount[local_of(p)] < POOL_REST || (q & (FLAG_QUEUED | FLAG_TRIED))) {
					continue;
				}
				start_pool(p);
				if (pools.empty()) {
					q |= FLAG_TRIED;
				}
			}
			if (pools.empty()) {
				return;
			}
		}
		Pool &pool = pools.front();
		if (pool.body >= 0) {
			pool.body = resolve(pool.body);
			if (!is_body(pool.body) || pool.body == TAG_SEA) {
				cancel_pool(pool);
				pools.pop_front();
				continue;
			}
		}
		bool done = false;
		while (!done) {
			if ((++steps & 63) == 0 && Clock::now() >= p_deadline) {
				return; // more next frame
			}
			if (pool.heap.empty()) {
				// Nothing more it can reach: all it took holds the water.
				finish_pool(pool, true, INT32_MAX, Vector3i(INT32_MIN, INT32_MIN, INT32_MIN));
				break;
			}
			const Vector3i p = pool.heap.front();
			if (pool.level != INT32_MIN && p.y < pool.level) {
				// A way down from the height it got to: its rim.
				finish_pool(pool, true, pool.level, p);
				break;
			}
			const double room = (pool.body >= 0 ? (double)bodies[pool.body].cells : 0.0) + (double)pool.region.cells;
			const double need = (pool.body >= 0 ? bodies[pool.body].volume : 0.0) + pool.volume;
			if (pool.level != INT32_MIN && p.y > pool.level && pool.level > pool.top_wet && room >= need) {
				finish_pool(pool, false, INT32_MAX, Vector3i());
				break;
			}
			const Vector3i off = (p - pool.origin).abs();
			if (pool.taken.size() >= MAX_POOL_POINTS || std::max(off.x, std::max(off.y, off.z)) > MAX_POOL_REACH) {
				// At its limits: it keeps the layers it took whole, no more.
				finish_pool(pool, true, pool.level == INT32_MIN ? p.y : pool.level, Vector3i(INT32_MIN, INT32_MIN, INT32_MIN));
				break;
			}
			std::pop_heap(pool.heap.begin(), pool.heap.end(), higher);
			pool.heap.pop_back();
			{
				WChunk &w = track(key_of(p));
				const int i = local_of(p);
				if (w.tag[i] != TAG_POOLING || w.is_solid(i)) {
					continue; // (edited meanwhile)
				}
			}
			pool.taken.push_back(p);
			pool.region.add(p.y, 1);
			pool.level = std::max(pool.level, p.y);
			const float a = flow_get(p);
			if (a > 0.0f) {
				pool.volume += a;
				pool.top_wet = std::max(pool.top_wet, p.y);
			}
			for (const Vector3i &s : SIDES) {
				const Vector3i n = p + s;
				if (!in_world_y(n.y)) {
					continue;
				}
				WChunk &w = track(key_of(n));
				const int j = local_of(n);
				if (w.is_solid(j)) {
					continue;
				}
				const uint8_t t = w.tag[j];
				if (t == TAG_DRY) {
					w.tag[j] = TAG_POOLING;
					pool.heap.push_back(n);
					std::push_heap(pool.heap.begin(), pool.heap.end(), higher);
					continue;
				}
				if (t >= MAX_TAGS || !is_water_tag(t)) {
					continue;
				}
				const int other = resolve(t);
				if (other == pool.body) {
					continue;
				}
				if (pool.body >= 0 && other != TAG_SEA) {
					merge(pool.body, other); // (one water now)
					continue;
				}
				if (pool.body < 0 && other != TAG_SEA) {
					// It reaches a lake: it grows that one (one water, and
					// the lake's rim was this water's region, no way down).
					pool.body = other;
					Body &ob = bodies[other];
					ob.has_spill = false;
					ob.spills.clear();
					ob.full = false;
					continue;
				}
				// It reaches a lake or the sea: its water joins that.
				if (pool.body >= 0) {
					merge(TAG_SEA, pool.body);
				} else if (room_in(other) >= pool.volume) {
					for (const Vector3i &q : pool.taken) {
						const float qa = flow_get(q);
						if (qa > 0.0f) {
							flow_add(q, -qa);
						}
					}
					absorb(other, (float)pool.volume);
				}
				cancel_pool(pool);
				done = true;
				break;
			}
		}
		pools.pop_front();
	}
}

void Water::free_body(int p_body) {
	Body &from = bodies[p_body];
	Retag r;
	r.from = p_body;
	r.to = TAG_DRY;
	for (int cz = from.lo.z >> 5; cz <= from.hi.z >> 5; cz++) {
		for (int cy = std::max(from.lo.y >> 5, chunk_y0); cy <= std::min(from.hi.y >> 5, chunk_y0 + table_size.y - 1); cy++) {
			for (int cx = from.lo.x >> 5; cx <= from.hi.x >> 5; cx++) {
				const Vector3i key = key_of(Vector3i(cx * C, cy * C, cz * C));
				if (chunks.find(key) != chunks.end()) {
					r.chunks.push_back(key);
				}
			}
		}
	}
	retags.push_back(std::move(r));
	const Vector3i lo = from.lo, hi = from.hi;
	from = Body();
	from.alias = TAG_DRY; // (its points are dry meanwhile)
	from.lo = lo;
	from.hi = hi;
}

void Water::run_overflow() {
	for (int t = FIRST_BODY; t < MAX_TAGS; t++) {
		Body &b = bodies[t];
		if (!b.used) {
			continue;
		}
		bool busy = false; // (in a link, a fill or a pool's flood)
		for (const Link &l : links) {
			busy = busy || resolve(l.a) == t || resolve(l.b) == t;
		}
		for (const Fill &f : fills) {
			busy = busy || resolve(f.source) == t;
		}
		for (const Pool &p : pools) {
			busy = busy || (p.body >= 0 && resolve(p.body) == t);
		}
		if (b.volume < 0.5 && !busy) {
			free_body(t); // all gone (drained, or dried up)
			continue;
		}
		if (b.has_spill) {
			// (Ways down the ground has since closed are dropped.)
			std::vector<Vector3i> open;
			for (const Vector3i &sp : b.spills) {
				if (!solid(density_at(sp)) && resolve(tag_at(sp)) != t) {
					open.push_back(sp);
				}
			}
			b.spills = std::move(open);
			if (b.spills.empty()) {
				b.has_spill = false; // (the ground changed there: it grows again)
				b.full = false;
			} else {
				// Over the rim, as flowing water.
				double excess = b.volume - b.volume_below(b.cap);
				const double excess_before = excess;
				for (const Vector3i &sp : b.spills) {
					const Vector3i around[5] = { sp, sp + Vector3i(1, 0, 0), sp + Vector3i(-1, 0, 0), sp + Vector3i(0, 0, 1), sp + Vector3i(0, 0, -1) };
					for (const Vector3i &n : around) {
						if (excess <= 0.02) {
							break;
						}
						if (solid(density_at(n)) || resolve(tag_at(n)) == t) {
							continue;
						}
						const float m = (float)std::min(excess, (double)(1.0f - flow_get(n)));
						if (m > 0.01f) {
							flow_add(n, m);
							wake(n);
							excess -= m;
							b.volume -= m;
						}
					}
				}
				b.spilled = (float)std::max(excess_before - std::max(excess, 0.0), 0.0);
				// More than goes over in a moment is lost (a brush pouring
				// into a full lake faster than it can spill).
				b.volume = std::min(b.volume, b.volume_below(b.cap) + MAX_EXCESS);
				b.level = std::min(b.level_for(b.volume), b.cap);
				continue;
			}
		}
		if (b.full) {
			b.volume = std::min(b.volume, (double)b.cells); // (no room: the rest is lost)
			b.level = b.level_for(b.volume);
		} else if (b.volume > (double)b.cells + 0.5 && !busy) {
			start_growth(t);
		}
	}
}

float Water::water_level_at(const Vector3 &p_position) {
	const float none = -std::numeric_limits<float>::infinity();
	if (world == nullptr) {
		return none;
	}
	const Vector3i p((int)std::floor(p_position.x + 0.5f), (int)std::floor(p_position.y + 0.5f), (int)std::floor(p_position.z + 0.5f));
	if (!in_world_y(p.y) || solid(density_at(p))) {
		return none;
	}
	// (flowing water can lie in a lake that's full (it takes no more): the
	// lake's surface over it, not the flowing water's, wins)
	const float a = flow_get(wrap(p));
	const int t = tag_at(p);
	const float lake = wet(t, p.y) ? level_of(t) : none;
	if (a >= FLOW_DRAWN) {
		return std::max((float)p.y - 0.5f + a, lake);
	}
	return lake;
}

void Water::update(double p_delta) {
	if (world == nullptr) {
		return;
	}
	const Clock::time_point start = Clock::now();
	forget_densities();
	track_ms_frame = 0.0;
	p_delta = std::min(p_delta, 0.1);
	clock += p_delta;
	edited_scan_clock -= p_delta;
	if (has_sea) {
		track_edited_near(Clock::now() + std::chrono::microseconds(1500));
	}
	if (has_view) {
		// (the first time, enough to draw the water round you at once)
		ground_tops.update(view_point, Clock::now() + std::chrono::microseconds(ground_tops.get_done() == 0 ? 60000 : 1200));
	}
	run_fills(start + std::chrono::microseconds((int64_t)(FILL_BUDGET_MS * 1000.0)));
	fill_ms_max = std::max(fill_ms_max, ms_since(start));
	run_links(p_delta);
	run_retags(Clock::now() + std::chrono::microseconds(1000));
	tick_time += p_delta;
	int ticks = 0;
	const Clock::time_point flow_start = Clock::now();
	while (tick_time >= TICK && ticks < MAX_TICKS_PER_FRAME) {
		flow_tick(Clock::now() + std::chrono::microseconds((int64_t)(FLOW_BUDGET_MS * 1000.0)));
		run_overflow();
		tick_time -= TICK;
		ticks++;
	}
	tick_time = std::min(tick_time, TICK);
	drying_clock += p_delta;
	if (drying_clock >= DRY_INTERVAL) {
		drying_clock = 0.0;
		run_drying();
	}
	flow_ms_max = std::max(flow_ms_max, ms_since(flow_start));
	const Clock::time_point pool_start = Clock::now();
	run_pools(pool_start + std::chrono::microseconds((int64_t)(POOL_BUDGET_MS * 1000.0)));
	run_pockets(Clock::now() + std::chrono::microseconds(1000));
	pool_ms_max = std::max(pool_ms_max, ms_since(pool_start));
	update_ms_max = std::max(update_ms_max, ms_since(start));
	track_ms_max = std::max(track_ms_max, track_ms_frame);
}

// --- GPU -----------------------------------------------------------------------

bool Water::init_gpu() {
	release_gpu();
	if (world == nullptr) {
		return false;
	}
	rd = RenderingServer::get_singleton()->get_rendering_device();
	if (rd == nullptr) {
		return false;
	}
	for (int mode = 0; mode < 2; mode++) {
		Ref<RDShaderSource> source;
		source.instantiate();
		source->set_stage_source(RenderingDevice::SHADER_STAGE_COMPUTE, vformat("#version 450\n#define MODE %d\n", mode) + WATER_SHADER);
		const Ref<RDShaderSPIRV> spirv = rd->shader_compile_spirv_from_source(source);
		const String error = spirv.is_valid() ? spirv->get_stage_compile_error(RenderingDevice::SHADER_STAGE_COMPUTE) : String("no SPIR-V");
		if (!error.is_empty()) {
			release_gpu();
			ERR_FAIL_V_MSG(false, "Water: " + error);
		}
		const RID s = rd->shader_create_from_spirv(spirv);
		if (mode == 0) {
			shader = s;
		}
		pipelines[mode] = rd->compute_pipeline_create(s);
		if (mode == 1) {
			// (The pipeline keeps what it needs; the uniform set is made against mode 0's.)
			shader_extra = s;
		}
	}
	Ref<RDTextureView> view;
	view.instantiate();
	Ref<RDTextureFormat> format;
	format.instantiate();
	format->set_texture_type(RenderingDevice::TEXTURE_TYPE_3D);
	format->set_format(RenderingDevice::DATA_FORMAT_R16_SFLOAT);
	format->set_width(table_size.x);
	format->set_height(table_size.y);
	format->set_depth(table_size.z);
	format->set_usage_bits(RenderingDevice::TEXTURE_USAGE_SAMPLING_BIT | RenderingDevice::TEXTURE_USAGE_STORAGE_BIT | RenderingDevice::TEXTURE_USAGE_CAN_COPY_TO_BIT);
	table_rid = rd->texture_create(format, view);
	ERR_FAIL_COND_V_MSG(!table_rid.is_valid(), false, "Water: couldn't make the table texture.");
	rd->texture_clear(table_rid, Color(0, 0, 0, 0), 0, 1, 0, 1); // (0: untracked everywhere)
	format->set_format(RenderingDevice::DATA_FORMAT_R8_UNORM);
	format->set_width(ATLAS_PAGES * C);
	format->set_height(ATLAS_PAGES * C);
	format->set_depth(ATLAS_PAGES * C);
	format->set_usage_bits(RenderingDevice::TEXTURE_USAGE_SAMPLING_BIT | RenderingDevice::TEXTURE_USAGE_STORAGE_BIT);
	atlas_rid = rd->texture_create(format, view);
	ERR_FAIL_COND_V_MSG(!atlas_rid.is_valid(), false, "Water: couldn't make the atlas texture.");
	table_texture.instantiate();
	table_texture->set_texture_rd_rid(table_rid);
	atlas_texture.instantiate();
	atlas_texture->set_texture_rd_rid(atlas_rid);
	grow(entry_buffer, entry_capacity, 64 * 16);
	grow(page_buffer, page_capacity, PAGE_WORDS * 4);
	grow(origin_buffer, origin_capacity, 64 * 16);
	// Everything tracked goes up again.
	free_pages.clear();
	for (int p = ATLAS_PAGES * ATLAS_PAGES * ATLAS_PAGES - 1; p >= 0; p--) {
		free_pages.push_back(p);
	}
	for (auto &[key, w] : chunks) {
		w.page = -1;
		w.entry = 0;
		mark_dirty(key);
	}
	return true;
}

void Water::release_gpu() {
	if (rd == nullptr) {
		return;
	}
	if (table_texture.is_valid()) {
		table_texture->set_texture_rd_rid(RID());
		table_texture.unref();
	}
	if (atlas_texture.is_valid()) {
		atlas_texture->set_texture_rd_rid(RID());
		atlas_texture.unref();
	}
	if (uniform_set.is_valid() && rd->uniform_set_is_valid(uniform_set)) {
		rd->free_rid(uniform_set);
	}
	uniform_set = RID();
	for (RID *rid : { &table_rid, &atlas_rid, &entry_buffer, &page_buffer, &origin_buffer, &pipelines[0], &pipelines[1], &shader_extra, &shader }) {
		if (rid->is_valid()) {
			rd->free_rid(*rid);
			*rid = RID();
		}
	}
	entry_capacity = page_capacity = origin_capacity = 0;
	rd = nullptr;
}

bool Water::grow(RID &r_rid, int &r_capacity, int64_t p_bytes) {
	if (r_rid.is_valid() && p_bytes <= r_capacity) {
		return false;
	}
	if (r_rid.is_valid()) {
		rd->free_rid(r_rid);
	}
	r_capacity = (int)std::max<int64_t>(p_bytes, (int64_t)r_capacity * 3 / 2);
	r_rid = rd->storage_buffer_create((uint32_t)r_capacity);
	if (uniform_set.is_valid() && rd->uniform_set_is_valid(uniform_set)) {
		rd->free_rid(uniform_set);
	}
	uniform_set = RID();
	return true;
}

int Water::pack(const Vector3i &p_key, WChunk &r_chunk, std::vector<uint8_t> &r_bytes, int &r_dominant) {
	FlowChunk *f = nullptr;
	auto fit = flow.find(p_key);
	if (fit != flow.end() && fit->second.wet > 0) {
		f = &fit->second;
		f->box_lo = Vector3i(C, C, C);
		f->box_hi = Vector3i(-1, -1, -1);
	}
	constexpr uint8_t ANY = 255; // solid with no water next to it: whatever suits (above any tag or flow)
	static_assert(FLOW_BASE + FLOW_SCALE < ANY, "flowing water's bytes must stay under ANY");
	r_bytes.resize(POINTS);
	auto solid = [&](int i) { return r_chunk.is_solid(i); };
	// Where dry air counts: below sea level (higher, it can't be the sea's).
	auto meaningful_dry = [&](int p_y) { return !has_sea || (float)(p_key.y * C + p_y) - 0.5f < sea_level; };
	bool dry_air = false; // any that counts
	int counts[MAX_TAGS] = {};
	bool any_flow = false;
	for (int z = 0; z < C; z++) {
		for (int y = 0; y < C; y++) {
			for (int x = 0; x < C; x++) {
				const int i = (z * C + y) * C + x;
				uint8_t v;
				if (f != nullptr && f->amount[i] >= FLOW_DRAWN) {
					v = (uint8_t)(FLOW_BASE + std::clamp((int)std::lround(f->amount[i] * FLOW_SCALE), 1, FLOW_SCALE));
					any_flow = true;
					f->box_lo = f->box_lo.min(Vector3i(x, y, z));
					f->box_hi = f->box_hi.max(Vector3i(x, y, z));
				} else if (!solid(i)) {
					const uint8_t t = r_chunk.tag[i];
					v = t >= MAX_TAGS ? TAG_DRY : (uint8_t)resolve(t);
					dry_air = dry_air || (v == TAG_DRY && meaningful_dry(y));
				} else {
					// Solid next to water takes its tag, so the water's edge
					// (between the points) still finds it; next to dry air
					// below sea level (a pit's wall), dry. Otherwise it's
					// left to the open-sky rule (ANY, sent as untracked): it
					// can't hold water itself, but the ground drawn round it
					// can dip under the sea's surface, between the points and
					// more so far off, where the coarse levels blur beaches
					// and shallows below sea level. The renderer always drew
					// the sea there, and stays the same: a tag of "dry" there
					// left far beaches striped.
					v = ANY;
					const int around[6] = { x > 0 ? i - 1 : -1, x < C - 1 ? i + 1 : -1, y > 0 ? i - C : -1, y < C - 1 ? i + C : -1, z > 0 ? i - C * C : -1, z < C - 1 ? i + C * C : -1 };
					for (int j : around) {
						if (j >= 0 && !solid(j)) {
							const uint8_t t = r_chunk.tag[j];
							if (t >= TAG_SEA && t < MAX_TAGS) {
								v = (uint8_t)resolve(t);
								break;
							}
							if (t == TAG_DRY && meaningful_dry((j >> 5) & (C - 1))) {
								v = TAG_DRY;
							}
						}
					}
				}
				r_bytes[i] = v;
				if (v < MAX_TAGS) {
					counts[v]++;
				}
			}
		}
	}
	r_dominant = TAG_DRY;
	for (int t = TAG_SEA; t < MAX_TAGS; t++) {
		if (counts[t] > (r_dominant == TAG_DRY ? 0 : counts[r_dominant])) {
			r_dominant = t;
		}
	}
	int water_tags = 0, one_tag = -1;
	for (int t = TAG_SEA; t < MAX_TAGS; t++) {
		if (counts[t] > 0) {
			water_tags++;
			one_tag = t;
		}
	}
	if (!any_flow) {
		if (water_tags == 0) {
			// No water: dry if any air that could be is; else nothing
			// here can hold water: the open-sky rule's (untracked).
			return dry_air ? TAG_DRY : TAG_UNTRACKED;
		}
		if (water_tags == 1) {
			// One body: one tag will do if all dry air here is above
			// anything it could rise to.
			const int b = one_tag;
			const float cap = cap_of(b);
			bool one = true;
			if (counts[TAG_DRY] > 0) {
				for (int i = 0; i < POINTS && one; i++) {
					if (r_bytes[i] == TAG_DRY && (float)(p_key.y * C + ((i >> 5) & (C - 1))) - 0.5f < cap) {
						one = false;
					}
				}
			}
			if (one) {
				return b;
			}
		}
	}
	for (uint8_t &v : r_bytes) {
		if (v == ANY) {
			v = TAG_UNTRACKED;
		}
	}
	return -1;
}

void Water::upload() {
	if (world == nullptr || rd == nullptr || dirty_list.empty()) {
		return;
	}
	const Clock::time_point start = Clock::now();
	std::vector<int32_t> entries;
	std::vector<uint32_t> words;
	std::vector<int32_t> origins;
	std::vector<uint8_t> bytes;
	size_t k = 0;
	int pages = 0;
	for (; k < dirty_list.size() && pages < PAGE_UPLOAD_BUDGET && (k == 0 || ms_since(start) < PACK_BUDGET_MS); k++) {
		const Vector3i key = dirty_list[k];
		auto it = chunks.find(key);
		if (it == chunks.end()) {
			continue;
		}
		WChunk &w = it->second;
		w.dirty = false;
		int dominant = TAG_DRY;
		const int one = pack(key, w, bytes, dominant);
		int entry;
		if (one >= 0) {
			if (w.page >= 0) {
				free_pages.push_back(w.page);
				w.page = -1;
			}
			entry = one;
		} else {
			if (w.page < 0 && !free_pages.empty()) {
				w.page = free_pages.back();
				free_pages.pop_back();
			}
			if (w.page < 0) {
				if (!warned_pages) {
					warned_pages = true;
					UtilityFunctions::push_warning("Water: the GPU's page atlas is full; some chunks' water is drawn coarsely.");
				}
				entry = dominant;
			} else {
				entry = 256 + w.page;
				const size_t at = words.size();
				words.resize(at + PAGE_WORDS);
				std::memcpy(words.data() + at, bytes.data(), POINTS);
				origins.push_back((w.page % ATLAS_PAGES) * C);
				origins.push_back((w.page / ATLAS_PAGES % ATLAS_PAGES) * C);
				origins.push_back((w.page / (ATLAS_PAGES * ATLAS_PAGES)) * C);
				origins.push_back(0);
				pages++;
			}
		}
		if (entry != w.entry) {
			entries.push_back(key.x);
			entries.push_back(key.y - chunk_y0);
			entries.push_back(key.z);
			entries.push_back(entry);
			w.entry = (uint16_t)entry;
		}
	}
	dirty_list.erase(dirty_list.begin(), dirty_list.begin() + (std::ptrdiff_t)k);
	pages_uploaded += pages;
	if (entries.empty() && pages == 0) {
		upload_ms_max = std::max(upload_ms_max, ms_since(start));
		return;
	}
	grow(entry_buffer, entry_capacity, std::max<int64_t>((int64_t)entries.size() * 4, 16));
	grow(page_buffer, page_capacity, std::max<int64_t>((int64_t)words.size() * 4, 16));
	grow(origin_buffer, origin_capacity, std::max<int64_t>((int64_t)origins.size() * 4, 16));
	if (!uniform_set.is_valid()) {
		TypedArray<RDUniform> uniforms;
		auto add = [&](RenderingDevice::UniformType p_type, int p_binding, const RID &p_rid) {
			Ref<RDUniform> uniform;
			uniform.instantiate();
			uniform->set_uniform_type(p_type);
			uniform->set_binding(p_binding);
			uniform->add_id(p_rid);
			uniforms.push_back(uniform);
		};
		add(RenderingDevice::UNIFORM_TYPE_IMAGE, 0, table_rid);
		add(RenderingDevice::UNIFORM_TYPE_IMAGE, 1, atlas_rid);
		add(RenderingDevice::UNIFORM_TYPE_STORAGE_BUFFER, 2, entry_buffer);
		add(RenderingDevice::UNIFORM_TYPE_STORAGE_BUFFER, 3, page_buffer);
		add(RenderingDevice::UNIFORM_TYPE_STORAGE_BUFFER, 4, origin_buffer);
		uniform_set = rd->uniform_set_create(uniforms, shader, 0);
	}
	auto to_bytes = [](const void *p_data, size_t p_size) {
		PackedByteArray out;
		out.resize((int64_t)p_size);
		std::memcpy(out.ptrw(), p_data, p_size);
		return out;
	};
	if (!entries.empty()) {
		rd->buffer_update(entry_buffer, 0, (uint32_t)(entries.size() * 4), to_bytes(entries.data(), entries.size() * 4));
	}
	if (pages > 0) {
		rd->buffer_update(page_buffer, 0, (uint32_t)(words.size() * 4), to_bytes(words.data(), words.size() * 4));
		rd->buffer_update(origin_buffer, 0, (uint32_t)(origins.size() * 4), to_bytes(origins.data(), origins.size() * 4));
	}
	const int64_t list = rd->compute_list_begin();
	auto dispatch = [&](int p_mode, int64_t p_threads) {
		PackedByteArray push;
		push.resize(16);
		int32_t *params = (int32_t *)push.ptrw();
		params[0] = (int32_t)p_threads;
		params[1] = params[2] = params[3] = 0;
		rd->compute_list_bind_compute_pipeline(list, pipelines[p_mode]);
		rd->compute_list_bind_uniform_set(list, uniform_set, 0);
		rd->compute_list_set_push_constant(list, push, 16);
		const int64_t groups = (p_threads + 63) / 64;
		const int64_t x = std::min<int64_t>(groups, 1024);
		rd->compute_list_dispatch(list, (uint32_t)x, (uint32_t)((groups + x - 1) / x), 1);
	};
	if (!entries.empty()) {
		dispatch(0, (int64_t)entries.size() / 4);
	}
	if (pages > 0) {
		dispatch(1, (int64_t)pages * PAGE_WORDS);
	}
	rd->compute_list_end();
	upload_ms_max = std::max(upload_ms_max, ms_since(start));
}

Vector3 Water::nearest_repeat(const Vector3 &p_lo, const Vector3 &p_hi, const Vector3 &p_camera) const {
	const Vector3 c = (p_lo + p_hi) * 0.5f;
	const float W = (float)world_size;
	return Vector3(std::round((p_camera.x - c.x) / W) * W, 0.0f, std::round((p_camera.z - c.z) / W) * W);
}

void Water::flow_boxes(const Vector3 &p_camera, std::vector<std::pair<Vector3, Vector3>> &r_boxes) {
	r_boxes.clear();
	for (auto &[key, f] : flow) {
		if (f.wet <= 0 || f.box_hi.x < f.box_lo.x) {
			continue;
		}
		const Vector3 base((float)(key.x * C), (float)(key.y * C), (float)(key.z * C));
		Vector3 lo = base + Vector3(f.box_lo) - Vector3(0.5f, 0.5f, 0.5f);
		Vector3 hi = base + Vector3(f.box_hi) + Vector3(0.5f, 0.5f, 0.5f);
		const Vector3 shift = nearest_repeat(lo, hi, p_camera);
		r_boxes.emplace_back(lo + shift, hi + shift);
	}
	// Merge boxes that touch, then the cheapest pairs, down to what's drawn.
	auto merged_volume = [](const std::pair<Vector3, Vector3> &a, const std::pair<Vector3, Vector3> &b) {
		const Vector3 s = a.second.max(b.second) - a.first.min(b.first);
		return s.x * s.y * s.z;
	};
	bool again = true;
	while (again) {
		again = false;
		for (size_t i = 0; i < r_boxes.size() && !again; i++) {
			for (size_t j = i + 1; j < r_boxes.size(); j++) {
				const auto &a = r_boxes[i], &b = r_boxes[j];
				const bool touch = a.first.x <= b.second.x + 1 && b.first.x <= a.second.x + 1 && a.first.y <= b.second.y + 1 &&
						b.first.y <= a.second.y + 1 && a.first.z <= b.second.z + 1 && b.first.z <= a.second.z + 1;
				if (touch) {
					r_boxes[i] = { a.first.min(b.first), a.second.max(b.second) };
					r_boxes.erase(r_boxes.begin() + (std::ptrdiff_t)j);
					again = true;
					break;
				}
			}
		}
	}
	while (r_boxes.size() > (size_t)MAX_DRAWN_FLOWS) {
		size_t bi = 0, bj = 1;
		float best = std::numeric_limits<float>::max();
		for (size_t i = 0; i < r_boxes.size(); i++) {
			for (size_t j = i + 1; j < r_boxes.size(); j++) {
				const float v = merged_volume(r_boxes[i], r_boxes[j]);
				if (v < best) {
					best = v;
					bi = i;
					bj = j;
				}
			}
		}
		r_boxes[bi] = { r_boxes[bi].first.min(r_boxes[bj].first), r_boxes[bi].second.max(r_boxes[bj].second) };
		r_boxes.erase(r_boxes.begin() + (std::ptrdiff_t)bj);
	}
}

void Water::bind(const Ref<ShaderMaterial> &p_material, const Vector3 &p_camera, bool p_all) {
	if (p_material.is_null()) {
		return;
	}
	view_point = p_camera;
	has_view = true;
	ground_tops.bind(p_material, p_all);
	const bool on = world != nullptr && rd != nullptr && table_texture.is_valid();
	if (p_all || !on) {
		p_material->set_shader_parameter("water_on", on);
	}
	if (!on) {
		return;
	}
	if (p_all) {
		p_material->set_shader_parameter("water_table", table_texture);
		p_material->set_shader_parameter("water_atlas", atlas_texture);
		p_material->set_shader_parameter("water_chunks", table_size);
		p_material->set_shader_parameter("water_chunk_y0", chunk_y0);
		p_material->set_shader_parameter("water_atlas_pages", ATLAS_PAGES);
	}
	if (dirty_list.empty() && retags.empty()) {
		for (Body &b : bodies) {
			if (!b.used) {
				b.alias = -1; // (every point retagged, and up on the GPU)
			}
		}
	}
	// A tag's level (an alias: the body it went into).
	auto drawn_level = [&](int t) -> float {
		return is_water_tag(t) ? level_of(t) : -1e9f;
	};
	PackedFloat32Array levels;
	levels.resize(MAX_TAGS);
	for (int t = 0; t < MAX_TAGS; t++) {
		levels.set(t, drawn_level(t));
	}
	p_material->set_shader_parameter("water_levels", levels);
	// The bodies with water, nearest first: their boxes (the repeat nearest
	// the camera) and levels.
	struct Drawn {
		float distance;
		Vector3 lo, hi;
		int tag;
	};
	std::vector<Drawn> drawn;
	for (int t = FIRST_BODY; t < MAX_TAGS; t++) {
		const Body &b = bodies[t];
		const bool aliased = !b.used && b.alias >= TAG_SEA;
		if (!aliased && (!b.used || b.cells == 0 || b.volume < 0.5)) {
			continue;
		}
		Vector3 lo = Vector3(b.lo) - Vector3(0.5f, 0.5f, 0.5f), hi = Vector3(b.hi) + Vector3(0.5f, 0.5f, 0.5f);
		const Vector3 shift = nearest_repeat(lo, hi, p_camera);
		lo += shift;
		hi += shift;
		const Vector3 gap = (lo - p_camera).max(p_camera - hi).max(Vector3());
		drawn.push_back({ gap.length(), lo, hi, t });
	}
	std::sort(drawn.begin(), drawn.end(), [](const Drawn &a, const Drawn &b) { return a.distance < b.distance; });
	PackedVector4Array body_lo, body_hi;
	body_lo.resize(MAX_DRAWN_BODIES);
	body_hi.resize(MAX_DRAWN_BODIES);
	const int body_count = std::min((int)drawn.size(), MAX_DRAWN_BODIES);
	for (int i = 0; i < body_count; i++) {
		body_lo.set(i, Vector4(drawn[i].lo.x, drawn[i].lo.y, drawn[i].lo.z, (float)drawn[i].tag));
		body_hi.set(i, Vector4(drawn[i].hi.x, drawn[i].hi.y, drawn[i].hi.z, drawn_level(drawn[i].tag)));
	}
	p_material->set_shader_parameter("water_body_count", body_count);
	p_material->set_shader_parameter("water_body_lo", body_lo);
	p_material->set_shader_parameter("water_body_hi", body_hi);
	std::vector<std::pair<Vector3, Vector3>> boxes;
	flow_boxes(p_camera, boxes);
	PackedVector4Array flow_lo, flow_hi;
	flow_lo.resize(MAX_DRAWN_FLOWS);
	flow_hi.resize(MAX_DRAWN_FLOWS);
	for (size_t i = 0; i < boxes.size(); i++) {
		flow_lo.set((int64_t)i, Vector4(boxes[i].first.x, boxes[i].first.y, boxes[i].first.z, 0.0f));
		flow_hi.set((int64_t)i, Vector4(boxes[i].second.x, boxes[i].second.y, boxes[i].second.z, 0.0f));
	}
	p_material->set_shader_parameter("water_flow_count", (int)boxes.size());
	p_material->set_shader_parameter("water_flow_lo", flow_lo);
	p_material->set_shader_parameter("water_flow_hi", flow_hi);
}

Dictionary Water::get_stats() {
	Dictionary d;
	d["tracked_chunks"] = (int64_t)chunks.size();
	d["pages_used"] = (int64_t)(ATLAS_PAGES * ATLAS_PAGES * ATLAS_PAGES) - (int64_t)free_pages.size();
	d["dirty_chunks"] = (int64_t)dirty_list.size();
	d["flow_points"] = flow_cells;
	d["flow_awake"] = (int64_t)(next_active.size() + carry.size());
	d["flow_chunks"] = (int64_t)flow.size();
	double flow_volume = 0.0;
	int flow_min_y = 0, flow_max_y = 0;
	bool any = false;
	for (const auto &[key, f] : flow) {
		if (f.wet <= 0) {
			continue;
		}
		for (int i = 0; i < POINTS; i++) {
			if (f.amount[i] > 0.0f) {
				const int y = key.y * C + ((i >> 5) & (C - 1));
				flow_volume += f.amount[i];
				flow_min_y = any ? std::min(flow_min_y, y) : y;
				flow_max_y = any ? std::max(flow_max_y, y) : y;
				any = true;
			}
		}
	}
	d["flow_volume"] = flow_volume;
	d["flow_min_y"] = flow_min_y;
	d["flow_max_y"] = flow_max_y;
	d["fills_pending"] = (int64_t)fills.size();
	d["pools_pending"] = (int64_t)pools.size();
	d["pool_candidates"] = (int64_t)pool_candidates.size();
	d["drying"] = (int64_t)drying.size();
	d["flow_waiting"] = (int64_t)carry.size();
	d["flow_steps"] = flow_steps; // (since the last call)
	flow_steps = 0;
	d["pool_ms"] = pool_ms_max;
	d["retags_pending"] = (int64_t)retags.size();
	d["filled_total"] = filled_total;
	d["links"] = (int64_t)links.size();
	d["ground_tops_done"] = ground_tops.get_done();
	d["pages_uploaded"] = pages_uploaded;
	int64_t bytes = (int64_t)chunks.size() * (POINTS + 64) + (int64_t)flow.size() * POINTS * 5;
	for (const Body &b : bodies) {
		bytes += (int64_t)b.rows.size() * 4;
	}
	d["cpu_bytes"] = bytes;
	d["gpu_bytes"] = rd != nullptr ? (int64_t)table_size.x * table_size.y * table_size.z * 2 + (int64_t)POINTS * ATLAS_PAGES * ATLAS_PAGES * ATLAS_PAGES : 0;
	Array list;
	for (int t = FIRST_BODY; t < MAX_TAGS; t++) {
		const Body &b = bodies[t];
		if (!b.used) {
			continue;
		}
		Dictionary e;
		e["tag"] = t;
		e["level"] = b.level;
		e["cap"] = b.cap;
		e["volume"] = b.volume;
		e["points"] = b.cells;
		e["floor"] = b.y0;
		e["box_lo"] = b.lo;
		e["box_hi"] = b.hi;
		e["spills"] = b.has_spill;
		e["full"] = b.full;
		list.push_back(e);
	}
	d["bodies"] = list;
	Array link_list;
	for (const Link &l : links) {
		Dictionary e;
		e["a"] = l.a;
		e["b"] = l.b;
		e["portal"] = (int64_t)l.portal.size();
		e["sill"] = l.portal_min;
		e["rate"] = l.rate;
		link_list.push_back(e);
	}
	d["link_list"] = link_list;
	d["update_ms"] = update_ms_max;
	d["fill_ms"] = fill_ms_max;
	d["flow_ms"] = flow_ms_max;
	d["upload_ms"] = upload_ms_max;
	d["finish_ms"] = finish_ms_max;
	d["track_ms"] = track_ms_max;
	update_ms_max = fill_ms_max = flow_ms_max = upload_ms_max = finish_ms_max = track_ms_max = pool_ms_max = 0.0;
	return d;
}
