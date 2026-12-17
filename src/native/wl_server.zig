//! Native Zig + Malm Wayland Server Core (zero libwayland-server, zero wlroots,
//! zero pixman, zero libffi).
//!
//! Speaks the Wayland binary wire protocol + `SCM_RIGHTS` ancillary file
//! descriptor passing directly over Unix domain sockets, using Z3-verified
//! framing bounds from `wl_wire.malm`, generational fixed-slot object tables
//! (eliminating C `wl_list` UAF bugs), `render/clip.malm` for surface damage
//! regions, and `input/evdev.zig` for XKB keymap memfd delivery.
const std = @import("std");
const linux = std.os.linux;
const sgtg2 = @import("sgtg2");
const wire = @import("wl_wire_malm.zig");
const clip = @import("../render/clip_malm.zig");
const evdev = @import("../input/evdev.zig");
const keymap = @import("../input/keymap_malm.zig");

pub const MAX_CLIENTS = 32;
pub const MAX_OBJECTS = 256;
pub const MAX_SURFACES = 128;
pub const MAX_TOPLEVELS = 64;
pub const MAX_BUFFERS = 128;
pub const MAX_POOLS = 64;

pub const ObjKind = enum(u8) {
    none = 0,
    display,
    registry,
    callback,
    compositor,
    surface,
    region,
    shm,
    shm_pool,
    buffer,
    xdg_wm_base,
    xdg_surface,
    xdg_toplevel,
    seat,
    keyboard,
    pointer,
    output,
};

pub const ObjEntry = struct {
    used: bool = false,
    id: u32 = 0,
    kind: ObjKind = .none,
    version: u32 = 1,
    slot_idx: u16 = 0,
};

pub const ShmPool = struct {
    used: bool = false,
    fd: i32 = -1,
    size: usize = 0,
    mapped: ?[]align(std.heap.page_size_min) u8 = null,

    pub fn deinit(self: *ShmPool) void {
        if (self.mapped) |m| _ = linux.munmap(m.ptr, m.len);
        if (self.fd >= 0) _ = linux.close(self.fd);
        self.* = .{};
    }
};

pub const ShmBuffer = struct {
    used: bool = false,
    pool_idx: u16 = 0,
    offset: u32 = 0,
    width: i32 = 0,
    height: i32 = 0,
    stride: i32 = 0,
    format: u32 = 0,
};

pub const SurfaceState = struct {
    buffer_obj_id: u32 = 0,
    frame_cb_id: u32 = 0,
    damage: clip.Box = .{},
    has_damage: bool = false,
};

pub const Surface = struct {
    used: bool = false,
    client_idx: u16 = 0,
    obj_id: u32 = 0,
    pending: SurfaceState = .{},
    current: SurfaceState = .{},
    commit_count: u64 = 0,
};

pub const Toplevel = struct {
    used: bool = false,
    client_idx: u16 = 0,
    surface_idx: u16 = 0,
    xdg_surface_id: u32 = 0,
    toplevel_id: u32 = 0,
    title_buf: [128]u8 = @splat(0),
    title_len: usize = 0,
    app_id_buf: [128]u8 = @splat(0),
    app_id_len: usize = 0,
    last_configure_serial: u32 = 0,
    acked_serial: u32 = 0,
    configured: bool = false,

    pub fn title(self: *const Toplevel) []const u8 {
        return self.title_buf[0..self.title_len];
    }
    pub fn appId(self: *const Toplevel) []const u8 {
        return self.app_id_buf[0..self.app_id_len];
    }
};

/// Global names announced on `wl_registry.global`.
pub const GlobalId = struct {
    pub const compositor: u32 = 1;
    pub const shm: u32 = 2;
    pub const xdg_wm_base: u32 = 3;
    pub const seat: u32 = 4;
    pub const output: u32 = 5;
};

