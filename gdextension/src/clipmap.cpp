#include "clipmap.h"

#include "parallel.h"

#include <algorithm>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <mutex>
#include <set>
#include <thread>
#ifdef __linux__
#include <sys/resource.h>
#include <sys/syscall.h>
#include <unistd.h>
#endif

using namespace godot;

void Clipmap::configure(int p_size, int p_level_count) {
	cancel_jobs();
	size = p_size;
	levels.assign(p_level_count, Level());
	for (int l = 0; l < p_level_count; l++) {
		levels[l].scale = 1 << l;
	}
	jobs.clear();
	jobs.resize(p_level_count);
	fix_jobs.clear();
	fix_jobs.resize(p_level_count);
}

namespace {
// Background clipmap work (generating a moved level's new slab, a level's
// distance pass) runs below the main thread's priority: on a 4-core CPU,
// several levels moving at once (each a thread), their passes and the
// upload packing all at the same priority made the main thread and the
// packing crawl while moving (frames of 20+ ms, packing at ~1 MB in 8 ms).
void lower_thread_priority() {
#ifdef __linux__
	setpriority(PRIO_PROCESS, (id_t)syscall(SYS_gettid), 5);
#endif
}

// At most a few levels generate at once (the cores less the main thread and
// one for the rest), the finest waiting first: the level nearest the camera
// is the one that shows, and with all of them sharing the cores equally it
// took as long as the farthest.
class GenerationGate {
public:
	static GenerationGate &get() {
		static GenerationGate gate;
		return gate;
	}
	void enter(int p_level) {
		std::unique_lock<std::mutex> lock(mutex);
		waiting.insert(p_level);
		ready.wait(lock, [&] { return running < limit && *waiting.begin() == p_level; });
		waiting.erase(waiting.find(p_level));
		running++;
		ready.notify_all(); // (the next finest may go too, if there's room)
	}
	void leave() {
		{
			std::lock_guard<std::mutex> lock(mutex);
			running--;
		}
		ready.notify_all();
	}

private:
	std::mutex mutex;
	std::condition_variable ready;
	std::multiset<int> waiting;
	int running = 0;
	const int limit = std::clamp((int)std::thread::hardware_concurrency() - 2, 1, 4);
};
} // namespace

void Clipmap::cancel_jobs() {
	for (std::unique_ptr<Job> &job : jobs) {
		if (job && job->thread.joinable()) {
			job->thread.join();
		}
		job.reset();
	}
	for (std::unique_ptr<FixJob> &job : fix_jobs) {
		if (job && job->thread.joinable()) {
			job->thread.join();
		}
		job.reset();
	}
}

void Clipmap::shift(VoxelWorld &r_world, const Vector3i &p_offset) {
	for (int l = 0; l < (int)levels.size(); l++) {
		wait_apply(l, r_world); // (its worker writes the texels by their old place)
	}
	for (int l = 0; l < (int)levels.size(); l++) {
		Level &level = levels[l];
		const int extent = size * level.scale;
		bool keeps = true;
		for (int a = 0; a < 3; a++) {
			keeps = keeps && p_offset[a] % extent == 0;
		}
		if (jobs[l]) {
			if (keeps) {
				// Its storage slots are the same either way.
				jobs[l]->shift += p_offset / level.scale;
			} else {
				finish_job(l, r_world); // the level is rebuilt below anyway
			}
		}
		if (l < (int)fix_jobs.size() && fix_jobs[l]) {
			// Never wait for the worker here: fix_pending() applies this
			// once it has finished (or throws the result away).
			FixJob &fix = *fix_jobs[l];
			if (keeps) {
				fix.shift += p_offset / level.scale;
			} else {
				fix.dropped = true;
			}
		}
		if (!keeps) {
			level.valid = false;
			level.published = false;
			level.pending_edits.clear();
			level.fix_boxes.clear();
			continue;
		}
		const Vector3i texels = p_offset / level.scale;
		level.origin += texels;
		level.published_origin += texels;
		for (auto &[lo, hi] : level.pending_edits) {
			lo += p_offset;
			hi += p_offset;
		}
		for (auto &[lo, hi] : level.fix_boxes) {
			lo += texels;
			hi += texels;
		}
	}
}

bool Clipmap::has_pending_jobs() const {
	for (const std::unique_ptr<Job> &job : jobs) {
		if (job) {
			return true;
		}
	}
	return false;
}

float Clipmap::texel_value(const Level &p_level, const Vector3i &p_texel) const {
	return ((int)p_level.texels[texel_index(p_texel) * TEXEL_BYTES] - 128) * DENSITY_STEP * p_level.scale;
}

int Clipmap::brick_value(const Level &p_level, const Vector3i &p_texel) const {
	return p_level.bricks[brick_index(Vector3i(floor_div(p_texel.x, BRICK), floor_div(p_texel.y, BRICK), floor_div(p_texel.z, BRICK)))] & BRICK_DISTANCE_MASK;
}

void Clipmap::mark_box(Level &r_level, const Vector3i &p_lo, const Vector3i &p_hi, uint8_t p_priority) {
	const int pages = get_pages();
	if ((int)r_level.page_dirty.size() != pages * pages * pages) {
		r_level.page_dirty.assign((size_t)pages * pages * pages, p_priority);
	}
	// Per axis, the pages the texels (and the one before, whose page's apron
	// holds them) fall in: storage wraps, so a range may go round.
	int first[3], count[3];
	for (int a = 0; a < 3; a++) {
		const int lo = p_lo[a] - 1, hi = p_hi[a];
		// (Within a page of going all the way round: it may end in the page
		// it began in, which would count as one.)
		if (hi - lo + 1 > size - PAGE) {
			first[a] = 0;
			count[a] = pages;
		} else {
			first[a] = wrap(lo, size) / PAGE;
			const int last = wrap(hi, size) / PAGE;
			count[a] = (last - first[a] + pages) % pages + 1;
		}
	}
	for (int z = 0; z < count[2]; z++) {
		for (int y = 0; y < count[1]; y++) {
			for (int x = 0; x < count[0]; x++) {
				const Vector3i page((first[0] + x) % pages, (first[1] + y) % pages, (first[2] + z) % pages);
				uint8_t &d = r_level.page_dirty[page_index(page)];
				d = std::max(d, p_priority);
			}
		}
	}
}

// --- Texels ----------------------------------------------------------------------

bool Clipmap::update_has_surface(Level &r_level, const Vector3i &p_min, const Vector3i &p_max) {
	bool changed = false;
	const Vector3i b0(floor_div(p_min.x, BRICK), floor_div(p_min.y, BRICK), floor_div(p_min.z, BRICK));
	const Vector3i b1(floor_div(p_max.x, BRICK), floor_div(p_max.y, BRICK), floor_div(p_max.z, BRICK));
	for (int bz = b0.z; bz <= b1.z; bz++) {
		for (int by = b0.y; by <= b1.y; by++) {
			for (int bx = b0.x; bx <= b1.x; bx++) {
				bool surface = false;
				for (int z = bz * BRICK; z < (bz + 1) * BRICK && !surface; z++) {
					for (int y = by * BRICK; y < (by + 1) * BRICK && !surface; y++) {
						const uint8_t *row = &r_level.texels[texel_index(Vector3i(bx * BRICK, y, z)) * TEXEL_BYTES]; // a brick row never wraps
						for (int x = 0; x < BRICK; x++) {
							const int q = (int)row[x * TEXEL_BYTES] - 128;
							surface |= q > -DENSITY_LIMIT && q < DENSITY_LIMIT;
						}
					}
				}
				uint8_t &flag = r_level.has_surface[brick_index(Vector3i(bx, by, bz))];
				changed |= flag != (uint8_t)surface;
				flag = surface;
			}
		}
	}
	return changed;
}

