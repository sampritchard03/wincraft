#pragma once

#include "voxel_world.h"

#include <godot_cpp/variant/vector3.hpp>
#include <godot_cpp/variant/vector3i.hpp>

#include <algorithm>
#include <atomic>
#include <cstdint>
#include <memory>
#include <string>
#include <thread>
#include <utility>
#include <vector>

namespace godot {

// The copy of the density grid the raymarching shader reads: a few cubes of
// size^3 texels ("levels") centred on the camera. Level l has one texel every
// 2^l voxels, so each level covers twice the distance of the one before at half
// the detail, and the shader uses the finest level that reaches a point.
//
// Storage wraps around (toroidal): world texel w (= position / scale) lives at
// w mod size on each axis, and the shader samples with repeat wrapping. When a
// level moves, texels still inside it stay where they are and only the newly
// covered slabs are computed, on a worker thread.
//
// Here a texel is four bytes: R, the density at its point in 1/16 of the
// level's texel size (VoxelWorld::lod_texel) + 128; G and B, its material
// (render_bytes(): a texture layer, or a color); A, 1 if it came from an
// edited chunk's data. These are the raw values: the GPU copy (ClipGpu) is
// what changes them further. Changes mark the BLOCK^3 blocks of storage
// they touch (block_dirty), which go up whole; on coarse levels, edited
// ground also queues a distance fix there (fix_boxes), done on the GPU
// once the blocks it reads are up. The GPU works out the brick distances
// (rays' skipping through open air or rock) from what it holds.
class Clipmap {
public:
	static constexpr int BRICK = 8;
	// A level moves once the camera is this many texels from its centre. A
	// multiple of BLOCK, so blocks line up across moves.
	static constexpr int RECENTER = 16;
	static constexpr int TEXEL_BYTES = 4;
	// A texel's A when it is the generator's to work out on the GPU (see
	// set_gpu_generation()).
	static constexpr uint8_t GENERATE = 2;
	// Unedited ground generated on the GPU (ClipGpu::set_generator()): its
	// texels here are GENERATE (R 128, G and B 0), not worked out. Off, the
	// generator runs here (level 0 copies the chunks in memory instead).
	// Changing it rebuilds every level.
	void set_gpu_generation(bool p_on);
	bool is_gpu_generation() const { return gpu_generation; }
	// Blocks of storage marked for upload (see above).
	static constexpr int BLOCK = 16;
	int get_blocks() const { return size / BLOCK; } // a side, per level
	size_t block_index(const Vector3i &p_block) const { return ((size_t)p_block.z * get_blocks() + p_block.y) * get_blocks() + p_block.x; }
	// A coordinate wrapped into storage (0 .. p_size - 1).
	static int wrap_storage(int p_value, int p_size) { return wrap(p_value, p_size); }
	// A fix rewrites texels within this many of an edit (the clamp), and
	// reads FIX_MARGIN more round that.
	static constexpr int FIX_REACH = 8;
	static constexpr int FIX_MARGIN = 10; // ClipGpu::FIX_MARGIN
	static constexpr int FIX_SETTLE_FRAMES = 8;

	// The shader uses level l within this many texels of the camera (largest of
	// |dx|, |dy|, |dz|), which the level always covers: size / 2 - RECENTER -
	// margin. Passed to terrain_common.gdshaderinc as clip_reach.
	int reach() const { return size / 2 - RECENTER - 3; }

	struct Level {
		int scale = 1; // voxels per texel
		Vector3i origin; // first texel, in world texels (world position / scale)
		bool valid = false;
		std::vector<uint8_t> texels; // TEXEL_BYTES per texel (wrapped)
		// Per block (block_index()): changed since uploaded, 0 = no; 2 = by an
		// edit (goes up first: it's where the player is looking), 1 = by a move.
		std::vector<uint8_t> block_dirty;
		// Per block: every texel is GENERATE (nothing to send but that).
		std::vector<uint8_t> block_generated;
		// Coarse levels: distance fixes for the GPU to do (world texels, inclusive,
		// whole blocks). Kept apart unless one fix over both costs less than
		// two (see queue_fix()), so edits far apart don't make one fix of
		// everything between them.
		struct FixBox {
			Vector3i lo, hi;
			int64_t frame; // when last edited (follow()'s count)
		};
		std::vector<FixBox> fix_boxes;
		// Where the GPU copy is placed. After a move it stays at the old origin
		// until every changed block is uploaded (see SculptTerrain); meanwhile
		// the shader uses only where the old and new boxes overlap, whose
		// texels keep their storage slot.
		Vector3i published_origin;
		bool published = false;
		// Edits made while a move was running, to re-apply when it finishes
		// (voxel boxes; and whether level 0's blocks go up, see refresh()).
		struct PendingEdit {
			Vector3i lo, hi;
			bool upload_finest = true;
		};
		std::vector<PendingEdit> pending_edits;

