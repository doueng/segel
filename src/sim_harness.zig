//! Stage 2 deterministic simulation of segel (docs/deterministic-sim-design.html).
//!
//! Drives segel's real native compositor: native_adapter.Compositor and the
//! NativeWaylandServer under it, stepped as segel steps them, with synthetic
//! Wayland wire clients whose bytes cross virke.sim SimTransport. Each seed
//! is a swarm of clients (toplevels, Kaj-style 1x1 SGTG windows, slurp-style
//! layer pickers that reconnect into the slot they left, bars with exclusive
//! zones, popups, a session locker, virtual keyboards, old protocol
//! versions) against overlay grabs, SAO prompts and lock. Invariants are
//! judged on the wire the server actually wrote; reach counts real server
//! transitions. test/sim_mutate.sh proves the oracle catches regressions in
//! surface-slot reuse, virtual keys under a grab, SGTG pointer mapping,
//! idle-wake repaint and IPC drop accounting by reverting landed fixes in
//! production source.
//!
//! A status-bar-style subscriber on the compositor's real IPC socket reads
//! as slowly as the seed says while the policy broadcasts events; every
//! event must arrive in order or be counted in an :overflow notice, and the
//! server's queue must stay bounded.
//!
//! Also here: segel's IPC OutBuf backpressure and roder focus socket over
//! SimTransport, in their own tests.

const std = @import("std");
const sim = @import("sim");
const sys = @import("sys");
const limits = @import("limits.zig");
const scene_mod = @import("render/scene.zig");
const roder_mod = @import("hal/roder.zig");
const ipc_mod = @import("bridge/ipc.zig");
const evdev = @import("input/evdev.zig");
const annotations = @import("render/annotations.zig");
const sim_options = @import("sim_options");

const na = @import("hal/native_adapter.zig");
const wls = @import("native/wl_server.zig");
const wire = @import("native/wl_wire_malm.zig");
const sgtg2 = @import("sgtg2");
const linux = std.os.linux;

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;

pub const out_lw: i32 = 320;
pub const out_lh: i32 = 200;
const max_wc: usize = 8;

pub const Violation = enum {
    none,
    motion_without_enter,
    button_without_enter,
    key_without_enter,
    double_enter,
    orphan_leave,
    event_above_bound_version,
    key_during_grab,
    pointer_mapped_wrong,
    full_repaint_on_idle_wake,
    repaint_while_hidden_wake,
    exclusive_zone_ignored,
    barrier_stuck,
    ack_from_another_client,
    keyboard_misplaced,
    ipc_event_lost,
    ipc_out_unbounded,
    ipc_subscriber_closed,
};

/// Real server state transitions the seeds must reach (counted from the
/// wire the server emits and the adapter's own counters, not from the harness).
pub const Reach = struct {
    slot_reused_surface_id: u64 = 0,
    old_seat_bind: u64 = 0,
    layer_overlay_entered: u64 = 0,
    layer_kb_exclusive_enter: u64 = 0,
    /// An on-demand layer surface in the slot and id of one that had been clicked.
    clicked_layer_replaced: u64 = 0,
    popup_kb_enter: u64 = 0,
    exclusive_zone_reserved: u64 = 0,
    popup_configured: u64 = 0,
    sgtg_ready_motion: u64 = 0,
    sgtg_idle_wake_frame: u64 = 0,
    vkbd_key_blocked: u64 = 0,
    vkbd_key_delivered: u64 = 0,
    lock_locked: u64 = 0,
    sao_blocked_step: u64 = 0,
    barrier_commit: u64 = 0,
    barrier_timeout: u64 = 0,
    mid_barrier_destroy: u64 = 0,
    ack_id_shared: u64 = 0,
    ipc_dropped: u64 = 0,
    ipc_overflow_notice: u64 = 0,

    fn add(self: *Reach, o: Reach) void {
        inline for (@typeInfo(Reach).@"struct".field_names) |n| @field(self, n) += @field(o, n);
    }
};

const Role = enum { toplevel, sgtg, layer, locker };

/// A `segel ctl subscribe` client (a status bar) on the compositor's IPC
/// socket. `slow` shrinks its receive buffer and stops it reading.
const Sub = struct {
    fd: sys.fd_t = -1,
    slow: bool = false,
    buf: [4096]u8 = undefined,
    len: usize = 0,
    /// The event number the wire owes next (null until the first arrives).
    next: ?u64 = null,
};

const Obj = struct { id: u32 = 0, kind: wls.ObjKind = .none, ver: u32 = 0 };

/// One synthetic Wayland client and its relay.
const Wc = struct {
    used: bool = false,
    role: Role = .toplevel,
    ci: usize = 0,
    cli: sys.fd_t = -1,
    rel: sys.fd_t = -1,
    knl: i32 = -1,
    next_id: u32 = 2,
    objs: [32]Obj = @splat(.{}),
    out: [8192]u8 = undefined,
    out_len: usize = 0,
    fds: [4]i32 = @splat(-1),
    fd_n: usize = 0,
    s2c: [65536]u8 = undefined,
    s2c_len: usize = 0,
    in: [65536]u8 = undefined,
    in_len: usize = 0,
    // Object ids.
    surface: u32 = 0,
    xdg: u32 = 0,
    top: u32 = 0,
    layer: u32 = 0,
    on_layer: u32 = 0,
    /// zwlr_layer_surface_v1.keyboard_interactivity: 0 none, 1 exclusive, 2 on demand.
    kb_mode: u32 = 0,
    /// A button press reached this client.
    clicked: bool = false,
    pointer: u32 = 0,
    keyboard: u32 = 0,
    shm: u32 = 0,
    pool: u32 = 0,
    pool_fd: i32 = -1,
    buffer: u32 = 0,
    buf_w: i32 = 0,
    buf_h: i32 = 0,
    vk: u32 = 0,
    lock: u32 = 0,
    popup_surface: u32 = 0,
    popup_xdg: u32 = 0,
    popup_grabs: bool = false,
    // What the wire told this client (checked at emission).
    ptr_focus: u32 = 0,
    kb_focus: u32 = 0,
    ack_serial: u32 = 0,
    /// A slow client answers a window's configure only after 1 to 23 ticks of
    /// 8 ms, which passes the 80 ms a layout waits about half the time.
    slow: bool = false,
    held_serial: u32 = 0,
    held_ticks: u64 = 0,
    /// The last configure serials the server sent this client. An ack trails
    /// its configure by a few steps, so 64 covers every one it may still name.
    sent_serials: [64]u32 = @splat(0),
    sent_n: usize = 0,
    want_w: i32 = 0,
    want_h: i32 = 0,
    popup_ack: u32 = 0,
    title: [16]u8 = @splat(0),
    title_len: usize = 0,
    bar: bool = false,
    bar_ticks: u32 = 0,
    // SGTG v2 producer.
    sg_fd: i32 = -1,
    sg_wake: i32 = -1,
    sg_slab: ?*sgtg2.Sgtg2Slab = null,
    sg_writer: ?sgtg2.SlabWriter = null,

    fn kindOf(self: *const Wc, id: u32) ?Obj {
        for (self.objs) |o| if (o.id == id) return o;
        return null;
    }

    fn newObj(self: *Wc, kind: wls.ObjKind, ver: u32) u32 {
        const id = self.next_id;
        self.next_id += 1;
        for (&self.objs) |*o| if (o.id == 0) {
            o.* = .{ .id = id, .kind = kind, .ver = ver };
            break;
        };
        return id;
    }

    fn send(self: *Wc, bytes: []const u8) void {
        if (self.out_len + bytes.len > self.out.len) return;
        @memcpy(self.out[self.out_len..][0..bytes.len], bytes);
        self.out_len += bytes.len;
    }

    fn sendFd(self: *Wc, bytes: []const u8, fd: i32) void {
        if (self.fd_n < self.fds.len) {
            self.fds[self.fd_n] = fd;
            self.fd_n += 1;
        }
        self.send(bytes);
    }

    fn bind(self: *Wc, name: u32, iface: []const u8, ver: u32, kind: wls.ObjKind) u32 {
        const id = self.newObj(kind, ver);
        var w: wls.WlWriter = .{};
        w.putU32(name);
        w.putString(iface);
        w.putU32(ver);
        w.putU32(id);
        self.send(w.finish(2, 0)); // wl_registry.bind
        return id;
    }

    fn req(self: *Wc, obj: u32, op: u16, args: []const u32) void {
        var w: wls.WlWriter = .{};
        for (args) |a| w.putU32(a);
        self.send(w.finish(obj, op));
    }
};

fn memfd(size: usize) i32 {
    const rc = linux.memfd_create("segel-sim", 0);
    if (@as(isize, @bitCast(rc)) < 0) return -1;
    const fd: i32 = @intCast(rc);
    _ = linux.ftruncate(fd, @intCast(size));
    return fd;
}

