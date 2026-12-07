#pragma once

#include <godot_cpp/classes/rendering_device.hpp>
#include <godot_cpp/classes/texture2d_array_rd.hpp>
#include <godot_cpp/classes/texture3drd.hpp>
#include <godot_cpp/variant/callable.hpp>
#include <godot_cpp/variant/rid.hpp>
#include <godot_cpp/variant/vector3.hpp>
#include <godot_cpp/variant/vector3i.hpp>

#include <cstdint>
#include <vector>

namespace godot {

// The clipmap on the GPU, and the work done there.
//
// Each level is a SIZE^3 3D texture of its storage (texel w of the level at
// w mod size, as Clipmap keeps it), RGBA8: R the density + 128 (in 1/16 of
// the level's texel), G and B the material (render_bytes()), A 1 where the
// texel came from an edited chunk's data. The terrain shaders sample it
// with wrapping and trilinear filtering. Once a frame (flush()), one compute
// list:
//   1. writes the BLOCK^3 blocks of storage the CPU changed;
//   2. coarse levels: works the distances out again near edits (queue_fix());
//   3. brush dabs on level 0 (queue_dab(), clip_brush.cpp);
//   4. finds which bricks of the blocks written hold surface, and from that
//      each changed level's brick distances (one texture for all levels,
//      get_bricks(): layer l * bricks + z is slice z of level l's).
// Bricks are worked out from what the GPU holds, so they always match it.
class VoxelWorld;

class ClipGpu {
public:
	static constexpr int BLOCK = 16; // Clipmap::BLOCK
	static constexpr int BLOCK_TEXELS = BLOCK * BLOCK * BLOCK;
	static constexpr int BRICK = 8; // Clipmap::BRICK
	// Brick distances stop here ("this far or more").
	static constexpr int MAX_BRICK_DISTANCE = 8;
	// A fix reads this many texels round what it writes: the clamp (~8
	// texels) and one more for the crossings next to it, rounded up.
	static constexpr int FIX_MARGIN = 10;

	~ClipGpu() { release(); }
	// Makes p_levels textures of p_size^3 (and the shader), freeing any
	// before. False if there's no RenderingDevice (not the Mobile or
	// Forward+ renderer).
	bool init(int p_size, int p_levels);
	void release();
	bool is_ready() const { return rd != nullptr && !textures.empty(); }
	Ref<Texture3DRD> get_texture(int p_level) const { return p_level < (int)textures.size() ? textures[p_level] : Ref<Texture3DRD>(); }
	Ref<Texture2DArrayRD> get_bricks() const { return bricks; }

	// Queues blocks of level p_level for this frame's write: their storage
	// block coordinates, and BLOCK_TEXELS packed texels each (x fastest,
	// then y, z; each R | G << 8 | B << 16 | A << 24). A texel whose A is
	// GENERATE is the generator's (unedited ground): the GPU works it out
	// (see set_generator()); p_generate: per block, whether any is.
	// p_origin: the level's origin (world texels) as they were taken.
	void queue_blocks(int p_level, const std::vector<Vector3i> &p_blocks, const std::vector<uint32_t> &p_texels, const std::vector<uint8_t> &p_generate, const Vector3i &p_origin);
	// Blocks all of whose texels are the generator's: nothing to send.
	void queue_generated(int p_level, const std::vector<Vector3i> &p_blocks, const Vector3i &p_origin);
	static constexpr uint8_t GENERATE = 2; // Clipmap::GENERATE
	// The generator the GPU copies (VoxelWorld::generate(): islands or
	// terrain, and the features), or none: then every texel must be sent.
	// False if its shaders didn't compile.
	bool set_generator(const VoxelWorld *p_world);
	bool can_generate() const { return generator != nullptr; }
	// Queues a distance fix of level p_level (1 and up) for this frame:
	// world texels [p_lo, p_hi] (whole blocks) are written, reading those
	// round them within p_read_lo .. p_read_hi (the level's box, at most
	// FIX_MARGIN beyond). p_saturated: what "at least DENSITY_CLAMP
	// voxels" reads as at this level (VoxelWorld::encode_texel()).
	//
	// Each texel gets the distance (along a 26-neighbour path, a little
	// short of the straight line) to the nearest crossing of the surface,
	// where that is clearly less than it says. An edited chunk's "at
	// least" values (A set, |density| >= saturated) get that distance
	// outright: an edited chunk's mips stop at DENSITY_CLAMP voxels, a
	// fraction of these levels' texels, and rays over sculpted ground far
	// off crept along in short steps (and no brick there could be skipped).
	void queue_fix(int p_level, const Vector3i &p_lo, const Vector3i &p_hi, const Vector3i &p_read_lo, const Vector3i &p_read_hi, int p_saturated);
	// Where level p_level's first brick is in storage (bricks don't count
	// across the level's edges), for the brick distances.
	void set_first_brick(int p_level, const Vector3i &p_storage_brick);
	// Does this frame's work (see above).
	void flush();

