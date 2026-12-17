//! Pure Zig + Malm Native Compositor Runtime (`-Dbackend=native`).
//!
//! Unites the zero-C-library stack on a single Linux `epoll` loop:
//!   - `native/wl_server.zig`     (Wayland wire server + SCM_RIGHTS + Phoenix)
//!   - `native/drm_dcp.zig`       (Direct DRM/KMS atomic + Apple M1 DCP 2-plane)
//!   - `native/session.zig`       (Direct seatd client + netlink hotplug)
//!   - `input/evdev.zig`          (Direct evdev + Force Touch + US/SE keymap)
//!   - `render/sgtg2_pool.zig`    (SGTG v2 slabs via backend-neutral `FdWatcher`)
//!   - `render/scene.zig` + `clip`(Window layout, configure barriers, partial damage)
//!   - `hotswap.zig`              (Pure-Zig signal-safe rollback)
//!
//! Zero wlroots, zero libwayland-server, zero libinput, zero libxkbcommon,
//! zero pixman-1, zero libdrm, zero C source files, and compiles with `link_libc = false`.
const std = @import("std");
const linux = std.os.linux;
const sgtg2 = @import("sgtg2");
const wl_server = @import("../native/wl_server.zig");
const drm_dcp = @import("../native/drm_dcp.zig");
const session = @import("../native/session.zig");
const evdev = @import("../input/evdev.zig");
const touchpad = @import("../input/touchpad.zig");
const keymap = @import("../input/keymap_malm.zig");
const sgtg2_pool = @import("../render/sgtg2_pool.zig");
const scene_mod = @import("../render/scene.zig");
const clip = @import("../render/clip.zig");
const hotswap = @import("../hotswap.zig");

pub const Config = struct {
    output_w: i32 = 2560,
    output_h: i32 = 1600,
    output_scale: i32 = 2,
    output_scale_120: u32 = 240,
    wayland_sock_path: ?[]const u8 = null,
    sgtg2_sock_path: ?[]const u8 = null,
    seatd_sock_path: ?[]const u8 = null,
    drm_card_path: []const u8 = "/dev/dri/card0",
    layout: keymap.Layout = .us,
    natural_scroll: bool = true,
    pointer_speed: f32 = 0.0,
};

pub const StepStats = struct {
    epoll_events: usize = 0,
    input_events: usize = 0,
    drm_events: usize = 0,
    sgtg2_woke: bool = false,
    session_changed: bool = false,
    active_toplevels: usize = 0,
    frame_number: u64 = 0,
};

pub const EpollFdWatcher = struct {
    epoll_fd: i32 = -1,
    registered_count: usize = 0,
    removed_count: usize = 0,

    pub fn watcher(self: *EpollFdWatcher) sgtg2_pool.FdWatcher {
        return .{
            .ctx = @ptrCast(self),
            .addFd = addFdCb,
            .removeFd = removeFdCb,
        };
    }

    fn addFdCb(ctx: ?*anyopaque, fd: i32) sgtg2_pool.WatchHandle {
        const self: *EpollFdWatcher = @ptrCast(@alignCast(ctx orelse return null));
        if (self.epoll_fd < 0 or fd < 0) return null;
        var ev: linux.epoll_event = .{
            .events = linux.EPOLL.IN | linux.EPOLL.ERR | linux.EPOLL.HUP,
            .data = .{ .fd = fd },
        };
        _ = linux.epoll_ctl(self.epoll_fd, linux.EPOLL.CTL_ADD, fd, &ev);
        self.registered_count += 1;
        return @ptrFromInt(@as(usize, @intCast(fd)) + 1);
    }

    fn removeFdCb(ctx: ?*anyopaque, fd: i32, _: sgtg2_pool.WatchHandle) void {
        const self: *EpollFdWatcher = @ptrCast(@alignCast(ctx orelse return));
        if (self.epoll_fd < 0 or fd < 0) return;
        _ = linux.epoll_ctl(self.epoll_fd, linux.EPOLL.CTL_DEL, fd, null);
        self.removed_count += 1;
    }
};