pub const Sim = struct {
    k: *sim.SimKernel,
    comp: *na.Compositor,
    rng: sim.RngTree,
    wcs: [max_wc]Wc = @splat(.{}),
    violation: Violation = .none,
    reach: Reach = .{},
    /// Presses clients were sent, by evdev code.
    presses: [256]u32 = @splat(0),
    blocked_ticks: u32 = 0,
    /// True only while pumping what one pointer move sent: the layout and
    /// cursor it was mapped against are still the ones the oracle reads.
    map_live: bool = false,
    wire_hash: u64 = 0,
    focus_win: u64 = 0,
    slot_ids: [wls.MAX_CLIENTS]u32 = @splat(0),
    /// connect(.layer) makes an on-demand full-screen picker over everything.
    pick_on_demand: bool = false,
    /// Whether the slot's last client was a clicked on-demand layer surface.
    slot_clicked: [wls.MAX_CLIENTS]bool = @splat(false),
    /// Steps in a row the keyboard has been where it should not (checkKeyboard).
    kb_wrong: u32 = 0,
    sub: Sub = .{},
    /// Events broadcast so far; each line carries its number.
    ipc_seq: u64 = 0,

    fn fail(self: *Sim, v: Violation) void {
        if (self.violation == .none) self.violation = v;
    }

    fn nowMs(self: *Sim) i64 {
        return @intCast(self.k.clock.now_ns / std.time.ns_per_ms);
    }

    fn blocked(self: *Sim) bool {
        return switch (self.comp.nc.wl.seat.top()) {
            .overlay, .sao, .lock => true,
            else => false,
        };
    }

    fn connect(self: *Sim, role: Role) ?*Wc {
        const wc = for (&self.wcs) |*w| {
            if (!w.used) break w;
        } else return null;
        var sv: [2]i32 = undefined;
        if (linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0, &sv) != 0) return null;
        const ci = self.comp.nc.wl.addClientFd(sv[0]) orelse {
            _ = linux.close(sv[0]);
            _ = linux.close(sv[1]);
            return null;
        };
        const pair = self.k.transport.socketPair(@intCast(ci + 1), linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.NONBLOCK) catch return null;
        wc.* = .{ .used = true, .role = role, .ci = ci, .cli = pair[0], .rel = pair[1], .knl = sv[1], .slow = self.rng.range(0, 3) == 0 };
        wc.objs[0] = .{ .id = 1, .kind = .display, .ver = 1 };
        _ = wc.newObj(.registry, 1);
        wc.req(1, 1, &.{2}); // wl_display.get_registry -> 2
        const comp_ver: u32 = @intCast(self.rng.range(4, 7));
        const c = wc.bind(wls.GlobalId.compositor, "wl_compositor", comp_ver, .compositor);
        wc.shm = wc.bind(wls.GlobalId.shm, "wl_shm", 1, .shm);
        // Old clients (slurp, Kaj on an old libwayland) bind below the server's version.
        const seat_ver: u32 = @intCast(self.rng.range(1, 10));
        if (seat_ver < 5) self.reach.old_seat_bind += 1;
        const seat = wc.bind(wls.GlobalId.seat, "wl_seat", seat_ver, .seat);
        wc.pointer = wc.newObj(.pointer, seat_ver);
        wc.req(seat, 0, &.{wc.pointer});
        wc.keyboard = wc.newObj(.keyboard, seat_ver);
        wc.req(seat, 1, &.{wc.keyboard});
        wc.surface = wc.newObj(.surface, comp_ver);
        wc.req(c, 0, &.{wc.surface});
        const pool_size: usize = @intCast(out_lw * out_lh * 4);
        wc.pool_fd = memfd(pool_size);
        wc.pool = wc.newObj(.shm_pool, 1);
        {
            var w: wls.WlWriter = .{};
            w.putU32(wc.pool);
            w.putU32(@intCast(pool_size));
            wc.sendFd(w.finish(wc.shm, 0), wc.pool_fd); // wl_shm.create_pool(id, fd, size)
        }
        const n = self.rng.range(0, 1000);
        const tl = std.fmt.bufPrint(&wc.title, "sim-{d}", .{n}) catch "sim";
        wc.title_len = tl.len;
        switch (role) {
            .toplevel, .sgtg => {
                const wm_ver: u32 = @intCast(self.rng.range(1, 7));
                const wm = wc.bind(wls.GlobalId.xdg_wm_base, "xdg_wm_base", wm_ver, .xdg_wm_base);
                wc.xdg = wc.newObj(.xdg_surface, wm_ver);
                wc.req(wm, 2, &.{ wc.xdg, wc.surface });
                wc.top = wc.newObj(.xdg_toplevel, wm_ver);
                wc.req(wc.xdg, 1, &.{wc.top});
                var w: wls.WlWriter = .{};
                w.putString(wc.title[0..wc.title_len]);
                wc.send(w.finish(wc.top, 2)); // set_title: the SGTG tag binds by it
                wc.req(wc.surface, 6, &.{}); // initial commit
            },
            .layer => {
                const ls_ver: u32 = @intCast(self.rng.range(1, 5));
                const ls = wc.bind(wls.GlobalId.layer_shell, "zwlr_layer_shell_v1", ls_ver, .layer_shell);
                wc.layer = wc.newObj(.layer_surface, ls_ver);
                wc.on_layer = if (self.pick_on_demand) 3 else @intCast(self.rng.range(0, 4)); // background..overlay
                var w: wls.WlWriter = .{};
                w.putU32(wc.layer);
                w.putU32(wc.surface);
                w.putU32(0);
                w.putU32(wc.on_layer);
                w.putString("slurp");
                wc.send(w.finish(ls, 0));
                const bar = !self.pick_on_demand and self.rng.range(0, 2) == 0;
                wc.bar = bar;
                if (bar) {
                    wc.req(wc.layer, 0, &.{ 0, 20 }); // set_size(0, 20)
                    wc.req(wc.layer, 1, &.{1 | 4 | 8}); // anchor top|left|right
                    wc.req(wc.layer, 2, &.{20}); // exclusive zone
                } else {
                    wc.req(wc.layer, 1, &.{15}); // anchored to all edges: slurp's full-screen picker
                    wc.req(wc.layer, 2, &.{@bitCast(@as(i32, -1))});
                }
                wc.kb_mode = if (self.pick_on_demand) 2 else @intCast(self.rng.range(0, if (ls_ver >= 3) 3 else 2));
                wc.req(wc.layer, 4, &.{wc.kb_mode});
                wc.req(wc.surface, 6, &.{});
            },
            .locker => {
                _ = wc.bind(wls.GlobalId.output, "wl_output", 4, .output);
                const lm = wc.bind(wls.GlobalId.session_lock_manager, "ext_session_lock_manager_v1", 1, .session_lock_manager);
                wc.lock = wc.newObj(.session_lock, 1);
                wc.req(lm, 1, &.{wc.lock});
            },
        }
        if (self.slot_ids[ci] != 0 and self.slot_ids[ci] == wc.surface) {
            self.reach.slot_reused_surface_id += 1;
            if (self.slot_clicked[ci] and wc.kb_mode == 2) self.reach.clicked_layer_replaced += 1;
        }
        self.slot_ids[ci] = wc.surface;
        return wc;
    }

    fn disconnect(self: *Sim, wc: *Wc) void {
        if (self.comp.scene.has_pending) self.reach.mid_barrier_destroy += 1;
        self.slot_clicked[wc.ci] = wc.clicked and wc.kb_mode == 2;
        self.k.transport.close(wc.cli);
        self.k.transport.close(wc.rel);
        _ = linux.close(wc.knl);
        for (wc.fds[0..wc.fd_n]) |fd| _ = linux.close(fd);
        if (wc.pool_fd >= 0) _ = linux.close(wc.pool_fd);
        if (wc.sg_slab) |s| sgtg2.munmapSlab(s);
        if (wc.sg_fd >= 0) _ = linux.close(wc.sg_fd);
        if (wc.sg_wake >= 0) _ = linux.close(wc.sg_wake);
        wc.* = .{};
    }

    /// Kaj's shape: a 1x1 buffer on the wl_surface, its pixels on SGTG v2.
    fn startSgtg(self: *Sim, wc: *Wc) void {
        if (wc.sg_fd >= 0) return;
        const rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
        if (@as(isize, @bitCast(rc)) < 0) return;
        const fd: i32 = @intCast(rc);
        var addr: linux.sockaddr.un = .{ .family = linux.AF.UNIX, .path = @splat(0) };
        const path = std.fmt.bufPrint(&addr.path, "{s}/segel-sgtg2-{s}.sock", .{ sys.getenv("XDG_RUNTIME_DIR").?, self.comp.socketName() }) catch return;
        _ = path;
        if (@as(isize, @bitCast(linux.connect(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.un)))) < 0) {
            _ = linux.close(fd);
            return;
        }
        const slab_fd = sgtg2.createSealedMemfd("segel-sim", @sizeOf(sgtg2.Sgtg2Slab)) catch return;
        defer _ = linux.close(slab_fd);
        const wake = sgtg2.createWakeEventfd() catch return;
        const slab = sgtg2.mmapSlabReadWrite(slab_fd) catch return;
        var att: sgtg2.AttachSurfacePayload = .{ .surface_id = @intCast(0x5100 + wc.ci), .wl_surface_id = 0, .flags = 0 };
        @memcpy(att.tag[0..wc.title_len], wc.title[0..wc.title_len]);
        sgtg2.sendMsgWithFds(fd, .{ .opcode = @backingInt(sgtg2.KajOp.attach_surface), .req_id = 1 }, std.mem.asBytes(&att), &.{ slab_fd, wake }) catch return;
        slab.hdr.phys_w = @intCast(out_lw);
        slab.hdr.phys_h = @intCast(out_lh);
        slab.hdr.base_font_px = 12;
        slab.hdr.cell_w = 8;
        slab.hdr.cell_h = 16;
        wc.sg_fd = fd;
        wc.sg_wake = wake;
        wc.sg_slab = slab;
        wc.sg_writer = sgtg2.SlabWriter.init(slab, att.surface_id);
        self.sgtgFrame(wc, true);
    }

    fn sgtgFrame(_: *Sim, wc: *Wc, full: bool) void {
        var wr = &(wc.sg_writer orelse return);
        if (full) {
            const slot = wr.beginFrame();
            slot.meta = .{
                .flags = sgtg2.FLAG_READY | sgtg2.FLAG_OPAQUE | sgtg2.FLAG_FULL_DAMAGE,
                .cols = 0,
                .rows = 0,
                .bg_rgba = 0xFF141820,
                .fg_rgba = 0xFFE5E9F0,
            };
            _ = wr.commitFrame();
            wc.sg_writer = wr.*;
        }
        // Unchanged content: Kaj's cursor blink or a redundant publish wakes
        // the compositor with nothing new to draw.
        sgtg2.signalWake(wc.sg_wake);
    }

    fn pumpC2s(self: *Sim) void {
        for (&self.wcs) |*wc| {
            if (!wc.used) continue;
            if (wc.out_len > 0) {
                const n = self.k.transport.send(wc.cli, wc.out[0..wc.out_len]) catch 0;
                std.mem.copyForwards(u8, wc.out[0 .. wc.out_len - n], wc.out[n..wc.out_len]);
                wc.out_len -= n;
            }
        }
        self.k.transport.deliverDue(self.k.clock.now_ns) catch {};
        for (&self.wcs) |*wc| {
            if (!wc.used) continue;
            var buf: [8192]u8 = undefined;
            const n = self.k.transport.recv(wc.rel, &buf) catch 0;
            if (n == 0) continue;
            // The fds ride with the first bytes that follow them, as SCM_RIGHTS would.
            const CmsgHdr = extern struct { len: usize, level: i32, type: i32 };
            const hdr_len = (@sizeOf(CmsgHdr) + @sizeOf(usize) - 1) & ~@as(usize, @sizeOf(usize) - 1);
            var ctrl: [128]u8 align(@alignOf(usize)) = @splat(0);
            var clen: usize = 0;
            if (wc.fd_n > 0) {
                const chdr: *CmsgHdr = @ptrCast(&ctrl);
                chdr.* = .{ .len = hdr_len + 4 * wc.fd_n, .level = linux.SOL.SOCKET, .type = 1 };
                for (wc.fds[0..wc.fd_n], 0..) |fd, i| std.mem.writeInt(i32, ctrl[hdr_len + 4 * i ..][0..4], fd, .little);
                clen = (chdr.len + @sizeOf(usize) - 1) & ~@as(usize, @sizeOf(usize) - 1);
            }
            var iov = [_]std.posix.iovec_const{.{ .base = &buf, .len = n }};
            const msg: linux.msghdr_const = .{ .name = null, .namelen = 0, .iov = &iov, .iovlen = 1, .control = if (clen > 0) &ctrl else null, .controllen = @intCast(clen), .flags = 0 };
            _ = linux.sendmsg(wc.knl, &msg, linux.MSG.NOSIGNAL);
            for (wc.fds[0..wc.fd_n]) |fd| if (fd != wc.pool_fd) {
                _ = linux.close(fd);
            };
            wc.fd_n = 0;
        }
    }

    fn pumpS2c(self: *Sim, still_blocked: bool) void {
        for (&self.wcs) |*wc| {
            if (!wc.used) continue;
            while (wc.s2c_len < wc.s2c.len) {
                var ctrl: [256]u8 align(@alignOf(usize)) = undefined;
                var iov = [_]std.posix.iovec{.{ .base = wc.s2c[wc.s2c_len..].ptr, .len = wc.s2c.len - wc.s2c_len }};
                var msg: linux.msghdr = .{ .name = null, .namelen = 0, .iov = &iov, .iovlen = 1, .control = &ctrl, .controllen = ctrl.len, .flags = 0 };
                const rc = linux.recvmsg(wc.knl, &msg, linux.MSG.DONTWAIT | linux.MSG.CMSG_CLOEXEC);
                if (linux.errno(rc) != .SUCCESS or rc == 0) break;
                wc.s2c_len += rc;
                // Keymap memfds: the client has no use for them.
                if (msg.controllen >= 20) {
                    var p: usize = 16;
                    while (p + 4 <= msg.controllen) : (p += 4) _ = linux.close(std.mem.readInt(i32, ctrl[p..][0..4], .little));
                }
            }
            var pos: usize = 0;
            while (pos + 8 <= wc.s2c_len) {
                const oid = std.mem.readInt(u32, wc.s2c[pos..][0..4], .little);
                const sop = std.mem.readInt(u32, wc.s2c[pos + 4 ..][0..4], .little);
                const hdr = wire.parse_header(oid, sop, wc.s2c_len - pos);
                if (!hdr.valid or !hdr.complete) break;
                self.onEmitted(wc, oid, hdr.opcode, wc.s2c[pos + 8 .. pos + hdr.msg_bytes], still_blocked);
                pos += hdr.msg_bytes;
            }
            const sent = self.k.transport.send(wc.rel, wc.s2c[0..pos]) catch pos;
            _ = sent;
            std.mem.copyForwards(u8, wc.s2c[0 .. wc.s2c_len - pos], wc.s2c[pos..wc.s2c_len]);
            wc.s2c_len -= pos;
        }
    }

    fn arg(body: []const u8, i: usize) u32 {
        if (body.len < 4 * (i + 1)) return 0;
        return std.mem.readInt(u32, body[4 * i ..][0..4], .little);
    }

    fn fixed(body: []const u8, i: usize) f32 {
        return @as(f32, @floatFromInt(@as(i32, @bitCast(arg(body, i))))) / 256.0;
    }

    /// The server's events as it sent them, judged against the state they left in.
    fn onEmitted(self: *Sim, wc: *Wc, oid: u32, op: u16, body: []const u8, still_blocked: bool) void {
        self.wire_hash = std.hash.Wyhash.hash(self.wire_hash ^ (@as(u64, wc.ci) << 48 | @as(u64, oid) << 16 | op), body);
        const o = wc.kindOf(oid) orelse return;
        if (wls.eventSince(o.kind, op) > o.ver) self.fail(.event_above_bound_version);
        if (o.kind == .xdg_surface and op == 0) {
            wc.sent_serials[wc.sent_n % wc.sent_serials.len] = arg(body, 0);
            wc.sent_n += 1;
        }
        if (oid == wc.pointer) switch (op) {
            0 => {
                if (wc.ptr_focus != 0) self.fail(.double_enter);
                wc.ptr_focus = arg(body, 1);
                if (wc.role == .layer) self.reach.layer_overlay_entered += 1;
                self.checkMapping(wc, arg(body, 1), fixed(body, 2), fixed(body, 3));
            },
            1 => {
                if (wc.ptr_focus != arg(body, 1)) self.fail(.orphan_leave);
                wc.ptr_focus = 0;
            },
            2 => {
                if (wc.ptr_focus == 0) self.fail(.motion_without_enter);
                self.checkMapping(wc, wc.ptr_focus, fixed(body, 1), fixed(body, 2));
            },
            3 => {
                if (wc.ptr_focus == 0) self.fail(.button_without_enter);
                wc.clicked = true;
            },
            else => {},
        };
        if (oid == wc.keyboard) switch (op) {
            1 => {
                if (wc.kb_focus != 0) self.fail(.double_enter);
                wc.kb_focus = arg(body, 1);
                if (wc.role == .layer) self.reach.layer_kb_exclusive_enter += 1;
                if (wc.kb_focus == wc.popup_surface) self.reach.popup_kb_enter += 1;
            },
            2 => {
                if (wc.kb_focus != arg(body, 1)) self.fail(.orphan_leave);
                wc.kb_focus = 0;
            },
            3 => {
                if (wc.kb_focus == 0) self.fail(.key_without_enter);
                if (still_blocked and wc.role != .locker) self.fail(.key_during_grab);
                self.reach.vkbd_key_delivered += 1;
                if (arg(body, 3) == 1) self.presses[arg(body, 2) & 255] += 1;
            },
            else => {},
        };
    }

    /// Surface-local pointer coordinates are the cursor minus the window's
    /// slot, whatever buffer the surface holds (Kaj attaches a 1x1 one).
    fn checkMapping(self: *Sim, wc: *Wc, sid: u32, sx: f32, sy: f32) void {
        if (sid != wc.surface or (wc.role != .toplevel and wc.role != .sgtg)) return;
        const c = self.comp;
        if (!self.map_live) return;
        if (c.animating or c.gliding or c.was_gliding or c.scene.has_pending) return;
        const cur = c.cursorPos() orelse return;
        const win = for (c.windows) |w| {
            if (w.used) if (c.nc.wl.toplevel(w.tl)) |tl| if (tl.client_idx == wc.ci) break w;
        } else return;
        const pw = for (c.scene.active_wins[0..c.scene.active_len]) |p| {
            if (p.win_id == win.id) break p;
        } else return;
        if (wc.role == .sgtg and c.nc.sgtg2.hasReadySurface(win.id)) self.reach.sgtg_ready_motion += 1;
        const dx: f32 = @as(f32, @floatCast(cur[0])) - @as(f32, @floatFromInt(pw.x));
        const dy: f32 = @as(f32, @floatCast(cur[1])) - @as(f32, @floatFromInt(pw.y));
        // An SGTG-drawn window is one surface unit per slot px (Kaj's 1x1
        // buffer must not scale the pointer); any other surface shows its
        // whole buffer stretched over the slot.
        const grid = wc.role == .sgtg and c.nc.sgtg2.hasReadySurface(win.id);
        if (!grid and (wc.buf_w <= 0 or pw.w <= 0 or pw.h <= 0)) return;
        const ex: f32 = if (grid) dx else dx * @as(f32, @floatFromInt(wc.buf_w)) / @as(f32, @floatFromInt(pw.w));
        const ey: f32 = if (grid) dy else dy * @as(f32, @floatFromInt(wc.buf_h)) / @as(f32, @floatFromInt(pw.h));
        if (@abs(sx - ex) > 1.5 or @abs(sy - ey) > 1.5) {
            self.fail(.pointer_mapped_wrong);
        }
    }

    fn clientsReact(self: *Sim) void {
        for (&self.wcs) |*wc| {
            if (!wc.used) continue;
            if (wc.held_serial != 0) {
                wc.held_ticks -= 1;
                if (wc.held_ticks == 0) {
                    self.answerConfigure(wc, wc.xdg, wc.held_serial);
                    wc.held_serial = 0;
                }
            }
            const n = self.k.transport.recv(wc.cli, wc.in[wc.in_len..]) catch 0;
            wc.in_len += n;
            var pos: usize = 0;
            while (pos + 8 <= wc.in_len) {
                const oid = std.mem.readInt(u32, wc.in[pos..][0..4], .little);
                const sop = std.mem.readInt(u32, wc.in[pos + 4 ..][0..4], .little);
                const hdr = wire.parse_header(oid, sop, wc.in_len - pos);
                if (!hdr.valid or !hdr.complete) break;
                self.react(wc, oid, hdr.opcode, wc.in[pos + 8 .. pos + hdr.msg_bytes]);
                pos += hdr.msg_bytes;
            }
            std.mem.copyForwards(u8, wc.in[0 .. wc.in_len - pos], wc.in[pos..wc.in_len]);
            wc.in_len -= pos;
        }
    }

    fn react(self: *Sim, wc: *Wc, oid: u32, op: u16, body: []const u8) void {
        const o = wc.kindOf(oid) orelse return;
        switch (o.kind) {
            .xdg_wm_base => if (op == 0) wc.req(oid, 3, &.{arg(body, 0)}),
            .xdg_toplevel => if (op == 0) {
                wc.want_w = @bitCast(arg(body, 0));
                wc.want_h = @bitCast(arg(body, 1));
            },
            .xdg_popup => if (op == 0) {
                self.reach.popup_configured += 1;
            },
            .xdg_surface => if (op == 0) {
                // Its first configure is answered at once: only a window that
                // already shows has a layout waiting for it.
                if (wc.slow and oid == wc.xdg and wc.ack_serial != 0) {
                    if (wc.held_serial == 0) wc.held_ticks = self.rng.range(1, 24);
                    wc.held_serial = arg(body, 0);
                    return;
                }
                self.answerConfigure(wc, oid, arg(body, 0));
            },
            .layer_surface => if (op == 0) {
                wc.req(oid, 6, &.{arg(body, 0)});
                const w: i32 = @max(1, @as(i32, @bitCast(arg(body, 1))));
                const h: i32 = @max(1, @as(i32, @bitCast(arg(body, 2))));
                self.attach(wc, wc.surface, @min(w, out_lw), @min(h, out_lh));
                wc.ack_serial = arg(body, 0);
            },
            .session_lock => if (op == 0) {
                self.reach.lock_locked += 1;
            },
            else => {},
        }
    }

    /// Ack configure `serial` of xdg_surface `oid` and draw at the size it asked for.
    fn answerConfigure(self: *Sim, wc: *Wc, oid: u32, serial: u32) void {
        wc.req(oid, 4, &.{serial}); // ack_configure
        for (&self.wcs) |*other| {
            if (other != wc and other.used and other.xdg == oid) self.reach.ack_id_shared += 1;
        }
        if (oid == wc.popup_xdg) return self.attach(wc, wc.popup_surface, 40, 30);
        const w: i32 = if (wc.role == .sgtg) 1 else if (wc.want_w > 0) wc.want_w else 100;
        const h: i32 = if (wc.role == .sgtg) 1 else if (wc.want_h > 0) wc.want_h else 80;
        self.attach(wc, wc.surface, w, h);
        wc.ack_serial = serial;
        if (wc.role == .sgtg) self.startSgtg(wc);
    }

    fn attach(_: *Sim, wc: *Wc, surface: u32, w: i32, h: i32) void {
        if (wc.buffer == 0 or wc.buf_w != w or wc.buf_h != h or surface != wc.surface) {
            const b = wc.newObj(.buffer, 1);
            wc.req(wc.pool, 0, &.{ b, 0, @bitCast(w), @bitCast(h), @bitCast(w * 4), 1 });
            if (surface == wc.surface) {
                wc.buffer = b;
                wc.buf_w = w;
                wc.buf_h = h;
            }
            wc.req(surface, 1, &.{ b, 0, 0 });
        } else wc.req(surface, 1, &.{ wc.buffer, 0, 0 });
        wc.req(surface, 2, &.{ 0, 0, @bitCast(w), @bitCast(h) });
        wc.req(surface, 6, &.{});
    }

    fn openPopup(self: *Sim, wc: *Wc) void {
        if (wc.role != .toplevel or wc.ack_serial == 0 or wc.popup_xdg != 0) return;
        const wm = for (wc.objs) |o| {
            if (o.kind == .xdg_wm_base) break o;
        } else return;
        const c = for (wc.objs) |o| {
            if (o.kind == .compositor) break o;
        } else return;
        const pos = wc.newObj(.xdg_positioner, wm.ver);
        wc.req(wm.id, 1, &.{pos});
        wc.req(pos, 1, &.{ 40, 30 });
        wc.req(pos, 2, &.{ 10, 10, 1, 1 });
        wc.popup_surface = wc.newObj(.surface, c.ver);
        wc.req(c.id, 0, &.{wc.popup_surface});
        wc.popup_xdg = wc.newObj(.xdg_surface, wm.ver);
        wc.req(wm.id, 2, &.{ wc.popup_xdg, wc.popup_surface });
        const pp = wc.newObj(.xdg_popup, wm.ver);
        wc.req(wc.popup_xdg, 2, &.{ pp, wc.xdg, pos });
        if (self.rng.range(0, 2) == 0) for (wc.objs) |o| if (o.kind == .seat) {
            wc.popup_grabs = true;
            wc.req(pp, 1, &.{ o.id, 1 }); // grab(seat, serial)
        };
        wc.req(wc.popup_surface, 6, &.{});
    }

    fn virtualKey(self: *Sim, wc: *Wc, key: u32) void {
        if (wc.vk == 0) {
            const mgr = wc.bind(wls.GlobalId.virtual_keyboard_manager, "zwp_virtual_keyboard_manager_v1", 1, .virtual_keyboard_manager);
            const seat = for (wc.objs) |o| {
                if (o.kind == .seat) break o.id;
            } else return;
            wc.vk = wc.newObj(.virtual_keyboard, 1);
            wc.req(mgr, 0, &.{ seat, wc.vk });
            const km = "xkb_keymap { xkb_keycodes \"evdev\" { }; };";
            const fd = memfd(km.len + 1);
            _ = linux.pwrite(fd, km, km.len + 1, 0);
            var w: wls.WlWriter = .{};
            w.putU32(1);
            w.putU32(@intCast(km.len + 1));
            wc.sendFd(w.finish(wc.vk, 0), fd);
        }
        const t: u32 = @truncate(@as(u64, @intCast(self.nowMs())));
        wc.req(wc.vk, 1, &.{ t, key, 1 });
        wc.req(wc.vk, 1, &.{ t, key, 0 });
        if (self.blocked()) self.reach.vkbd_key_blocked += 1;
    }

    /// A tiling WM's answers to the adapter's events, as segel's Malm policy
    /// gives them: configure new windows, tile mapped ones in the area the
    /// layer shell leaves free, focus the newest.
    fn policy(self: *Sim) void {
        const c = self.comp;
        var relayout = false;
        while (c.events.pop()) |ev| {
            self.ipcBroadcast();
            switch (ev.kind) {
                .window_new => c.initialConfigure(ev.id, @divTrunc(out_lw, 2), out_lh, true, false),
                .window_map => {
                    relayout = true;
                    self.focus_win = ev.id;
                },
                .window_unmap, .window_destroy => relayout = true,
                else => {},
            }
        }
        if (!relayout) return;
        const r = c.layerReserved();
        const uw = @max(1, out_lw - r[1] - r[3]);
        const uh = @max(1, out_lh - r[0] - r[2]);
        var placed: [max_wc]scene_mod.PlacedWindow = undefined;
        var n: usize = 0;
        for (c.windows) |w| {
            if (w.used and w.mapped and n < placed.len) {
                placed[n] = .{ .win_id = w.id };
                n += 1;
            }
        }
        for (placed[0..n], 0..) |*p, i| {
            const wi = @divTrunc(uw, @as(i32, @intCast(n)));
            p.x = r[3] + wi * @as(i32, @intCast(i));
            p.y = r[0];
            p.w = wi;
            p.h = uh;
        }
        c.commitLayout(placed[0..n]);
        if (self.focus_win != 0 and c.getWindowById(self.focus_win) != null) c.focusWindow(self.focus_win);
    }

    fn tick(self: *Sim) void {
        self.pumpC2s();
        if (self.blocked()) self.blocked_ticks += 1 else self.blocked_ticks = 0;
        self.comp.step(0);
        self.checkAcks();
        self.policy();
        self.ipcRead();
        // A key the server wrote before a grab began may still be in flight;
        // one sent while the grab held across two whole steps may not.
        self.pumpS2c(self.blocked_ticks >= 2 and self.blocked());
        self.clientsReact();
        self.checkLayers();
        self.checkKeyboard();
        // A staged layout waits for acks only until its deadline; a step
        // past it, the scene must have committed whatever acked or not.
        // Read on the compositor's own clock (nanoTimestamp, not now_ns).
        const comp_ms: i64 = @intCast(@divTrunc(sys.nanoTimestamp(), std.time.ns_per_ms));
        if (self.comp.scene.has_pending and comp_ms > self.comp.scene.barrier_deadline_ms + 8) self.fail(.barrier_stuck);
        self.k.clock.advanceBy(8 * std.time.ns_per_ms);
    }

    fn settle(self: *Sim, n: usize) void {
        for (0..n) |_| self.tick();
    }

    /// A window's acked serial is one its own client was sent. Another
    /// client's ack on it leaves a layout barrier or a dialog's size waiting
    /// for an ack that already came.
    fn checkAcks(self: *Sim) void {
        const wl = &self.comp.nc.wl;
        for (&self.wcs) |*wc| {
            if (!wc.used) continue;
            for (&wl.toplevels) |*tl| {
                if (tl.used and tl.client_idx == wc.ci and tl.acked_serial != 0 and std.mem.indexOfScalar(u32, &wc.sent_serials, tl.acked_serial) == null) self.fail(.ack_from_another_client);
            }
            for (&wl.popups) |*pp| {
                if (pp.used and pp.client_idx == wc.ci and pp.acked_serial != 0 and std.mem.indexOfScalar(u32, &wc.sent_serials, pp.acked_serial) == null) self.fail(.ack_from_another_client);
            }
        }
    }

    /// A configured, committed bar's exclusive zone must reach the layout
    /// within a few steps.
    fn checkLayers(self: *Sim) void {
        for (&self.wcs) |*wc| {
            if (!wc.used or wc.role != .layer or !wc.bar or wc.ack_serial == 0 or wc.bar_ticks >= 1000) continue;
            wc.bar_ticks += 1;
            if (self.comp.layerReserved()[0] >= 20) {
                self.reach.exclusive_zone_reserved += 1;
                wc.bar_ticks = 1000;
            } else if (wc.bar_ticks > 6) self.fail(.exclusive_zone_ignored);
        }
    }

    /// Who the clients were told has the keyboard, against what they asked for
    /// and the clicks they saw: at most one, nobody under the lock or the SAO
    /// (these lockers show no lock surface), an exclusive layer surface over
    /// the windows if there is one, and an on-demand one only once clicked.
    /// A client takes a few steps to map, so only a lasting fault counts.
    fn checkKeyboard(self: *Sim) void {
        const top = self.comp.nc.wl.seat.top();
        var holder: ?*Wc = null;
        var holders: usize = 0;
        var exclusive = false;
        var grab = false;
        for (&self.wcs) |*wc| {
            if (!wc.used) continue;
            if (wc.kb_focus != 0) {
                holder = wc;
                holders += 1;
            }
            if (wc.popup_grabs) grab = true;
            if (wc.role == .layer and wc.kb_mode == 1 and wc.on_layer >= 2 and wc.ack_serial != 0) exclusive = true;
        }
        const wrong = holders > 1 or
            (if (top == .lock or top == .sao) holders > 0 else if (holder) |h| blk: {
                if (h.role == .layer and (h.kb_mode == 0 or (h.kb_mode == 2 and !h.clicked))) break :blk true;
                break :blk exclusive and !grab and !(h.role == .layer and h.kb_mode == 1);
            } else exclusive or self.comp.getWindowById(self.comp.focused_win_id) != null);
        self.kb_wrong = if (wrong) self.kb_wrong + 1 else 0;
        if (self.kb_wrong > 6) self.fail(.keyboard_misplaced);
    }

    fn pick(self: *Sim, role: ?Role) ?*Wc {
        var cands: [max_wc]*Wc = undefined;
        var n: usize = 0;
        for (&self.wcs) |*wc| if (wc.used and (role == null or wc.role == role.?)) {
            cands[n] = wc;
            n += 1;
        };
        if (n == 0) return null;
        return cands[self.rng.range(0, n)];
    }

    fn movePointer(self: *Sim) void {
        const x: f64 = @floatFromInt(self.rng.range(0, @intCast(out_lw)));
        const y: f64 = @floatFromInt(self.rng.range(0, @intCast(out_lh)));
        self.comp.injectPointerMotion(x, y);
        self.comp.flushClients();
        self.map_live = true;
        self.pumpS2c(self.blocked_ticks >= 2 and self.blocked());
        self.map_live = false;
    }

    fn saoShow(self: *Sim) void {
        self.comp.nc.sao.handleLineAt("SHOW 1 sudo high abcdef12 phrase s", self.nowMs());
        self.comp.nc.syncSaoGuards();
    }

    fn saoEnd(self: *Sim) void {
        self.comp.nc.sao.handleLineAt("RESULT 1 OK", self.nowMs());
        self.comp.nc.syncSaoGuards();
    }

    /// SGTG's idle wake: the producer signals with nothing new; the frame
    /// it causes (if any) must not repaint the whole output. Lock,
    /// SAO and glides repaint everything by design, so the phase waits them out.
    fn idleWake(self: *Sim) void {
        const wc = self.pick(.sgtg) orelse return;
        if (wc.sg_writer == null or self.blocked()) return;
        self.settle(24);
        // A client can lock the session while it settles.
        if (self.blocked()) return;
        const c = self.comp;
        // A glide or drop-down ends on a full repaint (scene_state.malm), and a
        // flip can start one before any frame has told the adapter it glides.
        if (!wc.used or c.animating or c.gliding or c.was_gliding or c.scene.has_pending or c.scene.moving or c.scene.dropping) return;
        const win = for (c.windows) |w| {
            if (w.used) if (c.nc.wl.toplevel(w.tl)) |tl| if (tl.client_idx == wc.ci) break w;
        } else return;
        if (!c.nc.sgtg2.hasReadySurface(win.id) or c.scene.placed(win.id) == null) return;
        // A surface destroyed with no frame since still owes damageCommits a
        // full repaint, which the next frame pays whatever woke it; pay it
        // here so the count below holds only what the wake itself costs.
        c.nc.out.dirty = true;
        c.step(0);
        self.k.clock.advanceBy(8 * std.time.ns_per_ms);
        if (c.animating or c.gliding or c.scene.moving or c.scene.has_pending) return;
        const full0 = c.scene.perf.full_damage_frames;
        self.sgtgFrame(wc, false);
        for (0..6) |_| {
            c.step(0);
            self.k.clock.advanceBy(8 * std.time.ns_per_ms);
        }
        self.reach.sgtg_idle_wake_frame += 1;
        if (c.scene.perf.full_damage_frames != full0) self.fail(.full_repaint_on_idle_wake);
    }

    /// What Malm policy's ipc-broadcast! does: one EDN line to every subscriber.
    fn ipcBroadcast(self: *Sim) void {
        var b: [160]u8 = undefined;
        const line = std.fmt.bufPrint(&b, "{{:event :sim :n {d} :title \"sim-burst-0123456789abcdef-0123456789abcdef\"}}\n", .{self.ipc_seq}) catch unreachable;
        self.ipc_seq += 1;
        self.comp.ipc.broadcastEvent(line);
    }

    /// A burst (a workspace storm, a title spinner) big enough to fill a
    /// stalled subscriber's 256 KB queue.
    fn ipcBurst(self: *Sim) void {
        for (0..self.rng.range(500, 4000)) |_| self.ipcBroadcast();
        for (self.comp.ipc.clients) |cl| {
            if (cl.fd >= 0 and cl.subscriber and cl.dropped_events > 0) self.reach.ipc_dropped += 1;
        }
    }

    /// Connect and subscribe, or flip the subscriber between stalled and reading.
    fn ipcSubscribe(self: *Sim) void {
        const s = &self.sub;
        if (s.fd >= 0) {
            s.slow = !s.slow;
            self.k.transport.setRecvCapacity(s.fd, if (s.slow) 512 else 65536);
            return;
        }
        const path = self.comp.ipc.pathSlice();
        if (self.comp.ipc.listen_fd < 0 or path.len == 0) return;
        const fd = sys.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.NONBLOCK, 0) catch return;
        var addr: std.posix.sockaddr.un = .{ .family = std.posix.AF.UNIX, .path = @splat(0) };
        @memcpy(addr.path[0..path.len], path);
        sys.connect(fd, @ptrCast(&addr), @sizeOf(std.posix.sockaddr.un)) catch {
            sys.close(fd);
            return;
        };
        s.* = .{ .fd = fd, .slow = self.rng.range(0, 2) == 0 };
        if (s.slow) self.k.transport.setRecvCapacity(fd, 512);
        _ = sys.write(fd, ":subscribe\n") catch {};
    }

    /// Read what the subscriber may and judge each line: events in order,
    /// a gap only where an :overflow notice counts it.
    fn ipcRead(self: *Sim) void {
        for (self.comp.ipc.clients) |cl| {
            if (cl.fd >= 0 and cl.out.pending() > limits.ipc_subscriber_out_bytes_max) self.fail(.ipc_out_unbounded);
        }
        const s = &self.sub;
        if (s.fd < 0 or s.slow) return;
        while (true) {
            if (s.len == s.buf.len) return self.fail(.ipc_event_lost);
            const n = sys.read(s.fd, s.buf[s.len..]) catch |e| switch (e) {
                error.WouldBlock => return,
                else => return self.fail(.ipc_subscriber_closed),
            };
            if (n == 0) return self.fail(.ipc_subscriber_closed);
            s.len += n;
            var start: usize = 0;
            while (std.mem.indexOfScalarPos(u8, s.buf[0..s.len], start, '\n')) |nl| : (start = nl + 1) {
                self.ipcLine(s.buf[start..nl]);
            }
            std.mem.copyForwards(u8, s.buf[0 .. s.len - start], s.buf[start..s.len]);
            s.len -= start;
        }
    }

    fn ipcLine(self: *Sim, line: []const u8) void {
        const s = &self.sub;
        const num = struct {
            fn after(l: []const u8, key: []const u8) ?u64 {
                const i = std.mem.indexOf(u8, l, key) orelse return null;
                const rest = l[i + key.len ..];
                const end = std.mem.indexOfNone(u8, rest, "0123456789") orelse rest.len;
                return std.fmt.parseInt(u64, rest[0..end], 10) catch null;
            }
        };
        if (num.after(line, ":overflow :dropped ")) |d| {
            self.reach.ipc_overflow_notice += 1;
            if (s.next) |*nx| nx.* += d;
        } else if (num.after(line, ":event :sim :n ")) |k| {
            if (s.next) |nx| if (k != nx) self.fail(.ipc_event_lost);
            s.next = k + 1;
        }
    }

    fn typing(self: *Sim) ?*Wc {
        for (&self.wcs) |*wc| if (wc.used and wc.role == .toplevel and wc.kb_focus != 0) return wc;
        return null;
    }

    /// A picker is clicked, so it has the keyboard, and dies; the next one
    /// gets its slots and ids but not its click.
    fn replaceClickedPicker(self: *Sim) void {
        if (self.blocked()) return;
        self.pick_on_demand = true;
        defer self.pick_on_demand = false;
        const wc = self.connect(.layer) orelse return;
        self.settle(4);
        self.movePointer();
        self.comp.injectPointerButton(0x110, true);
        self.comp.injectPointerButton(0x110, false);
        self.settle(2);
        self.disconnect(wc);
        self.settle(1);
        _ = self.connect(.layer);
        self.settle(12);
    }

    fn act(self: *Sim) void {
        switch (self.rng.range(0, 17)) {
            0, 1 => _ = self.connect(.toplevel),
            2 => _ = self.connect(.sgtg),
            3 => _ = self.connect(.layer),
            4 => if (self.pick(.locker) == null) {
                _ = self.connect(.locker);
            },
            // slurp: a full-screen picker that comes and goes in one breath,
            // its successor landing in the slot (and ids) it left.
            5 => if (self.pick(.layer)) |wc| {
                self.disconnect(wc);
                self.settle(1);
                _ = self.connect(.layer);
            },
            6 => if (self.pick(null)) |wc| self.disconnect(wc),
            7, 8 => self.movePointer(),
            9 => {
                self.comp.injectPointerButton(0x110, true);
                self.comp.injectPointerButton(0x110, false);
            },
            10 => if (self.pick(null)) |wc| self.virtualKey(wc, @intCast(self.rng.range(1, 60))),
            11 => switch (self.rng.range(0, 3)) {
                0 => self.comp.setOverlayGrab(!self.comp.nc.wl.seat.overlay),
                1 => if (self.comp.nc.wl.seat.sao) self.saoEnd() else self.saoShow(),
                else => if (self.pick(.locker)) |wc| if (wc.lock != 0) {
                    wc.req(wc.lock, 2, &.{}); // unlock_and_destroy
                    wc.lock = 0;
                },
            },
            // A grab counts only from the client with the keyboard.
            12 => if (self.typing() orelse self.pick(.toplevel)) |wc| self.openPopup(wc),
            13 => self.ipcSubscribe(),
            14 => self.ipcBurst(),
            15 => self.replaceClickedPicker(),
            else => self.idleWake(),
        }
        if (self.blocked()) self.reach.sao_blocked_step += 1;
    }

    pub fn init(self: *Sim, k: *sim.SimKernel, comp: *na.Compositor, seed: u64) !void {
        self.* = .{ .k = k, .comp = comp, .rng = sim.RngTree.init(seed) };
        try comp.init(.sim, out_lw, out_lh, 1.0);
    }

    pub fn deinit(self: *Sim) void {
        for (&self.wcs) |*wc| if (wc.used) self.disconnect(wc);
        if (self.sub.fd >= 0) sys.close(self.sub.fd);
        self.comp.deinit();
    }

    pub fn run(self: *Sim, steps: u32) void {
        self.settle(2);
        for (0..steps) |_| {
            self.act();
            self.settle(@intCast(self.rng.range(1, 4)));
            if (self.violation != .none) return;
        }
    }

    /// What a replay must reproduce: every byte the server sent and the
    /// compositor's damage history.
    pub fn digest(self: *const Sim) u64 {
        var h = std.hash.Wyhash.init(0);
        h.update(std.mem.asBytes(&self.reach));
        h.update(std.mem.asBytes(&self.violation));
        h.update(std.mem.asBytes(&self.comp.scene.perf.full_damage_frames));
        h.update(std.mem.asBytes(&self.comp.scene.perf.partial_damage_frames));
        h.update(std.mem.asBytes(&self.wire_hash));
        return h.final();
    }
};

