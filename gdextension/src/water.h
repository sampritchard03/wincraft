#pragma once

#include "voxel_world.h"

#include <godot_cpp/classes/rendering_device.hpp>
#include <godot_cpp/classes/shader_material.hpp>
#include <godot_cpp/classes/texture3drd.hpp>
#include <godot_cpp/variant/dictionary.hpp>
#include <godot_cpp/variant/packed_vector3_array.hpp>
#include <godot_cpp/variant/rid.hpp>

#include <chrono>
#include <cstdint>
#include <deque>
#include <unordered_map>
#include <vector>

namespace godot {

// Water that can fill whole seas and lakes: most of it is still, and still
// water needs no simulation at all.
//
// Bodies. A lake (or the sea) is one record: a flat surface height and the
// region of air it may fill, found by a flood fill when an edit opens one up.
// Each air point is tagged with the body whose region it is in (a byte per
// point, kept only in "tracked" chunks: the ones edits, fills and flowing
// water have touched). A point is under water when it is air, in a body's
// region and below that body's level. So filling a basin is raising one
// number, however big it is.
//
// The sea is the generator's (terrain worlds, sea_level): open air below
// sea level with open sky above. Untracked chunks keep that rule as the
// renderer always had it; a chunk becomes tracked (classified by that same
// rule, from the ground as it is just before the edit) before anything
// changes it, so a pit dug below sea level away from the sea stays dry.
//
// When an edit opens dry air next to a body's region, the dry air connected
// to it below the body's highest level (its cap: the sea's level, or the
// level of the body it was filled from) is flood filled. A small region
// joins the body at once; a big one becomes a body of its own, empty, linked
// to the first through the points where they touch (its "portal"), and
// water moves through each link from the higher body to the lower, a little
// faster the deeper the drop, until the two are level and merge. Bodies at
// different levels touching only shows as a step in the water; a stream of
// flowing water at the portal (below) covers it while one fills.
//
// Flowing water. Water that isn't in a body (poured, or falling through a
// portal) is simulated per point like falling-sand games' water: an amount
// 0..1, which falls when it can and otherwise spreads to lower neighbours.
// Only points that changed lately are visited (the rest sleep), and water
// reaching a body's water joins it.
//
// Drawing. The GPU gets every tracked chunk's tags (terrain.gdshader reads
// them, see water_view()): a 3D table over the whole world, a 16-bit entry a
// chunk (0 untracked, under 256 one tag for the whole chunk, else 256 + a
// page), and an atlas of 32^3 pages of bytes for chunks that need one (where
// the tags differ, and wherever water flows; the table is R16 float, whose
// whole numbers are exact up to 2048: an RG8 one came back swizzled). Chunks a body fills alike are
// one entry, not a page: a lake's chunks are mostly that.
class Water {
public:
	static constexpr int C = VoxelWorld::CHUNK;
	static constexpr int POINTS = VoxelWorld::CHUNK_POINTS;
	// Tags (a point's, and what the GPU gets).
	static constexpr uint8_t TAG_UNTRACKED = 0; // (GPU only) the sea's open-sky rule
	static constexpr uint8_t TAG_DRY = 1;
	static constexpr uint8_t TAG_SEA = 2;
	static constexpr int FIRST_BODY = 3;
	static constexpr int MAX_TAGS = 64; // bodies: FIRST_BODY .. MAX_TAGS - 1
	static constexpr uint8_t TAG_PENDING = 254; // being flood filled
	static constexpr uint8_t FLOW_BASE = 64; // (GPU) flowing water: FLOW_BASE + amount * FLOW_SCALE (at most 254)
	static constexpr int FLOW_SCALE = 190;
	static constexpr int MAX_DRAWN_BODIES = 16; // terrain.gdshader
	static constexpr int MAX_DRAWN_FLOWS = 8;
	static constexpr int ATLAS_PAGES = 8; // pages per side of the atlas (512 pages, 16 MB)

	~Water() { release_gpu(); }
	// After the world is opened (or reopened); forgets all water.
	void open(VoxelWorld *p_world);
	void close();
	bool is_open() const { return world != nullptr; }
	// Before an edit of points [p_min, p_max] (or a chunk): their chunks are
	// tracked from the ground as it is now.
	void before_edit(const Vector3i &p_min, const Vector3i &p_max);
	void before_edit_chunk(const Vector3i &p_chunk);
	// After it: water flows into what it opened, out of what it filled.
	void after_edit(const Vector3i &p_min, const Vector3i &p_max);
	// Fills the air within p_radius of p_center with water; how many points.
	int pour(const Vector3 &p_center, float p_radius);
	// The simulation, once a frame (a few milliseconds at most).
	void update(double p_delta);
	// Surface height of the water at a point, or -inf if it's dry there.
	float water_level_at(const Vector3 &p_position);

