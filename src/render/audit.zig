//! Compositor-internal frame-audit oracle (SEGEL_FRAME_AUDIT=1 / set-frame-audit!).
//!
//! Runs zero-allocation invariant and pixel checks inside segel on every
//! presented frame when enabled:
//!   - `ui_desync_frames`: UI tab bar disagrees with committed active_wins
//!   - `blank_pane_frames`: a newly mapped or resumed terminal pane rendered as a
//!     solid uniform blank rectangle (0 interior pixel variance)
//!   - `hole_frames`: closing a tiled window exposed an uncovered wallpaper hole
//!     instead of gliding neighbors over a close-ghost snapshot
//!   - `reversal_frames`: committed layout bounced A -> B -> A within 250 ms
//!   - `grid_frames`: window draws rendered via the SGTG v1 AGX GPU cell-grid path
const std = @import("std");
const sys = @import("sys");
const scene_mod = @import("scene.zig");
const core = @import("audit_core_malm.zig");

pub const MAX_TRACKED_WINS = core.MAX_TRACKED_WINS;

pub const FrameAudit = struct {
    enabled: bool = false,
    frames_audited: u64 = 0,
    ui_desync_frames: u64 = 0,
    tab_leak_frames: u64 = 0,
    blank_pane_frames: u64 = 0,
    hole_frames: u64 = 0,
    reversal_frames: u64 = 0,
    grid_frames: u64 = 0,
    sgtg2_frames: u64 = 0,
    sgtg_invalid_frames: u64 = 0,
    base_mismatch_frames: u64 = 0,
    base_gap_frames: u64 = 0,

    // Previous frame visible window tracking (for newly-appeared / resumed detection & hole check)
    tracked: core.TrackedWins = .{},
    prev_tiled_area: i64 = 0,
    prev_tiled_count: usize = 0,

    // Recent distinct layout signatures for A -> B -> A reversal detection
    sig_history: core.SigHistory = .{},

    pub fn init(self: *FrameAudit) void {
        self.* = .{};
        if (sys.getenv("SEGEL_FRAME_AUDIT")) |v| {
            self.enabled = std.mem.eql(u8, v, "1");
        }
    }

    pub fn reset(self: *FrameAudit, cur_mismatch: u64, cur_gap: u64) void {
        const en = self.enabled;
        self.* = .{
            .enabled = en,
            .base_mismatch_frames = cur_mismatch,
            .base_gap_frames = cur_gap,
        };
    }

    /// Pure-logic layout invariants checked on every committed frame (both GLES and Pixman).
    pub fn recordSceneFrame(
        self: *FrameAudit,
        scene: *const scene_mod.Scene,
        ghost_area: i64,
        logical_w: i32,
        logical_h: i32,
        now_ms: i64,
    ) void {
        if (!self.enabled) return;
        self.frames_audited += 1;

        // 1. UI / layout synchronization check: when UI motion has settled and no
        //    layout barrier is in flight, every active sliding tab indicator must
        //    align with a pill whose win_id is in active_wins.
        if (!scene.has_pending and !scene.ui_motion.active() and scene.active_len > 0) {
            for (scene.ui_tree.quads[0..scene.ui_tree.quads_len]) |ind| {
                if (ind.anim_id == 0 or ind.anim_id >= 100 or ind.opacity < 0.95) continue;
                const ind_cx = ind.x + ind.w * 0.5;
                var best_win: u64 = 0;
                var best_dist: f32 = 4.0;
                for (scene.ui_tree.quads[0..scene.ui_tree.quads_len]) |pill| {
                    if (pill.anim_id < 100 or pill.opacity < 0.95) continue;
                    const pill_cx = pill.x + pill.w * 0.5;
                    const d = @abs(pill_cx - ind_cx);
                    if (d < best_dist) {
                        best_dist = d;
                        best_win = pill.anim_id - 100;
                    }
                }
                if (best_win != 0 and !containsId(scene.active_wins[0..scene.active_len], best_win)) {
                    self.ui_desync_frames += 1;
                    break;
                }
            }
        }

        // 1b. Tab-indicator containment check: on EVERY frame (including mid-spring),
        //     every sliding tab indicator must stay horizontally within its bar's pill groups
        //     (uses `groups` rather than `quads` because the active pill itself is transparent).
        for (scene.ui_tree.quads[0..scene.ui_tree.quads_len]) |ind| {
            if (ind.anim_id == 0 or ind.anim_id >= 100 or ind.opacity <= 0.05) continue;
            var min_x: f32 = 1e9;
            var max_x: f32 = -1e9;
            var found_pill = false;
            for (scene.ui_tree.groups[0..scene.ui_tree.groups_len]) |g| {
                if (g.id < 100) continue;
                if (@abs(g.y - ind.y) >= 2.0) continue;
                min_x = @min(min_x, g.x);
                max_x = @max(max_x, g.x + g.w);
                found_pill = true;
            }
            if (found_pill and (ind.x < min_x - 0.5 or ind.x + ind.w > max_x + 0.5)) {
                self.tab_leak_frames += 1;
                break;
            }
        }

        // 2. Wallpaper hole check: when a tiled window disappears while tiled
        //    neighbors remain, total covered area (active tiled windows + active
        //    close/fade ghosts) must not abruptly drop by > 15% of output area.
        var cur_tiled_count: usize = 0;
        var cur_tiled_area: i64 = 0;
        for (scene.active_wins[0..scene.active_len]) |pw| {
            if (pw.floating) continue;
            cur_tiled_count += 1;
            const r = if (pw.draw.w > 0 and pw.draw.h > 0) pw.draw else pw.slot();
            cur_tiled_area += @as(i64, @intFromFloat(@max(r.w, 0.0))) * @as(i64, @intFromFloat(@max(r.h, 0.0)));
        }
        if (core.is_wallpaper_hole(
            self.prev_tiled_count,
            self.prev_tiled_area,
            cur_tiled_count,
            cur_tiled_area,
            ghost_area,
            logical_w,
            logical_h,
        )) {
            self.hole_frames += 1;
        }
        self.prev_tiled_count = cur_tiled_count;
        self.prev_tiled_area = cur_tiled_area;

        // 3. Reversal check (A -> B -> A within 250 ms where B lasted <= 3 frames).
        const sig = layoutSignature(scene.active_wins[0..scene.active_len]);
        if (self.sig_history.record(sig, now_ms)) {
            self.reversal_frames += 1;
        }
    }

    /// Check whether `win_id` was absent on the previous audited frame
    /// (newly mapped, switched to, or resumed from another workspace).
    pub fn isNewlyVisible(self: *const FrameAudit, win_id: u64) bool {
        return self.tracked.isNewlyVisible(win_id);
    }

    /// Snapshot current visible window IDs at end of frame.
    pub fn commitVisibleIds(self: *FrameAudit, wins: []const scene_mod.PlacedWindow) void {
        if (!self.enabled) return;
        self.tracked.clear();
        const n = core.tracked_clamp_len(wins.len);
        for (wins[0..n]) |pw| _ = self.tracked.push(pw.win_id);
    }

    /// Record a blank-pane violation (called by GLES pixel variance sampler).
    pub fn recordBlankPane(self: *FrameAudit) void {
        if (!self.enabled) return;
        self.blank_pane_frames += 1;
    }
};

fn containsId(wins: []const scene_mod.PlacedWindow, id: u64) bool {
    for (wins) |pw| {
        if (pw.win_id == id) return true;
    }
    return false;
}

fn layoutSignature(wins: []const scene_mod.PlacedWindow) u64 {
    var ids: [MAX_TRACKED_WINS]u64 = undefined;
    const n = @min(wins.len, MAX_TRACKED_WINS);
    for (0..n) |i| ids[i] = wins[i].win_id;
    // Insertion sort so signature is order-independent.
    var i: usize = 1;
    while (i < n) : (i += 1) {
        const key = ids[i];
        var j = i;
        while (j > 0 and ids[j - 1] > key) : (j -= 1) ids[j] = ids[j - 1];
        ids[j] = key;
    }
    var h = std.hash.Wyhash.init(0x5E6E1);
    h.update(std.mem.asBytes(&n));
    for (ids[0..n]) |id| h.update(std.mem.asBytes(&id));
    return h.final();
}