	// --- Generation (clip_generate.cpp) ---
	// Per block to generate (queued, or a queued block with texels to
	// generate): the level, its storage block and first world texel.
	struct GenBlock {
		int level;
		Vector3i block, world;
		bool mixed; // some texels are sent (only those marked are generated)
	};

	// --- Brush dabs (clip_brush.cpp) ---
	// A dab of SculptTerrain::apply_brush() done on level 0's GPU copy, the
	// same as the CPU does it (its comments say why), for the CPU to take
	// in afterwards (read_results()). Its boxes must lie in level 0.
	static constexpr int MAX_DAB_SIDE = 256; // points a dab's read box may have a side
	struct Dab {
		int mode = 0; // SculptTerrain::BrushMode
		Vector3 center;
		float radius = 0.0f, strength = 0.0f;
		int material = -1; // render_bytes() of what it builds / lays, G | B << 8; -1 none
		Vector3i lo, hi; // the points it may change (world voxels)
		Vector3i read_lo, read_hi; // and those it reads (round them)
		int falloff = 0, shape = 0, flatten_mode = 0; // BrushOptions
		float blend = 0.0f, layer = 0.0f, clay_depth = 0.0f, pinch_k = 0.0f;
		Vector3 plane_point, plane_normal, surface_normal, stroke_direction;
		Vector3i clone_shift;
		int spread = 1; // Smooth: averages with the points this far away
		bool redistance = true;
		// BrushOptions: 1 shape_with_material (the shaping brushes lay
		// `material` where they raise), 2 keep_materials (laid only on air).
		int lay_flags = 0;
	};
	// A new stroke: each point's value as the stroke found it (Layer) is
	// taken afresh, and its exact values are forgotten.
	void begin_stroke();
	// False if it can't be done here (the brush's shaders didn't compile).
	bool queue_dab(const Dab &p_dab);
	// After flush(): what its dabs left in their boxes, p_callback(bytes)
	// once the GPU has it (a few frames on). Per dab in order, its box's
	// points (x fastest, then y, z): R | G << 8 | B << 16 (as level 0 holds
	// them) | 1 << 24 where it changed the point. Returns the buffer they're
	// read from (free_results() once taken), invalid if flush() ran none.
	RID read_results(const Callable &p_callback);
	// The same at once, waiting for the GPU.
	PackedByteArray read_results_now(const RID &p_results);
	void free_results(const RID &p_results);

private:
	struct Fix {
		int level;
		Vector3i lo, hi, read_lo, read_hi;
		int saturated;
	};
	RenderingDevice *rd = nullptr;
	// D3D12: the shaders read the levels through their storage images, not
	// samplers (a texture can't be both in one pass there; on Vulkan the
	// sampler is faster on some GPUs: Haswell reads RGBA8 images in software).
	bool read_image = false;
	String read_define() const { return read_image ? String("#define READ_IMAGE\n") : String(); }
	int size = 0, levels = 0, brick_count = 0;
	std::vector<RID> texture_rids;
	std::vector<Ref<Texture3DRD>> textures;
	RID brick_rid;
	Ref<Texture2DArrayRD> bricks;
	RID shaders[6], pipelines[6], sampler; // per mode (clip_gpu.cpp)
	// Buffers (grown as needed) and each level's uniform set on them all.
	RID origin_buffer, texel_buffer, dist_buffers[2], touched_buffer, surface_buffer, chebyshev_buffers[2];
	int origin_capacity = 0, texel_capacity = 0, dist_capacity = 0, touched_capacity = 0;
	std::vector<RID> uniform_sets;
	bool sets_stale = true;
	// Makes p_rid at least p_bytes (contents lost); whether it was remade.
	bool grow(RID &r_rid, int &r_capacity, int64_t p_bytes);
	void make_sets();
	// p_threads items (passed to the shader), 128 a workgroup or p_groups.
	void dispatch(int64_t p_list, int p_level, int p_mode, int64_t p_threads, const int32_t *p_params);
	void dispatch_groups(int64_t p_list, int p_level, int p_mode, int64_t p_threads, int64_t p_groups, const int32_t *p_params);

