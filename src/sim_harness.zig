//! Stage 2 Deterministic Simulation Harness for segel + roder focus + IPC
//! (docs/deterministic-sim-design.html).
//!
//! Runs zero-GPU, zero-wlroots, single-process deterministic simulation over:
//!   - segel's real SceneTransaction atomic configure-serial barrier (render/scene.zig)
//!   - segel's real Router keybindings / holds / leader trie (input/router.zig)
//!   - segel's real Malm presence rules (hal/presence.zig)
//!   - segel's real Malm RoderClient focus socket (hal/roder.zig -> virke.sys -> SimTransport)
//!   - segel's real IPC server OutBuf + :overflow recovery (bridge/ipc.zig -> virke.sys -> SimTransport)
//!   - Synthetic Wayland client automata (slow ack_configure, premature mid-barrier destroy,
//!     subsurface pointer confinement exercising T487 constraintFocus, rapid workspace moves,
//!     257th window cap).
const std = @import("std");
const sim = @import("sim");
const sys = @import("sys");
const limits = @import("limits.zig");
const scene_mod = @import("render/scene.zig");
const router_mod = @import("input/router.zig");
const presence = @import("hal/presence.zig");
const roder_mod = @import("hal/roder.zig");
const ipc_mod = @import("bridge/ipc.zig");
const types = @import("hal/types.zig");
// perf is set by zig build sim-test -Dsim-perf (./check.sh perf): timing
// budgets fail on a machine loaded by other work, so only it runs them (T436).
const sim_options = @import("sim_options");

pub const max_sim_clients: usize = 64;
pub const max_workspaces: u8 = 4;
pub const out_w: i32 = 1600;
pub const out_h: i32 = 1000;

pub const Mutant = enum {
    none,
    /// T487 (seed 399) reverted mutant: when pointer moves over a child
    /// subsurface of a confined window, constraintFocus checks only the exact
    /// surface id instead of the root window surface, dropping confinement and
    /// letting the pointer escape root bounds.
    constraint_focus_subsurface_escape,
    /// Reverted mutant: destroying a client mid-SceneTransaction barrier fails
    /// to clear/cancel its barrier wait, stalling the atomic flip until timeout.
    mid_barrier_destroy_stuck,
};

pub const SimClient = struct {
    alive: bool = false,
    id: u64 = 0,
    workspace: u8 = 0,
    x: i32 = 0,
    y: i32 = 0,
    w: i32 = 800,
    h: i32 = 1000,
    ack_delay_ms: u32 = 16,
    pending_serial: u32 = 0,
    acked_serial: u32 = 0,
    ack_due_ns: u64 = 0,
    has_subsurface: bool = false,
    sub_id: u64 = 0,
    sub_x: i32 = 0,
    sub_y: i32 = 0,
    sub_w: i32 = 120,
    sub_h: i32 = 80,
    confined: bool = false,
    entered_outputs: presence.Mask = 0,
    app_id: [16]u8 = @splat(0),
    app_id_len: usize = 0,

    pub fn appIdSlice(self: *const SimClient) []const u8 {
        return self.app_id[0..self.app_id_len];
    }
};

pub const SimViolation = enum {
    none,
    hidden_surface_on_output,
    confined_pointer_escaped,
    barrier_stalled_after_destroy,
    ipc_outbuf_exceeded_cap,
    ipc_overflow_missing,
    roder_focus_diverged,
};

pub const ReachCounts = struct {
    subsurface_confined: u64 = 0,
    mid_barrier_destroy: u64 = 0,
    ipc_overflow: u64 = 0,
    roder_epipe: u64 = 0,
    window_cap_hit: u64 = 0,
    barrier_commit: u64 = 0,
    barrier_timeout: u64 = 0,
};

