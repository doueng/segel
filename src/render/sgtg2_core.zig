//! Pure, zero-allocation SGTG v2 frame processing and LRU image-budget tracking.
//!
//! Separated from GLES/Wayland/socket edges (`sgtg2_pool.zig`) so unit tests,
//! fuzzers, and `virke` 0-allocation benchmarks (`zig build check-allocations`)
//! run cleanly without a display server.
const std = @import("std");
const sgtg2 = @import("sgtg2");
const limits = @import("../limits.zig");
const m = @import("sgtg2_core_malm.zig");

pub const BgRun = m.BgRun;

pub fn unpackRgba(rgba: u32) [4]f32 {
    return m.unpack_rgba(rgba);
}

/// Coalesce adjacent custom-background cells in one row into runs (zero alloc).
pub fn coalesceRowBg(row_cells: []const sgtg2.TermCell, out: []BgRun) usize {
    const len = m.coalesce_limit(row_cells.len);
    var n: usize = 0;
    var x: usize = 0;
    while (x < len) {
        const cell = row_cells[x];
        if ((cell.attrs & sgtg2.ATTR_BG_CUSTOM) == 0) {
            x += 1;
            continue;
        }
        const rgba = cell.bg_rgba;
        const x0: u16 = @intCast(x);
        x += 1;
        while (x < len and
            (row_cells[x].attrs & sgtg2.ATTR_BG_CUSTOM) != 0 and
            row_cells[x].bg_rgba == rgba)
        {
            x += 1;
        }
        if (n < out.len) {
            std.debug.assert(x0 < x and x <= len);
            out[n] = .{ .x0 = x0, .x1 = @intCast(x), .rgba = rgba };
            n += 1;
        }
    }
    std.debug.assert(n <= out.len);
    return n;
}

/// Pure LRU tracker for GPU image slots enforcing global 256-slot and 320 MiB caps.
/// Delegates all slot lookup, LRU victim selection, release, and capacity accounting
/// to Z3-verified `sgtg2_core.malm`; keeps mutable `evicted_out` slice glue in Zig.
pub const ImageBudget = struct {
    pub const Slot = m.Slot;

    slots: m.SlotArr = @splat(.{}),
    total_bytes: usize = 0,
    used_count: usize = 0,
    evictions: u64 = 0,

    fn loadStats(self: *const ImageBudget) m.BudgetStats {
        return .{
            .total_bytes = self.total_bytes,
            .used_count = self.used_count,
            .evictions = self.evictions,
        };
    }

    fn storeStats(self: *ImageBudget, st: m.BudgetStats) void {
        std.debug.assert(st.total_bytes <= limits.sgtg2_image_bytes_max);
        std.debug.assert(st.used_count <= limits.sgtg2_images_max);
        self.total_bytes = st.total_bytes;
        self.used_count = st.used_count;
        self.evictions = st.evictions;
    }

    pub fn find(self: *const ImageBudget, surface_id: u64, image_id: u32) ?usize {
        return m.find_slot(&self.slots, surface_id, image_id);
    }

    pub fn touch(self: *ImageBudget, idx: usize, frame_no: u64) void {
        m.touch_slot(&self.slots, idx, frame_no);
    }

    /// Pick the oldest LRU slot to evict (returns index, or null if empty).
    pub fn pickLruVictim(self: *const ImageBudget) ?usize {
        return m.pick_lru_victim(&self.slots);
    }

    pub fn releaseSlot(self: *ImageBudget, idx: usize) void {
        var st = self.loadStats();
        m.release_slot(&self.slots, &st, idx);
        self.storeStats(st);
    }

    /// Reserve a slot for (surface_id, image_id, bytes), recording evicted indices in `evicted_out`.
    pub fn acquire(
        self: *ImageBudget,
        surface_id: u64,
        image_id: u32,
        bytes: usize,
        frame_no: u64,
        evicted_out: []usize,
    ) ?struct { idx: usize, evicted_len: usize } {
        if (!m.bytes_allowed(bytes)) return null;
        var st = self.loadStats();
        var ev_len: usize = 0;

        // Replace existing image with same (surface_id, image_id) first
        if (m.find_slot(&self.slots, surface_id, image_id)) |existing| {
            m.release_slot(&self.slots, &st, existing);
            if (ev_len < evicted_out.len) {
                evicted_out[ev_len] = existing;
                ev_len += 1;
            }
        }

        // Evict LRU entries until byte cap and slot count have room
        while (m.needs_eviction(&st, bytes)) {
            const victim = m.evict_one(&self.slots, &st) orelse {
                self.storeStats(st);
                return null;
            };
            if (ev_len < evicted_out.len) {
                evicted_out[ev_len] = victim;
                ev_len += 1;
            }
        }

        const idx = m.claim_free_slot(&self.slots, &st, surface_id, image_id, bytes, frame_no) orelse {
            self.storeStats(st);
            return null;
        };
        std.debug.assert(idx < limits.sgtg2_images_max);
        std.debug.assert(ev_len <= evicted_out.len);
        self.storeStats(st);
        return .{ .idx = idx, .evicted_len = ev_len };
    }
};