bool Clipmap::write_texels(Level &r_level, int p_level, VoxelWorld &r_world, const Vector3i &p_min, const Vector3i &p_max) {
	const int s = r_level.scale;
	r_world.prepare(p_min * s, p_max * s, p_level);
	// Chunk by chunk: an edited chunk's stored data is read directly (these
	// are mostly what an edit refreshes); the rest goes through lod_texel.
	const int C = VoxelWorld::CHUNK;
	const Vector3i c0 = VoxelWorld::chunk_of(p_min.x * s, p_min.y * s, p_min.z * s);
	const Vector3i c1 = VoxelWorld::chunk_of(p_max.x * s, p_max.y * s, p_max.z * s);
	for (int cz = c0.z; cz <= c1.z; cz++) {
		for (int cy = c0.y; cy <= c1.y; cy++) {
			for (int cx = c0.x; cx <= c1.x; cx++) {
				const Vector3i c(cx, cy, cz);
				Vector3i t0, t1; // texels of this level inside the chunk and the box
				bool empty = false;
				for (int a = 0; a < 3; a++) {
					t0[a] = std::max(-floor_div(-c[a] * C, s), p_min[a]);
					t1[a] = std::min(floor_div(c[a] * C + C - 1, s), p_max[a]);
					empty |= t0[a] > t1[a];
				}
				if (empty) {
					continue;
				}
				const int8_t *data;
				const MaterialId *materials;
				int side;
				if (r_world.edited_data(c, p_level, data, materials, side)) {
					write_chunk(p_level, c, data, materials, side, t0, t1, r_level.texels.data(), r_level.raw.empty() ? nullptr : r_level.raw.data());
				} else {
					for (int z = t0.z; z <= t1.z; z++) {
						for (int y = t0.y; y <= t1.y; y++) {
							for (int x = t0.x; x <= t1.x; x++) {
								const size_t at = texel_index(Vector3i(x, y, z));
								uint8_t *texel = &r_level.texels[at * TEXEL_BYTES];
								MaterialId material = MAT_STONE;
								texel[0] = (uint8_t)(r_world.lod_texel(x * s, y * s, z * s, p_level, material) + 128);
								if (!r_level.raw.empty()) {
									r_level.raw[at] = texel[0];
								}
								render_bytes(material, texel + 1);
							}
						}
					}
				}
			}
		}
	}
	mark_box(r_level, p_min, p_max, 2);
	return update_has_surface(r_level, p_min, p_max);
}

void Clipmap::write_chunk(int p_level, const Vector3i &p_chunk, const int8_t *p_data, const MaterialId *p_materials, int p_side, const Vector3i &p_t0, const Vector3i &p_t1, uint8_t *r_texels, uint8_t *r_raw) const {
	const int s = 1 << p_level, C = VoxelWorld::CHUNK;
	const Vector3i &c = p_chunk;
	// Stored points are every 2^m apart; texels every s >= 2^m.
	const int m = C / p_side == 1 ? 0 : (int)std::lround(std::log2((double)(C / p_side)));
	const int stride = s >> m;
	// Wrapped storage: the row's start once, x stepped (a % per texel was
	// most of the time for a chunk).
	const int wx0 = wrap(p_t0.x, size);
	for (int z = p_t0.z; z <= p_t1.z; z++) {
		for (int y = p_t0.y; y <= p_t1.y; y++) {
			const size_t first = ((size_t)((z * s - c.z * C) >> m) * p_side + ((y * s - c.y * C) >> m)) * p_side + ((p_t0.x * s - c.x * C) >> m);
			const int8_t *in = &p_data[first];
			const MaterialId *in_material = &p_materials[first];
			const size_t row = ((size_t)wrap(z, size) * size + wrap(y, size)) * size;
			int wx = wx0;
			for (int x = p_t0.x; x <= p_t1.x; x++, in += stride, in_material += stride, wx = wx + 1 == size ? 0 : wx + 1) {
				const int8_t q = p_level == 0 ? *in : VoxelWorld::encode_texel(*in * DENSITY_STEP, p_level);
				const size_t at = row + wx;
				uint8_t *texel = &r_texels[at * TEXEL_BYTES];
				texel[0] = (uint8_t)(q + 128);
				if (r_raw != nullptr) {
					r_raw[at] = texel[0];
				}
				render_bytes(*in_material, texel + 1);
			}
		}
	}
}

void Clipmap::take_patches(Slab &r_slab, int p_level, const VoxelWorld &p_world) const {
	const int s = 1 << p_level, C = VoxelWorld::CHUNK;
	std::vector<Vector3i> edited;
	p_world.edited_chunks_in(r_slab.lo * s, r_slab.hi * s + Vector3i(s - 1, s - 1, s - 1), edited);
	for (const Vector3i &c : edited) {
		Patch patch;
		bool empty = false;
		for (int a = 0; a < 3; a++) {
			patch.t0[a] = std::max(-floor_div(-c[a] * C, s), r_slab.lo[a]); // first texel at or after the chunk
			patch.t1[a] = std::min(floor_div(c[a] * C + C - 1, s), r_slab.hi[a]);
			empty |= patch.t0[a] > patch.t1[a];
		}
		const int8_t *data;
		const MaterialId *materials;
		if (empty) {
			continue;
		}
		if (p_level == 0 && p_world.edited_unloaded(c, data, materials)) {
			const size_t half = (size_t)(C / 2) * (C / 2) * (C / 2);
			patch.chunk = c;
			patch.side = C;
			patch.from_save = true;
			patch.data.assign(data, data + half);
			patch.materials.assign(materials, materials + half);
			r_slab.patches.push_back(std::move(patch));
			continue;
		}
		if (!p_world.edited_data(c, p_level, data, materials, patch.side)) {
			continue;
		}
		const size_t count = (size_t)patch.side * patch.side * patch.side;
		patch.chunk = c;
		patch.data.assign(data, data + count);
		patch.materials.assign(materials, materials + count);
		r_slab.patches.push_back(std::move(patch));
	}
}

template <typename F>
void Clipmap::for_each_repeat(const VoxelWorld &p_world, const Vector3i &p_min, const Vector3i &p_max, const Vector3i &p_lo, const Vector3i &p_hi, int p_scale, F p_function) const {
	// The world repeats every W in x and z: the voxel box [p_min, p_max]
	// shows up shifted by whole multiples of W, and each copy that falls in
	// the level's texel box [p_lo, p_hi] is passed on in texels.
	const int W = p_world.world_size(), s = p_scale;
	const int kx0 = -floor_div(-(p_lo.x * s - p_max.x), W), kx1 = floor_div(p_hi.x * s - p_min.x, W);
	const int kz0 = -floor_div(-(p_lo.z * s - p_max.z), W), kz1 = floor_div(p_hi.z * s - p_min.z, W);
	for (int kz = kz0; kz <= kz1; kz++) {
		for (int kx = kx0; kx <= kx1; kx++) {
			const Vector3i offset(kx * W, 0, kz * W);
			Vector3i t0, t1;
			bool empty = false;
			for (int a = 0; a < 3; a++) {
				t0[a] = std::max(-floor_div(-(p_min[a] + offset[a]), s), p_lo[a]); // ceil(min / s)
				t1[a] = std::min(floor_div(p_max[a] + offset[a], s), p_hi[a]);
				empty |= t0[a] > t1[a];
			}
			if (!empty) {
				p_function(t0, t1);
			}
		}
	}
}