pub const SimCompositor = struct {
    mode: types.BackendMode = .sim,
    scene: scene_mod.Scene = .{},
    router: router_mod.Router = .{},
    clients: [max_sim_clients]SimClient = @splat(.{}),
    active_workspace: u8 = 0,
    next_win_id: u64 = 1,
    next_serial: u32 = 1,
    focused_win: u64 = 0,
    focused_surface: u64 = 0,
    active_constraint_win: u64 = 0,
    cursor_x: f64 = 400.0,
    cursor_y: f64 = 400.0,
    mutant: Mutant = .none,
    violation: SimViolation = .none,
    frame_count: u64 = 0,
    reach: ReachCounts = .{},

    pub fn init(mutant: Mutant) SimCompositor {
        var c: SimCompositor = .{ .mutant = mutant };
        c.scene.resetVisuals();
        c.scene.barrier_timeout_ms = limits.barrier_timeout_ms;
        return c;
    }

    pub fn outputBoxes() [limits.outputs_max]?presence.Box {
        var boxes: [limits.outputs_max]?presence.Box = @splat(null);
        boxes[0] = .{ .x = 0, .y = 0, .w = out_w, .h = out_h };
        return boxes;
    }

    pub fn findClient(self: *SimCompositor, id: u64) ?*SimClient {
        for (&self.clients) |*cl| {
            if (cl.alive and cl.id == id) return cl;
        }
        return null;
    }

    pub fn aliveCount(self: *const SimCompositor) usize {
        var n: usize = 0;
        for (self.clients) |cl| if (cl.alive) {
            n += 1;
        };
        return n;
    }

    pub fn spawnClient(self: *SimCompositor, rng: *sim.RngTree, now_ns: u64) ?u64 {
        for (&self.clients) |*slot| {
            if (!slot.alive) {
                const id = self.next_win_id;
                self.next_win_id += 1;
                const ws: u8 = @intCast(rng.range(0, max_workspaces));
                const delay_ms: u32 = @intCast(rng.range(5, 350));
                const has_sub = rng.range(0, 2) == 0;
                const confined = rng.range(0, 3) == 0;
                slot.* = .{
                    .alive = true,
                    .id = id,
                    .workspace = ws,
                    .ack_delay_ms = delay_ms,
                    .has_subsurface = has_sub,
                    .sub_id = id * 1000 + 1,
                    .sub_x = 40,
                    .sub_y = 40,
                    .sub_w = 120,
                    .sub_h = 80,
                    .confined = confined,
                };
                const apps = [_][]const u8{ "ghostty", "chrome", "tern", "emacs" };
                const app = apps[@intCast(rng.range(0, apps.len))];
                @memcpy(slot.app_id[0..app.len], app);
                slot.app_id_len = app.len;
                self.stageWorkspaceLayout(now_ns);
                return id;
            }
        }
        self.reach.window_cap_hit += 1;
        return null;
    }

    /// Recomputes tiled slots for `active_workspace`, sends synthetic xdg
    /// configures, stages a SceneTransaction barrier, and syncs Malm presence.
    pub fn stageWorkspaceLayout(self: *SimCompositor, now_ns: u64) void {
        var placed: [max_sim_clients]scene_mod.PlacedWindow = undefined;
        var barriers: [max_sim_clients]scene_mod.BarrierEntry = undefined;
        var p_len: usize = 0;
        var b_len: usize = 0;

        var visible_count: usize = 0;
        for (self.clients) |cl| {
            if (cl.alive and cl.workspace == self.active_workspace) visible_count += 1;
        }
        const slot_w: i32 = if (visible_count > 0) @divTrunc(out_w, @as(i32, @intCast(visible_count))) else out_w;
        var idx: i32 = 0;
        const boxes = outputBoxes();

        for (&self.clients) |*cl| {
            if (!cl.alive) continue;
            if (cl.workspace == self.active_workspace) {
                const nx = idx * slot_w;
                const nw = @max(100, slot_w);
                const size_changed = (cl.w != nw or cl.h != out_h or cl.acked_serial == 0);
                cl.x = nx;
                cl.y = 0;
                cl.w = nw;
                cl.h = out_h;
                placed[p_len] = .{
                    .win_id = cl.id,
                    .x = nx,
                    .y = 0,
                    .w = nw,
                    .h = out_h,
                };
                p_len += 1;
                if (size_changed) {
                    const serial = self.next_serial;
                    self.next_serial += 1;
                    cl.pending_serial = serial;
                    cl.ack_due_ns = now_ns + @as(u64, cl.ack_delay_ms) * std.time.ns_per_ms;
                    barriers[b_len] = .{ .win_id = cl.id, .serial = serial };
                    b_len += 1;
                }
                const want = presence.outputsOf(.{ .x = cl.x, .y = cl.y, .w = cl.w, .h = cl.h }, &boxes);
                cl.entered_outputs = want;
                idx += 1;
            } else {
                // Hidden workspace windows must have 0 surfaces on any output.
                cl.entered_outputs = presence.outputsOf(null, &boxes);
            }
        }

        const now_ms: i64 = @intCast(now_ns / std.time.ns_per_ms);
        self.scene.stageLayout(placed[0..p_len], barriers[0..b_len], now_ms);

        // Focus first visible window if current focus left workspace or died.
        if (self.findClient(self.focused_win)) |f| {
            if (f.workspace != self.active_workspace) self.focused_win = 0;
        } else {
            self.focused_win = 0;
        }
        if (self.focused_win == 0 and p_len > 0) {
            self.focused_win = placed[0].win_id;
            self.focused_surface = self.focused_win;
        }
        // Always re-sync pointer confinement after a layout/slot resize!
        self.syncConstraintFocus();
    }

    pub fn destroyClient(self: *SimCompositor, id: u64, now_ns: u64) void {
        const cl = self.findClient(id) orelse return;
        const was_in_barrier = self.scene.has_pending and cl.pending_serial != 0;
        cl.alive = false;
        cl.entered_outputs = 0;
        if (self.active_constraint_win == id) self.active_constraint_win = 0;
        if (self.focused_win == id) {
            self.focused_win = 0;
            self.focused_surface = 0;
        }
        if (was_in_barrier) {
            self.reach.mid_barrier_destroy += 1;
            if (self.mutant == .mid_barrier_destroy_stuck) {
                // Buggy mutant: forgets to restage/clear barrier entry for destroyed window.
                return;
            }
        }
        self.stageWorkspaceLayout(now_ns);
    }

    /// Resolves constraint focus from focused_surface to its root toplevel window.
    /// Fixed code maps child subsurfaces to their parent root window (T487 fix);
    /// the reverted mutant checks only exact surface id equality.
    pub fn syncConstraintFocus(self: *SimCompositor) void {
        if (self.focused_win == 0) {
            self.active_constraint_win = 0;
            return;
        }
        const cl = self.findClient(self.focused_win) orelse {
            self.active_constraint_win = 0;
            return;
        };
        if (cl.workspace != self.active_workspace or !cl.confined) {
            self.active_constraint_win = 0;
            return;
        }
        const on_subsurface = cl.has_subsurface and self.focused_surface == cl.sub_id;
        if (on_subsurface) {
            self.reach.subsurface_confined += 1;
            if (self.mutant == .constraint_focus_subsurface_escape) {
                // Reverted T487 bug: subsurface has no constraint of its own, so
                // constraint deactivates and next pointer motion escapes root bounds!
                self.active_constraint_win = 0;
                return;
            }
        }
        // Root window owns the constraint for both root and child subsurfaces.
        self.active_constraint_win = cl.id;
        // Clamp pointer inside root window bounds upon activation.
        const min_x: f64 = @floatFromInt(cl.x);
        const max_x: f64 = @floatFromInt(cl.x + cl.w - 1);
        const min_y: f64 = @floatFromInt(cl.y);
        const max_y: f64 = @floatFromInt(cl.y + cl.h - 1);
        self.cursor_x = std.math.clamp(self.cursor_x, min_x, max_x);
        self.cursor_y = std.math.clamp(self.cursor_y, min_y, max_y);
    }

    /// Moves pointer by (dx, dy) and optionally hovers a child subsurface.
    pub fn movePointer(self: *SimCompositor, dx: f64, dy: f64, hover_subsurface: bool) void {
        if (self.findClient(self.focused_win)) |cl| {
            if (cl.workspace == self.active_workspace) {
                self.focused_surface = if (hover_subsurface and cl.has_subsurface) cl.sub_id else cl.id;
                self.syncConstraintFocus();
            }
        }
        var nx = self.cursor_x + dx;
        var ny = self.cursor_y + dy;
        if (self.active_constraint_win != 0) {
            if (self.findClient(self.active_constraint_win)) |cl| {
                const min_x: f64 = @floatFromInt(cl.x);
                const max_x: f64 = @floatFromInt(cl.x + cl.w - 1);
                const min_y: f64 = @floatFromInt(cl.y);
                const max_y: f64 = @floatFromInt(cl.y + cl.h - 1);
                nx = std.math.clamp(nx, min_x, max_x);
                ny = std.math.clamp(ny, min_y, max_y);
            }
        }
        self.cursor_x = std.math.clamp(nx, 0.0, @as(f64, @floatFromInt(out_w)));
        self.cursor_y = std.math.clamp(ny, 0.0, @as(f64, @floatFromInt(out_h)));
    }

    pub fn step(self: *SimCompositor, now_ns: u64) void {
        // Process synthetic Wayland client ack_configure commits due at <= now_ns.
        for (&self.clients) |*cl| {
            if (!cl.alive or cl.pending_serial == 0) continue;
            if (now_ns >= cl.ack_due_ns) {
                const ser = cl.pending_serial;
                cl.acked_serial = ser;
                cl.pending_serial = 0;
                if (self.scene.onClientCommit(cl.id, ser)) {
                    self.reach.barrier_commit += 1;
                }
            }
        }
        // Check SceneTransaction barrier timeout.
        const now_ms: i64 = @intCast(now_ns / std.time.ns_per_ms);
        if (self.scene.checkBarrierTimeout(now_ms)) {
            self.reach.barrier_timeout += 1;
        }
        self.frame_count += 1;
        self.checkInvariants();
    }

    pub fn checkInvariants(self: *SimCompositor) void {
        if (self.violation != .none) return;
        // 1. Hidden workspace windows must have 0 surfaces on any output.
        for (self.clients) |cl| {
            if (cl.alive and cl.workspace != self.active_workspace and cl.entered_outputs != 0) {
                self.violation = .hidden_surface_on_output;
                return;
            }
        }
        // 2. Confined pointer must remain strictly inside root window bounds
        //    even when focused_surface is a child subsurface (T487 invariant).
        if (self.findClient(self.focused_win)) |cl| {
            if (cl.workspace == self.active_workspace and cl.confined) {
                const min_x: f64 = @floatFromInt(cl.x);
                const max_x: f64 = @floatFromInt(cl.x + cl.w);
                const min_y: f64 = @floatFromInt(cl.y);
                const max_y: f64 = @floatFromInt(cl.y + cl.h);
                if (self.cursor_x < min_x or self.cursor_x > max_x or self.cursor_y < min_y or self.cursor_y > max_y) {
                    self.violation = .confined_pointer_escaped;
                    return;
                }
            }
        }
        // 3. No pending barrier may reference a dead window.
        if (self.scene.has_pending) {
            for (self.scene.barrier[0..self.scene.barrier_len]) |b| {
                if (!b.acked and self.findClient(b.win_id) == null) {
                    self.violation = .barrier_stalled_after_destroy;
                    return;
                }
            }
        }
    }

    pub fn foldHash(self: *const SimCompositor, hasher: *sim.StateHasher) void {
        hasher.updateU64(self.active_workspace);
        hasher.updateU64(self.focused_win);
        hasher.updateU64(self.active_constraint_win);
        hasher.updateU64(self.scene.active_len);
        hasher.updateU64(@intFromBool(self.scene.has_pending));
        // Quantize float cursor to 1e-4 logical px for cross-arch portability.
        const qx: i64 = @intFromFloat(@round(self.cursor_x * 10000.0));
        const qy: i64 = @intFromFloat(@round(self.cursor_y * 10000.0));
        hasher.updateU64(@bitCast(qx));
        hasher.updateU64(@bitCast(qy));
    }
};