/// The compositor claims a socket and its SGTG and IPC paths under
/// XDG_RUNTIME_DIR: a private directory keeps a test from taking a live
/// session's wayland-N.
fn privateRuntimeDir() void {
    const S = struct {
        var done = false;
        var buf: [64]u8 = undefined;
    };
    if (S.done) return;
    const len = (std.fmt.bufPrint(&S.buf, "/tmp/segel-sim-{d}", .{linux.getpid()}) catch unreachable).len;
    S.buf[len] = 0;
    const dir = S.buf[0..len :0];
    _ = linux.mkdir(dir, 0o700);
    _ = setenv("XDG_RUNTIME_DIR", dir, 1);
    S.done = true;
}

pub const SeedResult = struct { violation: Violation, reach: Reach, digest: u64 };

pub fn runSeed(seed: u64, steps: u32) !SeedResult {
    privateRuntimeDir();
    const k = try sim.SimKernel.init(std.testing.allocator, .{ .root_seed = seed, .profile = sim.FaultProfile.clean(), .trace_capacity = 64 });
    defer k.deinit();
    k.bind();
    defer k.unbind();
    const comp = try std.heap.page_allocator.create(na.Compositor);
    defer std.heap.page_allocator.destroy(comp);
    comp.* = .{};
    const s = try std.heap.page_allocator.create(Sim);
    defer std.heap.page_allocator.destroy(s);
    try s.init(k, comp, seed);
    defer s.deinit();
    s.run(steps);
    const perf = comp.scene.perf;
    s.reach.barrier_timeout = perf.barriers_timed_out;
    s.reach.barrier_commit = perf.barriers_committed - perf.barriers_timed_out;
    return .{ .violation = s.violation, .reach = s.reach, .digest = s.digest() };
}

