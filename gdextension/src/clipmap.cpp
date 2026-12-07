#include "clipmap.h"

#include "parallel.h"

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstring>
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
}

namespace {
// Background clipmap work (generating a moved level's new slab) runs
// below the main thread's priority: on a 4-core CPU, several levels moving
// at once (each a thread) and the upload packing all at the same priority made the main thread and the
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

void Clipmap::set_gpu_generation(bool p_on) {
	if (p_on == gpu_generation) {
		return;
	}
	cancel_jobs();
	gpu_generation = p_on;
	for (Level &level : levels) {
		level.valid = false;
		level.published = false;
		level.pending_edits.clear();
		level.fix_boxes.clear();
	}
	for (std::unique_ptr<Job> &job : jobs) {
		job.reset();
	}
}

void Clipmap::cancel_jobs() {
	for (std::unique_ptr<Job> &job : jobs) {
		if (job && job->thread.joinable()) {
			job->thread.join();
		}
		job.reset();
	}
}

void Clipmap::shift(VoxelWorld &r_world, const Vector3i &p_offset) {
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
		for (Level::PendingEdit &edit : level.pending_edits) {
			edit.lo += p_offset;
			edit.hi += p_offset;
		}
		for (Level::FixBox &box : level.fix_boxes) {
			box.lo += texels;
			box.hi += texels;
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

template <typename F>
void Clipmap::for_each_block(const Vector3i &p_lo, const Vector3i &p_hi, F p_function) const {
	const int blocks = get_blocks();
	int first[3], count[3];
	for (int a = 0; a < 3; a++) {
		if (p_hi[a] - p_lo[a] + 1 > size - BLOCK) {
			first[a] = 0;
			count[a] = blocks;
		} else {
			first[a] = wrap(p_lo[a], size) / BLOCK;
			count[a] = (wrap(p_hi[a], size) / BLOCK - first[a] + blocks) % blocks + 1;
		}
	}
	for (int z = 0; z < count[2]; z++) {
		for (int y = 0; y < count[1]; y++) {
			for (int x = 0; x < count[0]; x++) {
				p_function((int)block_index(Vector3i((first[0] + x) % blocks, (first[1] + y) % blocks, (first[2] + z) % blocks)));
			}
		}
	}
}

void Clipmap::mark_box(Level &r_level, const Vector3i &p_lo, const Vector3i &p_hi, uint8_t p_priority) {
	const int blocks = get_blocks();
	if ((int)r_level.block_dirty.size() != blocks * blocks * blocks) {
		r_level.block_dirty.assign((size_t)blocks * blocks * blocks, p_priority);
	}
	// Per axis, the blocks the texels fall in: storage wraps, so a range may go round.
	int first[3], count[3];
	for (int a = 0; a < 3; a++) {
		if (p_hi[a] - p_lo[a] + 1 > size - BLOCK) {
			first[a] = 0;
			count[a] = blocks;
		} else {
			first[a] = wrap(p_lo[a], size) / BLOCK;
			count[a] = (wrap(p_hi[a], size) / BLOCK - first[a] + blocks) % blocks + 1;
		}
	}
	for (int z = 0; z < count[2]; z++) {
		for (int y = 0; y < count[1]; y++) {
			for (int x = 0; x < count[0]; x++) {
				uint8_t &d = r_level.block_dirty[block_index(Vector3i((first[0] + x) % blocks, (first[1] + y) % blocks, (first[2] + z) % blocks))];
				d = std::max(d, p_priority);
			}
		}
	}
}

// --- Texels ----------------------------------------------------------------------

void Clipmap::write_texels(Level &r_level, int p_level, VoxelWorld &r_world, const Vector3i &p_min, const Vector3i &p_max, bool p_mark) {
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
				int8_t uniform_density;
				MaterialId uniform_material;
				if (r_world.edited_data(c, p_level, data, materials, side)) {
					write_chunk(p_level, c, data, materials, side, t0, t1, r_level.texels.data());
				} else if (gpu_generation && !(p_level == 0 && r_world.loaded_uniform(c, uniform_density, uniform_material))) {
					for (int z = t0.z; z <= t1.z; z++) {
						for (int y = t0.y; y <= t1.y; y++) {
							for (int x = t0.x; x <= t1.x; x++) {
								static const uint8_t marker[TEXEL_BYTES] = { 128, 0, 0, GENERATE };
								memcpy(&r_level.texels[texel_index(Vector3i(x, y, z)) * TEXEL_BYTES], marker, TEXEL_BYTES);
							}
						}
					}
				} else {
					for (int z = t0.z; z <= t1.z; z++) {
						for (int y = t0.y; y <= t1.y; y++) {
							for (int x = t0.x; x <= t1.x; x++) {
								const size_t at = texel_index(Vector3i(x, y, z));
								uint8_t *texel = &r_level.texels[at * TEXEL_BYTES];
								MaterialId material = MAT_STONE;
								texel[0] = (uint8_t)(r_world.lod_texel(x * s, y * s, z * s, p_level, material) + 128);
								render_bytes(material, texel + 1);
								texel[3] = 0;
							}
						}
					}
				}
			}
		}
	}
	// (Some may hold data now: looked at when they go up.)
	if (!r_level.block_generated.empty()) {
		for_each_block(p_min, p_max, [&](int p_block) { r_level.block_generated[p_block] = 0; });
	}
	if (p_mark) {
		mark_box(r_level, p_min, p_max, 2);
	}
}

