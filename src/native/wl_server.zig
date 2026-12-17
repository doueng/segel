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
pub const MAX_POPUPS = 32;
pub const MAX_POSITIONERS = 32;
pub const MAX_SUBSURFACES = 64;
pub const MAX_LAYER_SURFACES = 32;
pub const MAX_BUFFERS = 128;
pub const MAX_POOLS = 64;
pub const MAX_DATA_SOURCES = 16;
pub const MAX_DATA_OFFERS = 32;
pub const MAX_DMABUF_PARAMS = 32;
pub const MAX_SCREENCOPY_FRAMES = 16;

pub const ObjKind = enum(u8) {
    none = 0,
    display,
    registry,
    callback,
    compositor,
    subcompositor,
    surface,
    subsurface,
    region,
    shm,
    shm_pool,
    buffer,
    xdg_wm_base,
    xdg_positioner,
    xdg_surface,
    xdg_toplevel,
    xdg_popup,
    seat,
    keyboard,
    pointer,
    output,
    viewporter,
    viewport,
    fractional_scale_manager,
    fractional_scale,
    xdg_decoration_manager,
    xdg_toplevel_decoration,
    layer_shell,
    layer_surface,
    data_device_manager,
    data_source,
    data_device,
    data_offer,
    linux_dmabuf,
    linux_buffer_params,
    screencopy_manager,
    screencopy_frame,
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
    client_idx: u16 = 0,
    fd: i32 = -1,
    size: usize = 0,
    mapped: ?[]align(std.heap.page_size_min) u8 = null,

    /// The pool's bytes, mapped read-only on first use and again after a
    /// resize. Null when the fd is shorter than the size the client claimed
    /// (reading past its end would SIGBUS).
    pub fn view(self: *ShmPool) ?[]const u8 {
        if (self.fd < 0 or self.size == 0) return null;
        if (self.mapped) |m| {
            if (m.len == self.size) return m;
            _ = linux.munmap(m.ptr, m.len);
            self.mapped = null;
        }
        const end = linux.lseek(self.fd, 0, linux.SEEK.END);
        if (linux.errno(end) != .SUCCESS or end < self.size) return null;
        const rc = linux.mmap(null, self.size, .{ .READ = true }, .{ .TYPE = .SHARED }, self.fd, 0);
        if (linux.errno(rc) != .SUCCESS) return null;
        const p: [*]align(std.heap.page_size_min) u8 = @ptrFromInt(rc);
        self.mapped = p[0..self.size];
        return self.mapped.?;
    }

    pub fn deinit(self: *ShmPool) void {
        if (self.mapped) |m| _ = linux.munmap(m.ptr, m.len);
        if (self.fd >= 0) _ = linux.close(self.fd);
        self.* = .{};
    }
};

pub const BufferKind = enum(u8) {
    shm = 0,
    dmabuf = 1,
};

pub const DmabufPlane = struct {
    fd: i32 = -1,
    offset: u32 = 0,
    stride: u32 = 0,
    modifier: u64 = 0,
};

pub const DmabufParams = struct {
    used: bool = false,
    client_idx: u16 = 0,
    plane_count: u8 = 0,
    planes: [4]DmabufPlane = @splat(.{}),

    pub fn deinit(self: *DmabufParams) void {
        for (&self.planes) |*p| {
            if (p.fd >= 0) _ = linux.close(p.fd);
        }
        self.* = .{};
    }
};

pub const Buffer = struct {
    used: bool = false,
    client_idx: u16 = 0,
    obj_id: u32 = 0,
    kind: BufferKind = .shm,
    pool_idx: u16 = 0,
    offset: u32 = 0,
    width: i32 = 0,
    height: i32 = 0,
    stride: i32 = 0,
    format: u32 = 0,
    dmabuf_planes: [4]DmabufPlane = @splat(.{}),
    dmabuf_plane_count: u8 = 0,

    pub fn deinit(self: *Buffer) void {
        if (self.kind == .dmabuf) {
            for (&self.dmabuf_planes) |*p| {
                if (p.fd >= 0) _ = linux.close(p.fd);
            }
        }
        self.* = .{};
    }
};

/// What a committed surface shows, for the renderer's texture cache.
pub const CommittedBuffer = union(enum) {
    /// The surface has no buffer now (attach(null) or destroyed): drop its texture.
    none,
    /// wl_shm pixels, valid only during the hook (the buffer is released right after).
    shm: struct { pixels: []const u8, format: u32, width: i32, height: i32, stride: i32 },
    /// A zwp_linux_dmabuf_v1 buffer; the fds stay owned by the server.
    dmabuf: *const Buffer,
};

/// Called on every wl_surface.commit that changes what the surface shows
/// (and with `.none` when it is destroyed), before the buffer is released.
pub const CommitHook = struct {
    ctx: ?*anyopaque = null,
    func: ?*const fn (ctx: ?*anyopaque, surface_idx: u16, buf: CommittedBuffer) void = null,

    fn call(self: CommitHook, surface_idx: u16, buf: CommittedBuffer) void {
        if (self.func) |f| f(self.ctx, surface_idx, buf);
    }
};

pub const SurfaceState = struct {
    buffer_obj_id: u32 = 0,
    frame_cb_id: u32 = 0,
    damage: clip.Box = .{},
    has_damage: bool = false,
    viewport_src: [4]i32 = .{ -256, -256, -256, -256 }, // 24.8 fixed (-1.0 = unset)
    viewport_dst_w: i32 = -1,
    viewport_dst_h: i32 = -1,
    window_geom: clip.Box = .{},
    has_window_geom: bool = false,
};

pub const Surface = struct {
    used: bool = false,
    client_idx: u16 = 0,
    obj_id: u32 = 0,
    pending: SurfaceState = .{},
    current: SurfaceState = .{},
    commit_count: u64 = 0,
    entered_output: bool = false,
};

pub const Subsurface = struct {
    used: bool = false,
    client_idx: u16 = 0,
    surface_idx: u16 = 0,
    parent_surface_idx: u16 = 0,
    x: i32 = 0,
    y: i32 = 0,
    sync: bool = true,
    z_order: i32 = 0,
};

pub const XdgPositioner = struct {
    used: bool = false,
    client_idx: u16 = 0,
    width: i32 = 0,
    height: i32 = 0,
    anchor_x: i32 = 0,
    anchor_y: i32 = 0,
    anchor_w: i32 = 0,
    anchor_h: i32 = 0,
    anchor: u32 = 0,
    gravity: u32 = 0,
    constraint_adjustment: u32 = 0,
    offset_x: i32 = 0,
    offset_y: i32 = 0,
};

pub const Toplevel = struct {
    used: bool = false,
    client_idx: u16 = 0,
    surface_idx: u16 = 0,
    xdg_surface_id: u32 = 0,
    toplevel_id: u32 = 0,
    parent_toplevel_id: u32 = 0,
    title_buf: [128]u8 = @splat(0),
    title_len: usize = 0,
    app_id_buf: [128]u8 = @splat(0),
    app_id_len: usize = 0,
    last_configure_serial: u32 = 0,
    acked_serial: u32 = 0,
    configured: bool = false,
    fullscreen: bool = false,
    maximized: bool = false,
    decoration_mode: u32 = 2, // ZXD_TOPLEVEL_DECORATION_V1_MODE_SERVER_SIDE
    close_sent: bool = false,

    pub fn title(self: *const Toplevel) []const u8 {
        return self.title_buf[0..self.title_len];
    }
    pub fn appId(self: *const Toplevel) []const u8 {
        return self.app_id_buf[0..self.app_id_len];
    }
};

pub const XdgPopup = struct {
    used: bool = false,
    client_idx: u16 = 0,
    surface_idx: u16 = 0,
    parent_surface_idx: u16 = 0,
    xdg_surface_id: u32 = 0,
    popup_id: u32 = 0,
    x: i32 = 0,
    y: i32 = 0,
    width: i32 = 0,
    height: i32 = 0,
    last_configure_serial: u32 = 0,
    acked_serial: u32 = 0,
    configured: bool = false,
    grabbed: bool = false,
};

