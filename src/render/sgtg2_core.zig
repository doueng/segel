//! Pure, zero-allocation SGTG v2 frame processing and LRU image-budget tracking.
//!
//! Separated from GLES/Wayland/socket edges (`sgtg2_pool.zig`) so unit tests,
//! fuzzers, and `virke` 0-allocation benchmarks (`zig build check-allocations`)
//! run cleanly without a display server.
const std = @import("std");
const sgtg2 = @import("sgtg2");
const limits = @import("../limits.zig");

pub const BgRun = struct {
    x0: u16,
    x1: u16,
    rgba: u32,
};

pub fn unpackRgba(rgba: u32) [4]f32 {
    return .{
        @as(f32, @floatFromInt((rgba >> 0) & 0xFF)) / 255.0,
        @as(f32, @floatFromInt((rgba >> 8) & 0xFF)) / 255.0,
        @as(f32, @floatFromInt((rgba >> 16) & 0xFF)) / 255.0,
        @as(f32, @floatFromInt((rgba >> 24) & 0xFF)) / 255.0,
    };
}

/// Coalesce adjacent custom-background cells in one row into runs (zero alloc).
pub fn coalesceRowBg(row_cells: []const sgtg2.TermCell, out: []BgRun) usize {
    const len = @min(row_cells.len, @as(usize, std.math.maxInt(u16)));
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
            out[n] = .{ .x0 = x0, .x1 = @intCast(x), .rgba = rgba };
            n += 1;
        }
    }
    return n;
}

/// Pure LRU tracker for GPU image slots enforcing global 256-slot and 320 MiB caps.
pub const ImageBudget = struct {
    pub const Slot = struct {
        used: bool = false,
        surface_id: u64 = 0,
        image_id: u32 = 0,
        bytes: usize = 0,
        last_used_frame: u64 = 0,
    };

    slots: [limits.sgtg2_images_max]Slot = @splat(.{}),
    total_bytes: usize = 0,
    used_count: usize = 0,
    evictions: u64 = 0,

    pub fn find(self: *const ImageBudget, surface_id: u64, image_id: u32) ?usize {
        for (self.slots, 0..) |s, i| {
            if (s.used and s.surface_id == surface_id and s.image_id == image_id) return i;
        }
        return null;
    }

    pub fn touch(self: *ImageBudget, idx: usize, frame_no: u64) void {
        if (idx < self.slots.len and self.slots[idx].used) {
            self.slots[idx].last_used_frame = frame_no;
        }
    }

    /// Pick the oldest LRU slot to evict (returns index, or null if empty).
    pub fn pickLruVictim(self: *const ImageBudget) ?usize {
        var victim: ?usize = null;
        var oldest: u64 = std.math.maxInt(u64);
        for (self.slots, 0..) |s, i| {
            if (!s.used) continue;
            if (s.last_used_frame <= oldest) {
                oldest = s.last_used_frame;
                victim = i;
            }
        }
        return victim;
    }

    pub fn releaseSlot(self: *ImageBudget, idx: usize) void {
        if (idx >= self.slots.len or !self.slots[idx].used) return;
        self.total_bytes -|= self.slots[idx].bytes;
        self.used_count -|= 1;
        self.slots[idx] = .{};
    }

    /// Reserve a slot for (surface_id, image_id, bytes), calling `on_evict` for any evicted indices.
    pub fn acquire(
        self: *ImageBudget,
        surface_id: u64,
        image_id: u32,
        bytes: usize,
        frame_no: u64,
        evicted_out: []usize,
    ) ?struct { idx: usize, evicted_len: usize } {
        if (bytes > limits.sgtg2_image_bytes_max) return null;
        var ev_len: usize = 0;

        // Replace existing image with same (surface_id, image_id) first
        if (self.find(surface_id, image_id)) |existing| {
            self.releaseSlot(existing);
            if (ev_len < evicted_out.len) {
                evicted_out[ev_len] = existing;
                ev_len += 1;
            }
        }

        // Evict LRU entries until byte cap and slot count have room
        while (self.total_bytes + bytes > limits.sgtg2_image_bytes_max or self.used_count >= limits.sgtg2_images_max) {
            const victim = self.pickLruVictim() orelse return null;
            self.releaseSlot(victim);
            self.evictions += 1;
            if (ev_len < evicted_out.len) {
                evicted_out[ev_len] = victim;
                ev_len += 1;
            }
        }

        for (&self.slots, 0..) |*s, i| {
            if (!s.used) {
                s.* = .{
                    .used = true,
                    .surface_id = surface_id,
                    .image_id = image_id,
                    .bytes = bytes,
                    .last_used_frame = frame_no,
                };
                self.total_bytes += bytes;
                self.used_count += 1;
                return .{ .idx = i, .evicted_len = ev_len };
            }
        }
        return null;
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

    const incremental = (prev_gen > 0 and prev_gen < std.math.maxInt(u64) and meta.frame_gen == prev_gen + 1 and (meta.flags & sgtg2.FLAG_FULL_DAMAGE) == 0);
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