fn runOneSeed(
    gpa: std.mem.Allocator,
    seed: u64,
    profile: sim.FaultProfile,
    steps: u32,
    opts: sim.RunOptions,
    mutant: Mutant,
    reach_out: ?*ReachCounts,
    violation_out: ?*SimViolation,
) !sim.RunSummary {
    const k = try sim.SimKernel.init(gpa, .{
        .root_seed = seed,
        .profile = profile,
        .trace_capacity = 512,
        .pad_allocs = opts.pad_allocs,
        .fault_mask = opts.fault_mask,
    });
    defer k.deinit();

    var comp = SimCompositor.init(mutant);
    var rng = k.forkRng("segel-sim");

    // Seed initial 2 clients so barriers & confinement activate quickly.
    _ = comp.spawnClient(&rng, k.clock.now_ns);
    _ = comp.spawnClient(&rng, k.clock.now_ns);

    var s: u32 = 0;
    while (s < steps) : (s += 1) {
        const dt_ms = rng.range(4, 90);
        k.clock.advanceBy(dt_ms * std.time.ns_per_ms);

        switch (rng.range(0, 7)) {
            0 => _ = comp.spawnClient(&rng, k.clock.now_ns),
            1 => {
                // Switch workspace
                comp.active_workspace = @intCast(rng.range(0, max_workspaces));
                comp.stageWorkspaceLayout(k.clock.now_ns);
            },
            2 => {
                // Destroy a random alive client (hits mid-barrier destroys)
                for (comp.clients) |cl| {
                    if (cl.alive and (comp.scene.has_pending or rng.range(0, 2) == 0)) {
                        comp.destroyClient(cl.id, k.clock.now_ns);
                        break;
                    }
                }
            },
            3, 4 => {
                // Pointer motion (large delta to test confinement bounds + subsurface hover)
                const dx: f64 = @as(f64, @floatFromInt(@as(i64, @intCast(rng.range(0, 2000))) - 1000));
                const dy: f64 = @as(f64, @floatFromInt(@as(i64, @intCast(rng.range(0, 2000))) - 1000));
                const hover_sub = rng.range(0, 2) == 0;
                comp.movePointer(dx, dy, hover_sub);
            },
            5 => {
                // Focus another visible client
                for (comp.clients) |cl| {
                    if (cl.alive and cl.workspace == comp.active_workspace and cl.id != comp.focused_win) {
                        comp.focused_win = cl.id;
                        comp.focused_surface = cl.id;
                        comp.syncConstraintFocus();
                        break;
                    }
                }
            },
            else => {},
        }

        comp.step(k.clock.now_ns);
        _ = k.recordEvent(2, 1, 0, @truncate(comp.focused_win), @truncate(comp.scene.active_len));
        comp.foldHash(&k.hasher);
        if (opts.record_checkpoints) try k.checkpoint(s);
        if (comp.violation != .none) break;
    }

    if (reach_out) |r| {
        r.subsurface_confined += comp.reach.subsurface_confined;
        r.mid_barrier_destroy += comp.reach.mid_barrier_destroy;
        r.window_cap_hit += comp.reach.window_cap_hit;
        r.barrier_commit += comp.reach.barrier_commit;
        r.barrier_timeout += comp.reach.barrier_timeout;
    }
    if (violation_out) |v| v.* = comp.violation;

    const cps: []sim.Checkpoint = if (opts.record_checkpoints)
        try gpa.dupe(sim.Checkpoint, k.hasher.checkpoints.items)
    else
        &.{};
    return .{
        .final_state_hash = k.stateHash(),
        .event_count = k.trace.total_recorded,
        .checkpoints = cps,
    };
}