void Clipmap::refresh(VoxelWorld &r_world, const Vector3i &p_min, const Vector3i &p_max) {
	for (int l = 0; l < (int)levels.size(); l++) {
		Level &level = levels[l];
		if (!level.valid) {
			continue;
		}
		if (applying(l)) {
			// A pass is writing its texels on a worker: redo this edit once
			// it's done (fix_pending(), or the move's finish if one is running).
			level.pending_edits.push_back({ p_min, p_max });
			continue;
		}
		const int s = level.scale;
		Vector3i lo = level.origin, hi = level.origin + Vector3i(size - 1, size - 1, size - 1);
		const Job *job = jobs[l].get();
		if (job != nullptr) {
			// A move is running: redo this edit once it finishes. Until then
			// only texels in both the old and the new box are safe to write; the
			// worker owns the others (a reset writes its own copy).
			level.pending_edits.push_back({ p_min, p_max });
			if (!job->reset) {
				for (int a = 0; a < 3; a++) {
					lo[a] = std::max(lo[a], job->origin[a] + job->shift[a]);
					hi[a] = std::min(hi[a], job->origin[a] + job->shift[a] + size - 1);
				}
			}
		}
		// Distances only change when a brick gains or loses surface, which a
		// brush moving an existing surface rarely causes.
		bool bricks_changed = false;
		for_each_repeat(r_world, p_min, p_max, lo, hi, s, [&](const Vector3i &t0, const Vector3i &t1) {
			bricks_changed |= write_texels(level, l, r_world, t0, t1);
			if (l > 0) {
				queue_fix(level, t0, t1);
			}
		});
		level.distances_stale |= bricks_changed;
	}
}

// --- Bricks ----------------------------------------------------------------------

void Clipmap::update_brick_distances(Level &r_level) {
	// The Chebyshev distance (in bricks, capped at MAX_BRICK_DISTANCE) to the
	// nearest brick with surface, in the level's own brick coordinates. Two
	// sweeps over the 13 neighbours before / after each brick, each step 1,
	// give it exactly for this metric; a 1-brick border of "far" means no
	// bounds checks. (A breadth-first search with a queue took several ms a
	// level.)
	const int nb = size / BRICK;
	const Vector3i first(floor_div(r_level.origin.x, BRICK), floor_div(r_level.origin.y, BRICK), floor_div(r_level.origin.z, BRICK));
	if (r_level.brick_layers_dirty.size() != (size_t)nb) {
		r_level.brick_layers_dirty.assign(nb, 1);
	}
	const int p = nb + 2;
	const ptrdiff_t psy = p, psz = (ptrdiff_t)p * p;
	std::vector<uint8_t> d((size_t)p * p * p, MAX_BRICK_DISTANCE);
	auto pat = [&](int x, int y, int z) { return (z + 1) * psz + (y + 1) * psy + (x + 1); };
	// Storage rows wrap: their starts once per row, x stepped.
	const int wx0 = wrap(first.x, nb);
	for (int z = 0; z < nb; z++) {
		for (int y = 0; y < nb; y++) {
			const size_t row = ((size_t)wrap(first.z + z, nb) * nb + wrap(first.y + y, nb)) * nb;
			uint8_t *out = &d[pat(0, y, z)];
			int wx = wx0;
			for (int x = 0; x < nb; x++) {
				if (r_level.has_surface[row + wx]) {
					out[x] = 0;
				}
				if (++wx == nb) {
					wx = 0;
				}
			}
		}
	}
	ptrdiff_t offset[13];
	int count = 0;
	for (int dz = -1; dz <= 0; dz++) {
		for (int dy = -1; dy <= 1; dy++) {
			for (int dx = -1; dx <= 1; dx++) {
				if (dz == 0 && (dy > 0 || (dy == 0 && dx >= 0))) {
					continue;
				}
				offset[count++] = dz * psz + dy * psy + dx;
			}
		}
	}
	uint8_t *dd = d.data();
	for (int z = 0; z < nb; z++) {
		for (int y = 0; y < nb; y++) {
			uint8_t *q = dd + pat(0, y, z);
			for (int x = 0; x < nb; x++, q++) {
				int best = *q;
				for (int k = 0; k < 13; k++) {
					best = std::min(best, q[offset[k]] + 1);
				}
				*q = (uint8_t)std::min(best, (int)MAX_BRICK_DISTANCE);
			}
		}
	}
	for (int z = nb - 1; z >= 0; z--) {
		for (int y = nb - 1; y >= 0; y--) {
			uint8_t *q = dd + pat(nb - 1, y, z);
			for (int x = nb - 1; x >= 0; x--, q--) {
				int best = *q;
				for (int k = 0; k < 13; k++) {
					best = std::min(best, q[-offset[k]] + 1);
				}
				*q = (uint8_t)std::min(best, (int)MAX_BRICK_DISTANCE);
			}
		}
	}
	// The pyramid above the bricks: which world-aligned groups of 4^3 bricks
	// (32^3 texels) and 16^3 bricks (128^3) hold no surface at all. A group
	// reaching outside the level's box counts as holding surface (what's
	// outside is unknown here). See EMPTY_32.
	auto groups = [&](int p_bricks, std::vector<uint8_t> &r_full, Vector3i &r_g0, Vector3i &r_gn) {
		r_g0 = Vector3i(floor_div(first.x, p_bricks), floor_div(first.y, p_bricks), floor_div(first.z, p_bricks));
		const Vector3i g1(floor_div(first.x + nb - 1, p_bricks), floor_div(first.y + nb - 1, p_bricks), floor_div(first.z + nb - 1, p_bricks));
		r_gn = g1 - r_g0 + Vector3i(1, 1, 1);
		r_full.assign((size_t)r_gn.x * r_gn.y * r_gn.z, 0);
		for (int gz = 0; gz < r_gn.z; gz++) {
			for (int gy = 0; gy < r_gn.y; gy++) {
				for (int gx = 0; gx < r_gn.x; gx++) {
					const Vector3i g = r_g0 + Vector3i(gx, gy, gz);
					// Partly outside the box: not known empty.
					bool full = g.x * p_bricks < first.x || g.y * p_bricks < first.y || g.z * p_bricks < first.z ||
							(g.x + 1) * p_bricks > first.x + nb || (g.y + 1) * p_bricks > first.y + nb || (g.z + 1) * p_bricks > first.z + nb;
					for (int bz = 0; bz < p_bricks && !full; bz++) {
						for (int by = 0; by < p_bricks && !full; by++) {
							for (int bx = 0; bx < p_bricks && !full; bx++) {
								full = d[pat(g.x * p_bricks + bx - first.x, g.y * p_bricks + by - first.y, g.z * p_bricks + bz - first.z)] == 0;
							}
						}
					}
					r_full[((size_t)gz * r_gn.y + gy) * r_gn.x + gx] = full;
				}
			}
		}
	};
	std::vector<uint8_t> full32, full128;
	Vector3i g32_0, g32_n, g128_0, g128_n;
	if (PYRAMID) {
		groups(4, full32, g32_0, g32_n);
		groups(16, full128, g128_0, g128_n);
	}
	// Each brick's group, per axis (looked up per row and per brick below,
	// rather than worked out with divisions for each of the 32^3 bricks,
	// which nearly doubled what the pyramid added to this: ~0.26 ms a call).
	std::vector<int> g32x(nb), g32y(nb), g32z(nb), g128x(nb), g128y(nb), g128z(nb);
	for (int i = 0; i < nb && PYRAMID; i++) {
		g32x[i] = floor_div(first.x + i, 4) - g32_0.x;
		g32y[i] = floor_div(first.y + i, 4) - g32_0.y;
		g32z[i] = floor_div(first.z + i, 4) - g32_0.z;
		g128x[i] = floor_div(first.x + i, 16) - g128_0.x;
		g128y[i] = floor_div(first.y + i, 16) - g128_0.y;
		g128z[i] = floor_div(first.z + i, 16) - g128_0.z;
	}
	// Write back (wrapped), noting the storage layers that changed.
	for (int z = 0; z < nb; z++) {
		const int layer = wrap(first.z + z, nb);
		for (int y = 0; y < nb; y++) {
			const size_t row = ((size_t)layer * nb + wrap(first.y + y, nb)) * nb;
			const uint8_t *in = &d[pat(0, y, z)];
			const uint8_t *row32 = PYRAMID ? &full32[((size_t)g32z[z] * g32_n.y + g32y[y]) * g32_n.x] : nullptr;
			const uint8_t *row128 = PYRAMID ? &full128[((size_t)g128z[z] * g128_n.y + g128y[y]) * g128_n.x] : nullptr;
			int wx = wx0;
			for (int x = 0; x < nb; x++) {
				const uint8_t value = !PYRAMID ? in[x] : (uint8_t)(in[x] | (row32[g32x[x]] ? 0 : EMPTY_32) | (row128[g128x[x]] ? 0 : EMPTY_128));
				uint8_t &stored = r_level.bricks[row + wx];
				if (stored != value) {
					stored = value;
					r_level.bricks_dirty = true;
					r_level.brick_layers_dirty[layer] = 1;
				}
				if (++wx == nb) {
					wx = 0;
				}
			}
		}
	}
}