		Vector3i world_origin() const { return origin * scale; }
	};

	~Clipmap() { cancel_jobs(); }
	// Discards all levels. p_size must be a multiple of BRICK.
	void configure(int p_size, int p_level_count);
	int get_size() const { return size; }
	int get_brick_count() const { return size / BRICK; }
	int get_level_count() const { return (int)levels.size(); }
	Level &level(int p_index) { return levels[p_index]; }
	const Level &level(int p_index) const { return levels[p_index]; }

	// Moves levels to keep p_center near their middle. The texels a move
	// brings into view are generated on a worker thread, and edited chunks are
	// filled in on this thread once it finishes; until then the level stays
	// where it was. Level 0 is built at once the first time if p_wait_first,
	// and with p_wait everything finishes before this returns. Returns a bit
	// mask of levels that moved during this call.
	int follow(VoxelWorld &r_world, const Vector3 &p_center, int p_threads, bool p_wait_first, bool p_wait);
	// Relabels everything by p_offset voxels (a multiple of the world's
	// size in x and z: the same place on the wrapping world) without
	// regenerating: storage slots don't change when p_offset is a multiple of
	// a level's extent (size * scale); a level for which it isn't is rebuilt.
	// Running moves carry on and are moved when they finish.
	void shift(VoxelWorld &r_world, const Vector3i &p_offset);
	// Waits for running work and discards it. Call before changing the world's
	// generator settings.
	void cancel_jobs();
	bool has_pending_jobs() const;
	// Re-reads the texels whose points lie in [p_min, p_max] after an edit
	// there. !p_upload_finest: level 0's GPU copy has the edit already (a
	// brush dab done there): its texels here are only brought up to date.
	void refresh(VoxelWorld &r_world, const Vector3i &p_min, const Vector3i &p_max, bool p_upload_finest = true);
	// Whether level p_level's GPU copy holds world texels [p_lo, p_hi]
	// (published there, and staying there through any move running).
	bool holds(int p_level, const Vector3i &p_lo, const Vector3i &p_hi) const;
	// Takes level p_level's fixes whose blocks (and those they read) are all
	// up and that weren't edited in the last FIX_SETTLE_FRAMES (a stroke
	// sends its blocks up raw again each frame, which would undo the fix),
	// nearest the camera first, while r_budget (texels read) lasts: each
	// the box written (world texels). p_settled_or_not: edited lately too.
	std::vector<std::pair<Vector3i, Vector3i>> take_ready_fixes(int p_level, int64_t &r_budget, bool p_settled_or_not = false);
	// The slowest finish_job() since the last take, per part ("mark",
	// "queue", "pending"), the slowest start_job() ("start") and per level
	// ("L0".."); then zeroed.
	std::vector<std::pair<std::string, double>> take_finish_times();

private:
	// An edited chunk's stored data (copied on the main thread when a move
	// starts), for the worker to write over the generated texels.
	struct Patch {
		Vector3i chunk, t0, t1; // the chunk; its texels inside the slab
		int side = 0; // points per axis of data
		std::vector<int8_t> data;
		std::vector<MaterialId> materials;
		// Level 0, a chunk not in memory: the worker reads its points from
		// the save (data holds its mip 1, 16^3, in case that fails), so a
		// move doesn't wait on the disk.
		bool from_save = false;
	};
	// World texels [lo, hi] a move brings into view. Block-aligned (levels
	// move in steps of RECENTER texels).
	struct Slab {
		Vector3i lo, hi;
		std::vector<Patch> patches; // the edited chunks in it (used up by the worker)
	};
	// A move of one level, generating on a worker thread.
	struct Job {
		Vector3i origin; // the level's origin once done
		Vector3i old_origin;
		bool reset = false; // the new box doesn't overlap the old one
		std::vector<Slab> slabs;
		std::vector<int> generated_blocks; // (worker) blocks of the slabs left all GENERATE
		// A reset builds a whole new level here; otherwise the worker writes the
		// slabs straight into the level's storage slots they replace, which
		// nothing else touches while it runs (see refresh()).
		std::vector<uint8_t> texels;
		// Texels shift() moved the world by while this ran (main thread only:
		// the worker's coordinates are applied with this once it's done).
		Vector3i shift;
		std::thread thread;
		std::atomic<bool> finished{ false };
	};