pub const NativeCompositor = struct {
    epoll_fd: i32 = -1,
    sgtg2_watcher: EpollFdWatcher = .{},
    wl: wl_server.NativeWaylandServer = .{},
    drm: drm_dcp.DrmDevice = .{},
    drm_dev_id: i32 = -1,
    seat: session.SeatdClient = .{},
    hotplug: session.HotplugMonitor = .{},
    evdev_mgr: evdev.EvdevManager = .{},
    sgtg2: sgtg2_pool.Sgtg2Pool = .{},
    scene: scene_mod.Scene = .{},

    tp_cfg: touchpad.Config = .{},
    user_speed: f32 = 0.0,
    natural_scroll: bool = true,
    session_active: bool = true,
    running: bool = true,

    cursor_x: f32 = 640.0,
    cursor_y: f32 = 400.0,
    frame_count: u64 = 0,
    last_page_flip_seq: u32 = 0,
    watched_client_fds: [wl_server.MAX_CLIENTS]i32 = @splat(-1),
    last_layout_hash: u64 = 0,

    fn epollAdd(self: *const NativeCompositor, fd: i32) void {
        if (self.epoll_fd < 0 or fd < 0) return;
        var ev: linux.epoll_event = .{
            .events = linux.EPOLL.IN | linux.EPOLL.ERR | linux.EPOLL.HUP,
            .data = .{ .fd = fd },
        };
        _ = linux.epoll_ctl(self.epoll_fd, linux.EPOLL.CTL_ADD, fd, &ev);
    }

    fn epollDel(self: *const NativeCompositor, fd: i32) void {
        if (self.epoll_fd < 0 or fd < 0) return;
        _ = linux.epoll_ctl(self.epoll_fd, linux.EPOLL.CTL_DEL, fd, null);
    }

    /// Initialize headless native compositor (zero DRM/seatd required; full Wayland + SGTG v2 + epoll + evdev).
    pub fn initHeadless(self: *NativeCompositor, cfg: Config) !void {
        self.* = .{};
        hotswap.initDefaults();
        const ep_rc = linux.epoll_create1(linux.EPOLL.CLOEXEC);
        if (@as(isize, @bitCast(ep_rc)) < 0) return error.EpollCreateFailed;
        self.epoll_fd = @intCast(ep_rc);
        self.sgtg2_watcher = .{ .epoll_fd = self.epoll_fd };

        self.wl.output_w = cfg.output_w;
        self.wl.output_h = cfg.output_h;
        self.wl.output_scale = cfg.output_scale;
        self.wl.output_scale_120 = cfg.output_scale_120;
        self.wl.layout = cfg.layout;
        self.user_speed = cfg.pointer_speed;
        self.natural_scroll = cfg.natural_scroll;

        self.evdev_mgr = try evdev.EvdevManager.init();
        self.epollAdd(self.evdev_mgr.epoll_fd);

        if (cfg.wayland_sock_path) |wpath| {
            try self.wl.bindSocket(wpath);
            self.epollAdd(self.wl.listen_fd);
        }

        if (cfg.sgtg2_sock_path) |spath| {
            self.sgtg2.initAtPath(spath, self.sgtg2_watcher.watcher(), null);
        }
    }

    /// Initialize DRM/KMS + seatd + uevent hotplug native compositor (bare-metal Apple M1 DCP).
    pub fn initDrm(self: *NativeCompositor, cfg: Config) !void {
        try self.initHeadless(cfg);
        errdefer self.deinit();

        self.seat = try session.SeatdClient.connect(cfg.seatd_sock_path);
        self.epollAdd(self.seat.fd);
        self.session_active = self.seat.active;

        const opened = try self.seat.openDevice(cfg.drm_card_path);
        self.drm_dev_id = opened.device_id;
        self.drm = drm_dcp.DrmDevice.init(opened.fd);
        const topo = self.drm.discoverTopology();
        for (topo.connectors[0..topo.connector_count]) |conn| {
            if (conn.connected and conn.pref_w > 0 and conn.pref_h > 0) {
                self.wl.output_w = @intCast(conn.pref_w);
                self.wl.output_h = @intCast(conn.pref_h);
                break;
            }
        }
        self.epollAdd(self.drm.fd);

        if (session.HotplugMonitor.open()) |hp| {
            self.hotplug = hp;
            self.epollAdd(self.hotplug.fd);
        } else |_| {}
    }

    pub fn deinit(self: *NativeCompositor) void {
        self.sgtg2.deinit();
        self.evdev_mgr.deinit();
        self.hotplug.close();
        if (self.drm_dev_id >= 0 and self.seat.fd >= 0) {
            _ = self.seat.closeDevice(self.drm_dev_id);
            self.drm_dev_id = -1;
        }
        self.drm.close();
        self.seat.close();
        self.wl.deinit();
        if (self.epoll_fd >= 0) {
            _ = linux.close(self.epoll_fd);
            self.epoll_fd = -1;
        }
    }

    /// Attach an external seatd client fd (for deterministic VT-switch testing).
    pub fn attachSeatFd(self: *NativeCompositor, fd: i32) void {
        self.seat = session.SeatdClient.initFromFd(fd);
        self.session_active = self.seat.active;
        self.epollAdd(self.seat.fd);
    }

    /// Attach an external DRM fd (or mock pipe fd in tests).
    pub fn attachDrmFd(self: *NativeCompositor, fd: i32) void {
        self.drm = drm_dcp.DrmDevice.init(fd);
        self.epollAdd(self.drm.fd);
    }

    /// Snapshot live descriptors for zero-disconnect Phoenix upgrade.
    pub fn exportPhoenix(self: *const NativeCompositor) wl_server.PhoenixSnapshot {
        return self.wl.exportPhoenix(self.drm.fd);
    }

    /// Rehydrate a `NativeCompositor` from a `PhoenixSnapshot` without closing client fds.
    pub fn importPhoenix(self: *NativeCompositor, snap: wl_server.PhoenixSnapshot) !void {
        self.* = .{};
        hotswap.initDefaults();
        const ep_rc = linux.epoll_create1(linux.EPOLL.CLOEXEC);
        if (@as(isize, @bitCast(ep_rc)) < 0) return error.EpollCreateFailed;
        self.epoll_fd = @intCast(ep_rc);
        self.sgtg2_watcher = .{ .epoll_fd = self.epoll_fd };
        self.wl = try wl_server.NativeWaylandServer.importPhoenix(snap);
        self.evdev_mgr = try evdev.EvdevManager.init();
        self.epollAdd(self.evdev_mgr.epoll_fd);
        if (self.wl.listen_fd >= 0) self.epollAdd(self.wl.listen_fd);
        if (snap.drm_fd >= 0) {
            self.drm = drm_dcp.DrmDevice.init(snap.drm_fd);
            self.epollAdd(self.drm.fd);
        }
        self.syncClientEpoll();
    }

    fn syncClientEpoll(self: *NativeCompositor) void {
        for (0..wl_server.MAX_CLIENTS) |i| {
            const want: i32 = if (self.wl.clients[i].used) self.wl.clients[i].fd else -1;
            const prev = self.watched_client_fds[i];
            if (prev != want) {
                if (prev >= 0) self.epollDel(prev);
                if (want >= 0) self.epollAdd(want);
                self.watched_client_fds[i] = want;
            }
        }
    }

    fn ensureFocus(self: *NativeCompositor) void {
        if (self.wl.focused_client) |fc| {
            if (fc < wl_server.MAX_CLIENTS and self.wl.clients[fc].used and self.wl.focused_surface_id != 0) return;
        }
        for (self.wl.toplevels) |tl| {
            if (tl.used and tl.surface_idx < self.wl.surfaces.len and self.wl.surfaces[tl.surface_idx].used) {
                const surf_id = self.wl.surfaces[tl.surface_idx].obj_id;
                self.wl.sendKeyboardEnter(tl.client_idx, surf_id, &.{});
                self.wl.sendPointerEnter(tl.client_idx, surf_id, self.cursor_x, self.cursor_y);
                return;
            }
        }
    }

    fn routeInputEvents(self: *NativeCompositor, events: []const evdev.EmittedEvent) void {
        const log_w: f32 = @floatFromInt(@divTrunc(self.wl.output_w, @max(self.wl.output_scale, 1)));
        const log_h: f32 = @floatFromInt(@divTrunc(self.wl.output_h, @max(self.wl.output_scale, 1)));
        const time_ms: u32 = @truncate(self.frame_count * 16);

        self.ensureFocus();
        const target_ci = self.wl.focused_client;

        for (events) |ev| {
            switch (ev) {
                .key => |k| {
                    if (target_ci) |ci| {
                        self.wl.sendKeyboardKey(ci, time_ms, k.evdev_code, k.pressed);
                        const depressed: u32 =
                            (if ((k.mods & keymap.km_mod_shift) != 0) @as(u32, 1) else 0) |
                            (if ((k.mods & keymap.km_mod_ctrl) != 0) @as(u32, 4) else 0) |
                            (if ((k.mods & keymap.km_mod_alt) != 0) @as(u32, 8) else 0) |
                            (if ((k.mods & keymap.km_mod_super) != 0) @as(u32, 64) else 0);
                        const locked: u32 = if ((k.mods & keymap.km_mod_caps) != 0) @as(u32, 2) else 0;
                        self.wl.sendKeyboardModifiers(ci, depressed, 0, locked, 0);
                        _ = self.sgtg2.forwardInput(ci + 1, .{
                            .kind = @intFromEnum(sgtg2.InputKind.key),
                            .mods = k.mods,
                            .state = if (k.pressed) 1 else 0,
                            .keysym = k.keysym,
                            .keycode = k.evdev_code,
                        });
                    }
                },
                .pointer_motion => |m| {
                    self.cursor_x = std.math.clamp(self.cursor_x + m.dx, 0.0, log_w);
                    self.cursor_y = std.math.clamp(self.cursor_y + m.dy, 0.0, log_h);
                    if (target_ci) |ci| {
                        self.wl.sendPointerMotion(ci, time_ms, self.cursor_x, self.cursor_y);
                    }
                },
                .pointer_button => |b| {
                    if (target_ci) |ci| {
                        self.wl.sendPointerButton(ci, time_ms, b.button, b.pressed);
                    }
                },
                .scroll => |s| {
                    if (target_ci) |ci| {
                        if (s.dy != 0) self.wl.sendPointerAxis(ci, time_ms, 0, s.dy);
                        if (s.dx != 0) self.wl.sendPointerAxis(ci, time_ms, 1, s.dx);
                    }
                },
                else => {},
            }
        }
    }

    fn syncSceneLayout(self: *NativeCompositor) usize {
        var wins: [wl_server.MAX_TOPLEVELS]scene_mod.PlacedWindow = undefined;
        var count: usize = 0;
        const log_w = @divTrunc(self.wl.output_w, @max(self.wl.output_scale, 1));
        const log_h = @divTrunc(self.wl.output_h, @max(self.wl.output_scale, 1));
        const out_box: clip.Box = .{ .x = 0, .y = 0, .w = log_w, .h = log_h };

        for (self.wl.toplevels, 0..) |tl, ti| {
            if (!tl.used) continue;
            const win_id: u64 = @intCast(ti + 1);
            const surf_obj_id: u32 = if (tl.surface_idx < self.wl.surfaces.len) self.wl.surfaces[tl.surface_idx].obj_id else 0;
            self.sgtg2.bindWindow(win_id, surf_obj_id, tl.title());
            wins[count] = .{
                .win_id = win_id,
                .x = out_box.x,
                .y = out_box.y,
                .w = out_box.w,
                .h = out_box.h,
                .fullscreen = tl.fullscreen,
                .opaque_surface = true,
            };
            count += 1;
        }

        // Tile windows side-by-side cleanly inside output bounds
        if (count > 1) {
            const slot_w = @divTrunc(log_w, @as(i32, @intCast(count)));
            for (0..count) |i| {
                wins[i].x = @as(i32, @intCast(i)) * slot_w;
                wins[i].w = if (i + 1 == count) log_w - wins[i].x else slot_w;
            }
        }

        // Re-stage only when layout changes
        var h: u64 = count;
        for (wins[0..count]) |w| {
            h = h *% 1315423911 ^ w.win_id ^ (@as(u64, @intCast(@max(w.w, 0))) << 16) ^ (@as(u64, @intCast(@max(w.x, 0))) << 32);
        }
        if (h != self.last_layout_hash) {
            self.scene.stageLayout(wins[0..count], &.{}, @intCast(self.frame_count * 16));
            self.last_layout_hash = h;
        }
        return count;
    }

    /// Execute one non-blocking or timed iteration of the native `epoll` event loop.
    pub fn stepOnce(self: *NativeCompositor, timeout_ms: i32) StepStats {
        var stats: StepStats = .{};
        self.syncClientEpoll();

        if (self.epoll_fd >= 0) {
            var evs: [32]linux.epoll_event = undefined;
            const rc = linux.epoll_wait(self.epoll_fd, &evs, evs.len, timeout_ms);
            if (@as(isize, @bitCast(rc)) > 0) {
                stats.epoll_events = @intCast(rc);
            }
        }

        // 1. Session VT switch events (suspend/resume)
        while (self.seat.pollEvent()) |sev| {
            switch (sev) {
                .disable_seat => {
                    self.session_active = false;
                    _ = self.seat.disableSeatAck();
                    stats.session_changed = true;
                },
                .enable_seat => {
                    self.session_active = true;
                    self.scene.full_damage = true;
                    stats.session_changed = true;
                },
                else => {},
            }
        }

        // 2. Netlink hotplug events
        while (self.hotplug.pollEvent()) |uev| {
            if (std.mem.eql(u8, uev.subsystem(), "input") and uev.action == .remove) {
                var pbuf: [160]u8 = undefined;
                if (std.fmt.bufPrint(&pbuf, "/dev/{s}", .{uev.devname()})) |full| {
                    _ = self.evdev_mgr.removeDeviceByPath(full);
                } else |_| {}
            }
        }

        // 3. Input events from evdev_mgr (only when session is active)
        if (self.session_active) {
            var in_buf: [64]evdev.EmittedEvent = undefined;
            const n_in = self.evdev_mgr.pollEvents(0, self.tp_cfg, self.user_speed, self.natural_scroll, &in_buf);
            stats.input_events = n_in;
            if (n_in > 0) self.routeInputEvents(in_buf[0..n_in]);
        }

        // 4. Wayland client wire protocol dispatch
        self.wl.step();
        self.syncClientEpoll();

        // 5. SGTG v2 slab pool step (via FdWatcher)
        stats.sgtg2_woke = self.sgtg2.step();
        if (stats.sgtg2_woke) {
            self.scene.full_damage = true;
        }

        // 6. Scene sync + DRM page-flip event drain
        stats.active_toplevels = self.syncSceneLayout();
        if (self.drm.fd >= 0) {
            var drm_evs: [8]drm_dcp.DrmEvent = undefined;
            const n_drm = self.drm.readEvents(&drm_evs);
            stats.drm_events = n_drm;
            for (drm_evs[0..n_drm]) |de| switch (de) {
                .flip_complete => |fc| self.last_page_flip_seq = fc.sequence,
                .vblank => |vb| self.last_page_flip_seq = vb.sequence,
                else => {},
            };
        }

        self.frame_count += 1;
        stats.frame_number = self.frame_count;
        return stats;
    }
};