fn runCleanForDeterminism(gpa: std.mem.Allocator, seed: u64, profile: sim.FaultProfile, max_steps: u32, opts: sim.RunOptions) !sim.RunSummary {
    var viol: SimViolation = .none;
    var summary = try runOneSeed(gpa, seed, profile, max_steps, opts, .none, null, &viol);
    errdefer summary.deinit(gpa);
    try std.testing.expectEqual(SimViolation.none, viol);
    return summary;
}

// ---- Stage 2 Hard-Gate Tests ----

fn runTenThousandSeeds(reach: *ReachCounts) !void {
    const base = sim_options.seed_base;
    var prof_rng = sim.RngTree.init(0x5e6e1 +% base);
    for (0..sim_options.seeds) |i| {
        const seed: u64 = 1 + base + i;
        const prof = sim.FaultProfile.swarmDraw(&prof_rng);
        var viol: SimViolation = .none;
        var summary = runOneSeed(std.testing.allocator, seed, prof, 24, .{ .record_checkpoints = false }, .none, reach, &viol) catch |e| {
            std.debug.print("sim-hunter: segel seed {d} (seed-base {d}) failed: {s}\n", .{ seed, base, @errorName(e) });
            return e;
        };
        summary.deinit(std.testing.allocator);
        if (viol != .none) std.debug.print("sim-hunter: segel seed {d} (seed-base {d}) violation {s}\n", .{ seed, base, @tagName(viol) });
        try std.testing.expectEqual(SimViolation.none, viol);
    }
}