	int size = 128;
	bool gpu_generation = false;
	std::vector<Level> levels;
	std::vector<std::unique_ptr<Job>> jobs; // per level, or null
	double finish_part_ms[4] = {}; // see take_finish_times()
	int64_t frame = 0; // follow() calls
	double finish_level_ms[16] = {};

	void start_job(int p_level, const Vector3i &p_target, const VoxelWorld &p_world, bool p_wait, int p_threads);
	void finish_job(int p_level, VoxelWorld &r_world);
	// Worker side: generated texels of a slab into r_texels, the slab's
	// patches over them. Reads nothing the main thread changes.
	// r_generated (GPU generation): gets the slab's blocks no patch touches.
	void generate_slab(const VoxelWorld &p_world, int p_level, Slab &r_slab, uint8_t *r_texels, int p_threads, std::vector<int> &r_generated) const;
	// Main thread: copies the data of the edited chunks in a slab into its
	// patches (edits made while the worker runs are redone by finish_job()),
	// and without GPU generation, level 0's chunks in memory too (copying
	// them is far quicker than generating them again).
	void take_patches(Slab &r_slab, int p_level, const VoxelWorld &p_world) const;
	// Any thread: an edited chunk's data (points every C / side) into texels
	// [p_t0, p_t1] of r_texels.
	void write_chunk(int p_level, const Vector3i &p_chunk, const int8_t *p_data, const MaterialId *p_materials, int p_side, const Vector3i &p_t0, const Vector3i &p_t1, uint8_t *r_texels) const;
	// Main thread: re-reads world texels [p_min, p_max] (clipped to the level)
	// through VoxelWorld::lod_texel, which knows about edits.
	// p_mark: and marks their blocks for upload.
	void write_texels(Level &r_level, int p_level, VoxelWorld &r_world, const Vector3i &p_min, const Vector3i &p_max, bool p_mark = true);
	// Calls p_function(t0, t1) with the texel box of each repeat of the
	// (wrapping) world's voxel box [p_min, p_max] inside texels [p_lo, p_hi].
	template <typename F>
	void for_each_repeat(const VoxelWorld &p_world, const Vector3i &p_min, const Vector3i &p_max, const Vector3i &p_lo, const Vector3i &p_hi, int p_scale, F p_function) const;
	// Coarse levels: texels within FIX_REACH of world texels [p_min, p_max]
	// (whole blocks, inside the level) go up again raw and are queued for
	// the GPU's fix (ClipGpu::queue_fix()).
	void queue_fix(Level &r_level, const Vector3i &p_min, const Vector3i &p_max, uint8_t p_priority);
	// Marks the blocks holding world texels [p_lo, p_hi] for upload.
	void mark_box(Level &r_level, const Vector3i &p_lo, const Vector3i &p_hi, uint8_t p_priority);
	// Calls p_function(block index) for each block holding world texels [p_lo, p_hi].
	template <typename F>
	void for_each_block(const Vector3i &p_lo, const Vector3i &p_hi, F p_function) const;

	static int wrap(int p_value, int p_size) {
		const int m = p_value % p_size;
		return m < 0 ? m + p_size : m;
	}
	size_t texel_index(const Vector3i &p_world_texel) const {
		return ((size_t)wrap(p_world_texel.z, size) * size + wrap(p_world_texel.y, size)) * size + wrap(p_world_texel.x, size);
	}
};

} // namespace godot