pub const LayerSurface = struct {
    used: bool = false,
    client_idx: u16 = 0,
    surface_idx: u16 = 0,
    obj_id: u32 = 0,
    layer: u32 = 2, // top
    namespace_buf: [64]u8 = @splat(0),
    namespace_len: usize = 0,
    width: u32 = 0,
    height: u32 = 0,
    anchor: u32 = 0,
    exclusive_zone: i32 = 0,
    margin_top: i32 = 0,
    margin_right: i32 = 0,
    margin_bottom: i32 = 0,
    margin_left: i32 = 0,
    keyboard_interactivity: u32 = 0,
    last_configure_serial: u32 = 0,
    acked_serial: u32 = 0,
    configured: bool = false,

    pub fn namespace(self: *const LayerSurface) []const u8 {
        return self.namespace_buf[0..self.namespace_len];
    }
};

pub const DataSource = struct {
    used: bool = false,
    client_idx: u16 = 0,
    obj_id: u32 = 0,
    mime_bufs: [8][64]u8 = @splat(@splat(0)),
    mime_lens: [8]u8 = @splat(0),
    mime_count: usize = 0,

    pub fn addMime(self: *DataSource, mime: []const u8) void {
        if (self.mime_count >= self.mime_bufs.len or mime.len == 0) return;
        const n = @min(mime.len, self.mime_bufs[0].len);
        @memcpy(self.mime_bufs[self.mime_count][0..n], mime[0..n]);
        self.mime_lens[self.mime_count] = @intCast(n);
        self.mime_count += 1;
    }

    pub fn mimeAt(self: *const DataSource, idx: usize) []const u8 {
        return self.mime_bufs[idx][0..self.mime_lens[idx]];
    }
};

pub const DataOffer = struct {
    used: bool = false,
    client_idx: u16 = 0,
    obj_id: u32 = 0,
    source_idx: u16 = 0,
};

pub const ScreencopyFrame = struct {
    used: bool = false,
    client_idx: u16 = 0,
    obj_id: u32 = 0,
    overlay_cursor: bool = false,
    x: i32 = 0,
    y: i32 = 0,
    width: i32 = 0,
    height: i32 = 0,
    copied_buffer_id: u32 = 0,
    ready_sent: bool = false,
};

/// Global names announced on `wl_registry.global`.
pub const GlobalId = struct {
    pub const compositor: u32 = 1;
    pub const subcompositor: u32 = 2;
    pub const shm: u32 = 3;
    pub const xdg_wm_base: u32 = 4;
    pub const seat: u32 = 5;
    pub const output: u32 = 6;
    pub const viewporter: u32 = 7;
    pub const fractional_scale_manager: u32 = 8;
    pub const xdg_decoration_manager: u32 = 9;
    pub const layer_shell: u32 = 10;
    pub const data_device_manager: u32 = 11;
    pub const linux_dmabuf: u32 = 12;
    pub const screencopy_manager: u32 = 13;
};