// --- Distances near edits ------------------------------------------------------

void Clipmap::queue_fix(Level &r_level, const Vector3i &p_min, const Vector3i &p_max) {
	// What a pass over a box costs: about the texels it reads (the box and
	// 2 * FIX_REACH all round).
	auto cost = [](const Vector3i &p_lo, const Vector3i &p_hi) {
		const Vector3i n = p_hi - p_lo + Vector3i(1, 1, 1) + Vector3i(4, 4, 4) * FIX_REACH;
		return (int64_t)n.x * n.y * n.z;
	};
	std::vector<std::pair<Vector3i, Vector3i>> &boxes = r_level.fix_boxes;
	Vector3i lo = p_min, hi = p_max;
	// Fold in every box that is cheaper done together with this one; the
	// grown box may now pay to take others, so go round until none does.
	bool merged = true;
	while (merged) {
		merged = false;
		for (size_t i = 0; i < boxes.size(); i++) {
			Vector3i ulo, uhi;
			for (int a = 0; a < 3; a++) {
				ulo[a] = std::min(lo[a], boxes[i].first[a]);
				uhi[a] = std::max(hi[a], boxes[i].second[a]);
			}
			if (cost(ulo, uhi) <= cost(lo, hi) + cost(boxes[i].first, boxes[i].second)) {
				lo = ulo;
				hi = uhi;
				boxes[i] = boxes.back();
				boxes.pop_back();
				merged = true;
				break;
			}
		}
	}
	boxes.emplace_back(lo, hi);
}

bool Clipmap::fix_pending(VoxelWorld &r_world, bool p_all) {
	bool changed = false;
	double copy_ms = 0.0, apply_ms = 0.0;
	auto ms_since = [](std::chrono::steady_clock::time_point p_from) {
		return std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - p_from).count();
	};
	for (int l = 1; l < (int)levels.size(); l++) {
		Level &level = levels[l];
		std::unique_ptr<FixJob> &job = fix_jobs[l];
		if (job && job->applying) {
			// Its write-back: done (the worker's), marked here.
			if (!p_all && !job->applied) {
				continue;
			}
			const auto t = std::chrono::steady_clock::now();
			wait_apply(l, r_world);
			apply_ms += ms_since(t);
			changed = true;
		}
		if (job) {
			if (!p_all && !job->finished) {
				continue;
			}
			if (job->thread.joinable()) {
				job->thread.join();
			}
			if (job->dropped) {
				job.reset();
			} else {
				// World shifts made while the worker ran (see shift()).
				const Vector3i t = job->shift;
				job->a += t;
				job->wa += t;
				job->wb += t;
				job->min += t;
				job->max += t;
				job->shift = Vector3i();
			}
		}
		if (job) {
			if (jobs[l] && !p_all) {
				continue; // applied once the move is done
			}
			// Texels are stored by world position: what is still in the
			// level is still right after a move (apply_fix() clips to it).
			if (level.valid && !jobs[l]) {
				const auto t = std::chrono::steady_clock::now();
				if (p_all) {
					level.distances_stale |= apply_fix(level, *job);
					changed = true;
				} else if (prepare_apply(level, *job)) {
					// Written back on the worker (the level's texels are
					// its until then: see applying()), marked when done.
					job->applying = true;
					job->applied = false;
					FixJob *raw = job.get();
					Level *target = &level;
					job->thread = std::thread([this, raw, target]() {
						lower_thread_priority();
						apply_fix_texels(*target, *raw);
						raw->applied = true;
					});
					apply_ms += ms_since(t);
					continue;
				}
				apply_ms += ms_since(t);
			} else if (level.valid) {
				queue_fix(level, job->min, job->max); // a move is running: again after it
			}
			job.reset();
		}
		if (level.fix_boxes.empty()) {
			continue;
		}
		if (!level.valid || level.raw.empty()) {
			level.fix_boxes.clear();
			continue;
		}
		if (jobs[l]) {
			continue; // once the move is done (it queues its own)
		}
		if (p_all) {
			bool bricks_changed = false;
			while (!level.fix_boxes.empty()) {
				const auto [lo, hi] = level.fix_boxes.back();
				level.fix_boxes.pop_back();
				std::unique_ptr<FixJob> now = start_fix(level, l, r_world, lo, hi);
				if (now) {
					compute_fix(*now);
					bricks_changed |= apply_fix(level, *now);
					changed = true;
				}
			}
			level.distances_stale |= bricks_changed;
			continue;
		}
		// One box a pass, the one nearest the middle of the level (where the
		// camera is) first; the rest wait for the next passes.
		const Vector3i middle2 = level.origin * 2 + Vector3i(size, size, size);
		size_t best = 0;
		int64_t best_d = INT64_MAX;
		for (size_t i = 0; i < level.fix_boxes.size(); i++) {
			const Vector3i c2 = level.fix_boxes[i].first + level.fix_boxes[i].second - middle2;
			const int64_t d = (int64_t)c2.x * c2.x + (int64_t)c2.y * c2.y + (int64_t)c2.z * c2.z;
			if (d < best_d) {
				best_d = d;
				best = i;
			}
		}
		const auto [lo, hi] = level.fix_boxes[best];
		level.fix_boxes[best] = level.fix_boxes.back();
		level.fix_boxes.pop_back();
		const auto t = std::chrono::steady_clock::now();
		job = start_fix(level, l, r_world, lo, hi, false);
		if (job && !prepare_apply(level, *job)) {
			job.reset();
		}
		copy_ms += ms_since(t);
		if (!job) {
			continue;
		}
		// The whole pass on a worker: copying the raw values it reads, working
		// it out, writing it back. The level's texels and raw values are its
		// meanwhile (see applying()): copying and writing back on the main
		// thread took up to ~15 and ~25 ms a frame each in a sculpted world.
		job->applying = true;
		job->applied = false;
		FixJob *raw = job.get();
		Level *target = &level;
		raw->thread = std::thread([this, raw, target]() {
			lower_thread_priority();
			copy_fix_raw(*target, *raw);
			compute_fix(*raw);
			raw->finished = true;
			apply_fix_texels(*target, *raw);
			raw->applied = true;
		});
	}
	finish_part_ms[5] = std::max(finish_part_ms[5], copy_ms);
	finish_part_ms[6] = std::max(finish_part_ms[6], apply_ms);
	return changed;
}