/// Result of scanning and validating one SGTG v2 frame slot (zero allocation).
pub const FrameScanSummary = struct {
    valid: bool = false,
    frame_gen: u64 = 0,
    dirty_rows: u32 = 0,
    bg_runs: u32 = 0,
    valid_spans: u32 = 0,
    invalid_spans: u32 = 0,
    images: u32 = 0,
    rects: u32 = 0,
    tables: u32 = 0,
};

/// Perform a wait-free seqlock read + incremental row-dirty scan + span bounds audit
/// on `slab` with strictly zero heap allocations. Used by both unit tests and `virke`
/// `check-allocations` benchmarks.
pub fn scanFrameZeroAlloc(slab: *const sgtg2.Sgtg2Slab, prev_gen: u64) FrameScanSummary {
    const res = sgtg2.beginRead(slab) orelse return .{};
    const meta = res.meta;
    const slot = res.slot;
    std.debug.assert(res.slot_idx < sgtg2.SLOTS);
    std.debug.assert((res.seq & 1) == 0 and res.seq > 0);
    std.debug.assert(meta.rows <= sgtg2.MAX_ROWS and meta.span_count <= sgtg2.MAX_SPANS);
    std.debug.assert(@as(usize, meta.cols) * @as(usize, meta.rows) <= sgtg2.MAX_CELLS);

    const incremental = m.is_incremental_frame(prev_gen, meta.frame_gen, meta.flags, sgtg2.FLAG_FULL_DAMAGE);
    const cols: usize = meta.cols;
    const rows: usize = meta.rows;
    var runs_buf: [512]BgRun = undefined;

    var dirty_rows: u32 = 0;
    var bg_runs: u32 = 0;
    if (cols > 0) {
        for (0..rows) |y| {
            if (incremental and !meta.isRowDirty(y)) continue;
            const off = y * cols;
            if (off + cols > meta.cell_count or off + cols > sgtg2.MAX_CELLS) break;
            dirty_rows += 1;
            const nr = coalesceRowBg(slot.cells[off .. off + cols], &runs_buf);
            bg_runs += @intCast(nr);
        }
    }

    var valid_spans: u32 = 0;
    var invalid_spans: u32 = 0;
    for (slot.spans[0..meta.span_count]) |*sp| {
        if (sgtg2.spanText(slot, &meta, sp) != null) {
            valid_spans += 1;
        } else {
            invalid_spans += 1;
        }
    }

    if (!sgtg2.validateSeq(slab, res.slot_idx, res.seq)) {
        return .{};
    }

    return .{
        .valid = true,
        .frame_gen = meta.frame_gen,
        .dirty_rows = dirty_rows,
        .bg_runs = bg_runs,
        .valid_spans = valid_spans,
        .invalid_spans = invalid_spans,
        .images = meta.image_count,
        .rects = meta.rect_count,
        .tables = meta.table_count,
    };
}