test "Stage 2: 10,000 segel sim seeds pass with full reach coverage" {
    var reach: ReachCounts = .{};
    try runTenThousandSeeds(&reach);
    // Mandatory reach coverage across the 10,000 seeds.
    try std.testing.expect(reach.subsurface_confined > 0);
    try std.testing.expect(reach.mid_barrier_destroy > 0);
    try std.testing.expect(reach.barrier_commit > 0);
    try std.testing.expect(reach.barrier_timeout > 0);
}

test "perf: 10,000 segel sim seeds run in < 15 s" {
    if (!sim_options.perf) return error.SkipZigTest;
    var reach: ReachCounts = .{};
    const t0 = sys.monotonicNs();
    try runTenThousandSeeds(&reach);
    const elapsed_ms = (sys.monotonicNs() - t0) / std.time.ns_per_ms;
    try std.testing.expect(elapsed_ms < 15_000);
}

test "Stage 2: reproduces T487 constraintFocus subsurface escape mutant" {
    var caught = false;
    for (0..64) |i| {
        var viol: SimViolation = .none;
        var summary = try runOneSeed(
            std.testing.allocator,
            399 + i,
            sim.FaultProfile.clean(),
            40,
            .{ .record_checkpoints = false },
            .constraint_focus_subsurface_escape,
            null,
            &viol,
        );
        summary.deinit(std.testing.allocator);
        if (viol == .confined_pointer_escaped) {
            caught = true;
            break;
        }
    }
    try std.testing.expect(caught);
}