	// GPU (RenderingDevice): textures, and uploading what changed.
	bool init_gpu();
	void release_gpu();
	void upload();
	// Sends the textures (p_all) and this frame's levels and boxes to the
	// terrain material.
	void bind(const Ref<ShaderMaterial> &p_material, const Vector3 &p_camera, bool p_all);
	Dictionary get_stats();

private:
	struct WChunk {
		std::vector<uint8_t> tag; // POINTS
		// A bit per point: solid (as the world was when tracked, kept up by
		// after_edit()), so packing for the GPU needn't load the chunk.
		std::vector<uint64_t> solid;
		bool is_solid(int i) const { return (solid[i >> 6] >> (i & 63)) & 1; }
		void set_solid(int i, bool p_on) {
			if (p_on) {
				solid[i >> 6] |= 1ull << (i & 63);
			} else {
				solid[i >> 6] &= ~(1ull << (i & 63));
			}
		}
		int page = -1; // in the atlas, or -1
		uint16_t entry = 0; // what the GPU's table holds for it
		bool dirty = false; // listed in dirty_list
	};
	// A body's region per height: how many points at each y (from y0).
	struct Body {
		bool used = false;
		// A body merged into another (used false): its tag stays on chunks
		// whose new tags aren't up on the GPU yet, so it's drawn at that
		// one's level meanwhile (-1: none).
		int alias = -1;
		double volume = 0.0; // points of water
		float level = 0.0f; // surface
		float cap = 0.0f; // the region was found below this: the most it can rise to
		int y0 = 0;
		std::vector<int32_t> rows;
		int64_t cells = 0;
		Vector3i lo, hi; // the region's box (a frame of the caller's, unwrapped)
		void add(int p_y, int p_count);
		float level_for(double p_volume) const;
		double volume_below(float p_level) const;
		int64_t row(int p_y) const { return p_y >= y0 && p_y < y0 + (int)rows.size() ? rows[p_y - y0] : 0; }
		void grow_box(const Vector3i &p) {
			if (cells == 0 && rows.empty()) {
				lo = hi = p;
			} else {
				lo = lo.min(p);
				hi = hi.max(p);
			}
		}
	};
	// Two bodies whose regions touch: water moves from the higher to the
	// lower (the portal: points of b's region next to a's, as found).
	struct Link {
		int a = 0, b = 0;
		std::vector<Vector3i> portal;
		int portal_min = 0; // lowest portal point
		bool flowing = false; // into b, this frame (for the waterfall)
		float rate = 0.0f; // points a second, last frame
	};
	// A flood fill, a frame's worth at a time.
	struct Fill {
		int source = 0;
		float cap = 0.0f;
		bool started = false;
		std::vector<Vector3i> seeds;
		std::vector<Vector3i> queue; // also every point found
		size_t head = 0;
		std::unordered_map<int, std::vector<Vector3i>> contacts; // tag -> region points next to it
		Vector3i origin; // the first seed (a fill keeps within MAX_FILL_REACH of it)
		Body region; // its points per height, and box, as found
		int target = -1; // once found: the tag its points get (a slice a frame)
		size_t tagged = 0;
		bool overflow = false;
	};
	struct FlowChunk {
		std::vector<float> amount; // POINTS
		std::vector<uint8_t> queued; // in next_active
		int wet = 0;
		Vector3i box_lo, box_hi; // the drawn points' box (local), as last packed
	};

	VoxelWorld *world = nullptr;
	bool has_sea = false;
	float sea_level = 0.0f;
	int world_size = 0, y_min = 0, y_max = 0;
	Vector3i table_size; // chunks per axis
	int chunk_y0 = 0; // the first chunk layer's y

	std::unordered_map<Vector3i, WChunk, Vector3iHash> chunks; // tracked, by wrapped chunk
	std::vector<Vector3i> dirty_list; // chunks whose GPU copy is out of date
	Body bodies[MAX_TAGS];
	std::vector<Link> links;
	std::deque<Fill> fills;
	// Points still tagged with a merged body, to retag (a few chunks a frame).
	struct Retag {
		int from = 0, to = 0;
		std::vector<Vector3i> chunks;
		size_t next = 0;
	};
	std::deque<Retag> retags;
	void run_retags(std::chrono::steady_clock::time_point p_deadline);
	std::unordered_map<Vector3i, FlowChunk, Vector3iHash> flow;
	std::vector<Vector3i> active, next_active; // flowing points (wrapped), this tick's and the next's
	double tick_time = 0.0;
	int64_t flow_cells = 0; // points holding flowing water

	// Timing (get_stats()): the slowest since the last take.
	double update_ms_max = 0.0, upload_ms_max = 0.0, fill_ms_max = 0.0, flow_ms_max = 0.0, finish_ms_max = 0.0, track_ms_max = 0.0;
	double track_ms_frame = 0.0; // tracking chunks, this frame
	int64_t filled_total = 0, pages_uploaded = 0;
	bool warned_pages = false;