std::unique_ptr<Clipmap::FixJob> Clipmap::start_fix(Level &r_level, int p_level, const VoxelWorld &p_world, const Vector3i &p_min, const Vector3i &p_max, bool p_copy) {
	// Written: within CLAMP texels of the box. Read: CLAMP texels further,
	// so every crossing near a written texel is seen.
	const int W = FIX_REACH - 1, R = 2 * FIX_REACH;
	const Vector3i last = r_level.origin + Vector3i(size - 1, size - 1, size - 1);
	std::unique_ptr<FixJob> job = std::make_unique<FixJob>();
	FixJob &j = *job;
	j.min = p_min;
	j.max = p_max;
	Vector3i b;
	for (int k = 0; k < 3; k++) {
		j.a[k] = std::max(p_min[k] - R, r_level.origin[k]);
		b[k] = std::min(p_max[k] + R, last[k]);
		j.wa[k] = std::max(p_min[k] - W, r_level.origin[k]);
		j.wb[k] = std::min(p_max[k] + W, last[k]);
		if (j.a[k] > b[k] || j.wa[k] > j.wb[k]) {
			return nullptr;
		}
	}
	j.n = b - j.a + Vector3i(1, 1, 1);
	const Vector3i n = j.n;
	const int s = r_level.scale;
	j.saturated = std::abs((int)VoxelWorld::encode_texel(DENSITY_CLAMP, p_level));
	if (p_copy) {
		copy_fix_raw(r_level, j);
	}
	// Which chunks are edited (only their "at least" values are clamped).
	const int C = VoxelWorld::CHUNK;
	j.scale = s;
	j.chunk0 = VoxelWorld::chunk_of(j.a.x * s, j.a.y * s, j.a.z * s);
	const Vector3i chunk1 = VoxelWorld::chunk_of(b.x * s, b.y * s, b.z * s);
	j.chunk_n = chunk1 - j.chunk0 + Vector3i(1, 1, 1);
	j.chunk_edited.resize((size_t)j.chunk_n.x * j.chunk_n.y * j.chunk_n.z);
	size_t k = 0;
	for (int z = 0; z < j.chunk_n.z; z++) {
		for (int y = 0; y < j.chunk_n.y; y++) {
			for (int x = 0; x < j.chunk_n.x; x++) {
				j.chunk_edited[k++] = p_world.chunk_edited(j.chunk0 + Vector3i(x, y, z));
			}
		}
	}
	(void)C;
	return job;
}

void Clipmap::copy_fix_raw(const Level &p_level, FixJob &r_job) const {
	// The raw values, a row at a time (x wraps at most once along one).
	const Vector3i n = r_job.n;
	r_job.raw.resize((size_t)n.x * n.y * n.z);
	std::vector<int> wx(n.x);
	for (int x = 0; x < n.x; x++) {
		wx[x] = wrap(r_job.a.x + x, size);
	}
	uint8_t *out = r_job.raw.data();
	for (int z = 0; z < n.z; z++) {
		for (int y = 0; y < n.y; y++) {
			const uint8_t *row = &p_level.raw[((size_t)wrap(r_job.a.z + z, size) * size + wrap(r_job.a.y + y, size)) * size];
			for (int x = 0; x < n.x; x++) {
				*out++ = row[wx[x]];
			}
		}
	}
}

void Clipmap::compute_fix(FixJob &r_job) {
	const Vector3i n = r_job.n;
	// Raw values in texels, and which are only "at least" values.
	std::vector<float> v(r_job.raw.size());
	std::vector<uint8_t> clamped(v.size(), 0);
	{
		const int s = r_job.scale;
		size_t i = 0;
		for (int z = 0; z < n.z; z++) {
			for (int y = 0; y < n.y; y++) {
				for (int x = 0; x < n.x; x++, i++) {
					const int q = (int)r_job.raw[i] - 128;
					v[i] = q / 16.0f;
					if (std::abs(q) >= r_job.saturated && r_job.saturated < DENSITY_LIMIT) {
						const Vector3i w = r_job.a + Vector3i(x, y, z);
						const Vector3i c = VoxelWorld::chunk_of(w.x * s, w.y * s, w.z * s) - r_job.chunk0;
						clamped[i] = r_job.chunk_edited[((size_t)c.z * r_job.chunk_n.y + c.y) * r_job.chunk_n.x + c.x];
					}
				}
			}
		}
	}
	const float CLAMP_TEXELS = DENSITY_LIMIT / 16.0f;
	auto at = [&](int x, int y, int z) { return ((size_t)z * n.y + y) * n.x + x; };
	// Distances, padded by one "infinitely far" point all round. Seeds: the
	// raw values that are distances, and the crossings along grid edges.
	const int px = n.x + 2, py = n.y + 2, pz = n.z + 2;
	const ptrdiff_t psy = px, psz = (ptrdiff_t)px * py;
	const float INF = 1e30f;
	std::vector<float> dist((size_t)px * py * pz, INF);
	auto pat = [&](int x, int y, int z) { return (z + 1) * psz + (y + 1) * psy + (x + 1); };
	const int T = 8;
	const int tx = (n.x + T - 1) / T, ty = (n.y + T - 1) / T, tz = (n.z + T - 1) / T;
	std::vector<uint8_t> crossing((size_t)tx * ty * tz, 0);
	auto tile = [&](int x, int y, int z) { return ((size_t)(z / T) * ty + y / T) * tx + x / T; };
	const size_t step[3] = { 1, (size_t)n.x, (size_t)n.x * n.y };
	const ptrdiff_t pstep[3] = { 1, psy, psz };
	for (int z = 0; z < n.z; z++) {
		for (int y = 0; y < n.y; y++) {
			for (int x = 0; x < n.x; x++) {
				const size_t i = at(x, y, z);
				const ptrdiff_t pi = pat(x, y, z);
				const float here = v[i];
				if (!clamped[i]) {
					dist[pi] = std::min(dist[pi], std::abs(here));
				}
				const int pos[3] = { x, y, z };
				const int lim[3] = { n.x, n.y, n.z };
				for (int k = 0; k < 3; k++) {
					if (pos[k] + 1 >= lim[k]) {
						continue;
					}
					const float there = v[i + step[k]];
					if ((here > 0.0f) == (there > 0.0f)) {
						continue;
					}
					const float t = here / (here - there);
					dist[pi] = std::min(dist[pi], t);
					dist[pi + pstep[k]] = std::min(dist[pi + pstep[k]], 1.0f - t);
					crossing[tile(x, y, z)] = 1;
					int q[3] = { x, y, z };
					q[k]++;
					crossing[tile(q[0], q[1], q[2])] = 1;
				}
			}
		}
	}
	// Only tiles with surface in or next to them: the rest are at least a
	// tile (8 texels, ~CLAMP) from it.
	std::vector<uint8_t> active(crossing.size(), 0);
	for (int z = 0; z < tz; z++) {
		for (int y = 0; y < ty; y++) {
			for (int x = 0; x < tx; x++) {
				bool any = false;
				for (int dz = -1; dz <= 1 && !any; dz++) {
					for (int dy = -1; dy <= 1 && !any; dy++) {
						for (int dx = -1; dx <= 1 && !any; dx++) {
							const int ax = x + dx, ay = y + dy, az = z + dz;
							any = ax >= 0 && ay >= 0 && az >= 0 && ax < tx && ay < ty && az < tz && crossing[((size_t)az * ty + ay) * tx + ax];
						}
					}
				}
				active[((size_t)z * ty + y) * tx + x] = any;
			}
		}
	}
	// Two passes over the 13 neighbours before / after each point. Step
	// lengths a little under the true ones (1, sqrt 2, sqrt 3), so a path is
	// never longer than the straight line it stands for: the result must not
	// say the surface is farther than it is.
	ptrdiff_t offset[13];
	float length[13];
	int count = 0;
	for (int dz = -1; dz <= 0; dz++) {
		for (int dy = -1; dy <= 1; dy++) {
			for (int dx = -1; dx <= 1; dx++) {
				if (dz == 0 && (dy > 0 || (dy == 0 && dx >= 0))) {
					continue;
				}
				const int k = dx * dx + dy * dy + dz * dz;
				offset[count] = dz * psz + dy * psy + dx;
				length[count] = k == 1 ? 0.875f : (k == 2 ? 1.25f : 1.5625f);
				count++;
			}
		}
	}
	float *d = dist.data();
	for (int z = 0; z < n.z; z++) {
		for (int y = 0; y < n.y; y++) {
			for (int t = 0; t < tx; t++) {
				if (!active[((size_t)(z / T) * ty + y / T) * tx + t]) {
					continue;
				}
				for (int x = t * T; x < std::min((t + 1) * T, n.x); x++) {
					float *p = d + pat(x, y, z);
					float best = *p;
					for (int k = 0; k < 13; k++) {
						best = std::min(best, p[offset[k]] + length[k]);
					}
					*p = best;
				}
			}
		}
	}
	for (int z = n.z - 1; z >= 0; z--) {
		for (int y = n.y - 1; y >= 0; y--) {
			for (int t = tx - 1; t >= 0; t--) {
				if (!active[((size_t)(z / T) * ty + y / T) * tx + t]) {
					continue;
				}
				for (int x = std::min((t + 1) * T, n.x) - 1; x >= t * T; x--) {
					float *p = d + pat(x, y, z);
					float best = *p;
					for (int k = 0; k < 13; k++) {
						best = std::min(best, p[-offset[k]] + length[k]);
					}
					*p = best;
				}
			}
		}
	}
	// The result for the written box; a raw distance stays as it is unless
	// the surface is clearly nearer (near it, both are about the same, and
	// the raw one is finer: rewriting it would move the surface a little).
	const Vector3i wn = r_job.wb - r_job.wa + Vector3i(1, 1, 1);
	r_job.result.resize((size_t)wn.x * wn.y * wn.z);
	size_t o = 0;
	for (int z = r_job.wa.z; z <= r_job.wb.z; z++) {
		for (int y = r_job.wa.y; y <= r_job.wb.y; y++) {
			for (int x = r_job.wa.x; x <= r_job.wb.x; x++, o++) {
				const Vector3i l = Vector3i(x, y, z) - r_job.a;
				const size_t i = at(l.x, l.y, l.z);
				const float here = v[i];
				float e = std::min(d[pat(l.x, l.y, l.z)], CLAMP_TEXELS);
				if (!clamped[i] && e > std::abs(here) - 0.25f) {
					e = std::abs(here);
				}
				int q = std::clamp((int)std::lround(e * 16.0f), 0, (int)DENSITY_LIMIT);
				r_job.result[o] = (int8_t)(here > 0.0f ? std::max(q, 1) : -q);
			}
		}
	}
}