// -Dsim-seeds (default 16) and -Dsim-seed-base choose the seeds, so guix's
// sim-hunter sweeps fresh ones nightly and one flag pair replays a failure.
// Each seed runs the whole compositor for 160 steps: the gate's 16 hit every
// reach target and catch every test/sim_mutants regression.
const dst_seed0: u64 = 0x5e6e1;
const dst_steps: u32 = 160;
/// Fewer seeds (a replay) cannot promise every transition.
const dst_reach_min_seeds: u32 = 16;
/// A seed costs seconds, so sim-hunter's -Dsim-seeds=200000 would outlive its
/// 5400 s kill and report nothing: a sweep stops at this wall-clock budget
/// instead, and the seeds it did run (each one deterministic) still replay.
const dst_sweep_budget_ns: u64 = 3000 * std.time.ns_per_s;

test "real compositor DST: seeds hold every wire invariant and reach each server transition" {
    var reach: Reach = .{};
    const base = sim_options.seed_base;
    // Real time: runSeed binds the simulated clock only while a seed runs.
    const t0 = sys.monotonicNs();
    var ran: u32 = 0;
    for (0..sim_options.seeds) |i| {
        if (sys.monotonicNs() - t0 > dst_sweep_budget_ns) break;
        ran += 1;
        const seed: u64 = dst_seed0 + base + i;
        // sim-hunter's parse-failure reads these two lines' shape.
        const r = runSeed(seed, dst_steps) catch |e| {
            std.debug.print("sim-hunter: segel seed {d} (seed-base {d}) failed: {s}\n", .{ seed, base, @errorName(e) });
            return e;
        };
        if (r.violation != .none) {
            std.debug.print("sim-hunter: segel seed {d} (seed-base {d}) violation {s}\n", .{ seed, base, @tagName(r.violation) });
            std.debug.print("segel DST: seed {d} violated {s}; replay: zig build sim-test -Dsim-seed-base={d} -Dsim-seeds=1\n", .{ seed, @tagName(r.violation), base + i });
            return error.InvariantViolated;
        }
        reach.add(r.reach);
    }
    std.debug.print("segel DST reach over {d} seeds: {any}\n", .{ ran, reach });
    if (ran < dst_reach_min_seeds) return;
    inline for (@typeInfo(Reach).@"struct".field_names) |n| {
        if (@field(reach, n) == 0) {
            std.debug.print("segel DST: unreached {s}\n", .{n});
            return error.Unreached;
        }
    }
}