	Vector3i key_of(const Vector3i &p) const {
		return Vector3i((p.x >> 5) & (table_size.x - 1), p.y >> 5, (p.z >> 5) & (table_size.z - 1));
	}
	static int local_of(const Vector3i &p) { return ((p.z & 31) * C + (p.y & 31)) * C + (p.x & 31); }
	Vector3i wrap(const Vector3i &p) const { return Vector3i(p.x & (world_size - 1), p.y, p.z & (world_size - 1)); }
	bool in_world_y(int y) const { return y >= y_min && y < y_max; }
	// A tag as it stands: a merged body's is the one it went into (points
	// keep the old tag until retagged, a few chunks a frame).
	int resolve(int t) const {
		for (int k = 0; k < MAX_TAGS && t >= FIRST_BODY && t < MAX_TAGS && !bodies[t].used && bodies[t].alias >= 0; k++) {
			t = bodies[t].alias;
		}
		return t;
	}
	bool is_body(int t) const {
		t = resolve(t);
		return t >= FIRST_BODY && t < MAX_TAGS && bodies[t].used;
	}
	bool is_water_tag(int t) const { return (resolve(t) == TAG_SEA && has_sea) || is_body(t); }
	float level_of(int t) const {
		t = resolve(t);
		return t == TAG_SEA ? sea_level : bodies[t].level;
	}
	float cap_of(int t) const {
		t = resolve(t);
		return t == TAG_SEA ? sea_level : bodies[t].cap;
	}
	// Whether a point tagged t at height y is under its body's water.
	bool wet(int t, int y) const { return is_water_tag(t) && (float)y - 0.5f < level_of(t); }

	WChunk &track(const Vector3i &p_key);
	// Per chunk column (x, z: wrapped chunk coordinates, y 0): the height of
	// the topmost solid point of each of its 32 x 32 columns (INT16_MIN if
	// none), worked out once (edits there forget it), a chunk at a time
	// from the top: loading one can take milliseconds.
	struct Sky {
		std::vector<int16_t> tops;
		int next = INT32_MAX; // the next chunk down to look at (below chunk_y0: done)
		int left = C * C; // columns without their top yet
	};
	std::unordered_map<Vector3i, Sky, Vector3iHash> sky_cache;
	// Works on p_key's column until it's done (true) or, about to load a
	// chunk, the deadline has passed (false).
	bool sky_step(const Vector3i &p_key, std::chrono::steady_clock::time_point p_deadline);
	const std::vector<int16_t> &sky_tops(const Vector3i &p_key);
	void mark_dirty(const Vector3i &p_key);
	uint8_t tag_at(const Vector3i &p); // (tracks)
	int8_t density_at(const Vector3i &p) const;

	// Bodies.
	int new_body();
	void add_link(int p_a, int p_b, const std::vector<Vector3i> &p_portal);
	void merge(int p_into, int p_from);
	void run_fills(std::chrono::steady_clock::time_point p_deadline);
	void finish_fill(Fill &r_fill);
	void print_verbose_overflow(size_t p_points);
	void run_links(double p_delta);

	// Flowing water.
	FlowChunk *flow_chunk(const Vector3i &p_wrapped, bool p_create);
	float flow_get(const Vector3i &p_wrapped);
	void flow_add(const Vector3i &p_wrapped, float p_amount);
	void wake(const Vector3i &p_wrapped);
	void wake_around(const Vector3i &p_wrapped);
	void flow_tick(std::chrono::steady_clock::time_point p_deadline);
	// Water into a body (or the sea, which takes any amount).
	void absorb(int p_tag, float p_amount) {
		p_tag = resolve(p_tag);
		if (p_tag != TAG_SEA && is_body(p_tag)) {
			Body &b = bodies[p_tag];
			b.volume += p_amount;
			b.level = b.level_for(b.volume);
		}
	}

	// GPU.
	RenderingDevice *rd = nullptr;
	RID table_rid, atlas_rid, shader, shader_extra, pipelines[2], entry_buffer, page_buffer, origin_buffer, uniform_set;
	int entry_capacity = 0, page_capacity = 0, origin_capacity = 0;
	Ref<Texture3DRD> table_texture, atlas_texture;
	std::vector<int> free_pages;
	bool grow(RID &r_rid, int &r_capacity, int64_t p_bytes);
	// The bytes the GPU gets for a chunk: returns the one tag they all
	// amount to, or -1 (then r_bytes holds them; r_dominant: the tag most
	// of them have, for when there's no page to spare).
	int pack(const Vector3i &p_key, WChunk &r_chunk, std::vector<uint8_t> &r_bytes, int &r_dominant);
	void flow_boxes(const Vector3 &p_camera, std::vector<std::pair<Vector3, Vector3>> &r_boxes);
	Vector3 nearest_repeat(const Vector3 &p_lo, const Vector3 &p_hi, const Vector3 &p_camera) const;
};

} // namespace godot
