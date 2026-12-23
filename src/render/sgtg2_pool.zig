//! SGTG v2 Compositor Server, Surface Pool, and Direct GPU Image Texture Pool.
//!
//! Listens on `$XDG_RUNTIME_DIR/segel-sgtg2-<WAYLAND_DISPLAY>.sock` (SO_PEERCRED
//! uid-verified), accepts sealed-memfd slabs + wake eventfds + optional SPSC input
//! rings via SCM_RIGHTS, and uploads GPU image textures on demand within the 320 MiB
//! LRU cap. Zero heap allocations on the 60 Hz frame path.
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const sys = @import("sys");
const sgtg2 = @import("sgtg2");
const limits = @import("../limits.zig");
const core = @import("sgtg2_core.zig");
const peerPid = @import("../native/wl_server.zig").peerPid;

pub const MAX_CLIENTS: usize = 32;
pub const GL_TEXTURE_2D: u32 = 0x0DE1;

pub const WatchHandle = ?*anyopaque;

/// Backend-neutral file-descriptor readability watcher.
/// Implemented via Linux `epoll`
/// in `native_compositor.zig`, decoupling SGTG v2 completely from `wayland-server`.
pub const FdWatcher = struct {
    ctx: ?*anyopaque = null,
    addFd: *const fn (ctx: ?*anyopaque, fd: i32) WatchHandle,
    removeFd: *const fn (ctx: ?*anyopaque, fd: i32, handle: WatchHandle) void,
};

/// Optional GPU texture upload/delete hooks (GLES2 in `egl_gles.zig`, null in headless/native core).
pub const TexOps = struct {
    uploadRgba: *const fn (width: u32, height: u32, pixels: [*]const u8) u32,
    deleteTex: *const fn (tex: u32) void,
};

const env_c = if (builtin.link_libc) struct {
    extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
} else struct {
    fn setenv(_: [*:0]const u8, _: [*:0]const u8, _: c_int) c_int {
        return 0;
    }
};

/// A wl_surface named across clients: every Wayland connection numbers its
/// objects from the same low ids, so the id alone also names a surface in most
/// other apps. 0 (matches nothing) when either part is unknown.
pub fn surfaceKey(pid: u32, obj_id: u32) u64 {
    if (pid == 0 or obj_id == 0) return 0;
    return (@as(u64, pid) << 32) | obj_id;
}

pub const SurfaceEntry = struct {
    used: bool = false,
    surface_id: u64 = 0,
    win_id: u64 = 0,
    bound_pid: u32 = 0,
    wl_surface_key: u64 = 0,
    owner_client: usize = MAX_CLIENTS,
    tag: [32]u8 = @splat(0),
    tag_len: u8 = 0,
    slab_fd: i32 = -1,
    wake_efd: i32 = -1,
    input_fd: i32 = -1,
    slab: ?*const sgtg2.Sgtg2Slab = null,
    input_ring: ?*sgtg2.InputRing = null,
    wake_watch: WatchHandle = null,
    last_gen: u64 = 0,
    needs_repaint: bool = false,
    /// Its window was drawn on the last composed frame (true until a policy
    /// says otherwise): a wake while hidden keeps needs_repaint for when it
    /// shows but does not wake the output, which has nothing to repaint.
    shown: bool = true,
};

pub const ImageTex = struct {
    used: bool = false,
    surface_id: u64 = 0,
    image_id: u32 = 0,
    width: u32 = 0,
    height: u32 = 0,
    stride: u32 = 0,
    fmt: u8 = 0,
    kind: u8 = 0,
    bytes: usize = 0,
    pending_fd: i32 = -1,
    gl_tex: u32 = 0,
    gl_target: u32 = GL_TEXTURE_2D,
};

pub const ClientConn = struct {
    used: bool = false,
    fd: i32 = -1,
    pid: u32 = 0,
    watch: WatchHandle = null,
};

pub const V2Snapshot = struct {
    surface_idx: usize,
    surface_id: u64,
    slab: *const sgtg2.Sgtg2Slab,
    res: sgtg2.ReadResult,
};