test "real compositor DST: a seed replays to the same wire and damage digest" {
    for (0..2) |i| {
        const seed: u64 = 0xd1e7 + i;
        const a = try runSeed(seed, 96);
        const b = try runSeed(seed, 96);
        try std.testing.expectEqual(a.digest, b.digest);
    }
}

const CursorReach = struct {
    idle_hid: u64 = 0,
    kept_just_before_timeout: u64 = 0,
    tiny_motion_after_idle: u64 = 0,
    tiny_motion_after_typing: u64 = 0,
    typing_hid: u64 = 0,
    shown_while_locked: u64 = 0,
    timeout_off_long_wait: u64 = 0,
};

/// One random session of motion, clicks, typing, locking and waiting on the
/// real compositor. The model knows only the promise: the cursor hides once
/// nothing moved it for the timeout, or on typing; any motion ends an idle
/// hide, 1.5 px of travel ends a typing one, and a click ends either.
fn cursorSeed(seed: u64, reach: *CursorReach) !void {
    privateRuntimeDir();
    const k = try sim.SimKernel.init(std.testing.allocator, .{ .root_seed = seed, .profile = sim.FaultProfile.clean(), .trace_capacity = 64 });
    defer k.deinit();
    k.bind();
    defer k.unbind();
    const comp = try std.heap.page_allocator.create(na.Compositor);
    defer std.heap.page_allocator.destroy(comp);
    comp.* = .{};
    const s = try std.heap.page_allocator.create(Sim);
    defer std.heap.page_allocator.destroy(s);
    try s.init(k, comp, seed);
    defer s.deinit();
    // A focused window, so typing has a client to go to.
    _ = s.connect(.toplevel);
    s.settle(40);

    var rng = s.rng.fork("cursor");
    const timeouts = [_]i32{ 3000, 3000, 3000, 1, 0, 60000 };
    const timeout: i64 = timeouts[@intCast(rng.range(0, timeouts.len))];
    comp.setCursor(.{ .hide_idle_ms = @intCast(timeout) });
    comp.injectPointerMotion(160, 100);

    const Hid = enum { no, idle, typing };
    var hid: Hid = .no;
    var travel: f32 = 0;
    var last: i64 = simMs();
    var weights: [5]u64 = undefined;
    for (&weights) |*w| w.* = rng.range(0, 6);
    weights[0] += 1; // waiting is what the timeout is about
    var total: u64 = 0;
    for (weights) |w| total += w;
    const lens = [_]u64{ 8, 40, 200 };
    const steps = rng.range(1, lens[@intCast(rng.range(0, lens.len))]);
    for (0..steps) |step| {
        var roll = rng.range(0, total);
        var op: usize = 0;
        while (roll >= weights[op]) : (op += 1) roll -= weights[op];
        const locked = comp.nc.wl.seat.locked;
        const input = comp.nc.policy.?.input;
        const ctx = comp.nc.policy.?.ctx;
        switch (op) {
            0 => {
                // Up to the timeout's edge from the last motion, or a menu entry.
                const waits = [_]i64{ 0, 1, 8, 500, 2999, 3000, 3001, 10000 };
                const edge = last + timeout - simMs() + @as(i64, @intCast(rng.range(0, 3))) - 1;
                const ms = if (rng.range(0, 2) == 0 and edge > 0) edge else waits[@intCast(rng.range(0, waits.len))];
                k.clock.advanceBy(@intCast(ms * std.time.ns_per_ms));
                if (timeout == 0 and ms == 10000) reach.timeout_off_long_wait += 1;
            },
            1 => {
                // Dyadic, so the model and the compositor add travel exactly.
                const dists = [_]f32{ 0, 0.25, 0.5, 1, 1.5, 2, 40 };
                const d = dists[@intCast(rng.range(0, dists.len))];
                const sign: f32 = if (comp.nc.cursor_x > 160) -1 else 1;
                input(ctx, &.{.{ .pointer_motion = .{ .dx = d * sign, .dy = 0 } }});
                travel += d;
                if (d > 0 and d < 1.5 and hid == .idle) reach.tiny_motion_after_idle += 1;
                if (d > 0 and travel < 1.5 and hid == .typing) reach.tiny_motion_after_typing += 1;
                const shows = switch (hid) {
                    .no => true,
                    .idle => d > 0,
                    .typing => travel >= 1.5,
                };
                if (shows) {
                    if (hid != .no and locked) reach.shown_while_locked += 1;
                    hid = .no;
                    last = simMs();
                }
            },
            2 => {
                input(ctx, &.{ .{ .pointer_button = .{ .button = 0x110, .pressed = true } }, .{ .pointer_button = .{ .button = 0x110, .pressed = false } } });
                hid = .no;
                last = simMs();
            },
            3 => {
                input(ctx, &.{ .{ .key = .{ .evdev_code = 30, .pressed = true, .keysym = 'a', .codepoint = 'a', .mods = 0 } }, .{ .key = .{ .evdev_code = 30, .pressed = false, .keysym = 'a', .codepoint = 0, .mods = 0 } } });
                if (!locked) {
                    hid = .typing;
                    travel = 0;
                    reach.typing_hid += 1;
                }
            },
            else => comp.nc.wl.setLocked(!locked),
        }
        comp.step(0);
        const idle_ms = simMs() - last;
        if (hid == .no and timeout > 0) {
            if (idle_ms >= timeout) {
                hid = .idle;
                reach.idle_hid += 1;
            } else if (idle_ms == timeout - 1) reach.kept_just_before_timeout += 1;
        }
        if (comp.cursor_hidden != (hid != .no)) {
            std.debug.print("segel cursor: seed {d} step {d} op {d} timeout {d} idle {d} ms locked {}: model {s}, compositor hidden {}\n", .{ seed, step, op, timeout, idle_ms, locked, @tagName(hid), comp.cursor_hidden });
            return error.CursorVisibilityWrong;
        }
    }
}

