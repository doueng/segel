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
const xkb_text = @import("xkb_text.zig");
const presence = @import("../hal/presence.zig");
const seat_mod = @import("../input/seat.zig");
const event_since = @import("wl_event_since.zig");

pub const MAX_CLIENTS = 32;
pub const MAX_OBJECTS = 256;
pub const MAX_SURFACES = 128;
/// Surface index of a role object whose wl_surface (or parent) is gone.
const INERT_SURFACE: u16 = std.math.maxInt(u16);
pub const MAX_TOPLEVELS = 64;
pub const MAX_POPUPS = 32;
pub const MAX_POSITIONERS = 32;
pub const MAX_SUBSURFACES = 64;
pub const MAX_LAYER_SURFACES = 32;
pub const MAX_BUFFERS = 128;
pub const MAX_POOLS = 64;
pub const MAX_DATA_SOURCES = 16;
/// Live selection offers. A device holds at most one per selection (a new
/// one retires the last), so this bounds devices x selections, not history.
pub const MAX_DATA_OFFERS = 128;
/// slot_idx of an offer object whose table slot was retired: its requests are inert.
const inert_slot: u16 = std.math.maxInt(u16);
pub const MAX_DMABUF_PARAMS = 32;
pub const MAX_SCREENCOPY_FRAMES = 16;
pub const MAX_SYNC_TIMELINES = 32;
pub const MAX_SYNC_SURFACES = 64;
pub const MAX_PRESENTATION_FEEDBACKS = 64;
pub const MAX_VIRTUAL_KEYBOARDS = 8;
pub const MAX_LOCK_SURFACES = 8;
pub const MAX_IDLE_NOTIFICATIONS = 16;
pub const MAX_IDLE_INHIBITORS = 16;
pub const MAX_ACTIVATION_TOKENS = 16;
pub const MAX_VIRTUAL_INPUT = 128;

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
    dmabuf_feedback,
    screencopy_manager,
    screencopy_frame,
    // xdg-toplevel-tag-v1
    toplevel_tag_manager,
    // linux-drm-syncobj-v1
    syncobj_manager,
    syncobj_timeline,
    syncobj_surface,
    // presentation-time
    presentation,
    presentation_feedback,
    // pointer-gestures-unstable-v1
    pointer_gestures,
    gesture_swipe,
    gesture_pinch,
    gesture_hold,
    // cursor-shape-v1
    cursor_shape_manager,
    cursor_shape_device,
    // wlr-data-control-unstable-v1, ext-data-control-v1, primary-selection-unstable-v1
    data_control_manager,
    data_control_device,
    data_control_source,
    data_control_offer,
    ext_data_control_manager,
    ext_data_control_device,
    ext_data_control_source,
    ext_data_control_offer,
    primary_selection_manager,
    primary_selection_device,
    primary_selection_source,
    primary_selection_offer,
    // virtual-keyboard-unstable-v1, wlr-virtual-pointer-unstable-v1
    virtual_keyboard_manager,
    virtual_keyboard,
    virtual_pointer_manager,
    virtual_pointer,
    // ext-session-lock-v1
    session_lock_manager,
    session_lock,
    session_lock_surface,
    // ext-idle-notify-v1, idle-inhibit-unstable-v1
    idle_notifier,
    idle_notification,
    idle_inhibit_manager,
    idle_inhibitor,
    // wlr-output-power-management-unstable-v1
    output_power_manager,
    output_power,
    // xdg-activation-v1
    activation,
    activation_token,
    // relative-pointer-unstable-v1, pointer-constraints-unstable-v1
    relative_pointer_manager,
    relative_pointer,
    pointer_constraints,
    locked_pointer,
    confined_pointer,
    // keyboard-shortcuts-inhibit-unstable-v1, xdg-system-bell-v1
    shortcuts_inhibit_manager,
    shortcuts_inhibitor,
    system_bell,
    // wlr-foreign-toplevel-management-unstable-v1, ext-foreign-toplevel-list-v1
    ftl_manager,
    ftl_handle,
    ext_ftl_list,
    ext_ftl_handle,
    // xdg-output-unstable-v1
    xdg_output_manager,
    xdg_output,
};

/// The version an event first appears in, from the protocol XML. An opcode
/// the XML lacks exists at no version. Client.queueTx drops an event newer
/// than the object's bound version.
pub fn eventSince(kind: ObjKind, opcode: u16) u32 {
    const events: []const u8 = switch (kind) {
        .none => return 1,
        .display => &event_since.wl_display,
        .registry => &event_since.wl_registry,
        .callback => &event_since.wl_callback,
        .compositor => &event_since.wl_compositor,
        .subcompositor => &event_since.wl_subcompositor,
        .surface => &event_since.wl_surface,
        .subsurface => &event_since.wl_subsurface,
        .region => &event_since.wl_region,
        .shm => &event_since.wl_shm,
        .shm_pool => &event_since.wl_shm_pool,
        .buffer => &event_since.wl_buffer,
        .xdg_wm_base => &event_since.xdg_wm_base,
        .xdg_positioner => &event_since.xdg_positioner,
        .xdg_surface => &event_since.xdg_surface,
        .xdg_toplevel => &event_since.xdg_toplevel,
        .xdg_popup => &event_since.xdg_popup,
        .seat => &event_since.wl_seat,
        .keyboard => &event_since.wl_keyboard,
        .pointer => &event_since.wl_pointer,
        .output => &event_since.wl_output,
        .viewporter => &event_since.wp_viewporter,
        .viewport => &event_since.wp_viewport,
        .fractional_scale_manager => &event_since.wp_fractional_scale_manager_v1,
        .fractional_scale => &event_since.wp_fractional_scale_v1,
        .xdg_decoration_manager => &event_since.zxdg_decoration_manager_v1,
        .xdg_toplevel_decoration => &event_since.zxdg_toplevel_decoration_v1,
        .layer_shell => &event_since.zwlr_layer_shell_v1,
        .layer_surface => &event_since.zwlr_layer_surface_v1,
        .data_device_manager => &event_since.wl_data_device_manager,
        .data_source => &event_since.wl_data_source,
        .data_device => &event_since.wl_data_device,
        .data_offer => &event_since.wl_data_offer,
        .linux_dmabuf => &event_since.zwp_linux_dmabuf_v1,
        .linux_buffer_params => &event_since.zwp_linux_buffer_params_v1,
        .dmabuf_feedback => &event_since.zwp_linux_dmabuf_feedback_v1,
        .screencopy_manager => &event_since.zwlr_screencopy_manager_v1,
        .screencopy_frame => &event_since.zwlr_screencopy_frame_v1,
        .toplevel_tag_manager => &event_since.xdg_toplevel_tag_manager_v1,
        .syncobj_manager => &event_since.wp_linux_drm_syncobj_manager_v1,
        .syncobj_timeline => &event_since.wp_linux_drm_syncobj_timeline_v1,
        .syncobj_surface => &event_since.wp_linux_drm_syncobj_surface_v1,
        .presentation => &event_since.wp_presentation,
        .presentation_feedback => &event_since.wp_presentation_feedback,
        .pointer_gestures => &event_since.zwp_pointer_gestures_v1,
        .gesture_swipe => &event_since.zwp_pointer_gesture_swipe_v1,
        .gesture_pinch => &event_since.zwp_pointer_gesture_pinch_v1,
        .gesture_hold => &event_since.zwp_pointer_gesture_hold_v1,
        .cursor_shape_manager => &event_since.wp_cursor_shape_manager_v1,
        .cursor_shape_device => &event_since.wp_cursor_shape_device_v1,
        .data_control_manager => &event_since.zwlr_data_control_manager_v1,
        .data_control_device => &event_since.zwlr_data_control_device_v1,
        .data_control_source => &event_since.zwlr_data_control_source_v1,
        .data_control_offer => &event_since.zwlr_data_control_offer_v1,
        .ext_data_control_manager => &event_since.ext_data_control_manager_v1,
        .ext_data_control_device => &event_since.ext_data_control_device_v1,
        .ext_data_control_source => &event_since.ext_data_control_source_v1,
        .ext_data_control_offer => &event_since.ext_data_control_offer_v1,
        .primary_selection_manager => &event_since.zwp_primary_selection_device_manager_v1,
        .primary_selection_device => &event_since.zwp_primary_selection_device_v1,
        .primary_selection_source => &event_since.zwp_primary_selection_source_v1,
        .primary_selection_offer => &event_since.zwp_primary_selection_offer_v1,
        .virtual_keyboard_manager => &event_since.zwp_virtual_keyboard_manager_v1,
        .virtual_keyboard => &event_since.zwp_virtual_keyboard_v1,
        .virtual_pointer_manager => &event_since.zwlr_virtual_pointer_manager_v1,
        .virtual_pointer => &event_since.zwlr_virtual_pointer_v1,
        .session_lock_manager => &event_since.ext_session_lock_manager_v1,
        .session_lock => &event_since.ext_session_lock_v1,
        .session_lock_surface => &event_since.ext_session_lock_surface_v1,
        .idle_notifier => &event_since.ext_idle_notifier_v1,
        .idle_notification => &event_since.ext_idle_notification_v1,
        .idle_inhibit_manager => &event_since.zwp_idle_inhibit_manager_v1,
        .idle_inhibitor => &event_since.zwp_idle_inhibitor_v1,
        .output_power_manager => &event_since.zwlr_output_power_manager_v1,
        .output_power => &event_since.zwlr_output_power_v1,
        .activation => &event_since.xdg_activation_v1,
        .activation_token => &event_since.xdg_activation_token_v1,
        .relative_pointer_manager => &event_since.zwp_relative_pointer_manager_v1,
        .relative_pointer => &event_since.zwp_relative_pointer_v1,
        .pointer_constraints => &event_since.zwp_pointer_constraints_v1,
        .locked_pointer => &event_since.zwp_locked_pointer_v1,
        .confined_pointer => &event_since.zwp_confined_pointer_v1,
        .shortcuts_inhibit_manager => &event_since.zwp_keyboard_shortcuts_inhibit_manager_v1,
        .shortcuts_inhibitor => &event_since.zwp_keyboard_shortcuts_inhibitor_v1,
        .system_bell => &event_since.xdg_system_bell_v1,
        .ftl_manager => &event_since.zwlr_foreign_toplevel_manager_v1,
        .ftl_handle => &event_since.zwlr_foreign_toplevel_handle_v1,
        .ext_ftl_list => &event_since.ext_foreign_toplevel_list_v1,
        .ext_ftl_handle => &event_since.ext_foreign_toplevel_handle_v1,
        .xdg_output_manager => &event_since.zxdg_output_manager_v1,
        .xdg_output => &event_since.zxdg_output_v1,
    };
    return if (opcode < events.len) events[opcode] else std.math.maxInt(u32);
}

/// XRGB8888, ARGB8888 and NV12, each with the linear modifier only.
const dmabuf_formats = [_]u32{ 0x34325258, 0x34325241, 0x3231564E };

pub const ObjEntry = struct {
    used: bool = false,
    id: u32 = 0,
    kind: ObjKind = .none,
    version: u32 = 1,
    slot_idx: u16 = 0,
    surface_gen: u48 = 0,
};

pub const ShmPool = struct {
    used: bool = false,
    client_idx: u16 = 0,
    fd: i32 = -1,
    size: usize = 0,
    mapped: ?[]align(std.heap.page_size_min) u8 = null,
    /// wl_shm_pool.destroy came while buffers made from it lived: the pool
    /// stays mapped for them (as the protocol says) until the last one goes.
    orphaned: bool = false,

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

/// Client `ci` (null: nobody) loses the keyboard to the lock screen or the
/// SAO: whoever forwards keys releases what it still holds down there.
pub const ReleaseHook = struct {
    ctx: *anyopaque = undefined,
    func: ?*const fn (ctx: *anyopaque, ci: ?usize) void = null,

    fn call(self: ReleaseHook, ci: ?usize) void {
        if (self.func) |f| f(self.ctx, ci);
    }
};

/// Where popups may go: the output's box (logical) in the coordinates of
/// toplevel surface `root_surface_idx` (its buffer's top-left is 0,0), or
/// null when the compositor does not know (no constraint then).
pub const PopupBoundsHook = struct {
    ctx: ?*anyopaque = null,
    func: ?*const fn (ctx: ?*anyopaque, root_surface_idx: u16) ?PopupBox = null,

    fn call(self: PopupBoundsHook, root_surface_idx: u16) ?PopupBox {
        const f = self.func orelse return null;
        return f(self.ctx, root_surface_idx);
    }
};

/// A popup's box, logical, relative to its parent's window geometry.
pub const PopupBox = struct { x: i32 = 0, y: i32 = 0, w: i32 = 0, h: i32 = 0 };

// xdg_positioner.anchor and .gravity share these values.
fn edgeLeft(e: u32) bool {
    return e == 3 or e == 5 or e == 6;
}
fn edgeRight(e: u32) bool {
    return e == 4 or e == 7 or e == 8;
}
fn edgeTop(e: u32) bool {
    return e == 1 or e == 5 or e == 7;
}
fn edgeBottom(e: u32) bool {
    return e == 2 or e == 6 or e == 8;
}
fn flipEdgeX(e: u32) u32 {
    return switch (e) {
        3 => 4,
        4 => 3,
        5 => 7,
        7 => 5,
        6 => 8,
        8 => 6,
        else => e,
    };
}
fn flipEdgeY(e: u32) u32 {
    return switch (e) {
        1 => 2,
        2 => 1,
        5 => 6,
        6 => 5,
        7 => 8,
        8 => 7,
        else => e,
    };
}

/// The popup box positioner `ps` asks for before any constraint.
fn positionerBox(ps: XdgPositioner) PopupBox {
    const w = @max(ps.width, 1);
    const h = @max(ps.height, 1);
    const ax = if (edgeLeft(ps.anchor)) ps.anchor_x else if (edgeRight(ps.anchor)) ps.anchor_x + ps.anchor_w else ps.anchor_x + @divTrunc(ps.anchor_w, 2);
    const ay = if (edgeTop(ps.anchor)) ps.anchor_y else if (edgeBottom(ps.anchor)) ps.anchor_y + ps.anchor_h else ps.anchor_y + @divTrunc(ps.anchor_h, 2);
    const x = if (edgeLeft(ps.gravity)) ax - w else if (edgeRight(ps.gravity)) ax else ax - @divTrunc(w, 2);
    const y = if (edgeTop(ps.gravity)) ay - h else if (edgeBottom(ps.gravity)) ay else ay - @divTrunc(h, 2);
    return .{ .x = x + ps.offset_x, .y = y + ps.offset_y, .w = w, .h = h };
}

/// xdg_positioner placement (as wlroots' unconstrain): the box `ps` asks
/// for, then per axis, while it leaves `bounds`, its constraint
/// adjustments in order: flip (when the flipped box fits), slide, resize.
/// A flip inverts anchor and gravity only; the offset stays (xdg-shell).
pub fn placePopup(ps: XdgPositioner, bounds: ?PopupBox) PopupBox {
    var b = positionerBox(ps);
    const o = bounds orelse return b;
    if (o.w <= 0 or o.h <= 0) return b;
    const slide_x = ps.constraint_adjustment & 1 != 0;
    const slide_y = ps.constraint_adjustment & 2 != 0;
    const flip_x = ps.constraint_adjustment & 4 != 0;
    const flip_y = ps.constraint_adjustment & 8 != 0;
    const resize_x = ps.constraint_adjustment & 16 != 0;
    const resize_y = ps.constraint_adjustment & 32 != 0;
    if (b.x < o.x or b.x + b.w > o.x + o.w) {
        if (flip_x) {
            var f = ps;
            f.anchor = flipEdgeX(ps.anchor);
            f.gravity = flipEdgeX(ps.gravity);
            const fb = positionerBox(f);
            if (fb.x >= o.x and fb.x + fb.w <= o.x + o.w) b.x = fb.x;
        }
        if (slide_x and (b.x < o.x or b.x + b.w > o.x + o.w)) {
            if (b.x + b.w > o.x + o.w) b.x = o.x + o.w - b.w;
            if (b.x < o.x) b.x = o.x;
        }
        if (resize_x and (b.x < o.x or b.x + b.w > o.x + o.w)) {
            const x0 = @max(b.x, o.x);
            const x1 = @min(b.x + b.w, o.x + o.w);
            if (x1 > x0) {
                b.x = x0;
                b.w = x1 - x0;
            }
        }
    }
    if (b.y < o.y or b.y + b.h > o.y + o.h) {
        if (flip_y) {
            var f = ps;
            f.anchor = flipEdgeY(ps.anchor);
            f.gravity = flipEdgeY(ps.gravity);
            const fb = positionerBox(f);
            if (fb.y >= o.y and fb.y + fb.h <= o.y + o.h) b.y = fb.y;
        }
        if (slide_y and (b.y < o.y or b.y + b.h > o.y + o.h)) {
            if (b.y + b.h > o.y + o.h) b.y = o.y + o.h - b.h;
            if (b.y < o.y) b.y = o.y;
        }
        if (resize_y and (b.y < o.y or b.y + b.h > o.y + o.h)) {
            const y0 = @max(b.y, o.y);
            const y1 = @min(b.y + b.h, o.y + o.h);
            if (y1 > y0) {
                b.y = y0;
                b.h = y1 - y0;
            }
        }
    }
    return b;
}

/// A surface drawn with a toplevel: a subsurface or popup (and theirs),
/// at (x, y) logical from the toplevel surface's top-left, w x h logical.
pub const TreeSurface = struct {
    surface_idx: u16,
    x: i32,
    y: i32,
    w: i32,
    h: i32,
    /// A popup or inside one: drawn above every window.
    popup: bool,
    /// Its popup's index (popups only).
    popup_idx: u16 = 0,
    /// Drawn under the toplevel's own surface (not popups).
    below: bool = false,
    /// The part of its buffer it shows (surfaceView's texture coordinates).
    uv: [4]f32 = .{ 0, 0, 1, 1 },
};

pub const SurfaceState = struct {
    buffer_obj_id: u32 = 0,
    /// Only when true may `buffer_obj_id` be released: a commit with no attach
    /// keeps the last id, which the client may since have destroyed and given
    /// to another buffer.
    attached: bool = false,
    frame_cb_id: u32 = 0,
    damage: clip.Box = .{},
    has_damage: bool = false,
    viewport_src: [4]i32 = .{ -256, -256, -256, -256 }, // 24.8 fixed (-1.0 = unset)
    viewport_dst_w: i32 = -1,
    viewport_dst_h: i32 = -1,
    window_geom: clip.Box = .{},
    has_window_geom: bool = false,
    buffer_scale: i32 = 1,
    /// xdg_toplevel.set_min_size and set_max_size, logical (0: no limit).
    min_size: [2]i32 = .{ 0, 0 },
    max_size: [2]i32 = .{ 0, 0 },
    /// The configure serial its toplevel had acked when the client sent this
    /// commit: the commit draws that configure. An explicit-sync commit
    /// applies later, after acks the client sent since.
    acked_serial: u32 = 0,
};

/// The part of a surface that is its window, logical px within the surface
/// (its xdg window geometry; GTK and Chrome draw a shadow around it), the
/// surface's whole logical size SW x SH, and the part of the buffer the
/// surface shows (its wp_viewport source as fractions of the buffer: U0, V0,
/// DU, DV). The renderer shows only the window part in the window's slot and
/// pointer input maps the slot back onto it, so a click lands on the pixel
/// drawn under the pointer.
pub const WindowView = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    sw: f32,
    sh: f32,
    u0: f32 = 0,
    v0: f32 = 0,
    du: f32 = 1,
    dv: f32 = 1,

    /// Texture coordinates of the view within the surface's buffer.
    pub fn uv(self: WindowView) [4]f32 {
        return .{
            self.u0 + self.x / self.sw * self.du,
            self.v0 + self.y / self.sh * self.dv,
            self.u0 + (self.x + self.w) / self.sw * self.du,
            self.v0 + (self.y + self.h) / self.sh * self.dv,
        };
    }

    /// Surface-local point for (DX, DY) logical from the top-left of a slot
    /// SLOT_W x SLOT_H that shows this view.
    pub fn toSurface(self: WindowView, dx: f32, dy: f32, slot_w: f32, slot_h: f32) [2]f32 {
        const kx = if (slot_w > 0) self.w / slot_w else 1;
        const ky = if (slot_h > 0) self.h / slot_h else 1;
        return .{ self.x + dx * kx, self.y + dy * ky };
    }

    /// toSurface's inverse: the offset from the slot's top-left of surface point (SX, SY).
    pub fn fromSurface(self: WindowView, sx: f32, sy: f32, slot_w: f32, slot_h: f32) [2]f32 {
        const kx = if (self.w > 0 and slot_w > 0) slot_w / self.w else 1;
        const ky = if (self.h > 0 and slot_h > 0) slot_h / self.h else 1;
        return .{ (sx - self.x) * kx, (sy - self.y) * ky };
    }
};

/// What a surface whose current state is ST shows of its BUF_W x BUF_H
/// buffer, as a view of the whole surface: its logical size and its
/// wp_viewport source box as texture coordinates. Null before it has a
/// buffer. Every draw of a surface goes through this: Chrome shows a box of
/// a larger buffer while it resizes (it keeps the old one), and its omnibox
/// dropdown is a subsurface that does so as its list grows and shrinks.
pub fn surfaceView(st: SurfaceState, buf_w: i32, buf_h: i32) ?WindowView {
    if (buf_w <= 0 or buf_h <= 0) return null;
    const bs: f32 = @floatFromInt(@max(st.buffer_scale, 1));
    // The buffer in surface units before the viewport (wp_viewport: the
    // source box is in these), and the source box, or all of it when unset.
    const lw = @as(f32, @floatFromInt(buf_w)) / bs;
    const lh = @as(f32, @floatFromInt(buf_h)) / bs;
    const has_src = st.viewport_src[2] > 0 and st.viewport_src[3] > 0 and st.viewport_src[0] >= 0 and st.viewport_src[1] >= 0;
    const src_x: f32 = if (has_src) @as(f32, @floatFromInt(st.viewport_src[0])) / 256.0 else 0;
    const src_y: f32 = if (has_src) @as(f32, @floatFromInt(st.viewport_src[1])) / 256.0 else 0;
    const src_w: f32 = if (has_src) @min(@as(f32, @floatFromInt(st.viewport_src[2])) / 256.0, lw - src_x) else lw;
    const src_h: f32 = if (has_src) @min(@as(f32, @floatFromInt(st.viewport_src[3])) / 256.0, lh - src_y) else lh;
    if (src_w <= 0 or src_h <= 0) return null;
    // No destination size: the surface is the source box's size.
    const sw: f32 = if (st.viewport_dst_w > 0) @floatFromInt(st.viewport_dst_w) else src_w;
    const sh: f32 = if (st.viewport_dst_h > 0) @floatFromInt(st.viewport_dst_h) else src_h;
    return .{ .x = 0, .y = 0, .w = sw, .h = sh, .sw = sw, .sh = sh, .u0 = src_x / lw, .v0 = src_y / lh, .du = src_w / lw, .dv = src_h / lh };
}

/// The WindowView of a surface whose current state is ST with a BUF_W x
/// BUF_H buffer (its window geometry's part of surfaceView), or null before
/// it has one.
pub fn windowView(st: SurfaceState, buf_w: i32, buf_h: i32) ?WindowView {
    const full = surfaceView(st, buf_w, buf_h) orelse return null;
    if (!st.has_window_geom or st.window_geom.w <= 0 or st.window_geom.h <= 0) return full;
    // The geometry is clipped to the surface (xdg-shell: it is the window's
    // part of the surface; a larger one says nothing more).
    const sw = full.sw;
    const sh = full.sh;
    const x0 = std.math.clamp(@as(f32, @floatFromInt(st.window_geom.x)), 0, sw);
    const y0 = std.math.clamp(@as(f32, @floatFromInt(st.window_geom.y)), 0, sh);
    const x1 = std.math.clamp(@as(f32, @floatFromInt(st.window_geom.x + st.window_geom.w)), 0, sw);
    const y1 = std.math.clamp(@as(f32, @floatFromInt(st.window_geom.y + st.window_geom.h)), 0, sh);
    if (x1 - x0 < 1 or y1 - y0 < 1) return full;
    return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0, .sw = sw, .sh = sh, .u0 = full.u0, .v0 = full.v0, .du = full.du, .dv = full.dv };
}

/// Names one occupant of a server slot: a slot is reused, its generation
/// never is, so a handle kept past its object's life resolves to nothing
/// rather than to whoever took the slot (and often the same object ids).
/// The tag keeps kinds apart. Zero bits name nothing (generations start at 1).
pub fn Handle(comptime tag: @EnumLiteral()) type {
    return packed struct(u64) {
        idx: u16,
        gen: u48,

        pub const kind = tag;

        pub fn bits(h: ?@This()) u64 {
            return if (h) |v| @bitCast(v) else 0;
        }

        pub fn eql(a: ?@This(), b: ?@This()) bool {
            return bits(a) == bits(b);
        }
    };
}
pub const ClientHandle = Handle(.client);
pub const SurfaceHandle = Handle(.surface);
pub const LayerHandle = Handle(.layer);
pub const ToplevelHandle = Handle(.toplevel);

pub const Surface = struct {
    used: bool = false,
    gen: u48 = 0,
    client_idx: u16 = 0,
    obj_id: u32 = 0,
    pending: SurfaceState = .{},
    current: SurfaceState = .{},
    /// The buffer shown and not yet released (a dmabuf; shm is copied on
    /// commit), 0 if none.
    held_buffer: u32 = 0,
    buf_w: i32 = 0,
    buf_h: i32 = 0,
    commit_count: u64 = 0,
    /// The surface has committed and been entered on every output its
    /// client bound (outputs mirror one layout: each shows every surface).
    entered_output: bool = false,
    /// wl_output slots this surface was sent wl_surface.enter for (bit per slot).
    entered: u8 = 0,
    /// The output slots this surface belongs on (bit per slot): every one
    /// once shown, its own for a layer surface, none while hidden.
    out_mask: u8 = 0,
    /// A frame callback held while the surface is hidden (sent once shown).
    held_frame_cb: u32 = 0,
};

pub const Subsurface = struct {
    used: bool = false,
    client_idx: u16 = 0,
    surface_idx: u16 = 0,
    parent_surface_idx: u16 = 0,
    x: i32 = 0,
    y: i32 = 0,
    sync: bool = true,
    /// Its place among its parent's subsurfaces: below 0 under the parent,
    /// else over it; higher is nearer the viewer (ties by slot).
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
    /// set_reactive: the popup is placed again when its parent moves or resizes.
    reactive: bool = false,
};

pub const Toplevel = struct {
    used: bool = false,
    gen: u48 = 0,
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
    /// xdg_toplevel_tag_v1: a stable tag (kaj's pane id) and a description.
    tag_buf: [64]u8 = @splat(0),
    tag_len: usize = 0,
    description_buf: [128]u8 = @splat(0),
    description_len: usize = 0,
    /// Its first commit came while `defer_initial_configure` held its configure back.
    initial_committed: bool = false,
    /// xdg_toplevel states the next configure carries besides fullscreen
    /// and maximized: activated (keyboard focus shows) and tiled on all edges.
    activated: bool = true,
    tiled: bool = false,
    suspended: bool = false,
    /// Foreign toplevel lists (ftlList): listed, and what the handles last
    /// heard (activated, the output slots it is on, its title and app id).
    ftl_listed: bool = false,
    ftl_activated: bool = false,
    ftl_outputs: u8 = 0,
    ftl_names_hash: u64 = 0,

    pub fn tag(self: *const Toplevel) []const u8 {
        return self.tag_buf[0..self.tag_len];
    }
    pub fn description(self: *const Toplevel) []const u8 {
        return self.description_buf[0..self.description_len];
    }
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
    /// popup_done went out; the client has yet to destroy it.
    done_sent: bool = false,
    /// What it was placed with, and the bounds (relative to its parent) then:
    /// a reactive popup is placed again when those bounds change.
    positioner: XdgPositioner = .{},
    placed_bounds: ?PopupBox = null,
};

pub const LayerSurface = struct {
    used: bool = false,
    gen: u48 = 0,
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
    /// The wl_output slot get_layer_surface named (0, the primary, when none).
    output_slot: u8 = 0,
    last_configure_serial: u32 = 0,
    acked_serial: u32 = 0,
    configured: bool = false,

    pub fn namespace(self: *const LayerSurface) []const u8 {
        return self.namespace_buf[0..self.namespace_len];
    }
};

/// zwlr_layer_surface_v1.anchor bits.
pub const layer_anchor_top: u32 = 1;
pub const layer_anchor_bottom: u32 = 2;
pub const layer_anchor_left: u32 = 4;
pub const layer_anchor_right: u32 = 8;

/// Where layer surface LS goes on an output BW x BH logical, as wlroots
/// arranges it: {x, y, w, h} logical. A side it is anchored to alone holds
/// it at that side's margin; anchored to both sides or neither it is centred
/// (margins ignored); a size of 0 (only valid anchored to both sides)
/// stretches it between the margins.
pub fn layerBox(ls: LayerSurface, bw: f32, bh: f32) [4]f32 {
    const x = layerAxis(ls.anchor & layer_anchor_left != 0, ls.anchor & layer_anchor_right != 0, @floatFromInt(ls.width), @floatFromInt(ls.margin_left), @floatFromInt(ls.margin_right), bw);
    const y = layerAxis(ls.anchor & layer_anchor_top != 0, ls.anchor & layer_anchor_bottom != 0, @floatFromInt(ls.height), @floatFromInt(ls.margin_top), @floatFromInt(ls.margin_bottom), bh);
    return .{ x[0], y[0], x[1], y[1] };
}

/// layerBox along one axis: {start, size}.
fn layerAxis(lo: bool, hi: bool, size: f32, m_lo: f32, m_hi: f32, extent: f32) [2]f32 {
    if (size <= 0) return .{ m_lo, @max(extent - m_lo - m_hi, 0) };
    if (lo and !hi) return .{ m_lo, size };
    if (hi and !lo) return .{ extent - size - m_hi, size };
    return .{ (extent - size) / 2, size };
}

/// The output edge a layer surface anchored to ANCHOR reserves its exclusive
/// zone along (0 top, 1 right, 2 bottom, 3 left), as zwlr-layer-shell defines
/// it: anchored to that edge alone, or to it and both perpendicular edges.
pub fn exclusiveEdge(anchor: u32) ?u2 {
    const t = layer_anchor_top;
    const b = layer_anchor_bottom;
    const l = layer_anchor_left;
    const r = layer_anchor_right;
    const a = anchor & (t | b | l | r);
    if (a == t or a == t | l | r) return 0;
    if (a == r or a == r | t | b) return 1;
    if (a == b or a == b | l | r) return 2;
    if (a == l or a == l | t | b) return 3;
    return null;
}