void Clipmap::update_stale_distances() {
	std::vector<Level *> stale;
	for (Level &level : levels) {
		if (level.valid && level.distances_stale) {
			stale.push_back(&level);
			level.distances_stale = false;
		}
	}
	// Each level's own data only: side by side.
	WorkerPool::get().run((int)stale.size(), [&](int i) {
		update_brick_distances(*stale[i]);
	});
}

bool Clipmap::prepare_apply(const Level &p_level, FixJob &r_job) const {
	// Only the part still in the level: it may have moved since the copy was
	// taken. Texels are stored by world position, so those still in it are
	// the same texels and the pass's result for them still holds (the new
	// ones around them get their own pass, queued by the move).
	const Vector3i last = p_level.origin + Vector3i(size - 1, size - 1, size - 1);
	for (int a = 0; a < 3; a++) {
		r_job.c0[a] = std::max(r_job.wa[a], p_level.origin[a]);
		r_job.c1[a] = std::min(r_job.wb[a], last[a]);
		if (r_job.c0[a] > r_job.c1[a]) {
			return false;
		}
	}
	// Texels edited again since the copy was taken hold their new raw values
	// until the next pass (queued for them): not this pass's older ones.
	r_job.requeued.clear();
	for (const auto &box : p_level.fix_boxes) {
		bool overlaps = true;
		for (int a = 0; a < 3; a++) {
			overlaps = overlaps && box.first[a] <= r_job.c1[a] && box.second[a] >= r_job.c0[a];
		}
		if (overlaps) {
			r_job.requeued.push_back(box);
		}
	}
	r_job.z0 = INT32_MAX;
	r_job.z1 = INT32_MIN;
	r_job.brick_flags.clear();
	return true;
}

void Clipmap::apply_fix_texels(Level &r_level, FixJob &r_job) const {
	const Vector3i c0 = r_job.c0, c1 = r_job.c1;
	std::vector<std::pair<int, int>> skip;
	const Vector3i wn = r_job.wb - r_job.wa + Vector3i(1, 1, 1);
	std::vector<int> wx(c1.x - c0.x + 1);
	for (int x = c0.x; x <= c1.x; x++) {
		wx[x - c0.x] = wrap(x, size);
	}
	for (int z = c0.z; z <= c1.z; z++) {
		for (int y = c0.y; y <= c1.y; y++) {
			uint8_t *row = &r_level.texels[((size_t)wrap(z, size) * size + wrap(y, size)) * size * TEXEL_BYTES];
			const int8_t *result = r_job.result.data() + ((size_t)(z - r_job.wa.z) * wn.y + (y - r_job.wa.y)) * wn.x;
			// The x spans of this row that are queued again.
			skip.clear();
			for (const auto &[lo, hi] : r_job.requeued) {
				if (y >= lo.y && z >= lo.z && y <= hi.y && z <= hi.z) {
					skip.emplace_back(lo.x, hi.x);
				}
			}
			for (int x = c0.x; x <= c1.x; x++) {
				bool skipped = false;
				for (const auto &[x0, x1] : skip) {
					skipped = skipped || (x >= x0 && x <= x1);
				}
				if (skipped) {
					continue;
				}
				uint8_t &stored = row[wx[x - c0.x] * TEXEL_BYTES];
				const uint8_t q = (uint8_t)(result[x - r_job.wa.x] + 128);
				if (stored != q) {
					stored = q;
					r_job.z0 = std::min(r_job.z0, z);
					r_job.z1 = std::max(r_job.z1, z);
				}
			}
		}
	}
	if (r_job.z0 > r_job.z1) {
		return;
	}
	// Which of the bricks written hold surface now (update_has_surface()'s
	// test), for finish_apply() to set.
	const Vector3i b0(floor_div(c0.x, BRICK), floor_div(c0.y, BRICK), floor_div(c0.z, BRICK));
	const Vector3i b1(floor_div(c1.x, BRICK), floor_div(c1.y, BRICK), floor_div(c1.z, BRICK));
	for (int bz = b0.z; bz <= b1.z; bz++) {
		for (int by = b0.y; by <= b1.y; by++) {
			for (int bx = b0.x; bx <= b1.x; bx++) {
				bool surface = false;
				for (int z = bz * BRICK; z < (bz + 1) * BRICK && !surface; z++) {
					for (int y = by * BRICK; y < (by + 1) * BRICK && !surface; y++) {
						const uint8_t *row = &r_level.texels[texel_index(Vector3i(bx * BRICK, y, z)) * TEXEL_BYTES]; // a brick row never wraps
						for (int x = 0; x < BRICK; x++) {
							const int q = (int)row[x * TEXEL_BYTES] - 128;
							surface |= q > -DENSITY_LIMIT && q < DENSITY_LIMIT;
						}
					}
				}
				r_job.brick_flags.emplace_back(brick_index(Vector3i(bx, by, bz)), (uint8_t)surface);
			}
		}
	}
}

bool Clipmap::finish_apply(Level &r_level, const FixJob &p_job) {
	if (p_job.z0 > p_job.z1) {
		return false;
	}
	mark_box(r_level, Vector3i(p_job.c0.x, p_job.c0.y, p_job.z0), Vector3i(p_job.c1.x, p_job.c1.y, p_job.z1), 2);
	bool changed = false;
	for (const auto &[brick, surface] : p_job.brick_flags) {
		uint8_t &flag = r_level.has_surface[brick];
		changed |= flag != surface;
		flag = surface;
	}
	return changed;
}

bool Clipmap::apply_fix(Level &r_level, FixJob &r_job) {
	if (!prepare_apply(r_level, r_job)) {
		return false;
	}
	apply_fix_texels(r_level, r_job);
	return finish_apply(r_level, r_job);
}

