//! SGTG v2 Compositor Server, Surface Pool, and Direct GPU Image Texture Pool.
//!
//! Listens on `$XDG_RUNTIME_DIR/segel-sgtg2-<WAYLAND_DISPLAY>.sock` (SO_PEERCRED
//! uid-verified), accepts sealed-memfd slabs + wake eventfds + optional SPSC input
//! rings via SCM_RIGHTS, and uploads GPU image textures on demand within the 320 MiB
//! LRU cap. Zero heap allocations on the 60 Hz frame path.
const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys");
const sgtg2 = @import("sgtg2");
const c = @import("../c.zig").c;
const limits = @import("../limits.zig");
const core = @import("sgtg2_core.zig");

pub const MAX_CLIENTS: usize = 32;

pub const SurfaceEntry = struct {
    used: bool = false,
    surface_id: u64 = 0,
    win_id: u64 = 0,
    wl_surface_id: u32 = 0,
    owner_client: usize = MAX_CLIENTS,
    tag: [32]u8 = @splat(0),
    tag_len: u8 = 0,
    slab_fd: i32 = -1,
    wake_efd: i32 = -1,
    input_fd: i32 = -1,
    slab: ?*const sgtg2.Sgtg2Slab = null,
    input_ring: ?*sgtg2.InputRing = null,
    wake_source: ?*c.wl_event_source = null,
    last_gen: u64 = 0,
    needs_repaint: bool = false,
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
    gl_tex: c.GLuint = 0,
    gl_target: c.GLenum = c.GL_TEXTURE_2D,
};

pub const ClientConn = struct {
    used: bool = false,
    fd: i32 = -1,
    source: ?*c.wl_event_source = null,
};

pub const V2Snapshot = struct {
    surface_idx: usize,
    surface_id: u64,
    slab: *const sgtg2.Sgtg2Slab,
    res: sgtg2.ReadResult,
};

fn onFdReadable(_: c_int, _: u32, _: ?*anyopaque) callconv(.c) c_int {
    // Wakes wl_event_loop_dispatch; actual non-blocking drain happens in step().
    return 0;
}