/// Where each layer surface goes and what is left for windows, as wlroots
/// (sway) arranges them on an output BW x BH logical: every surface with an
/// exclusive zone first, overlay to background, each placed in what the ones
/// before it left (`usable`) and taking its zone plus its margin on its edge
/// from it; then the rest, in what is left (a zone of -1: the whole output).
/// Boxes are {x, y, w, h} logical, indexed as LAYERS; unused or unconfigured
/// slots get none.
pub const LayerArrangement = struct {
    boxes: [MAX_LAYER_SURFACES]?[4]f32 = @splat(null),
    /// {x, y, w, h} logical.
    usable: [4]f32,

    /// What exclusive zones take off each edge: {top, right, bottom, left}.
    pub fn reserved(self: LayerArrangement, bw: f32, bh: f32) [4]f32 {
        const u = self.usable;
        return .{ u[1], bw - u[0] - u[2], bh - u[1] - u[3], u[0] };
    }
};

pub fn arrangeLayers(layers: []const LayerSurface, bw: f32, bh: f32) LayerArrangement {
    var arr: LayerArrangement = .{ .usable = .{ 0, 0, bw, bh } };
    for ([_]bool{ true, false }) |exclusive| {
        var layer: u32 = 4;
        while (layer > 0) {
            layer -= 1;
            for (layers[0..@min(layers.len, MAX_LAYER_SURFACES)], 0..) |ls, i| {
                if (!ls.used or !ls.configured or @min(ls.layer, 3) != layer) continue;
                if ((ls.exclusive_zone > 0) != exclusive) continue;
                const area = if (ls.exclusive_zone < 0) [4]f32{ 0, 0, bw, bh } else arr.usable;
                const b = layerBox(ls, area[2], area[3]);
                arr.boxes[i] = .{ area[0] + b[0], area[1] + b[1], b[2], b[3] };
                if (!exclusive) continue;
                const edge = exclusiveEdge(ls.anchor) orelse continue;
                const margin: i32 = switch (edge) {
                    0 => ls.margin_top,
                    1 => ls.margin_right,
                    2 => ls.margin_bottom,
                    3 => ls.margin_left,
                };
                const u = &arr.usable;
                const take = std.math.clamp(@as(f32, @floatFromInt(ls.exclusive_zone + margin)), 0, if (edge % 2 == 0) u[3] else u[2]);
                switch (edge) {
                    0 => {
                        u[1] += take;
                        u[3] -= take;
                    },
                    1 => u[2] -= take,
                    2 => u[3] -= take,
                    3 => {
                        u[0] += take;
                        u[2] -= take;
                    },
                }
            }
        }
    }
    return arr;
}

/// The layer surface drawn on top at (X, Y) logical among LAYERS placed as
/// ARR, drawn SIZES ({w, h} logical; null while it has no buffer), of the
/// layers BANDS in that order (3 overlay, 2 top, 1 bottom and background,
/// which draw together), each in slot order as they draw, the last on top.
pub fn layerAt(layers: []const LayerSurface, arr: LayerArrangement, sizes: []const ?[2]f32, x: f32, y: f32, bands: []const u32) ?usize {
    for (bands) |band| {
        var i = @min(layers.len, sizes.len, MAX_LAYER_SURFACES);
        while (i > 0) {
            i -= 1;
            const ls = layers[i];
            if (if (band == 1) ls.layer > 1 else ls.layer != band) continue;
            const b = arr.boxes[i] orelse continue;
            const sz = sizes[i] orelse continue;
            if (x >= b[0] and y >= b[1] and x < b[0] + sz[0] and y < b[1] + sz[1]) return i;
        }
    }
    return null;
}

pub const DataSource = struct {
    used: bool = false,
    client_idx: u16 = 0,
    obj_id: u32 = 0,
    family: SelectionFamily = .core,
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
    family: SelectionFamily = .core,
    /// The device it was offered on, and for which selection: the next offer
    /// of that selection on that device retires this one.
    dev_id: u32 = 0,
    which: Selection = .clipboard,
};

pub const ScreencopyFrame = struct {
    used: bool = false,
    client_idx: u16 = 0,
    obj_id: u32 = 0,
    /// The manager's bound version: buffer_done (event 6) exists from v3 only,
    /// and a client aborts on an event its version lacks (grim binds v1).
    version: u32 = 1,
    overlay_cursor: bool = false,
    x: i32 = 0,
    y: i32 = 0,
    width: i32 = 0,
    height: i32 = 0,
    copied_buffer_id: u32 = 0,
    /// copy() came and waits for the compositor's next completeScreencopy.
    copy_pending: bool = false,
    ready_sent: bool = false,
    failed_sent: bool = false,
};

/// Which protocol a selection source or offer speaks: its event and request
/// opcodes differ (wl_data_* vs the primary/data-control families).
pub const SelectionFamily = enum(u8) {
    core,
    primary,
    wlr_control,
    ext_control,

    fn sourceKind(self: SelectionFamily) ObjKind {
        return switch (self) {
            .core => .data_source,
            .primary => .primary_selection_source,
            .wlr_control => .data_control_source,
            .ext_control => .ext_data_control_source,
        };
    }
    fn offerKind(self: SelectionFamily) ObjKind {
        return switch (self) {
            .core => .data_offer,
            .primary => .primary_selection_offer,
            .wlr_control => .data_control_offer,
            .ext_control => .ext_data_control_offer,
        };
    }
    /// `send(mime, fd)` on the source.
    fn sendOpcode(self: SelectionFamily) u16 {
        return if (self == .core) 1 else 0;
    }
    /// `cancelled` on the source.
    fn cancelledOpcode(self: SelectionFamily) u16 {
        return if (self == .core) 2 else 1;
    }
};

/// The two selections: the clipboard and the middle-click primary selection.
pub const Selection = enum { clipboard, primary };

/// A `wp_linux_drm_syncobj_timeline_v1`: the DRM syncobj handle the
/// compositor's `SyncobjOps.import_timeline` made of the client's fd.
pub const SyncTimeline = struct {
    used: bool = false,
    client_idx: u16 = 0,
    obj_id: u32 = 0,
    handle: u32 = 0,
};

pub const SyncPoint = struct {
    timeline_idx: u16 = 0,
    point: u64 = 0,
};

/// A `wp_linux_drm_syncobj_surface_v1`: acquire/release points double-buffered
/// with the surface; `held_release` is signalled when its buffer is released.
pub const SyncSurface = struct {
    used: bool = false,
    client_idx: u16 = 0,
    obj_id: u32 = 0,
    surface_idx: u16 = 0,
    pending_acquire: ?SyncPoint = null,
    pending_release: ?SyncPoint = null,
    held_release: ?SyncPoint = null,
    /// A buffer was attached since the last commit (points are required then).
    pending_attach: bool = false,
    /// A commit whose acquire point has not signalled yet: the event loop never
    /// waits for a client's GPU, so it is held here and applied by `step` once it has.
    held_commit: ?HeldCommit = null,
};

/// A wl_surface commit held back until its acquire point signals.
pub const HeldCommit = struct {
    state: SurfaceState,
    acquire: SyncPoint,
    release: SyncPoint,
    /// SyncobjOps.watch's fd (readable once `acquire` signals), or -1.
    watch_fd: i32 = -1,
};

/// The compositor's DRM syncobj operations (nothing advertised without them).
pub const SyncobjOps = struct {
    ctx: ?*anyopaque = null,
    /// A syncobj handle for the client's timeline fd (fd stays the caller's).
    import_timeline: ?*const fn (ctx: ?*anyopaque, fd: i32) ?u32 = null,
    /// Non-blocking: has `point` on `handle` signalled (the acquire point)?
    /// Null: every point counts as signalled.
    ready: ?*const fn (ctx: ?*anyopaque, handle: u32, point: u64) bool = null,
    /// An fd the event loop watches that becomes readable once `point` signals,
    /// so a held commit is applied on time (-1: none; held commits are re-checked every step).
    watch: ?*const fn (ctx: ?*anyopaque, handle: u32, point: u64) i32 = null,
    /// Stop watching and close a `watch` fd.
    unwatch: ?*const fn (ctx: ?*anyopaque, fd: i32) void = null,
    /// Signal `point` on `handle`: the release point.
    signal: ?*const fn (ctx: ?*anyopaque, handle: u32, point: u64) void = null,
    destroy_timeline: ?*const fn (ctx: ?*anyopaque, handle: u32) void = null,
};

pub const PresentationFeedback = struct {
    used: bool = false,
    client_idx: u16 = 0,
    obj_id: u32 = 0,
    surface_idx: u16 = 0,
    /// Latched by a surface commit: presented (or discarded) on the next frame.
    committed: bool = false,
};

pub const VirtualKeyboard = struct {
    used: bool = false,
    client_idx: u16 = 0,
    obj_id: u32 = 0,
    keymap_fd: i32 = -1,
    keymap_size: u32 = 0,
    /// Keys (below 256) whose press an overlay grab took; their release
    /// goes to segel too, so the focused client sees neither half.
    grabbed: [4]u64 = @splat(0),
    /// Each XKB keycode's keysym in the client's keymap (xkb_text.parse).
    syms: xkb_text.Keysyms = @splat(0),
    /// The modifiers it last set, as keymap_malm's km_mod bits.
    mods: u8 = 0,
};

/// Virtual pointer requests, queued for the compositor that owns the cursor.
pub const VirtualInput = union(enum) {
    motion: struct { dx: f32, dy: f32 },
    motion_absolute: struct { x: u32, y: u32, x_extent: u32, y_extent: u32 },
    button: struct { button: u32, pressed: bool },
    axis: struct { axis: u32, value: f32 },
    frame,
    /// A virtual keyboard key an overlay grab takes, resolved through that
    /// keyboard's own keymap: segel's router reads keysyms and text, which
    /// its evdev code alone does not give.
    key: struct { evdev_code: u32, pressed: bool, keysym: u32, codepoint: u32, mods: u8 },
};

/// The keysyms of the XKB keymap a virtual keyboard sent as FD (SIZE bytes),
/// all 0 when it cannot be read.
fn readKeymapSyms(fd: i32, size: u32) xkb_text.Keysyms {
    if (size == 0 or size > 1 << 20) return @splat(0);
    const rc = linux.mmap(null, size, .{ .READ = true }, .{ .TYPE = .PRIVATE }, fd, 0);
    if (linux.errno(rc) != .SUCCESS) return @splat(0);
    const p: [*]const u8 = @ptrFromInt(rc);
    defer _ = linux.munmap(p, size);
    // The text ends at its NUL (the protocol's size includes it).
    const text = p[0..size];
    return xkb_text.parse(text[0 .. std.mem.indexOfScalar(u8, text, 0) orelse size]);
}

/// keymap_malm's km_mod bits for XKB modifier mask M in the standard
/// layout's order (Shift, Lock, Control, Mod1 alt, Mod4 super, Mod5 altgr).
fn kmMods(m: u32) u8 {
    var k: u8 = 0;
    if (m & 1 != 0) k |= keymap.km_mod_shift;
    if (m & 2 != 0) k |= keymap.km_mod_caps;
    if (m & 4 != 0) k |= keymap.km_mod_ctrl;
    if (m & 8 != 0) k |= keymap.km_mod_alt;
    if (m & 64 != 0) k |= keymap.km_mod_super;
    if (m & 128 != 0) k |= keymap.km_mod_altgr;
    return k;
}

pub const LockSurface = struct {
    used: bool = false,
    client_idx: u16 = 0,
    obj_id: u32 = 0,
    surface_idx: u16 = 0,
    configure_serial: u32 = 0,
    acked_serial: u32 = 0,
};

pub const IdleNotification = struct {
    used: bool = false,
    client_idx: u16 = 0,
    obj_id: u32 = 0,
    timeout_ms: u32 = 0,
    since_ms: i64 = 0,
    idled: bool = false,
    /// ext_idle_notifier_v1.get_input_idle_notification: inhibitors do not count.
    input_only: bool = false,
};

pub const IdleInhibitor = struct {
    used: bool = false,
    client_idx: u16 = 0,
    obj_id: u32 = 0,
    surface_idx: u16 = 0,
};

/// An xdg_activation_v1 token: it outlives its token object (the string is
/// handed to another client), and focuses only when made from input in the
/// keyboard-focused window.
pub const ActivationToken = struct {
    used: bool = false,
    client_idx: u16 = 0,
    obj_id: u32 = 0,
    serial: u32 = 0,
    has_seat: bool = false,
    surface_obj_id: u32 = 0,
    committed: bool = false,
    focus_ok: bool = false,
    /// Made with an input serial by a surface with neither the keyboard nor
    /// the pointer: it activates nothing (specs/quint/activation.qnt).
    invalid: bool = false,
    /// activation_counter when it was made: the lowest is the oldest.
    seq: u32 = 0,
    token_buf: [40]u8 = @splat(0),
    token_len: usize = 0,

    pub fn token(self: *const ActivationToken) []const u8 {
        return self.token_buf[0..self.token_len];
    }
};

pub const ActivationRequest = struct {
    client_idx: u16,
    surface_obj_id: u32,
    /// false: not allowed to steal focus (mark urgent instead).
    focus: bool,
};

// ---- pointer-constraints-unstable-v1, relative-pointer-unstable-v1 (T568) ----

pub const MAX_REGIONS = 32;
pub const MAX_CONSTRAINTS = 16;
pub const MAX_SHORTCUT_INHIBITORS = 16;
pub const MAX_BELLS = 8;
pub const MAX_FTL_REQUESTS = 8;

/// A wl_region: what its add and subtract requests leave, as disjoint boxes
/// (surface-local logical px). Past clip.Boxes' 32 boxes an add or subtract
/// is dropped rather than approximated.
pub const Region = struct {
    used: bool = false,
    client_idx: u16 = 0,
    boxes: clip.Boxes = .{ .items = undefined, .len = 0 },

    pub fn add(self: *Region, b: clip.Box) void {
        regionAdd(&self.boxes, b);
    }
};

pub fn regionAdd(boxes: *clip.Boxes, b: clip.Box) void {
    if (b.empty()) return;
    boxes.subtract(b);
    if (boxes.len < boxes.items.len) {
        boxes.items[boxes.len] = b;
        boxes.len += 1;
    }
}

/// The box of `boxes` holding pixel (x, y), as pixman_region32_contains_point.
pub fn regionBoxAt(boxes: *const clip.Boxes, x: i32, y: i32) ?clip.Box {
    for (boxes.items[0..boxes.len]) |b| {
        if (x >= b.x and x < b.x + b.w and y >= b.y and y < b.y + b.h) return b;
    }
    return null;
}

/// wlroots' wlr_region_confine (util/region.c): where motion from (x1, y1)
/// to (x2, y2) ends when it may not leave `boxes`, sliding along edges into
/// neighbouring boxes; null when (x1, y1) is outside the region.
pub fn regionConfine(boxes: *const clip.Boxes, x1: f64, y1: f64, x2: f64, y2: f64) ?[2]f64 {
    const box = regionBoxAt(boxes, @intFromFloat(@floor(x1)), @intFromFloat(@floor(y1))) orelse return null;
    return confineIn(boxes, x1, y1, x2, y2, box, 0);
}

fn confineIn(boxes: *const clip.Boxes, x1: f64, y1: f64, x2: f64, y2: f64, box_in: clip.Box, depth: u8) [2]f64 {
    var box = box_in;
    const bx1: f64 = @floatFromInt(box.x);
    const by1: f64 = @floatFromInt(box.y);
    const bx2: f64 = @floatFromInt(box.x + box.w);
    const by2: f64 = @floatFromInt(box.y + box.h);
    const xc = @max(@min(x2, bx2 - 1), bx1);
    const yc = @max(@min(y2, by2 - 1), by1);
    // Past box.x2 - 1 but short of box.x2 is still inside the box.
    if (@floor(xc) == @floor(x2) and @floor(yc) == @floor(y2)) return .{ x2, y2 };
    const dx = x2 - x1;
    const dy = y2 - y1;
    const delta = @min(@abs(xc - x1) / @abs(dx), @abs(yc - y1) / @abs(dy));
    const x = @max(@min(delta * dx + x1, bx2 - 1), bx1);
    const y = @max(@min(delta * dy + y1, by2 - 1), by1);
    if (depth >= 16) return .{ x, y };
    // One unit past the boundary: an adjacent box?
    const x_ext: i32 = @as(i32, @intFromFloat(@floor(x))) + (if (dx == 0) @as(i32, 0) else if (dx > 0) @as(i32, 1) else -1);
    const y_ext: i32 = @as(i32, @intFromFloat(@floor(y))) + (if (dy == 0) @as(i32, 0) else if (dy > 0) @as(i32, 1) else -1);
    if (regionBoxAt(boxes, x_ext, y_ext)) |next| {
        box = next;
        return confineIn(boxes, x, y, x2, y2, box, depth + 1);
    }
    if (dx == 0 or dy == 0) return .{ x, y };
    const bordering_x = x == bx1 or x == bx2 - 1;
    const bordering_y = y == by1 or y == by2 - 1;
    if (bordering_x == bordering_y) {
        const py = confineIn(boxes, x, y, x, y2, box, depth + 1);
        const px = confineIn(boxes, x, y, x2, y, box, depth + 1);
        if (@abs(px[0] - x) > @abs(py[1] - y)) return .{ px[0], y };
        return .{ x, py[1] };
    }
    if (bordering_x) return confineIn(boxes, x, y, x, y2, box, depth + 1);
    return confineIn(boxes, x, y, x2, y, box, depth + 1);
}

pub const ConstraintKind = enum(u8) { lock, confine };

/// A zwp_locked_pointer_v1 or zwp_confined_pointer_v1 on one surface. The
/// compositor decides when it is active (setConstraintActive): the server
/// keeps its region, its cursor hint and its lifetime.
pub const PointerConstraint = struct {
    used: bool = false,
    client_idx: u16 = 0,
    obj_id: u32 = 0,
    surface_idx: u16 = 0,
    kind: ConstraintKind = .lock,
    /// lifetime persistent: it may activate again after a deactivation.
    persistent: bool = false,
    /// A oneshot constraint that was deactivated: inert until destroyed.
    spent: bool = false,
    active: bool = false,
    /// No region: the whole surface.
    has_region: bool = false,
    region: clip.Boxes = .{ .items = undefined, .len = 0 },
    /// set_region and set_cursor_position_hint wait for the surface's commit.
    pending_region_set: bool = false,
    pending_has_region: bool = false,
    pending_region: clip.Boxes = .{ .items = undefined, .len = 0 },
    hint_set: bool = false,
    hint_x: f32 = 0,
    hint_y: f32 = 0,
    pending_hint_set: bool = false,
    pending_hint_x: f32 = 0,
    pending_hint_y: f32 = 0,

    /// Is surface-local pixel (x, y) inside the constraint's region (clipped
    /// to the surface's `w` x `h`)?
    pub fn contains(self: *const PointerConstraint, w: i32, h: i32, x: f64, y: f64) bool {
        const px: i32 = @intFromFloat(@floor(x));
        const py: i32 = @intFromFloat(@floor(y));
        if (px < 0 or py < 0 or px >= w or py >= h) return false;
        if (!self.has_region) return true;
        return regionBoxAt(&self.region, px, py) != null;
    }

    /// The region clipped to a `w` x `h` surface (what confinement keeps the pointer in).
    pub fn effectiveRegion(self: *const PointerConstraint, w: i32, h: i32) clip.Boxes {
        const surf: clip.Box = .{ .x = 0, .y = 0, .w = w, .h = h };
        var out: clip.Boxes = .{ .items = undefined, .len = 0 };
        if (!self.has_region) return clip.Boxes.of(surf);
        for (self.region.items[0..self.region.len]) |b| {
            const i = b.intersect(surf);
            if (!i.empty()) {
                out.items[out.len] = i;
                out.len += 1;
            }
        }
        return out;
    }
};

/// A zwp_keyboard_shortcuts_inhibitor_v1: active while its surface has the keyboard.
pub const ShortcutsInhibitor = struct {
    used: bool = false,
    client_idx: u16 = 0,
    obj_id: u32 = 0,
    surface_idx: u16 = 0,
    active: bool = false,
};

/// xdg_system_bell_v1.ring: the client and its surface (0: none).
pub const BellRing = struct {
    client_idx: u16,
    surface_obj_id: u32,
};

/// A taskbar's zwlr_foreign_toplevel_handle_v1 request for toplevel `tl`.
pub const FtlRequest = struct {
    tl: ToplevelHandle,
    kind: enum(u8) { activate, close, fullscreen, unfullscreen },
};

/// wl_output globals: slot 0 is the primary (output_w/output_h/output_scale);
/// slots 1.. come and go with hotplug, each with a fresh global name.
pub const MAX_OUTPUTS: usize = 4;
/// An output object whose global was removed: it gets no more events.
pub const OUTPUT_GONE: u16 = 0xffff;

pub const OutputHead = struct {
    used: bool = false,
    /// Global name on wl_registry (GlobalId.output for slot 0).
    name: u32 = 0,
    w: i32 = 0,
    h: i32 = 0,
    scale: i32 = 1,
    label_buf: [16]u8 = @splat(0),
    label_len: usize = 0,

    pub fn label(self: *const OutputHead) []const u8 {
        return self.label_buf[0..self.label_len];
    }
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
    pub const toplevel_tag_manager: u32 = 14;
    pub const syncobj_manager: u32 = 15;
    pub const presentation: u32 = 16;
    pub const pointer_gestures: u32 = 17;
    pub const cursor_shape_manager: u32 = 18;
    pub const data_control_manager: u32 = 19;
    pub const ext_data_control_manager: u32 = 20;
    pub const primary_selection_manager: u32 = 21;
    pub const virtual_keyboard_manager: u32 = 22;
    pub const virtual_pointer_manager: u32 = 23;
    pub const session_lock_manager: u32 = 24;
    pub const idle_notifier: u32 = 25;
    pub const idle_inhibit_manager: u32 = 26;
    pub const output_power_manager: u32 = 27;
    pub const activation: u32 = 28;
    pub const relative_pointer_manager: u32 = 29;
    pub const pointer_constraints: u32 = 30;
    pub const shortcuts_inhibit_manager: u32 = 31;
    pub const system_bell: u32 = 32;
    pub const ftl_manager: u32 = 33;
    pub const ext_ftl_list: u32 = 34;
    pub const xdg_output_manager: u32 = 35;
};

const Ucred = extern struct { pid: i32, uid: u32, gid: u32 };

pub fn peerPid(fd: i32) u32 {
    var cred: Ucred = undefined;
    var len: linux.socklen_t = @sizeOf(Ucred);
    const rc = linux.getsockopt(fd, linux.SOL.SOCKET, linux.SO.PEERCRED, @ptrCast(&cred), &len);
    if (linux.errno(rc) != .SUCCESS or len != @sizeOf(Ucred) or cred.pid <= 0) return 0;
    return @intCast(cred.pid);
}