const SeatReach = struct {
    agent_key_delivered: u64 = 0,
    agent_pointer_moved: u64 = 0,
    agent_click: u64 = 0,
    dropped_preempted: u64 = 0,
    dropped_unarmed: u64 = 0,
    dropped_blocked: u64 = 0,
    preempted_by_key: u64 = 0,
    preempted_by_pointer: u64 = 0,
    preempted_by_still_finger: u64 = 0,
    preempted_while_blocked: u64 = 0,
    /// The agent acted right after the person, with no step between them.
    raced_same_step: u64 = 0,
    sync_ignored: u64 = 0,
    virtual_ignored: u64 = 0,
    rearmed: u64 = 0,
    marks_cleared: u64 = 0,
    marks_kept: u64 = 0,
};

const code_agent: u16 = 30;
const code_person: u16 = 31;
const code_virtual: u16 = 48;
const code_esc: u16 = 1;

/// One random race for the seat on the real compositor: the person's raw
/// evdev events, the agent's calls, a client's virtual keyboard, a grab and
/// marks, with zero or more steps between them. The model knows the promise:
/// the agent's input lands exactly while the seat is armed, untouched since,
/// and no grab is up.
fn seatSeed(seed: u64, reach: *SeatReach) !void {
    privateRuntimeDir();
    const k = try sim.SimKernel.init(std.testing.allocator, .{ .root_seed = seed, .profile = sim.FaultProfile.clean(), .trace_capacity = 64 });
    defer k.deinit();
    k.bind();
    defer k.unbind();
    const comp = try std.heap.page_allocator.create(na.Compositor);
    defer std.heap.page_allocator.destroy(comp);
    comp.* = .{};
    const s = try std.heap.page_allocator.create(Sim);
    defer std.heap.page_allocator.destroy(s);
    try s.init(k, comp, seed);
    defer s.deinit();
    _ = s.connect(.toplevel);
    s.settle(40);
    const wc = s.typing() orelse return error.NoFocusedClient;

    var rng = s.rng.fork("seat");
    var weights: [9]u64 = undefined;
    for (&weights) |*w| w.* = rng.range(0, 6);
    weights[0] += 1;
    weights[3] += 1;
    var total: u64 = 0;
    for (weights) |w| total += w;

    var active = false;
    var preempted = false;
    var marks: usize = 0;
    var touched = false;
    var agent_presses: u32 = 0;
    for (0..rng.range(1, 80)) |step| {
        var roll = rng.range(0, total);
        var op: usize = 0;
        while (roll >= weights[op]) : (op += 1) roll -= weights[op];
        const seat = comp.nc.wl.seat;
        const blocked = seat.locked or seat.sao or seat.overlay;
        const lands = active and !preempted and !blocked;
        // tick only samples the grab, so one that ends and is retaken between
        // two ticks would look unbroken, and a key let through in the gap a leak.
        if (!s.blocked()) s.blocked_ticks = 0;
        var ok = true;
        switch (op) {
            0 => {
                if (active and preempted) reach.rearmed += 1;
                comp.router.setAgentSeat(true);
                active = true;
                preempted = false;
            },
            1 => if (rng.range(0, 3) == 0) {
                comp.router.setAgentSeat(false);
                active = false;
            },
            2 => {
                const E = evdev.InputEvent;
                const what = rng.range(0, 5);
                const ms: i64 = @intCast(rng.range(0, 1000));
                const code: u16 = if (rng.range(0, 3) == 0) code_esc else code_person;
                const down: E = .{ .tv_usec = ms, .type = evdev.EV_KEY, .code = code, .value = 1 };
                const up: E = .{ .tv_usec = ms, .type = evdev.EV_KEY, .code = code, .value = 0 };
                const syn: E = .{ .tv_usec = ms, .type = evdev.EV_SYN };
                const rel: E = .{ .tv_usec = ms, .type = evdev.EV_REL, .code = evdev.REL_X, .value = 1 };
                // ABS_MT_SLOT: a finger the decoder has nothing to say about.
                const still: E = .{ .tv_usec = ms, .type = evdev.EV_ABS, .code = 0x2f, .value = 0 };
                switch (what) {
                    0 => _ = comp.injectEvdevEvents(.keyboard, &.{ down, syn, up, syn }),
                    1 => _ = comp.injectEvdevEvents(.keyboard, &.{ up, syn }),
                    2 => _ = comp.injectEvdevEvents(.mouse, &.{ rel, syn }),
                    3 => {
                        const n = comp.injectEvdevEvents(.touchpad, &.{ still, syn });
                        if (n == 0 and active and !preempted) reach.preempted_by_still_finger += 1;
                    },
                    else => {
                        _ = comp.injectEvdevEvents(.keyboard, &.{syn});
                        if (active and !preempted) reach.sync_ignored += 1;
                    },
                }
                if (what < 4) {
                    if (active and !preempted) {
                        if (what < 2) reach.preempted_by_key += 1 else reach.preempted_by_pointer += 1;
                        if (blocked) reach.preempted_while_blocked += 1;
                    }
                    if (active) preempted = true;
                    touched = true;
                }
                if (what == 0 and code == code_esc) {
                    if (marks > 0) reach.marks_cleared += 1;
                    marks = 0;
                } else if (marks > 0) reach.marks_kept += 1;
            },
            3 => {
                ok = comp.agentKey(0, code_agent) == lands;
                if (lands) {
                    agent_presses += 1;
                    reach.agent_key_delivered += 1;
                }
            },
            4 => {
                const before = [2]f32{ comp.nc.cursor_x, comp.nc.cursor_y };
                const to = [2]f32{ @floatFromInt(rng.range(0, out_lw)), @floatFromInt(rng.range(0, out_lh)) };
                ok = comp.agentPointer(to[0], to[1]) == lands;
                const want = if (lands) to else before;
                ok = ok and comp.nc.cursor_x == want[0] and comp.nc.cursor_y == want[1];
                if (lands) reach.agent_pointer_moved += 1;
            },
            5 => {
                const seq = comp.ptr_buttons;
                ok = comp.agentClick(0x110) == lands and comp.ptr_buttons == seq;
                if (lands) reach.agent_click += 1;
            },
            6 => {
                s.virtualKey(wc, code_virtual);
                s.settle(2);
                touched = false;
                if (active and !preempted) reach.virtual_ignored += 1;
            },
            7 => switch (rng.range(0, 2)) {
                0 => comp.setOverlayGrab(!comp.nc.wl.seat.overlay),
                else => if (comp.nc.wl.seat.sao) s.saoEnd() else s.saoShow(),
            },
            else => {
                marks = @intCast(rng.range(0, 65));
                comp.setAnnotations(@as([64]annotations.Annotation, @splat(.{ .kind = .ring, .p = .{ 50, 50, 20, 0 } }))[0..marks]);
            },
        }
        if (op >= 3 and op <= 5) {
            if (touched and active) reach.raced_same_step += 1;
            if (!lands) {
                if (!active) reach.dropped_unarmed += 1 else if (preempted) reach.dropped_preempted += 1 else reach.dropped_blocked += 1;
            }
        }
        if (rng.range(0, 2) == 0) {
            s.settle(1);
            touched = false;
        }
        if (!ok or s.violation != .none or comp.router.agent_seat_active != active or comp.router.human_preempted != preempted or comp.annotations.len != marks) {
            std.debug.print("segel seat: seed {d} step {d} op {d}: model active {} preempted {} lands {} marks {d}; compositor active {} preempted {} marks {d}, call as modelled {}, wire {s}\n", .{ seed, step, op, active, preempted, lands, marks, comp.router.agent_seat_active, comp.router.human_preempted, comp.annotations.len, ok, @tagName(s.violation) });
            return error.SeatWrong;
        }
    }
    s.settle(8);
    if (s.presses[code_agent] != agent_presses) {
        std.debug.print("segel seat: seed {d}: {d} agent keys landed, clients were sent {d}\n", .{ seed, agent_presses, s.presses[code_agent] });
        return error.SeatWrong;
    }
}