pub const Sgtg2Pool = struct {
    enabled: bool = true,
    listen_fd: i32 = -1,
    listen_source: ?*c.wl_event_source = null,
    sock_path: [256]u8 = @splat(0),
    sock_path_len: usize = 0,
    loop: ?*c.wl_event_loop = null,

    clients: [MAX_CLIENTS]ClientConn = @splat(.{}),
    surfaces: [limits.sgtg2_surfaces_max]SurfaceEntry = @splat(.{}),
    budget: core.ImageBudget = .{},
    images: [limits.sgtg2_images_max]ImageTex = @splat(.{}),
    frame_counter: u64 = 0,
    any_wake: bool = false,
    topology_changed: bool = false,

    pub fn init(self: *Sgtg2Pool, wayland_display: []const u8, loop: ?*c.wl_event_loop) void {
        self.* = .{};
        self.loop = loop;
        if (sys.getenv("SEGEL_GRID")) |v| {
            if (std.mem.eql(u8, v, "0")) {
                self.enabled = false;
                return;
            }
        }
        const xdg = sys.getenv("XDG_RUNTIME_DIR") orelse "/tmp";
        const path = std.fmt.bufPrint(&self.sock_path, "{s}/segel-sgtg2-{s}.sock", .{ xdg, wayland_display }) catch return;
        if (path.len >= self.sock_path.len) return;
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
        if (loop) |lp| {
            self.listen_source = c.wl_event_loop_add_fd(lp, sfd, c.WL_EVENT_READABLE, onFdReadable, null);
        }
        // Export SGTG2_SOCKET for child processes (tern, skal, kaj)
        _ = c.setenv("SGTG2_SOCKET", @ptrCast(&self.sock_path), 1);
    }

    pub fn deinit(self: *Sgtg2Pool) void {
        for (&self.surfaces, 0..) |_, i| self.releaseSurface(i);
        for (&self.images, 0..) |_, i| self.destroyImageSlot(i);
        for (&self.clients, 0..) |_, i| self.closeClient(i);
        if (self.listen_source) |src| _ = c.wl_event_source_remove(src);
        self.listen_source = null;
        if (self.listen_fd >= 0) _ = linux.close(self.listen_fd);
        self.listen_fd = -1;
        if (self.sock_path_len > 0) {
            _ = linux.unlink(@ptrCast(&self.sock_path));
            self.sock_path_len = 0;
        }
    }

    fn closeClient(self: *Sgtg2Pool, idx: usize) void {
        if (!self.clients[idx].used) return;
        if (self.clients[idx].source) |src| _ = c.wl_event_source_remove(src);
        if (self.clients[idx].fd >= 0) _ = linux.close(self.clients[idx].fd);
        self.clients[idx] = .{};
        // Detach any surfaces owned by this disconnected client
        for (&self.surfaces, 0..) |*s, si| {
            if (s.used and s.owner_client == idx) {
                self.releaseSurface(si);
            }
        }
    }

    fn releaseSurface(self: *Sgtg2Pool, idx: usize) void {
        const s = &self.surfaces[idx];
        if (!s.used) return;
        const sid = s.surface_id;
        if (s.wake_source) |src| _ = c.wl_event_source_remove(src);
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
        const im = &self.images[idx];
        if (!im.used) return;
        if (im.pending_fd >= 0) _ = linux.close(im.pending_fd);
        if (im.gl_tex != 0) {
            var t = im.gl_tex;
            c.glDeleteTextures(1, &t);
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
                    if (self.loop) |lp| {
                        cl.source = c.wl_event_loop_add_fd(lp, cfd, c.WL_EVENT_READABLE, onFdReadable, null);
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
                        self.closeClient(ci);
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
                woke = true;
            }
        }

        if (woke) self.any_wake = true;
        return woke;
    }

    fn handleMsg(self: *Sgtg2Pool, client_idx: usize, hdr: sgtg2.MsgHeader, payload: []const u8, fds: []const i32) bool {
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

                const s = &self.surfaces[si];
                const prev_win = s.win_id;
                s.* = .{
                    .used = true,
                    .surface_id = p.surface_id,
                    .win_id = prev_win,
                    .wl_surface_id = p.wl_surface_id,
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
                if (self.loop) |lp| {
                    s.wake_source = c.wl_event_loop_add_fd(lp, wake_efd, c.WL_EVENT_READABLE, onFdReadable, null);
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
                    .gl_target = c.GL_TEXTURE_2D,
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

    /// Upload any pending sealed-memfd images into GL_TEXTURE_2D inside the GLES context.
    pub fn uploadPendingImages(self: *Sgtg2Pool) void {
        self.frame_counter += 1;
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

                var tex: c.GLuint = 0;
                c.glGenTextures(1, &tex);
                if (tex == 0) continue;
                c.glBindTexture(c.GL_TEXTURE_2D, tex);
                c.glPixelStorei(c.GL_UNPACK_ALIGNMENT, 1);
                c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MIN_FILTER, c.GL_LINEAR);
                c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MAG_FILTER, c.GL_LINEAR);
                c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_S, c.GL_CLAMP_TO_EDGE);
                c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_T, c.GL_CLAMP_TO_EDGE);
                c.glTexImage2D(
                    c.GL_TEXTURE_2D,
                    0,
                    c.GL_RGBA,
                    @intCast(im.width),
                    @intCast(im.height),
                    0,
                    c.GL_RGBA,
                    c.GL_UNSIGNED_BYTE,
                    ptr,
                );
                im.gl_tex = tex;
                im.gl_target = c.GL_TEXTURE_2D;
            }
        }
    }

    /// Bind a Wayland window to an attached SGTG v2 surface by wl_surface_id or tag string.
    pub fn bindWindow(self: *Sgtg2Pool, win_id: u64, wl_surface_id: u32, tag: []const u8) void {
        for (&self.surfaces) |*s| {
            if (!s.used) continue;
            const id_match = (wl_surface_id != 0 and s.wl_surface_id == wl_surface_id);
            const tag_match = (tag.len > 0 and s.tag_len > 0 and std.mem.eql(u8, s.tag[0..s.tag_len], tag));
            if (id_match or tag_match) {
                if (s.win_id != win_id) {
                    s.win_id = win_id;
                    s.needs_repaint = true;
                }
            }
        }
    }

    pub fn removeWindow(self: *Sgtg2Pool, win_id: u64) void {
        for (&self.surfaces) |*s| {
            if (s.used and s.win_id == win_id) {
                s.win_id = 0;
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
        if (!self.images[idx].used or self.images[idx].gl_tex == 0) return null;
        self.budget.touch(idx, self.frame_counter);
        return &self.images[idx];
    }

    /// Push a structured input event into the window's SPSC InputRing (if attached).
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