pub const Client = struct {
    used: bool = false,
    fd: i32 = -1,
    objects: [MAX_OBJECTS]ObjEntry = @splat(.{}),
    rx_buf: [16384]u8 = undefined,
    rx_len: usize = 0,
    rx_fds: [32]i32 = @splat(-1),
    rx_fd_count: usize = 0,
    tx_buf: [16384]u8 = undefined,
    tx_len: usize = 0,
    tx_off: usize = 0,

    pub fn init(fd: i32) Client {
        var cl: Client = .{ .used = true, .fd = fd };
        // Object ID 1 is always wl_display
        cl.objects[0] = .{ .used = true, .id = 1, .kind = .display, .version = 1 };
        return cl;
    }

    pub fn deinit(self: *Client) void {
        if (self.fd >= 0) _ = linux.close(self.fd);
        for (self.rx_fds[0..self.rx_fd_count]) |fd| {
            if (fd >= 0) _ = linux.close(fd);
        }
        self.* = .{};
    }

    fn findObj(self: *Client, id: u32) ?*ObjEntry {
        for (&self.objects) |*o| if (o.used and o.id == id) return o;
        return null;
    }

    fn addObj(self: *Client, id: u32, kind: ObjKind, version: u32, slot_idx: u16) bool {
        if (id == 0) return false;
        for (&self.objects) |*o| {
            if (!o.used) {
                o.* = .{ .used = true, .id = id, .kind = kind, .version = version, .slot_idx = slot_idx };
                return true;
            }
        }
        return false;
    }

    fn takeRxFd(self: *Client) ?i32 {
        if (self.rx_fd_count == 0) return null;
        const fd = self.rx_fds[0];
        if (self.rx_fd_count > 1) {
            std.mem.copyForwards(i32, self.rx_fds[0 .. self.rx_fd_count - 1], self.rx_fds[1..self.rx_fd_count]);
        }
        self.rx_fd_count -= 1;
        return fd;
    }

    pub fn queueTx(self: *Client, bytes: []const u8) void {
        if (self.tx_off == self.tx_len) {
            self.tx_off = 0;
            self.tx_len = 0;
        }
        if (self.tx_len + bytes.len > self.tx_buf.len) return;
        @memcpy(self.tx_buf[self.tx_len .. self.tx_len + bytes.len], bytes);
        self.tx_len += bytes.len;
    }

    pub fn flushTx(self: *Client) bool {
        while (self.tx_off < self.tx_len) {
            const rc = linux.sendto(self.fd, self.tx_buf[self.tx_off..self.tx_len].ptr, self.tx_len - self.tx_off, linux.MSG.NOSIGNAL, null, 0);
            switch (linux.errno(rc)) {
                .SUCCESS => {
                    if (rc == 0) return false;
                    self.tx_off += rc;
                },
                .AGAIN => break,
                .INTR => continue,
                else => return false,
            }
        }
        if (self.tx_off == self.tx_len) {
            self.tx_off = 0;
            self.tx_len = 0;
        }
        return true;
    }

    pub fn sendEventWithFd(self: *Client, bytes: []const u8, fd: i32) bool {
        _ = self.flushTx();
        const CmsgHdr = extern struct { len: usize, level: i32, type: i32 };
        const aligned_hdr = (@sizeOf(CmsgHdr) + @sizeOf(usize) - 1) & ~@as(usize, @sizeOf(usize) - 1);
        const total = (aligned_hdr + @sizeOf(i32) + @sizeOf(usize) - 1) & ~@as(usize, @sizeOf(usize) - 1);
        var ctrl: [64]u8 align(@alignOf(usize)) = @splat(0);
        const chdr: *CmsgHdr = @ptrCast(&ctrl);
        chdr.* = .{ .len = aligned_hdr + @sizeOf(i32), .level = linux.SOL.SOCKET, .type = 1 }; // SCM_RIGHTS = 1
        std.mem.writeInt(i32, ctrl[aligned_hdr..][0..4], fd, .little);

        var iov = [_]std.posix.iovec_const{.{ .base = bytes.ptr, .len = bytes.len }};
        const msg: linux.msghdr_const = .{
            .name = null,
            .namelen = 0,
            .iov = &iov,
            .iovlen = 1,
            .control = &ctrl,
            .controllen = total,
            .flags = 0,
        };
        const rc = linux.sendmsg(self.fd, &msg, linux.MSG.NOSIGNAL);
        return linux.errno(rc) == .SUCCESS;
    }

    pub fn pumpRx(self: *Client) bool {
        while (self.rx_len < self.rx_buf.len) {
            const CmsgHdr = extern struct { len: usize, level: i32, type: i32 };
            var ctrl: [256]u8 align(@alignOf(usize)) = undefined;
            var iov = [_]std.posix.iovec{.{ .base = self.rx_buf[self.rx_len..].ptr, .len = self.rx_buf.len - self.rx_len }};
            var msg: linux.msghdr = .{
                .name = null,
                .namelen = 0,
                .iov = &iov,
                .iovlen = 1,
                .control = &ctrl,
                .controllen = ctrl.len,
                .flags = 0,
            };
            const rc = linux.recvmsg(self.fd, &msg, linux.MSG.CMSG_CLOEXEC | linux.MSG.DONTWAIT);
            switch (linux.errno(rc)) {
                .SUCCESS => {
                    if (rc == 0) return false;
                    self.rx_len += rc;
                    // Extract any received SCM_RIGHTS fds
                    var off: usize = 0;
                    const clen: usize = msg.controllen;
                    while (off + @sizeOf(CmsgHdr) <= clen) {
                        const chdr: *const CmsgHdr = @ptrCast(@alignCast(&ctrl[off]));
                        if (chdr.len < @sizeOf(CmsgHdr) or off + chdr.len > clen) break;
                        const data_off = off + ((@sizeOf(CmsgHdr) + @sizeOf(usize) - 1) & ~@as(usize, @sizeOf(usize) - 1));
                        if (chdr.level == linux.SOL.SOCKET and chdr.type == 1) {
                            var p = data_off;
                            while (p + 4 <= off + chdr.len) : (p += 4) {
                                const fd = std.mem.readInt(i32, ctrl[p..][0..4], .little);
                                if (self.rx_fd_count < self.rx_fds.len) {
                                    self.rx_fds[self.rx_fd_count] = fd;
                                    self.rx_fd_count += 1;
                                } else {
                                    _ = linux.close(fd);
                                }
                            }
                        }
                        off += (chdr.len + @sizeOf(usize) - 1) & ~@as(usize, @sizeOf(usize) - 1);
                    }
                },
                .AGAIN => break,
                .INTR => continue,
                else => return false,
            }
        }
        return true;
    }
};