void Clipmap::wait_apply(int p_level, VoxelWorld &r_world) {
	if (!applying(p_level)) {
		return;
	}
	std::unique_ptr<FixJob> job = std::move(fix_jobs[p_level]);
	if (job->thread.joinable()) {
		job->thread.join();
	}
	Level &level = levels[p_level];
	if (level.valid && !job->dropped) {
		level.distances_stale |= finish_apply(level, *job);
	}
	replay_pending_edits(p_level, r_world);
}

void Clipmap::replay_pending_edits(int p_level, VoxelWorld &r_world) {
	Level &level = levels[p_level];
	if (jobs[p_level] || !level.valid) {
		return; // (the move's finish does them)
	}
	const int s = level.scale;
	const Vector3i last = level.origin + Vector3i(size - 1, size - 1, size - 1);
	bool bricks_changed = false;
	for (const auto &edit : level.pending_edits) {
		for_each_repeat(r_world, edit.first, edit.second, level.origin, last, s, [&](const Vector3i &t0, const Vector3i &t1) {
			bricks_changed |= write_texels(level, p_level, r_world, t0, t1);
			if (p_level > 0) {
				queue_fix(level, t0, t1);
			}
		});
	}
	level.pending_edits.clear();
	level.distances_stale |= bricks_changed;
}

// --- Moving ----------------------------------------------------------------------

void Clipmap::generate_slab(const VoxelWorld &p_world, int p_level, Slab &r_slab, uint8_t *r_texels, int p_threads) const {
	const int s = 1 << p_level;
	const int octaves = p_world.octaves_for_scale(s);
	const float accuracy = DENSITY_CLAMP * s; // beyond this the texel is clamped anyway
	const Vector3i n = r_slab.hi - r_slab.lo + Vector3i(1, 1, 1);
	parallel_for(n.z, p_threads, [&](int dz) {
		const int z = r_slab.lo.z + dz;
		for (int y = r_slab.lo.y; y <= r_slab.hi.y; y++) {
			uint8_t *row = &r_texels[texel_index(Vector3i(0, y, z)) * TEXEL_BYTES];
			for (int x = r_slab.lo.x; x <= r_slab.hi.x; x++) {
				uint8_t *texel = &row[wrap(x, size) * TEXEL_BYTES];
				MaterialId material = MAT_STONE;
				texel[0] = (uint8_t)(VoxelWorld::encode_texel(p_world.generate(x * s, y * s, z * s, octaves, accuracy, s, &material), p_level) + 128);
				render_bytes(material, texel + 1);
			}
		}
	});
	// Edited chunks over the generated texels (before the surface is found).
	for (Patch &patch : r_slab.patches) {
		if (patch.from_save) {
			std::vector<int8_t> full;
			std::vector<MaterialId> full_materials;
			if (!p_world.read_saved(patch.chunk, full, full_materials)) {
				// Unreadable: its mip 1, each point twice along every axis.
				const int C = VoxelWorld::CHUNK, h = C / 2;
				full.resize((size_t)C * C * C);
				full_materials.resize(full.size());
				for (int z = 0; z < C; z++) {
					for (int y = 0; y < C; y++) {
						for (int x = 0; x < C; x++) {
							const size_t from = ((size_t)(z >> 1) * h + (y >> 1)) * h + (x >> 1);
							full[((size_t)z * C + y) * C + x] = patch.data[from];
							full_materials[((size_t)z * C + y) * C + x] = patch.materials[from];
						}
					}
				}
			}
			patch.data = std::move(full);
			patch.materials = std::move(full_materials);
		}
		write_chunk(p_level, patch.chunk, patch.data.data(), patch.materials.data(), patch.side, patch.t0, patch.t1, r_texels, nullptr);
	}
	r_slab.patches.clear();
	r_slab.patches.shrink_to_fit();
	// Which of the slab's bricks hold surface.
	const Vector3i nb = n / BRICK;
	const Vector3i b0(floor_div(r_slab.lo.x, BRICK), floor_div(r_slab.lo.y, BRICK), floor_div(r_slab.lo.z, BRICK));
	r_slab.surface.assign((size_t)nb.x * nb.y * nb.z, 0);
	for (int bz = 0; bz < nb.z; bz++) {
		for (int by = 0; by < nb.y; by++) {
			for (int bx = 0; bx < nb.x; bx++) {
				bool surface = false;
				for (int z = 0; z < BRICK && !surface; z++) {
					for (int y = 0; y < BRICK && !surface; y++) {
						const uint8_t *row = &r_texels[texel_index(Vector3i((b0.x + bx) * BRICK, (b0.y + by) * BRICK + y, (b0.z + bz) * BRICK + z)) * TEXEL_BYTES];
						for (int x = 0; x < BRICK; x++) {
							const int q = (int)row[x * TEXEL_BYTES] - 128;
							surface |= q > -DENSITY_LIMIT && q < DENSITY_LIMIT;
						}
					}
				}
				r_slab.surface[((size_t)bz * nb.y + by) * nb.x + bx] = surface;
			}
		}
	}
}

void Clipmap::start_job(int p_level, const Vector3i &p_target, const VoxelWorld &p_world, bool p_wait, int p_threads) {
	const auto started = std::chrono::steady_clock::now();
	Level &level = levels[p_level];
	std::unique_ptr<Job> job = std::make_unique<Job>();
	job->origin = p_target;
	job->old_origin = level.origin;
	// The new box minus the old one, as up to 6 slabs: peel off the part
	// outside the old range one axis at a time.
	Vector3i lo = p_target, hi = p_target + Vector3i(size - 1, size - 1, size - 1);
	bool overlap = level.valid;
	for (int a = 0; a < 3 && overlap; a++) {
		overlap = std::abs(p_target[a] - level.origin[a]) < size;
	}
	if (!overlap) {
		job->reset = true; // (its new storage is made by the worker: tens of MB to clear)
		job->slabs.push_back({ lo, hi, {} });
	} else {
		for (int a = 0; a < 3; a++) {
			const int old_lo = level.origin[a], old_hi = level.origin[a] + size - 1;
			if (lo[a] < old_lo) {
				Vector3i slab_hi = hi;
				slab_hi[a] = old_lo - 1;
				job->slabs.push_back({ lo, slab_hi, {} });
				lo[a] = old_lo;
			}
			if (hi[a] > old_hi) {
				Vector3i slab_lo = lo;
				slab_lo[a] = old_hi + 1;
				job->slabs.push_back({ slab_lo, hi, {} });
				hi[a] = old_hi;
			}
		}
	}
	for (Slab &slab : job->slabs) {
		take_patches(slab, p_level, p_world);
	}
	// Where the worker writes: the level's storage, or for a reset new
	// storage it makes. Levels 1 and up also put the raw values there (the
	// level's, or for a reset a new copy; if the level has none yet,
	// finish_job() makes them).
	uint8_t *level_texels = level.texels.data();
	uint8_t *level_raw = p_level > 0 && level.raw.size() == (size_t)size * size * size ? level.raw.data() : nullptr;
	if (p_level > 0) {
		job->raw_done = job->reset || level_raw != nullptr;
	}
	auto run = [this, level_texels, level_raw, &p_world, p_level](Job *p_job, int p_threads) {
		uint8_t *target = level_texels, *raw_target = level_raw;
		if (p_job->reset) {
			const size_t count = (size_t)size * size * size;
			p_job->texels.assign(count * TEXEL_BYTES, 0);
			target = p_job->texels.data();
			if (p_level > 0) {
				p_job->raw.assign(count, 128);
				raw_target = p_job->raw.data();
			}
		}
		for (Slab &slab : p_job->slabs) {
			generate_slab(p_world, p_level, slab, target, p_threads);
			if (raw_target != nullptr) {
				copy_raw(slab, target, raw_target);
			}
		}
	};
	if (p_wait) {
		run(job.get(), p_threads);
		job->finished = true;
	} else {
		Job *raw = job.get();
		raw->thread = std::thread([run, raw, p_level]() {
			lower_thread_priority();
			GenerationGate::get().enter(p_level);
			run(raw, 1);
			GenerationGate::get().leave();
			raw->finished = true;
		});
	}
	jobs[p_level] = std::move(job);
	if (!p_wait) {
		finish_part_ms[4] = std::max(finish_part_ms[4], std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - started).count());
	}
}