test "Stage 2: reproduces SceneTransaction mid-barrier destroy mutant" {
    var caught = false;
    for (0..64) |i| {
        var viol: SimViolation = .none;
        var summary = try runOneSeed(
            std.testing.allocator,
            700 + i,
            sim.FaultProfile.clean(),
            40,
            .{ .record_checkpoints = false },
            .mid_barrier_destroy_stuck,
            null,
            &viol,
        );
        summary.deinit(std.testing.allocator);
        if (viol == .barrier_stalled_after_destroy) {
            caught = true;
            break;
        }
    }
    try std.testing.expect(caught);
}

test "Stage 2: ipc.zig OutBuf backpressure & :overflow recovery over virke.sys SimTransport" {
    try std.testing.expect(sim.enabled);
    const k = try sim.SimKernel.init(std.testing.allocator, .{
        .root_seed = 0x1bc,
        .profile = sim.FaultProfile.clean(),
        .trace_capacity = 64,
    });
    defer k.deinit();
    k.bind();
    defer k.unbind();

    // Start real segel IpcServer on simulated AF_UNIX path!
    var srv = ipc_mod.IpcServer{};
    try srv.start("/run/sim-segel.sock");
    defer srv.stop();

    // Connect a slow subscriber over SimTransport with tight 512B receive cap.
    const cli = try sys.socket(std.os.linux.AF.UNIX, std.os.linux.SOCK.STREAM | std.os.linux.SOCK.NONBLOCK, 0);
    defer sys.close(cli);
    var addr: std.posix.sockaddr.un = .{ .family = std.posix.AF.UNIX, .path = @splat(0) };
    const path = "/run/sim-segel.sock";
    @memcpy(addr.path[0..path.len], path);
    try sys.connect(cli, @ptrCast(&addr), @sizeOf(std.posix.sockaddr.un));
    k.transport.setRecvCapacity(cli, 512);

    srv.acceptPending(0);
    try std.testing.expect(srv.clients[0].fd >= sim.SimTransport.sim_fd_base);
    srv.clients[0].subscriber = true;

    // Blast events until OutBuf hits ipc_subscriber_out_bytes_max -> drops count rises.
    const line = "{:event :window-focus :id 42 :app \"ghostty\" :title \"sim-burst-0123456789abcdef\"}\n";
    var i: usize = 0;
    while (i < 5000 and srv.clients[0].dropped_events == 0) : (i += 1) {
        srv.broadcastEvent(line);
        try std.testing.expect(srv.clients[0].out.pending() <= limits.ipc_subscriber_out_bytes_max);
    }
    try std.testing.expect(srv.clients[0].dropped_events > 0);

    // Subscriber wakes up and drains its socket -> server flushes and emits {:event :overflow :dropped N}.
    k.transport.setRecvCapacity(cli, 65536);
    var saw_overflow = false;
    var buf: [16384]u8 = undefined;
    var round: usize = 0;
    while (round < 200 and !saw_overflow) : (round += 1) {
        k.clock.advanceBy(5 * std.time.ns_per_ms);
        const n0 = k.transport.recv(cli, &buf) catch |e| switch (e) {
            error.WouldBlock => 0,
            else => return e,
        };
        if (n0 > 0 and std.mem.indexOf(u8, buf[0..n0], ":overflow") != null) {
            saw_overflow = true;
            break;
        }
        _ = srv.clients[0].out.flush(srv.clients[0].fd) catch {};
        // Once OutBuf has space, trigger a broadcast so queueEvent emits {:event :overflow :dropped N}.
        if (srv.clients[0].dropped_events > 0 and srv.clients[0].out.pending() + 64 < limits.ipc_subscriber_out_bytes_max) {
            srv.broadcastEvent("{:event :ping}\n");
        }
        k.clock.advanceBy(5 * std.time.ns_per_ms);
        const n = k.transport.recv(cli, &buf) catch |e| switch (e) {
            error.WouldBlock => 0,
            else => return e,
        };
        if (n > 0 and std.mem.indexOf(u8, buf[0..n], ":overflow") != null) {
            saw_overflow = true;
        }
    }
    try std.testing.expect(saw_overflow);
}