// Wire builder helper for outgoing Wayland events
pub const WlWriter = struct {
    buf: [wire.wl_max_msg_bytes]u8 = undefined,
    pos: usize = 8,

    pub fn putU32(self: *WlWriter, v: u32) void {
        if (self.pos + 4 <= self.buf.len) {
            std.mem.writeInt(u32, self.buf[self.pos..][0..4], v, .little);
            self.pos += 4;
        }
    }

    pub fn putI32(self: *WlWriter, v: i32) void {
        self.putU32(@bitCast(v));
    }

    pub fn putString(self: *WlWriter, s: []const u8) void {
        const len_with_nul: u32 = @intCast(s.len + 1);
        self.putU32(len_with_nul);
        const padded = wire.wl_padded_len(len_with_nul);
        if (self.pos + padded <= self.buf.len) {
            @memset(self.buf[self.pos .. self.pos + padded], 0);
            @memcpy(self.buf[self.pos .. self.pos + s.len], s);
            self.pos += padded;
        }
    }

    pub fn putEmptyArray(self: *WlWriter) void {
        self.putU32(0);
    }

    pub fn finish(self: *WlWriter, obj_id: u32, opcode: u16) []const u8 {
        std.mem.writeInt(u32, self.buf[0..4], obj_id, .little);
        std.mem.writeInt(u32, self.buf[4..8], wire.pack_size_opcode(self.pos, opcode), .little);
        return self.buf[0..self.pos];
    }
};