void Clipmap::write_chunk(int p_level, const Vector3i &p_chunk, const int8_t *p_data, const MaterialId *p_materials, int p_side, const Vector3i &p_t0, const Vector3i &p_t1, uint8_t *r_texels) const {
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
				render_bytes(*in_material, texel + 1);
				texel[3] = 1;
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
	if (p_level != 0 || gpu_generation) {
		return;
	}
	// Level 0's chunks in memory (unedited: the edited ones are in above),
	// copied rather than generated again.
	const Vector3i c0 = VoxelWorld::chunk_of(r_slab.lo.x, r_slab.lo.y, r_slab.lo.z), c1 = VoxelWorld::chunk_of(r_slab.hi.x, r_slab.hi.y, r_slab.hi.z);
	for (int cz = c0.z; cz <= c1.z; cz++) {
		for (int cy = c0.y; cy <= c1.y; cy++) {
			for (int cx = c0.x; cx <= c1.x; cx++) {
				const Vector3i c(cx, cy, cz);
				if (p_world.chunk_edited(c)) {
					continue;
				}
				Patch patch;
				patch.chunk = c;
				for (int a = 0; a < 3; a++) {
					patch.t0[a] = std::max(c[a] * C, r_slab.lo[a]);
					patch.t1[a] = std::min(c[a] * C + C - 1, r_slab.hi[a]);
				}
				const int8_t *data;
				const MaterialId *materials;
				int8_t density;
				MaterialId material;
				if (p_world.edited_data(c, 0, data, materials, patch.side)) {
					const size_t count = (size_t)C * C * C;
					patch.data.assign(data, data + count);
					patch.materials.assign(materials, materials + count);
				} else if (p_world.loaded_uniform(c, density, material)) {
					patch.side = 1;
					patch.data.assign(1, density);
					patch.materials.assign(1, material);
				} else {
					continue;
				}
				r_slab.patches.push_back(std::move(patch));
			}
		}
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

bool Clipmap::holds(int p_level, const Vector3i &p_lo, const Vector3i &p_hi) const {
	const Level &level = levels[p_level];
	if (!level.valid || !level.published) {
		return false;
	}
	Vector3i lo = level.published_origin.max(level.origin);
	Vector3i hi = (level.published_origin + Vector3i(size - 1, size - 1, size - 1)).min(level.origin + Vector3i(size - 1, size - 1, size - 1));
	const Job *job = jobs[p_level].get();
	if (job != nullptr) {
		if (job->reset) {
			return false;
		}
		lo = lo.max(job->origin + job->shift);
		hi = hi.min(job->origin + job->shift + Vector3i(size - 1, size - 1, size - 1));
	}
	for (int a = 0; a < 3; a++) {
		if (p_lo[a] < lo[a] || p_hi[a] > hi[a]) {
			return false;
		}
	}
	return true;
}

void Clipmap::refresh(VoxelWorld &r_world, const Vector3i &p_min, const Vector3i &p_max, bool p_upload_finest) {
	for (int l = 0; l < (int)levels.size(); l++) {
		Level &level = levels[l];
		if (!level.valid) {
			continue;
		}
		const int s = level.scale;
		// (Coarse levels: their texels a spacing round it too, whose materials
		// come from points up to a spacing away: VoxelWorld::update_mips().)
		const Vector3i grow = l > 0 ? Vector3i(s, s, s) : Vector3i();
		Vector3i lo = level.origin, hi = level.origin + Vector3i(size - 1, size - 1, size - 1);
		const Job *job = jobs[l].get();
		if (job != nullptr) {
			// A move is running: redo this edit once it finishes. Until then
			// only texels in both the old and the new box are safe to write; the
			// worker owns the others (a reset writes its own copy).
			level.pending_edits.push_back({ p_min - grow, p_max + grow, p_upload_finest });
			if (!job->reset) {
				for (int a = 0; a < 3; a++) {
					lo[a] = std::max(lo[a], job->origin[a] + job->shift[a]);
					hi[a] = std::min(hi[a], job->origin[a] + job->shift[a] + size - 1);
				}
			}
		}
		for_each_repeat(r_world, p_min - grow, p_max + grow, lo, hi, s, [&](const Vector3i &t0, const Vector3i &t1) {
			write_texels(level, l, r_world, t0, t1, l > 0 || p_upload_finest);
			if (l > 0) {
				queue_fix(level, t0, t1, 2);
			}
		});
	}
}

// --- Distances near edits ------------------------------------------------------

void Clipmap::queue_fix(Level &r_level, const Vector3i &p_min, const Vector3i &p_max, uint8_t p_priority) {
	// Whole blocks within FIX_REACH, inside the level.
	const Vector3i last = r_level.origin + Vector3i(size - 1, size - 1, size - 1);
	Vector3i lo, hi;
	for (int a = 0; a < 3; a++) {
		lo[a] = std::max(floor_div(p_min[a] - FIX_REACH, BLOCK) * BLOCK, r_level.origin[a]);
		hi[a] = std::min(floor_div(p_max[a] + FIX_REACH, BLOCK) * BLOCK + BLOCK - 1, last[a]);
		if (lo[a] > hi[a]) {
			return;
		}
	}
	// They go up raw again, so the fix starts from the raw values (a fixed
	// value read as raw would never rise again where ground was carved away).
	mark_box(r_level, lo, hi, p_priority);
	// What a fix over a box costs: about the texels it reads.
	auto cost = [](const Vector3i &p_lo, const Vector3i &p_hi) {
		const Vector3i n = p_hi - p_lo + Vector3i(1, 1, 1) + Vector3i(2, 2, 2) * FIX_MARGIN;
		return (int64_t)n.x * n.y * n.z;
	};
	std::vector<Level::FixBox> &boxes = r_level.fix_boxes;
	// Fold in every box that is cheaper done together with this one; the
	// grown box may now pay to take others, so go round until none does.
	// (Moves' fixes count as old: nothing is going to undo them.)
	int64_t stamp = p_priority == 2 ? frame : INT64_MIN / 2;
	bool merged = true;
	while (merged) {
		merged = false;
		for (size_t i = 0; i < boxes.size(); i++) {
			const Vector3i ulo = lo.min(boxes[i].lo), uhi = hi.max(boxes[i].hi);
			if (cost(ulo, uhi) <= cost(lo, hi) + cost(boxes[i].lo, boxes[i].hi)) {
				lo = ulo;
				hi = uhi;
				stamp = std::max(stamp, boxes[i].frame);
				boxes[i] = boxes.back();
				boxes.pop_back();
				merged = true;
				break;
			}
		}
	}
	boxes.push_back({ lo, hi, stamp });
}

std::vector<std::pair<Vector3i, Vector3i>> Clipmap::take_ready_fixes(int p_level, int64_t &r_budget, bool p_settled_or_not) {
	std::vector<std::pair<Vector3i, Vector3i>> ready;
	Level &level = levels[p_level];
	if (!level.valid) {
		level.fix_boxes.clear();
		return ready;
	}
	const Vector3i last = level.origin + Vector3i(size - 1, size - 1, size - 1);
	// Nearest the middle of the level (where the camera is) first.
	const Vector3i middle2 = level.origin * 2 + Vector3i(size, size, size);
	std::vector<Level::FixBox> &boxes = level.fix_boxes;
	std::sort(boxes.begin(), boxes.end(), [&](const Level::FixBox &a, const Level::FixBox &b) {
		const Vector3i ca = a.lo + a.hi - middle2, cb = b.lo + b.hi - middle2;
		return (int64_t)ca.x * ca.x + (int64_t)ca.y * ca.y + (int64_t)ca.z * ca.z < (int64_t)cb.x * cb.x + (int64_t)cb.y * cb.y + (int64_t)cb.z * cb.z;
	});
	for (size_t i = 0; i < boxes.size() && r_budget > 0;) {
		if (!p_settled_or_not && frame - boxes[i].frame < FIX_SETTLE_FRAMES) {
			i++;
			continue;
		}
		// What of it is still in the level (it may have moved).
		Vector3i lo = boxes[i].lo.max(level.origin), hi = boxes[i].hi.min(last);
		bool inside = true;
		for (int a = 0; a < 3; a++) {
			inside = inside && lo[a] <= hi[a];
		}
		if (!inside) {
			boxes.erase(boxes.begin() + i);
			continue;
		}
		// Ready once every block it reads is up.
		const Vector3i rlo = (lo - Vector3i(FIX_MARGIN, FIX_MARGIN, FIX_MARGIN)).max(level.origin);
		const Vector3i rhi = (hi + Vector3i(FIX_MARGIN, FIX_MARGIN, FIX_MARGIN)).min(last);
		bool up = true;
		const int nb = get_blocks();
		for (int z = floor_div(rlo.z, BLOCK); z <= floor_div(rhi.z, BLOCK) && up; z++) {
			for (int y = floor_div(rlo.y, BLOCK); y <= floor_div(rhi.y, BLOCK) && up; y++) {
				for (int x = floor_div(rlo.x, BLOCK); x <= floor_div(rhi.x, BLOCK) && up; x++) {
					up = level.block_dirty.empty() || level.block_dirty[block_index(Vector3i(wrap(x, nb), wrap(y, nb), wrap(z, nb)))] == 0;
				}
			}
		}
		if (!up) {
			i++;
			continue;
		}
		const Vector3i n = rhi - rlo + Vector3i(1, 1, 1);
		r_budget -= (int64_t)n.x * n.y * n.z;
		ready.emplace_back(lo, hi);
		boxes.erase(boxes.begin() + i);
	}
	return ready;
}

// --- Moving ----------------------------------------------------------------------

void Clipmap::generate_slab(const VoxelWorld &p_world, int p_level, Slab &r_slab, uint8_t *r_texels, int p_threads, std::vector<int> &r_generated) const {
	const int s = 1 << p_level;
	const int octaves = p_world.octaves_for_scale(s);
	const float accuracy = DENSITY_CLAMP * s; // beyond this the texel is clamped anyway
	const Vector3i n = r_slab.hi - r_slab.lo + Vector3i(1, 1, 1);
	if (gpu_generation) {
		// The slab's blocks no patch writes stay all GENERATE.
		std::vector<uint8_t> patched((size_t)get_blocks() * get_blocks() * get_blocks(), 0);
		for (const Patch &patch : r_slab.patches) {
			for_each_block(patch.t0, patch.t1, [&](int p_block) { patched[p_block] = 1; });
		}
		for_each_block(r_slab.lo, r_slab.hi, [&](int p_block) {
			if (!patched[p_block]) {
				r_generated.push_back(p_block);
			}
		});
		// The GPU works them out (ClipGpu): only marked here.
		static const uint8_t marker[TEXEL_BYTES] = { 128, 0, 0, GENERATE };
		parallel_for(n.z, p_threads, [&](int dz) {
			const int z = r_slab.lo.z + dz;
			for (int y = r_slab.lo.y; y <= r_slab.hi.y; y++) {
				uint8_t *row = &r_texels[texel_index(Vector3i(0, y, z)) * TEXEL_BYTES];
				for (int x = r_slab.lo.x; x <= r_slab.hi.x; x++) {
					memcpy(&row[wrap(x, size) * TEXEL_BYTES], marker, TEXEL_BYTES);
				}
			}
		});
	} else {
		// Level 0: chunks with a patch (in memory) are copied, not generated.
		const int C = VoxelWorld::CHUNK;
		const Vector3i c0 = VoxelWorld::chunk_of(r_slab.lo.x * s, r_slab.lo.y * s, r_slab.lo.z * s);
		const Vector3i cn = VoxelWorld::chunk_of(r_slab.hi.x * s, r_slab.hi.y * s, r_slab.hi.z * s) - c0 + Vector3i(1, 1, 1);
		std::vector<uint8_t> covered;
		if (p_level == 0) {
			covered.assign((size_t)cn.x * cn.y * cn.z, 0);
			for (const Patch &patch : r_slab.patches) {
				const Vector3i c = patch.chunk - c0;
				if (c.x >= 0 && c.y >= 0 && c.z >= 0 && c.x < cn.x && c.y < cn.y && c.z < cn.z && (patch.side == C || patch.side == 1)) {
					covered[((size_t)c.z * cn.y + c.y) * cn.x + c.x] = 1;
				}
			}
		}
		parallel_for(n.z, p_threads, [&](int dz) {
			const int z = r_slab.lo.z + dz;
			for (int y = r_slab.lo.y; y <= r_slab.hi.y; y++) {
				uint8_t *row = &r_texels[texel_index(Vector3i(0, y, z)) * TEXEL_BYTES];
				for (int x = r_slab.lo.x; x <= r_slab.hi.x; x++) {
					if (!covered.empty() && covered[((size_t)(floor_div(z, C) - c0.z) * cn.y + (floor_div(y, C) - c0.y)) * cn.x + (floor_div(x, C) - c0.x)]) {
						continue;
					}
					uint8_t *texel = &row[wrap(x, size) * TEXEL_BYTES];
					MaterialId material = MAT_STONE;
					texel[0] = (uint8_t)(VoxelWorld::encode_texel(p_world.generate(x * s, y * s, z * s, octaves, accuracy, s, &material), p_level) + 128);
					render_bytes(material, texel + 1);
					texel[3] = 0;
				}
			}
		});
	}
	// Edited chunks over the generated texels.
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
		write_chunk(p_level, patch.chunk, patch.data.data(), patch.materials.data(), patch.side, patch.t0, patch.t1, r_texels);
	}
	r_slab.patches.clear();
	r_slab.patches.shrink_to_fit();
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
	// storage it makes.
	uint8_t *level_texels = level.texels.data();
	auto run = [this, level_texels, &p_world, p_level](Job *p_job, int p_threads) {
		uint8_t *target = level_texels;
		if (p_job->reset) {
			p_job->texels.assign((size_t)size * size * size * TEXEL_BYTES, 0);
			target = p_job->texels.data();
		}
		for (Slab &slab : p_job->slabs) {
			generate_slab(p_world, p_level, slab, target, p_threads, p_job->generated_blocks);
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
		finish_part_ms[3] = std::max(finish_part_ms[3], std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - started).count());
	}
}

std::vector<std::pair<std::string, double>> Clipmap::take_finish_times() {
	std::vector<std::pair<std::string, double>> out;
	static const char *const parts[4] = { "mark", "queue", "pending", "start" };
	for (int i = 0; i < 4; i++) {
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
	double part_ms[3] = {};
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
	if (job->reset) {
		level.texels.swap(job->texels);
		level.block_dirty.assign((size_t)get_blocks() * get_blocks() * get_blocks(), 1);
		level.fix_boxes.clear();
	}
	level.origin = job->origin;
	{
		const size_t count = (size_t)get_blocks() * get_blocks() * get_blocks();
		if (job->reset || level.block_generated.size() != count) {
			level.block_generated.assign(count, 0);
		}
		for (const Slab &slab : job->slabs) {
			for_each_block(slab.lo, slab.hi, [&](int p_block) { level.block_generated[p_block] = 0; });
		}
		for (int block : job->generated_blocks) {
			level.block_generated[block] = 1;
		}
	}
	const bool coarse = p_level > 0;
	for (const Slab &slab : job->slabs) {
		auto t = std::chrono::steady_clock::now();
		// (The worker wrote the edited chunks too: see take_patches().)
		mark_box(level, slab.lo, slab.hi, 1);
		part_ms[0] += since(t);
		t = std::chrono::steady_clock::now();
		if (coarse) {
			// Distances near edited chunks in the slab or just outside it
			// (the new texels don't know about those).
			const int s = level.scale, C = VoxelWorld::CHUNK, R = FIX_REACH;
			std::vector<Vector3i> edited;
			r_world.edited_chunks_in((slab.lo - Vector3i(R, R, R)) * s, (slab.hi + Vector3i(R + 1, R + 1, R + 1)) * s - Vector3i(1, 1, 1), edited);
			for (const Vector3i &c : edited) {
				Vector3i t0, t1;
				for (int a = 0; a < 3; a++) {
					t0[a] = -floor_div(-c[a] * C, s);
					t1[a] = floor_div(c[a] * C + C - 1, s);
				}
				queue_fix(level, t0, t1, 1);
			}
		}
		part_ms[1] += since(t);
	}
	const auto t = std::chrono::steady_clock::now();
	// Edits made while it ran, now over the whole new box.
	const int s = level.scale;
	const Vector3i last = level.origin + Vector3i(size - 1, size - 1, size - 1);
	for (const auto &edit : level.pending_edits) {
		for_each_repeat(r_world, edit.lo, edit.hi, level.origin, last, s, [&](const Vector3i &t0, const Vector3i &t1) {
			write_texels(level, p_level, r_world, t0, t1, coarse || edit.upload_finest);
			if (coarse) {
				queue_fix(level, t0, t1, 2);
			}
		});
	}
	level.pending_edits.clear();
	level.valid = true;
	part_ms[2] += since(t);
	for (int i = 0; i < 3; i++) {
		finish_part_ms[i] = std::max(finish_part_ms[i], part_ms[i]);
	}
	if (p_level < 16) {
		finish_level_ms[p_level] = std::max(finish_level_ms[p_level], since(started));
	}
}

int Clipmap::follow(VoxelWorld &r_world, const Vector3 &p_center, int p_threads, bool p_wait_first, bool p_wait) {
	frame++;
	int moved = 0;
	bool finished_one = false;
	for (int l = 0; l < (int)levels.size(); l++) {
		Level &level = levels[l];
		if (jobs[l]) {
			// Spread finishing over frames: at most one per call.
			if (!p_wait && (!jobs[l]->finished || finished_one)) {
				continue;
			}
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