void Clipmap::copy_raw(const Slab &p_slab, const uint8_t *p_texels, uint8_t *r_raw) const {
	// Row by row (a % per texel, three in texel_index(), added up).
	const int wx0 = wrap(p_slab.lo.x, size);
	for (int z = p_slab.lo.z; z <= p_slab.hi.z; z++) {
		for (int y = p_slab.lo.y; y <= p_slab.hi.y; y++) {
			const size_t row = ((size_t)wrap(z, size) * size + wrap(y, size)) * size;
			int wx = wx0;
			for (int x = p_slab.lo.x; x <= p_slab.hi.x; x++) {
				const size_t at = row + wx;
				r_raw[at] = p_texels[at * TEXEL_BYTES];
				if (++wx == size) {
					wx = 0;
				}
			}
		}
	}
}

std::vector<std::pair<std::string, double>> Clipmap::take_finish_times() {
	std::vector<std::pair<std::string, double>> out;
	static const char *const parts[7] = { "raw", "patch", "queue", "pending", "start", "fix_copy", "fix_apply" };
	for (int i = 0; i < 7; i++) {
		out.emplace_back(parts[i], finish_part_ms[i]);
		finish_part_ms[i] = 0.0;
	}
	for (int l = 0; l < (int)levels.size() && l < 16; l++) {
		out.emplace_back("L" + std::to_string(l), finish_level_ms[l]);
		finish_level_ms[l] = 0.0;
	}
	return out;
}

void Clipmap::finish_job(int p_level, VoxelWorld &r_world) {
	const auto started = std::chrono::steady_clock::now();
	double part_ms[4] = {};
	auto since = [](std::chrono::steady_clock::time_point p_from) {
		return std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - p_from).count();
	};
	std::unique_ptr<Job> job = std::move(jobs[p_level]);
	if (job->thread.joinable()) {
		job->thread.join();
	}
	job->origin += job->shift;
	job->old_origin += job->shift;
	for (Slab &slab : job->slabs) {
		slab.lo += job->shift;
		slab.hi += job->shift;
	}
	Level &level = levels[p_level];
	const int nb = size / BRICK;
	if (job->reset) {
		level.texels.swap(job->texels);
		level.page_dirty.assign((size_t)get_pages() * get_pages() * get_pages(), 1);
		level.has_surface.assign((size_t)nb * nb * nb, 0);
		level.bricks.assign(level.has_surface.size(), MAX_BRICK_DISTANCE);
		level.bricks_dirty = true;
		level.brick_layers_dirty.assign(nb, 1);
	}
	level.origin = job->origin;
	const bool coarse = p_level > 0;
	if (coarse && level.raw.size() != (size_t)size * size * size) {
		level.raw.assign((size_t)size * size * size, 128);
	}
	auto t = std::chrono::steady_clock::now();
	if (coarse && job->reset) {
		if (job->raw_done) {
			level.raw.swap(job->raw);
		} else {
			for (size_t i = 0; i < level.raw.size(); i++) {
				level.raw[i] = level.texels[i * TEXEL_BYTES];
			}
		}
	}
	const Vector3i level_last = level.origin + Vector3i(size - 1, size - 1, size - 1);
	for (const Slab &slab : job->slabs) {
		t = std::chrono::steady_clock::now();
		if (coarse && !job->reset && !job->raw_done) {
			copy_raw(slab, level.texels.data(), level.raw.data());
		}
		const Vector3i b0(floor_div(slab.lo.x, BRICK), floor_div(slab.lo.y, BRICK), floor_div(slab.lo.z, BRICK));
		const Vector3i n = (slab.hi - slab.lo + Vector3i(1, 1, 1)) / BRICK;
		for (int z = 0; z < n.z; z++) {
			for (int y = 0; y < n.y; y++) {
				for (int x = 0; x < n.x; x++) {
					level.has_surface[brick_index(b0 + Vector3i(x, y, z))] = slab.surface[((size_t)z * n.y + y) * n.x + x];
				}
			}
		}
		part_ms[0] += since(t);
		t = std::chrono::steady_clock::now();
		// (The worker wrote the edited chunks too: see take_patches().)
		mark_box(level, slab.lo, slab.hi, 1);
		part_ms[1] += since(t);
		t = std::chrono::steady_clock::now();
		if (coarse) {
			// Distances near edited chunks in the slab or just outside it
			// (the new texels don't know about those).
			const int s = level.scale, C = VoxelWorld::CHUNK, R = FIX_REACH;
			std::vector<Vector3i> edited;
			r_world.edited_chunks_in((slab.lo - Vector3i(R, R, R)) * s, (slab.hi + Vector3i(R + 1, R + 1, R + 1)) * s - Vector3i(1, 1, 1), edited);
			for (const Vector3i &c : edited) {
				Vector3i t0, t1;
				bool empty = false;
				for (int a = 0; a < 3; a++) {
					t0[a] = std::max(-floor_div(-c[a] * C, s), level.origin[a]);
					t1[a] = std::min(floor_div(c[a] * C + C - 1, s), level_last[a]);
					empty |= t0[a] > t1[a];
				}
				if (!empty) {
					queue_fix(level, t0, t1);
				}
			}
		}
		part_ms[2] += since(t);
	}
	t = std::chrono::steady_clock::now();
	// Edits made while it ran, now over the whole new box.
	const int s = level.scale;
	const Vector3i last = level.origin + Vector3i(size - 1, size - 1, size - 1);
	for (const auto &edit : level.pending_edits) {
		for_each_repeat(r_world, edit.first, edit.second, level.origin, last, s, [&](const Vector3i &t0, const Vector3i &t1) {
			write_texels(level, p_level, r_world, t0, t1);
			if (coarse) {
				queue_fix(level, t0, t1);
			}
		});
	}
	level.pending_edits.clear();
	level.distances_stale = true;
	level.valid = true;
	part_ms[3] += since(t);
	for (int i = 0; i < 4; i++) {
		finish_part_ms[i] = std::max(finish_part_ms[i], part_ms[i]);
	}
	if (p_level < 16) {
		finish_level_ms[p_level] = std::max(finish_level_ms[p_level], since(started));
	}
}

int Clipmap::follow(VoxelWorld &r_world, const Vector3 &p_center, int p_threads, bool p_wait_first, bool p_wait) {
	int moved = 0;
	bool finished_one = false;
	for (int l = 0; l < (int)levels.size(); l++) {
		Level &level = levels[l];
		if (jobs[l]) {
			// Spread finishing over frames: at most one per call; not while a
			// pass is writing the level's texels (the finish may swap them).
			if (!p_wait && (!jobs[l]->finished || finished_one || applying(l))) {
				continue;
			}
			wait_apply(l, r_world);
			finish_job(l, r_world);
			moved |= 1 << l;
			finished_one = true;
		}
		if (level.valid && (!level.published || level.published_origin != level.origin)) {
			continue; // the last move isn't on the GPU yet
		}
		const int s = level.scale;
		bool centred = level.valid;
		for (int a = 0; a < 3 && centred; a++) {
			centred = std::abs(p_center[a] / s - (level.origin[a] + size * 0.5)) <= RECENTER;
		}
		if (centred) {
			continue;
		}
		Vector3i target;
		for (int a = 0; a < 3; a++) {
			target[a] = (int)std::lround((p_center[a] / s - size * 0.5) / RECENTER) * RECENTER;
		}
		if (level.valid && target == level.origin) {
			continue;
		}
		const bool wait = p_wait || (p_wait_first && l == 0 && !level.valid);
		start_job(l, target, r_world, wait, p_threads);
		if (wait) {
			finish_job(l, r_world);
			moved |= 1 << l;
		}
	}
	return moved;
}