	std::vector<std::vector<Vector3i>> queued_blocks; // per level
	std::vector<std::vector<uint32_t>> queued_texels; // per level
	std::vector<Fix> fixes;
	std::vector<Vector3i> first_bricks;

	// Generation (clip_generate.cpp).
	const VoxelWorld *generator = nullptr;
	uint32_t generator_version = ~0u; // the world's settings_version its tables are from
	RID gen_shaders[2], gen_pipelines[2], gen_set;
	RID gen_settings_buffer, gen_block_buffer, gen_cell_buffer, gen_column_buffer, gen_instance_buffer, gen_list_buffer, gen_shape_buffer, gen_density_buffer, gen_material_buffer;
	int gen_block_capacity = 0, gen_cell_capacity = 0, gen_column_capacity = 0, gen_instance_capacity = 0, gen_list_capacity = 0, gen_shape_capacity = 0, gen_density_capacity = 0, gen_material_capacity = 0;
	RID gen_owner_buffer;
	int gen_owner_capacity = 0;
	std::vector<int32_t> gen_column_owners; // this flush's column sets (a block each)
	bool gen_set_stale = true;
	std::vector<GenBlock> gen_blocks; // queued this frame
	Vector3i block_world(const Vector3i &p_block, const Vector3i &p_origin) const; // a storage block's first world texel
	bool init_generator();
	void release_generator();
	// Uploads what the queued blocks' generation needs (before the compute
	// list); false if there's none.
	bool prepare_generation();
	void run_generation(int64_t p_list);

	// Brush dabs (clip_brush.cpp).
	RID brush_shaders[8], brush_pipelines[8];
	// R32UI, level 0's size: per texel, the stroke's exact value (low 16
	// bits, in 1/2048 voxel) and its R as the stroke found it (bits 16..23).
	RID stroke_rid;
	RID stroke_material_rid; // R16: each point's material as the stroke found it (a grab moves those)
	RID dab_buffer, snap_buffer, result_buffer, brush_buffers[7];
	int dab_capacity = 0, snap_capacity = 0, result_capacity = 0, brush_capacity = 0;
	RID brush_set;
	bool brush_set_stale = true;
	std::vector<Dab> dabs;
	std::vector<std::vector<Vector3i>> dab_snaps; // per queued dab: the storage blocks it takes the stroke's start of first
	std::vector<uint32_t> snap_serial; // per level 0 storage block: the stroke whose start it holds
	uint32_t stroke_serial = 1;
	uint32_t dab_serial = 0;
	int64_t flushed_result_bytes = 0; // by the last flush()
	bool init_brush(); // the shaders
	bool make_stroke_texture(); // (at the first dab: 4 bytes a texel of level 0)
	void release_brush();
	// Level 0's blocks written: their stroke starts are taken again.
	void forget_snaps(const std::vector<Vector3i> &p_blocks);
	// Uploads the queued dabs (before the compute list), adding the level 0
	// blocks they may write to r_touched (r_seen: per block, listed).
	void prepare_dabs(std::vector<Vector3i> &r_touched, std::vector<uint8_t> &r_seen);
	// Runs them in p_list (after the blocks and fixes, before the bricks).
	void run_dabs(int64_t p_list);
};

} // namespace godot