pub const Client = struct {
    used: bool = false,
    gen: u48 = 0,
    fd: i32 = -1,
    /// Sent wl_display.error no_memory: dropped once that is flushed.
    doomed: bool = false,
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
    /// Whose keymap this client's wl_keyboards hold: -1 the seat's, else a virtual keyboard slot.
    keymap_src: i16 = -1,
    /// The connecting process (SO_PEERCRED at accept), 0 when the kernel gave none:
    /// the pid wl_client_get_credentials gives the wlroots backend, which
    /// j313_sched boosts while this client has the keyboard (hal/sched_focus.zig).
    pid: u32 = 0,

    pub fn init(fd: i32) Client {
        var cl: Client = .{ .used = true, .fd = fd, .pid = peerPid(fd) };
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

    /// False, with a protocol error queued, when `id` names a live object: an
    /// event sent there would be decoded by that object's interface.
    fn newIdFree(self: *Client, id: u32) bool {
        if (id != 0 and self.findObj(id) == null) return true;
        NativeWaylandServer.postError(self, 1, 0, "invalid new id"); // wl_display.invalid_object
        return false;
    }

    fn addObj(self: *Client, id: u32, kind: ObjKind, version: u32, slot_idx: u16) bool {
        return self.addObjGen(id, kind, version, slot_idx, 0);
    }

    fn addObjGen(self: *Client, id: u32, kind: ObjKind, version: u32, slot_idx: u16, surface_gen: u48) bool {
        if (!self.newIdFree(id)) return false;
        for (&self.objects) |*o| {
            if (!o.used) {
                o.* = .{ .used = true, .id = id, .kind = kind, .version = version, .slot_idx = slot_idx, .surface_gen = surface_gen };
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
        // Copy message by message, leaving out any event the object's bound
        // version doesn't have: libwayland-client aborts the whole client on
        // one (slurp on wl_seat.name; grim on screencopy buffer_done).
        var pos: usize = 0;
        while (pos < bytes.len) {
            const len = msgLen(bytes[pos..]);
            const msg = bytes[pos .. pos + len];
            pos += len;
            if (!self.speaks(msg)) continue;
            @memcpy(self.tx_buf[self.tx_len .. self.tx_len + len], msg);
            self.tx_len += len;
        }
    }

    /// Bytes of the wire message at the head of `bytes` (all of them when
    /// the header doesn't parse).
    fn msgLen(bytes: []const u8) usize {
        if (bytes.len < 8) return bytes.len;
        const size: usize = std.mem.readInt(u32, bytes[4..8], .little) >> 16;
        return if (size < 8 or size > bytes.len) bytes.len else size;
    }

    /// Whether the event in `msg` exists at the version its object was bound
    /// with. Objects segel doesn't know (or already dropped) pass.
    pub fn speaks(self: *Client, msg: []const u8) bool {
        if (msg.len < 8) return true;
        const id = std.mem.readInt(u32, msg[0..4], .little);
        const opcode: u16 = @truncate(std.mem.readInt(u32, msg[4..8], .little));
        const o = self.findObj(id) orelse return true;
        return o.version >= eventSince(o.kind, opcode);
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
        if (!self.speaks(bytes)) return true;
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
    /// The last generation given to a slot (nextGen).
    last_gen: u48 = 0,
    /// Commits held back because their acquire point had not signalled (perf :acquire-waits).
    acquire_holds: u64 = 0,
    output_w: i32 = 2560,
    output_h: i32 = 1600,
    output_scale: i32 = 2,
    output_scale_120: u32 = 240,
    repeat_rate: i32 = 40,
    repeat_delay: i32 = 250,
    layout: keymap.Layout = .us,
    commit_hook: CommitHook = .{},
    /// Where popups may go (the compositor's output box per toplevel).
    popup_bounds: PopupBoundsHook = .{},
    /// Bumped whenever a popup appears, moves or goes (the frame repaints).
    popup_gen: u32 = 0,
    /// A window manager answers a toplevel's first commit (full segel's
    /// initial-configure!, native_adapter.zig): the server then marks it
    /// `initial_committed` instead of configuring it to the whole output.
    defer_initial_configure: bool = false,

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
    primary_source_idx: ?u16 = null,
    /// Who has the keyboard. Change it only through claimKeyboard, forget,
    /// setLocked, setSao and setOverlay: they tell the clients.
    seat: seat_mod.Seat = .{},
    /// Told when lock or SAO takes the keyboard, before the leave.
    release_hook: ReleaseHook = .{},
    /// Modifiers the focused client last heard (a new focus hears them too).
    mods_depressed: u32 = 0,
    mods_locked: u32 = 0,
    /// The surface last sent wl_pointer.enter, dead or alive.
    pointer_focus: ?SurfaceHandle = null,
    /// zwp_linux_dmabuf_feedback_v1's main device (dev_t); 0 until first asked.
    dmabuf_device: u64 = 0,

    sync_timelines: [MAX_SYNC_TIMELINES]SyncTimeline = @splat(.{}),
    sync_surfaces: [MAX_SYNC_SURFACES]SyncSurface = @splat(.{}),
    syncobj_ops: SyncobjOps = .{},
    feedbacks: [MAX_PRESENTATION_FEEDBACKS]PresentationFeedback = @splat(.{}),
    virtual_keyboards: [MAX_VIRTUAL_KEYBOARDS]VirtualKeyboard = @splat(.{}),
    virtual_input: [MAX_VIRTUAL_INPUT]VirtualInput = undefined,
    virtual_input_head: usize = 0,
    virtual_input_count: usize = 0,
    /// wp_cursor_shape_device_v1.set_shape: the shape the pointer's client asked for.
    cursor_shape: u32 = 1, // default
    cursor_shape_client: ?u16 = null,
    /// Client-supplied cursor surface from wl_pointer.set_cursor(serial, surface, hx, hy).
    cursor_mode: CursorMode = .shape,
    cursor_surface_idx: ?u16 = null,
    cursor_surface_client: ?u16 = null,
    cursor_hotspot_x: i32 = 0,
    cursor_hotspot_y: i32 = 0,
    /// The client whose last wl_pointer.set_cursor had no surface: it hides
    /// the pointer while it has pointer focus (mpv, games, typing in a
    /// terminal); cleared by its next set_cursor or set_shape, or on enter.
    cursor_none_client: ?u16 = null,
    lock_client: ?u16 = null,
    lock_obj_id: u32 = 0,
    lock_surfaces: [MAX_LOCK_SURFACES]LockSurface = @splat(.{}),
    idle_notifications: [MAX_IDLE_NOTIFICATIONS]IdleNotification = @splat(.{}),
    idle_inhibitors: [MAX_IDLE_INHIBITORS]IdleInhibitor = @splat(.{}),
    now_ms: i64 = 0,
    last_activity_ms: i64 = 0,
    /// Whether idle was inhibited at the last tickIdle.
    idle_was_inhibited: bool = false,
    /// wl_output slots 1.. (hotplugged); slot 0 is output_w/output_h/output_scale.
    heads: [MAX_OUTPUTS]OutputHead = @splat(.{}),
    /// The next hotplugged output's global name (never reused, as libwayland).
    next_output_name: u32 = 64,
    /// The primary output's wl_output.name.
    primary_label: []const u8 = "HEADLESS-1",
    /// The compositor says which surfaces are shown (setShown): they are on
    /// every output, hidden ones on none. Otherwise a surface enters every
    /// output on its first commit and stays.
    presence_managed: bool = false,
    activation_tokens: [MAX_ACTIVATION_TOKENS]ActivationToken = @splat(.{}),
    activation_counter: u32 = 0,
    pending_activation: ?ActivationRequest = null,
    regions: [MAX_REGIONS]Region = @splat(.{}),
    constraints: [MAX_CONSTRAINTS]PointerConstraint = @splat(.{}),
    shortcut_inhibitors: [MAX_SHORTCUT_INHIBITORS]ShortcutsInhibitor = @splat(.{}),
    bells: [MAX_BELLS]BellRing = undefined,
    bell_count: usize = 0,
    ftl_requests: [MAX_FTL_REQUESTS]FtlRequest = undefined,
    ftl_request_count: usize = 0,
    /// wl_display.sync callbacks held behind queued virtual input (flushDeferredSyncs).
    deferred_syncs: [8]struct { client_idx: u16, cb_id: u32, serial: u32 } = undefined,
    deferred_sync_count: usize = 0,
    /// zwlr_output_power_v1: output slots switched off (bit per slot).
    power_off: u8 = 0,
    /// Output slots segel itself shows nothing on (a shut lid's panel):
    /// surfaces leave them, as for power_off, but DPMS clients see no change.
    dark: u8 = 0,

    pub fn deinit(self: *NativeWaylandServer) void {
        for (&self.clients) |*cl| if (cl.used) cl.deinit();
        for (&self.buffers) |*b| if (b.used) b.deinit();
        for (&self.dmabuf_params) |*dp| if (dp.used) dp.deinit();
        for (&self.pools) |*p| if (p.used) p.deinit();
        for (&self.virtual_keyboards) |*vk| if (vk.used and vk.keymap_fd >= 0) {
            _ = std.os.linux.close(vk.keymap_fd);
            vk.* = .{};
        };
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
                cl.gen = self.nextGen();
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
        for (&self.toplevels, 0..) |*tl, ti| if (tl.used and tl.client_idx == ci16) {
            if (tl.ftl_listed) self.ftlUnlist(@intCast(ti));
            tl.* = .{};
        };
        for (&self.popups) |*pp| if (pp.used and pp.client_idx == ci16) {
            pp.* = .{};
            self.popup_gen +%= 1;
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
        for (&self.surfaces, 0..) |*s, si| if (s.used and s.client_idx == ci16) {
            self.freeSurface(@intCast(si));
        };
        for (&self.buffers) |*b| if (b.used and b.client_idx == ci16) b.deinit();
        for (&self.dmabuf_params) |*dp| if (dp.used and dp.client_idx == ci16) dp.deinit();
        for (&self.pools) |*p| if (p.used and p.client_idx == ci16) p.deinit();
        self.cleanupProtocolState(ci16);
        for (&self.data_sources, 0..) |*ds, idx| {
            if (ds.used and ds.client_idx == ci16) {
                ds.* = .{};
                self.forgetSource(@intCast(idx));
            }
        }
        for (&self.data_offers) |*do| if (do.used and do.client_idx == ci16) {
            do.* = .{};
        };
        for (&self.screencopy_frames) |*sf| if (sf.used and sf.client_idx == ci16) {
            sf.* = .{};
        };
        self.clients[ci].deinit();
        self.dropDeadClaims();
    }

    fn nextGen(self: *NativeWaylandServer) u48 {
        self.last_gen += 1;
        return self.last_gen;
    }

    fn live(slots: anytype, h: anytype) ?@TypeOf(&slots[0]) {
        const v = h orelse return null;
        if (v.idx >= slots.len) return null;
        const s = &slots[v.idx];
        return if (s.used and s.gen == v.gen) s else null;
    }

    fn handleAt(comptime H: type, slots: anytype, idx: usize) ?H {
        if (idx >= slots.len or !slots[idx].used) return null;
        return .{ .idx = @intCast(idx), .gen = slots[idx].gen };
    }

    pub fn client(self: *NativeWaylandServer, h: ?ClientHandle) ?*Client {
        return live(&self.clients, h);
    }
    pub fn clientHandle(self: *const NativeWaylandServer, idx: usize) ?ClientHandle {
        return handleAt(ClientHandle, &self.clients, idx);
    }
    pub fn surface(self: *const NativeWaylandServer, h: ?SurfaceHandle) ?*const Surface {
        return live(&self.surfaces, h);
    }
    pub fn surfaceHandle(self: *const NativeWaylandServer, idx: usize) ?SurfaceHandle {
        return handleAt(SurfaceHandle, &self.surfaces, idx);
    }
    pub fn layer(self: *const NativeWaylandServer, h: ?LayerHandle) ?*const LayerSurface {
        return live(&self.layer_surfaces, h);
    }
    pub fn layerHandle(self: *const NativeWaylandServer, idx: usize) ?LayerHandle {
        return handleAt(LayerHandle, &self.layer_surfaces, idx);
    }
    pub fn toplevel(self: *NativeWaylandServer, h: ?ToplevelHandle) ?*Toplevel {
        return live(&self.toplevels, h);
    }
    pub fn toplevelHandle(self: *const NativeWaylandServer, idx: usize) ?ToplevelHandle {
        return handleAt(ToplevelHandle, &self.toplevels, idx);
    }

    /// Surface `id` of client `ci`.
    pub fn surfaceOf(self: *NativeWaylandServer, ci: usize, id: u32) ?SurfaceHandle {
        return self.surfaceHandle(self.surfaceIdxFor(ci, id) orelse return null);
    }

    pub fn keyboardFocus(self: *const NativeWaylandServer) ?SurfaceHandle {
        const h: SurfaceHandle = @bitCast(self.seat.focus);
        return if (self.surface(h) != null) h else null;
    }

    pub fn keyboardClient(self: *const NativeWaylandServer) ?usize {
        const s = self.surface(self.keyboardFocus()) orelse return null;
        return s.client_idx;
    }

    /// `h` is what `level` wants focused from now on (null: nothing).
    pub fn claimKeyboard(self: *NativeWaylandServer, level: seat_mod.Level, h: ?SurfaceHandle) void {
        self.moveFocus(self.seat.claim(level, SurfaceHandle.bits(h)));
    }

    /// Update exclusive layer, on-demand layer, and window claims in one atomic
    /// transition (at most one `wl_keyboard.leave` and one `wl_keyboard.enter`).
    pub fn syncKeyboardClaims(self: *NativeWaylandServer, exclusive: ?SurfaceHandle, on_demand: ?SurfaceHandle, window: ?SurfaceHandle) void {
        self.moveFocus(self.seat.syncClaims(
            SurfaceHandle.bits(exclusive),
            SurfaceHandle.bits(on_demand),
            SurfaceHandle.bits(window),
        ));
    }

    /// `h` lost the role it claimed the keyboard by.
    fn forgetClaims(self: *NativeWaylandServer, h: ?SurfaceHandle) void {
        self.moveFocus(self.seat.forget(SurfaceHandle.bits(h)));
    }

    pub fn setLocked(self: *NativeWaylandServer, on: bool) void {
        self.moveFocus(self.seat.setLocked(on));
    }
    pub fn setSao(self: *NativeWaylandServer, on: bool) void {
        self.moveFocus(self.seat.setSao(on));
    }
    pub fn setOverlay(self: *NativeWaylandServer, on: bool) void {
        self.moveFocus(self.seat.setOverlay(on));
    }

    fn moveFocus(self: *NativeWaylandServer, t: seat_mod.Transition) void {
        const old: SurfaceHandle = @bitCast(t.leave);
        if (t.release) {
            const ci: ?usize = if (self.surface(old)) |s| s.client_idx else null;
            self.release_hook.call(ci);
        }
        // Naming a surface its client destroyed is fatal to the client.
        if (self.surface(old)) |s| self.emitKeyboardLeave(s.client_idx, s.obj_id);
        if (self.surface(@as(SurfaceHandle, @bitCast(t.enter)))) |s| self.emitKeyboardEnter(s.client_idx, s.obj_id);
    }

    /// Withdraw the claims of freed surfaces and refresh the lock surface
    /// atomically in one transition. If a dead grabbing popup is replaced by
    /// `popup_fallback`, hand the popup claim to it in the same batch.
    fn dropDeadClaims(self: *NativeWaylandServer) void {
        self.dropDeadClaimsWithPopup(null, false);
    }

    fn dropDeadClaimsWithPopup(self: *NativeWaylandServer, popup_fallback: ?SurfaceHandle, replace_popup: bool) void {
        var b = self.seat.beginBatch();
        for ([_]u64{ self.seat.lock_surface, self.seat.popup, self.seat.exclusive, self.seat.on_demand, self.seat.window }) |c| {
            const h: SurfaceHandle = @bitCast(c);
            if (c != 0 and self.surface(h) == null) b.clearSurface(c);
        }
        if (replace_popup) b.setClaim(.popup, SurfaceHandle.bits(popup_fallback));
        b.setClaim(.lock, SurfaceHandle.bits(if (self.lockSurfaceIdx()) |si| self.surfaceHandle(si) else null));
        self.moveFocus(b.commit());
    }

    fn claimLockSurface(self: *NativeWaylandServer) void {
        self.claimKeyboard(.lock, if (self.lockSurfaceIdx()) |si| self.surfaceHandle(si) else null);
    }

    // ---- Server -> Client event emitters ----

    pub fn sendDeleteId(cl: *Client, id: u32) void {
        if (!wire.is_client_id(id)) return;
        var d: WlWriter = .{};
        d.putU32(id);
        cl.queueTx(d.finish(1, 1)); // wl_display.delete_id = opcode 1
    }

    /// Free pool `pi` once wl_shm_pool.destroy came and no shm buffer uses it.
    fn releaseOrphanPool(self: *NativeWaylandServer, pi: u16) void {
        if (pi >= self.pools.len) return;
        const p = &self.pools[pi];
        if (!p.used or !p.orphaned) return;
        for (self.buffers) |b| if (b.used and b.kind == .shm and b.pool_idx == pi) return;
        p.deinit();
    }

    /// Hand the commit hook what `buffer_obj_id` shows on surface `surface_idx`.
    fn reportCommit(self: *NativeWaylandServer, cl: *Client, surface_idx: u16, buffer_obj_id: u32) void {
        if (buffer_obj_id == 0) {
            if (surface_idx < self.surfaces.len) {
                self.surfaces[surface_idx].buf_w = 0;
                self.surfaces[surface_idx].buf_h = 0;
            }
            if (self.commit_hook.func != null) self.commit_hook.call(surface_idx, .none);
            return;
        }
        const ent = cl.findObj(buffer_obj_id) orelse return;
        if (ent.kind != .buffer or ent.slot_idx >= self.buffers.len) return;
        const b = &self.buffers[ent.slot_idx];
        if (!b.used) return;
        if (surface_idx < self.surfaces.len) {
            self.surfaces[surface_idx].buf_w = b.width;
            self.surfaces[surface_idx].buf_h = b.height;
        }
        if (self.commit_hook.func == null) return;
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

    /// zwp_linux_dmabuf_feedback_v1's whole state for `fid`: the format table
    /// (memfd of {format, pad, modifier}), the render node as main and target
    /// device, one tranche of every entry, then done.
    fn sendDmabufFeedback(self: *NativeWaylandServer, cl: *Client, fid: u32) void {
        const Entry = extern struct { format: u32, pad: u32 = 0, modifier: u64 = 0 };
        var table: [dmabuf_formats.len]Entry = undefined;
        for (dmabuf_formats, 0..) |f, i| table[i] = .{ .format = f };
        const bytes = std.mem.sliceAsBytes(&table);
        const tfd = sgtg2.createSealedMemfd("segel-dmabuf-formats", bytes.len) catch return;
        defer _ = linux.close(tfd);
        _ = linux.write(tfd, bytes.ptr, bytes.len);
        var tw: WlWriter = .{};
        tw.putU32(@intCast(bytes.len));
        _ = cl.sendEventWithFd(tw.finish(fid, 1), tfd); // format_table(fd, size)
        const dev = std.mem.asBytes(&self.dmabufDevice());
        var mw: WlWriter = .{};
        mw.putArray(dev);
        cl.queueTx(mw.finish(fid, 2)); // main_device
        var dw: WlWriter = .{};
        dw.putArray(dev);
        cl.queueTx(dw.finish(fid, 4)); // tranche_target_device
        var idx: [dmabuf_formats.len]u16 = undefined;
        for (&idx, 0..) |*x, i| x.* = @intCast(i);
        var fw: WlWriter = .{};
        fw.putArray(std.mem.sliceAsBytes(&idx));
        cl.queueTx(fw.finish(fid, 5)); // tranche_formats
        var flw: WlWriter = .{};
        flw.putU32(0);
        cl.queueTx(flw.finish(fid, 6)); // tranche_flags
        var tdw: WlWriter = .{};
        cl.queueTx(tdw.finish(fid, 3)); // tranche_done
        var dnw: WlWriter = .{};
        cl.queueTx(dnw.finish(fid, 0)); // done
        _ = cl.flushTx();
    }

    /// The dev_t (glibc's makedev) of the render node clients allocate dma-bufs
    /// on: the first render node, which is the GPU's (asahi) on the M1.
    fn dmabufDevice(self: *NativeWaylandServer) u64 {
        if (self.dmabuf_device == 0) {
            var st: linux.Statx = undefined;
            if (linux.errno(linux.statx(linux.AT.FDCWD, "/dev/dri/renderD128", 0, .{ .TYPE = true }, &st)) == .SUCCESS) {
                const ma: u64 = st.rdev_major;
                const mi: u64 = st.rdev_minor;
                self.dmabuf_device = ((ma & 0xfffff000) << 32) | ((ma & 0xfff) << 8) | ((mi & 0xffffff00) << 12) | (mi & 0xff);
            }
        }
        return self.dmabuf_device;
    }

    fn isShmBuffer(self: *const NativeWaylandServer, cl: *Client, buffer_obj_id: u32) bool {
        const o = cl.findObj(buffer_obj_id) orelse return false;
        return o.kind == .buffer and o.slot_idx < self.buffers.len and self.buffers[o.slot_idx].kind == .shm;
    }

    /// The client destroyed `buffer_obj_id`: its id may name another buffer
    /// next, so no surface may release or show it any more.
    fn forgetBuffer(self: *NativeWaylandServer, ci: usize, buffer_obj_id: u32) void {
        for (&self.surfaces) |*s| {
            if (!s.used or s.client_idx != ci) continue;
            if (s.held_buffer == buffer_obj_id) s.held_buffer = 0;
            if (s.pending.buffer_obj_id == buffer_obj_id) s.pending.attached = false;
        }
        for (&self.sync_surfaces) |*ss| {
            if (!ss.used or ss.client_idx != ci) continue;
            if (ss.held_commit) |*h| if (h.state.buffer_obj_id == buffer_obj_id) {
                h.state.attached = false;
            };
        }
    }

    pub fn sendBufferRelease(self: *NativeWaylandServer, ci: usize, buffer_obj_id: u32) void {
        if (ci >= MAX_CLIENTS or !self.clients[ci].used or buffer_obj_id == 0) return;
        const cl = &self.clients[ci];
        const o = cl.findObj(buffer_obj_id) orelse return;
        // The client may have destroyed the buffer and reused its id (a popup's
        // wl_surface): a release there kills it ('message too short').
        if (o.kind != .buffer) return;
        var w: WlWriter = .{};
        cl.queueTx(w.finish(buffer_obj_id, 0)); // wl_buffer.release = opcode 0
    }

    /// wl_surface.enter for every live wl_output the client bound.
    pub fn sendSurfaceEnter(self: *NativeWaylandServer, ci: usize, surface_obj_id: u32) void {
        if (ci >= MAX_CLIENTS or !self.clients[ci].used) return;
        const cl = &self.clients[ci];
        for (cl.objects) |o| {
            if (!o.used or o.kind != .output or !self.outputActive(o.slot_idx)) continue;
            sendSurfaceOutput(cl, surface_obj_id, o.id, 0);
        }
    }

    /// wl_surface.leave for every live wl_output the client bound.
    pub fn sendSurfaceLeave(self: *NativeWaylandServer, ci: usize, surface_obj_id: u32) void {
        if (ci >= MAX_CLIENTS or !self.clients[ci].used) return;
        const cl = &self.clients[ci];
        for (cl.objects) |o| {
            if (!o.used or o.kind != .output or !self.outputActive(o.slot_idx)) continue;
            sendSurfaceOutput(cl, surface_obj_id, o.id, 1);
        }
    }

    /// wl_surface.enter (opcode 0) or leave (1) naming output object `out_id`.
    fn sendSurfaceOutput(cl: *Client, surface_obj_id: u32, out_id: u32, opcode: u16) void {
        var w: WlWriter = .{};
        w.putU32(out_id);
        cl.queueTx(w.finish(surface_obj_id, opcode));
    }

    // ---- outputs: slot 0 the primary, 1.. hotplugged (all mirror one layout) ----

    pub fn outputActive(self: *const NativeWaylandServer, slot: usize) bool {
        return slot == 0 or (slot < MAX_OUTPUTS and self.heads[slot].used);
    }

    /// Physical size and integer scale of output `slot`.
    pub fn outputGeom(self: *const NativeWaylandServer, slot: usize) [3]i32 {
        if (slot == 0 or slot >= MAX_OUTPUTS) return .{ self.output_w, self.output_h, self.output_scale };
        const hd = &self.heads[slot];
        return .{ hd.w, hd.h, hd.scale };
    }

    /// Logical size of output `slot` (what layer and lock surfaces fill):
    /// the primary at its fractional scale (output_scale_120, as segel lays
    /// out and draws it), others at their integer one.
    pub fn outputLogical(self: *const NativeWaylandServer, slot: usize) [2]i32 {
        const sl = if (self.outputActive(slot)) slot else 0;
        const g = self.outputGeom(sl);
        if (sl == 0 or sl >= MAX_OUTPUTS) {
            const s120: i64 = @max(self.output_scale_120, 120);
            return .{ @intCast(@max(@divTrunc(@as(i64, g[0]) * 120 + @divTrunc(s120, 2), s120), 1)), @intCast(@max(@divTrunc(@as(i64, g[1]) * 120 + @divTrunc(s120, 2), s120), 1)) };
        }
        const s = @max(g[2], 1);
        return .{ @max(@divTrunc(g[0], s), 1), @max(@divTrunc(g[1], s), 1) };
    }

    pub fn outputCount(self: *const NativeWaylandServer) usize {
        var n: usize = 1;
        for (self.heads[1..]) |hd| {
            if (hd.used) n += 1;
        }
        return n;
    }

    fn outputSlotOfName(self: *const NativeWaylandServer, name: u32) ?u16 {
        if (name == GlobalId.output) return 0;
        for (self.heads[1..], 1..) |hd, i| {
            if (hd.used and hd.name == name) return @intCast(i);
        }
        return null;
    }

    /// wl_output's description of `slot` to a freshly bound object.
    fn sendOutputInfo(self: *const NativeWaylandServer, cl: *Client, obj_id: u32, slot: usize, ver: u32) void {
        const g = self.outputGeom(slot);
        var gw: WlWriter = .{};
        gw.putI32(0); // x
        gw.putI32(0); // y: every output mirrors the one layout
        gw.putI32(0);
        gw.putI32(0); // physical size unknown
        gw.putI32(0); // subpixel unknown
        gw.putString("segel");
        gw.putString("native");
        gw.putI32(0); // transform normal
        cl.queueTx(gw.finish(obj_id, 0)); // wl_output.geometry
        var mw: WlWriter = .{};
        mw.putU32(3); // CURRENT | PREFERRED
        mw.putI32(g[0]);
        mw.putI32(g[1]);
        mw.putI32(60000);
        cl.queueTx(mw.finish(obj_id, 1)); // wl_output.mode
        if (ver >= 2) {
            var sw: WlWriter = .{};
            sw.putI32(g[2]);
            cl.queueTx(sw.finish(obj_id, 3)); // wl_output.scale
        }
        if (ver >= 4) {
            var nw: WlWriter = .{};
            nw.putString(if (slot == 0) self.primary_label else self.heads[slot].label());
            cl.queueTx(nw.finish(obj_id, 4)); // wl_output.name
        }
        if (ver >= 2) {
            var dw: WlWriter = .{};
            cl.queueTx(dw.finish(obj_id, 2)); // wl_output.done
        }
    }

    /// zxdg_output_v1's description of output `slot`: the logical box
    /// (every output mirrors the one layout at 0,0) and its name, closed by
    /// wl_output.done at v3 (xdg_output.done before). A gone output sends nothing.
    fn sendXdgOutputInfo(self: *const NativeWaylandServer, cl: *Client, xid: u32, ver: u32, out_id: u32, out_ver: u32, slot: u16) void {
        if (slot == OUTPUT_GONE or !self.outputActive(slot)) return;
        const lg = self.outputLogical(slot);
        var pw: WlWriter = .{};
        pw.putI32(0);
        pw.putI32(0);
        cl.queueTx(pw.finish(xid, 0)); // logical_position
        var sw: WlWriter = .{};
        sw.putI32(lg[0]);
        sw.putI32(lg[1]);
        cl.queueTx(sw.finish(xid, 1)); // logical_size
        if (ver >= 2) {
            const label = if (slot == 0) self.primary_label else self.heads[slot].label();
            var nw: WlWriter = .{};
            nw.putString(label);
            cl.queueTx(nw.finish(xid, 3)); // name
            var dw: WlWriter = .{};
            dw.putString(label);
            cl.queueTx(dw.finish(xid, 4)); // description
        }
        if (ver >= 3) {
            if (out_ver >= 2) {
                var ow: WlWriter = .{};
                cl.queueTx(ow.finish(out_id, 2)); // wl_output.done
            }
        } else {
            var xw: WlWriter = .{};
            cl.queueTx(xw.finish(xid, 2)); // xdg_output.done
        }
    }

    /// wl_registry.bind of output `slot`: describe it, then enter the
    /// client's shown surfaces on it.
    fn bindOutput(self: *NativeWaylandServer, ci: usize, new_id: u32, slot: u16, ver: u32) void {
        const cl = &self.clients[ci];
        const v = @min(ver, 4);
        if (!cl.addObj(new_id, .output, v, slot)) return;
        self.sendOutputInfo(cl, new_id, slot, v);
        self.enterBoundOutput(ci, new_id, slot);
    }

    /// A client bound output `slot`: its surfaces that belong there enter it.
    fn enterBoundOutput(self: *NativeWaylandServer, ci: usize, obj_id: u32, slot: u16) void {
        _ = obj_id;
        _ = slot;
        for (&self.surfaces, 0..) |*s, i| {
            if (s.used and s.client_idx == ci and s.out_mask != 0) self.applyPresence(@intCast(i));
        }
    }

    /// wl_surface.enter or leave to each output object of the surface's
    /// client whose slot joins or leaves the surface's `out_mask`.
    fn applyPresence(self: *NativeWaylandServer, idx: u16) void {
        const s = &self.surfaces[idx];
        if (!s.used or s.client_idx >= MAX_CLIENTS) return;
        const cl = &self.clients[s.client_idx];
        if (!cl.used) return;
        var now: u8 = 0;
        for (cl.objects) |o| {
            if (!o.used or o.kind != .output or !self.outputActive(o.slot_idx)) continue;
            const bit = @as(u8, 1) << @intCast(o.slot_idx);
            const want = (s.out_mask & bit) != 0 and ((self.power_off | self.dark) & bit) == 0;
            if (want and (s.entered & bit) == 0) {
                sendSurfaceOutput(cl, s.obj_id, o.id, 0);
            } else if (!want and (s.entered & bit) != 0) {
                sendSurfaceOutput(cl, s.obj_id, o.id, 1);
            }
            if (want) now |= bit;
        }
        s.entered = now;
    }

    /// presence_managed: surface `idx` (and its subsurfaces) is shown on
    /// every output, or on none.
    pub fn setShown(self: *NativeWaylandServer, idx: u16, on: bool) void {
        self.setShownDepth(idx, on, 0);
    }

    fn setShownDepth(self: *NativeWaylandServer, idx: u16, on: bool, depth: u8) void {
        if (idx >= self.surfaces.len or depth > 4 or !self.surfaces[idx].used) return;
        const mask: u8 = if (on) 0xff else 0;
        const s = &self.surfaces[idx];
        if (on) {
            if (s.held_frame_cb != 0 and s.client_idx < MAX_CLIENTS and self.clients[s.client_idx].used) {
                sendCallbackDone(&self.clients[s.client_idx], s.held_frame_cb, @truncate(s.commit_count * 16));
                _ = self.clients[s.client_idx].flushTx();
            }
            s.held_frame_cb = 0;
        }
        if (self.surfaces[idx].out_mask != mask or (on and !self.surfaces[idx].entered_output)) {
            self.surfaces[idx].out_mask = mask;
            self.surfaces[idx].entered_output = true;
            self.applyPresence(idx);
        }
        for (&self.subsurfaces) |*ss| {
            if (ss.used and ss.parent_surface_idx == idx and ss.surface_idx != idx) self.setShownDepth(ss.surface_idx, on, depth + 1);
        }
    }

    /// First commit: a layer surface enters its output, a lock surface (and,
    /// unless presence_managed, any surface) every output.
    fn enterOnFirstCommit(self: *NativeWaylandServer, idx: u16) void {
        const s = &self.surfaces[idx];
        s.entered_output = true;
        for (self.layer_surfaces) |ls| {
            if (ls.used and ls.surface_idx == idx) {
                s.out_mask = @as(u8, 1) << @intCast(ls.output_slot);
                return self.applyPresence(idx);
            }
        }
        // A popup shows where its toplevel does.
        if (self.popupOfSurface(idx) != null) if (self.offsetInRoot(idx)) |off| {
            s.out_mask = self.surfaces[off.root].out_mask;
            if (s.out_mask != 0) return self.applyPresence(idx);
        };
        const lock = if (self.lockSurfaceIdx()) |li| li == idx else false;
        if (self.presence_managed and !lock) return;
        s.out_mask = 0xff;
        self.applyPresence(idx);
    }

    /// Plug in an output of `w` x `h` physical px at integer `scale`: a new
    /// wl_output global on every registry. Its slot, or null when full.
    pub fn addOutput(self: *NativeWaylandServer, w: i32, h: i32, scale: i32, label: []const u8) ?usize {
        const slot = for (self.heads[1..], 1..) |hd, i| {
            if (!hd.used) break i;
        } else return null;
        const hd = &self.heads[slot];
        hd.* = .{ .used = true, .name = self.next_output_name, .w = w, .h = h, .scale = @max(scale, 1) };
        self.next_output_name +%= 1;
        hd.label_len = @min(label.len, hd.label_buf.len);
        @memcpy(hd.label_buf[0..hd.label_len], label[0..hd.label_len]);
        for (&self.clients) |*cl| {
            if (!cl.used) continue;
            for (cl.objects) |o| {
                if (o.used and o.kind == .registry) sendRegistryGlobal(cl, o.id, hd.name, "wl_output", 4);
            }
        }
        return slot;
    }

    /// Unplug output `slot` (not the primary): wl_registry.global_remove,
    /// wl_surface.leave for what showed on it, layer surfaces on it closed,
    /// and its objects inert.
    pub fn removeOutput(self: *NativeWaylandServer, slot: usize) bool {
        if (slot == 0 or slot >= MAX_OUTPUTS or !self.heads[slot].used) return false;
        const name = self.heads[slot].name;
        const bit = @as(u8, 1) << @intCast(slot);
        for (&self.clients, 0..) |*cl, ci| {
            if (!cl.used) continue;
            // Leave first, while the client still knows the output (wlroots
            // tears the scene output down before the global).
            for (cl.objects) |o| {
                if (!o.used or o.kind != .output or o.slot_idx != slot) continue;
                for (&self.surfaces) |*s| {
                    if (s.used and s.client_idx == ci and (s.entered & bit) != 0) sendSurfaceOutput(cl, s.obj_id, o.id, 1);
                }
            }
            for (cl.objects) |o| {
                if (!o.used or o.kind != .registry) continue;
                var w: WlWriter = .{};
                w.putU32(name);
                cl.queueTx(w.finish(o.id, 1)); // wl_registry.global_remove
            }
            for (&cl.objects) |*o| {
                if (o.used and o.kind == .output and o.slot_idx == slot) o.slot_idx = OUTPUT_GONE;
            }
        }
        for (&self.surfaces) |*s| s.entered &= ~bit;
        for (&self.layer_surfaces) |*ls| {
            if (!ls.used or ls.output_slot != slot or ls.client_idx >= MAX_CLIENTS) continue;
            const cl = &self.clients[ls.client_idx];
            if (!cl.used) continue;
            var w: WlWriter = .{};
            cl.queueTx(w.finish(ls.obj_id, 1)); // zwlr_layer_surface_v1.closed
            ls.output_slot = 0;
            if (ls.surface_idx < self.surfaces.len) self.surfaces[ls.surface_idx].out_mask = 0;
        }
        self.heads[slot] = .{};
        return true;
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

    /// Surface `idx`'s surfaceView: null when it has no buffer.
    pub fn surfaceViewOf(self: *const NativeWaylandServer, idx: u16) ?WindowView {
        if (idx >= self.surfaces.len or !self.surfaces[idx].used) return null;
        const s = &self.surfaces[idx];
        return surfaceView(s.current, s.buf_w, s.buf_h);
    }

    /// Surface `idx`'s size, logical: its viewport's destination, else its
    /// source box, else its buffer over its scale.
    pub fn surfaceLogicalSize(self: *const NativeWaylandServer, idx: u16) [2]i32 {
        const v = self.surfaceViewOf(idx) orelse return .{ 0, 0 };
        return .{ @intFromFloat(@floor(v.sw)), @intFromFloat(@floor(v.sh)) };
    }

    /// Surface `idx`'s xdg window geometry origin (0,0 when it set none).
    fn geomOrigin(self: *const NativeWaylandServer, idx: u16) [2]i32 {
        if (idx >= self.surfaces.len) return .{ 0, 0 };
        const cur = &self.surfaces[idx].current;
        return if (cur.has_window_geom) .{ cur.window_geom.x, cur.window_geom.y } else .{ 0, 0 };
    }

    /// The popup (index) whose surface is `idx`.
    pub fn popupOfSurface(self: *const NativeWaylandServer, idx: u16) ?usize {
        for (self.popups, 0..) |pp, i| if (pp.used and pp.surface_idx == idx) return i;
        return null;
    }

    fn subsurfaceOf(self: *const NativeWaylandServer, idx: u16) ?usize {
        for (self.subsurfaces, 0..) |ss, i| if (ss.used and ss.surface_idx == idx and ss.parent_surface_idx != idx) return i;
        return null;
    }

    /// Where surface `idx` sits from the top-left of the toplevel surface it
    /// hangs off (through popups and subsurfaces), and that surface: null when
    /// the chain is broken or too deep.
    pub fn offsetInRoot(self: *const NativeWaylandServer, idx: u16) ?struct { root: u16, x: i32, y: i32 } {
        var cur = idx;
        var x: i32 = 0;
        var y: i32 = 0;
        var depth: u8 = 0;
        while (depth < 16) : (depth += 1) {
            if (cur >= self.surfaces.len or !self.surfaces[cur].used) return null;
            if (self.popupOfSurface(cur)) |pi| {
                const pp = &self.popups[pi];
                const own = self.geomOrigin(cur);
                const par = self.geomOrigin(pp.parent_surface_idx);
                x += par[0] + pp.x - own[0];
                y += par[1] + pp.y - own[1];
                if (pp.parent_surface_idx == cur) return null;
                cur = pp.parent_surface_idx;
            } else if (self.subsurfaceOf(cur)) |si| {
                const ss = &self.subsurfaces[si];
                x += ss.x;
                y += ss.y;
                cur = ss.parent_surface_idx;
            } else return .{ .root = cur, .x = x, .y = y };
        }
        return null;
    }

    /// Everything drawn with toplevel surface `root` besides itself, in draw
    /// order, into `out`: its subsurfaces (and theirs), then its popups, each
    /// followed by its subsurfaces. Only surfaces with a buffer, and popups
    /// once configured.
    pub fn surfaceTree(self: *const NativeWaylandServer, root: u16, out: []TreeSurface) usize {
        var n: usize = 0;
        n = self.appendSubsurfaces(root, root, false, 0, out, n, 0, .below);
        for (out[0..n]) |*t| t.below = true;
        n = self.appendSubsurfaces(root, root, false, 0, out, n, 0, .above);
        // Popups in nesting order: a child popup after its parent.
        var depth: u8 = 0;
        while (depth < 8) : (depth += 1) {
            for (self.popups, 0..) |pp, pi| {
                if (!pp.used or !pp.configured) continue;
                const off = self.offsetInRoot(pp.surface_idx) orelse continue;
                if (off.root != root or self.popupDepth(pp.surface_idx) != depth + 1) continue;
                if (n >= out.len) return n;
                const sz = self.surfaceLogicalSize(pp.surface_idx);
                if (sz[0] <= 0 or sz[1] <= 0) continue;
                const uv = self.surfaceViewOf(pp.surface_idx).?.uv();
                // Subsurfaces placed below the popup go under it.
                n = self.appendSubsurfaces(pp.surface_idx, root, true, @intCast(pi), out, n, 0, .below);
                if (n >= out.len) return n;
                out[n] = .{ .surface_idx = pp.surface_idx, .x = off.x, .y = off.y, .w = sz[0], .h = sz[1], .popup = true, .popup_idx = @intCast(pi), .uv = uv };
                n += 1;
                n = self.appendSubsurfaces(pp.surface_idx, root, true, @intCast(pi), out, n, 0, .above);
            }
        }
        return n;
    }

    fn popupDepth(self: *const NativeWaylandServer, idx: u16) u8 {
        var cur = idx;
        var d: u8 = 0;
        while (d < 16) {
            const pi = self.popupOfSurface(cur) orelse return d;
            d += 1;
            cur = self.popups[pi].parent_surface_idx;
        }
        return d;
    }

    /// wl_subsurface.place_above / place_below: move `ss` next to `sibling`
    /// (another subsurface of its parent, or the parent itself). False when
    /// `sibling` is neither, a protocol error.
    fn restack(self: *NativeWaylandServer, ss: *Subsurface, sibling: u16, above: bool) bool {
        if (ss.surface_idx == INERT_SURFACE) return true;
        if (sibling == ss.surface_idx) return false;
        const ref: ?i32 = if (sibling == ss.parent_surface_idx) null else for (&self.subsurfaces) |*o| {
            if (o.used and o.surface_idx == sibling and o.parent_surface_idx == ss.parent_surface_idx) break o.z_order;
        } else return false;
        // Open a gap on ref's side of the parent, moving the others away from it.
        const over = if (ref) |z| z >= 0 else above;
        const place: i32 = if (over)
            (if (ref) |z| (if (above) z + 1 else z) else 0)
        else
            (if (ref) |z| (if (above) z else z - 1) else -1);
        for (&self.subsurfaces) |*o| {
            if (!o.used or o == ss or o.parent_surface_idx != ss.parent_surface_idx) continue;
            if (over) {
                if (o.z_order >= place) o.z_order += 1;
            } else if (o.z_order <= place) o.z_order -= 1;
        }
        ss.z_order = place;
        return true;
    }

    /// `parent`'s subsurfaces on one side of it, bottom to top, each between
    /// its own (theirs below it, then itself, then theirs above).
    fn appendSubsurfaces(self: *const NativeWaylandServer, parent: u16, root: u16, popup: bool, popup_idx: u16, out: []TreeSurface, n_in: usize, depth: u8, side: enum { below, above }) usize {
        var n = n_in;
        if (depth > 4) return n;
        var order: [MAX_SUBSURFACES]u16 = undefined;
        var len: usize = 0;
        for (self.subsurfaces, 0..) |ss, i| {
            if (!ss.used or ss.parent_surface_idx != parent or ss.surface_idx == parent) continue;
            if ((ss.z_order < 0) != (side == .below)) continue;
            var at = len;
            while (at > 0 and self.subsurfaces[order[at - 1]].z_order > ss.z_order) : (at -= 1) order[at] = order[at - 1];
            order[at] = @intCast(i);
            len += 1;
        }
        for (order[0..len]) |i| {
            const ss = self.subsurfaces[i];
            n = self.appendSubsurfaces(ss.surface_idx, root, popup, popup_idx, out, n, depth + 1, .below);
            if (n >= out.len) return n;
            const off = self.offsetInRoot(ss.surface_idx) orelse continue;
            if (off.root != root) continue;
            const sz = self.surfaceLogicalSize(ss.surface_idx);
            if (sz[0] > 0 and sz[1] > 0) {
                const uv = self.surfaceViewOf(ss.surface_idx).?.uv();
                out[n] = .{ .surface_idx = ss.surface_idx, .x = off.x, .y = off.y, .w = sz[0], .h = sz[1], .popup = popup, .popup_idx = popup_idx, .uv = uv };
                n += 1;
            }
            n = self.appendSubsurfaces(ss.surface_idx, root, popup, popup_idx, out, n, depth + 1, .above);
        }
        return n;
    }

    /// The box popup `pp` is constrained to, relative to its parent's geometry.
    fn popupBounds(self: *NativeWaylandServer, pp: *const XdgPopup) ?PopupBox {
        const off = self.offsetInRoot(pp.parent_surface_idx) orelse return null;
        const rb = self.popup_bounds.call(off.root) orelse return null;
        const g = self.geomOrigin(pp.parent_surface_idx);
        return .{ .x = rb.x - off.x - g[0], .y = rb.y - off.y - g[1], .w = rb.w, .h = rb.h };
    }

    /// Place reactive popups again whose parent moved or resized (their
    /// bounds changed), parents first, and configure them.
    pub fn replaceReactivePopups(self: *NativeWaylandServer) void {
        var d: u8 = 1;
        while (d <= 16) : (d += 1) {
            for (&self.popups) |*pp| {
                if (!pp.used or !pp.configured or !pp.positioner.reactive) continue;
                if (self.popupDepth(pp.surface_idx) != d) continue;
                const nb = self.popupBounds(pp);
                if (std.meta.eql(nb, pp.placed_bounds)) continue;
                const cl = &self.clients[pp.client_idx];
                if (!cl.used) continue;
                self.placePopupSlot(pp, pp.positioner);
                self.sendPopupConfigure(cl, pp);
                _ = cl.flushTx();
            }
        }
    }

    /// Place popup `pp` by positioner `ps` against the compositor's bounds.
    fn placePopupSlot(self: *NativeWaylandServer, pp: *XdgPopup, ps: XdgPositioner) void {
        const bounds = self.popupBounds(pp);
        pp.positioner = ps;
        pp.placed_bounds = bounds;
        const b = placePopup(ps, bounds);
        pp.x = b.x;
        pp.y = b.y;
        pp.width = b.w;
        pp.height = b.h;
        self.popup_gen +%= 1;
    }

    /// Nearest live, undismissed grabbing popup at or above `start_surface_idx`.
    fn parentGrabbingPopup(self: *const NativeWaylandServer, start_surface_idx: u16) ?SurfaceHandle {
        var cur = start_surface_idx;
        var depth: u8 = 0;
        while (depth < 16) : (depth += 1) {
            const pi = self.popupOfSurface(cur) orelse return null;
            const o = self.popups[pi];
            if (o.grabbed and !o.done_sent) {
                if (self.surfaceHandle(o.surface_idx)) |h| return h;
            }
            cur = o.parent_surface_idx;
        }
        return null;
    }

    /// Popup `pp`'s grab is over (dismissed or destroyed): the grab it was
    /// nested in, if any, holds the keyboard again.
    fn popupLetsGo(self: *NativeWaylandServer, pp: XdgPopup) void {
        if (!pp.grabbed) return;
        const h = self.surfaceHandle(pp.surface_idx) orelse return;
        if (self.seat.popup != SurfaceHandle.bits(h)) return;
        self.claimKeyboard(.popup, self.parentGrabbingPopup(pp.parent_surface_idx));
    }

    /// xdg_popup.grab: the popup takes the keyboard from its client's surface.
    fn popupGrab(self: *NativeWaylandServer, ci: usize, pp: *XdgPopup) void {
        pp.grabbed = true;
        if (self.keyboardClient() == ci) self.claimKeyboard(.popup, self.surfaceHandle(pp.surface_idx));
    }

    /// The topmost grabbing popup, if any.
    pub fn grabbedPopup(self: *const NativeWaylandServer) ?usize {
        var best: ?usize = null;
        var best_d: u8 = 0;
        for (self.popups, 0..) |pp, i| {
            if (!pp.used or !pp.grabbed or pp.done_sent) continue;
            const d = self.popupDepth(pp.surface_idx);
            if (best == null or d > best_d) {
                best = i;
                best_d = d;
            }
        }
        return best;
    }

    /// Dismiss every popup of client `ci`, the most nested first.
    pub fn dismissPopups(self: *NativeWaylandServer, ci: usize) void {
        var d: u8 = 16;
        while (d > 0) : (d -= 1) {
            for (self.popups, 0..) |pp, i| {
                if (pp.used and pp.client_idx == ci and self.popupDepth(pp.surface_idx) == d) self.sendPopupDone(i);
            }
        }
    }

    /// The surface a popup chain hangs from (the surface itself when not a popup).
    pub fn popupRoot(self: *const NativeWaylandServer, idx: u16) u16 {
        var cur = idx;
        var d: u8 = 0;
        while (d < 16) : (d += 1) {
            const pi = self.popupOfSurface(cur) orelse return cur;
            cur = self.popups[pi].parent_surface_idx;
        }
        return cur;
    }

    /// Dismiss every popup hanging from surface `root` (an unmapped window), the most nested first.
    pub fn dismissPopupsOf(self: *NativeWaylandServer, root: u16) void {
        var d: u8 = 16;
        while (d > 0) : (d -= 1) {
            for (self.popups, 0..) |pp, i| {
                if (pp.used and self.popupDepth(pp.surface_idx) == d and self.popupRoot(pp.surface_idx) == root) self.sendPopupDone(i);
            }
        }
    }

    pub fn sendPopupDone(self: *NativeWaylandServer, popup_idx: usize) void {
        if (popup_idx >= MAX_POPUPS or !self.popups[popup_idx].used) return;
        const pp = &self.popups[popup_idx];
        const cl = &self.clients[pp.client_idx];
        if (!cl.used or pp.done_sent) return;
        pp.done_sent = true;
        var w: WlWriter = .{};
        cl.queueTx(w.finish(pp.popup_id, 1)); // xdg_popup.popup_done = opcode 1
        _ = cl.flushTx();
        self.popupLetsGo(pp.*);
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

    /// Who has the keyboard, as j313_sched's focus_map names it: 0 for nobody.
    pub fn focusedClientPid(self: *const NativeWaylandServer) u32 {
        return self.clients[self.keyboardClient() orelse return 0].pid;
    }

    /// wl_keyboard.enter and the modifiers that must follow it. A client
    /// without a keyboard hears them when it makes one (get_keyboard).
    fn emitKeyboardEnterObj(self: *NativeWaylandServer, cl: *Client, kbd_id: u32, surface_obj_id: u32) void {
        var w: WlWriter = .{};
        w.putU32(self.nextSerial());
        w.putU32(surface_obj_id);
        w.putU32Array(&.{});
        cl.queueTx(w.finish(kbd_id, 1)); // wl_keyboard.enter = opcode 1
        var mw: WlWriter = .{};
        mw.putU32(self.nextSerial());
        mw.putU32(self.mods_depressed);
        mw.putU32(0);
        mw.putU32(self.mods_locked);
        mw.putU32(0);
        cl.queueTx(mw.finish(kbd_id, 4)); // wl_keyboard.modifiers = opcode 4
    }

    fn emitKeyboardEnter(self: *NativeWaylandServer, ci: usize, surface_obj_id: u32) void {
        const cl = &self.clients[ci];
        var any = false;
        for (cl.objects) |o| {
            if (!o.used or o.kind != .keyboard) continue;
            var w: WlWriter = .{};
            w.putU32(self.nextSerial());
            w.putU32(surface_obj_id);
            w.putU32Array(&.{});
            cl.queueTx(w.finish(o.id, 1)); // wl_keyboard.enter = opcode 1
            any = true;
        }
        if (any) self.sendKeyboardModifiers(ci, self.mods_depressed, 0, self.mods_locked, 0);
    }

    fn emitKeyboardLeave(self: *NativeWaylandServer, ci: usize, surface_obj_id: u32) void {
        const cl = &self.clients[ci];
        var any = false;
        for (cl.objects) |o| {
            if (!o.used or o.kind != .keyboard) continue;
            var w: WlWriter = .{};
            w.putU32(self.nextSerial());
            w.putU32(surface_obj_id);
            cl.queueTx(w.finish(o.id, 2)); // wl_keyboard.leave = opcode 2
            any = true;
        }
        if (any) _ = cl.flushTx();
    }

    pub fn sendKeyboardKey(self: *NativeWaylandServer, ci: usize, time_ms: u32, key: u32, pressed: bool) void {
        if (ci >= MAX_CLIENTS or !self.clients[ci].used) return;
        self.ensureKeymap(ci, -1);
        self.emitKeyboardKey(ci, time_ms, key, pressed);
    }

    pub fn sendKeyboardModifiers(self: *NativeWaylandServer, ci: usize, depressed: u32, latched: u32, locked: u32, group: u32) void {
        if (ci >= MAX_CLIENTS or !self.clients[ci].used) return;
        self.ensureKeymap(ci, -1);
        self.emitKeyboardModifiers(ci, depressed, latched, locked, group);
    }

    /// Active cursor visual mode for the pointer's client.
    pub const CursorMode = enum(u8) { shape, surface, hidden };

    /// Resolved cursor representation for compositing.
    pub const ActiveCursor = union(enum) {
        hidden,
        shape: u32,
        surface: struct {
            surface_idx: u16,
            hotspot_x: i32,
            hotspot_y: i32,
            logical_w: f32,
            logical_h: f32,
            /// The part of its buffer it shows (surfaceView).
            uv: [4]f32 = .{ 0, 0, 1, 1 },
            commit_count: u64,
        },
    };

    /// Client `ci` hid the pointer (wl_pointer.set_cursor with no surface).
    pub fn cursorHiddenBy(self: *const NativeWaylandServer, ci: ?usize) bool {
        const c = ci orelse return false;
        return self.cursor_none_client != null and self.cursor_none_client.? == c;
    }

    /// Resolve how the cursor should be drawn while client `ci` has pointer focus.
    pub fn activeCursor(self: *const NativeWaylandServer, ci: ?usize) ActiveCursor {
        const c = ci orelse return .{ .shape = 1 };
        if (self.cursorHiddenBy(c)) return .hidden;
        if (self.cursor_mode == .surface and self.cursor_surface_client != null and self.cursor_surface_client.? == c) {
            if (self.cursor_surface_idx) |sidx| {
                if (self.surfaceViewOf(sidx)) |v| {
                    return .{ .surface = .{
                        .surface_idx = sidx,
                        .hotspot_x = self.cursor_hotspot_x,
                        .hotspot_y = self.cursor_hotspot_y,
                        .logical_w = v.sw,
                        .logical_h = v.sh,
                        .uv = v.uv(),
                        .commit_count = self.surfaces[sidx].commit_count,
                    } };
                }
            }
        }
        if (self.cursor_shape_client != null and self.cursor_shape_client.? == c) {
            return .{ .shape = self.cursor_shape };
        }
        return .{ .shape = 1 };
    }

    pub fn pointerClient(self: *const NativeWaylandServer) ?usize {
        const s = self.surface(self.pointer_focus) orelse return null;
        return s.client_idx;
    }

    /// The pointer is over `h` now, at surface-local (sx, sy): a leave to
    /// where it was, if that is alive, and an enter.
    pub fn movePointerFocus(self: *NativeWaylandServer, h: ?SurfaceHandle, sx: f32, sy: f32) void {
        if (SurfaceHandle.eql(h, self.pointer_focus)) return;
        // A surface the client destroyed (a closed menu under the pointer)
        // gets no leave: naming a dead object is fatal to the client.
        if (self.surface(self.pointer_focus)) |s| self.emitPointerLeave(s.client_idx, s.obj_id);
        self.pointer_focus = h;
        if (self.surface(h)) |s| self.emitPointerEnter(s.client_idx, s.obj_id, sx, sy);
    }

    fn emitPointerEnter(self: *NativeWaylandServer, ci: usize, surface_obj_id: u32, sx: f32, sy: f32) void {
        const cl = &self.clients[ci];
        const ptr_id = cl.findFirstObjOfKind(.pointer) orelse return;
        // A client sets its cursor anew on every enter (wl_pointer.enter).
        if (self.cursorHiddenBy(ci)) self.cursor_none_client = null;
        if (self.cursor_surface_client == null or self.cursor_surface_client.? != ci) {
            self.cursor_mode = .shape;
            self.cursor_surface_idx = null;
            self.cursor_surface_client = null;
        }
        if (self.cursor_shape_client == null or self.cursor_shape_client.? != ci) {
            self.cursor_shape = 1;
            self.cursor_shape_client = null;
        }
        var w: WlWriter = .{};
        w.putU32(self.nextSerial());
        w.putU32(surface_obj_id);
        w.putFixed(sx);
        w.putFixed(sy);
        cl.queueTx(w.finish(ptr_id, 0)); // wl_pointer.enter = opcode 0
        self.sendPointerFrame(ci);
    }

    fn emitPointerLeave(self: *NativeWaylandServer, ci: usize, surface_obj_id: u32) void {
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

    /// Emit one atomic wl_pointer scroll frame (v5..v9): axis_source, optional
    /// axis_relative_direction (v9), axis_value120 (v8+) / axis_discrete (v5..v7)
    /// for wheel sources, vertical/horizontal axis deltas, and a single frame event.
    pub fn sendPointerAxisBundle(
        self: *NativeWaylandServer,
        ci: usize,
        time_ms: u32,
        source: u32,
        natural: bool,
        dx: f32,
        dy: f32,
        v120_x: i32,
        v120_y: i32,
    ) void {
        if (ci >= MAX_CLIENTS or !self.clients[ci].used) return;
        if (dx == 0 and dy == 0 and v120_x == 0 and v120_y == 0) return;
        const cl = &self.clients[ci];
        const ptr = for (cl.objects) |o| {
            if (o.used and o.kind == .pointer) break o;
        } else return;

        if (ptr.version >= 5) {
            var sw: WlWriter = .{};
            sw.putU32(source);
            cl.queueTx(sw.finish(ptr.id, 6)); // wl_pointer.axis_source = opcode 6
        }
        const rel_dir: u32 = if (natural) 1 else 0; // 0=identical, 1=inverted
        if (dy != 0 or v120_y != 0) {
            if (ptr.version >= 9) {
                var dw: WlWriter = .{};
                dw.putU32(0); // vertical
                dw.putU32(rel_dir);
                cl.queueTx(dw.finish(ptr.id, 10)); // wl_pointer.axis_relative_direction
            }
            if (source == 0 and v120_y != 0) {
                if (ptr.version >= 8) {
                    var vw: WlWriter = .{};
                    vw.putU32(0);
                    vw.putI32(v120_y);
                    cl.queueTx(vw.finish(ptr.id, 9)); // wl_pointer.axis_value120
                } else if (ptr.version >= 5) {
                    const disc = @divTrunc(v120_y, 120);
                    if (disc != 0) {
                        var dw: WlWriter = .{};
                        dw.putU32(0);
                        dw.putI32(disc);
                        cl.queueTx(dw.finish(ptr.id, 8)); // wl_pointer.axis_discrete
                    }
                }
            }
            var aw: WlWriter = .{};
            aw.putU32(time_ms);
            aw.putU32(0); // vertical
            aw.putFixed(dy);
            cl.queueTx(aw.finish(ptr.id, 4)); // wl_pointer.axis
        }
        if (dx != 0 or v120_x != 0) {
            if (ptr.version >= 9) {
                var dw: WlWriter = .{};
                dw.putU32(1); // horizontal
                dw.putU32(rel_dir);
                cl.queueTx(dw.finish(ptr.id, 10)); // wl_pointer.axis_relative_direction
            }
            if (source == 0 and v120_x != 0) {
                if (ptr.version >= 8) {
                    var vw: WlWriter = .{};
                    vw.putU32(1);
                    vw.putI32(v120_x);
                    cl.queueTx(vw.finish(ptr.id, 9)); // wl_pointer.axis_value120
                } else if (ptr.version >= 5) {
                    const disc = @divTrunc(v120_x, 120);
                    if (disc != 0) {
                        var dw: WlWriter = .{};
                        dw.putU32(1);
                        dw.putI32(disc);
                        cl.queueTx(dw.finish(ptr.id, 8)); // wl_pointer.axis_discrete
                    }
                }
            }
            var aw: WlWriter = .{};
            aw.putU32(time_ms);
            aw.putU32(1); // horizontal
            aw.putFixed(dx);
            cl.queueTx(aw.finish(ptr.id, 4)); // wl_pointer.axis
        }
        self.sendPointerFrame(ci);
    }

    /// Emit one atomic wl_pointer scroll-stop frame (v5+): axis_source + axis_stop(V/H) + frame.
    /// Signals finger lift so Chromium/GTK/Firefox/kaj can trigger kinetic fling or snap-back.
    pub fn sendPointerAxisStopBundle(
        self: *NativeWaylandServer,
        ci: usize,
        time_ms: u32,
        source: u32,
        vertical: bool,
        horizontal: bool,
    ) void {
        if (ci >= MAX_CLIENTS or !self.clients[ci].used) return;
        if (!vertical and !horizontal) return;
        const cl = &self.clients[ci];
        const ptr = for (cl.objects) |o| {
            if (o.used and o.kind == .pointer) break o;
        } else return;
        if (ptr.version < 5) return;

        var sw: WlWriter = .{};
        sw.putU32(source);
        cl.queueTx(sw.finish(ptr.id, 6)); // wl_pointer.axis_source
        if (vertical) {
            var w: WlWriter = .{};
            w.putU32(time_ms);
            w.putU32(0); // vertical
            cl.queueTx(w.finish(ptr.id, 7)); // wl_pointer.axis_stop
        }
        if (horizontal) {
            var w: WlWriter = .{};
            w.putU32(time_ms);
            w.putU32(1); // horizontal
            cl.queueTx(w.finish(ptr.id, 7)); // wl_pointer.axis_stop
        }
        self.sendPointerFrame(ci);
    }

    pub fn sendPointerFrame(self: *NativeWaylandServer, ci: usize) void {
        if (ci >= MAX_CLIENTS or !self.clients[ci].used) return;
        const cl = &self.clients[ci];
        for (cl.objects) |o| if (o.used and o.kind == .pointer) {
            // wl_pointer.frame = opcode 5, since v5 (an older client has no listener for it).
            if (o.version >= 5) {
                var w: WlWriter = .{};
                cl.queueTx(w.finish(o.id, 5));
            }
            break;
        };
        _ = cl.flushTx();
    }

    /// Broadcast the active clipboard `DataSource` to a client's `wl_data_device`.
    pub fn sendSelectionToClient(self: *NativeWaylandServer, ci: usize) void {
        if (ci >= MAX_CLIENTS or !self.clients[ci].used) return;
        const cl = &self.clients[ci];
        const dd_id = cl.findFirstObjOfKind(.data_device) orelse return;
        self.sendOffer(ci, dd_id, .core, .clipboard, 5);
        _ = cl.flushTx();
    }

    // ---- Daily-driver protocol state (selections, sync, presentation, idle, lock, activation) ----

    fn selectionPtr(self: *NativeWaylandServer, which: Selection) *?u16 {
        return switch (which) {
            .clipboard => &self.selection_source_idx,
            .primary => &self.primary_source_idx,
        };
    }

    /// Point `which` at source `src_idx` (null clears it), cancel the source it
    /// replaces, and tell every device of every family.
    pub fn setSelection(self: *NativeWaylandServer, which: Selection, src_idx: ?u16) void {
        const slot = self.selectionPtr(which);
        if (slot.*) |old| {
            if (src_idx == null or old != src_idx.?) self.sendSourceCancelled(old);
        }
        slot.* = src_idx;
        self.broadcastSelection(which);
    }

    fn sendSourceCancelled(self: *NativeWaylandServer, idx: u16) void {
        if (idx >= self.data_sources.len or !self.data_sources[idx].used) return;
        const src = &self.data_sources[idx];
        const owner = &self.clients[src.client_idx];
        if (!owner.used) return;
        var w: WlWriter = .{};
        owner.queueTx(w.finish(src.obj_id, src.family.cancelledOpcode()));
        _ = owner.flushTx();
    }

    /// A destroyed source leaves every selection it held empty.
    fn forgetSource(self: *NativeWaylandServer, idx: u16) void {
        inline for (.{ Selection.clipboard, Selection.primary }) |which| {
            if (self.selectionPtr(which).* == idx) {
                self.selectionPtr(which).* = null;
                self.broadcastSelection(which);
            }
        }
    }

    fn broadcastSelection(self: *NativeWaylandServer, which: Selection) void {
        for (&self.clients, 0..) |*cl, ci| {
            if (!cl.used) continue;
            var i: usize = 0;
            while (i < MAX_OBJECTS) : (i += 1) {
                const o = cl.objects[i];
                if (!o.used) continue;
                switch (o.kind) {
                    .data_device => if (which == .clipboard) self.sendOffer(ci, o.id, .core, which, 5),
                    .primary_selection_device => if (which == .primary) self.sendOffer(ci, o.id, .primary, which, 1),
                    .data_control_device => {
                        if (which == .clipboard) self.sendOffer(ci, o.id, .wlr_control, which, 1);
                        if (which == .primary and o.version >= 2) self.sendOffer(ci, o.id, .wlr_control, which, 3);
                    },
                    .ext_data_control_device => self.sendOffer(ci, o.id, .ext_control, which, if (which == .clipboard) 1 else 3),
                    else => {},
                }
            }
            _ = cl.flushTx();
        }
    }

    /// Offer selection `which` on device `dev_id` (a new offer of `family`,
    /// its mime types, then the device's selection event `sel_opcode`).
    /// Every device's selection event ends the life of the offer it last got
    /// for that selection (wl_data_device.selection, the data-control
    /// selection events), so this always sends one: with an offer when the
    /// selection has a source and an offer fits, a null offer otherwise. A
    /// fresh device that got nothing would wait forever (wl-paste hung so).
    fn sendOffer(self: *NativeWaylandServer, ci: usize, dev_id: u32, family: SelectionFamily, which: Selection, sel_opcode: u16) void {
        const cl = &self.clients[ci];
        self.retireOffers(ci, dev_id, which);
        const src_idx = self.selectionPtr(which).*;
        const src: ?*DataSource = if (src_idx) |si| (if (self.data_sources[si].used) &self.data_sources[si] else null) else null;
        if (src == null) return sendNullSelection(cl, dev_id, sel_opcode);
        const offer_id = cl.allocServerId();
        var offer_slot: ?u16 = null;
        for (&self.data_offers, 0..) |*do, oi| {
            if (!do.used) {
                do.* = .{ .used = true, .client_idx = @intCast(ci), .obj_id = offer_id, .source_idx = src_idx.?, .family = family, .dev_id = dev_id, .which = which };
                offer_slot = @intCast(oi);
                break;
            }
        }
        const os = offer_slot orelse return sendNullSelection(cl, dev_id, sel_opcode);
        const dev_ver = if (cl.findObj(dev_id)) |o| o.version else 1; // an offer speaks its device's version
        if (!cl.addObj(offer_id, family.offerKind(), dev_ver, os)) {
            self.data_offers[os] = .{};
            return sendNullSelection(cl, dev_id, sel_opcode);
        }
        var dw: WlWriter = .{};
        dw.putU32(offer_id);
        cl.queueTx(dw.finish(dev_id, 0)); // data_offer(new id) is opcode 0 in every family
        for (0..src.?.mime_count) |mi| {
            var ow: WlWriter = .{};
            ow.putString(src.?.mimeAt(mi));
            cl.queueTx(ow.finish(offer_id, 0)); // offer(mime)
        }
        var sw: WlWriter = .{};
        sw.putU32(offer_id);
        cl.queueTx(sw.finish(dev_id, sel_opcode));
    }

    fn sendNullSelection(cl: *Client, dev_id: u32, sel_opcode: u16) void {
        var nw: WlWriter = .{};
        nw.putU32(0); // null offer clears the selection
        cl.queueTx(nw.finish(dev_id, sel_opcode));
    }

    /// Free the table slot of the offer device `dev_id` last got for `which`.
    /// The client's object stays (the client destroys it) but goes inert, so
    /// a client that never destroys superseded offers cannot fill the table.
    fn retireOffers(self: *NativeWaylandServer, ci: usize, dev_id: u32, which: Selection) void {
        const cl = &self.clients[ci];
        for (&self.data_offers) |*do| if (do.used and do.client_idx == ci and do.dev_id == dev_id and do.which == which) {
            if (cl.findObj(do.obj_id)) |o| o.slot_idx = inert_slot;
            do.* = .{};
        };
    }

    /// A request on a retired offer: receive's fd is closed (so later fds stay
    /// matched to their requests), destroy frees the id, the rest do nothing.
    fn inertOfferRequest(cl: *Client, obj_id: u32, receive: bool, destroy: bool) void {
        if (receive) if (cl.takeRxFd()) |fd| {
            _ = linux.close(fd);
        };
        if (destroy) destroyObj(cl, obj_id);
    }

    /// A screencopy frame waits for the compositor's pixels.
    pub fn screencopyPending(self: *const NativeWaylandServer) bool {
        for (&self.screencopy_frames) |*sf| if (sf.used and sf.copy_pending) return true;
        return false;
    }

    /// Answer every frame waiting in copy(): fill its wl_shm buffer from `px`
    /// (the output's composed pixels, 0xAARRGGBB rows `w` wide and `h` tall,
    /// top row first) and send flags + ready; a frame whose buffer is not a
    /// wl_shm buffer of the advertised size and format, or with no pixels to
    /// give (null), gets failed.
    pub fn completeScreencopy(self: *NativeWaylandServer, px: ?[]const u32, w: u32, h: u32, ts_ns: u64) void {
        for (&self.screencopy_frames) |*sf| {
            if (!sf.used or !sf.copy_pending) continue;
            sf.copy_pending = false;
            const cl = &self.clients[sf.client_idx];
            if (!cl.used) {
                sf.* = .{};
                continue;
            }
            const filled = if (px) |p| self.fillScreencopy(sf, p, w, h) else false;
            if (filled) {
                var fw: WlWriter = .{};
                fw.putU32(0); // flags: not y-inverted
                cl.queueTx(fw.finish(sf.obj_id, 1));
                const secs = ts_ns / std.time.ns_per_s;
                var rw: WlWriter = .{};
                rw.putU32(@truncate(secs >> 32));
                rw.putU32(@truncate(secs));
                rw.putU32(@intCast(ts_ns % std.time.ns_per_s));
                cl.queueTx(rw.finish(sf.obj_id, 2)); // ready
                sf.ready_sent = true;
            } else {
                var fw: WlWriter = .{};
                cl.queueTx(fw.finish(sf.obj_id, 3)); // failed
                sf.failed_sent = true;
            }
            _ = cl.flushTx();
        }
    }

    fn fillScreencopy(self: *NativeWaylandServer, sf: *const ScreencopyFrame, px: []const u32, w: u32, h: u32) bool {
        if (px.len < @as(usize, w) * h) return false;
        const cl = &self.clients[sf.client_idx];
        const o = cl.findObj(sf.copied_buffer_id) orelse return false;
        if (o.kind != .buffer or o.slot_idx >= self.buffers.len) return false;
        const b = &self.buffers[o.slot_idx];
        if (!b.used or b.kind != .shm or b.width != sf.width or b.height != sf.height) return false;
        if (b.format != 0 and b.format != 1) return false; // ARGB8888 / XRGB8888
        if (b.stride < b.width * 4 or b.pool_idx >= self.pools.len) return false;
        const pool = &self.pools[b.pool_idx];
        if (!pool.used or pool.fd < 0) return false;
        const bw: usize = @intCast(b.width);
        const bh: usize = @intCast(b.height);
        const stride: usize = @intCast(b.stride);
        if (b.offset + stride * (bh - 1) + bw * 4 > pool.size) return false;
        // A pool shorter than it claims would SIGBUS on the write.
        const end = linux.lseek(pool.fd, 0, linux.SEEK.END);
        if (linux.errno(end) != .SUCCESS or end < pool.size) return false;
        const rc = linux.mmap(null, pool.size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, pool.fd, 0);
        if (linux.errno(rc) != .SUCCESS) return false;
        const base: [*]align(std.heap.page_size_min) u8 = @ptrFromInt(rc);
        defer _ = linux.munmap(base, pool.size);
        for (0..bh) |y| {
            const row = base + b.offset + y * stride;
            const sy = @as(i64, sf.y) + @as(i64, @intCast(y));
            for (0..bw) |x| {
                const sx = @as(i64, sf.x) + @as(i64, @intCast(x));
                const inside = sy >= 0 and sy < h and sx >= 0 and sx < w;
                const v: u32 = if (inside) px[@as(usize, @intCast(sy)) * w + @as(usize, @intCast(sx))] else 0;
                std.mem.writeInt(u32, row[x * 4 ..][0..4], v | 0xff000000, .little);
            }
        }
        return true;
    }

    /// offer.receive(mime, fd): the source's owner gets send(mime, fd).
    fn forwardReceive(self: *NativeWaylandServer, offer_idx: u16, mime: []const u8, fd: i32) void {
        const do = &self.data_offers[offer_idx];
        if (do.source_idx >= self.data_sources.len or !self.data_sources[do.source_idx].used) return;
        const src = &self.data_sources[do.source_idx];
        const owner = &self.clients[src.client_idx];
        if (!owner.used) return;
        var sw: WlWriter = .{};
        sw.putString(mime);
        _ = owner.sendEventWithFd(sw.finish(src.obj_id, src.family.sendOpcode()), fd);
    }

    fn createSource(self: *NativeWaylandServer, cl: *Client, ci: usize, id: u32, version: u32, family: SelectionFamily) void {
        for (&self.data_sources, 0..) |*ds, dsi| {
            if (!ds.used) {
                ds.* = .{ .used = true, .client_idx = @intCast(ci), .obj_id = id, .family = family };
                _ = cl.addObj(id, family.sourceKind(), version, @intCast(dsi));
                return;
            }
        }
    }

    fn sourceFromId(cl: *Client, id: u32) ?u16 {
        if (id == 0) return null;
        const o = cl.findObj(id) orelse return null;
        return switch (o.kind) {
            .data_source, .primary_selection_source, .data_control_source, .ext_data_control_source => o.slot_idx,
            else => null,
        };
    }

    /// The server cannot hold what the client asked for: wl_display.error
    /// no_memory, then the client is dropped (libwayland's wl_client_post_no_memory).
    fn noMemory(cl: *Client, msg: []const u8) void {
        postError(cl, 1, 2, msg);
        cl.doomed = true;
    }

    const Share = enum { surface, toplevel };

    /// Client CI may not take another KIND slot: none is free, or it holds
    /// a quarter of them and only the reserve is left. One client opening
    /// windows without end then cannot keep every other client from mapping one.
    fn overShare(self: *const NativeWaylandServer, ci: usize, kind: Share) bool {
        var held: usize = 0;
        var used: usize = 0;
        const total: usize, const reserve: usize = switch (kind) {
            .surface => blk: {
                for (self.surfaces) |s| if (s.used) {
                    used += 1;
                    held += @intFromBool(s.client_idx == ci);
                };
                break :blk .{ self.surfaces.len, 16 };
            },
            .toplevel => blk: {
                for (self.toplevels) |t| if (t.used) {
                    used += 1;
                    held += @intFromBool(t.client_idx == ci);
                };
                break :blk .{ self.toplevels.len, 8 };
            },
        };
        if (used >= total) return true;
        return total - used <= reserve and held >= total / 4;
    }

    /// Send `wl_display.error` (the client is expected to disconnect).
    pub fn postError(cl: *Client, obj_id: u32, code: u32, msg: []const u8) void {
        var w: WlWriter = .{};
        w.putU32(obj_id);
        w.putU32(code);
        w.putString(msg);
        cl.queueTx(w.finish(1, 0));
    }

    fn syncSurfaceFor(self: *NativeWaylandServer, surface_idx: u16) ?*SyncSurface {
        for (&self.sync_surfaces) |*ss| if (ss.used and ss.surface_idx == surface_idx) return ss;
        return null;
    }

    fn signalRelease(self: *NativeWaylandServer, sp: SyncPoint) void {
        if (sp.timeline_idx >= self.sync_timelines.len or !self.sync_timelines[sp.timeline_idx].used) return;
        if (self.syncobj_ops.signal) |f| f(self.syncobj_ops.ctx, self.sync_timelines[sp.timeline_idx].handle, sp.point);
    }

    /// Has acquire point `sp` signalled? (A destroyed timeline: yes, nothing to wait for.)
    fn acquireReady(self: *NativeWaylandServer, sp: SyncPoint) bool {
        if (sp.timeline_idx >= self.sync_timelines.len or !self.sync_timelines[sp.timeline_idx].used) return true;
        const f = self.syncobj_ops.ready orelse return true;
        return f(self.syncobj_ops.ctx, self.sync_timelines[sp.timeline_idx].handle, sp.point);
    }

    fn unwatchHeld(self: *NativeWaylandServer, h: *const HeldCommit) void {
        if (h.watch_fd < 0) return;
        if (self.syncobj_ops.unwatch) |f| f(self.syncobj_ops.ctx, h.watch_fd);
    }

    /// Drop a held commit that will never be shown (superseded, or its surface
    /// gone): its buffer is released at once.
    fn dropHeld(self: *NativeWaylandServer, ss: *SyncSurface) void {
        const h = ss.held_commit orelse return;
        ss.held_commit = null;
        self.unwatchHeld(&h);
        self.signalRelease(h.release);
        if (ss.surface_idx < self.surfaces.len and h.state.attached and self.surfaces[ss.surface_idx].held_buffer != h.state.buffer_obj_id)
            self.sendBufferRelease(ss.client_idx, h.state.buffer_obj_id);
    }

    /// A sync surface going away: release what it holds.
    fn resetSyncSurface(self: *NativeWaylandServer, ss: *SyncSurface) void {
        self.dropHeld(ss);
        if (ss.held_release) |sp| self.signalRelease(sp);
        ss.* = .{};
    }

    /// The surface's pending state, latched by a commit (frame callback and damage are per commit).
    fn takePending(surf: *Surface) SurfaceState {
        const s = surf.pending;
        surf.pending.frame_cb_id = 0;
        surf.pending.has_damage = false;
        surf.pending.attached = false;
        return s;
    }

    /// Apply the held commits whose acquire points have signalled.
    fn applyReadyCommits(self: *NativeWaylandServer) void {
        for (&self.sync_surfaces) |*ss| {
            const h = ss.held_commit orelse continue;
            if (!ss.used or !self.acquireReady(h.acquire)) continue;
            ss.held_commit = null;
            self.unwatchHeld(&h);
            if (ss.surface_idx >= self.surfaces.len or !self.surfaces[ss.surface_idx].used or !self.clients[ss.client_idx].used) continue;
            self.applyCommit(ss.client_idx, ss.surface_idx, h.state, h.release);
        }
    }

    /// Surfaces with a commit waiting for its acquire point; `unwatched_only`:
    /// just those with no watch fd, which only a step re-checks.
    pub fn heldCommits(self: *const NativeWaylandServer, unwatched_only: bool) usize {
        var n: usize = 0;
        for (self.sync_surfaces) |ss| {
            const h = ss.held_commit orelse continue;
            if (ss.used and (!unwatched_only or h.watch_fd < 0)) n += 1;
        }
        return n;
    }

    /// presented (or discarded) for every feedback a commit latched.
    pub fn presentFeedback(self: *NativeWaylandServer, ts_ns: u64, refresh_ns: u32, seq: u64, flags: u32) usize {
        var n: usize = 0;
        for (&self.feedbacks) |*fb| {
            if (!fb.used or !fb.committed) continue;
            const cl = &self.clients[fb.client_idx];
            if (cl.used) {
                if (cl.findFirstObjOfKind(.output)) |out_id| {
                    var ow: WlWriter = .{};
                    ow.putU32(out_id);
                    cl.queueTx(ow.finish(fb.obj_id, 0)); // sync_output
                }
                const sec = ts_ns / std.time.ns_per_s;
                var w: WlWriter = .{};
                w.putU32(@truncate(sec >> 32));
                w.putU32(@truncate(sec));
                w.putU32(@intCast(ts_ns % std.time.ns_per_s));
                w.putU32(refresh_ns);
                w.putU32(@truncate(seq >> 32));
                w.putU32(@truncate(seq));
                w.putU32(flags);
                cl.queueTx(w.finish(fb.obj_id, 1)); // presented
                cl.removeObj(fb.obj_id);
                sendDeleteId(cl, fb.obj_id);
                _ = cl.flushTx();
            }
            fb.* = .{};
            n += 1;
        }
        return n;
    }

    fn discardFeedback(self: *NativeWaylandServer, fb: *PresentationFeedback) void {
        const cl = &self.clients[fb.client_idx];
        if (cl.used) {
            var w: WlWriter = .{};
            cl.queueTx(w.finish(fb.obj_id, 2)); // discarded
            cl.removeObj(fb.obj_id);
            sendDeleteId(cl, fb.obj_id);
        }
        fb.* = .{};
    }

    /// A surface commit: feedback still waiting from the previous commit was
    /// never shown (discarded); the new ones wait for the next frame.
    fn latchFeedback(self: *NativeWaylandServer, surface_idx: u16) void {
        for (&self.feedbacks) |*fb| {
            if (fb.used and fb.surface_idx == surface_idx and fb.committed) self.discardFeedback(fb);
        }
        for (&self.feedbacks) |*fb| {
            if (fb.used and fb.surface_idx == surface_idx) fb.committed = true;
        }
    }

    /// Release surface slot `si`: clear the slot, detach roles/protocol state,
    /// and notify `commit_hook` (.none) so GPU/CPU buffers are freed and outputs dirty.
    fn freeSurface(self: *NativeWaylandServer, si: u16) void {
        if (si >= self.surfaces.len or !self.surfaces[si].used) return;
        self.surfaces[si] = .{};
        self.forgetSurface(si);
        self.commit_hook.call(si, .none);
    }

    /// A destroyed wl_surface takes its sync surface, feedback, inhibitors
    /// and lock surfaces with it.
    fn forgetSurface(self: *NativeWaylandServer, surface_idx: u16) void {
        // A role object whose surface or parent goes is inert until it is
        // destroyed: it must not hang off whatever surface reuses the slot.
        for (&self.subsurfaces) |*ss| if (ss.used and (ss.surface_idx == surface_idx or ss.parent_surface_idx == surface_idx)) {
            ss.surface_idx = INERT_SURFACE;
            ss.parent_surface_idx = INERT_SURFACE;
        };
        for (&self.toplevels) |*tl| if (tl.used and tl.surface_idx == surface_idx) {
            tl.surface_idx = INERT_SURFACE;
        };
        var popup_fallback: ?SurfaceHandle = null;
        var replace_popup = false;
        for (&self.popups) |*pp| if (pp.used) {
            if (pp.surface_idx == surface_idx) {
                if (pp.grabbed and !pp.done_sent and self.seat.popup != 0) {
                    const cur: SurfaceHandle = @bitCast(self.seat.popup);
                    if (cur.idx == surface_idx) {
                        replace_popup = true;
                        popup_fallback = self.parentGrabbingPopup(pp.parent_surface_idx);
                    }
                }
                pp.surface_idx = INERT_SURFACE;
            }
            if (pp.parent_surface_idx == surface_idx) pp.parent_surface_idx = INERT_SURFACE;
        };
        for (&self.layer_surfaces) |*ls| if (ls.used and ls.surface_idx == surface_idx) {
            ls.surface_idx = INERT_SURFACE;
        };
        for (&self.sync_surfaces) |*ss| if (ss.used and ss.surface_idx == surface_idx) self.resetSyncSurface(ss);
        for (&self.feedbacks) |*fb| if (fb.used and fb.surface_idx == surface_idx) self.discardFeedback(fb);
        for (&self.idle_inhibitors) |*ih| if (ih.used and ih.surface_idx == surface_idx) {
            ih.* = .{};
        };
        for (&self.lock_surfaces) |*ls| if (ls.used and ls.surface_idx == surface_idx) {
            ls.* = .{};
        };
        for (&self.constraints) |*pc| if (pc.used and pc.surface_idx == surface_idx) {
            pc.* = .{};
        };
        for (&self.shortcut_inhibitors) |*ih| if (ih.used and ih.surface_idx == surface_idx) {
            ih.* = .{};
        };
        self.dropDeadClaimsWithPopup(popup_fallback, replace_popup);
    }

    /// linux-drm-syncobj on commit: a newly attached buffer needs both points
    /// (protocol errors otherwise). Never waits: a commit whose acquire point
    /// has not signalled is held (later commits queue behind it).
    /// .apply: apply the commit now, holding `release` (if any) for its buffer;
    /// .hold: commitSync held it (applyReadyCommits applies it); .reject: a protocol error.
    const SyncDecision = union(enum) { reject, apply: ?SyncPoint, hold };

    fn commitSync(self: *NativeWaylandServer, cl: *Client, surface_idx: u16) SyncDecision {
        const ss = self.syncSurfaceFor(surface_idx) orelse return .{ .apply = null };
        const surf = &self.surfaces[surface_idx];
        defer {
            ss.pending_acquire = null;
            ss.pending_release = null;
            ss.pending_attach = false;
        }
        if (!ss.pending_attach) {
            if (ss.pending_acquire != null or ss.pending_release != null) {
                postError(cl, ss.obj_id, 3, "sync points without a buffer"); // no_buffer
                return .reject;
            }
            // No new buffer: queue behind a held commit (merged into it), else apply.
            if (ss.held_commit == null) return .{ .apply = null };
            const h = &ss.held_commit.?;
            var next = takePending(surf);
            if (h.state.frame_cb_id != 0) {
                if (next.frame_cb_id == 0) next.frame_cb_id = h.state.frame_cb_id else sendCallbackDone(cl, h.state.frame_cb_id, @truncate(surf.commit_count * 16));
            }
            if (!next.has_damage and h.state.has_damage) {
                next.damage = h.state.damage;
                next.has_damage = true;
            }
            next.attached = next.attached or h.state.attached;
            h.state = next;
            return .hold;
        }
        const acq = ss.pending_acquire orelse {
            postError(cl, ss.obj_id, 4, "no acquire point"); // no_acquire_point
            return .reject;
        };
        const rel = ss.pending_release orelse {
            postError(cl, ss.obj_id, 5, "no release point"); // no_release_point
            return .reject;
        };
        if (acq.timeline_idx == rel.timeline_idx and rel.point <= acq.point) {
            postError(cl, ss.obj_id, 6, "release point not after acquire point"); // conflicting_points
            return .reject;
        }
        // A newer buffer supersedes a held one, which is never shown.
        if (ss.held_commit) |old| {
            if (old.state.frame_cb_id != 0) sendCallbackDone(cl, old.state.frame_cb_id, @truncate(surf.commit_count * 16));
            self.dropHeld(ss);
        }
        if (self.acquireReady(acq)) return .{ .apply = rel };
        const tl = self.sync_timelines[acq.timeline_idx];
        const fd = if (self.syncobj_ops.watch) |f| f(self.syncobj_ops.ctx, tl.handle, acq.point) else -1;
        ss.held_commit = .{ .state = takePending(surf), .acquire = acq, .release = rel, .watch_fd = fd };
        self.acquire_holds += 1;
        return .hold;
    }

    /// Make `state` (a commit's latched pending state) current on surface
    /// `slot_idx`: the commit hook, buffer releases, frame callbacks, first configures.
    fn applyCommit(self: *NativeWaylandServer, ci: usize, slot_idx: u16, state: SurfaceState, release: ?SyncPoint) void {
        const cl = &self.clients[ci];
        const surf = &self.surfaces[slot_idx];
        if (release) |rel| if (self.syncSurfaceFor(slot_idx)) |ss| {
            if (ss.held_release) |old| self.signalRelease(old);
            ss.held_release = rel;
        };
        self.latchFeedback(slot_idx);
        self.latchConstraint(slot_idx);
        surf.current = state;
        surf.commit_count += 1;
        // Only an attach changes what the surface shows. Each attached buffer is
        // released once: shm at once (the commit hook copied it), a dmabuf when
        // another replaces it.
        if (state.attached) {
            self.reportCommit(cl, slot_idx, state.buffer_obj_id);
            if (surf.held_buffer != state.buffer_obj_id) self.sendBufferRelease(ci, surf.held_buffer);
            surf.held_buffer = state.buffer_obj_id;
            if (self.isShmBuffer(cl, state.buffer_obj_id)) {
                self.sendBufferRelease(ci, state.buffer_obj_id);
                surf.held_buffer = 0;
            }
        }

        // First commit: wl_surface.enter on every output the client bound
        // (outputs bound later are entered as they are bound).
        if (!surf.entered_output) self.enterOnFirstCommit(slot_idx);

        if (surf.current.frame_cb_id != 0) {
            if (self.holdsFrameCallbacks(slot_idx)) {
                // Hidden windows get no frame callbacks, as on sway: a video or
                // animation on another workspace must not run unseen.
                if (surf.held_frame_cb != 0) sendCallbackDone(cl, surf.held_frame_cb, @truncate(surf.commit_count * 16));
                surf.held_frame_cb = surf.current.frame_cb_id;
            } else sendCallbackDone(cl, surf.current.frame_cb_id, @truncate(surf.commit_count * 16));
            surf.current.frame_cb_id = 0;
        }
        // Send initial xdg configure on first commit of any toplevel/popup/layer on this surface
        const log_w = @divTrunc(self.output_w, @max(self.output_scale, 1));
        const log_h = @divTrunc(self.output_h, @max(self.output_scale, 1));
        for (&self.toplevels) |*tl| {
            if (tl.used and tl.surface_idx == slot_idx and !tl.configured) {
                if (self.defer_initial_configure) tl.initial_committed = true else self.sendXdgConfigure(cl, tl, log_w, log_h);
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
    }

    fn timelinePoint(self: *NativeWaylandServer, cl: *Client, body: []const u8, pos: *usize) ?SyncPoint {
        const tl_id = readU32(body, pos) orelse return null;
        const hi = readU32(body, pos) orelse return null;
        const lo = readU32(body, pos) orelse return null;
        const o = cl.findObj(tl_id) orelse return null;
        if (o.kind != .syncobj_timeline or o.slot_idx >= self.sync_timelines.len) return null;
        return .{ .timeline_idx = o.slot_idx, .point = (@as(u64, hi) << 32) | lo };
    }

    /// Everything of the daily-driver protocols that client `ci16` owns.
    fn cleanupProtocolState(self: *NativeWaylandServer, ci16: u16) void {
        for (&self.sync_surfaces) |*ss| if (ss.used and ss.client_idx == ci16) self.resetSyncSurface(ss);
        for (&self.sync_timelines) |*t| if (t.used and t.client_idx == ci16) {
            if (self.syncobj_ops.destroy_timeline) |f| f(self.syncobj_ops.ctx, t.handle);
            t.* = .{};
        };
        for (&self.feedbacks) |*fb| if (fb.used and fb.client_idx == ci16) {
            fb.* = .{};
        };
        for (&self.virtual_keyboards, 0..) |*vk, vi| if (vk.used and vk.client_idx == ci16) {
            self.dropVirtualKeyboard(@intCast(vi));
        };
        for (&self.lock_surfaces) |*ls| if (ls.used and ls.client_idx == ci16) {
            ls.* = .{};
        };
        // A dead locker leaves the session locked (fail closed).
        if (self.lock_client == ci16) {
            self.lock_client = null;
            self.lock_obj_id = 0;
        }
        for (&self.idle_notifications) |*n| if (n.used and n.client_idx == ci16) {
            n.* = .{};
        };
        for (&self.idle_inhibitors) |*ih| if (ih.used and ih.client_idx == ci16) {
            ih.* = .{};
        };
        for (&self.regions) |*r| if (r.used and r.client_idx == ci16) {
            r.* = .{};
        };
        for (&self.constraints) |*pc| if (pc.used and pc.client_idx == ci16) {
            pc.* = .{};
        };
        for (&self.shortcut_inhibitors) |*ih| if (ih.used and ih.client_idx == ci16) {
            ih.* = .{};
        };
        // Tokens outlive their maker (a launcher hands them on), but not its objects.
        for (&self.activation_tokens) |*t| if (t.used and t.client_idx == ci16) {
            if (!t.committed) t.* = .{} else t.obj_id = 0;
        };
        if (self.cursor_shape_client == ci16) self.cursor_shape_client = null;
        if (self.cursor_surface_client == ci16) {
            self.cursor_surface_client = null;
            self.cursor_surface_idx = null;
            self.cursor_mode = .shape;
        }
        if (self.cursor_none_client == ci16) self.cursor_none_client = null;
        if (self.pending_activation) |pa| if (pa.client_idx == ci16) {
            self.pending_activation = null;
        };
    }

    /// Free virtual keyboard `vi`; clients holding its keymap get the seat's back.
    fn dropVirtualKeyboard(self: *NativeWaylandServer, vi: u16) void {
        const vk = &self.virtual_keyboards[vi];
        if (vk.keymap_fd >= 0) _ = linux.close(vk.keymap_fd);
        vk.* = .{};
        for (&self.clients, 0..) |*cl, ci| {
            if (cl.used and cl.keymap_src == @as(i16, @intCast(vi))) self.ensureKeymap(ci, -1);
        }
    }


    /// Answer the syncs that waited for virtual input, once it was delivered.
    pub fn flushDeferredSyncs(self: *NativeWaylandServer) void {
        for (self.deferred_syncs[0..self.deferred_sync_count]) |d| {
            if (d.client_idx >= MAX_CLIENTS or !self.clients[d.client_idx].used) continue;
            const cl = &self.clients[d.client_idx];
            sendCallbackDone(cl, d.cb_id, d.serial);
            _ = cl.flushTx();
        }
        self.deferred_sync_count = 0;
    }

    pub fn popVirtualInput(self: *NativeWaylandServer) ?VirtualInput {
        if (self.virtual_input_count == 0) return null;
        const ev = self.virtual_input[self.virtual_input_head];
        self.virtual_input_head = (self.virtual_input_head + 1) % MAX_VIRTUAL_INPUT;
        self.virtual_input_count -= 1;
        return ev;
    }

    fn pushVirtualInput(self: *NativeWaylandServer, ev: VirtualInput) void {
        if (self.seat.route(.virtual) == .drop) return;
        if (self.virtual_input_count >= MAX_VIRTUAL_INPUT) return;
        self.virtual_input[(self.virtual_input_head + self.virtual_input_count) % MAX_VIRTUAL_INPUT] = ev;
        self.virtual_input_count += 1;
    }

    /// Queue virtual keyboard VK's KEY (evdev code) for segel's router.
    fn pushVirtualKey(self: *NativeWaylandServer, vk: *const VirtualKeyboard, key: u32, pressed: bool) void {
        const sym = if (key + 8 < vk.syms.len) vk.syms[key + 8] else 0;
        self.pushVirtualInput(.{ .key = .{ .evdev_code = key, .pressed = pressed, .keysym = sym, .codepoint = xkb_text.codepointOf(sym), .mods = vk.mods } });
    }

    fn sendDefaultKeymap(self: *NativeWaylandServer, cl: *Client, kid: u32) void {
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
    }

    /// Give client `ci`'s keyboards keymap `src` (-1 the seat's, else virtual
    /// keyboard slot `src`) unless they already hold it.
    fn ensureKeymap(self: *NativeWaylandServer, ci: usize, src: i16) void {
        const cl = &self.clients[ci];
        if (cl.keymap_src == src) return;
        for (cl.objects) |o| {
            if (!o.used or o.kind != .keyboard) continue;
            if (src < 0) {
                self.sendDefaultKeymap(cl, o.id);
            } else {
                const vk = &self.virtual_keyboards[@intCast(src)];
                if (!vk.used or vk.keymap_fd < 0) return;
                var w: WlWriter = .{};
                w.putU32(1);
                w.putU32(vk.keymap_size);
                _ = cl.sendEventWithFd(w.finish(o.id, 0), vk.keymap_fd);
            }
        }
        cl.keymap_src = src;
    }

    fn emitKeyboardKey(self: *NativeWaylandServer, ci: usize, time_ms: u32, key: u32, pressed: bool) void {
        const cl = &self.clients[ci];
        var any = false;
        for (cl.objects) |o| {
            if (!o.used or o.kind != .keyboard) continue;
            var w: WlWriter = .{};
            w.putU32(self.nextSerial());
            w.putU32(time_ms);
            w.putU32(key);
            w.putU32(if (pressed) 1 else 0);
            cl.queueTx(w.finish(o.id, 3)); // wl_keyboard.key = opcode 3
            any = true;
        }
        if (any) _ = cl.flushTx();
    }

    /// The surface the locked session shows: a live locker's lock surface.
    pub fn lockSurfaceIdx(self: *const NativeWaylandServer) ?u16 {
        for (self.lock_surfaces) |ls| {
            if (!ls.used or !self.clients[ls.client_idx].used or ls.surface_idx >= self.surfaces.len) continue;
            if (self.surfaces[ls.surface_idx].used) return ls.surface_idx;
        }
        return null;
    }

    /// Idle is held off: an inhibitor's surface is mapped and shown (on no
    /// output while its window is on a hidden workspace), or, locked, is a
    /// lock surface (presence.inhibitorActive).
    pub fn idleInhibited(self: *const NativeWaylandServer) bool {
        const lock = self.lockSurfaceIdx();
        for (self.idle_inhibitors) |ih| {
            if (!ih.used or ih.surface_idx >= self.surfaces.len) continue;
            const s = &self.surfaces[ih.surface_idx];
            const view: presence.Inhibitor = .{ .mapped = s.used and s.buf_w > 0, .shown = s.out_mask != 0, .lock_surface = lock == ih.surface_idx };
            if (presence.inhibitorActive(view, self.seat.locked)) return true;
        }
        return false;
    }

    /// Idle inhibitors that exist, shown or not.
    pub fn idleInhibitorCount(self: *const NativeWaylandServer) usize {
        var n: usize = 0;
        for (self.idle_inhibitors) |ih| n += @intFromBool(ih.used);
        return n;
    }

    /// User input happened: idled notifications resume and every timer restarts.
    pub fn notifyActivity(self: *NativeWaylandServer, now_ms: i64) void {
        self.now_ms = now_ms;
        self.last_activity_ms = now_ms;
        for (&self.idle_notifications) |*n| {
            if (!n.used or !n.idled) continue;
            n.idled = false;
            const cl = &self.clients[n.client_idx];
            if (!cl.used) continue;
            var w: WlWriter = .{};
            cl.queueTx(w.finish(n.obj_id, 1)); // resumed
            _ = cl.flushTx();
        }
    }

    /// Send `idled` to each notification whose timeout passed without input
    /// (an idle inhibitor holds back all but input-idle ones). Returns how many.
    pub fn tickIdle(self: *NativeWaylandServer, now_ms: i64) usize {
        self.now_ms = now_ms;
        const inhibited = self.idleInhibited();
        // The loop may have slept since the last tick, so the end of inhibition
        // counts from the tick that sees it, not from the last one held.
        const held = inhibited or self.idle_was_inhibited;
        self.idle_was_inhibited = inhibited;
        var n_sent: usize = 0;
        for (&self.idle_notifications) |*n| {
            if (!n.used) continue;
            // An inhibitor holds the timer, so it counts from when the last one
            // goes, and resumes a notification that had idled (wlroots resets
            // the timer when inhibition starts).
            if (held and !n.input_only) {
                n.since_ms = now_ms;
                if (inhibited and n.idled) {
                    n.idled = false;
                    const cl = &self.clients[n.client_idx];
                    if (cl.used) {
                        var w: WlWriter = .{};
                        cl.queueTx(w.finish(n.obj_id, 1)); // resumed
                        _ = cl.flushTx();
                    }
                }
                continue;
            }
            if (n.idled) continue;
            const since = @max(self.last_activity_ms, n.since_ms);
            if (now_ms - since < @as(i64, n.timeout_ms)) continue;
            n.idled = true;
            const cl = &self.clients[n.client_idx];
            if (!cl.used) continue;
            var w: WlWriter = .{};
            cl.queueTx(w.finish(n.obj_id, 0)); // idled
            _ = cl.flushTx();
            n_sent += 1;
        }
        return n_sent;
    }

    /// zwlr_output_power_v1 mode of output `slot`: 1 on, 0 off (DPMS).
    pub fn outputPowerMode(self: *const NativeWaylandServer, slot: usize) u32 {
        if (slot >= MAX_OUTPUTS) return 1;
        return if ((self.power_off & (@as(u8, 1) << @intCast(slot))) != 0) 0 else 1;
    }

    /// Switch output `slot` on or off: every zwlr_output_power_v1 of it hears
    /// the mode, and surfaces leave an output that is off (enter it again on).
    pub fn setOutputPower(self: *NativeWaylandServer, slot: usize, on: bool) void {
        if (slot >= MAX_OUTPUTS or self.outputPowerMode(slot) == @intFromBool(on)) return;
        const bit = @as(u8, 1) << @intCast(slot);
        if (on) self.power_off &= ~bit else self.power_off |= bit;
        for (&self.clients) |*cl| {
            if (!cl.used) continue;
            for (cl.objects) |o| {
                if (!o.used or o.kind != .output_power or o.slot_idx != slot) continue;
                var w: WlWriter = .{};
                w.putU32(@intFromBool(on));
                cl.queueTx(w.finish(o.id, 0)); // mode
            }
        }
        for (self.surfaces, 0..) |s, i| if (s.used and s.out_mask != 0) self.applyPresence(@intCast(i));
        for (&self.clients) |*cl| if (cl.used) {
            _ = cl.flushTx();
        };
    }

    /// Output `slot` dark or lit (see `dark`): its surfaces leave or enter it.
    pub fn setOutputDark(self: *NativeWaylandServer, slot: usize, on: bool) void {
        if (slot >= MAX_OUTPUTS) return;
        const bit = @as(u8, 1) << @intCast(slot);
        const next = if (on) self.dark | bit else self.dark & ~bit;
        if (next == self.dark) return;
        self.dark = next;
        for (self.surfaces, 0..) |s, i| if (s.used and s.out_mask != 0) self.applyPresence(@intCast(i));
        for (&self.clients) |*cl| if (cl.used) {
            _ = cl.flushTx();
        };
    }

    /// The compositor's xdg_activation_v1 decision, once.
    pub fn takeActivation(self: *NativeWaylandServer) ?ActivationRequest {
        const r = self.pending_activation;
        self.pending_activation = null;
        return r;
    }

    fn emitKeyboardModifiers(self: *NativeWaylandServer, ci: usize, depressed: u32, latched: u32, locked: u32, group: u32) void {
        const cl = &self.clients[ci];
        var any = false;
        for (cl.objects) |o| {
            if (!o.used or o.kind != .keyboard) continue;
            var w: WlWriter = .{};
            w.putU32(self.nextSerial());
            w.putU32(depressed);
            w.putU32(latched);
            w.putU32(locked);
            w.putU32(group);
            cl.queueTx(w.finish(o.id, 4)); // wl_keyboard.modifiers = opcode 4
            any = true;
        }
        if (any) _ = cl.flushTx();
    }

    /// zwp_pointer_gestures_v1: which gesture object a begin/update/end goes to.
    pub const Gesture = enum { swipe, pinch, hold };

    fn gestureKind(g: Gesture) ObjKind {
        return switch (g) {
            .swipe => .gesture_swipe,
            .pinch => .gesture_pinch,
            .hold => .gesture_hold,
        };
    }

    /// `begin(serial, time, surface, fingers)` on each of client `ci`'s `g` objects.
    pub fn sendGestureBegin(self: *NativeWaylandServer, ci: usize, g: Gesture, time_ms: u32, surface_obj_id: u32, fingers: u32) void {
        if (ci >= MAX_CLIENTS or !self.clients[ci].used) return;
        const cl = &self.clients[ci];
        const ser = self.nextSerial();
        for (cl.objects) |o| {
            if (!o.used or o.kind != gestureKind(g)) continue;
            var w: WlWriter = .{};
            w.putU32(ser);
            w.putU32(time_ms);
            w.putU32(surface_obj_id);
            w.putU32(fingers);
            cl.queueTx(w.finish(o.id, 0));
        }
        _ = cl.flushTx();
    }

    /// Swipe `update(time, dx, dy)`, or pinch `update(time, dx, dy, scale, rotation)`.
    pub fn sendGestureUpdate(self: *NativeWaylandServer, ci: usize, g: Gesture, time_ms: u32, dx: f32, dy: f32, scale: f32, rotation: f32) void {
        if (ci >= MAX_CLIENTS or !self.clients[ci].used or g == .hold) return;
        const cl = &self.clients[ci];
        for (cl.objects) |o| {
            if (!o.used or o.kind != gestureKind(g)) continue;
            var w: WlWriter = .{};
            w.putU32(time_ms);
            w.putFixed(dx);
            w.putFixed(dy);
            if (g == .pinch) {
                w.putFixed(scale);
                w.putFixed(rotation);
            }
            cl.queueTx(w.finish(o.id, 1));
        }
        _ = cl.flushTx();
    }

    /// `end(serial, time, cancelled)`: opcode 2 for swipe/pinch, 1 for hold.
    pub fn sendGestureEnd(self: *NativeWaylandServer, ci: usize, g: Gesture, time_ms: u32, cancelled: bool) void {
        if (ci >= MAX_CLIENTS or !self.clients[ci].used) return;
        const cl = &self.clients[ci];
        const ser = self.nextSerial();
        for (cl.objects) |o| {
            if (!o.used or o.kind != gestureKind(g)) continue;
            var w: WlWriter = .{};
            w.putU32(ser);
            w.putU32(time_ms);
            w.putI32(if (cancelled) 1 else 0);
            cl.queueTx(w.finish(o.id, if (g == .hold) 1 else 2));
        }
        _ = cl.flushTx();
    }

    fn findToplevelByObj(self: *NativeWaylandServer, cl: *Client, id: u32) ?*Toplevel {
        const o = cl.findObj(id) orelse return null;
        if (o.kind != .xdg_toplevel or o.slot_idx >= self.toplevels.len) return null;
        const tl = &self.toplevels[o.slot_idx];
        return if (tl.used and tl.gen == o.surface_gen) tl else null;
    }

    /// Hold surface `idx`'s frame callbacks: presence_managed and a hidden
    /// window's, unless it has a configure to draw (one sized while hidden
    /// gets them until it has drawn that size: until a commit sent after the
    /// client acked it applies, not just the ack).
    fn holdsFrameCallbacks(self: *const NativeWaylandServer, idx: u16) bool {
        const s = &self.surfaces[idx];
        if (!self.presence_managed or s.out_mask != 0) return false;
        for (self.toplevels) |tl| {
            if (tl.used and tl.surface_idx == idx) return tl.configured and s.current.acked_serial >= tl.last_configure_serial;
        }
        return false;
    }

    /// Surface `id` of client `ci`, as a surfaces index.
    pub fn surfaceIdxFor(self: *NativeWaylandServer, ci: usize, id: u32) ?u16 {
        if (ci >= MAX_CLIENTS or !self.clients[ci].used) return null;
        return self.surfaceIdxOf(&self.clients[ci], id);
    }

    fn surfaceIdxOf(self: *NativeWaylandServer, cl: *Client, id: u32) ?u16 {
        const o = cl.findObj(id) orelse return null;
        if (o.kind != .surface or o.slot_idx >= self.surfaces.len) return null;
        const s = &self.surfaces[o.slot_idx];
        return if (s.used and s.gen == o.surface_gen) o.slot_idx else null;
    }

    /// Resolve `obj_id` on client `ci` as an object of `kind` referencing a live
    /// surface owned by `ci` with matching generation.
    fn resolveSurface(self: *NativeWaylandServer, ci: usize, obj_id: u32, kind: ObjKind) ?u16 {
        const cl = &self.clients[ci];
        const o = cl.findObj(obj_id) orelse return null;
        if (o.kind != kind or o.slot_idx >= self.surfaces.len) return null;
        const s = &self.surfaces[o.slot_idx];
        if (!s.used or s.client_idx != ci or s.gen != o.surface_gen) return null;
        return o.slot_idx;
    }

    /// Resolve `obj_id` on client `ci` as an object of `kind` referencing a live
    /// toplevel owned by `ci` with matching generation.
    fn resolveToplevel(self: *NativeWaylandServer, ci: usize, obj_id: u32, kind: ObjKind) ?u16 {
        const cl = &self.clients[ci];
        const o = cl.findObj(obj_id) orelse return null;
        if (o.kind != kind or o.slot_idx >= self.toplevels.len) return null;
        const tl = &self.toplevels[o.slot_idx];
        if (!tl.used or tl.client_idx != ci or tl.gen != o.surface_gen) return null;
        return o.slot_idx;
    }

    /// Find the toplevel tagged `tag` (kaj's pane id), if any.
    pub fn findToplevelByTag(self: *NativeWaylandServer, tag: []const u8) ?*Toplevel {
        for (&self.toplevels) |*tl| if (tl.used and tl.tag_len > 0 and std.mem.eql(u8, tl.tag(), tag)) return tl;
        return null;
    }

    fn sendLockSurfaceConfigure(self: *NativeWaylandServer, cl: *Client, ls: *LockSurface) void {
        const ser = self.nextSerial();
        ls.configure_serial = ser;
        var w: WlWriter = .{};
        w.putU32(ser);
        w.putU32(@intCast(@divTrunc(self.output_w, @max(self.output_scale, 1))));
        w.putU32(@intCast(@divTrunc(self.output_h, @max(self.output_scale, 1))));
        cl.queueTx(w.finish(ls.obj_id, 0)); // configure
    }

    fn newActivationToken(self: *NativeWaylandServer, ci: usize, id: u32) ?u16 {
        // Reuse a slot that is free or holds a token that activates nothing
        // (its object is gone), else evict the oldest.
        var slot: usize = 0;
        for (self.activation_tokens, 0..) |t, i| {
            if (!t.used or (t.invalid and t.obj_id == 0)) {
                slot = i;
                break;
            }
            if (t.seq < self.activation_tokens[slot].seq) slot = i;
        }
        self.activation_counter +%= 1;
        const at = &self.activation_tokens[slot];
        at.* = .{ .used = true, .client_idx = @intCast(ci), .obj_id = id, .seq = self.activation_counter };
        const s = std.fmt.bufPrint(&at.token_buf, "segel-{x:0>8}-{d}", .{ self.nextSerial() *% 0x9E3779B1, self.activation_counter }) catch return null;
        at.token_len = s.len;
        return @intCast(slot);
    }

    fn findActivationToken(self: *NativeWaylandServer, token: []const u8) ?*ActivationToken {
        for (&self.activation_tokens) |*t| if (t.used and t.committed and !t.invalid and std.mem.eql(u8, t.token(), token)) return t;
        return null;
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
        self.applyReadyCommits();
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
                if (cl.doomed) break;
            }
            if (cl.used and cl.doomed) {
                _ = cl.flushTx();
                self.cleanupClient(ci);
                continue;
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

    fn fixedToF32(v: i32) f32 {
        return @as(f32, @floatFromInt(v)) / 256.0;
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

    /// Whether TL is a dialog: it has a parent window, or a fixed size (its
    /// min and max size agree), as sway tells the windows it floats.
    pub fn isDialog(self: *const NativeWaylandServer, tl: *const Toplevel) bool {
        if (tl.parent_toplevel_id != 0) return true;
        if (tl.surface_idx >= self.surfaces.len) return false;
        const st = &self.surfaces[tl.surface_idx].current;
        return st.min_size[0] > 0 and st.min_size[1] > 0 and std.mem.eql(i32, &st.min_size, &st.max_size);
    }

    /// Configure toplevel slot `tl_idx` to W x H logical (0 lets the client
    /// pick) with its `fullscreen`, `tiled`, `activated` and `suspended`
    /// states; the serial its ack carries, or 0 when there is no such toplevel.
    pub fn configureToplevel(self: *NativeWaylandServer, tl_idx: usize, width: i32, height: i32) u32 {
        if (tl_idx >= self.toplevels.len) return 0;
        const tl = &self.toplevels[tl_idx];
        if (!tl.used or tl.client_idx >= self.clients.len or !self.clients[tl.client_idx].used) return 0;
        self.sendXdgConfigure(&self.clients[tl.client_idx], tl, width, height);
        return tl.last_configure_serial;
    }

    fn sendXdgConfigure(self: *NativeWaylandServer, cl: *Client, tl: *Toplevel, width: i32, height: i32) void {
        var states_buf: [9]u32 = undefined;
        var states_len: usize = 0;
        if (tl.maximized) {
            states_buf[states_len] = 1; // XDG_TOPLEVEL_STATE_MAXIMIZED
            states_len += 1;
        }
        if (tl.fullscreen) {
            states_buf[states_len] = 2; // XDG_TOPLEVEL_STATE_FULLSCREEN
            states_len += 1;
        }
        if (tl.activated) {
            states_buf[states_len] = 4; // XDG_TOPLEVEL_STATE_ACTIVATED
            states_len += 1;
        }
        if (tl.tiled) for ([_]u32{ 5, 6, 7, 8 }) |s| { // TILED_LEFT, _RIGHT, _TOP, _BOTTOM
            states_buf[states_len] = s;
            states_len += 1;
        };
        // SUSPENDED (xdg_wm_base v6): only to clients that bound v6.
        if (tl.suspended and (if (cl.findObj(tl.toplevel_id)) |o| o.version >= 6 else false)) {
            states_buf[states_len] = 9;
            states_len += 1;
        }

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

        // A hidden window waits on its held frame callback before it draws
        // anything new, so a size given ahead (preconfigure, Cmd+I's stashed
        // popup) would never be drawn until it shows: let it draw this one.
        if (tl.surface_idx < self.surfaces.len) {
            const s = &self.surfaces[tl.surface_idx];
            if (s.used and s.held_frame_cb != 0) {
                sendCallbackDone(cl, s.held_frame_cb, @truncate(s.commit_count * 16));
                s.held_frame_cb = 0;
            }
        }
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
        const log = self.outputLogical(ls.output_slot);
        const ser = self.nextSerial();
        ls.last_configure_serial = ser;
        ls.configured = true;
        // A size of 0 spans what the arrangement gives it (between its
        // margins, inside the other surfaces' exclusive zones).
        const box = arrangeLayers(&self.layer_surfaces, @floatFromInt(log[0]), @floatFromInt(log[1])).boxes[(@intFromPtr(ls) - @intFromPtr(&self.layer_surfaces)) / @sizeOf(LayerSurface)];
        const lw: u32 = if (ls.width > 0) ls.width else if (box) |b| @intFromFloat(@max(b[2], 1)) else @intCast(log[0]);
        const lh: u32 = if (ls.height > 0) ls.height else if (box) |b| @intFromFloat(@max(b[3], 1)) else @intCast(log[1]);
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
        const obj_ver = obj.version;
        const obj_gen = obj.surface_gen;
        var pos: usize = 0;

        switch (kind) {
            .display => switch (opcode) {
                0 => { // wl_display.sync(callback: new_id)
                    const cb_id = readU32(body, &pos) orelse return;
                    if (!cl.newIdFree(cb_id)) return;
                    const ser = self.nextSerial();
                    // Virtual input waits for the compositor's step: the sync
                    // answers after it, as wlroots handles that input at once.
                    if (self.virtual_input_count > 0 and self.deferred_sync_count < self.deferred_syncs.len) {
                        self.deferred_syncs[self.deferred_sync_count] = .{ .client_idx = @intCast(ci), .cb_id = cb_id, .serial = ser };
                        self.deferred_sync_count += 1;
                    } else sendCallbackDone(cl, cb_id, ser);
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
                    for (self.heads[1..]) |hd| {
                        if (hd.used) sendRegistryGlobal(cl, reg_id, hd.name, "wl_output", 4);
                    }
                    sendRegistryGlobal(cl, reg_id, GlobalId.viewporter, "wp_viewporter", 1);
                    sendRegistryGlobal(cl, reg_id, GlobalId.fractional_scale_manager, "wp_fractional_scale_manager_v1", 1);
                    sendRegistryGlobal(cl, reg_id, GlobalId.xdg_decoration_manager, "zxdg_decoration_manager_v1", 1);
                    sendRegistryGlobal(cl, reg_id, GlobalId.layer_shell, "zwlr_layer_shell_v1", 4);
                    sendRegistryGlobal(cl, reg_id, GlobalId.data_device_manager, "wl_data_device_manager", 3);
                    sendRegistryGlobal(cl, reg_id, GlobalId.linux_dmabuf, "zwp_linux_dmabuf_v1", 4);
                    sendRegistryGlobal(cl, reg_id, GlobalId.screencopy_manager, "zwlr_screencopy_manager_v1", 3);
                    sendRegistryGlobal(cl, reg_id, GlobalId.toplevel_tag_manager, "xdg_toplevel_tag_manager_v1", 1);
                    if (self.syncobj_ops.import_timeline != null)
                        sendRegistryGlobal(cl, reg_id, GlobalId.syncobj_manager, "wp_linux_drm_syncobj_manager_v1", 1);
                    sendRegistryGlobal(cl, reg_id, GlobalId.presentation, "wp_presentation", 1);
                    sendRegistryGlobal(cl, reg_id, GlobalId.pointer_gestures, "zwp_pointer_gestures_v1", 3);
                    sendRegistryGlobal(cl, reg_id, GlobalId.cursor_shape_manager, "wp_cursor_shape_manager_v1", 1);
                    sendRegistryGlobal(cl, reg_id, GlobalId.data_control_manager, "zwlr_data_control_manager_v1", 2);
                    sendRegistryGlobal(cl, reg_id, GlobalId.ext_data_control_manager, "ext_data_control_manager_v1", 1);
                    sendRegistryGlobal(cl, reg_id, GlobalId.primary_selection_manager, "zwp_primary_selection_device_manager_v1", 1);
                    sendRegistryGlobal(cl, reg_id, GlobalId.virtual_keyboard_manager, "zwp_virtual_keyboard_manager_v1", 1);
                    sendRegistryGlobal(cl, reg_id, GlobalId.virtual_pointer_manager, "zwlr_virtual_pointer_manager_v1", 2);
                    sendRegistryGlobal(cl, reg_id, GlobalId.session_lock_manager, "ext_session_lock_manager_v1", 1);
                    sendRegistryGlobal(cl, reg_id, GlobalId.idle_notifier, "ext_idle_notifier_v1", 2);
                    sendRegistryGlobal(cl, reg_id, GlobalId.idle_inhibit_manager, "zwp_idle_inhibit_manager_v1", 1);
                    sendRegistryGlobal(cl, reg_id, GlobalId.output_power_manager, "zwlr_output_power_manager_v1", 1);
                    sendRegistryGlobal(cl, reg_id, GlobalId.activation, "xdg_activation_v1", 1);
                    sendRegistryGlobal(cl, reg_id, GlobalId.relative_pointer_manager, "zwp_relative_pointer_manager_v1", 1);
                    sendRegistryGlobal(cl, reg_id, GlobalId.pointer_constraints, "zwp_pointer_constraints_v1", 1);
                    sendRegistryGlobal(cl, reg_id, GlobalId.shortcuts_inhibit_manager, "zwp_keyboard_shortcuts_inhibit_manager_v1", 1);
                    sendRegistryGlobal(cl, reg_id, GlobalId.system_bell, "xdg_system_bell_v1", 1);
                    sendRegistryGlobal(cl, reg_id, GlobalId.ftl_manager, "zwlr_foreign_toplevel_manager_v1", 3);
                    sendRegistryGlobal(cl, reg_id, GlobalId.ext_ftl_list, "ext_foreign_toplevel_list_v1", 1);
                    // grim and slurp read the output layout from xdg-output; without it they guess before wl_output's events arrive (0x0).
                    sendRegistryGlobal(cl, reg_id, GlobalId.xdg_output_manager, "zxdg_output_manager_v1", 3);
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
                            if (ver >= 2) { // wl_seat.name = opcode 1, since v2 (slurp binds v1)
                                var nw: WlWriter = .{};
                                nw.putString("seat0");
                                cl.queueTx(nw.finish(new_id, 1));
                            }
                        },
                        GlobalId.output => self.bindOutput(ci, new_id, 0, ver),
                        GlobalId.viewporter => _ = cl.addObj(new_id, .viewporter, ver, 0),
                        GlobalId.fractional_scale_manager => _ = cl.addObj(new_id, .fractional_scale_manager, ver, 0),
                        GlobalId.xdg_decoration_manager => _ = cl.addObj(new_id, .xdg_decoration_manager, ver, 0),
                        GlobalId.layer_shell => _ = cl.addObj(new_id, .layer_shell, ver, 0),
                        GlobalId.data_device_manager => _ = cl.addObj(new_id, .data_device_manager, ver, 0),
                        GlobalId.linux_dmabuf => {
                            _ = cl.addObj(new_id, .linux_dmabuf, @min(ver, 4), 0);
                            // v4 clients learn formats from the feedback object instead:
                            // the protocol says format and modifier are not sent to them.
                            if (ver < 4) for (dmabuf_formats) |fmt| {
                                var fw: WlWriter = .{};
                                fw.putU32(fmt);
                                cl.queueTx(fw.finish(new_id, 0)); // format
                                var modw: WlWriter = .{};
                                modw.putU32(fmt);
                                modw.putU32(0); // modifier_hi (linear = 0)
                                modw.putU32(0); // modifier_lo
                                cl.queueTx(modw.finish(new_id, 1)); // modifier
                            };
                        },
                        GlobalId.screencopy_manager => _ = cl.addObj(new_id, .screencopy_manager, ver, 0),
                        GlobalId.toplevel_tag_manager => _ = cl.addObj(new_id, .toplevel_tag_manager, @min(ver, 1), 0),
                        GlobalId.syncobj_manager => {
                            if (self.syncobj_ops.import_timeline != null) _ = cl.addObj(new_id, .syncobj_manager, @min(ver, 1), 0);
                        },
                        GlobalId.presentation => {
                            if (!cl.addObj(new_id, .presentation, @min(ver, 1), 0)) return;
                            var w: WlWriter = .{};
                            w.putU32(1); // CLOCK_MONOTONIC
                            cl.queueTx(w.finish(new_id, 0)); // clock_id
                        },
                        GlobalId.pointer_gestures => _ = cl.addObj(new_id, .pointer_gestures, @min(ver, 3), 0),
                        GlobalId.cursor_shape_manager => _ = cl.addObj(new_id, .cursor_shape_manager, @min(ver, 1), 0),
                        GlobalId.data_control_manager => _ = cl.addObj(new_id, .data_control_manager, @min(ver, 2), 0),
                        GlobalId.ext_data_control_manager => _ = cl.addObj(new_id, .ext_data_control_manager, @min(ver, 1), 0),
                        GlobalId.primary_selection_manager => _ = cl.addObj(new_id, .primary_selection_manager, @min(ver, 1), 0),
                        GlobalId.virtual_keyboard_manager => _ = cl.addObj(new_id, .virtual_keyboard_manager, @min(ver, 1), 0),
                        GlobalId.virtual_pointer_manager => _ = cl.addObj(new_id, .virtual_pointer_manager, @min(ver, 2), 0),
                        GlobalId.session_lock_manager => _ = cl.addObj(new_id, .session_lock_manager, @min(ver, 1), 0),
                        GlobalId.idle_notifier => _ = cl.addObj(new_id, .idle_notifier, @min(ver, 2), 0),
                        GlobalId.idle_inhibit_manager => _ = cl.addObj(new_id, .idle_inhibit_manager, @min(ver, 1), 0),
                        GlobalId.output_power_manager => _ = cl.addObj(new_id, .output_power_manager, @min(ver, 1), 0),
                        GlobalId.activation => _ = cl.addObj(new_id, .activation, @min(ver, 1), 0),
                        GlobalId.relative_pointer_manager => _ = cl.addObj(new_id, .relative_pointer_manager, 1, 0),
                        GlobalId.pointer_constraints => _ = cl.addObj(new_id, .pointer_constraints, 1, 0),
                        GlobalId.shortcuts_inhibit_manager => _ = cl.addObj(new_id, .shortcuts_inhibit_manager, 1, 0),
                        GlobalId.system_bell => _ = cl.addObj(new_id, .system_bell, 1, 0),
                        GlobalId.ftl_manager => if (cl.addObj(new_id, .ftl_manager, @min(ver, 3), 0)) {
                            for (&self.toplevels, 0..) |*tl, ti| if (tl.used and tl.ftl_listed) self.ftlAnnounceTo(ci, new_id, .ftl_handle, @intCast(ti));
                        },
                        GlobalId.ext_ftl_list => if (cl.addObj(new_id, .ext_ftl_list, 1, 0)) {
                            for (&self.toplevels, 0..) |*tl, ti| if (tl.used and tl.ftl_listed) self.ftlAnnounceTo(ci, new_id, .ext_ftl_handle, @intCast(ti));
                        },
                        GlobalId.xdg_output_manager => _ = cl.addObj(new_id, .xdg_output_manager, @min(ver, 3), 0),
                        else => if (self.outputSlotOfName(gname)) |slot| {
                            self.bindOutput(ci, new_id, slot, ver);
                        } else if (gname >= 64) {
                            // A wl_output removed before the bind arrived: inert.
                            _ = cl.addObj(new_id, .output, @min(ver, 4), OUTPUT_GONE);
                        },
                    }
                }
            },
            .compositor => switch (opcode) {
                0 => { // create_surface(id)
                    const sid = readU32(body, &pos) orelse return;
                    if (self.overShare(ci, .surface)) return noMemory(cl, "no surface slot left for this client");
                    for (&self.surfaces, 0..) |*s, si| {
                        if (!s.used) {
                            s.* = .{ .used = true, .client_idx = @intCast(ci), .obj_id = sid, .gen = self.nextGen() };
                            _ = cl.addObjGen(sid, .surface, obj_ver, @intCast(si), s.gen);
                            break;
                        }
                    }
                },
                1 => { // create_region(id)
                    const rid = readU32(body, &pos) orelse return;
                    for (&self.regions, 0..) |*r, ri| if (!r.used) {
                        if (!cl.addObj(rid, .region, 1, @intCast(ri))) return;
                        r.* = .{ .used = true, .client_idx = @intCast(ci) };
                        return;
                    };
                    // No slot left: an object whose adds go nowhere.
                    _ = cl.addObj(rid, .region, 1, MAX_REGIONS);
                },
                else => {},
            },
            .subcompositor => switch (opcode) {
                0 => destroyObj(cl, obj_id),
                1 => { // get_subsurface(id, surface, parent)
                    const ssid = readU32(body, &pos) orelse return;
                    const surf_id = readU32(body, &pos) orelse return;
                    const parent_id = readU32(body, &pos) orelse return;
                    const s_idx = self.resolveSurface(ci, surf_id, .surface) orelse return;
                    const p_idx = self.resolveSurface(ci, parent_id, .surface) orelse return;
                    // A new subsurface goes on top of its siblings.
                    var top: i32 = 0;
                    for (self.subsurfaces) |o| if (o.used and o.parent_surface_idx == p_idx) {
                        top = @max(top, o.z_order + 1);
                    };
                    for (&self.subsurfaces, 0..) |*ss, ssi| {
                        if (!ss.used) {
                            ss.* = .{
                                .used = true,
                                .client_idx = @intCast(ci),
                                .surface_idx = s_idx,
                                .parent_surface_idx = p_idx,
                                .z_order = top,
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
                    2, 3 => { // place_above / place_below(sibling)
                        const sib = self.surfaceIdxOf(cl, readU32(body, &pos) orelse return);
                        if (sib == null or !self.restack(ss, sib.?, opcode == 2)) postError(cl, obj_id, 0, "not a sibling or the parent"); // bad_surface
                    },
                    4 => ss.sync = true, // set_sync
                    5 => ss.sync = false, // set_desync
                    else => {},
                }
            },
            .region => {
                const r: ?*Region = if (slot_idx < self.regions.len) &self.regions[slot_idx] else null;
                switch (opcode) {
                    0 => { // destroy
                        if (r) |rg| rg.* = .{};
                        destroyObj(cl, obj_id);
                    },
                    1, 2 => { // add / subtract(x, y, w, h)
                        const b: clip.Box = .{
                            .x = readI32(body, &pos) orelse return,
                            .y = readI32(body, &pos) orelse return,
                            .w = readI32(body, &pos) orelse return,
                            .h = readI32(body, &pos) orelse return,
                        };
                        const rg = r orelse return;
                        if (opcode == 1) rg.add(b) else rg.boxes.subtract(b);
                    },
                    else => {},
                }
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
                1 => { // destroy: buffers made from the pool keep it alive
                    if (slot_idx < self.pools.len) {
                        self.pools[slot_idx].orphaned = true;
                        self.releaseOrphanPool(slot_idx);
                    }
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
                    if (slot_idx < self.buffers.len) {
                        const b = &self.buffers[slot_idx];
                        const pool: ?u16 = if (b.used and b.kind == .shm) b.pool_idx else null;
                        b.deinit();
                        if (pool) |pi| self.releaseOrphanPool(pi);
                    }
                    self.forgetBuffer(ci, obj_id);
                    destroyObj(cl, obj_id);
                }
            },
            .surface => {
                const si = self.resolveSurface(ci, obj_id, .surface) orelse {
                    if (opcode == 0) destroyObj(cl, obj_id);
                    return;
                };
                const surf = &self.surfaces[si];
                switch (opcode) {
                    0 => { // destroy
                        self.sendBufferRelease(ci, surf.held_buffer);
                        self.freeSurface(si);
                        destroyObj(cl, obj_id);
                    },
                    1 => { // attach(buffer, x, y)
                        surf.pending.buffer_obj_id = readU32(body, &pos) orelse return;
                        surf.pending.attached = true;
                        if (self.syncSurfaceFor(si)) |ss| ss.pending_attach = surf.pending.buffer_obj_id != 0;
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
                        const cb_id = readU32(body, &pos) orelse return;
                        if (!cl.newIdFree(cb_id)) return;
                        surf.pending.frame_cb_id = cb_id;
                    },
                    6 => switch (blk: {
                        for (self.toplevels) |tl| {
                            if (tl.used and tl.surface_idx == si) surf.pending.acked_serial = tl.acked_serial;
                        }
                        break :blk self.commitSync(cl, si);
                    }) { // commit
                        .reject, .hold => {},
                        .apply => |rel| self.applyCommit(ci, si, takePending(surf), rel),
                    },
                    8 => { // set_buffer_scale(scale)
                        surf.pending.buffer_scale = @max(readI32(body, &pos) orelse 1, 1);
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
                            _ = cl.addObj(pid, .xdg_positioner, obj_ver, @intCast(psi));
                            break;
                        }
                    }
                },
                2 => { // get_xdg_surface(id, surface)
                    const xsid = readU32(body, &pos) orelse return;
                    const surf_obj_id = readU32(body, &pos) orelse return;
                    const si = self.resolveSurface(ci, surf_obj_id, .surface) orelse return;
                    _ = cl.addObjGen(xsid, .xdg_surface, obj_ver, si, self.surfaces[si].gen);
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
                    7 => ps.reactive = true,
                    else => {},
                }
            },
            .xdg_surface => switch (opcode) {
                0 => destroyObj(cl, obj_id),
                1 => { // get_toplevel(id)
                    const tid = readU32(body, &pos) orelse return;
                    const si = self.resolveSurface(ci, obj_id, .xdg_surface) orelse return;
                    if (self.overShare(ci, .toplevel)) return noMemory(cl, "no toplevel slot left for this client");
                    for (&self.toplevels, 0..) |*tl, ti| {
                        if (!tl.used) {
                            tl.* = .{
                                .used = true,
                                .gen = self.nextGen(),
                                .client_idx = @intCast(ci),
                                .surface_idx = si,
                                .xdg_surface_id = obj_id,
                                .toplevel_id = tid,
                            };
                            _ = cl.addObjGen(tid, .xdg_toplevel, obj_ver, @intCast(ti), tl.gen);
                            break;
                        }
                    }
                },
                2 => { // get_popup(id, parent, positioner)
                    const ppid = readU32(body, &pos) orelse return;
                    const parent_xs_id = readU32(body, &pos) orelse return;
                    const pos_id = readU32(body, &pos) orelse return;
                    const si = self.resolveSurface(ci, obj_id, .xdg_surface) orelse return;
                    const pos_obj = cl.findObj(pos_id) orelse return;
                    if (pos_obj.kind != .xdg_positioner or pos_obj.slot_idx >= self.positioners.len) return;
                    const ps = &self.positioners[pos_obj.slot_idx];
                    const parent_surf_idx: u16 = if (parent_xs_id != 0)
                        (self.resolveSurface(ci, parent_xs_id, .xdg_surface) orelse return)
                    else
                        0;
                    for (&self.popups, 0..) |*pp, pi| {
                        if (!pp.used) {
                            pp.* = .{
                                .used = true,
                                .client_idx = @intCast(ci),
                                .surface_idx = si,
                                .parent_surface_idx = parent_surf_idx,
                                .xdg_surface_id = obj_id,
                                .popup_id = ppid,
                            };
                            self.placePopupSlot(pp, ps.*);
                            _ = cl.addObj(ppid, .xdg_popup, obj_ver, @intCast(pi));
                            break;
                        }
                    }
                },
                3 => { // set_window_geometry(x, y, w, h)
                    const si = self.resolveSurface(ci, obj_id, .xdg_surface) orelse return;
                    const gx = readI32(body, &pos) orelse return;
                    const gy = readI32(body, &pos) orelse return;
                    const gw = readI32(body, &pos) orelse return;
                    const gh = readI32(body, &pos) orelse return;
                    self.surfaces[si].pending.window_geom = .{ .x = gx, .y = gy, .w = gw, .h = gh };
                    self.surfaces[si].pending.has_window_geom = true;
                },
                4 => { // ack_configure(serial)
                    const ser = readU32(body, &pos) orelse return;
                    // Object ids are per client: two runs of one program give
                    // their windows the same xdg_surface id.
                    for (&self.toplevels) |*tl| {
                        if (tl.used and tl.client_idx == ci and tl.xdg_surface_id == obj_id) tl.acked_serial = ser;
                    }
                    for (&self.popups) |*pp| {
                        if (pp.used and pp.client_idx == ci and pp.xdg_surface_id == obj_id) pp.acked_serial = ser;
                    }
                },
                else => {},
            },
            .xdg_toplevel => {
                const ti = self.resolveToplevel(ci, obj_id, .xdg_toplevel) orelse {
                    if (opcode == 0) destroyObj(cl, obj_id);
                    return;
                };
                const tl = &self.toplevels[ti];
                const log_w = @divTrunc(self.output_w, @max(self.output_scale, 1));
                const log_h = @divTrunc(self.output_h, @max(self.output_scale, 1));
                switch (opcode) {
                    0 => { // destroy
                        if (tl.ftl_listed) self.ftlUnlist(ti);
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
                    7, 8 => { // set_max_size(w, h), set_min_size(w, h): from the next commit
                        const mw = readI32(body, &pos) orelse return;
                        const mh = readI32(body, &pos) orelse return;
                        if (tl.surface_idx >= self.surfaces.len) return;
                        const pending = &self.surfaces[tl.surface_idx].pending;
                        if (opcode == 7) pending.max_size = .{ mw, mh } else pending.min_size = .{ mw, mh };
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
                        const old = pp.*;
                        pp.* = .{};
                        destroyObj(cl, obj_id);
                        self.popup_gen +%= 1;
                        self.popupLetsGo(old);
                    },
                    1 => self.popupGrab(ci, pp), // grab(seat, serial)
                    2 => { // reposition(positioner, token)
                        const pos_id = readU32(body, &pos) orelse return;
                        const token = readU32(body, &pos) orelse return;
                        const pos_obj = cl.findObj(pos_id) orelse return;
                        if (pos_obj.kind != .xdg_positioner or pos_obj.slot_idx >= self.positioners.len) return;
                        self.placePopupSlot(pp, self.positioners[pos_obj.slot_idx]);
                        var rw: WlWriter = .{};
                        rw.putU32(token);
                        cl.queueTx(rw.finish(pp.popup_id, 2)); // xdg_popup.repositioned = 2
                        self.sendPopupConfigure(cl, pp);
                    },
                    else => {},
                }
            },
            .seat => switch (opcode) {
                0 => { // get_pointer(id)
                    const pid = readU32(body, &pos) orelse return;
                    // wl_pointer and wl_keyboard speak their seat's version.
                    _ = cl.addObj(pid, .pointer, obj_ver, 0);
                },
                1 => { // get_keyboard(id) -> send minimal XKB keymap memfd via SCM_RIGHTS + repeat_info!
                    const kid = readU32(body, &pos) orelse return;
                    _ = cl.addObj(kid, .keyboard, obj_ver, 0);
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
                    if (self.surface(self.keyboardFocus())) |s| if (s.client_idx == ci) {
                        self.emitKeyboardEnterObj(cl, kid, s.obj_id);
                        _ = cl.flushTx();
                    };
                },
                3 => destroyObj(cl, obj_id), // release
                else => {},
            },
            .keyboard => {
                if (opcode == 0) destroyObj(cl, obj_id); // release
            },
            .pointer => switch (opcode) {
                0 => { // set_cursor(serial, surface, hotspot_x, hotspot_y)
                    _ = readU32(body, &pos) orelse return; // serial
                    const surf = readU32(body, &pos) orelse return;
                    const hx = readI32(body, &pos) orelse 0;
                    const hy = readI32(body, &pos) orelse 0;
                    if (surf == 0) {
                        self.cursor_none_client = @intCast(ci);
                        self.cursor_mode = .hidden;
                        if (self.cursor_surface_client != null and self.cursor_surface_client.? == ci) {
                            self.cursor_surface_idx = null;
                            self.cursor_surface_client = null;
                        }
                    } else {
                        if (self.cursorHiddenBy(ci)) self.cursor_none_client = null;
                        if (self.resolveSurface(ci, surf, .surface)) |si| {
                            self.cursor_mode = .surface;
                            self.cursor_surface_idx = si;
                            self.cursor_surface_client = @intCast(ci);
                            self.cursor_hotspot_x = hx;
                            self.cursor_hotspot_y = hy;
                        }
                    }
                },
                1 => destroyObj(cl, obj_id), // release
                else => {},
            },
            .output => {
                if (opcode == 0) destroyObj(cl, obj_id); // release
            },
            .xdg_output_manager => switch (opcode) {
                0 => destroyObj(cl, obj_id),
                1 => { // get_xdg_output(id, output)
                    const xid = readU32(body, &pos) orelse return;
                    const out_id = readU32(body, &pos) orelse return;
                    const out = cl.findObj(out_id) orelse return;
                    if (out.kind != .output) return;
                    const slot = out.slot_idx;
                    const out_ver = out.version;
                    const ver = self_ver: {
                        const m = cl.findObj(obj_id) orelse return;
                        break :self_ver m.version;
                    };
                    if (!cl.addObj(xid, .xdg_output, ver, slot)) return;
                    self.sendXdgOutputInfo(cl, xid, ver, out_id, out_ver, slot);
                },
                else => {},
            },
            .xdg_output => {
                if (opcode == 0) destroyObj(cl, obj_id);
            },
            .viewporter => switch (opcode) {
                0 => destroyObj(cl, obj_id),
                1 => { // get_viewport(id, surface)
                    const vid = readU32(body, &pos) orelse return;
                    const surf_id = readU32(body, &pos) orelse return;
                    const si = self.resolveSurface(ci, surf_id, .surface) orelse return;
                    _ = cl.addObjGen(vid, .viewport, 1, si, self.surfaces[si].gen);
                },
                else => {},
            },
            .viewport => {
                switch (opcode) {
                    0 => destroyObj(cl, obj_id),
                    1 => { // set_source(x, y, w, h: fixed)
                        const si = self.resolveSurface(ci, obj_id, .viewport) orelse return;
                        self.surfaces[si].pending.viewport_src[0] = readI32(body, &pos) orelse return;
                        self.surfaces[si].pending.viewport_src[1] = readI32(body, &pos) orelse return;
                        self.surfaces[si].pending.viewport_src[2] = readI32(body, &pos) orelse return;
                        self.surfaces[si].pending.viewport_src[3] = readI32(body, &pos) orelse return;
                    },
                    2 => { // set_destination(w, h)
                        const si = self.resolveSurface(ci, obj_id, .viewport) orelse return;
                        self.surfaces[si].pending.viewport_dst_w = readI32(body, &pos) orelse return;
                        self.surfaces[si].pending.viewport_dst_h = readI32(body, &pos) orelse return;
                    },
                    else => {},
                }
            },
            .fractional_scale_manager => switch (opcode) {
                0 => destroyObj(cl, obj_id),
                1 => { // get_fractional_scale(id, surface)
                    const fid = readU32(body, &pos) orelse return;
                    const surf_id = readU32(body, &pos) orelse return;
                    const si = self.resolveSurface(ci, surf_id, .surface) orelse return;
                    if (!cl.addObjGen(fid, .fractional_scale, 1, si, self.surfaces[si].gen)) return;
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
                    const ti = self.resolveToplevel(ci, tid, .xdg_toplevel) orelse return;
                    if (!cl.addObjGen(did, .xdg_toplevel_decoration, 1, ti, self.toplevels[ti].gen)) return;
                    var w: WlWriter = .{};
                    w.putU32(2); // SERVER_SIDE
                    cl.queueTx(w.finish(did, 0)); // configure = opcode 0
                },
                else => {},
            },
            .xdg_toplevel_decoration => switch (opcode) {
                0 => destroyObj(cl, obj_id),
                1, 2 => { // set_mode / unset_mode -> always enforce SSD (mode = 2)
                    if (self.resolveToplevel(ci, obj_id, .xdg_toplevel_decoration) == null) return;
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
                    const out_obj = readU32(body, &pos) orelse return; // output (optional)
                    const on_layer = readU32(body, &pos) orelse return;
                    const out_slot: u8 = if (cl.findObj(out_obj)) |o| (if (o.kind == .output and self.outputActive(o.slot_idx)) @intCast(o.slot_idx) else 0) else 0;
                    const ns = readString(body, &pos) orelse return;
                    const si = self.resolveSurface(ci, surf_id, .surface) orelse return;
                    for (&self.layer_surfaces, 0..) |*ls, lsi| {
                        if (!ls.used) {
                            ls.* = .{
                                .used = true,
                                .gen = self.nextGen(),
                                .client_idx = @intCast(ci),
                                .surface_idx = si,
                                .obj_id = lsid,
                                .layer = on_layer,
                                .output_slot = out_slot,
                            };
                            const n = @min(ns.len, ls.namespace_buf.len);
                            @memcpy(ls.namespace_buf[0..n], ns[0..n]);
                            ls.namespace_len = n;
                            _ = cl.addObj(lsid, .layer_surface, obj_ver, @intCast(lsi));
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
                        const h = self.surfaceHandle(ls.surface_idx);
                        ls.* = .{};
                        destroyObj(cl, obj_id);
                        self.forgetClaims(h);
                    },
                    8 => ls.layer = readU32(body, &pos) orelse return,
                    else => {},
                }
            },
            .data_device_manager => switch (opcode) {
                0 => { // create_data_source(id)
                    const dsid = readU32(body, &pos) orelse return;
                    self.createSource(cl, ci, dsid, obj_ver, .core);
                },
                1 => { // get_data_device(id, seat)
                    const ddid = readU32(body, &pos) orelse return;
                    _ = readU32(body, &pos) orelse return; // seat
                    if (!cl.addObj(ddid, .data_device, obj_ver, 0)) return;
                    if (self.selection_source_idx != null) self.sendOffer(ci, ddid, .core, .clipboard, 5);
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
                        ds.* = .{};
                        self.forgetSource(slot_idx);
                        destroyObj(cl, obj_id);
                    },
                    else => {},
                }
            },
            .data_device => switch (opcode) {
                1 => { // set_selection(source_id, serial)
                    const src_id = readU32(body, &pos) orelse return;
                    _ = readU32(body, &pos) orelse return; // serial
                    const src = sourceFromId(cl, src_id);
                    if (src_id != 0 and (src == null or self.data_sources[src.?].family != .core)) return;
                    self.setSelection(.clipboard, src);
                },
                2 => destroyObj(cl, obj_id), // release
                else => {},
            },
            .data_offer => {
                if (slot_idx >= self.data_offers.len) return inertOfferRequest(cl, obj_id, opcode == 1, opcode == 2);
                const do = &self.data_offers[slot_idx];
                switch (opcode) {
                    1 => { // receive(mime_type, fd) -> forward wl_data_source.send(mime_type, fd) to owner
                        const mime = readString(body, &pos) orelse return;
                        const fd = cl.takeRxFd() orelse return;
                        defer _ = linux.close(fd);
                        self.forwardReceive(slot_idx, mime, fd);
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
                            _ = cl.addObj(pid, .linux_buffer_params, obj_ver, @intCast(dpi));
                            break;
                        }
                    }
                },
                // get_default_feedback(id), get_surface_feedback(id, surface): one
                // tranche of the formats above on the render node, for either.
                2, 3 => {
                    const fid = readU32(body, &pos) orelse return;
                    if (!cl.addObj(fid, .dmabuf_feedback, obj_ver, 0)) return;
                    self.sendDmabufFeedback(cl, fid);
                },
                else => {},
            },
            .dmabuf_feedback => if (opcode == 0) destroyObj(cl, obj_id),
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
                    if (opcode == 1) { // the region is in logical px, the buffer in physical
                        const s120: i32 = @intCast(@max(self.output_scale_120, 120));
                        rx = @divTrunc(rx * s120, 120);
                        ry = @divTrunc(ry * s120, 120);
                        rw = @divTrunc(rw * s120, 120);
                        rh = @divTrunc(rh * s120, 120);
                    }
                    if (self.seat.sao or self.seat.locked) {
                        // Refuse screencopy while SAO or lockscreen is active (failed = event 3;
                        // 4 is damage, which a v1 client such as grim aborts on).
                        if (cl.addObj(fid, .screencopy_frame, obj.version, inert_slot)) {
                            var fw: WlWriter = .{};
                            cl.queueTx(fw.finish(fid, 3));
                        }
                        return;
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
                                .width = @max(rw, 1),
                                .height = @max(rh, 1),
                                .version = obj.version,
                            };
                            _ = cl.addObj(fid, .screencopy_frame, obj.version, @intCast(sfi));
                            // buffer(format=XRGB8888, w, h, stride) = opcode 0: the
                            // composed frame's alpha means nothing in a screenshot.
                            var bw: WlWriter = .{};
                            bw.putU32(1); // WL_SHM_FORMAT_XRGB8888
                            bw.putU32(@intCast(sf.width));
                            bw.putU32(@intCast(sf.height));
                            bw.putU32(@intCast(sf.width * 4));
                            cl.queueTx(bw.finish(fid, 0));
                            if (obj.version >= 3) { // buffer_done = opcode 6, since v3
                                var dw: WlWriter = .{};
                                cl.queueTx(dw.finish(fid, 6));
                            }
                            break;
                        }
                    }
                },
                2 => destroyObj(cl, obj_id),
                else => {},
            },
            .screencopy_frame => {
                if (slot_idx >= self.screencopy_frames.len) {
                    if (opcode == 1) destroyObj(cl, obj_id); // a refused frame
                    return;
                }
                const sf = &self.screencopy_frames[slot_idx];
                switch (opcode) {
                    0, 2 => { // copy(buffer) | copy_with_damage(buffer)
                        const bid = readU32(body, &pos) orelse return;
                        if (sf.copy_pending or sf.ready_sent or sf.failed_sent) return; // one copy per frame
                        // The compositor fills it from the composed output
                        // (completeScreencopy), then flags + ready go out.
                        sf.copied_buffer_id = bid;
                        sf.copy_pending = true;
                    },
                    1 => { // destroy
                        sf.* = .{};
                        destroyObj(cl, obj_id);
                    },
                    else => {},
                }
            },
            // ---- xdg-toplevel-tag-v1 ----
            .toplevel_tag_manager => switch (opcode) {
                0 => destroyObj(cl, obj_id),
                1, 2 => { // set_toplevel_tag / set_toplevel_description(toplevel, string)
                    const tl_id = readU32(body, &pos) orelse return;
                    const s = readString(body, &pos) orelse return;
                    const tl = self.findToplevelByObj(cl, tl_id) orelse return;
                    if (opcode == 1) {
                        const n = @min(s.len, tl.tag_buf.len);
                        @memcpy(tl.tag_buf[0..n], s[0..n]);
                        tl.tag_len = n;
                    } else {
                        const n = @min(s.len, tl.description_buf.len);
                        @memcpy(tl.description_buf[0..n], s[0..n]);
                        tl.description_len = n;
                    }
                },
                else => {},
            },
            // ---- linux-drm-syncobj-v1 ----
            .syncobj_manager => switch (opcode) {
                0 => destroyObj(cl, obj_id),
                1 => { // get_surface(id, surface)
                    const id = readU32(body, &pos) orelse return;
                    const sid = readU32(body, &pos) orelse return;
                    const si = self.surfaceIdxOf(cl, sid) orelse return;
                    if (self.syncSurfaceFor(si) != null) return postError(cl, obj_id, 0, "surface already has a syncobj surface");
                    for (&self.sync_surfaces, 0..) |*ss, i| if (!ss.used) {
                        if (!cl.addObj(id, .syncobj_surface, 1, @intCast(i))) return;
                        ss.* = .{ .used = true, .client_idx = @intCast(ci), .obj_id = id, .surface_idx = si };
                        return;
                    };
                },
                2 => { // import_timeline(id, fd)
                    const id = readU32(body, &pos) orelse return;
                    const fd = cl.takeRxFd() orelse return;
                    defer _ = linux.close(fd);
                    const imp = self.syncobj_ops.import_timeline orelse return;
                    const handle = imp(self.syncobj_ops.ctx, fd) orelse return postError(cl, obj_id, 1, "invalid timeline fd");
                    for (&self.sync_timelines, 0..) |*t, i| if (!t.used) {
                        if (!cl.addObj(id, .syncobj_timeline, 1, @intCast(i))) break;
                        t.* = .{ .used = true, .client_idx = @intCast(ci), .obj_id = id, .handle = handle };
                        return;
                    };
                    if (self.syncobj_ops.destroy_timeline) |f| f(self.syncobj_ops.ctx, handle);
                },
                else => {},
            },
            .syncobj_timeline => if (opcode == 0) {
                if (slot_idx < self.sync_timelines.len and self.sync_timelines[slot_idx].used) {
                    // Points already set keep the timeline alive until signalled.
                    var referenced = false;
                    for (self.sync_surfaces) |ss| if (ss.used) {
                        if (ss.held_release) |sp| if (sp.timeline_idx == slot_idx) {
                            referenced = true;
                        };
                    };
                    if (!referenced) {
                        if (self.syncobj_ops.destroy_timeline) |f| f(self.syncobj_ops.ctx, self.sync_timelines[slot_idx].handle);
                        self.sync_timelines[slot_idx] = .{};
                    } else self.sync_timelines[slot_idx].obj_id = 0;
                }
                destroyObj(cl, obj_id);
            },
            .syncobj_surface => {
                if (slot_idx >= self.sync_surfaces.len) return;
                const ss = &self.sync_surfaces[slot_idx];
                switch (opcode) {
                    0 => {
                        self.resetSyncSurface(ss);
                        destroyObj(cl, obj_id);
                    },
                    1, 2 => { // set_acquire_point / set_release_point(timeline, hi, lo)
                        if (!ss.used) return postError(cl, obj_id, 1, "surface destroyed"); // no_surface
                        const sp = self.timelinePoint(cl, body, &pos) orelse return;
                        if (opcode == 1) ss.pending_acquire = sp else ss.pending_release = sp;
                    },
                    else => {},
                }
            },
            // ---- presentation-time ----
            .presentation => switch (opcode) {
                0 => destroyObj(cl, obj_id),
                1 => { // feedback(surface, callback)
                    const sid = readU32(body, &pos) orelse return;
                    const id = readU32(body, &pos) orelse return;
                    const si = self.surfaceIdxOf(cl, sid) orelse return;
                    for (&self.feedbacks, 0..) |*fb, i| if (!fb.used) {
                        if (!cl.addObj(id, .presentation_feedback, 1, @intCast(i))) return;
                        fb.* = .{ .used = true, .client_idx = @intCast(ci), .obj_id = id, .surface_idx = si };
                        return;
                    };
                    // No room: tell the client at once rather than never.
                    if (!cl.newIdFree(id)) return;
                    var w: WlWriter = .{};
                    cl.queueTx(w.finish(id, 2)); // discarded
                    sendDeleteId(cl, id);
                },
                else => {},
            },
            // ---- pointer-gestures-unstable-v1 ----
            .pointer_gestures => switch (opcode) {
                0, 1, 3 => { // get_swipe / get_pinch / get_hold(id, pointer)
                    const id = readU32(body, &pos) orelse return;
                    _ = readU32(body, &pos) orelse return; // pointer
                    const k: ObjKind = switch (opcode) {
                        0 => .gesture_swipe,
                        1 => .gesture_pinch,
                        else => .gesture_hold,
                    };
                    _ = cl.addObj(id, k, obj.version, 0);
                },
                2 => destroyObj(cl, obj_id), // release
                else => {},
            },
            .gesture_swipe, .gesture_pinch, .gesture_hold => if (opcode == 0) destroyObj(cl, obj_id),
            // ---- cursor-shape-v1 ----
            .cursor_shape_manager => switch (opcode) {
                0 => destroyObj(cl, obj_id),
                1, 2 => { // get_pointer / get_tablet_tool_v2(id, pointer|tool)
                    const id = readU32(body, &pos) orelse return;
                    _ = readU32(body, &pos) orelse return;
                    _ = cl.addObj(id, .cursor_shape_device, obj.version, 0);
                },
                else => {},
            },
            .cursor_shape_device => switch (opcode) {
                0 => destroyObj(cl, obj_id),
                1 => { // set_shape(serial, shape)
                    _ = readU32(body, &pos) orelse return; // serial
                    const shape = readU32(body, &pos) orelse return;
                    if (shape < 1 or shape > 34) return postError(cl, obj_id, 1, "invalid shape");
                    self.cursor_shape = shape;
                    self.cursor_shape_client = @intCast(ci);
                    self.cursor_mode = .shape;
                    if (self.cursor_surface_client != null and self.cursor_surface_client.? == ci) {
                        self.cursor_surface_idx = null;
                        self.cursor_surface_client = null;
                    }
                    if (self.cursorHiddenBy(ci)) self.cursor_none_client = null;
                },
                else => {},
            },
            // ---- primary selection / wlr + ext data control ----
            .primary_selection_manager, .data_control_manager, .ext_data_control_manager => {
                const fam: SelectionFamily = switch (kind) {
                    .primary_selection_manager => .primary,
                    .data_control_manager => .wlr_control,
                    else => .ext_control,
                };
                switch (opcode) {
                    0 => self.createSource(cl, ci, readU32(body, &pos) orelse return, obj.version, fam),
                    1 => { // get_device(id, seat)
                        const id = readU32(body, &pos) orelse return;
                        _ = readU32(body, &pos) orelse return; // seat
                        const dk: ObjKind = switch (fam) {
                            .primary => .primary_selection_device,
                            .wlr_control => .data_control_device,
                            else => .ext_data_control_device,
                        };
                        if (!cl.addObj(id, dk, obj.version, 0)) return;
                        switch (fam) {
                            .primary => self.sendOffer(ci, id, .primary, .primary, 1),
                            .wlr_control => {
                                self.sendOffer(ci, id, .wlr_control, .clipboard, 1);
                                if (obj.version >= 2) self.sendOffer(ci, id, .wlr_control, .primary, 3);
                            },
                            else => {
                                self.sendOffer(ci, id, .ext_control, .clipboard, 1);
                                self.sendOffer(ci, id, .ext_control, .primary, 3);
                            },
                        }
                    },
                    2 => destroyObj(cl, obj_id),
                    else => {},
                }
            },
            .primary_selection_device, .data_control_device, .ext_data_control_device => switch (opcode) {
                0, 2 => { // set_selection(source[, serial]) / set_primary_selection(source)
                    if (kind == .primary_selection_device and opcode == 2) return;
                    const src_id = readU32(body, &pos) orelse return;
                    const want: SelectionFamily = switch (kind) {
                        .primary_selection_device => .primary,
                        .data_control_device => .wlr_control,
                        else => .ext_control,
                    };
                    const src = sourceFromId(cl, src_id);
                    if (src_id != 0 and (src == null or self.data_sources[src.?].family != want)) return;
                    const which: Selection = if (kind == .primary_selection_device or opcode == 2) .primary else .clipboard;
                    self.setSelection(which, src);
                },
                1 => destroyObj(cl, obj_id),
                else => {},
            },
            .primary_selection_source, .data_control_source, .ext_data_control_source => {
                if (slot_idx >= self.data_sources.len) return;
                const ds = &self.data_sources[slot_idx];
                switch (opcode) {
                    0 => ds.addMime(readString(body, &pos) orelse return),
                    1 => {
                        ds.* = .{};
                        self.forgetSource(slot_idx);
                        destroyObj(cl, obj_id);
                    },
                    else => {},
                }
            },
            .primary_selection_offer, .data_control_offer, .ext_data_control_offer => {
                if (slot_idx >= self.data_offers.len) return inertOfferRequest(cl, obj_id, opcode == 0, opcode == 1);
                switch (opcode) {
                    0 => { // receive(mime, fd)
                        const mime = readString(body, &pos) orelse return;
                        const fd = cl.takeRxFd() orelse return;
                        defer _ = linux.close(fd);
                        self.forwardReceive(slot_idx, mime, fd);
                    },
                    1 => {
                        self.data_offers[slot_idx] = .{};
                        destroyObj(cl, obj_id);
                    },
                    else => {},
                }
            },
            // ---- virtual-keyboard-unstable-v1 ----
            .virtual_keyboard_manager => if (opcode == 0) { // create_virtual_keyboard(seat, id)
                _ = readU32(body, &pos) orelse return; // seat
                const id = readU32(body, &pos) orelse return;
                for (&self.virtual_keyboards, 0..) |*vk, i| if (!vk.used) {
                    if (!cl.addObj(id, .virtual_keyboard, 1, @intCast(i))) return;
                    vk.* = .{ .used = true, .client_idx = @intCast(ci), .obj_id = id };
                    return;
                };
            },
            .virtual_keyboard => {
                if (slot_idx >= self.virtual_keyboards.len) return;
                const vk = &self.virtual_keyboards[slot_idx];
                switch (opcode) {
                    0 => { // keymap(format, fd, size)
                        _ = readU32(body, &pos) orelse return; // format
                        const size = readU32(body, &pos) orelse return;
                        const fd = cl.takeRxFd() orelse return;
                        if (vk.keymap_fd >= 0) _ = linux.close(vk.keymap_fd);
                        vk.keymap_fd = fd;
                        vk.keymap_size = size;
                        vk.syms = readKeymapSyms(fd, size);
                        // Clients holding the old map must fetch the new one.
                        for (&self.clients) |*c| if (c.used and c.keymap_src == @as(i16, @intCast(slot_idx))) {
                            c.keymap_src = -2;
                        };
                    },
                    1 => { // key(time, key, state)
                        const time_ms = readU32(body, &pos) orelse return;
                        const key = readU32(body, &pos) orelse return;
                        const state = readU32(body, &pos) orelse return;
                        if (vk.keymap_fd < 0) return postError(cl, obj_id, 0, "no keymap");
                        const to = self.seat.route(.virtual);
                        if (to == .drop) return;
                        const grab = to == .router;
                        if (key < 256) {
                            const bit = @as(u64, 1) << @intCast(key & 63);
                            const word = &vk.grabbed[key >> 6];
                            if (state != 0 and grab) {
                                word.* |= bit;
                                return self.pushVirtualKey(vk, key, true);
                            }
                            if (state == 0 and (word.* & bit) != 0) {
                                word.* &= ~bit;
                                return self.pushVirtualKey(vk, key, false);
                            }
                        } else if (state != 0 and grab) return;
                        const target = self.keyboardClient() orelse return;
                        self.ensureKeymap(target, @intCast(slot_idx));
                        self.emitKeyboardKey(target, time_ms, key, state != 0);
                    },
                    2 => { // modifiers(depressed, latched, locked, group)
                        if (self.seat.route(.virtual) == .drop) return;
                        const d = readU32(body, &pos) orelse return;
                        const la = readU32(body, &pos) orelse return;
                        const lo = readU32(body, &pos) orelse return;
                        const g = readU32(body, &pos) orelse return;
                        vk.mods = kmMods(d | la | lo);
                        if (vk.keymap_fd < 0) return postError(cl, obj_id, 0, "no keymap");
                        const target = self.keyboardClient() orelse return;
                        self.ensureKeymap(target, @intCast(slot_idx));
                        self.emitKeyboardModifiers(target, d, la, lo, g);
                    },
                    3 => {
                        self.dropVirtualKeyboard(slot_idx);
                        destroyObj(cl, obj_id);
                    },
                    else => {},
                }
            },
            // ---- wlr-virtual-pointer-unstable-v1 ----
            .virtual_pointer_manager => switch (opcode) {
                0, 2 => { // create_virtual_pointer(seat, id) / _with_output(seat, output, id)
                    _ = readU32(body, &pos) orelse return; // seat
                    if (opcode == 2) _ = readU32(body, &pos) orelse return; // output
                    const id = readU32(body, &pos) orelse return;
                    _ = cl.addObj(id, .virtual_pointer, 1, 0);
                },
                1 => destroyObj(cl, obj_id),
                else => {},
            },
            .virtual_pointer => switch (opcode) {
                0 => { // motion(time, dx, dy)
                    _ = readU32(body, &pos) orelse return;
                    const dx = readI32(body, &pos) orelse return;
                    const dy = readI32(body, &pos) orelse return;
                    self.pushVirtualInput(.{ .motion = .{ .dx = fixedToF32(dx), .dy = fixedToF32(dy) } });
                },
                1 => { // motion_absolute(time, x, y, x_extent, y_extent)
                    _ = readU32(body, &pos) orelse return;
                    const x = readU32(body, &pos) orelse return;
                    const y = readU32(body, &pos) orelse return;
                    const xe = readU32(body, &pos) orelse return;
                    const ye = readU32(body, &pos) orelse return;
                    if (xe == 0 or ye == 0) return;
                    self.pushVirtualInput(.{ .motion_absolute = .{ .x = x, .y = y, .x_extent = xe, .y_extent = ye } });
                },
                2 => { // button(time, button, state)
                    _ = readU32(body, &pos) orelse return;
                    const b = readU32(body, &pos) orelse return;
                    const st = readU32(body, &pos) orelse return;
                    self.pushVirtualInput(.{ .button = .{ .button = b, .pressed = st != 0 } });
                },
                3 => { // axis(time, axis, value)
                    _ = readU32(body, &pos) orelse return;
                    const ax = readU32(body, &pos) orelse return;
                    const v = readI32(body, &pos) orelse return;
                    self.pushVirtualInput(.{ .axis = .{ .axis = ax, .value = fixedToF32(v) } });
                },
                4 => self.pushVirtualInput(.frame),
                8 => destroyObj(cl, obj_id),
                else => {}, // axis_source / axis_stop / axis_discrete
            },
            // ---- ext-session-lock-v1 ----
            .session_lock_manager => switch (opcode) {
                0 => destroyObj(cl, obj_id),
                1 => { // lock(id)
                    const id = readU32(body, &pos) orelse return;
                    if (!cl.addObj(id, .session_lock, 1, 0)) return;
                    var w: WlWriter = .{};
                    if (self.lock_client != null) {
                        cl.queueTx(w.finish(id, 1)); // finished: someone else holds the lock
                        return;
                    }
                    self.lock_client = @intCast(ci);
                    self.lock_obj_id = id;
                    self.setLocked(true);
                    cl.queueTx(w.finish(id, 0)); // locked
                },
                else => {},
            },
            .session_lock => {
                const owner = self.lock_client == @as(u16, @intCast(ci)) and self.lock_obj_id == obj_id;
                switch (opcode) {
                    0 => { // destroy: the session stays locked
                        if (owner) {
                            self.lock_client = null;
                            self.lock_obj_id = 0;
                        }
                        destroyObj(cl, obj_id);
                    },
                    1 => { // get_lock_surface(id, surface, output)
                        const id = readU32(body, &pos) orelse return;
                        const sid = readU32(body, &pos) orelse return;
                        _ = readU32(body, &pos) orelse return; // output
                        if (!owner) return;
                        const si = self.surfaceIdxOf(cl, sid) orelse return;
                        for (&self.lock_surfaces, 0..) |*ls, i| if (!ls.used) {
                            if (!cl.addObj(id, .session_lock_surface, 1, @intCast(i))) return;
                            ls.* = .{ .used = true, .client_idx = @intCast(ci), .obj_id = id, .surface_idx = si };
                            self.sendLockSurfaceConfigure(cl, ls);
                            self.claimLockSurface();
                            return;
                        };
                    },
                    2 => { // unlock_and_destroy
                        if (owner) {
                            self.lock_client = null;
                            self.lock_obj_id = 0;
                            for (&self.lock_surfaces) |*ls| if (ls.used and ls.client_idx == ci) {
                                ls.* = .{};
                            };
                            self.setLocked(false);
                            self.claimLockSurface();
                        }
                        destroyObj(cl, obj_id);
                    },
                    else => {},
                }
            },
            .session_lock_surface => {
                if (slot_idx >= self.lock_surfaces.len) return;
                switch (opcode) {
                    0 => {
                        self.lock_surfaces[slot_idx] = .{};
                        destroyObj(cl, obj_id);
                        self.claimLockSurface();
                    },
                    1 => self.lock_surfaces[slot_idx].acked_serial = readU32(body, &pos) orelse return,
                    else => {},
                }
            },
            // ---- ext-idle-notify-v1 / idle-inhibit-unstable-v1 ----
            .idle_notifier => switch (opcode) {
                0 => destroyObj(cl, obj_id),
                1, 2 => { // get_(input_)idle_notification(id, timeout, seat)
                    const id = readU32(body, &pos) orelse return;
                    const timeout = readU32(body, &pos) orelse return;
                    _ = readU32(body, &pos) orelse return; // seat
                    for (&self.idle_notifications, 0..) |*n, i| if (!n.used) {
                        if (!cl.addObj(id, .idle_notification, 1, @intCast(i))) return;
                        n.* = .{ .used = true, .client_idx = @intCast(ci), .obj_id = id, .timeout_ms = timeout, .since_ms = self.now_ms, .input_only = opcode == 2 };
                        return;
                    };
                },
                else => {},
            },
            .idle_notification => if (opcode == 0) {
                if (slot_idx < self.idle_notifications.len) self.idle_notifications[slot_idx] = .{};
                destroyObj(cl, obj_id);
            },
            .idle_inhibit_manager => switch (opcode) {
                0 => destroyObj(cl, obj_id),
                1 => { // create_inhibitor(id, surface)
                    const id = readU32(body, &pos) orelse return;
                    const sid = readU32(body, &pos) orelse return;
                    const si = self.surfaceIdxOf(cl, sid) orelse return;
                    for (&self.idle_inhibitors, 0..) |*ih, i| if (!ih.used) {
                        if (!cl.addObj(id, .idle_inhibitor, 1, @intCast(i))) return;
                        ih.* = .{ .used = true, .client_idx = @intCast(ci), .obj_id = id, .surface_idx = si };
                        return;
                    };
                },
                else => {},
            },
            .idle_inhibitor => if (opcode == 0) {
                if (slot_idx < self.idle_inhibitors.len) self.idle_inhibitors[slot_idx] = .{};
                destroyObj(cl, obj_id);
            },
            // ---- wlr-output-power-management-unstable-v1 ----
            .output_power_manager => switch (opcode) {
                0 => { // get_output_power(id, output)
                    const id = readU32(body, &pos) orelse return;
                    const out_id = readU32(body, &pos) orelse return;
                    const o = cl.findObj(out_id) orelse return;
                    if (o.kind != .output) return;
                    const slot = o.slot_idx;
                    if (!cl.addObj(id, .output_power, 1, slot)) return;
                    var w: WlWriter = .{};
                    if (slot == OUTPUT_GONE or !self.outputActive(slot)) {
                        cl.queueTx(w.finish(id, 1)); // failed
                        return;
                    }
                    w.putU32(self.outputPowerMode(slot));
                    cl.queueTx(w.finish(id, 0)); // mode
                },
                1 => destroyObj(cl, obj_id),
                else => {},
            },
            .output_power => switch (opcode) {
                0 => { // set_mode(mode)
                    const mode = readU32(body, &pos) orelse return;
                    if (mode > 1) return postError(cl, obj_id, 1, "invalid mode");
                    if (slot_idx == OUTPUT_GONE or !self.outputActive(slot_idx)) return;
                    self.setOutputPower(slot_idx, mode == 1);
                },
                1 => destroyObj(cl, obj_id),
                else => {},
            },
            // ---- xdg-activation-v1 ----
            .activation => switch (opcode) {
                0 => destroyObj(cl, obj_id),
                1 => { // get_activation_token(id)
                    const id = readU32(body, &pos) orelse return;
                    const slot = self.newActivationToken(ci, id) orelse return;
                    if (!cl.addObj(id, .activation_token, 1, slot)) self.activation_tokens[slot] = .{};
                },
                2 => { // activate(token, surface)
                    const tok = readString(body, &pos) orelse return;
                    const sid = readU32(body, &pos) orelse return;
                    if (self.surfaceIdxOf(cl, sid) == null) return;
                    const at = self.findActivationToken(tok) orelse return; // unknown or used: ignore
                    self.pending_activation = .{ .client_idx = @intCast(ci), .surface_obj_id = sid, .focus = at.focus_ok };
                    at.* = .{}; // one use
                },
                else => {},
            },
            .activation_token => {
                if (slot_idx >= self.activation_tokens.len) return;
                const at = &self.activation_tokens[slot_idx];
                if (!at.used or at.obj_id != obj_id or at.client_idx != ci) {
                    if (opcode == 4) destroyObj(cl, obj_id);
                    return;
                }
                switch (opcode) {
                    0 => { // set_serial(serial, seat)
                        at.serial = readU32(body, &pos) orelse return;
                        at.has_seat = true;
                    },
                    1 => _ = readString(body, &pos) orelse return, // set_app_id
                    2 => at.surface_obj_id = readU32(body, &pos) orelse return,
                    3 => { // commit -> done(token)
                        if (at.committed) return postError(cl, obj_id, 0, "token already used");
                        at.committed = true;
                        // Focus may move only on input to the surface with the keyboard
                        // (presence.activation: a seat and from the focused surface).
                        const from = self.surfaceOf(ci, at.surface_obj_id);
                        const has_kb = from != null and SurfaceHandle.eql(from, self.keyboardFocus());
                        at.focus_ok = at.has_seat and has_kb;
                        at.invalid = at.has_seat and at.surface_obj_id != 0 and !has_kb and (from == null or !SurfaceHandle.eql(from, self.pointer_focus));
                        var w: WlWriter = .{};
                        w.putString(at.token());
                        cl.queueTx(w.finish(obj_id, 0));
                    },
                    4 => {
                        if (!at.committed) at.* = .{} else at.obj_id = 0;
                        destroyObj(cl, obj_id);
                    },
                    else => {},
                }
            },
            // ---- relative-pointer-unstable-v1 ----
            .relative_pointer_manager => switch (opcode) {
                0 => destroyObj(cl, obj_id),
                1 => { // get_relative_pointer(id, pointer)
                    const id = readU32(body, &pos) orelse return;
                    _ = cl.addObj(id, .relative_pointer, 1, 0);
                },
                else => {},
            },
            .relative_pointer => if (opcode == 0) destroyObj(cl, obj_id),
            // ---- pointer-constraints-unstable-v1 ----
            .pointer_constraints => switch (opcode) {
                0 => destroyObj(cl, obj_id),
                1, 2 => { // lock_pointer / confine_pointer(id, surface, pointer, region, lifetime)
                    const id = readU32(body, &pos) orelse return;
                    const sid = readU32(body, &pos) orelse return;
                    _ = readU32(body, &pos) orelse return; // pointer (one seat)
                    const rid = readU32(body, &pos) orelse return;
                    const lifetime = readU32(body, &pos) orelse return;
                    const si = self.surfaceIdxOf(cl, sid) orelse return;
                    if (lifetime != 1 and lifetime != 2) return postError(cl, obj_id, 0, "invalid lifetime");
                    // A spent oneshot is gone, as wlroots destroys it: its object stays inert.
                    if (self.constraintOn(si)) |old| if (self.constraints[old].spent) {
                        self.constraints[old] = .{};
                    };
                    if (self.constraintOn(si) != null) return postError(cl, obj_id, 1, "surface already constrained"); // already_constrained
                    const okind: ObjKind = if (opcode == 1) .locked_pointer else .confined_pointer;
                    for (&self.constraints, 0..) |*pc, i| if (!pc.used) {
                        if (!cl.addObj(id, okind, 1, @intCast(i))) return;
                        pc.* = .{
                            .used = true,
                            .client_idx = @intCast(ci),
                            .obj_id = id,
                            .surface_idx = si,
                            .kind = if (opcode == 1) .lock else .confine,
                            .persistent = lifetime == 2,
                        };
                        // The region given here applies at once (as wlroots).
                        if (self.regionOf(cl, rid)) |rg| {
                            pc.has_region = true;
                            pc.region = rg.boxes;
                        }
                        return;
                    };
                },
                else => {},
            },
            .locked_pointer, .confined_pointer => {
                const pc: ?*PointerConstraint = if (slot_idx < self.constraints.len and self.constraints[slot_idx].used and
                    self.constraints[slot_idx].obj_id == obj_id and self.constraints[slot_idx].client_idx == ci) &self.constraints[slot_idx] else null;
                const set_region_op: u16 = if (kind == .locked_pointer) 2 else 1;
                if (opcode == 0) { // destroy
                    if (pc) |p| p.* = .{};
                    destroyObj(cl, obj_id);
                } else if (opcode == set_region_op) { // set_region(region), on the next commit
                    const rid = readU32(body, &pos) orelse return;
                    const p = pc orelse return;
                    p.pending_region_set = true;
                    p.pending_has_region = false;
                    if (self.regionOf(cl, rid)) |rg| {
                        p.pending_has_region = true;
                        p.pending_region = rg.boxes;
                    }
                } else if (kind == .locked_pointer and opcode == 1) { // set_cursor_position_hint(x, y)
                    const x = readI32(body, &pos) orelse return;
                    const y = readI32(body, &pos) orelse return;
                    const p = pc orelse return;
                    p.pending_hint_set = true;
                    p.pending_hint_x = fixedToF32(x);
                    p.pending_hint_y = fixedToF32(y);
                }
            },
            // ---- keyboard-shortcuts-inhibit-unstable-v1 ----
            .shortcuts_inhibit_manager => switch (opcode) {
                0 => destroyObj(cl, obj_id),
                1 => { // inhibit_shortcuts(id, surface, seat)
                    const id = readU32(body, &pos) orelse return;
                    const sid = readU32(body, &pos) orelse return;
                    _ = readU32(body, &pos) orelse return; // seat
                    const si = self.surfaceIdxOf(cl, sid) orelse return;
                    for (self.shortcut_inhibitors) |ih| if (ih.used and ih.surface_idx == si)
                        return postError(cl, obj_id, 0, "already inhibited"); // already_inhibited
                    for (&self.shortcut_inhibitors, 0..) |*ih, i| if (!ih.used) {
                        if (!cl.addObj(id, .shortcuts_inhibitor, 1, @intCast(i))) return;
                        ih.* = .{ .used = true, .client_idx = @intCast(ci), .obj_id = id, .surface_idx = si };
                        return;
                    };
                },
                else => {},
            },
            .shortcuts_inhibitor => if (opcode == 0) {
                if (slot_idx < self.shortcut_inhibitors.len and
                    self.shortcut_inhibitors[slot_idx].used and
                    self.shortcut_inhibitors[slot_idx].client_idx == ci and
                    self.shortcut_inhibitors[slot_idx].obj_id == obj_id)
                    self.shortcut_inhibitors[slot_idx] = .{};
                destroyObj(cl, obj_id);
            },
            // ---- xdg-system-bell-v1 ----
            .system_bell => switch (opcode) {
                0 => destroyObj(cl, obj_id),
                1 => { // ring(surface or null)
                    const sid = readU32(body, &pos) orelse return;
                    if (self.bell_count < self.bells.len) {
                        self.bells[self.bell_count] = .{ .client_idx = @intCast(ci), .surface_obj_id = sid };
                        self.bell_count += 1;
                    }
                },
                else => {},
            },
            // ---- wlr-foreign-toplevel-management-unstable-v1, ext-foreign-toplevel-list-v1 ----
            .ftl_manager, .ext_ftl_list => if (opcode == 0) { // stop -> finished, then the object is gone
                var w: WlWriter = .{};
                cl.queueTx(w.finish(obj_id, 1));
                destroyObj(cl, obj_id);
            } else if (opcode == 1 and kind == .ext_ftl_list) destroyObj(cl, obj_id),
            .ext_ftl_handle => if (opcode == 0) destroyObj(cl, obj_id),
            .ftl_handle => switch (opcode) {
                7 => destroyObj(cl, obj_id),
                4, 5, 8, 9 => { // activate(seat), close, set_fullscreen(output), unset_fullscreen
                    const h = self.toplevelHandle(slot_idx) orelse return;
                    if (h.gen != obj_gen) return;
                    if (self.ftl_request_count == self.ftl_requests.len) return;
                    self.ftl_requests[self.ftl_request_count] = .{ .tl = h, .kind = switch (opcode) {
                        4 => .activate,
                        5 => .close,
                        8 => .fullscreen,
                        else => .unfullscreen,
                    } };
                    self.ftl_request_count += 1;
                },
                else => {}, // (un)set_maximized/minimized, set_rectangle: segel tiles
            },
            else => {},
        }
    }

    // ---- pointer constraints, relative motion, shortcut inhibitors, bell (T568) ----

    fn regionOf(self: *NativeWaylandServer, cl: *Client, id: u32) ?*Region {
        if (id == 0) return null;
        const o = cl.findObj(id) orelse return null;
        if (o.kind != .region or o.slot_idx >= self.regions.len or !self.regions[o.slot_idx].used) return null;
        return &self.regions[o.slot_idx];
    }

    /// The live constraint on surface `surface_idx` (spent oneshots included), if any.
    pub fn constraintOn(self: *const NativeWaylandServer, surface_idx: u16) ?u16 {
        for (self.constraints, 0..) |pc, i| if (pc.used and pc.surface_idx == surface_idx) return @intCast(i);
        return null;
    }

    /// The constraint that may activate on surface `surface_idx`: one not spent.
    pub fn constraintFor(self: *const NativeWaylandServer, surface_idx: u16) ?u16 {
        const i = self.constraintOn(surface_idx) orelse return null;
        return if (self.constraints[i].spent) null else i;
    }

    /// The active constraint, if any.
    pub fn activeConstraint(self: *const NativeWaylandServer) ?u16 {
        for (self.constraints, 0..) |pc, i| if (pc.used and pc.active) return @intCast(i);
        return null;
    }

    /// Activate or deactivate constraint `idx`: locked/unlocked or
    /// confined/unconfined. A oneshot one is spent once deactivated.
    pub fn setConstraintActive(self: *NativeWaylandServer, idx: u16, on: bool) void {
        if (idx >= self.constraints.len) return;
        const pc = &self.constraints[idx];
        if (!pc.used or pc.active == on or (on and pc.spent)) return;
        pc.active = on;
        if (!on and !pc.persistent) pc.spent = true;
        const cl = &self.clients[pc.client_idx];
        if (!cl.used) return;
        var w: WlWriter = .{};
        cl.queueTx(w.finish(pc.obj_id, if (on) 0 else 1));
        _ = cl.flushTx();
    }

    /// set_region and set_cursor_position_hint take effect on their surface's commit.
    fn latchConstraint(self: *NativeWaylandServer, surface_idx: u16) void {
        const i = self.constraintOn(surface_idx) orelse return;
        const pc = &self.constraints[i];
        if (pc.pending_region_set) {
            pc.has_region = pc.pending_has_region;
            pc.region = pc.pending_region;
            pc.pending_region_set = false;
        }
        if (pc.pending_hint_set) {
            pc.hint_set = true;
            pc.hint_x = pc.pending_hint_x;
            pc.hint_y = pc.pending_hint_y;
            pc.pending_hint_set = false;
        }
    }

    /// zwp_relative_pointer_v1.relative_motion to each relative pointer of
    /// client `ci`: the whole motion, whatever a lock or confinement lets the
    /// cursor do. `utime_us` is microseconds on the input clock.
    pub fn sendRelativeMotion(self: *NativeWaylandServer, ci: usize, utime_us: u64, dx: f64, dy: f64, dx_unaccel: f64, dy_unaccel: f64) void {
        if (ci >= MAX_CLIENTS or !self.clients[ci].used) return;
        const cl = &self.clients[ci];
        for (cl.objects) |o| {
            if (!o.used or o.kind != .relative_pointer) continue;
            var w: WlWriter = .{};
            w.putU32(@truncate(utime_us >> 32));
            w.putU32(@truncate(utime_us));
            w.putFixed(@floatCast(dx));
            w.putFixed(@floatCast(dy));
            w.putFixed(@floatCast(dx_unaccel));
            w.putFixed(@floatCast(dy_unaccel));
            cl.queueTx(w.finish(o.id, 0));
        }
        _ = cl.flushTx();
    }

    /// Each shortcut inhibitor is active exactly while its surface has the keyboard.
    pub fn syncShortcutsInhibit(self: *NativeWaylandServer) void {
        const kb = self.keyboardFocus();
        for (&self.shortcut_inhibitors) |*ih| {
            if (!ih.used) continue;
            const want = kb != null and kb.?.idx == ih.surface_idx;
            if (want == ih.active) continue;
            ih.active = want;
            const cl = &self.clients[ih.client_idx];
            if (!cl.used) continue;
            var w: WlWriter = .{};
            cl.queueTx(w.finish(ih.obj_id, if (want) 0 else 1)); // active / inactive
            _ = cl.flushTx();
        }
    }

    /// An active shortcut inhibitor holds the keyboard's surface.
    pub fn shortcutsInhibited(self: *const NativeWaylandServer) bool {
        for (self.shortcut_inhibitors) |ih| if (ih.used and ih.active) return true;
        return false;
    }

    /// The next xdg_system_bell_v1.ring, once.
    pub fn takeBell(self: *NativeWaylandServer) ?BellRing {
        if (self.bell_count == 0) return null;
        const r = self.bells[0];
        std.mem.copyForwards(BellRing, self.bells[0 .. self.bell_count - 1], self.bells[1..self.bell_count]);
        self.bell_count -= 1;
        return r;
    }

    /// The next taskbar request (activate, close, fullscreen), once.
    pub fn takeFtlRequest(self: *NativeWaylandServer) ?FtlRequest {
        if (self.ftl_request_count == 0) return null;
        const r = self.ftl_requests[0];
        std.mem.copyForwards(FtlRequest, self.ftl_requests[0 .. self.ftl_request_count - 1], self.ftl_requests[1..self.ftl_request_count]);
        self.ftl_request_count -= 1;
        return r;
    }

    // ---- foreign toplevel lists ----

    fn ftlNamesHash(tl: *const Toplevel) u64 {
        var h = std.hash.Wyhash.init(0);
        h.update(tl.title());
        h.update(&.{0});
        h.update(tl.appId());
        return h.final();
    }

    /// A new handle for toplevel `ti` on client `ci`'s manager or list
    /// `mgr_id`, with everything it shows and done.
    fn ftlAnnounceTo(self: *NativeWaylandServer, ci: usize, mgr_id: u32, kind: ObjKind, ti: u16) void {
        const cl = &self.clients[ci];
        const hid = cl.allocServerId();
        // A handle speaks its manager's version (parent, v3, only from 3).
        const mgr_ver = if (cl.findObj(mgr_id)) |o| o.version else 1;
        if (!cl.addObjGen(hid, kind, mgr_ver, ti, self.toplevels[ti].gen)) return;
        var w: WlWriter = .{};
        w.putU32(hid);
        cl.queueTx(w.finish(mgr_id, 0)); // toplevel(new_id)
        self.ftlSendState(cl, hid, kind, &self.toplevels[ti], true, true, true, 0);
    }

    /// Title and app id (names), state and the outputs it entered and left
    /// (`was_outputs` -> tl.ftl_outputs), then done.
    fn ftlSendState(self: *NativeWaylandServer, cl: *Client, hid: u32, kind: ObjKind, tl: *const Toplevel, names: bool, state: bool, outputs: bool, was_outputs: u8) void {
        _ = self;
        if (kind == .ext_ftl_handle) {
            if (!names) return;
            // identifier once, on the new handle (was_outputs 0xff marks an update).
            if (was_outputs != 0xff) {
                var iw: WlWriter = .{};
                var ibuf: [24]u8 = undefined;
                iw.putString(std.fmt.bufPrint(&ibuf, "segel-{d}-{d}", .{ tl.client_idx, tl.toplevel_id }) catch "segel");
                cl.queueTx(iw.finish(hid, 4)); // identifier
            }
            var tw: WlWriter = .{};
            tw.putString(tl.title());
            cl.queueTx(tw.finish(hid, 2)); // title
            var aw: WlWriter = .{};
            aw.putString(tl.appId());
            cl.queueTx(aw.finish(hid, 3)); // app_id
            var dw: WlWriter = .{};
            cl.queueTx(dw.finish(hid, 1)); // done
            return;
        }
        if (names) {
            var tw: WlWriter = .{};
            tw.putString(tl.title());
            cl.queueTx(tw.finish(hid, 0)); // title
            var aw: WlWriter = .{};
            aw.putString(tl.appId());
            cl.queueTx(aw.finish(hid, 1)); // app_id
        }
        if (outputs) {
            for (cl.objects) |o| {
                if (!o.used or o.kind != .output or o.slot_idx >= MAX_OUTPUTS) continue;
                const bit = @as(u8, 1) << @intCast(o.slot_idx);
                const was = (was_outputs & bit) != 0;
                const now = (tl.ftl_outputs & bit) != 0;
                if (was == now) continue;
                var ow: WlWriter = .{};
                ow.putU32(o.id);
                cl.queueTx(ow.finish(hid, if (now) 2 else 3)); // output_enter / output_leave
            }
        }
        if (state) {
            // zwlr_foreign_toplevel_handle_v1.state: activated = 2, fullscreen = 3.
            var states: [2]u32 = undefined;
            var n: usize = 0;
            if (tl.ftl_activated) {
                states[n] = 2;
                n += 1;
            }
            if (tl.fullscreen) {
                states[n] = 3;
                n += 1;
            }
            var sw: WlWriter = .{};
            sw.putU32Array(states[0..n]);
            cl.queueTx(sw.finish(hid, 4)); // state
        }
        var dw: WlWriter = .{};
        cl.queueTx(dw.finish(hid, 5)); // done
    }

    /// Toplevel `ti` is on the taskbars (`listed`), activated or not, on the
    /// output slots `outputs`: new handles, changes and closed go out.
    pub fn ftlSync(self: *NativeWaylandServer, ti: usize, listed: bool, activated: bool, outputs: u8) void {
        if (ti >= self.toplevels.len) return;
        const tl = &self.toplevels[ti];
        if (!tl.used) return;
        const t16: u16 = @intCast(ti);
        if (!listed) {
            if (tl.ftl_listed) self.ftlUnlist(t16);
            return;
        }
        const hash = ftlNamesHash(tl);
        if (!tl.ftl_listed) {
            tl.ftl_listed = true;
            tl.ftl_activated = activated;
            tl.ftl_outputs = outputs;
            tl.ftl_names_hash = hash;
            for (&self.clients, 0..) |*cl, ci| {
                if (!cl.used) continue;
                for (cl.objects) |o| {
                    if (!o.used) continue;
                    if (o.kind == .ftl_manager) self.ftlAnnounceTo(ci, o.id, .ftl_handle, t16);
                    if (o.kind == .ext_ftl_list) self.ftlAnnounceTo(ci, o.id, .ext_ftl_handle, t16);
                }
                _ = cl.flushTx();
            }
            return;
        }
        const names = hash != tl.ftl_names_hash;
        const state = activated != tl.ftl_activated;
        const was_outputs = tl.ftl_outputs;
        if (!names and !state and outputs == was_outputs) return;
        tl.ftl_names_hash = hash;
        tl.ftl_activated = activated;
        tl.ftl_outputs = outputs;
        for (&self.clients) |*cl| {
            if (!cl.used) continue;
            for (cl.objects) |o| {
                if (!o.used or o.slot_idx != t16 or o.surface_gen != tl.gen) continue;
                if (o.kind == .ftl_handle) self.ftlSendState(cl, o.id, .ftl_handle, tl, names, state, outputs != was_outputs, was_outputs);
                if (o.kind == .ext_ftl_handle and names) self.ftlSendState(cl, o.id, .ext_ftl_handle, tl, true, false, false, 0xff);
            }
            _ = cl.flushTx();
        }
    }

    /// Toplevel `ti` leaves the taskbars: closed on each handle, which goes inert.
    fn ftlUnlist(self: *NativeWaylandServer, ti: u16) void {
        if (ti < self.toplevels.len) self.toplevels[ti].ftl_listed = false;
        for (&self.clients) |*cl| {
            if (!cl.used) continue;
            for (&cl.objects) |*o| {
                if (!o.used or o.slot_idx != ti or (o.kind != .ftl_handle and o.kind != .ext_ftl_handle)) continue;
                var w: WlWriter = .{};
                cl.queueTx(w.finish(o.id, if (o.kind == .ftl_handle) 6 else 0)); // closed
                o.slot_idx = FTL_INERT;
                o.surface_gen = 0;
            }
            _ = cl.flushTx();
        }
    }
};

/// A foreign toplevel handle whose window is gone: its requests do nothing.
const FTL_INERT: u16 = 0xffff;