test "agent seat: any evdev event preempts it at once and only an armed, untouched seat's input lands (T820)" {
    // -Dsim-seed-base=N -Dsim-seeds=1 replays the seed a failure prints.
    var reach: SeatReach = .{};
    const n = @as(u64, sim_options.seeds) * 8;
    for (0..n) |i| try seatSeed(sim_options.seed_base + i, &reach);
    std.debug.print("segel seat reach over {d} seeds: {any}\n", .{ n, reach });
    if (sim_options.seeds < dst_reach_min_seeds) return;
    inline for (@typeInfo(SeatReach).@"struct".field_names) |f| {
        if (@field(reach, f) == 0) {
            std.debug.print("segel seat: unreached {s}\n", .{f});
            return error.Unreached;
        }
    }
}

/// The compositor's own clock, as it reads it.
fn simMs() i64 {
    return @intCast(@divTrunc(sys.nanoTimestamp(), std.time.ns_per_ms));
}

test "cursor: hides after the idle timeout or on typing, and motion shows it again, locked or not (T755)" {
    // -Dsim-seed-base=N -Dsim-seeds=1 replays the seed a failure prints.
    var reach: CursorReach = .{};
    const n = @as(u64, sim_options.seeds) * 8;
    for (0..n) |i| try cursorSeed(sim_options.seed_base + i, &reach);
    std.debug.print("segel cursor reach over {d} seeds: {any}\n", .{ n, reach });
    if (sim_options.seeds < dst_reach_min_seeds) return;
    inline for (@typeInfo(CursorReach).@"struct".field_names) |f| {
        if (@field(reach, f) == 0) {
            std.debug.print("segel cursor: unreached {s}\n", .{f});
            return error.Unreached;
        }
    }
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
    try srv.start("/sim/segel.sock");
    defer srv.stop();

    // Connect a slow subscriber over SimTransport with tight 512B receive cap.
    const cli = try sys.socket(std.os.linux.AF.UNIX, std.os.linux.SOCK.STREAM | std.os.linux.SOCK.NONBLOCK, 0);
    defer sys.close(cli);
    var addr: std.posix.sockaddr.un = .{ .family = std.posix.AF.UNIX, .path = @splat(0) };
    const path = "/sim/segel.sock";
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

    // Simulated roder server (actor 1).
    const roder_srv = try k.transport.socket(1, std.os.linux.AF.UNIX, std.os.linux.SOCK.STREAM | std.os.linux.SOCK.NONBLOCK);
    try k.transport.bindPath(roder_srv, "/sim/roder.sock");
    try k.transport.listen(roder_srv, 4);

    // Real Malm-compiled RoderClient (actor 2) writes focus updates through virke.sys!
    k.transport.active_actor = 2;
    var rc = roder_mod.RoderClient.init("/sim/roder.sock");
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
    try k.transport.bindPath(roder_srv2, "/sim/roder.sock");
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

test "T748: wrapping serialPending and dialog resize reporting across activation configures and late dialog constraints" {
    // 1. Wrapping serialPending handles u32 wrap-around cleanly.
    try std.testing.expect(!na.Compositor.serialPending(0, 0));
    try std.testing.expect(na.Compositor.serialPending(1, 0));
    try std.testing.expect(!na.Compositor.serialPending(1, 1));
    try std.testing.expect(!na.Compositor.serialPending(1, 2));
    try std.testing.expect(na.Compositor.serialPending(1, 0xffff_ffff));
    try std.testing.expect(!na.Compositor.serialPending(0xffff_ffff, 1));

    // 2. Late set_parent / min==max re-evaluates w.dialog on commit, and drawn-size changes
    //    report :window_size even when an activation-only configure is in flight.
    const alloc = std.testing.allocator;
    const k = try sim.SimKernel.init(alloc, .{
        .root_seed = 0x748,
        .profile = sim.FaultProfile.clean(),
        .trace_capacity = 64,
    });
    defer k.deinit();
    k.bind();
    defer k.unbind();

    const comp = try alloc.create(na.Compositor);
    defer alloc.destroy(comp);
    try comp.init(.sim, 1600, 1000, 1.0);
    defer comp.deinit();

    var sv: [2]i32 = undefined;
    try std.testing.expectEqual(@as(usize, 0), linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0, &sv));
    defer _ = linux.close(sv[1]);
    _ = comp.nc.wl.addClientFd(sv[0]) orelse return error.NoSlot;

    const sendReq = struct {
        fn raw(fd: i32, obj: u32, op: u16, words: []const u32) void {
            var w: wls.WlWriter = .{};
            for (words) |v| w.putU32(v);
            const b = w.finish(obj, op);
            _ = linux.sendto(fd, b.ptr, b.len, linux.MSG.NOSIGNAL, null, 0);
        }
        fn bindGlobal(fd: i32, reg_id: u32, gname: u32, iface: []const u8, ver: u32, new_id: u32) void {
            var w: wls.WlWriter = .{};
            w.putU32(gname);
            w.putString(iface);
            w.putU32(ver);
            w.putU32(new_id);
            const b = w.finish(reg_id, 0);
            _ = linux.sendto(fd, b.ptr, b.len, linux.MSG.NOSIGNAL, null, 0);
        }
        fn sendFd(fd: i32, bytes: []const u8, pass_fd: i32) void {
            var iov = [_]std.posix.iovec_const{.{ .base = bytes.ptr, .len = bytes.len }};
            const CmsgHdr = extern struct { len: usize, level: i32, type: i32 };
            var cbuf: [@sizeOf(CmsgHdr) + @sizeOf(i32) + 8]u8 align(@alignOf(CmsgHdr)) = @splat(0);
            const hdr: *CmsgHdr = @ptrCast(&cbuf);
            hdr.* = .{ .len = @sizeOf(CmsgHdr) + @sizeOf(i32), .level = linux.SOL.SOCKET, .type = linux.SCM.RIGHTS };
            @memcpy(cbuf[@sizeOf(CmsgHdr) .. @sizeOf(CmsgHdr) + @sizeOf(i32)], std.mem.asBytes(&pass_fd));
            const msg = linux.msghdr_const{
                .name = null,
                .namelen = 0,
                .iov = &iov,
                .iovlen = 1,
                .control = &cbuf,
                .controllen = @sizeOf(CmsgHdr) + @sizeOf(i32),
                .flags = 0,
            };
            _ = linux.sendmsg(fd, &msg, linux.MSG.NOSIGNAL);
        }
    };

    sendReq.raw(sv[1], 1, 1, &.{2}); // get_registry(2)
    sendReq.bindGlobal(sv[1], 2, wls.GlobalId.compositor, "wl_compositor", 4, 3);
    sendReq.bindGlobal(sv[1], 2, wls.GlobalId.xdg_wm_base, "xdg_wm_base", 2, 4);
    sendReq.bindGlobal(sv[1], 2, wls.GlobalId.shm, "wl_shm", 1, 5);
    const pool_fd = memfd(600 * 600 * 4);
    defer _ = linux.close(pool_fd);
    {
        var w: wls.WlWriter = .{};
        w.putU32(6);
        w.putU32(600 * 600 * 4);
        sendReq.sendFd(sv[1], w.finish(5, 0), pool_fd); // create_pool(6)
    }
    sendReq.raw(sv[1], 6, 0, &.{ 7, 0, 200, 150, 200 * 4, 0 }); // buffer(7): 200x150
    sendReq.raw(sv[1], 6, 0, &.{ 8, 0, 320, 240, 320 * 4, 0 }); // buffer(8): 320x240
    sendReq.raw(sv[1], 3, 0, &.{10}); // surface(10)
    sendReq.raw(sv[1], 4, 2, &.{ 11, 10 }); // xdg_surface(11)
    sendReq.raw(sv[1], 11, 1, &.{12}); // xdg_toplevel(12)
    sendReq.raw(sv[1], 10, 6, &.{}); // initial commit
    comp.step(0);
    var wid: u64 = 0;
    while (comp.events.pop()) |ev| if (ev.kind == .window_new) {
        wid = ev.id;
    };
    try std.testing.expect(wid != 0);
    comp.initialConfigure(wid, 0, 0, false, false);
    const tl0 = &comp.nc.wl.toplevels[0];
    // Map without set_parent or min/max (not a dialog at map time).
    sendReq.raw(sv[1], 11, 4, &.{tl0.last_configure_serial}); // ack_configure
    sendReq.raw(sv[1], 10, 1, &.{ 7, 0, 0 }); // attach 200x150
    sendReq.raw(sv[1], 10, 6, &.{}); // commit
    comp.step(0);
    while (comp.events.pop()) |_| {}
    // Set parent after first map and commit -> w.dialog becomes true and reports 200x150!
    sendReq.raw(sv[1], 12, 1, &.{99}); // xdg_toplevel.set_parent(99)
    sendReq.raw(sv[1], 10, 6, &.{}); // commit
    comp.step(0);
    var saw_200 = false;
    while (comp.events.pop()) |ev| if (ev.kind == .window_size and ev.id == wid and ev.a == 200 and ev.b == 150) {
        saw_200 = true;
    };
    try std.testing.expect(saw_200);
    // Trigger an unrelated activation configure (leaves resize_serial untouched) and DO NOT ack it.
    comp.focusWindow(wid);
    try std.testing.expect(na.Compositor.configureInFlight(&comp.windows[0], tl0));
    try std.testing.expect(!na.Compositor.resizeInFlight(&comp.windows[0], tl0));
    // Client draws new size 320x240 while activation configure is still in flight -> must report :window_size!
    sendReq.raw(sv[1], 10, 1, &.{ 8, 0, 0 });
    sendReq.raw(sv[1], 10, 6, &.{});
    comp.step(0);
    var saw_320 = false;
    while (comp.events.pop()) |ev| if (ev.kind == .window_size and ev.id == wid and ev.a == 320 and ev.b == 240) {
        saw_320 = true;
    };
    try std.testing.expect(saw_320);

    // 3. held_us is owned per Compositor (not process-global) and resets cleanly on deinit.
    comp.advanceClock(250);
    try std.testing.expect(comp.held_us != null);
    const other = try alloc.create(na.Compositor);
    defer alloc.destroy(other);
    other.* = .{};
    try std.testing.expect(other.held_us == null);
    comp.deinit();
    try std.testing.expect(comp.held_us == null);
    // Re-init for outer defer comp.deinit() to be a safe no-op.
    try comp.init(.sim, 1600, 1000, 1.0);
}