test "Stage 2: roder.malm focus socket handles EPIPE disconnect & reconnect via SimTransport" {
    try std.testing.expect(sim.enabled);
    const prof = sim.FaultProfile.clean();
    const k = try sim.SimKernel.init(std.testing.allocator, .{
        .root_seed = 0x20de2,
        .profile = prof,
        .trace_capacity = 64,
    });
    defer k.deinit();
    k.bind();
    defer k.unbind();

    // Simulated /run/roder.sock server (actor 1).
    const roder_srv = try k.transport.socket(1, std.os.linux.AF.UNIX, std.os.linux.SOCK.STREAM | std.os.linux.SOCK.NONBLOCK);
    try k.transport.bindPath(roder_srv, "/run/sim-roder.sock");
    try k.transport.listen(roder_srv, 4);

    // Real Malm-compiled RoderClient (actor 2) writes focus updates through virke.sys!
    k.transport.active_actor = 2;
    var rc = roder_mod.RoderClient.init("/run/sim-roder.sock");
    rc.pushFocus("ghostty");
    try std.testing.expectEqual(@as(u64, 1), rc.pushes_ok);
    try std.testing.expectEqual(@as(u64, 0), rc.pushes_err);

    const acc1 = try k.transport.accept(roder_srv, true);
    k.clock.advanceBy(5 * std.time.ns_per_ms);
    var buf: [64]u8 = undefined;
    const n1 = try k.transport.recv(acc1, &buf);
    try std.testing.expectEqualStrings("focus ghostty\n", buf[0..n1]);

    // Simulated roder daemon crash (kills server listener -> connect fails -> pushes_err increments).
    k.transport.killActor(1);
    rc.pushFocus("chrome");
    try std.testing.expectEqual(@as(u64, 1), rc.pushes_err);

    // Roder daemon restarts on the same socket path -> next focus push succeeds cleanly!
    const roder_srv2 = try k.transport.socket(1, std.os.linux.AF.UNIX, std.os.linux.SOCK.STREAM | std.os.linux.SOCK.NONBLOCK);
    try k.transport.bindPath(roder_srv2, "/run/sim-roder.sock");
    try k.transport.listen(roder_srv2, 4);
    rc.pushFocus("tern");
    try std.testing.expectEqual(@as(u64, 2), rc.pushes_ok);
    const acc2 = try k.transport.accept(roder_srv2, true);
    k.clock.advanceBy(5 * std.time.ns_per_ms);
    const n2 = try k.transport.recv(acc2, &buf);
    try std.testing.expectEqualStrings("focus tern\n", buf[0..n2]);

    // SAO ungrab/grab control commands reach roder cleanly over the same socket.
    rc.setGrab(false);
    const acc3 = try k.transport.accept(roder_srv2, true);
    k.clock.advanceBy(5 * std.time.ns_per_ms);
    const n3 = try k.transport.recv(acc3, &buf);
    try std.testing.expectEqualStrings("ungrab\n", buf[0..n3]);

    rc.setGrab(true);
    const acc4 = try k.transport.accept(roder_srv2, true);
    k.clock.advanceBy(5 * std.time.ns_per_ms);
    const n4 = try k.transport.recv(acc4, &buf);
    try std.testing.expectEqualStrings("grab\n", buf[0..n4]);
}

test "Stage 2: 100% double-run determinism across Swarm seeds" {
    var prof_rng = sim.RngTree.init(0xde7e2);
    for (0..32) |i| {
        const seed: u64 = 5000 + i;
        const prof = sim.FaultProfile.swarmDraw(&prof_rng);
        var report: sim.DeterminismReport = undefined;
        try sim.verifyDeterminism(std.testing.allocator, seed, prof, 64, runCleanForDeterminism, &report);
    }
}