pub const Sgtg2Pool = struct {
    enabled: bool = true,
    listen_fd: i32 = -1,
    listen_watch: WatchHandle = null,
    sock_path: [256]u8 = @splat(0),
    sock_path_len: usize = 0,
    watcher: ?FdWatcher = null,
    tex_ops: ?TexOps = null,

    clients: [MAX_CLIENTS]ClientConn = @splat(.{}),
    surfaces: [limits.sgtg2_surfaces_max]SurfaceEntry = @splat(.{}),
    budget: core.ImageBudget = .{},
    images: [limits.sgtg2_images_max]ImageTex = @splat(.{}),
    frame_counter: u64 = 0,
    any_wake: bool = false,
    topology_changed: bool = false,

    pub fn setTexOps(self: *Sgtg2Pool, ops: ?TexOps) void {
        self.tex_ops = ops;
    }

    pub fn socketPath(self: *const Sgtg2Pool) []const u8 {
        return self.sock_path[0..self.sock_path_len];
    }

    pub fn init(self: *Sgtg2Pool, wayland_display: []const u8, watcher: ?FdWatcher) void {
        const saved_tex_ops = self.tex_ops;
        self.* = .{};
        self.tex_ops = saved_tex_ops;
        self.watcher = watcher;
        if (sys.getenv("SEGEL_GRID")) |v| {
            if (std.mem.eql(u8, v, "0")) {
                self.enabled = false;
                return;
            }
        }
        const xdg = sys.getenv("XDG_RUNTIME_DIR") orelse "/tmp";
        var path_buf: [256]u8 = @splat(0);
        const path = std.fmt.bufPrint(&path_buf, "{s}/segel-sgtg2-{s}.sock", .{ xdg, wayland_display }) catch return;
        self.initAtPath(path, watcher, saved_tex_ops);
    }

    pub fn initAtPath(self: *Sgtg2Pool, path: []const u8, watcher: ?FdWatcher, tex_ops: ?TexOps) void {
        self.* = .{};
        self.watcher = watcher;
        self.tex_ops = tex_ops;
        if (path.len == 0 or path.len >= self.sock_path.len) return;
        @memcpy(self.sock_path[0..path.len], path);
        self.sock_path[path.len] = 0;
        self.sock_path_len = path.len;

        // Remove stale socket if any
        _ = linux.unlink(@ptrCast(&self.sock_path));

        const sfd_rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0);
        if (@as(isize, @bitCast(sfd_rc)) < 0) return;
        const sfd: i32 = @intCast(sfd_rc);

        var addr: linux.sockaddr.un = .{ .family = linux.AF.UNIX, .path = @splat(0) };
        if (path.len >= addr.path.len) {
            _ = linux.close(sfd);
            return;
        }
        @memcpy(addr.path[0..path.len], path);
        const bind_rc = linux.bind(sfd, @ptrCast(&addr), @sizeOf(linux.sockaddr.un));
        if (@as(isize, @bitCast(bind_rc)) < 0) {
            _ = linux.close(sfd);
            return;
        }
        _ = linux.chmod(@ptrCast(&self.sock_path), 0o600);
        if (@as(isize, @bitCast(linux.listen(sfd, 32))) < 0) {
            _ = linux.close(sfd);
            return;
        }
        self.listen_fd = sfd;
        if (self.watcher) |w| {
            self.listen_watch = w.addFd(w.ctx, sfd);
        }
        // Export SGTG2_SOCKET for child processes (tern, skal, kaj)
        _ = env_c.setenv("SGTG2_SOCKET", @ptrCast(&self.sock_path), 1);
    }

    pub fn deinit(self: *Sgtg2Pool) void {
        for (&self.surfaces, 0..) |_, i| self.releaseSurface(i);
        for (&self.images, 0..) |_, i| self.destroyImageSlot(i);
        for (&self.clients, 0..) |_, i| self.closeClient(i);
        if (self.listen_fd >= 0) {
            if (self.watcher) |w| w.removeFd(w.ctx, self.listen_fd, self.listen_watch);
            self.listen_watch = null;
            _ = linux.close(self.listen_fd);
            self.listen_fd = -1;
        }
        if (self.sock_path_len > 0) {
            _ = linux.unlink(@ptrCast(&self.sock_path));
            self.sock_path_len = 0;
        }
    }

    fn closeClient(self: *Sgtg2Pool, idx: usize) void {
        std.debug.assert(idx < MAX_CLIENTS);
        if (!self.clients[idx].used) return;
        if (self.clients[idx].fd >= 0) {
            if (self.watcher) |w| w.removeFd(w.ctx, self.clients[idx].fd, self.clients[idx].watch);
            _ = linux.close(self.clients[idx].fd);
        }
        self.clients[idx] = .{};
        // Detach any surfaces owned by this disconnected client
        for (&self.surfaces, 0..) |*s, si| {
            if (s.used and s.owner_client == idx) {
                self.releaseSurface(si);
            }
        }
    }

    fn releaseSurface(self: *Sgtg2Pool, idx: usize) void {
        std.debug.assert(idx < limits.sgtg2_surfaces_max);
        const s = &self.surfaces[idx];
        if (!s.used) return;
        const sid = s.surface_id;
        if (s.wake_efd >= 0) {
            if (self.watcher) |w| w.removeFd(w.ctx, s.wake_efd, s.wake_watch);
        }
        if (s.slab) |sl| sgtg2.munmapSlab(sl);
        if (s.input_ring) |ir| sgtg2.munmapInputRing(ir);
        if (s.slab_fd >= 0) _ = linux.close(s.slab_fd);
        if (s.wake_efd >= 0) _ = linux.close(s.wake_efd);
        if (s.input_fd >= 0) _ = linux.close(s.input_fd);
        s.* = .{};
        // Free images belonging to this surface
        for (&self.images, 0..) |*im, ii| {
            if (im.used and im.surface_id == sid) {
                self.budget.releaseSlot(ii);
                self.destroyImageSlot(ii);
            }
        }
    }

    fn destroyImageSlot(self: *Sgtg2Pool, idx: usize) void {
        std.debug.assert(idx < limits.sgtg2_images_max);
        const im = &self.images[idx];
        if (!im.used) return;
        if (im.pending_fd >= 0) _ = linux.close(im.pending_fd);
        if (im.gl_tex != 0) {
            if (self.tex_ops) |ops| ops.deleteTex(im.gl_tex);
        }
        im.* = .{};
    }

    /// Non-blocking accept + control message dispatch + wake_efd drain.
    /// Returns true if any surface published a new frame and needs repaint.
    pub fn step(self: *Sgtg2Pool) bool {
        if (!self.enabled or self.listen_fd < 0) return false;
        var woke = false;

        // 1. Accept pending client connections
        while (true) {
            const cfd_rc = linux.accept4(self.listen_fd, null, null, linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC);
            if (@as(isize, @bitCast(cfd_rc)) < 0) break;
            const cfd: i32 = @intCast(cfd_rc);
            sgtg2.verifyPeerUid(cfd) catch {
                _ = linux.close(cfd);
                continue;
            };
            var placed = false;
            for (&self.clients) |*cl| {
                if (!cl.used) {
                    cl.used = true;
                    cl.fd = cfd;
                    cl.pid = peerPid(cfd);
                    if (self.watcher) |w| {
                        cl.watch = w.addFd(w.ctx, cfd);
                    }
                    placed = true;
                    break;
                }
            }
            if (!placed) _ = linux.close(cfd);
        }

        // 2. Drain control messages from connected clients
        var payload_buf: [512]u8 = undefined;
        var fds: [sgtg2.MAX_CTRL_FDS]i32 = undefined;
        for (0..MAX_CLIENTS) |ci| {
            if (!self.clients[ci].used) continue;
            const cfd = self.clients[ci].fd;
            var budget_msgs: usize = 0;
            while (budget_msgs < 16) : (budget_msgs += 1) {
                const res = sgtg2.recvMsgWithFds(cfd, &payload_buf, &fds) catch |err| switch (err) {
                    error.WouldBlock => break,
                    else => {
                        // A hang-up detaches the client's surfaces: their windows
                        // show their Wayland buffers again, so repaint as a detach does.
                        self.closeClient(ci);
                        self.topology_changed = true;
                        woke = true;
                        break;
                    },
                };
                if (self.handleMsg(ci, res.hdr, payload_buf[0..res.payload_len], fds[0..res.fd_count])) {
                    self.topology_changed = true;
                    woke = true;
                }
            }
        }

        // 3. Drain wake_efds on attached surfaces
        for (&self.surfaces) |*s| {
            if (!s.used or s.wake_efd < 0) continue;
            if (sgtg2.drainWake(s.wake_efd) > 0) {
                s.needs_repaint = true;
                if (s.shown) woke = true;
            }
        }

        if (woke) self.any_wake = true;
        return woke;
    }

    fn handleMsg(self: *Sgtg2Pool, client_idx: usize, hdr: sgtg2.MsgHeader, payload: []const u8, fds: []const i32) bool {
        std.debug.assert(client_idx < MAX_CLIENTS);
        var keep_fds = false;
        defer if (!keep_fds) {
            for (fds) |fd| _ = linux.close(fd);
        };

        const op = std.enums.fromInt(sgtg2.KajOp, hdr.opcode) orelse return false;
        switch (op) {
            .attach_surface => {
                if (payload.len < @sizeOf(sgtg2.AttachSurfacePayload) or fds.len < 2) return false;
                var p: sgtg2.AttachSurfacePayload = undefined;
                @memcpy(std.mem.asBytes(&p), payload[0..@sizeOf(sgtg2.AttachSurfacePayload)]);
                const slab_fd = fds[0];
                const wake_efd = fds[1];
                const input_fd: i32 = if (fds.len >= 3) fds[2] else -1;

                // Strictly verify sealed memfd (zero SIGBUS guarantee)
                const slab = sgtg2.mmapSlabReadOnly(slab_fd) catch return false;
                var input_ring: ?*sgtg2.InputRing = null;
                if (input_fd >= 0) {
                    input_ring = sgtg2.mmapInputRing(input_fd, true) catch {
                        sgtg2.munmapSlab(slab);
                        return false;
                    };
                }

                // Replace existing surface with same surface_id, or find free slot
                var slot_idx: ?usize = null;
                for (&self.surfaces, 0..) |*s, i| {
                    if (s.used and s.surface_id == p.surface_id) {
                        const prev_win = s.win_id;
                        self.releaseSurface(i);
                        s.win_id = prev_win;
                        slot_idx = i;
                        break;
                    }
                }
                if (slot_idx == null) {
                    for (self.surfaces, 0..) |s, i| {
                        if (!s.used) {
                            slot_idx = i;
                            break;
                        }
                    }
                }
                const si = slot_idx orelse {
                    sgtg2.munmapSlab(slab);
                    if (input_ring) |ir| sgtg2.munmapInputRing(ir);
                    return false;
                };
                std.debug.assert(si < limits.sgtg2_surfaces_max);

                const s = &self.surfaces[si];
                const prev_win = s.win_id;
                s.* = .{
                    .used = true,
                    .surface_id = p.surface_id,
                    .win_id = prev_win,
                    .wl_surface_key = surfaceKey(self.clients[client_idx].pid, p.wl_surface_id),
                    .owner_client = client_idx,
                    .tag = p.tag,
                    .tag_len = @intCast(std.mem.indexOfScalar(u8, &p.tag, 0) orelse p.tag.len),
                    .slab_fd = slab_fd,
                    .wake_efd = wake_efd,
                    .input_fd = input_fd,
                    .slab = slab,
                    .input_ring = input_ring,
                    .needs_repaint = true,
                };
                if (self.watcher) |w| {
                    s.wake_watch = w.addFd(w.ctx, wake_efd);
                }
                keep_fds = true;
                return true;
            },
            .detach_surface => {
                if (payload.len < @sizeOf(sgtg2.DetachSurfacePayload)) return false;
                var p: sgtg2.DetachSurfacePayload = undefined;
                @memcpy(std.mem.asBytes(&p), payload[0..@sizeOf(sgtg2.DetachSurfacePayload)]);
                for (self.surfaces, 0..) |s, i| {
                    if (s.used and s.surface_id == p.surface_id) {
                        self.releaseSurface(i);
                        return true;
                    }
                }
                return false;
            },
            .attach_image => {
                if (payload.len < @sizeOf(sgtg2.AttachImagePayload) or fds.len < 1) return false;
                var p: sgtg2.AttachImagePayload = undefined;
                @memcpy(std.mem.asBytes(&p), payload[0..@sizeOf(sgtg2.AttachImagePayload)]);
                if (p.width == 0 or p.height == 0 or p.width > 8192 or p.height > 8192) return false;
                const stride = if (p.stride >= p.width * 4) p.stride else p.width * 4;
                const bytes = @as(usize, stride) * @as(usize, p.height);
                if (p.kind == @intFromEnum(sgtg2.ImageFdKind.memfd)) {
                    _ = sgtg2.verifySealedMemfd(fds[0], bytes) catch return false;
                }
                var evicted: [limits.sgtg2_images_max]usize = undefined;
                const acq = self.budget.acquire(p.surface_id, p.image_id, bytes, self.frame_counter, &evicted) orelse return false;
                std.debug.assert(acq.idx < limits.sgtg2_images_max and acq.evicted_len <= evicted.len);
                for (evicted[0..acq.evicted_len]) |ev_idx| {
                    self.destroyImageSlot(ev_idx);
                }
                self.images[acq.idx] = .{
                    .used = true,
                    .surface_id = p.surface_id,
                    .image_id = p.image_id,
                    .width = p.width,
                    .height = p.height,
                    .stride = stride,
                    .fmt = p.fmt,
                    .kind = p.kind,
                    .bytes = bytes,
                    .pending_fd = fds[0],
                    .gl_tex = 0,
                    .gl_target = GL_TEXTURE_2D,
                };
                keep_fds = true;
                return true;
            },
            .drop_image => {
                if (payload.len < @sizeOf(sgtg2.DropImagePayload)) return false;
                var p: sgtg2.DropImagePayload = undefined;
                @memcpy(std.mem.asBytes(&p), payload[0..@sizeOf(sgtg2.DropImagePayload)]);
                if (self.budget.find(p.surface_id, p.image_id)) |idx| {
                    self.budget.releaseSlot(idx);
                    self.destroyImageSlot(idx);
                    return true;
                }
                return false;
            },
            else => return false,
        }
    }

    /// Upload any pending sealed-memfd images via `tex_ops` (GLES2 in `egl_gles.zig`,
    /// no-op when `tex_ops` is null in headless/native core).
    pub fn uploadPendingImages(self: *Sgtg2Pool) void {
        self.frame_counter += 1;
        const ops = self.tex_ops orelse return;
        for (&self.images) |*im| {
            if (!im.used or im.pending_fd < 0) continue;
            const fd = im.pending_fd;
            im.pending_fd = -1;
            defer _ = linux.close(fd);

            if (im.kind == @intFromEnum(sgtg2.ImageFdKind.memfd)) {
                const rc = linux.mmap(null, im.bytes, .{ .READ = true }, .{ .TYPE = .SHARED }, fd, 0);
                if (@as(isize, @bitCast(rc)) < 0) continue;
                const ptr: [*]const u8 = @ptrFromInt(rc);
                defer _ = linux.munmap(@ptrCast(@constCast(ptr)), im.bytes);

                const tex = ops.uploadRgba(im.width, im.height, ptr);
                if (tex == 0) continue;
                im.gl_tex = tex;
                im.gl_target = GL_TEXTURE_2D;
            }
        }
    }

    /// Bind a Wayland window to an attached SGTG v2 surface by surfaceKey (0: unknown) or tag string.
    /// An already-bound surface (or one whose producer named a wl_surface_key) cannot be hijacked
    /// via title/tag match from a different PID.
    pub fn bindWindow(self: *Sgtg2Pool, win_id: u64, wl_surface_key: u64, tag: []const u8) void {
        const win_pid: u32 = @truncate(wl_surface_key >> 32);
        for (&self.surfaces) |*s| {
            if (!s.used) continue;
            const id_match = (wl_surface_key != 0 and s.wl_surface_key == wl_surface_key);
            const tag_match = (tag.len > 0 and s.tag_len > 0 and std.mem.eql(u8, s.tag[0..s.tag_len], tag));
            if (id_match) {
                if (s.win_id != win_id) {
                    s.win_id = win_id;
                    s.bound_pid = win_pid;
                    s.needs_repaint = true;
                }
            } else if (tag_match) {
                const owner_pid: u32 = if (s.owner_client < MAX_CLIENTS and self.clients[s.owner_client].used)
                    self.clients[s.owner_client].pid
                else
                    0;
                if (s.wl_surface_key != 0 and owner_pid != 0 and win_pid != owner_pid) continue;
                if (s.wl_surface_key != 0 and wl_surface_key != 0 and wl_surface_key != s.wl_surface_key) continue;
                if (s.win_id != 0 and s.win_id != win_id) {
                    if (win_pid == 0 or (win_pid != owner_pid and win_pid != s.bound_pid)) continue;
                }
                if (s.win_id != win_id) {
                    s.win_id = win_id;
                    s.bound_pid = win_pid;
                    s.needs_repaint = true;
                }
            }
        }
    }

    pub fn removeWindow(self: *Sgtg2Pool, win_id: u64) void {
        for (&self.surfaces) |*s| {
            if (s.used and s.win_id == win_id) {
                s.win_id = 0;
                s.bound_pid = 0;
            }
        }
    }

    pub fn takeTopologyChanged(self: *Sgtg2Pool) bool {
        const v = self.topology_changed;
        self.topology_changed = false;
        return v;
    }

    pub fn hasUnboundSurface(self: *const Sgtg2Pool) bool {
        for (self.surfaces) |s| {
            if (s.used and s.win_id == 0) return true;
        }
        return false;
    }

    /// Mark a surface dirty so the compositor repaints on the next vblank
    /// (e.g., if a mid-draw seqlock mismatch occurred on a translucent pane).
    pub fn requestRepaint(self: *Sgtg2Pool, surface_idx: usize) void {
        if (surface_idx >= self.surfaces.len) return;
        if (!self.surfaces[surface_idx].used) return;
        self.surfaces[surface_idx].needs_repaint = true;
        self.any_wake = true;
    }

    /// Which windows a frame drew: a surface bound to none of SHOWN stops
    /// waking the output until it is drawn again (an unbound one still wakes it).
    pub fn noteShown(self: *Sgtg2Pool, shown: []const u64) void {
        for (&self.surfaces) |*s| {
            if (!s.used or s.win_id == 0) continue;
            s.shown = std.mem.indexOfScalar(u64, shown, s.win_id) != null;
        }
    }

    pub fn hasNeedsRepaint(self: *const Sgtg2Pool, win_id: u64) bool {
        for (self.surfaces) |s| {
            if (s.used and s.win_id == win_id and s.needs_repaint) return true;
        }
        return false;
    }

    pub fn hasReadySurface(self: *const Sgtg2Pool, win_id: u64) bool {
        for (self.surfaces) |s| {
            if (s.used and s.win_id == win_id) {
                if (s.slab) |sl| return sgtg2.beginRead(sl) != null;
            }
        }
        return false;
    }

    pub fn snapshotFor(self: *Sgtg2Pool, win_id: u64) ?V2Snapshot {
        for (&self.surfaces, 0..) |*s, i| {
            if (!s.used or s.win_id != win_id) continue;
            const sl = s.slab orelse return null;
            const res = sgtg2.beginRead(sl) orelse return null;
            std.debug.assert(res.slot_idx < sgtg2.SLOTS);
            std.debug.assert((res.seq & 1) == 0 and res.seq > 0);
            s.last_gen = res.meta.frame_gen;
            s.needs_repaint = false;
            return .{
                .surface_idx = i,
                .surface_id = s.surface_id,
                .slab = sl,
                .res = res,
            };
        }
        return null;
    }

    pub fn findImageTex(self: *Sgtg2Pool, surface_id: u64, image_id: u32) ?*const ImageTex {
        const idx = self.budget.find(surface_id, image_id) orelse return null;
        std.debug.assert(idx < limits.sgtg2_images_max);
        if (!self.images[idx].used or self.images[idx].gl_tex == 0) return null;
        self.budget.touch(idx, self.frame_counter);
        return &self.images[idx];
    }

    /// Push a structured input event into the window's MPSC InputRing (if attached).
    pub fn forwardInput(self: *Sgtg2Pool, win_id: u64, ev: sgtg2.InputEvent) bool {
        for (self.surfaces) |s| {
            if (s.used and s.win_id == win_id) {
                if (s.input_ring) |ring| return ring.push(ev);
                return false;
            }
        }
        return false;
    }
};