pub const Client = struct {
    used: bool = false,
    fd: i32 = -1,
    objects: [MAX_OBJECTS]ObjEntry = @splat(.{}),
    next_server_id: u32 = wire.wl_server_id_min,
    rx_buf: [16384]u8 = undefined,
    rx_len: usize = 0,
    rx_fds: [32]i32 = @splat(-1),
    rx_fd_count: usize = 0,
    tx_buf: [32768]u8 = undefined,
    tx_len: usize = 0,
    tx_off: usize = 0,
    last_ping_serial: u32 = 0,
    last_pong_serial: u32 = 0,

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

    pub fn allocServerId(self: *Client) u32 {
        const id = self.next_server_id;
        self.next_server_id +%= 1;
        if (self.next_server_id < wire.wl_server_id_min) self.next_server_id = wire.wl_server_id_min;
        return id;
    }

    pub fn findObj(self: *Client, id: u32) ?*ObjEntry {
        for (&self.objects) |*o| if (o.used and o.id == id) return o;
        return null;
    }

    pub fn findFirstObjOfKind(self: *const Client, kind: ObjKind) ?u32 {
        for (self.objects) |o| if (o.used and o.kind == kind) return o.id;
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

    fn removeObj(self: *Client, id: u32) void {
        if (id <= 1) return;
        for (&self.objects) |*o| {
            if (o.used and o.id == id) {
                o.* = .{};
                break;
            }
        }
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

    pub fn putFixed(self: *WlWriter, v: f32) void {
        const fixed: i32 = @intFromFloat(@round(v * 256.0));
        self.putI32(fixed);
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

    pub fn putArray(self: *WlWriter, bytes: []const u8) void {
        const blen: u32 = @intCast(bytes.len);
        self.putU32(blen);
        const padded = wire.wl_padded_len(blen);
        if (self.pos + padded <= self.buf.len) {
            @memset(self.buf[self.pos .. self.pos + padded], 0);
            @memcpy(self.buf[self.pos .. self.pos + bytes.len], bytes);
            self.pos += padded;
        }
    }

    pub fn putU32Array(self: *WlWriter, vals: []const u32) void {
        const blen: u32 = @intCast(vals.len * 4);
        self.putU32(blen);
        for (vals) |v| self.putU32(v);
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
    output_scale_120: u32 = 240,
};

pub const NativeWaylandServer = struct {
    listen_fd: i32 = -1,
    next_serial: u32 = 1,
    output_w: i32 = 2560,
    output_h: i32 = 1600,
    output_scale: i32 = 2,
    output_scale_120: u32 = 240,
    repeat_rate: i32 = 40,
    repeat_delay: i32 = 250,
    layout: keymap.Layout = .us,
    commit_hook: CommitHook = .{},

    clients: [MAX_CLIENTS]Client = @splat(.{}),
    pools: [MAX_POOLS]ShmPool = @splat(.{}),
    buffers: [MAX_BUFFERS]Buffer = @splat(.{}),
    surfaces: [MAX_SURFACES]Surface = @splat(.{}),
    subsurfaces: [MAX_SUBSURFACES]Subsurface = @splat(.{}),
    positioners: [MAX_POSITIONERS]XdgPositioner = @splat(.{}),
    toplevels: [MAX_TOPLEVELS]Toplevel = @splat(.{}),
    popups: [MAX_POPUPS]XdgPopup = @splat(.{}),
    layer_surfaces: [MAX_LAYER_SURFACES]LayerSurface = @splat(.{}),
    data_sources: [MAX_DATA_SOURCES]DataSource = @splat(.{}),
    data_offers: [MAX_DATA_OFFERS]DataOffer = @splat(.{}),
    dmabuf_params: [MAX_DMABUF_PARAMS]DmabufParams = @splat(.{}),
    screencopy_frames: [MAX_SCREENCOPY_FRAMES]ScreencopyFrame = @splat(.{}),

    selection_source_idx: ?u16 = null,
    focused_client: ?usize = null,
    focused_surface_id: u32 = 0,

    pub fn deinit(self: *NativeWaylandServer) void {
        for (&self.clients) |*cl| if (cl.used) cl.deinit();
        for (&self.buffers) |*b| if (b.used) b.deinit();
        for (&self.dmabuf_params) |*dp| if (dp.used) dp.deinit();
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
            .output_scale_120 = self.output_scale_120,
        };
        for (self.clients) |cl| {
            if (cl.used and cl.fd >= 0 and snap.client_count < MAX_CLIENTS) {
                snap.client_fds[snap.client_count] = cl.fd;
                snap.client_count += 1;
            }
        }
        return snap;
    }

    /// Rehydrate a live Wayland server from a `PhoenixSnapshot` without dropping client fds.
    pub fn importPhoenix(snap: PhoenixSnapshot) !NativeWaylandServer {
        if (snap.magic != 0x53475058) return error.InvalidPhoenixMagic;
        if (snap.version != 1) return error.UnsupportedPhoenixVersion;
        if (snap.client_count > MAX_CLIENTS) return error.InvalidClientCount;
        var srv: NativeWaylandServer = .{
            .listen_fd = snap.listen_fd,
            .next_serial = if (snap.next_serial == 0) 1 else snap.next_serial,
            .output_w = if (snap.output_w > 0) snap.output_w else 2560,
            .output_h = if (snap.output_h > 0) snap.output_h else 1600,
            .output_scale = if (snap.output_scale > 0) snap.output_scale else 2,
            .output_scale_120 = if (snap.output_scale_120 > 0) snap.output_scale_120 else 240,
        };
        for (0..snap.client_count) |i| {
            if (snap.client_fds[i] >= 0) {
                _ = srv.addClientFd(snap.client_fds[i]);
            }
        }
        return srv;
    }

    /// Release ownership of client/listen fds without closing them (used right after exportPhoenix
    /// when handing live fds across execve or into an imported server instance).
    pub fn detachFdsWithoutClosing(self: *NativeWaylandServer) void {
        self.listen_fd = -1;
        for (&self.clients) |*cl| {
            cl.fd = -1;
            cl.used = false;
        }
    }

    fn cleanupClient(self: *NativeWaylandServer, ci: usize) void {
        const ci16: u16 = @intCast(ci);
        for (&self.toplevels) |*tl| if (tl.used and tl.client_idx == ci16) {
            tl.* = .{};
        };
        for (&self.popups) |*pp| if (pp.used and pp.client_idx == ci16) {
            pp.* = .{};
        };
        for (&self.positioners) |*ps| if (ps.used and ps.client_idx == ci16) {
            ps.* = .{};
        };
        for (&self.layer_surfaces) |*ls| if (ls.used and ls.client_idx == ci16) {
            ls.* = .{};
        };
        for (&self.subsurfaces) |*ss| if (ss.used and ss.client_idx == ci16) {
            ss.* = .{};
        };
        for (&self.surfaces) |*s| if (s.used and s.client_idx == ci16) {
            s.* = .{};
        };
        for (&self.buffers) |*b| if (b.used and b.client_idx == ci16) b.deinit();
        for (&self.dmabuf_params) |*dp| if (dp.used and dp.client_idx == ci16) dp.deinit();
        for (&self.pools) |*p| if (p.used and p.client_idx == ci16) p.deinit();
        for (&self.data_sources, 0..) |*ds, idx| {
            if (ds.used and ds.client_idx == ci16) {
                if (self.selection_source_idx == @as(u16, @intCast(idx))) self.selection_source_idx = null;
                ds.* = .{};
            }
        }
        for (&self.data_offers) |*do| if (do.used and do.client_idx == ci16) {
            do.* = .{};
        };
        for (&self.screencopy_frames) |*sf| if (sf.used and sf.client_idx == ci16) {
            sf.* = .{};
        };
        if (self.focused_client == ci) {
            self.focused_client = null;
            self.focused_surface_id = 0;
        }
        self.clients[ci].deinit();
    }

    // ---- Server -> Client event emitters ----

    pub fn sendDeleteId(cl: *Client, id: u32) void {
        if (!wire.is_client_id(id)) return;
        var d: WlWriter = .{};
        d.putU32(id);
        cl.queueTx(d.finish(1, 1)); // wl_display.delete_id = opcode 1
    }

    /// Hand the commit hook what `buffer_obj_id` shows on surface `surface_idx`.
    fn reportCommit(self: *NativeWaylandServer, cl: *Client, surface_idx: u16, buffer_obj_id: u32) void {
        if (self.commit_hook.func == null) return;
        if (buffer_obj_id == 0) return self.commit_hook.call(surface_idx, .none);
        const ent = cl.findObj(buffer_obj_id) orelse return;
        if (ent.kind != .buffer or ent.slot_idx >= self.buffers.len) return;
        const b = &self.buffers[ent.slot_idx];
        if (!b.used) return;
        switch (b.kind) {
            .dmabuf => self.commit_hook.call(surface_idx, .{ .dmabuf = b }),
            .shm => {
                if (b.pool_idx >= self.pools.len or b.width <= 0 or b.height <= 0 or b.stride <= 0) return;
                const bytes = self.pools[b.pool_idx].view() orelse return;
                const need = @as(usize, b.offset) + @as(usize, @intCast(b.stride)) * @as(usize, @intCast(b.height));
                if (need > bytes.len) return;
                self.commit_hook.call(surface_idx, .{ .shm = .{
                    .pixels = bytes[b.offset..need],
                    .format = b.format,
                    .width = b.width,
                    .height = b.height,
                    .stride = b.stride,
                } });
            },
        }
    }

    pub fn sendBufferRelease(self: *NativeWaylandServer, ci: usize, buffer_obj_id: u32) void {
        if (ci >= MAX_CLIENTS or !self.clients[ci].used or buffer_obj_id == 0) return;
        const cl = &self.clients[ci];
        if (cl.findObj(buffer_obj_id) == null) return;
        var w: WlWriter = .{};
        cl.queueTx(w.finish(buffer_obj_id, 0)); // wl_buffer.release = opcode 0
    }

    pub fn sendSurfaceEnter(self: *NativeWaylandServer, ci: usize, surface_obj_id: u32) void {
        if (ci >= MAX_CLIENTS or !self.clients[ci].used) return;
        const cl = &self.clients[ci];
        const out_id = cl.findFirstObjOfKind(.output) orelse return;
        var w: WlWriter = .{};
        w.putU32(out_id);
        cl.queueTx(w.finish(surface_obj_id, 0)); // wl_surface.enter = opcode 0
    }

    pub fn sendSurfaceLeave(self: *NativeWaylandServer, ci: usize, surface_obj_id: u32) void {
        if (ci >= MAX_CLIENTS or !self.clients[ci].used) return;
        const cl = &self.clients[ci];
        const out_id = cl.findFirstObjOfKind(.output) orelse return;
        var w: WlWriter = .{};
        w.putU32(out_id);
        cl.queueTx(w.finish(surface_obj_id, 1)); // wl_surface.leave = opcode 1
    }

    pub fn sendXdgPing(self: *NativeWaylandServer, ci: usize) ?u32 {
        if (ci >= MAX_CLIENTS or !self.clients[ci].used) return null;
        const cl = &self.clients[ci];
        const wm_id = cl.findFirstObjOfKind(.xdg_wm_base) orelse return null;
        const ser = self.nextSerial();
        cl.last_ping_serial = ser;
        var w: WlWriter = .{};
        w.putU32(ser);
        cl.queueTx(w.finish(wm_id, 0)); // xdg_wm_base.ping = opcode 0
        _ = cl.flushTx();
        return ser;
    }

    pub fn sendToplevelClose(self: *NativeWaylandServer, tl_idx: usize) void {
        if (tl_idx >= MAX_TOPLEVELS or !self.toplevels[tl_idx].used) return;
        const tl = &self.toplevels[tl_idx];
        const cl = &self.clients[tl.client_idx];
        if (!cl.used) return;
        var w: WlWriter = .{};
        cl.queueTx(w.finish(tl.toplevel_id, 1)); // xdg_toplevel.close = opcode 1
        tl.close_sent = true;
        _ = cl.flushTx();
    }

    pub fn sendPopupDone(self: *NativeWaylandServer, popup_idx: usize) void {
        if (popup_idx >= MAX_POPUPS or !self.popups[popup_idx].used) return;
        const pp = &self.popups[popup_idx];
        const cl = &self.clients[pp.client_idx];
        if (!cl.used) return;
        var w: WlWriter = .{};
        cl.queueTx(w.finish(pp.popup_id, 1)); // xdg_popup.popup_done = opcode 1
        _ = cl.flushTx();
    }

    pub fn sendLayerSurfaceClosed(self: *NativeWaylandServer, ls_idx: usize) void {
        if (ls_idx >= MAX_LAYER_SURFACES or !self.layer_surfaces[ls_idx].used) return;
        const ls = &self.layer_surfaces[ls_idx];
        const cl = &self.clients[ls.client_idx];
        if (!cl.used) return;
        var w: WlWriter = .{};
        cl.queueTx(w.finish(ls.obj_id, 1)); // zwlr_layer_surface_v1.closed = opcode 1
        _ = cl.flushTx();
    }

    pub fn sendKeyboardEnter(self: *NativeWaylandServer, ci: usize, surface_obj_id: u32, keys: []const u32) void {
        if (ci >= MAX_CLIENTS or !self.clients[ci].used) return;
        const cl = &self.clients[ci];
        const kbd_id = cl.findFirstObjOfKind(.keyboard) orelse return;
        var w: WlWriter = .{};
        w.putU32(self.nextSerial());
        w.putU32(surface_obj_id);
        w.putU32Array(keys);
        cl.queueTx(w.finish(kbd_id, 1)); // wl_keyboard.enter = opcode 1
        self.focused_client = ci;
        self.focused_surface_id = surface_obj_id;
        _ = cl.flushTx();
    }

    pub fn sendKeyboardLeave(self: *NativeWaylandServer, ci: usize, surface_obj_id: u32) void {
        if (ci >= MAX_CLIENTS or !self.clients[ci].used) return;
        const cl = &self.clients[ci];
        const kbd_id = cl.findFirstObjOfKind(.keyboard) orelse return;
        var w: WlWriter = .{};
        w.putU32(self.nextSerial());
        w.putU32(surface_obj_id);
        cl.queueTx(w.finish(kbd_id, 2)); // wl_keyboard.leave = opcode 2
        if (self.focused_client == ci) {
            self.focused_client = null;
            self.focused_surface_id = 0;
        }
        _ = cl.flushTx();
    }

    pub fn sendKeyboardKey(self: *NativeWaylandServer, ci: usize, time_ms: u32, key: u32, pressed: bool) void {
        if (ci >= MAX_CLIENTS or !self.clients[ci].used) return;
        const cl = &self.clients[ci];
        const kbd_id = cl.findFirstObjOfKind(.keyboard) orelse return;
        var w: WlWriter = .{};
        w.putU32(self.nextSerial());
        w.putU32(time_ms);
        w.putU32(key);
        w.putU32(if (pressed) 1 else 0);
        cl.queueTx(w.finish(kbd_id, 3)); // wl_keyboard.key = opcode 3
        _ = cl.flushTx();
    }

    pub fn sendKeyboardModifiers(self: *NativeWaylandServer, ci: usize, depressed: u32, latched: u32, locked: u32, group: u32) void {
        if (ci >= MAX_CLIENTS or !self.clients[ci].used) return;
        const cl = &self.clients[ci];
        const kbd_id = cl.findFirstObjOfKind(.keyboard) orelse return;
        var w: WlWriter = .{};
        w.putU32(self.nextSerial());
        w.putU32(depressed);
        w.putU32(latched);
        w.putU32(locked);
        w.putU32(group);
        cl.queueTx(w.finish(kbd_id, 4)); // wl_keyboard.modifiers = opcode 4
        _ = cl.flushTx();
    }

    pub fn sendPointerEnter(self: *NativeWaylandServer, ci: usize, surface_obj_id: u32, sx: f32, sy: f32) void {
        if (ci >= MAX_CLIENTS or !self.clients[ci].used) return;
        const cl = &self.clients[ci];
        const ptr_id = cl.findFirstObjOfKind(.pointer) orelse return;
        var w: WlWriter = .{};
        w.putU32(self.nextSerial());
        w.putU32(surface_obj_id);
        w.putFixed(sx);
        w.putFixed(sy);
        cl.queueTx(w.finish(ptr_id, 0)); // wl_pointer.enter = opcode 0
        self.sendPointerFrame(ci);
    }

    pub fn sendPointerLeave(self: *NativeWaylandServer, ci: usize, surface_obj_id: u32) void {
        if (ci >= MAX_CLIENTS or !self.clients[ci].used) return;
        const cl = &self.clients[ci];
        const ptr_id = cl.findFirstObjOfKind(.pointer) orelse return;
        var w: WlWriter = .{};
        w.putU32(self.nextSerial());
        w.putU32(surface_obj_id);
        cl.queueTx(w.finish(ptr_id, 1)); // wl_pointer.leave = opcode 1
        self.sendPointerFrame(ci);
    }

    pub fn sendPointerMotion(self: *NativeWaylandServer, ci: usize, time_ms: u32, sx: f32, sy: f32) void {
        if (ci >= MAX_CLIENTS or !self.clients[ci].used) return;
        const cl = &self.clients[ci];
        const ptr_id = cl.findFirstObjOfKind(.pointer) orelse return;
        var w: WlWriter = .{};
        w.putU32(time_ms);
        w.putFixed(sx);
        w.putFixed(sy);
        cl.queueTx(w.finish(ptr_id, 2)); // wl_pointer.motion = opcode 2
        self.sendPointerFrame(ci);
    }

    pub fn sendPointerButton(self: *NativeWaylandServer, ci: usize, time_ms: u32, button: u32, pressed: bool) void {
        if (ci >= MAX_CLIENTS or !self.clients[ci].used) return;
        const cl = &self.clients[ci];
        const ptr_id = cl.findFirstObjOfKind(.pointer) orelse return;
        var w: WlWriter = .{};
        w.putU32(self.nextSerial());
        w.putU32(time_ms);
        w.putU32(button);
        w.putU32(if (pressed) 1 else 0);
        cl.queueTx(w.finish(ptr_id, 3)); // wl_pointer.button = opcode 3
        self.sendPointerFrame(ci);
    }

    pub fn sendPointerAxis(self: *NativeWaylandServer, ci: usize, time_ms: u32, axis: u32, value: f32) void {
        if (ci >= MAX_CLIENTS or !self.clients[ci].used) return;
        const cl = &self.clients[ci];
        const ptr_id = cl.findFirstObjOfKind(.pointer) orelse return;
        var w: WlWriter = .{};
        w.putU32(time_ms);
        w.putU32(axis);
        w.putFixed(value);
        cl.queueTx(w.finish(ptr_id, 4)); // wl_pointer.axis = opcode 4
        self.sendPointerFrame(ci);
    }

    pub fn sendPointerFrame(self: *NativeWaylandServer, ci: usize) void {
        if (ci >= MAX_CLIENTS or !self.clients[ci].used) return;
        const cl = &self.clients[ci];
        const ptr_id = cl.findFirstObjOfKind(.pointer) orelse return;
        var w: WlWriter = .{};
        cl.queueTx(w.finish(ptr_id, 5)); // wl_pointer.frame = opcode 5
        _ = cl.flushTx();
    }

    /// Broadcast the active clipboard `DataSource` to a client's `wl_data_device`.
    pub fn sendSelectionToClient(self: *NativeWaylandServer, ci: usize) void {
        if (ci >= MAX_CLIENTS or !self.clients[ci].used) return;
        const cl = &self.clients[ci];
        const dd_id = cl.findFirstObjOfKind(.data_device) orelse return;
        const src_idx = self.selection_source_idx orelse {
            var sw: WlWriter = .{};
            sw.putU32(0); // null offer clears selection
            cl.queueTx(sw.finish(dd_id, 5)); // wl_data_device.selection = opcode 5
            return;
        };
        const src = &self.data_sources[src_idx];
        if (!src.used) return;
        // Allocate a server-side wl_data_offer object on the target client
        const offer_id = cl.allocServerId();
        var offer_slot: ?u16 = null;
        for (&self.data_offers, 0..) |*do, oi| {
            if (!do.used) {
                do.* = .{ .used = true, .client_idx = @intCast(ci), .obj_id = offer_id, .source_idx = src_idx };
                offer_slot = @intCast(oi);
                break;
            }
        }
        const os = offer_slot orelse return;
        if (!cl.addObj(offer_id, .data_offer, 3, os)) {
            self.data_offers[os] = .{};
            return;
        }
        // 1. wl_data_device.data_offer(offer_id) = opcode 0
        var dw: WlWriter = .{};
        dw.putU32(offer_id);
        cl.queueTx(dw.finish(dd_id, 0));
        // 2. wl_data_offer.offer(mime) = opcode 0 for each advertised mime type
        for (0..src.mime_count) |mi| {
            var ow: WlWriter = .{};
            ow.putString(src.mimeAt(mi));
            cl.queueTx(ow.finish(offer_id, 0));
        }
        // 3. wl_data_device.selection(offer_id) = opcode 5
        var sw: WlWriter = .{};
        sw.putU32(offer_id);
        cl.queueTx(sw.finish(dd_id, 5));
        _ = cl.flushTx();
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
                self.cleanupClient(ci);
                continue;
            }
            var guard: usize = 0;
            while (guard < 64 and cl.rx_len >= wire.wl_hdr_bytes) : (guard += 1) {
                const obj_id = std.mem.readInt(u32, cl.rx_buf[0..4], .little);
                const size_op = std.mem.readInt(u32, cl.rx_buf[4..8], .little);
                const hdr = wire.parse_header(obj_id, size_op, cl.rx_len);
                if (!hdr.valid) {
                    self.cleanupClient(ci);
                    break;
                }
                if (!hdr.complete) break;
                self.dispatch(ci, obj_id, hdr.opcode, cl.rx_buf[8..hdr.msg_bytes]);
                const rem = cl.rx_len - hdr.msg_bytes;
                if (rem > 0) std.mem.copyForwards(u8, cl.rx_buf[0..rem], cl.rx_buf[hdr.msg_bytes..cl.rx_len]);
                cl.rx_len = rem;
            }
            if (cl.used) {
                if (!cl.flushTx()) self.cleanupClient(ci);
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
        sendDeleteId(cl, cb_id);
    }

    fn sendXdgConfigure(self: *NativeWaylandServer, cl: *Client, tl: *Toplevel, width: i32, height: i32) void {
        var states_buf: [4]u32 = undefined;
        var states_len: usize = 0;
        if (tl.maximized) {
            states_buf[states_len] = 1; // XDG_TOPLEVEL_STATE_MAXIMIZED
            states_len += 1;
        }
        if (tl.fullscreen) {
            states_buf[states_len] = 2; // XDG_TOPLEVEL_STATE_FULLSCREEN
            states_len += 1;
        }
        states_buf[states_len] = 4; // XDG_TOPLEVEL_STATE_ACTIVATED
        states_len += 1;

        var tw: WlWriter = .{};
        tw.putI32(width);
        tw.putI32(height);
        tw.putU32Array(states_buf[0..states_len]);
        cl.queueTx(tw.finish(tl.toplevel_id, 0)); // xdg_toplevel.configure = 0

        const ser = self.nextSerial();
        tl.last_configure_serial = ser;
        tl.configured = true;
        var sw: WlWriter = .{};
        sw.putU32(ser);
        cl.queueTx(sw.finish(tl.xdg_surface_id, 0)); // xdg_surface.configure = 0
    }

    fn sendPopupConfigure(self: *NativeWaylandServer, cl: *Client, pp: *XdgPopup) void {
        var pw: WlWriter = .{};
        pw.putI32(pp.x);
        pw.putI32(pp.y);
        pw.putI32(pp.width);
        pw.putI32(pp.height);
        cl.queueTx(pw.finish(pp.popup_id, 0)); // xdg_popup.configure = 0

        const ser = self.nextSerial();
        pp.last_configure_serial = ser;
        pp.configured = true;
        var sw: WlWriter = .{};
        sw.putU32(ser);
        cl.queueTx(sw.finish(pp.xdg_surface_id, 0)); // xdg_surface.configure = 0
    }

    fn sendLayerConfigure(self: *NativeWaylandServer, cl: *Client, ls: *LayerSurface) void {
        const lw: u32 = if (ls.width > 0) ls.width else @intCast(@max(@divTrunc(self.output_w, @max(self.output_scale, 1)), 1));
        const lh: u32 = if (ls.height > 0) ls.height else @intCast(@max(@divTrunc(self.output_h, @max(self.output_scale, 1)), 1));
        const ser = self.nextSerial();
        ls.last_configure_serial = ser;
        ls.configured = true;
        var w: WlWriter = .{};
        w.putU32(ser);
        w.putU32(lw);
        w.putU32(lh);
        cl.queueTx(w.finish(ls.obj_id, 0)); // zwlr_layer_surface_v1.configure = 0
    }

    fn destroyObj(cl: *Client, obj_id: u32) void {
        cl.removeObj(obj_id);
        sendDeleteId(cl, obj_id);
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
                    sendRegistryGlobal(cl, reg_id, GlobalId.subcompositor, "wl_subcompositor", 1);
                    sendRegistryGlobal(cl, reg_id, GlobalId.shm, "wl_shm", 1);
                    sendRegistryGlobal(cl, reg_id, GlobalId.xdg_wm_base, "xdg_wm_base", 6);
                    sendRegistryGlobal(cl, reg_id, GlobalId.seat, "wl_seat", 9);
                    sendRegistryGlobal(cl, reg_id, GlobalId.output, "wl_output", 4);
                    sendRegistryGlobal(cl, reg_id, GlobalId.viewporter, "wp_viewporter", 1);
                    sendRegistryGlobal(cl, reg_id, GlobalId.fractional_scale_manager, "wp_fractional_scale_manager_v1", 1);
                    sendRegistryGlobal(cl, reg_id, GlobalId.xdg_decoration_manager, "zxdg_decoration_manager_v1", 1);
                    sendRegistryGlobal(cl, reg_id, GlobalId.layer_shell, "zwlr_layer_shell_v1", 4);
                    sendRegistryGlobal(cl, reg_id, GlobalId.data_device_manager, "wl_data_device_manager", 3);
                    sendRegistryGlobal(cl, reg_id, GlobalId.linux_dmabuf, "zwp_linux_dmabuf_v1", 4);
                    sendRegistryGlobal(cl, reg_id, GlobalId.screencopy_manager, "zwlr_screencopy_manager_v1", 3);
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
                        GlobalId.subcompositor => _ = cl.addObj(new_id, .subcompositor, ver, 0),
                        GlobalId.shm => {
                            _ = cl.addObj(new_id, .shm, ver, 0);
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
                        GlobalId.viewporter => _ = cl.addObj(new_id, .viewporter, ver, 0),
                        GlobalId.fractional_scale_manager => _ = cl.addObj(new_id, .fractional_scale_manager, ver, 0),
                        GlobalId.xdg_decoration_manager => _ = cl.addObj(new_id, .xdg_decoration_manager, ver, 0),
                        GlobalId.layer_shell => _ = cl.addObj(new_id, .layer_shell, ver, 0),
                        GlobalId.data_device_manager => _ = cl.addObj(new_id, .data_device_manager, ver, 0),
                        GlobalId.linux_dmabuf => {
                            _ = cl.addObj(new_id, .linux_dmabuf, ver, 0);
                            // Advertise XRGB8888, ARGB8888, NV12 with linear modifier
                            const fmts = [_]u32{ 0x34325258, 0x34325241, 0x3231564E };
                            for (fmts) |fmt| {
                                var fw: WlWriter = .{};
                                fw.putU32(fmt);
                                cl.queueTx(fw.finish(new_id, 0)); // format
                                var modw: WlWriter = .{};
                                modw.putU32(fmt);
                                modw.putU32(0); // modifier_hi (linear = 0)
                                modw.putU32(0); // modifier_lo
                                cl.queueTx(modw.finish(new_id, 3)); // modifier
                            }
                        },
                        GlobalId.screencopy_manager => _ = cl.addObj(new_id, .screencopy_manager, ver, 0),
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
            .subcompositor => switch (opcode) {
                0 => destroyObj(cl, obj_id),
                1 => { // get_subsurface(id, surface, parent)
                    const ssid = readU32(body, &pos) orelse return;
                    const surf_id = readU32(body, &pos) orelse return;
                    const parent_id = readU32(body, &pos) orelse return;
                    const s_obj = cl.findObj(surf_id) orelse return;
                    const p_obj = cl.findObj(parent_id) orelse return;
                    for (&self.subsurfaces, 0..) |*ss, ssi| {
                        if (!ss.used) {
                            ss.* = .{
                                .used = true,
                                .client_idx = @intCast(ci),
                                .surface_idx = s_obj.slot_idx,
                                .parent_surface_idx = p_obj.slot_idx,
                            };
                            _ = cl.addObj(ssid, .subsurface, 1, @intCast(ssi));
                            break;
                        }
                    }
                },
                else => {},
            },
            .subsurface => {
                if (slot_idx >= self.subsurfaces.len) return;
                const ss = &self.subsurfaces[slot_idx];
                switch (opcode) {
                    0 => { // destroy
                        ss.* = .{};
                        destroyObj(cl, obj_id);
                    },
                    1 => { // set_position(x, y)
                        ss.x = readI32(body, &pos) orelse return;
                        ss.y = readI32(body, &pos) orelse return;
                    },
                    2 => { // place_above(sibling)
                        ss.z_order += 1;
                    },
                    3 => { // place_below(sibling)
                        ss.z_order -= 1;
                    },
                    4 => ss.sync = true, // set_sync
                    5 => ss.sync = false, // set_desync
                    else => {},
                }
            },
            .region => {
                if (opcode == 0) destroyObj(cl, obj_id);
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
                            p.* = .{ .used = true, .client_idx = @intCast(ci), .fd = fd, .size = @intCast(size) };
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
                                .client_idx = @intCast(ci),
                                .obj_id = bid,
                                .kind = .shm,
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
                    destroyObj(cl, obj_id);
                },
                2 => { // resize(size)
                    const sz = readI32(body, &pos) orelse return;
                    if (slot_idx < self.pools.len and sz > 0) self.pools[slot_idx].size = @intCast(sz);
                },
                else => {},
            },
            .buffer => {
                if (opcode == 0) { // wl_buffer.destroy
                    if (slot_idx < self.buffers.len) self.buffers[slot_idx].deinit();
                    destroyObj(cl, obj_id);
                }
            },
            .surface => {
                if (slot_idx >= self.surfaces.len) return;
                const surf = &self.surfaces[slot_idx];
                switch (opcode) {
                    0 => { // destroy
                        surf.* = .{};
                        self.commit_hook.call(slot_idx, .none);
                        destroyObj(cl, obj_id);
                    },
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
                        const prev_buf = surf.current.buffer_obj_id;
                        surf.current = surf.pending;
                        surf.pending.frame_cb_id = 0;
                        surf.pending.has_damage = false;
                        surf.commit_count += 1;
                        if (surf.current.buffer_obj_id != prev_buf or surf.current.has_damage) {
                            self.reportCommit(cl, slot_idx, surf.current.buffer_obj_id);
                        }

                        // Release replaced previous buffer (or immediate release for SHM copy-on-commit)
                        if (prev_buf != 0 and prev_buf != surf.current.buffer_obj_id) {
                            self.sendBufferRelease(ci, prev_buf);
                        } else if (surf.current.buffer_obj_id != 0) {
                            self.sendBufferRelease(ci, surf.current.buffer_obj_id);
                        }

                        // Emit wl_surface.enter on first commit if client bound wl_output
                        if (!surf.entered_output) {
                            if (cl.findFirstObjOfKind(.output) != null) {
                                self.sendSurfaceEnter(ci, surf.obj_id);
                                surf.entered_output = true;
                            }
                        }

                        if (surf.current.frame_cb_id != 0) {
                            sendCallbackDone(cl, surf.current.frame_cb_id, @truncate(surf.commit_count * 16));
                            surf.current.frame_cb_id = 0;
                        }
                        // Send initial xdg configure on first commit of any toplevel/popup/layer on this surface
                        const log_w = @divTrunc(self.output_w, @max(self.output_scale, 1));
                        const log_h = @divTrunc(self.output_h, @max(self.output_scale, 1));
                        for (&self.toplevels) |*tl| {
                            if (tl.used and tl.surface_idx == slot_idx and !tl.configured) {
                                self.sendXdgConfigure(cl, tl, log_w, log_h);
                            }
                        }
                        for (&self.popups) |*pp| {
                            if (pp.used and pp.surface_idx == slot_idx and !pp.configured) {
                                self.sendPopupConfigure(cl, pp);
                            }
                        }
                        for (&self.layer_surfaces) |*ls| {
                            if (ls.used and ls.surface_idx == slot_idx and !ls.configured) {
                                self.sendLayerConfigure(cl, ls);
                            }
                        }
                    },
                    else => {},
                }
            },
            .xdg_wm_base => switch (opcode) {
                0 => destroyObj(cl, obj_id),
                1 => { // create_positioner(id)
                    const pid = readU32(body, &pos) orelse return;
                    for (&self.positioners, 0..) |*ps, psi| {
                        if (!ps.used) {
                            ps.* = .{ .used = true, .client_idx = @intCast(ci) };
                            _ = cl.addObj(pid, .xdg_positioner, 6, @intCast(psi));
                            break;
                        }
                    }
                },
                2 => { // get_xdg_surface(id, surface)
                    const xsid = readU32(body, &pos) orelse return;
                    const surf_obj_id = readU32(body, &pos) orelse return;
                    const surf_obj = cl.findObj(surf_obj_id) orelse return;
                    _ = cl.addObj(xsid, .xdg_surface, 6, surf_obj.slot_idx);
                },
                3 => { // pong(serial)
                    cl.last_pong_serial = readU32(body, &pos) orelse return;
                },
                else => {},
            },
            .xdg_positioner => {
                if (slot_idx >= self.positioners.len) return;
                const ps = &self.positioners[slot_idx];
                switch (opcode) {
                    0 => { // destroy
                        ps.* = .{};
                        destroyObj(cl, obj_id);
                    },
                    1 => { // set_size(w, h)
                        ps.width = readI32(body, &pos) orelse return;
                        ps.height = readI32(body, &pos) orelse return;
                    },
                    2 => { // set_anchor_rect(x, y, w, h)
                        ps.anchor_x = readI32(body, &pos) orelse return;
                        ps.anchor_y = readI32(body, &pos) orelse return;
                        ps.anchor_w = readI32(body, &pos) orelse return;
                        ps.anchor_h = readI32(body, &pos) orelse return;
                    },
                    3 => ps.anchor = readU32(body, &pos) orelse return,
                    4 => ps.gravity = readU32(body, &pos) orelse return,
                    5 => ps.constraint_adjustment = readU32(body, &pos) orelse return,
                    6 => { // set_offset(x, y)
                        ps.offset_x = readI32(body, &pos) orelse return;
                        ps.offset_y = readI32(body, &pos) orelse return;
                    },
                    else => {},
                }
            },
            .xdg_surface => switch (opcode) {
                0 => destroyObj(cl, obj_id),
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
                2 => { // get_popup(id, parent, positioner)
                    const ppid = readU32(body, &pos) orelse return;
                    const parent_xs_id = readU32(body, &pos) orelse return;
                    const pos_id = readU32(body, &pos) orelse return;
                    const pos_obj = cl.findObj(pos_id) orelse return;
                    if (pos_obj.kind != .xdg_positioner or pos_obj.slot_idx >= self.positioners.len) return;
                    const ps = &self.positioners[pos_obj.slot_idx];
                    const parent_surf_idx: u16 = if (parent_xs_id != 0)
                        (if (cl.findObj(parent_xs_id)) |po| po.slot_idx else 0)
                    else
                        0;
                    for (&self.popups, 0..) |*pp, pi| {
                        if (!pp.used) {
                            pp.* = .{
                                .used = true,
                                .client_idx = @intCast(ci),
                                .surface_idx = slot_idx,
                                .parent_surface_idx = parent_surf_idx,
                                .xdg_surface_id = obj_id,
                                .popup_id = ppid,
                                .x = ps.anchor_x + ps.offset_x,
                                .y = ps.anchor_y + ps.offset_y,
                                .width = if (ps.width > 0) ps.width else 200,
                                .height = if (ps.height > 0) ps.height else 120,
                            };
                            _ = cl.addObj(ppid, .xdg_popup, 6, @intCast(pi));
                            break;
                        }
                    }
                },
                3 => { // set_window_geometry(x, y, w, h)
                    if (slot_idx < self.surfaces.len) {
                        const gx = readI32(body, &pos) orelse return;
                        const gy = readI32(body, &pos) orelse return;
                        const gw = readI32(body, &pos) orelse return;
                        const gh = readI32(body, &pos) orelse return;
                        self.surfaces[slot_idx].pending.window_geom = .{ .x = gx, .y = gy, .w = gw, .h = gh };
                        self.surfaces[slot_idx].pending.has_window_geom = true;
                    }
                },
                4 => { // ack_configure(serial)
                    const ser = readU32(body, &pos) orelse return;
                    for (&self.toplevels) |*tl| {
                        if (tl.used and tl.xdg_surface_id == obj_id) tl.acked_serial = ser;
                    }
                    for (&self.popups) |*pp| {
                        if (pp.used and pp.xdg_surface_id == obj_id) pp.acked_serial = ser;
                    }
                },
                else => {},
            },
            .xdg_toplevel => {
                if (slot_idx >= self.toplevels.len) return;
                const tl = &self.toplevels[slot_idx];
                const log_w = @divTrunc(self.output_w, @max(self.output_scale, 1));
                const log_h = @divTrunc(self.output_h, @max(self.output_scale, 1));
                switch (opcode) {
                    0 => { // destroy
                        tl.* = .{};
                        destroyObj(cl, obj_id);
                    },
                    1 => tl.parent_toplevel_id = readU32(body, &pos) orelse return,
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
                    9 => { // set_maximized
                        tl.maximized = true;
                        self.sendXdgConfigure(cl, tl, log_w, log_h);
                    },
                    10 => { // unset_maximized
                        tl.maximized = false;
                        self.sendXdgConfigure(cl, tl, log_w, log_h);
                    },
                    11 => { // set_fullscreen(output)
                        tl.fullscreen = true;
                        self.sendXdgConfigure(cl, tl, log_w, log_h);
                    },
                    12 => { // unset_fullscreen
                        tl.fullscreen = false;
                        self.sendXdgConfigure(cl, tl, log_w, log_h);
                    },
                    else => {},
                }
            },
            .xdg_popup => {
                if (slot_idx >= self.popups.len) return;
                const pp = &self.popups[slot_idx];
                switch (opcode) {
                    0 => { // destroy
                        pp.* = .{};
                        destroyObj(cl, obj_id);
                    },
                    1 => pp.grabbed = true, // grab(seat, serial)
                    else => {},
                }
            },
            .seat => switch (opcode) {
                0 => { // get_pointer(id)
                    const pid = readU32(body, &pos) orelse return;
                    _ = cl.addObj(pid, .pointer, 9, 0);
                },
                1 => { // get_keyboard(id) -> send minimal XKB keymap memfd via SCM_RIGHTS + repeat_info!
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
                    var rw: WlWriter = .{};
                    rw.putI32(self.repeat_rate);
                    rw.putI32(self.repeat_delay);
                    cl.queueTx(rw.finish(kid, 5)); // wl_keyboard.repeat_info = opcode 5
                },
                3 => destroyObj(cl, obj_id), // release
                else => {},
            },
            .keyboard => {
                if (opcode == 0) destroyObj(cl, obj_id); // release
            },
            .pointer => {
                if (opcode == 1) destroyObj(cl, obj_id); // release
            },
            .output => {
                if (opcode == 0) destroyObj(cl, obj_id); // release
            },
            .viewporter => switch (opcode) {
                0 => destroyObj(cl, obj_id),
                1 => { // get_viewport(id, surface)
                    const vid = readU32(body, &pos) orelse return;
                    const surf_id = readU32(body, &pos) orelse return;
                    const s_obj = cl.findObj(surf_id) orelse return;
                    _ = cl.addObj(vid, .viewport, 1, s_obj.slot_idx);
                },
                else => {},
            },
            .viewport => {
                switch (opcode) {
                    0 => destroyObj(cl, obj_id),
                    1 => { // set_source(x, y, w, h: fixed)
                        if (slot_idx < self.surfaces.len) {
                            self.surfaces[slot_idx].pending.viewport_src[0] = readI32(body, &pos) orelse return;
                            self.surfaces[slot_idx].pending.viewport_src[1] = readI32(body, &pos) orelse return;
                            self.surfaces[slot_idx].pending.viewport_src[2] = readI32(body, &pos) orelse return;
                            self.surfaces[slot_idx].pending.viewport_src[3] = readI32(body, &pos) orelse return;
                        }
                    },
                    2 => { // set_destination(w, h)
                        if (slot_idx < self.surfaces.len) {
                            self.surfaces[slot_idx].pending.viewport_dst_w = readI32(body, &pos) orelse return;
                            self.surfaces[slot_idx].pending.viewport_dst_h = readI32(body, &pos) orelse return;
                        }
                    },
                    else => {},
                }
            },
            .fractional_scale_manager => switch (opcode) {
                0 => destroyObj(cl, obj_id),
                1 => { // get_fractional_scale(id, surface)
                    const fid = readU32(body, &pos) orelse return;
                    const surf_id = readU32(body, &pos) orelse return;
                    const s_obj = cl.findObj(surf_id) orelse return;
                    if (!cl.addObj(fid, .fractional_scale, 1, s_obj.slot_idx)) return;
                    var w: WlWriter = .{};
                    w.putU32(self.output_scale_120);
                    cl.queueTx(w.finish(fid, 0)); // preferred_scale = opcode 0
                },
                else => {},
            },
            .fractional_scale => {
                if (opcode == 0) destroyObj(cl, obj_id);
            },
            .xdg_decoration_manager => switch (opcode) {
                0 => destroyObj(cl, obj_id),
                1 => { // get_toplevel_decoration(id, toplevel)
                    const did = readU32(body, &pos) orelse return;
                    const tid = readU32(body, &pos) orelse return;
                    const t_obj = cl.findObj(tid) orelse return;
                    if (!cl.addObj(did, .xdg_toplevel_decoration, 1, t_obj.slot_idx)) return;
                    var w: WlWriter = .{};
                    w.putU32(2); // SERVER_SIDE
                    cl.queueTx(w.finish(did, 0)); // configure = opcode 0
                },
                else => {},
            },
            .xdg_toplevel_decoration => switch (opcode) {
                0 => destroyObj(cl, obj_id),
                1, 2 => { // set_mode / unset_mode -> always enforce SSD (mode = 2)
                    var w: WlWriter = .{};
                    w.putU32(2);
                    cl.queueTx(w.finish(obj_id, 0));
                },
                else => {},
            },
            .layer_shell => switch (opcode) {
                0 => { // get_layer_surface(id, surface, output, layer, namespace)
                    const lsid = readU32(body, &pos) orelse return;
                    const surf_id = readU32(body, &pos) orelse return;
                    _ = readU32(body, &pos) orelse return; // output (optional)
                    const layer = readU32(body, &pos) orelse return;
                    const ns = readString(body, &pos) orelse return;
                    const s_obj = cl.findObj(surf_id) orelse return;
                    for (&self.layer_surfaces, 0..) |*ls, lsi| {
                        if (!ls.used) {
                            ls.* = .{
                                .used = true,
                                .client_idx = @intCast(ci),
                                .surface_idx = s_obj.slot_idx,
                                .obj_id = lsid,
                                .layer = layer,
                            };
                            const n = @min(ns.len, ls.namespace_buf.len);
                            @memcpy(ls.namespace_buf[0..n], ns[0..n]);
                            ls.namespace_len = n;
                            _ = cl.addObj(lsid, .layer_surface, 4, @intCast(lsi));
                            break;
                        }
                    }
                },
                1 => destroyObj(cl, obj_id),
                else => {},
            },
            .layer_surface => {
                if (slot_idx >= self.layer_surfaces.len) return;
                const ls = &self.layer_surfaces[slot_idx];
                switch (opcode) {
                    0 => { // set_size(w, h)
                        ls.width = readU32(body, &pos) orelse return;
                        ls.height = readU32(body, &pos) orelse return;
                    },
                    1 => ls.anchor = readU32(body, &pos) orelse return,
                    2 => ls.exclusive_zone = readI32(body, &pos) orelse return,
                    3 => { // set_margin(top, right, bottom, left)
                        ls.margin_top = readI32(body, &pos) orelse return;
                        ls.margin_right = readI32(body, &pos) orelse return;
                        ls.margin_bottom = readI32(body, &pos) orelse return;
                        ls.margin_left = readI32(body, &pos) orelse return;
                    },
                    4 => ls.keyboard_interactivity = readU32(body, &pos) orelse return,
                    6 => ls.acked_serial = readU32(body, &pos) orelse return,
                    7 => { // destroy
                        ls.* = .{};
                        destroyObj(cl, obj_id);
                    },
                    8 => ls.layer = readU32(body, &pos) orelse return,
                    else => {},
                }
            },
            .data_device_manager => switch (opcode) {
                0 => { // create_data_source(id)
                    const dsid = readU32(body, &pos) orelse return;
                    for (&self.data_sources, 0..) |*ds, dsi| {
                        if (!ds.used) {
                            ds.* = .{ .used = true, .client_idx = @intCast(ci), .obj_id = dsid };
                            _ = cl.addObj(dsid, .data_source, 3, @intCast(dsi));
                            break;
                        }
                    }
                },
                1 => { // get_data_device(id, seat)
                    const ddid = readU32(body, &pos) orelse return;
                    _ = readU32(body, &pos) orelse return; // seat
                    _ = cl.addObj(ddid, .data_device, 3, 0);
                    if (self.selection_source_idx != null) {
                        self.sendSelectionToClient(ci);
                    }
                },
                else => {},
            },
            .data_source => {
                if (slot_idx >= self.data_sources.len) return;
                const ds = &self.data_sources[slot_idx];
                switch (opcode) {
                    0 => { // offer(mime_type)
                        const mime = readString(body, &pos) orelse return;
                        ds.addMime(mime);
                    },
                    1 => { // destroy
                        if (self.selection_source_idx == slot_idx) self.selection_source_idx = null;
                        ds.* = .{};
                        destroyObj(cl, obj_id);
                    },
                    else => {},
                }
            },
            .data_device => switch (opcode) {
                1 => { // set_selection(source_id, serial)
                    const src_id = readU32(body, &pos) orelse return;
                    _ = readU32(body, &pos) orelse return; // serial
                    if (src_id == 0) {
                        self.selection_source_idx = null;
                    } else if (cl.findObj(src_id)) |sobj| {
                        if (sobj.kind == .data_source) {
                            self.selection_source_idx = sobj.slot_idx;
                        }
                    }
                    // Notify all clients with a bound wl_data_device
                    for (0..MAX_CLIENTS) |other_ci| {
                        if (self.clients[other_ci].used) {
                            self.sendSelectionToClient(other_ci);
                        }
                    }
                },
                2 => destroyObj(cl, obj_id), // release
                else => {},
            },
            .data_offer => {
                if (slot_idx >= self.data_offers.len) return;
                const do = &self.data_offers[slot_idx];
                switch (opcode) {
                    1 => { // receive(mime_type, fd) -> forward wl_data_source.send(mime_type, fd) to owner
                        const mime = readString(body, &pos) orelse return;
                        const fd = cl.takeRxFd() orelse return;
                        defer _ = linux.close(fd);
                        if (do.source_idx < self.data_sources.len and self.data_sources[do.source_idx].used) {
                            const src = &self.data_sources[do.source_idx];
                            const owner = &self.clients[src.client_idx];
                            if (owner.used) {
                                var sw: WlWriter = .{};
                                sw.putString(mime);
                                _ = owner.sendEventWithFd(sw.finish(src.obj_id, 1), fd); // wl_data_source.send = opcode 1
                            }
                        }
                    },
                    2 => { // destroy
                        do.* = .{};
                        destroyObj(cl, obj_id);
                    },
                    else => {},
                }
            },
            .linux_dmabuf => switch (opcode) {
                0 => destroyObj(cl, obj_id),
                1 => { // create_params(params_id)
                    const pid = readU32(body, &pos) orelse return;
                    for (&self.dmabuf_params, 0..) |*dp, dpi| {
                        if (!dp.used) {
                            dp.* = .{ .used = true, .client_idx = @intCast(ci) };
                            _ = cl.addObj(pid, .linux_buffer_params, 4, @intCast(dpi));
                            break;
                        }
                    }
                },
                else => {},
            },
            .linux_buffer_params => {
                if (slot_idx >= self.dmabuf_params.len) return;
                const dp = &self.dmabuf_params[slot_idx];
                switch (opcode) {
                    0 => { // destroy
                        dp.deinit();
                        destroyObj(cl, obj_id);
                    },
                    1 => { // add(fd, plane_idx, offset, stride, modifier_hi, modifier_lo)
                        const plane_idx = readU32(body, &pos) orelse return;
                        const offset = readU32(body, &pos) orelse return;
                        const stride = readU32(body, &pos) orelse return;
                        const mod_hi = readU32(body, &pos) orelse return;
                        const mod_lo = readU32(body, &pos) orelse return;
                        const fd = cl.takeRxFd() orelse return;
                        if (plane_idx < 4) {
                            if (dp.planes[plane_idx].fd >= 0) _ = linux.close(dp.planes[plane_idx].fd);
                            dp.planes[plane_idx] = .{
                                .fd = fd,
                                .offset = offset,
                                .stride = stride,
                                .modifier = (@as(u64, mod_hi) << 32) | @as(u64, mod_lo),
                            };
                            if (plane_idx + 1 > dp.plane_count) dp.plane_count = @intCast(plane_idx + 1);
                        } else {
                            _ = linux.close(fd);
                        }
                    },
                    2, 3 => { // create(w, h, fmt, flags) | create_immed(buf_id, w, h, fmt, flags)
                        const is_immed = (opcode == 3);
                        const bid = if (is_immed) (readU32(body, &pos) orelse return) else cl.allocServerId();
                        const bw = readI32(body, &pos) orelse return;
                        const bh = readI32(body, &pos) orelse return;
                        const fmt = readU32(body, &pos) orelse return;
                        _ = readU32(body, &pos) orelse return; // flags
                        for (&self.buffers, 0..) |*b, bi| {
                            if (!b.used) {
                                b.* = .{
                                    .used = true,
                                    .client_idx = @intCast(ci),
                                    .obj_id = bid,
                                    .kind = .dmabuf,
                                    .width = bw,
                                    .height = bh,
                                    .stride = @intCast(dp.planes[0].stride),
                                    .format = fmt,
                                    .dmabuf_planes = dp.planes,
                                    .dmabuf_plane_count = dp.plane_count,
                                };
                                // Transfer plane fd ownership from params to buffer
                                for (&dp.planes) |*p| p.fd = -1;
                                dp.plane_count = 0;
                                _ = cl.addObj(bid, .buffer, 1, @intCast(bi));
                                if (!is_immed) {
                                    var cw: WlWriter = .{};
                                    cw.putU32(bid);
                                    cl.queueTx(cw.finish(obj_id, 0)); // created(buffer) = opcode 0
                                }
                                break;
                            }
                        }
                    },
                    else => {},
                }
            },
            .screencopy_manager => switch (opcode) {
                0, 1 => { // capture_output / capture_output_region
                    const fid = readU32(body, &pos) orelse return;
                    const ov_cur = (readI32(body, &pos) orelse return) != 0;
                    _ = readU32(body, &pos) orelse return; // output
                    var rx: i32 = 0;
                    var ry: i32 = 0;
                    var rw: i32 = self.output_w;
                    var rh: i32 = self.output_h;
                    if (opcode == 1) {
                        rx = readI32(body, &pos) orelse return;
                        ry = readI32(body, &pos) orelse return;
                        rw = readI32(body, &pos) orelse return;
                        rh = readI32(body, &pos) orelse return;
                    }
                    for (&self.screencopy_frames, 0..) |*sf, sfi| {
                        if (!sf.used) {
                            sf.* = .{
                                .used = true,
                                .client_idx = @intCast(ci),
                                .obj_id = fid,
                                .overlay_cursor = ov_cur,
                                .x = rx,
                                .y = ry,
                                .width = rw,
                                .height = rh,
                            };
                            _ = cl.addObj(fid, .screencopy_frame, 3, @intCast(sfi));
                            // buffer(format=ARGB8888, w, h, stride) = opcode 0
                            var bw: WlWriter = .{};
                            bw.putU32(0); // WL_SHM_FORMAT_ARGB8888
                            bw.putU32(@intCast(@max(rw, 1)));
                            bw.putU32(@intCast(@max(rh, 1)));
                            bw.putU32(@intCast(@max(rw, 1) * 4));
                            cl.queueTx(bw.finish(fid, 0));
                            // buffer_done = opcode 6
                            var dw: WlWriter = .{};
                            cl.queueTx(dw.finish(fid, 6));
                            break;
                        }
                    }
                },
                2 => destroyObj(cl, obj_id),
                else => {},
            },
            .screencopy_frame => {
                if (slot_idx >= self.screencopy_frames.len) return;
                const sf = &self.screencopy_frames[slot_idx];
                switch (opcode) {
                    0, 2 => { // copy(buffer) | copy_with_damage(buffer)
                        const bid = readU32(body, &pos) orelse return;
                        sf.copied_buffer_id = bid;
                        var fw: WlWriter = .{};
                        fw.putU32(0); // flags = 0
                        cl.queueTx(fw.finish(obj_id, 1)); // flags = opcode 1
                        var rw: WlWriter = .{};
                        rw.putU32(0); // tv_sec_hi
                        rw.putU32(1); // tv_sec_lo
                        rw.putU32(0); // tv_nsec
                        cl.queueTx(rw.finish(obj_id, 2)); // ready = opcode 2
                        sf.ready_sent = true;
                    },
                    1 => { // destroy
                        sf.* = .{};
                        destroyObj(cl, obj_id);
                    },
                    else => {},
                }
            },
            else => {},
        }
    }
};