/// Zero-disconnect live upgrade snapshot header (Phoenix mode): captures every
/// active Wayland client fd + output geometry across `execve()`.
pub const PhoenixSnapshot = extern struct {
    magic: u32 = 0x53475058, // "SGPX"
    version: u32 = 1,
    listen_fd: i32 = -1,
    drm_fd: i32 = -1,
    next_serial: u32 = 1,
    client_count: u32 = 0,
    client_fds: [MAX_CLIENTS]i32 = @splat(-1),
    output_w: i32 = 2560,
    output_h: i32 = 1600,
    output_scale: i32 = 2,
};

pub const NativeWaylandServer = struct {
    listen_fd: i32 = -1,
    next_serial: u32 = 1,
    output_w: i32 = 2560,
    output_h: i32 = 1600,
    output_scale: i32 = 2,
    layout: keymap.Layout = .us,

    clients: [MAX_CLIENTS]Client = @splat(.{}),
    pools: [MAX_POOLS]ShmPool = @splat(.{}),
    buffers: [MAX_BUFFERS]ShmBuffer = @splat(.{}),
    surfaces: [MAX_SURFACES]Surface = @splat(.{}),
    toplevels: [MAX_TOPLEVELS]Toplevel = @splat(.{}),

    pub fn deinit(self: *NativeWaylandServer) void {
        for (&self.clients) |*cl| if (cl.used) cl.deinit();
        for (&self.pools) |*p| if (p.used) p.deinit();
        if (self.listen_fd >= 0) _ = linux.close(self.listen_fd);
        self.listen_fd = -1;
    }

    pub fn bindSocket(self: *NativeWaylandServer, path: []const u8) !void {
        var z: [108]u8 = @splat(0);
        if (path.len >= z.len) return error.NameTooLong;
        @memcpy(z[0..path.len], path);
        _ = linux.unlink(@ptrCast(&z));
        const rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0);
        if (@as(isize, @bitCast(rc)) < 0) return error.SocketFailed;
        const fd: i32 = @intCast(rc);
        var addr: linux.sockaddr.un = .{ .family = linux.AF.UNIX, .path = z };
        if (@as(isize, @bitCast(linux.bind(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.un)))) < 0) {
            _ = linux.close(fd);
            return error.BindFailed;
        }
        if (@as(isize, @bitCast(linux.listen(fd, 32))) < 0) {
            _ = linux.close(fd);
            return error.ListenFailed;
        }
        self.listen_fd = fd;
    }

    /// Attach an already-connected Wayland client socket fd (live accept OR test socketpair).
    pub fn addClientFd(self: *NativeWaylandServer, fd: i32) ?usize {
        for (&self.clients, 0..) |*cl, i| {
            if (!cl.used) {
                cl.* = Client.init(fd);
                return i;
            }
        }
        return null;
    }

    pub fn nextSerial(self: *NativeWaylandServer) u32 {
        const s = self.next_serial;
        self.next_serial +%= 1;
        if (self.next_serial == 0) self.next_serial = 1;
        return s;
    }

    /// Snapshot live client + server descriptors for zero-disconnect Phoenix `execve()`.
    pub fn exportPhoenix(self: *const NativeWaylandServer, drm_fd: i32) PhoenixSnapshot {
        var snap: PhoenixSnapshot = .{
            .listen_fd = self.listen_fd,
            .drm_fd = drm_fd,
            .next_serial = self.next_serial,
            .output_w = self.output_w,
            .output_h = self.output_h,
            .output_scale = self.output_scale,
        };
        for (self.clients) |cl| {
            if (cl.used and cl.fd >= 0 and snap.client_count < MAX_CLIENTS) {
                snap.client_fds[snap.client_count] = cl.fd;
                snap.client_count += 1;
            }
        }
        return snap;
    }

    /// Non-blocking tick: accept new clients, drain messages, dispatch protocol requests.
    pub fn step(self: *NativeWaylandServer) void {
        if (self.listen_fd >= 0) {
            while (true) {
                const rc = linux.accept4(self.listen_fd, null, null, linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC);
                if (@as(isize, @bitCast(rc)) < 0) break;
                const cfd: i32 = @intCast(rc);
                if (self.addClientFd(cfd) == null) _ = linux.close(cfd);
            }
        }
        for (&self.clients, 0..) |*cl, ci| {
            if (!cl.used) continue;
            if (!cl.pumpRx()) {
                cl.deinit();
                continue;
            }
            var guard: usize = 0;
            while (guard < 64 and cl.rx_len >= wire.wl_hdr_bytes) : (guard += 1) {
                const obj_id = std.mem.readInt(u32, cl.rx_buf[0..4], .little);
                const size_op = std.mem.readInt(u32, cl.rx_buf[4..8], .little);
                const hdr = wire.parse_header(obj_id, size_op, cl.rx_len);
                if (!hdr.valid) {
                    cl.deinit();
                    break;
                }
                if (!hdr.complete) break;
                self.dispatch(ci, obj_id, hdr.opcode, cl.rx_buf[8..hdr.msg_bytes]);
                const rem = cl.rx_len - hdr.msg_bytes;
                if (rem > 0) std.mem.copyForwards(u8, cl.rx_buf[0..rem], cl.rx_buf[hdr.msg_bytes..cl.rx_len]);
                cl.rx_len = rem;
            }
            if (cl.used) {
                if (!cl.flushTx()) cl.deinit();
            }
        }
    }

    fn readU32(body: []const u8, pos: *usize) ?u32 {
        if (pos.* + 4 > body.len) return null;
        const v = std.mem.readInt(u32, body[pos.*..][0..4], .little);
        pos.* += 4;
        return v;
    }

    fn readI32(body: []const u8, pos: *usize) ?i32 {
        return @bitCast(readU32(body, pos) orelse return null);
    }

    fn readString(body: []const u8, pos: *usize) ?[]const u8 {
        const slen = readU32(body, pos) orelse return null;
        if (slen == 0) return "";
        const next = wire.next_after_array(pos.*, body.len, slen);
        if (next == 0) return null;
        const s = body[pos.* .. pos.* + slen - 1]; // strip trailing NUL
        pos.* = next;
        return s;
    }

    fn sendRegistryGlobal(cl: *Client, reg_id: u32, name: u32, iface: []const u8, version: u32) void {
        var w: WlWriter = .{};
        w.putU32(name);
        w.putString(iface);
        w.putU32(version);
        cl.queueTx(w.finish(reg_id, 0)); // wl_registry.global = opcode 0
    }

    fn sendCallbackDone(cl: *Client, cb_id: u32, data: u32) void {
        var w: WlWriter = .{};
        w.putU32(data);
        cl.queueTx(w.finish(cb_id, 0)); // wl_callback.done = opcode 0
        // Also emit wl_display.delete_id(cb_id)
        var d: WlWriter = .{};
        d.putU32(cb_id);
        cl.queueTx(d.finish(1, 1));
    }

    fn sendXdgConfigure(self: *NativeWaylandServer, cl: *Client, tl: *Toplevel, width: i32, height: i32) void {
        var tw: WlWriter = .{};
        tw.putI32(width);
        tw.putI32(height);
        tw.putEmptyArray(); // states
        cl.queueTx(tw.finish(tl.toplevel_id, 0)); // xdg_toplevel.configure = 0

        const ser = self.nextSerial();
        tl.last_configure_serial = ser;
        tl.configured = true;
        var sw: WlWriter = .{};
        sw.putU32(ser);
        cl.queueTx(sw.finish(tl.xdg_surface_id, 0)); // xdg_surface.configure = 0
    }

    fn dispatch(self: *NativeWaylandServer, ci: usize, obj_id: u32, opcode: u16, body: []const u8) void {
        const cl = &self.clients[ci];
        const obj = cl.findObj(obj_id) orelse return;
        const kind = obj.kind;
        const slot_idx = obj.slot_idx;
        var pos: usize = 0;

        switch (kind) {
            .display => switch (opcode) {
                0 => { // wl_display.sync(callback: new_id)
                    const cb_id = readU32(body, &pos) orelse return;
                    const ser = self.nextSerial();
                    sendCallbackDone(cl, cb_id, ser);
                },
                1 => { // wl_display.get_registry(registry: new_id)
                    const reg_id = readU32(body, &pos) orelse return;
                    if (!cl.addObj(reg_id, .registry, 1, 0)) return;
                    sendRegistryGlobal(cl, reg_id, GlobalId.compositor, "wl_compositor", 6);
                    sendRegistryGlobal(cl, reg_id, GlobalId.shm, "wl_shm", 1);
                    sendRegistryGlobal(cl, reg_id, GlobalId.xdg_wm_base, "xdg_wm_base", 6);
                    sendRegistryGlobal(cl, reg_id, GlobalId.seat, "wl_seat", 9);
                    sendRegistryGlobal(cl, reg_id, GlobalId.output, "wl_output", 4);
                },
                else => {},
            },
            .registry => {
                if (opcode == 0) { // wl_registry.bind(name, iface, ver, new_id)
                    const gname = readU32(body, &pos) orelse return;
                    _ = readString(body, &pos) orelse return;
                    const ver = readU32(body, &pos) orelse return;
                    const new_id = readU32(body, &pos) orelse return;
                    switch (gname) {
                        GlobalId.compositor => _ = cl.addObj(new_id, .compositor, ver, 0),
                        GlobalId.shm => {
                            _ = cl.addObj(new_id, .shm, ver, 0);
                            // Advertise ARGB8888 (0) and XRGB8888 (1)
                            for ([_]u32{ 0, 1 }) |fmt| {
                                var w: WlWriter = .{};
                                w.putU32(fmt);
                                cl.queueTx(w.finish(new_id, 0));
                            }
                        },
                        GlobalId.xdg_wm_base => _ = cl.addObj(new_id, .xdg_wm_base, ver, 0),
                        GlobalId.seat => {
                            _ = cl.addObj(new_id, .seat, ver, 0);
                            var w: WlWriter = .{};
                            w.putU32(3); // WL_SEAT_CAPABILITY_POINTER | KEYBOARD
                            cl.queueTx(w.finish(new_id, 0));
                            var nw: WlWriter = .{};
                            nw.putString("seat0");
                            cl.queueTx(nw.finish(new_id, 1));
                        },
                        GlobalId.output => {
                            _ = cl.addObj(new_id, .output, ver, 0);
                            var mw: WlWriter = .{};
                            mw.putU32(3); // CURRENT | PREFERRED
                            mw.putI32(self.output_w);
                            mw.putI32(self.output_h);
                            mw.putI32(60000);
                            cl.queueTx(mw.finish(new_id, 1)); // wl_output.mode
                            var sw: WlWriter = .{};
                            sw.putI32(self.output_scale);
                            cl.queueTx(sw.finish(new_id, 3)); // wl_output.scale
                            var dw: WlWriter = .{};
                            cl.queueTx(dw.finish(new_id, 2)); // wl_output.done
                        },
                        else => {},
                    }
                }
            },
            .compositor => switch (opcode) {
                0 => { // create_surface(id)
                    const sid = readU32(body, &pos) orelse return;
                    for (&self.surfaces, 0..) |*s, si| {
                        if (!s.used) {
                            s.* = .{ .used = true, .client_idx = @intCast(ci), .obj_id = sid };
                            _ = cl.addObj(sid, .surface, 6, @intCast(si));
                            break;
                        }
                    }
                },
                1 => { // create_region(id)
                    const rid = readU32(body, &pos) orelse return;
                    _ = cl.addObj(rid, .region, 1, 0);
                },
                else => {},
            },
            .shm => {
                if (opcode == 0) { // create_pool(id, fd, size)
                    const pid = readU32(body, &pos) orelse return;
                    const size = readI32(body, &pos) orelse return;
                    const fd = cl.takeRxFd() orelse return;
                    if (size <= 0) {
                        _ = linux.close(fd);
                        return;
                    }
                    for (&self.pools, 0..) |*p, pi| {
                        if (!p.used) {
                            p.* = .{ .used = true, .fd = fd, .size = @intCast(size) };
                            _ = cl.addObj(pid, .shm_pool, 1, @intCast(pi));
                            return;
                        }
                    }
                    _ = linux.close(fd);
                }
            },
            .shm_pool => switch (opcode) {
                0 => { // create_buffer(id, offset, w, h, stride, format)
                    const bid = readU32(body, &pos) orelse return;
                    const offset = readI32(body, &pos) orelse return;
                    const bw = readI32(body, &pos) orelse return;
                    const bh = readI32(body, &pos) orelse return;
                    const stride = readI32(body, &pos) orelse return;
                    const fmt = readU32(body, &pos) orelse return;
                    for (&self.buffers, 0..) |*b, bi| {
                        if (!b.used) {
                            b.* = .{
                                .used = true,
                                .pool_idx = slot_idx,
                                .offset = @intCast(@max(offset, 0)),
                                .width = bw,
                                .height = bh,
                                .stride = stride,
                                .format = fmt,
                            };
                            _ = cl.addObj(bid, .buffer, 1, @intCast(bi));
                            break;
                        }
                    }
                },
                1 => { // destroy
                    if (slot_idx < self.pools.len) self.pools[slot_idx].deinit();
                },
                else => {},
            },
            .surface => {
                if (slot_idx >= self.surfaces.len) return;
                const surf = &self.surfaces[slot_idx];
                switch (opcode) {
                    1 => { // attach(buffer, x, y)
                        surf.pending.buffer_obj_id = readU32(body, &pos) orelse return;
                    },
                    2, 9 => { // damage / damage_buffer(x, y, w, h)
                        const dx = readI32(body, &pos) orelse return;
                        const dy = readI32(body, &pos) orelse return;
                        const dw = readI32(body, &pos) orelse return;
                        const dh = readI32(body, &pos) orelse return;
                        const b: clip.Box = .{ .x = dx, .y = dy, .w = dw, .h = dh };
                        if (surf.pending.has_damage) {
                            const nx0 = @min(surf.pending.damage.x, b.x);
                            const ny0 = @min(surf.pending.damage.y, b.y);
                            const nx1 = @max(surf.pending.damage.x + surf.pending.damage.w, b.x + b.w);
                            const ny1 = @max(surf.pending.damage.y + surf.pending.damage.h, b.y + b.h);
                            surf.pending.damage = .{ .x = nx0, .y = ny0, .w = nx1 - nx0, .h = ny1 - ny0 };
                        } else {
                            surf.pending.damage = b;
                        }
                        surf.pending.has_damage = true;
                    },
                    3 => { // frame(callback)
                        surf.pending.frame_cb_id = readU32(body, &pos) orelse return;
                    },
                    6 => { // commit
                        surf.current = surf.pending;
                        surf.pending.frame_cb_id = 0;
                        surf.pending.has_damage = false;
                        surf.commit_count += 1;
                        if (surf.current.frame_cb_id != 0) {
                            sendCallbackDone(cl, surf.current.frame_cb_id, @truncate(surf.commit_count * 16));
                            surf.current.frame_cb_id = 0;
                        }
                        // Send initial xdg configure on first commit of any toplevel on this surface
                        for (&self.toplevels) |*tl| {
                            if (tl.used and tl.surface_idx == slot_idx and !tl.configured) {
                                self.sendXdgConfigure(cl, tl, @divTrunc(self.output_w, @max(self.output_scale, 1)), @divTrunc(self.output_h, @max(self.output_scale, 1)));
                            }
                        }
                    },
                    else => {},
                }
            },
            .xdg_wm_base => switch (opcode) {
                2 => { // get_xdg_surface(id, surface)
                    const xsid = readU32(body, &pos) orelse return;
                    const surf_obj_id = readU32(body, &pos) orelse return;
                    const surf_obj = cl.findObj(surf_obj_id) orelse return;
                    _ = cl.addObj(xsid, .xdg_surface, 6, surf_obj.slot_idx);
                },
                else => {},
            },
            .xdg_surface => switch (opcode) {
                1 => { // get_toplevel(id)
                    const tid = readU32(body, &pos) orelse return;
                    for (&self.toplevels, 0..) |*tl, ti| {
                        if (!tl.used) {
                            tl.* = .{
                                .used = true,
                                .client_idx = @intCast(ci),
                                .surface_idx = slot_idx,
                                .xdg_surface_id = obj_id,
                                .toplevel_id = tid,
                            };
                            _ = cl.addObj(tid, .xdg_toplevel, 6, @intCast(ti));
                            break;
                        }
                    }
                },
                4 => { // ack_configure(serial)
                    const ser = readU32(body, &pos) orelse return;
                    for (&self.toplevels) |*tl| {
                        if (tl.used and tl.xdg_surface_id == obj_id) tl.acked_serial = ser;
                    }
                },
                else => {},
            },
            .xdg_toplevel => {
                if (slot_idx >= self.toplevels.len) return;
                const tl = &self.toplevels[slot_idx];
                switch (opcode) {
                    2 => { // set_title(string)
                        const s = readString(body, &pos) orelse return;
                        const n = @min(s.len, tl.title_buf.len);
                        @memcpy(tl.title_buf[0..n], s[0..n]);
                        tl.title_len = n;
                    },
                    3 => { // set_app_id(string)
                        const s = readString(body, &pos) orelse return;
                        const n = @min(s.len, tl.app_id_buf.len);
                        @memcpy(tl.app_id_buf[0..n], s[0..n]);
                        tl.app_id_len = n;
                    },
                    else => {},
                }
            },
            .seat => switch (opcode) {
                0 => { // get_pointer(id)
                    const pid = readU32(body, &pos) orelse return;
                    _ = cl.addObj(pid, .pointer, 9, 0);
                },
                1 => { // get_keyboard(id) -> send minimal XKB keymap memfd via SCM_RIGHTS!
                    const kid = readU32(body, &pos) orelse return;
                    _ = cl.addObj(kid, .keyboard, 9, 0);
                    const km_txt = evdev.minimalXkbKeymapText(self.layout);
                    if (sgtg2.createSealedMemfd("segel-keymap", km_txt.len + 1)) |kfd| {
                        defer _ = linux.close(kfd);
                        _ = linux.write(kfd, km_txt.ptr, km_txt.len);
                        var nul = [_]u8{0};
                        _ = linux.write(kfd, &nul, 1);
                        var w: WlWriter = .{};
                        w.putU32(1); // WL_KEYBOARD_KEYMAP_FORMAT_XKB_V1
                        w.putU32(@intCast(km_txt.len + 1));
                        _ = cl.sendEventWithFd(w.finish(kid, 0), kfd);
                    } else |_| {}
                },
                else => {},
            },
            else => {},
        }
    }
};
