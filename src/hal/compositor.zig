//! wlroots 0.20 Hardware & Wayland Protocol HAL for segel.
//!
//! Supports three modes:
//!   - .auto     : bare-metal Apple Silicon DRM/KMS (card1 AGX + card2 DCP) or Wayland if WAYLAND_DISPLAY set
//!   - .nested   : explicit nested Wayland backend (develop inside another compositor, such as a segel or sway session)
//!   - .headless : deterministic 2560x1600@1.6 headless backend for fast CI & screenshot tests
//!
//! Crucial invariant: C wlroots callbacks NEVER invoke snabb directly!
//! Policy-relevant events are pushed into a bounded EventQueue and drained
//! cleanly on the Clojure main fiber after wl_event_loop_dispatch returns.
//! The 60 Hz output frame callback stays 100% inside pure Zig.
const std = @import("std");
const sys = @import("sys");
const posix = std.posix;
const c = @import("../c.zig").c;
const limits = @import("../limits.zig");
const wayland_socket = @import("../native/wayland_socket.zig");
const router_mod = @import("../input/router.zig");
const scene_mod = @import("../render/scene.zig");
const ui_mod = @import("../render/ui.zig");
const gpu_mod = @import("../render/gpu.zig");
const sgtg2_pool = @import("../render/sgtg2_pool.zig");
const roder_mod = @import("roder.zig");
const sched_focus_mod = @import("sched_focus.zig");
const ipc_mod = @import("../bridge/ipc.zig");
const dbus_mod = @import("../bridge/dbus.zig");
const greetd_mod = @import("../bridge/greetd.zig");
const ring_mod = @import("../ring.zig");
const touchpad_mod = @import("../input/touchpad.zig");
const evdev = @import("../input/evdev.zig");
const presence = @import("presence.zig");
const wl_hooks = @import("wl_hooks_malm.zig");

const types = @import("types.zig");
pub const BackendMode = types.BackendMode;
pub const EventKind = types.EventKind;
pub const Event = types.Event;
pub const ipc_payload_slots = types.ipc_payload_slots;
pub const ipc_payload_cap = types.ipc_payload_cap;
pub const IpcPayloadSlot = types.IpcPayloadSlot;
pub const EventQueue = types.EventQueue;

pub const Window = struct {
    used: bool = false,
    mapped: bool = false,
    id: u64 = 0,
    comp: *Compositor = undefined,
    toplevel: ?*c.wlr_xdg_toplevel = null,
    app_id: [64]u8 = @splat(0),
    app_id_len: usize = 0,
    title: [256]u8 = @splat(0),
    title_len: usize = 0,
    tag: [128]u8 = @splat(0),
    tag_len: usize = 0,
    last_w: i32 = 0,
    last_h: i32 = 0,
    /// Buffer size and xdg geometry of its last commit: when they change, what
    /// shows in its slot changes outside the new buffer's damage too.
    drawn: [6]i32 = @splat(0),
    /// Serial of the last size configure segel sent, to know whether one is in flight.
    last_serial: u32 = 0,
    /// Deferred preconfigure size for a window currently still visible while a
    /// layout barrier is pending to hide it; applied on flip in syncSuspendedStates.
    preconfig_w: i32 = 0,
    preconfig_h: i32 = 0,
    preconfig_fs: bool = false,
    has_preconfig: bool = false,
    /// Initial commit seen, initial configure not sent yet (Clojure sizes it).
    awaiting_initial: bool = false,
    created_ms: i64 = 0,
    /// When it mapped and when a frame first showed it placed (us; 0 = not yet):
    /// map-to-tiled latency, the time the person waits to see a new window.
    mapped_us: i64 = 0,
    shown_us: i64 = 0,

    l_map: c.wl_listener = std.mem.zeroes(c.wl_listener),
    l_unmap: c.wl_listener = std.mem.zeroes(c.wl_listener),
    l_commit: c.wl_listener = std.mem.zeroes(c.wl_listener),
    l_destroy: c.wl_listener = std.mem.zeroes(c.wl_listener),
    l_set_title: c.wl_listener = std.mem.zeroes(c.wl_listener),
    l_set_app_id: c.wl_listener = std.mem.zeroes(c.wl_listener),
    /// Its handles for taskbars and switchers while mapped (T399):
    /// ext-foreign-toplevel-list and wlr-foreign-toplevel-management.
    ftl_ext: ?*c.wlr_ext_foreign_toplevel_handle_v1 = null,
    ftl: ?*c.wlr_foreign_toplevel_handle_v1 = null,
    ftl_outputs: presence.Mask = 0,
    l_ftl_activate: c.wl_listener = std.mem.zeroes(c.wl_listener),
    l_ftl_close: c.wl_listener = std.mem.zeroes(c.wl_listener),
    l_ftl_fullscreen: c.wl_listener = std.mem.zeroes(c.wl_listener),
    l_req_fullscreen: c.wl_listener = std.mem.zeroes(c.wl_listener),
    l_req_maximize: c.wl_listener = std.mem.zeroes(c.wl_listener),
    l_new_subsurface: c.wl_listener = std.mem.zeroes(c.wl_listener),

    /// Server-side decoration object; its mode is sent once the surface is initialized.
    deco: ?*c.wlr_xdg_toplevel_decoration_v1 = null,
    l_deco_destroy: c.wl_listener = std.mem.zeroes(c.wl_listener),
    l_deco_mode: c.wl_listener = std.mem.zeroes(c.wl_listener),

    /// A size configure the client has not acked (and drawn) yet.
    pub fn configureInFlight(self: *const Window) bool {
        const tl = self.toplevel orelse return false;
        return self.last_serial != 0 and tl.*.base.*.current.configure_serial < self.last_serial;
    }

    /// The client's surface size (logical) differs from W x H by more than a pixel.
    pub fn sizeDiffers(self: *const Window, w: i32, h: i32) bool {
        const tl = self.toplevel orelse return false;
        const surf = tl.*.base.*.surface;
        const sw = surf.*.current.width;
        const sh = surf.*.current.height;
        if (sw <= 0 or sh <= 0) return false;
        return @abs(sw - w) > 1 or @abs(sh - h) > 1;
    }

    pub fn appIdSlice(self: *const Window) []const u8 {
        return self.app_id[0..self.app_id_len];
    }
    pub fn titleSlice(self: *const Window) []const u8 {
        return self.title[0..self.title_len];
    }
    pub fn tagSlice(self: *const Window) []const u8 {
        return self.tag[0..self.tag_len];
    }

    pub fn copyStr(dst: []u8, dst_len: *usize, src_c: [*c]const u8) void {
        if (src_c == null) {
            dst_len.* = 0;
            return;
        }
        const s = std.mem.span(src_c);
        const n = @min(s.len, dst.len);
        @memcpy(dst[0..n], s[0..n]);
        dst_len.* = n;
    }
};

pub const OutputSlot = struct {
    used: bool = false,
    comp: *Compositor = undefined,
    wlr_output: ?*c.wlr_output = null,
    overlay_layer: ?*c.wlr_output_layer = null,
    scale: f32 = limits.m1_scale,
    /// The laptop's own panel (eDP), which the lid turns off; in --nested and
    /// --headless the first output plays it.
    internal: bool = false,
    /// The scale this output has when it is the primary one (the panel's 1.6,
    /// or one picked from an external monitor's DPI).
    natural_scale: f32 = limits.m1_scale,
    l_frame: c.wl_listener = std.mem.zeroes(c.wl_listener),
    l_request_state: c.wl_listener = std.mem.zeroes(c.wl_listener),
    l_destroy: c.wl_listener = std.mem.zeroes(c.wl_listener),
    l_needs_frame: c.wl_listener = std.mem.zeroes(c.wl_listener),
    /// Someone other than segel wants a frame committed (a screencopy or
    /// image-copy client such as grim), damage or not.
    copy_wanted: bool = false,
};

pub const KeyboardSlot = struct {
    used: bool = false,
    comp: *Compositor = undefined,
    wlr_kbd: ?*c.wlr_keyboard = null,
    l_modifiers: c.wl_listener = std.mem.zeroes(c.wl_listener),
    l_key: c.wl_listener = std.mem.zeroes(c.wl_listener),
    l_destroy: c.wl_listener = std.mem.zeroes(c.wl_listener),
};

/// An xdg_popup: a right-click menu, a dropdown, a tooltip. segel configures
/// it (kept on the output, as sway does), draws it over its window
/// (render/gpu.zig) and sends it frame callbacks; when its window loses focus
/// it is dismissed with popup_done, as on sway, so a popup grab never outlives
/// a menu the person can see (T343).
pub const PopupSlot = struct {
    used: bool = false,
    comp: *Compositor = undefined,
    popup: ?*c.wlr_xdg_popup = null,
    /// The slot (logical x, y, w, h) of its window when segel last placed it:
    /// a reactive popup is placed again once that changes.
    placed_in: [4]i32 = .{ 0, 0, 0, 0 },
    l_commit: c.wl_listener = std.mem.zeroes(c.wl_listener),
    l_unmap: c.wl_listener = std.mem.zeroes(c.wl_listener),
    l_reposition: c.wl_listener = std.mem.zeroes(c.wl_listener),
    l_destroy: c.wl_listener = std.mem.zeroes(c.wl_listener),
    l_new_subsurface: c.wl_listener = std.mem.zeroes(c.wl_listener),
};

/// A wl_subsurface of a window, popup or layer surface, or of another
/// subsurface: Chrome draws its Views bubbles (the bookmark star's, site
/// info, the profile menu, the omnibox dropdown, the download bubble) in
/// one over its window. render/gpu.zig draws the tree with its window;
/// this slot damages the frame and schedules one when it commits on its own
/// (a desync subsurface's commit never reaches its window's, whose handler
/// damages only the window's rect) or goes away, as a popup's commit does (T363).
pub const SubsurfaceSlot = struct {
    used: bool = false,
    comp: *Compositor = undefined,
    sub: ?*c.wlr_subsurface = null,
    l_commit: c.wl_listener = std.mem.zeroes(c.wl_listener),
    l_unmap: c.wl_listener = std.mem.zeroes(c.wl_listener),
    l_destroy: c.wl_listener = std.mem.zeroes(c.wl_listener),
    l_new_subsurface: c.wl_listener = std.mem.zeroes(c.wl_listener),
};

/// A wlr-layer-shell surface: slurp's region picker, a bar, a launcher
/// (T353). segel puts it on the primary output from its anchors and margins
/// (exclusive zones are not honoured: the layout keeps the whole output),
/// configures it on its first commit and when its size changes, sends it
/// frame callbacks, draws the top and overlay layers over windows and segel's
/// own panels (render/gpu.zig), lets them take the pointer first, and gives
/// one that asks for exclusive keyboard interactivity the keyboard while it is
/// mapped. Background and bottom layers are configured but not drawn.
pub const LayerSlot = struct {
    used: bool = false,
    mapped: bool = false,
    comp: *Compositor = undefined,
    ls: ?*c.wlr_layer_surface_v1 = null,
    /// Layout position and configured size, logical px.
    x: i32 = 0,
    y: i32 = 0,
    w: u32 = 0,
    h: u32 = 0,
    l_commit: c.wl_listener = std.mem.zeroes(c.wl_listener),
    l_map: c.wl_listener = std.mem.zeroes(c.wl_listener),
    l_unmap: c.wl_listener = std.mem.zeroes(c.wl_listener),
    l_destroy: c.wl_listener = std.mem.zeroes(c.wl_listener),
    l_new_subsurface: c.wl_listener = std.mem.zeroes(c.wl_listener),

    /// Drawn and hit-tested above windows: the top and overlay layers.
    fn above(self: *const LayerSlot) bool {
        const ls = self.ls orelse return false;
        return self.used and self.mapped and ls.*.current.layer >= c.ZWLR_LAYER_SHELL_V1_LAYER_TOP;
    }
};

/// A zwp_pointer_constraints_v1 lock or confinement (a game, Blender, a page
/// in Pointer Lock). It holds while its surface has the pointer.
pub const ConstraintSlot = struct {
    used: bool = false,
    comp: *Compositor = undefined,
    pc: ?*c.wlr_pointer_constraint_v1 = null,
    l_destroy: c.wl_listener = std.mem.zeroes(c.wl_listener),
    l_set_region: c.wl_listener = std.mem.zeroes(c.wl_listener),
};

/// A zwp_keyboard_shortcuts_inhibitor_v1 (a remote desktop, a VM): while its
/// surface has the keyboard, segel's bindings go to it (router.processInhibited).
pub const ShortcutsSlot = struct {
    used: bool = false,
    comp: *Compositor = undefined,
    inh: ?*c.wlr_keyboard_shortcuts_inhibitor_v1 = null,
    l_destroy: c.wl_listener = std.mem.zeroes(c.wl_listener),
};

/// An xdg-activation-v1 token, with whether its surface had the keyboard
/// when it was made (presence.activation).
pub const TokenSlot = struct {
    used: bool = false,
    token: ?*c.wlr_xdg_activation_token_v1 = null,
    from_focused: bool = false,
    l_destroy: c.wl_listener = std.mem.zeroes(c.wl_listener),
};

/// An idle-inhibit-unstable-v1 inhibitor (mpv, a playing video in Chrome).
/// It counts while its surface shows (presence.zig).
pub const InhibitorSlot = struct {
    used: bool = false,
    comp: *Compositor = undefined,
    inh: ?*c.wlr_idle_inhibitor_v1 = null,
    l_destroy: c.wl_listener = std.mem.zeroes(c.wl_listener),
};

/// A libinput touchpad, kept so a new (set-touchpad! ...) reaches it.
pub const TouchpadSlot = struct {
    used: bool = false,
    dev: ?*c.wlr_input_device = null,
    l_destroy: c.wl_listener = std.mem.zeroes(c.wl_listener),
};

pub const SwitchSlot = struct {
    used: bool = false,
    comp: *Compositor = undefined,
    wlr_switch: ?*c.wlr_switch = null,
    l_toggle: c.wl_listener = std.mem.zeroes(c.wl_listener),
    l_destroy: c.wl_listener = std.mem.zeroes(c.wl_listener),
};

/// linux/input-event-codes.h: the first mouse button (BTN_LEFT).
const BTN_MOUSE: u32 = 0x110;

fn addListener(sig: *c.wl_signal, listener: *c.wl_listener, notify: c.wl_notify_func_t) void {
    listener.notify = notify;
    c.wl_signal_add(sig, listener);
}

fn removeListener(listener: *c.wl_listener) void {
    if (listener.link.prev != null and listener.link.next != null) {
        c.wl_list_remove(&listener.link);
        listener.link.prev = null;
        listener.link.next = null;
    }
}

fn nowMs() i64 {
    return @intCast(@divTrunc(sys.nanoTimestamp(), 1_000_000));
}

fn isInternalName(name: []const u8) bool {
    return std.mem.startsWith(u8, name, "eDP") or std.mem.startsWith(u8, name, "LVDS") or std.mem.startsWith(u8, name, "DSI");
}

/// A scale for an external monitor from its DPI (about 110 dpi per 1.0, in
/// quarter steps, 1 to 2); by resolution when it reports no size.
fn autoScale(out: *c.wlr_output) f32 {
    var w: i32 = out.width;
    if (c.wlr_output_preferred_mode(out)) |m| w = m.*.width;
    if (out.phys_width > 0 and w > 0) {
        const dpi = @as(f32, @floatFromInt(w)) / (@as(f32, @floatFromInt(out.phys_width)) / 25.4);
        return std.math.clamp(@round(dpi / 110.0 * 4.0) / 4.0, 1.0, 2.0);
    }
    return if (w >= 3840) 1.5 else 1.0;
}

fn nowUs() i64 {
    return @intCast(@divTrunc(sys.nanoTimestamp(), 1_000));
}

pub const Compositor = struct {
    running: bool = false,
    mode: BackendMode = .auto,

    display: ?*c.wl_display = null,
    event_loop: ?*c.wl_event_loop = null,
    backend: ?*c.wlr_backend = null,
    session: ?*c.wlr_session = null,
    renderer: ?*c.wlr_renderer = null,
    /// scheduleDamaged is asking wlroots for a frame (onOutputNeedsFrame).
    own_schedule: bool = false,
    allocator: ?*c.wlr_allocator = null,
    linux_dmabuf: ?*c.wlr_linux_dmabuf_v1 = null,
    scanout_feedback_surf: ?*c.wlr_surface = null,
    cursor_surface: ?*c.wlr_surface = null,
    l_cursor_surf_destroy: c.wl_listener = std.mem.zeroes(c.wl_listener),

    compositor: ?*c.wlr_compositor = null,
    output_layout: ?*c.wlr_output_layout = null,
    xdg_shell: ?*c.wlr_xdg_shell = null,
    xdg_tag_mgr: ?*c.wlr_xdg_toplevel_tag_manager_v1 = null,
    xdg_deco_mgr: ?*c.wlr_xdg_decoration_manager_v1 = null,
    xdg_activation: ?*c.wlr_xdg_activation_v1 = null,
    layer_shell: ?*c.wlr_layer_shell_v1 = null,
    seat: ?*c.wlr_seat = null,
    cursor: ?*c.wlr_cursor = null,
    xcursor_mgr: ?*c.wlr_xcursor_manager = null,
    cursor_shape_mgr: ?*c.wlr_cursor_shape_manager_v1 = null,
    v_kbd_mgr: ?*c.wlr_virtual_keyboard_manager_v1 = null,
    v_ptr_mgr: ?*c.wlr_virtual_pointer_manager_v1 = null,
    /// zwp_pointer_gestures_v1: touchpad swipe, pinch and hold, forwarded to the
    /// client under the pointer (pinch is how Chrome and viewers zoom).
    gestures: ?*c.wlr_pointer_gestures_v1 = null,
    session_lock_mgr: ?*c.wlr_session_lock_manager_v1 = null,
    /// ext-idle-notify-v1: wlroots runs the timers; segel reports activity
    /// and whether an inhibitor holds idle off.
    idle_notifier: ?*c.wlr_idle_notifier_v1 = null,
    idle_inhibit_mgr: ?*c.wlr_idle_inhibit_manager_v1 = null,
    l_new_inhibitor: c.wl_listener = std.mem.zeroes(c.wl_listener),
    inhibitors: [limits.idle_inhibitors_max]InhibitorSlot = @splat(.{}),
    idle_inhibited: bool = false,
    relative_mgr: ?*c.wlr_relative_pointer_manager_v1 = null,
    constraints_mgr: ?*c.wlr_pointer_constraints_v1 = null,
    l_new_constraint: c.wl_listener = std.mem.zeroes(c.wl_listener),
    constraints: [16]ConstraintSlot = @splat(.{}),
    active_constraint: ?*c.wlr_pointer_constraint_v1 = null,
    shortcuts_mgr: ?*c.wlr_keyboard_shortcuts_inhibit_manager_v1 = null,
    l_new_shortcuts: c.wl_listener = std.mem.zeroes(c.wl_listener),
    shortcuts: [16]ShortcutsSlot = @splat(.{}),
    /// wlr-output-power-management (DPMS): an idle daemon turns outputs off.
    output_power_mgr: ?*c.wlr_output_power_manager_v1 = null,
    l_output_power_set_mode: c.wl_listener = std.mem.zeroes(c.wl_listener),
    /// xdg-system-bell: a terminal's bell marks its window urgent.
    system_bell: ?*c.wlr_xdg_system_bell_v1 = null,
    l_bell_ring: c.wl_listener = std.mem.zeroes(c.wl_listener),
    ext_toplevel_list: ?*c.wlr_ext_foreign_toplevel_list_v1 = null,
    ftl_mgr: ?*c.wlr_foreign_toplevel_manager_v1 = null,
    l_new_token: c.wl_listener = std.mem.zeroes(c.wl_listener),
    tokens: [32]TokenSlot = @splat(.{}),

    socket_name_buf: [64]u8 = @splat(0),
    socket_name_len: usize = 0,

    next_win_id: u64 = 1,
    focused_win_id: u64 = 0,
    cursor_last_move_ms: i64 = 0,
    cursor_hidden: bool = false,
    cursor_initialized: bool = false,
    /// One-shot session-log lines for diagnosing the pointer on bare metal.
    logged_first_motion: bool = false,
    logged_first_button: bool = false,
    logged_first_gesture: bool = false,
    /// The session bus is wanted (not in plain headless tests); `dbus` reconnects as needed.
    dbus_wanted: bool = false,

    windows: [limits.windows_max]Window = @splat(.{}),
    popups: [limits.popups_max]PopupSlot = @splat(.{}),
    subsurfaces: [limits.subsurfaces_max]SubsurfaceSlot = @splat(.{}),
    subsurfaces_full_logged: bool = false,
    layers: [limits.layers_max]LayerSlot = @splat(.{}),
    /// Buttons whose press went to segel's own UI (tab bar, palette): their
    /// release goes there too, never to a client that saw no press.
    ui_buttons: u8 = 0,
    /// Layout position of the surface that took the first held button's
    /// press (its surface-local origin), for motion during the implicit grab.
    down_ox: f64 = 0,
    down_oy: f64 = 0,
    outputs: [limits.outputs_max]OutputSlot = @splat(.{}),
    keyboards: [16]KeyboardSlot = @splat(.{}),
    switches: [8]SwitchSlot = @splat(.{}),
    touchpads: [8]TouchpadSlot = @splat(.{}),
    /// Tap to click, drag and disable-while-typing, from init.clj.
    touchpad: touchpad_mod.Config = .{},

    router: router_mod.Router = .{},
    scene: scene_mod.Scene = .{},
    /// Staged UI tree held behind the active layout barrier so tab bars and
    /// pills flip on the exact same frame as the windows they describe.
    staged_ui_tree: ui_mod.UiTree = .{},
    has_staged_ui: bool = false,
    /// Deferred visual activation (xdg_toplevel.activated + foreign-toplevel)
    /// while a layout barrier is pending: keyboard routing switches immediately
    /// while visual focus flips atomically with the scene.
    staged_visual_focus: u64 = 0,
    has_staged_focus: bool = false,
    lid_closed: bool = false,
    /// The fractional scale clients are told: the primary output's.
    client_scale: f32 = 0,
    gpu: gpu_mod.GpuRenderer = .{},
    roder: roder_mod.RoderClient = .{},
    sched_focus: sched_focus_mod.SchedFocus = .{},
    ipc: ipc_mod.IpcServer = .{},
    ipc_payloads: [ipc_payload_slots]IpcPayloadSlot = @splat(.{}),
    dbus: dbus_mod.DbusNotifications = .{},
    /// `segel --greeter`: set before init. No control socket and no D-Bus
    /// (nothing may read the keys typed into it), and greetd's socket instead.
    greeter: bool = false,
    greetd: greetd_mod.Client = .{},
    greetd_src: ?*c.wl_event_source = null,
    /// The control socket's fds on the event loop, so a connection or a
    /// request wakes the step at once rather than after its timeout (16 ms
    /// in segel.main's loop). The loop holds a dup of each fd (libwayland).
    ipc_listen_src: ?*c.wl_event_source = null,
    ipc_client_src: [limits.ipc_clients_max]?*c.wl_event_source = @splat(null),
    /// Which client fd (and connection) each source watches; -1 for none.
    ipc_client_fd: [limits.ipc_clients_max]posix.fd_t = @splat(-1),
    ipc_client_gen: [limits.ipc_clients_max]u32 = @splat(0),
    events: EventQueue = .{},
    /// ipc_eval events queued and not yet handed to Clojure.
    ipc_queued: usize = 0,

    // Global wlroots signal listeners
    l_new_output: c.wl_listener = std.mem.zeroes(c.wl_listener),
    l_new_input: c.wl_listener = std.mem.zeroes(c.wl_listener),
    l_new_toplevel: c.wl_listener = std.mem.zeroes(c.wl_listener),
    l_new_popup: c.wl_listener = std.mem.zeroes(c.wl_listener),
    l_new_layer: c.wl_listener = std.mem.zeroes(c.wl_listener),
    l_set_tag: c.wl_listener = std.mem.zeroes(c.wl_listener),
    l_new_deco: c.wl_listener = std.mem.zeroes(c.wl_listener),
    l_req_activate: c.wl_listener = std.mem.zeroes(c.wl_listener),
    l_req_set_selection: c.wl_listener = std.mem.zeroes(c.wl_listener),
    l_req_set_cursor: c.wl_listener = std.mem.zeroes(c.wl_listener),
    l_req_cursor_shape: c.wl_listener = std.mem.zeroes(c.wl_listener),
    l_cursor_motion: c.wl_listener = std.mem.zeroes(c.wl_listener),
    l_cursor_motion_abs: c.wl_listener = std.mem.zeroes(c.wl_listener),
    l_cursor_button: c.wl_listener = std.mem.zeroes(c.wl_listener),
    l_cursor_axis: c.wl_listener = std.mem.zeroes(c.wl_listener),
    l_cursor_frame: c.wl_listener = std.mem.zeroes(c.wl_listener),
    l_new_vkbd: c.wl_listener = std.mem.zeroes(c.wl_listener),
    l_new_vptr: c.wl_listener = std.mem.zeroes(c.wl_listener),
    l_swipe_begin: c.wl_listener = std.mem.zeroes(c.wl_listener),
    l_swipe_update: c.wl_listener = std.mem.zeroes(c.wl_listener),
    l_swipe_end: c.wl_listener = std.mem.zeroes(c.wl_listener),
    l_pinch_begin: c.wl_listener = std.mem.zeroes(c.wl_listener),
    l_pinch_update: c.wl_listener = std.mem.zeroes(c.wl_listener),
    l_pinch_end: c.wl_listener = std.mem.zeroes(c.wl_listener),
    l_hold_begin: c.wl_listener = std.mem.zeroes(c.wl_listener),
    l_hold_end: c.wl_listener = std.mem.zeroes(c.wl_listener),

    pub fn socketName(self: *const Compositor) []const u8 {
        return self.socket_name_buf[0..self.socket_name_len];
    }

    pub fn init(self: *Compositor, mode: BackendMode, head_w: i32, head_h: i32, scale: f32) !void {
        self.next_win_id = 1;
        self.touchpad = .{};
        self.sched_focus = .{ .disabled = mode == .headless or mode == .sim };
        self.scene.full_damage = true;
        self.scene.blur_enabled = true;
        self.scene.blur_passes = 2;
        self.scene.blur_offset = 2.0;
        self.scene.corner_radius = 11.0;
        // comp lives in zeroed static bytes (natives.comp_bytes): set defaults here.
        self.scene.resetVisuals();
        self.scene.barrier_timeout_ms = limits.barrier_timeout_ms;
        self.ipc.listen_fd = -1;
        for (&self.ipc.clients) |*cl| cl.fd = -1;
        self.greetd = .{};
        self.greetd_src = null;
        self.dbus.next_id = 1;
        self.mode = mode;
        c.wlr_log_init(if (sys.getenv("SEGEL_WLR_DEBUG") != null) c.WLR_DEBUG else c.WLR_ERROR, null);
        self.gpu.init();

        const kw_path = roder_mod.socketPath(mode, sys.getenv("RODER_SOCKET"), sys.getenv("WAYLAND_DISPLAY") != null);
        self.roder = roder_mod.RoderClient.init(kw_path);

        const had_outer_wayland = (sys.getenv("WAYLAND_DISPLAY") != null);

        const display = c.wl_display_create() orelse return error.WaylandDisplayFailed;
        self.display = display;
        const loop = c.wl_display_get_event_loop(display) orelse return error.EventLoopFailed;
        self.event_loop = loop;

        // Output layers (the video and cursor on the overlay plane, render/plane.zig)
        // go through libliftoff, which wlroots 0.20 uses only when asked; without it
        // no layer is ever accepted. WLR_DRM_FORCE_LIBLIFTOFF=0 in the environment
        // keeps wlroots' plain atomic interface.
        _ = c.setenv("WLR_DRM_FORCE_LIBLIFTOFF", "1", 0);
        const backend = switch (mode) {
            .headless, .sim => c.wlr_headless_backend_create(loop),
            .nested => c.wlr_wl_backend_create(loop, null),
            .auto => c.wlr_backend_autocreate(loop, &self.session),
        } orelse return error.BackendFailed;
        self.backend = backend;

        const renderer = c.wlr_renderer_autocreate(backend) orelse return error.RendererFailed;
        self.renderer = renderer;
        _ = c.wlr_renderer_init_wl_shm(renderer, display);
        if (c.wlr_renderer_get_texture_formats(renderer, c.WLR_BUFFER_CAP_DMABUF) != null and
            c.wlr_renderer_get_drm_fd(renderer) >= 0)
        {
            self.linux_dmabuf = c.wlr_linux_dmabuf_v1_create_with_renderer(display, 4, renderer);
        }

        const alloc = c.wlr_allocator_autocreate(backend, renderer) orelse return error.AllocatorFailed;
        self.allocator = alloc;

        // Core Wayland & 2026 protocol stack
        self.compositor = c.wlr_compositor_create(display, 6, renderer);
        _ = c.wlr_subcompositor_create(display);
        _ = c.wlr_data_device_manager_create(display);
        _ = c.wlr_data_control_manager_v1_create(display);
        _ = c.wlr_ext_data_control_manager_v1_create(display, 1);
        _ = c.wlr_primary_selection_v1_device_manager_create(display);
        _ = c.wlr_fractional_scale_manager_v1_create(display, 1);
        _ = c.wlr_viewporter_create(display);
        _ = c.wlr_single_pixel_buffer_manager_v1_create(display);
        _ = c.wlr_presentation_create(display, backend, 2);
        _ = c.wlr_screencopy_manager_v1_create(display);
        _ = c.wlr_ext_image_copy_capture_manager_v1_create(display, 1);
        _ = c.wlr_ext_output_image_capture_source_manager_v1_create(display, 1);
        _ = c.wlr_text_input_manager_v3_create(display);
        self.idle_notifier = c.wlr_idle_notifier_v1_create(display);
        if (c.wlr_idle_inhibit_v1_create(display)) |im| {
            self.idle_inhibit_mgr = im;
            addListener(&im.*.events.new_inhibitor, &self.l_new_inhibitor, onNewInhibitor);
        }
        self.relative_mgr = c.wlr_relative_pointer_manager_v1_create(display);
        if (c.wlr_pointer_constraints_v1_create(display)) |pcm| {
            self.constraints_mgr = pcm;
            addListener(&pcm.*.events.new_constraint, &self.l_new_constraint, onNewConstraint);
        }
        if (c.wlr_output_power_manager_v1_create(display)) |opm| {
            self.output_power_mgr = opm;
            addListener(&opm.*.events.set_mode, &self.l_output_power_set_mode, onOutputPowerSetMode);
        }
        self.ext_toplevel_list = c.wlr_ext_foreign_toplevel_list_v1_create(display, 1);
        self.ftl_mgr = c.wlr_foreign_toplevel_manager_v1_create(display);
        if (c.wlr_xdg_system_bell_v1_create(display, 1)) |bell| {
            self.system_bell = bell;
            addListener(&bell.*.events.ring, &self.l_bell_ring, onBellRing);
        }
        if (c.wlr_keyboard_shortcuts_inhibit_v1_create(display)) |km| {
            self.shortcuts_mgr = km;
            addListener(&km.*.events.new_inhibitor, &self.l_new_shortcuts, onNewShortcutsInhibitor);
        }

        // Explicit sync (linux-drm-syncobj-v1) when renderer supports timelines on Mesa 26 AGX.
        const drm_fd = c.wlr_renderer_get_drm_fd(renderer);
        if (drm_fd >= 0 and renderer.*.features.timeline) {
            _ = c.wlr_linux_drm_syncobj_manager_v1_create(display, 1, drm_fd);
        }
        // wp_color_representation_v1: a video says its YCbCr coefficients and
        // range, and only BT.709 limited (or unset) goes on the overlay plane,
        // whose conversion is fixed at that (render/plane.zig).
        _ = c.wlr_color_representation_manager_v1_create_with_renderer(display, 1, renderer);

        // Output layout + XDG output
        const ol = c.wlr_output_layout_create(display) orelse return error.OutputLayoutFailed;
        self.output_layout = ol;
        _ = c.wlr_xdg_output_manager_v1_create(display, ol);

        // XDG Shell v7 + Toplevel Tag v1 + Server-side decoration + Activation
        const xdg = c.wlr_xdg_shell_create(display, 7) orelse return error.XdgShellFailed;
        self.xdg_shell = xdg;
        addListener(&xdg.*.events.new_toplevel, &self.l_new_toplevel, onNewToplevel);
        addListener(&xdg.*.events.new_popup, &self.l_new_popup, onNewPopup);

        if (c.wlr_xdg_toplevel_tag_manager_v1_create(display, 1)) |tm| {
            self.xdg_tag_mgr = tm;
            addListener(&tm.*.events.set_tag, &self.l_set_tag, onSetToplevelTag);
        }
        if (c.wlr_xdg_decoration_manager_v1_create(display)) |dm| {
            self.xdg_deco_mgr = dm;
            addListener(&dm.*.events.new_toplevel_decoration, &self.l_new_deco, onNewDecoration);
        }
        if (c.wlr_xdg_activation_v1_create(display)) |act| {
            self.xdg_activation = act;
            addListener(&act.*.events.request_activate, &self.l_req_activate, onRequestActivate);
            addListener(&act.*.events.new_token, &self.l_new_token, onNewToken);
        }
        const lsh = c.wlr_layer_shell_v1_create(display, 4) orelse return error.LayerShellFailed;
        self.layer_shell = lsh;
        addListener(&lsh.*.events.new_surface, &self.l_new_layer, onNewLayer);
        self.session_lock_mgr = c.wlr_session_lock_manager_v1_create(display);

        // Seat + Hardware Cursor + Adwaita XCursor + cursor-shape-v1
        const seat = c.wlr_seat_create(display, "seat0") orelse return error.SeatFailed;
        self.seat = seat;
        self.updateSeatCaps();
        addListener(&seat.*.events.request_set_selection, &self.l_req_set_selection, onRequestSetSelection);
        addListener(&seat.*.events.request_set_cursor, &self.l_req_set_cursor, onRequestSetCursor);

        const cur = c.wlr_cursor_create() orelse return error.CursorFailed;
        self.cursor = cur;
        c.wlr_cursor_attach_output_layout(cur, ol);
        const xcursor_theme: [*c]const u8 = if (sys.getenv("XCURSOR_THEME")) |t| t.ptr else "Adwaita";
        const xcursor_size: u32 = if (sys.getenv("XCURSOR_SIZE")) |s|
            std.fmt.parseInt(u32, s, 10) catch 20
        else
            20;
        self.xcursor_mgr = c.wlr_xcursor_manager_create(xcursor_theme, xcursor_size);
        if (self.xcursor_mgr) |mgr| {
            _ = c.wlr_xcursor_manager_load(mgr, 1.0);
            _ = c.wlr_xcursor_manager_load(mgr, limits.m1_scale);
        }
        if (c.wlr_cursor_shape_manager_v1_create(display, 2)) |csm| {
            self.cursor_shape_mgr = csm;
            addListener(&csm.*.events.request_set_shape, &self.l_req_cursor_shape, onRequestCursorShape);
        }
        addListener(&cur.*.events.motion, &self.l_cursor_motion, onCursorMotion);
        addListener(&cur.*.events.motion_absolute, &self.l_cursor_motion_abs, onCursorMotionAbs);
        addListener(&cur.*.events.button, &self.l_cursor_button, onCursorButton);
        addListener(&cur.*.events.axis, &self.l_cursor_axis, onCursorAxis);
        addListener(&cur.*.events.frame, &self.l_cursor_frame, onCursorFrame);
        self.gestures = c.wlr_pointer_gestures_v1_create(display);
        addListener(&cur.*.events.swipe_begin, &self.l_swipe_begin, onSwipeBegin);
        addListener(&cur.*.events.swipe_update, &self.l_swipe_update, onSwipeUpdate);
        addListener(&cur.*.events.swipe_end, &self.l_swipe_end, onSwipeEnd);
        addListener(&cur.*.events.pinch_begin, &self.l_pinch_begin, onPinchBegin);
        addListener(&cur.*.events.pinch_update, &self.l_pinch_update, onPinchUpdate);
        addListener(&cur.*.events.pinch_end, &self.l_pinch_end, onPinchEnd);
        addListener(&cur.*.events.hold_begin, &self.l_hold_begin, onHoldBegin);
        addListener(&cur.*.events.hold_end, &self.l_hold_end, onHoldEnd);

        // Virtual keyboard & pointer (for wtype & headless E2E tests)
        if (c.wlr_virtual_keyboard_manager_v1_create(display)) |vk| {
            self.v_kbd_mgr = vk;
            addListener(&vk.*.events.new_virtual_keyboard, &self.l_new_vkbd, onNewVirtualKbd);
        }
        if (c.wlr_virtual_pointer_manager_v1_create(display)) |vp| {
            self.v_ptr_mgr = vp;
            addListener(&vp.*.events.new_virtual_pointer, &self.l_new_vptr, onNewVirtualPtr);
        }

        // Backend listeners
        addListener(&backend.*.events.new_output, &self.l_new_output, onNewOutput);
        addListener(&backend.*.events.new_input, &self.l_new_input, onNewInput);

        // Open Wayland display socket before starting backend. A segel that segel-session
        // started again takes back its predecessor's name while it is free: Kaj, the shells
        // in it and every program started since carry that WAYLAND_DISPLAY and reconnect to
        // it, where the first free name could be another one.
        const display_kind: []const u8 = if (mode == .auto and !had_outer_wayland) "session" else @tagName(mode);
        const xdg_rt = sys.getenv("XDG_RUNTIME_DIR");
        var prev_buf: [64]u8 = @splat(0);
        const prev: ?[:0]const u8 = if (xdg_rt != null and sys.getenv("SEGEL_RESTARTED") != null) wayland_socket.recorded(xdg_rt.?, display_kind, &prev_buf) else null;
        const sock_c: [*:0]const u8 = if (prev != null and c.wl_display_add_socket(display, prev.?.ptr) == 0)
            prev.?.ptr
        else
            c.wl_display_add_socket_auto(display) orelse return error.SocketFailed;
        const sock_s = std.mem.span(sock_c);
        if (xdg_rt) |d| wayland_socket.record(d, display_kind, sock_s);
        const sn = @min(sock_s.len, self.socket_name_buf.len - 1);
        @memcpy(self.socket_name_buf[0..sn], sock_s[0..sn]);
        self.socket_name_buf[sn] = 0;
        self.socket_name_len = sn;
        self.gpu.termgrid.init(self.socket_name_buf[0..sn]);
        self.gpu.sgtg2.init(self.socket_name_buf[0..sn], .{
            .ctx = @ptrCast(c.wl_display_get_event_loop(display)),
            .addFd = wlSgtg2AddFd,
            .removeFd = wlSgtg2RemoveFd,
        });

        if (!c.wlr_backend_start(backend)) return error.BackendStartFailed;

        // Create default output in headless or nested mode.
        if (mode == .headless) {
            const out = c.wlr_headless_add_output(backend, @intCast(head_w), @intCast(head_h));
            if (out != null) self.configureOutputScale(out, scale);
        } else if (mode == .nested) {
            const out = c.wlr_wl_output_create(backend);
            if (out != null) {
                c.wlr_wl_output_set_title(out, "segel (nested)");
                c.wlr_wl_output_set_app_id(out, "dev.engstrand.Segel");
                self.configureOutputScale(out, scale);
            }
        }

        // Start IPC control socket ($SEGEL_LISTEN_SOCKET or $XDG_RUNTIME_DIR/segel-<wayland>.sock).
        // Never reuse an inherited $SEGEL_SOCKET (which belongs to an outer compositor session
        // and would be unlinked when a nested or headless test segel starts/stops).
        var ipc_buf: [256]u8 = undefined;
        const ipc_path = if (sys.getenv("SEGEL_LISTEN_SOCKET")) |p|
            p
        else blk: {
            const rt_dir = sys.getenv("XDG_RUNTIME_DIR") orelse "/tmp";
            break :blk std.fmt.bufPrint(&ipc_buf, "{s}/segel-{s}.sock", .{ rt_dir, self.socketName() }) catch "/tmp/segel.sock";
        };
        if (!self.greeter) self.ipc.start(ipc_path) catch {};
        if (self.ipc.listen_fd >= 0) {
            self.ipc_listen_src = c.wl_event_loop_add_fd(loop, self.ipc.listen_fd, c.WL_EVENT_READABLE, onIpcReadable, self);
        }

        // Export session environment so spawned apps and scripts connect to segel
        // rather than inheriting an outer Hyprland/Sway session (or none at all).
        const mode_str: [*c]const u8 = switch (mode) {
            .headless => "headless",
            .sim => "sim",
            .nested => "nested",
            .auto => if (had_outer_wayland) "nested" else "session",
        };
        _ = c.setenv("SEGEL_MODE", mode_str, 1);
        _ = c.setenv("WAYLAND_DISPLAY", @ptrCast(&self.socket_name_buf[0]), 1);
        if (self.ipc.path_len > 0) {
            _ = c.setenv("SEGEL_SOCKET", @ptrCast(&self.ipc.path_buf[0]), 1);
        }
        _ = c.setenv("XDG_CURRENT_DESKTOP", "segel", 1);
        _ = c.setenv("XDG_SESSION_TYPE", "wayland", 1);
        _ = c.unsetenv("HYPRLAND_INSTANCE_SIGNATURE");
        _ = c.unsetenv("SWAYSOCK");

        // Start D-Bus notification daemon unless headless/sim test disables it (SEGEL_DBUS=1 enables in headless).
        self.dbus_wanted = !self.greeter and ((mode != .headless and mode != .sim) or sys.getenv("SEGEL_DBUS") != null);

        self.cursor_last_move_ms = nowMs();
        self.running = true;
    }

    pub fn deinit(self: *Compositor) void {
        self.running = false;
        self.sched_focus.deinit();
        self.dbus.close();
        self.ipcUnwatchAll();
        self.ipc.stop();
        self.greetdClose();
        removeListener(&self.l_new_output);
        removeListener(&self.l_new_input);
        removeListener(&self.l_new_toplevel);
        removeListener(&self.l_new_popup);
        removeListener(&self.l_new_layer);
        removeListener(&self.l_set_tag);
        removeListener(&self.l_new_deco);
        removeListener(&self.l_req_activate);
        removeListener(&self.l_new_token);
        for (&self.tokens) |*slot| {
            if (slot.used) removeListener(&slot.l_destroy);
            slot.* = .{};
        }
        removeListener(&self.l_req_set_selection);
        removeListener(&self.l_req_set_cursor);
        removeListener(&self.l_req_cursor_shape);
        removeListener(&self.l_cursor_motion);
        removeListener(&self.l_cursor_motion_abs);
        removeListener(&self.l_cursor_button);
        removeListener(&self.l_cursor_axis);
        removeListener(&self.l_cursor_frame);
        removeListener(&self.l_swipe_begin);
        removeListener(&self.l_swipe_update);
        removeListener(&self.l_swipe_end);
        removeListener(&self.l_pinch_begin);
        removeListener(&self.l_pinch_update);
        removeListener(&self.l_pinch_end);
        removeListener(&self.l_hold_begin);
        removeListener(&self.l_hold_end);
        removeListener(&self.l_new_vkbd);
        removeListener(&self.l_new_vptr);
        removeListener(&self.l_new_inhibitor);
        for (&self.inhibitors) |*slot| {
            if (slot.used) removeListener(&slot.l_destroy);
            slot.* = .{};
        }
        for (&self.windows) |*w| {
            if (w.used) ftlDestroy(w);
        }
        removeListener(&self.l_new_constraint);
        for (&self.constraints) |*slot| {
            if (slot.used) {
                removeListener(&slot.l_destroy);
                removeListener(&slot.l_set_region);
            }
            slot.* = .{};
        }
        self.active_constraint = null;
        removeListener(&self.l_output_power_set_mode);
        removeListener(&self.l_bell_ring);
        removeListener(&self.l_new_shortcuts);
        for (&self.shortcuts) |*slot| {
            if (slot.used) removeListener(&slot.l_destroy);
            slot.* = .{};
        }
        for (&self.outputs) |*slot| {
            if (slot.used) {
                removeListener(&slot.l_frame);
                removeListener(&slot.l_request_state);
                removeListener(&slot.l_destroy);
                removeListener(&slot.l_needs_frame);
                if (slot.overlay_layer) |layer| {
                    c.wlr_output_layer_destroy(layer);
                    slot.overlay_layer = null;
                }
                slot.used = false;
            }
        }
        removeListener(&self.l_cursor_surf_destroy);
        self.cursor_surface = null;
        self.scanout_feedback_surf = null;
        for (&self.keyboards) |*slot| {
            if (slot.used) {
                removeListener(&slot.l_modifiers);
                removeListener(&slot.l_key);
                removeListener(&slot.l_destroy);
                slot.used = false;
            }
        }
        for (&self.switches) |*slot| {
            if (slot.used) {
                removeListener(&slot.l_toggle);
                removeListener(&slot.l_destroy);
                slot.used = false;
            }
        }
        for (&self.touchpads) |*slot| {
            if (slot.used) {
                removeListener(&slot.l_destroy);
                slot.used = false;
                slot.dev = null;
            }
        }
        for (&self.popups) |*slot| {
            if (slot.used) releasePopup(slot);
        }
        if (self.display) |d| {
            c.wl_display_destroy_clients(d);
            c.wl_display_destroy(d);
            self.display = null;
        }
        self.gpu.deinit();
    }

    /// Single non-blocking step of the Wayland + IPC + D-Bus + barrier loop.
    pub fn step(self: *Compositor, timeout_ms: i32) void {
        if (!self.running) return;
        const display = self.display orelse return;
        const loop = self.event_loop orelse return;

        // Work left from the last step (events not yet handed to Clojure,
        // IPC requests held back, a reply part-written): poll, do not wait.
        var wait: i32 = if (self.events.len() > 0 or self.ipc.busy) 0 else timeout_ms;
        // Wake for a waiting layout's deadline, not up to a step later.
        if (self.scene.msUntilDeadline(nowMs())) |left| wait = @min(wait, @as(i32, @intCast(@min(left + 1, 1000))));
        c.wl_display_flush_clients(display);
        // A client closed since the last step (a reply between steps) must
        // lose the loop's dup of its fd before waiting, or it never sees EOF.
        self.ipcWatch();
        _ = c.wl_event_loop_dispatch(loop, wait);
        c.wl_display_flush_clients(display);

        // Drain IPC control socket
        const now = nowMs();
        self.ipc.acceptPending(now);
        self.ipc.drainClients(self, onIpcLine, now);
        self.ipcWatch();
        if (self.gpu.sgtg2.step()) {
            const topo = self.gpu.sgtg2.takeTopologyChanged();
            if (topo or self.gpu.sgtg2.hasUnboundSurface()) {
                for (&self.windows) |*w| {
                    if (!w.used) continue;
                    if (w.tag_len > 0) self.gpu.sgtg2.bindWindow(w.id, 0, w.tagSlice());
                    if (w.title_len > 0) self.gpu.sgtg2.bindWindow(w.id, 0, w.titleSlice());
                }
            }
            if (topo) {
                self.scheduleAllOutputs();
            } else {
                const scale: f32 = if (self.client_scale > 0) self.client_scale else limits.m1_scale;
                const pad: i32 = 2;
                var any_visible = false;
                for (self.scene.active_wins[0..self.scene.active_len]) |pw| {
                    if (!self.gpu.sgtg2.hasNeedsRepaint(pw.win_id)) continue;
                    const slot = scene_mod.Rect{
                        .x = scene_mod.toPhysical(@floatFromInt(pw.x), scale) - pad,
                        .y = scene_mod.toPhysical(@floatFromInt(pw.y), scale) - pad,
                        .w = scene_mod.toPhysical(@floatFromInt(pw.w), scale) + 2 * pad,
                        .h = scene_mod.toPhysical(@floatFromInt(pw.h), scale) + 2 * pad,
                    };
                    if (pw.glass) self.scene.addOwnDamage(pw.win_id, slot) else self.scene.addDamage(slot);
                    any_visible = true;
                }
                if (any_visible) self.scheduleDamaged();
            }
        }
        self.drainGreetd();

        // D-Bus notifications: (re)connects while the bus is down, serves it while owned.
        if (self.dbus_wanted) {
            self.dbus.tick(now, @ptrCast(self), onDbusNotification, onDbusNotificationClose);
        }

        self.initialConfigureFallback(now);

        // Check atomic configure-serial barrier timeout (scene.barrier_timeout_ms)
        if (self.scene.checkBarrierTimeout(now)) {
            self.scene.perf.last_flip_wait_us = nowUs() - self.scene.perf.staged_at_us;
            self.applyStagedTransaction();
            self.syncSuspendedStates();
            self.replaceReactivePopups();
            self.scheduleAllOutputs();
        }

        // Auto-hide cursor after cursor_hide_ms of inactivity
        if (!self.cursor_hidden and now - self.cursor_last_move_ms >= limits.cursor_hide_ms) {
            if (self.cursor) |cur| {
                c.wlr_cursor_unset_image(cur);
                self.setCursorSurface(null);
                self.cursor_hidden = true;
                self.scheduleAllOutputs();
            }
        }
    }

    /// The control socket's readable fds wake the loop; step reads them.
    fn onIpcReadable(_: c_int, _: u32, _: ?*anyopaque) callconv(.c) c_int {
        return 0;
    }

    fn wlSgtg2AddFd(ctx: ?*anyopaque, fd: i32) sgtg2_pool.WatchHandle {
        const lp: *c.wl_event_loop = @ptrCast(@alignCast(ctx orelse return null));
        return @ptrCast(c.wl_event_loop_add_fd(lp, fd, c.WL_EVENT_READABLE, onIpcReadable, null));
    }

    fn wlSgtg2RemoveFd(_: ?*anyopaque, _: i32, handle: sgtg2_pool.WatchHandle) void {
        if (handle) |h| _ = c.wl_event_source_remove(@ptrCast(@alignCast(h)));
    }

    /// Watch each client that step would read now: open, not at EOF or
    /// closing, and with no reply waiting to be read (else a level-triggered
    /// fd it will not read would keep the loop spinning). Removals first: a
    /// closed client's fd number may already belong to a new one.
    fn ipcWatch(self: *Compositor) void {
        const loop = self.event_loop orelse return;
        var want: [limits.ipc_clients_max]posix.fd_t = undefined;
        for (&self.ipc.clients, 0..) |*cl, i| {
            want[i] = if (cl.fd >= 0 and !cl.eof and !cl.closing and cl.out.pending() == 0) cl.fd else -1;
            if (self.ipc_client_src[i]) |src| {
                if (want[i] != self.ipc_client_fd[i] or cl.gen != self.ipc_client_gen[i]) {
                    _ = c.wl_event_source_remove(src);
                    self.ipc_client_src[i] = null;
                    self.ipc_client_fd[i] = -1;
                }
            }
        }
        // A full table leaves a connection in the backlog (acceptPending):
        // its listen fd stays readable, so it wakes nothing until a slot frees.
        if (self.ipc_listen_src) |src| {
            const full = for (self.ipc.clients) |cl| {
                if (cl.fd < 0) break false;
            } else true;
            _ = c.wl_event_source_fd_update(src, if (full) 0 else c.WL_EVENT_READABLE);
        }
        for (&self.ipc.clients, 0..) |*cl, i| {
            if (want[i] < 0 or self.ipc_client_src[i] != null) continue;
            self.ipc_client_src[i] = c.wl_event_loop_add_fd(loop, want[i], c.WL_EVENT_READABLE, onIpcReadable, self);
            if (self.ipc_client_src[i] != null) {
                self.ipc_client_fd[i] = want[i];
                self.ipc_client_gen[i] = cl.gen;
            }
        }
    }

    fn ipcUnwatchAll(self: *Compositor) void {
        for (&self.ipc_client_src, 0..) |*s, i| {
            if (s.*) |src| _ = c.wl_event_source_remove(src);
            s.* = null;
            self.ipc_client_fd[i] = -1;
        }
        if (self.ipc_listen_src) |src| _ = c.wl_event_source_remove(src);
        self.ipc_listen_src = null;
    }

    /// Connect to greetd at PATH, its fd on the event loop so a reply wakes
    /// the next step.
    pub fn greetdConnect(self: *Compositor, path: []const u8) !void {
        self.greetdClose();
        try self.greetd.connect(path);
        if (self.event_loop) |loop| {
            self.greetd_src = c.wl_event_loop_add_fd(loop, self.greetd.fd, c.WL_EVENT_READABLE, onGreetdReadable, self);
        }
    }

    pub fn greetdClose(self: *Compositor) void {
        if (self.greetd_src) |src| _ = c.wl_event_source_remove(src);
        self.greetd_src = null;
        self.greetd.close();
    }

    /// The dispatch woke; step drains the replies after it.
    fn onGreetdReadable(_: c_int, _: u32, _: ?*anyopaque) callconv(.c) c_int {
        return 0;
    }

    fn drainGreetd(self: *Compositor) void {
        if (!self.greetd.connected()) return;
        var scratch: [greetd_mod.frame_max * 2]u8 = undefined;
        while (self.greetd.next(&scratch)) |r| {
            var ev: Event = .{ .kind = .greetd, .a = @intFromEnum(r.kind) };
            ev.setText(r.text);
            ev.setExtra(r.subtype);
            self.events.push(ev);
            if (r.kind == .lost) {
                // close() ran inside next(); drop the dead source with it.
                if (self.greetd_src) |src| _ = c.wl_event_source_remove(src);
                self.greetd_src = null;
                break;
            }
        }
    }

    /// Ask every output for a frame that repaints everything: for changes
    /// that report no damage of their own (layouts, focus, cursor images).
    pub fn scheduleAllOutputs(self: *Compositor) void {
        self.scene.markFullDamage();
        self.scheduleDamaged();
    }

    /// Ask every output for a frame that repaints only the damage reported
    /// so far (Scene.addDamage and friends) and the software cursor, whose
    /// moves the renderer tracks itself (GpuRenderer.trackCursor).
    pub fn scheduleDamaged(self: *Compositor) void {
        for (&self.outputs) |*slot| {
            if (slot.used) {
                if (slot.wlr_output) |out| {
                    self.own_schedule = true;
                    c.wlr_output_schedule_frame(out);
                    self.own_schedule = false;
                }
            }
        }
    }

    /// One scene's damage serves one output: the first output's frame clears
    /// it. With more than one enabled, each frame repaints everything.
    fn fullDamageIfShared(self: *Compositor) void {
        var n: usize = 0;
        for (&self.outputs) |*slot| {
            if (!slot.used) continue;
            const out = slot.wlr_output orelse continue;
            if (out.enabled) n += 1;
        }
        if (n > 1) self.scene.markFullDamage();
    }

    /// Force-render a headless frame immediately (used by headless E2E & screenshots).
    pub fn renderNow(self: *Compositor) bool {
        const r = self.renderer orelse return false;
        var rendered = false;
        for (&self.outputs) |*slot| {
            if (!slot.used) continue;
            const out = slot.wlr_output orelse continue;
            if (!out.enabled) continue;
            self.scene.perf.recordFrameStart(nowUs());
            self.auditFrame();
            self.fullDamageIfShared();
            if (self.gpu.renderOutput(r, out, &self.scene, slot.scale, .{
                .ctx = @ptrCast(self),
                .get_surface = lookupWindowSurface,
                .each_layer = eachLayer,
                .linux_dmabuf = self.linux_dmabuf,
                .scanout_surf = &self.scanout_feedback_surf,
                .overlay_layer = slot.overlay_layer,
                .cursor_surface = self.cursor_surface,
            })) {
                self.sendFrameDoneAll();
                rendered = true;
            }
        }
        if (rendered) self.syncPresence();
        return rendered;
    }

    pub fn getWindowById(self: *Compositor, win_id: u64) ?*Window {
        for (&self.windows) |*w| {
            if (w.used and w.id == win_id) return w;
        }
        return null;
    }

    pub fn getFocusedClass(self: *const Compositor) []const u8 {
        if (self.focused_win_id == 0) return "";
        for (&self.windows) |*w| {
            if (w.used and w.id == self.focused_win_id) return w.appIdSlice();
        }
        return "";
    }

    /// Apply xdg_toplevel.activated and foreign-toplevel activated state for
    /// TARGET (0 for none). Held behind the layout barrier when a scene
    /// transaction is pending so old visible windows never flash unfocused.
    fn applyVisualActivation(self: *Compositor, target: u64) void {
        var sent = false;
        for (&self.windows) |*w| {
            if (!w.used or !w.mapped) continue;
            const want = (w.id == target);
            if (w.toplevel) |tl| {
                if (tl.*.base.*.initialized and tl.*.scheduled.activated != want) {
                    _ = c.wlr_xdg_toplevel_set_activated(tl, want);
                    sent = true;
                }
            }
            if (w.ftl) |h| c.wlr_foreign_toplevel_handle_v1_set_activated(h, want);
        }
        if (sent) {
            if (self.display) |d| c.wl_display_flush_clients(d);
        }
    }

    /// Flip staged UI tree and deferred visual focus atomically with a layout
    /// barrier completion (or immediate layout commit).
    pub fn applyStagedTransaction(self: *Compositor) void {
        self.gpu.snaps.onBarrierFlipped();
        if (self.has_staged_ui) {
            self.scene.ui_motion.capture(&self.scene.ui_tree);
            self.scene.ui_tree = self.staged_ui_tree;
            self.has_staged_ui = false;
            self.scene.ui_motion.start(&self.scene.ui_tree);
        }
        if (self.has_staged_focus) {
            const target = self.staged_visual_focus;
            self.has_staged_focus = false;
            self.applyVisualActivation(target);
        }
    }

    fn surfacePid(surf: ?*c.wlr_surface) u32 {
        const s = surf orelse return 0;
        const res = s.resource orelse return 0;
        const client = c.wl_resource_get_client(res) orelse return 0;
        var pid: c.pid_t = 0;
        c.wl_client_get_credentials(client, &pid, null, null);
        return if (pid > 0) @intCast(pid) else 0;
    }

    /// Focus a window by integer ID: updates seat keyboard focus immediately for
    /// zero-latency typing, pushes `focus <class>\n` to /run/roder.sock, and
    /// synchronizes xdg_toplevel.activated atomically with any pending layout barrier.
    pub fn focusWindow(self: *Compositor, win_id: u64) void {
        if (self.focused_win_id != 0 and self.focused_win_id != win_id) {
            if (self.getWindowById(self.focused_win_id)) |prev| {
                // As sway does on unfocus: its menus go (popup_done), and with
                // them their grab, which would otherwise keep the keyboard on
                // the old window and the pointer on a menu that may not show.
                closePopups(prev);
            }
        }
        self.focused_win_id = win_id;
        if (self.scene.has_pending) {
            self.staged_visual_focus = win_id;
            self.has_staged_focus = true;
        } else {
            self.has_staged_focus = false;
            self.applyVisualActivation(win_id);
        }
        const seat = self.seat orelse return;
        // A layer surface that asked for the keyboard (slurp, for its Escape)
        // keeps it while it is up; the window gets it when it goes.
        if (self.exclusiveLayer()) |ls_surf| {
            if (seat.keyboard_state.focused_surface != ls_surf) {
                const k = c.wlr_seat_get_keyboard(seat);
                if (k != null)
                    c.wlr_seat_keyboard_notify_enter(seat, ls_surf, &k.*.keycodes[0], k.*.num_keycodes, &k.*.modifiers)
                else
                    c.wlr_seat_keyboard_notify_enter(seat, ls_surf, null, 0, null);
            }
            self.sched_focus.setFocus(surfacePid(ls_surf), 0);
            return;
        }
        if (win_id == 0) {
            c.wlr_seat_keyboard_notify_clear_focus(seat);
            self.roder.pushFocus("");
            self.sched_focus.setFocus(0, 0);
            return;
        }
        const win = self.getWindowById(win_id) orelse return;
        const tl = win.toplevel orelse return;
        // Every scene sync asks for the focus again; when nothing changed, do
        // not re-enter or re-push it to roder.
        if (seat.keyboard_state.focused_surface == tl.*.base.*.surface) return;

        const kbd = c.wlr_seat_get_keyboard(seat);
        if (kbd != null) {
            c.wlr_seat_keyboard_notify_enter(
                seat,
                tl.*.base.*.surface,
                &kbd.*.keycodes[0],
                kbd.*.num_keycodes,
                &kbd.*.modifiers,
            );
        } else {
            c.wlr_seat_keyboard_notify_enter(seat, tl.*.base.*.surface, null, 0, null);
        }
        self.roder.pushFocus(win.appIdSlice());
        self.sched_focus.setFocus(surfacePid(tl.*.base.*.surface), 0);
    }

    pub fn closeWindow(self: *Compositor, win_id: u64) void {
        const win = self.getWindowById(win_id) orelse return;
        if (win.toplevel) |tl| c.wlr_xdg_toplevel_send_close(tl);
    }

    /// Apply a declarative layout from Clojure: sends xdg_toplevel_configure in one
    /// batch and arms the atomic configure-serial barrier across all resizing and
    /// resuming clients (never nuking neighbor barriers on window open).
    pub fn commitLayout(self: *Compositor, placed: []const scene_mod.PlacedWindow) void {
        // Latch GPU snapshots BEFORE staging so resizing windows get 1:1 dual-texture
        // crossfade morphs and disjoint workspace/tab switches crossfade seamlessly.
        if (self.renderer) |r| {
            const scale: f32 = if (self.client_scale > 0) self.client_scale else limits.m1_scale;
            if (self.scene.motion_ms > 0 and self.scene.active_len > 0) {
                var any_overlap = false;
                for (self.scene.active_wins[0..self.scene.active_len]) |old_pw| {
                    for (placed) |new_pw| {
                        if (old_pw.win_id == new_pw.win_id) {
                            any_overlap = true;
                            if (old_pw.w != new_pw.w or old_pw.h != new_pw.h) {
                                if (!self.gpu.sgtg2.hasReadySurface(old_pw.win_id) and !self.gpu.termgrid.hasReadyGrid(@intCast(old_pw.win_id))) {
                                    if (self.getWindowById(old_pw.win_id)) |win| {
                                        if (win.toplevel) |tl| {
                                            self.gpu.latchWindow(r, old_pw.win_id, tl.*.base.*.surface, old_pw, scale, .resize_morph, self.scene.motion_ms, false);
                                        }
                                    }
                                }
                            }
                            break;
                        }
                    }
                }
                if (!any_overlap and placed.len > 0) {
                    const fade_ms = @min(self.scene.motion_ms, 90);
                    for (self.scene.active_wins[0..self.scene.active_len]) |old_pw| {
                        // SGTG v2 / termgrid panes are translucent frosted-glass grids whose
                        // shared-memory frames swap atomically; drawing a translucent
                        // fade_ghost over an incoming glass pane doubles background alpha
                        // (0.55 -> 0.80 -> 0.55) and flashes the screen darker.
                        if (self.gpu.sgtg2.hasReadySurface(old_pw.win_id) or self.gpu.termgrid.hasReadyGrid(@intCast(old_pw.win_id))) continue;
                        if (self.getWindowById(old_pw.win_id)) |win| {
                            if (win.toplevel) |tl| {
                                self.gpu.latchWindow(r, old_pw.win_id, tl.*.base.*.surface, old_pw, scale, .fade_ghost, fade_ms, true);
                            }
                        }
                    }
                }
            }
        }
        var barriers: [limits.barrier_slots_max]scene_mod.BarrierEntry = undefined;
        var b_len: usize = 0;

        for (placed) |pw| {
            const win = self.getWindowById(pw.win_id) orelse continue;
            win.has_preconfig = false;
            const tl = win.toplevel orelse continue;
            setTiledState(tl, pw.floating, pw.fullscreen);
            // Unsuspend any window about to show BEFORE arming the barrier so a
            // suspended client draws and acks immediately instead of stalling
            // until barrier_timeout_ms.
            var resume_serial: u32 = 0;
            const was_suspended = tl.*.scheduled.suspended;
            if (was_suspended and tl.*.base.*.initialized) {
                resume_serial = c.wlr_xdg_toplevel_set_suspended(tl, false);
                if (resume_serial != 0) win.last_serial = resume_serial;
            }
            if (pw.w > 0 and pw.h > 0 and (pw.w != win.last_w or pw.h != win.last_h)) {
                const serial = c.wlr_xdg_toplevel_set_size(tl, pw.w, pw.h);
                win.last_w = pw.w;
                win.last_h = pw.h;
                if (serial != 0) win.last_serial = serial;
                if (serial != 0 and b_len < limits.barrier_slots_max) {
                    barriers[b_len] = .{ .win_id = pw.win_id, .serial = serial, .acked = false };
                    b_len += 1;
                }
            } else if (win.mapped and win.configureInFlight() and win.sizeDiffers(pw.w, pw.h) and b_len < limits.barrier_slots_max) {
                // Sized while hidden (preconfigure) and not drawn yet: wait for it
                // like a fresh resize instead of showing its old buffer.
                const wait_serial = if (resume_serial != 0) resume_serial else win.last_serial;
                barriers[b_len] = .{ .win_id = pw.win_id, .serial = wait_serial, .acked = false };
                b_len += 1;
            } else if (was_suspended and win.mapped and resume_serial != 0 and b_len < limits.barrier_slots_max and !self.gpu.sgtg2.hasReadySurface(pw.win_id)) {
                // Atomic resume sync for suspended clients (RexPane, Chrome,
                // Ghostty, IntelliJ, mpv): wait up to barrier_timeout_ms for the
                // client to ack unsuspend and attach a fresh buffer before flipping.
                // SGTG v2 surfaces keep their sealed-memfd slab live at all times,
                // so same-size tab resumes flip immediately at 0 ms.
                barriers[b_len] = .{ .win_id = pw.win_id, .serial = resume_serial, .acked = false };
                b_len += 1;
            }
        }
        if (self.display) |d| c.wl_display_flush_clients(d);
        self.scene.perf.staged_at_us = nowUs();
        self.scene.stageLayout(placed, barriers[0..b_len], nowMs());
        if (!self.scene.has_pending) {
            self.scene.perf.last_flip_wait_us = 0;
            self.applyStagedTransaction();
            self.syncSuspendedStates();
            self.replaceReactivePopups();
            self.scheduleAllOutputs();
        }
    }

    /// Tell mapped windows whether they are hidden (xdg-shell v6 SUSPENDED) so
    /// brygga-panes drops idle buffers and Chrome throttles hidden windows.
    /// Only configures windows whose suspended state actually changed.
    fn syncSuspendedStates(self: *Compositor) void {
        var sent = false;
        for (&self.windows) |*w| {
            if (!w.used or !w.mapped) continue;
            const tl = w.toplevel orelse continue;
            if (!tl.*.base.*.initialized) continue;
            const want_suspended = !self.scene.isPlaced(w.id);
            if (want_suspended and w.has_preconfig) {
                w.has_preconfig = false;
                if (w.preconfig_w != w.last_w or w.preconfig_h != w.last_h) {
                    setTiledState(tl, false, w.preconfig_fs);
                    const serial = c.wlr_xdg_toplevel_set_size(tl, w.preconfig_w, w.preconfig_h);
                    w.last_w = w.preconfig_w;
                    w.last_h = w.preconfig_h;
                    if (serial != 0) w.last_serial = serial;
                    sent = true;
                }
            }
            if (tl.*.scheduled.suspended != want_suspended) {
                _ = c.wlr_xdg_toplevel_set_suspended(tl, want_suspended);
                sent = true;
            }
        }
        if (sent) {
            if (self.display) |d| c.wl_display_flush_clients(d);
        }
    }

    pub fn flushClients(self: *Compositor) void {
        if (self.display) |d| c.wl_display_flush_clients(d);
    }

    /// Size windows that do not show now (other workspaces, inactive Rex tabs)
    /// to where they will show, so switching to them needs no resize and no
    /// wait. Windows that show are commitLayout's; a window still on screen
    /// only until a pending barrier flips is deferred to syncSuspendedStates.
    pub fn preconfigure(self: *Compositor, id: u64, w: i32, h: i32, fullscreen: bool) bool {
        if (w <= 0 or h <= 0) return false;
        if (self.scene.willBePlaced(id)) return false;
        const win = self.getWindowById(id) orelse return false;
        if (!win.mapped) return false;
        const tl = win.toplevel orelse return false;
        if (self.scene.isPlaced(id)) {
            win.preconfig_w = w;
            win.preconfig_h = h;
            win.preconfig_fs = fullscreen;
            win.has_preconfig = true;
            return false;
        }
        win.has_preconfig = false;
        if (w == win.last_w and h == win.last_h) return false;
        setTiledState(tl, false, fullscreen);
        const serial = c.wlr_xdg_toplevel_set_size(tl, w, h);
        win.last_w = w;
        win.last_h = h;
        if (serial != 0) win.last_serial = serial;
        return true;
    }

    /// Schedule the tiled and fullscreen states only when they change: wlroots
    /// sends a configure for every call, and each makes the client redraw.
    fn setTiledState(tl: *c.wlr_xdg_toplevel, floating: bool, fullscreen: bool) void {
        const tiled: u32 = if (floating or fullscreen) 0 else 15;
        if (tl.*.scheduled.tiled != tiled) _ = c.wlr_xdg_toplevel_set_tiled(tl, tiled);
        if (tl.*.scheduled.fullscreen != fullscreen) _ = c.wlr_xdg_toplevel_set_fullscreen(tl, fullscreen);
    }

    /// Answer a toplevel's initial commit with the size it will have once it
    /// maps, so its first frame is right and it opens without a resize.
    /// W x H of 0 lets the client pick (floating windows without a rule size).
    pub fn initialConfigure(self: *Compositor, id: u64, w: i32, h: i32, tiled: bool, fullscreen: bool) void {
        const win = self.getWindowById(id) orelse return;
        if (!win.awaiting_initial) return;
        const tl = win.toplevel orelse return;
        win.awaiting_initial = false;
        if (!tl.*.base.*.initialized) return;
        if (tiled or fullscreen) _ = c.wlr_xdg_toplevel_set_tiled(tl, if (fullscreen) 0 else 15);
        if (fullscreen) _ = c.wlr_xdg_toplevel_set_fullscreen(tl, true);
        const ww: i32 = @max(0, w);
        const hh: i32 = @max(0, h);
        const serial = c.wlr_xdg_toplevel_set_size(tl, ww, hh);
        if (ww > 0 and hh > 0) {
            win.last_w = ww;
            win.last_h = hh;
            if (serial != 0) win.last_serial = serial;
        }
    }

    /// A window Clojure has not sized within initial_configure_ms still gets
    /// its configure, so a slow or broken config never hangs an app.
    fn initialConfigureFallback(self: *Compositor, now_ms: i64) void {
        for (&self.windows) |*w| {
            if (w.used and w.awaiting_initial and now_ms - w.created_ms >= limits.initial_configure_ms) {
                self.initialConfigure(w.id, 0, 0, false, false);
            }
        }
    }

    /// Count a frame that shows a window whose committed size differs from its
    /// layout rect by more than a pixel: the renderer clips it to its slot, which
    /// reads as a flicker or a wobble (a smoothness metric). A gap frame is one
    /// where a buffer was smaller than its slot, so the backdrop showed beside it.
    fn auditFrame(self: *Compositor) void {
        const now = nowUs();
        for (self.scene.active_wins[0..self.scene.active_len]) |pw| {
            const w = self.getWindowById(pw.win_id) orelse continue;
            if (w.mapped and w.shown_us == 0) w.shown_us = now;
        }
        for (self.scene.active_wins[0..self.scene.active_len]) |pw| {
            const w = self.getWindowById(pw.win_id) orelse continue;
            if (!w.mapped) continue;
            if (self.gpu.sgtg2.hasReadySurface(w.id)) continue;
            const tl = w.toplevel orelse continue;
            const g = tl.*.base.*.geometry;
            const surf = tl.*.base.*.surface;
            const gw: i32 = if (g.width > 0) g.width else surf.*.current.width;
            const gh: i32 = if (g.height > 0) g.height else surf.*.current.height;
            if (gw <= 0 or gh <= 0) continue;
            if (@abs(gw - pw.w) > 1 or @abs(gh - pw.h) > 1) {
                self.scene.perf.mismatch_frames += 1;
                for (self.scene.active_wins[0..self.scene.active_len]) |q| {
                    const v = self.getWindowById(q.win_id) orelse continue;
                    if (self.gpu.sgtg2.hasReadySurface(v.id)) continue;
                    const vt = v.toplevel orelse continue;
                    if (!v.mapped) continue;
                    const vs = vt.*.base.*.surface;
                    const vw: i32 = if (vt.*.base.*.geometry.width > 0) vt.*.base.*.geometry.width else vs.*.current.width;
                    const vh: i32 = if (vt.*.base.*.geometry.height > 0) vt.*.base.*.geometry.height else vs.*.current.height;
                    if (vw > 0 and vh > 0 and (q.w - vw > 1 or q.h - vh > 1)) {
                        self.scene.perf.gap_frames += 1;
                        break;
                    }
                }
                return;
            }
        }
    }

    /// Send a synthetic key chord directly to the currently focused Wayland client
    /// (used for Chrome-scoped remaps like Ctrl+L -> Ctrl+Shift+H with zero feedback loop).
    pub fn sendSyntheticKey(self: *Compositor, mods: u8, keycode: u32) void {
        const seat = self.seat orelse return;
        const kbd = c.wlr_seat_get_keyboard(seat) orelse return;
        const saved = kbd.*.modifiers;

        var fake = saved;
        fake.depressed = 0;
        if ((mods & router_mod.Mod.shift) != 0) fake.depressed |= c.WLR_MODIFIER_SHIFT;
        if ((mods & router_mod.Mod.ctrl) != 0) fake.depressed |= c.WLR_MODIFIER_CTRL;
        if ((mods & router_mod.Mod.alt) != 0) fake.depressed |= c.WLR_MODIFIER_ALT;
        if ((mods & router_mod.Mod.super) != 0) fake.depressed |= c.WLR_MODIFIER_LOGO;

        const t: u32 = @truncate(@as(u64, @intCast(@max(0, nowMs()))));
        c.wlr_seat_keyboard_notify_modifiers(seat, &fake);
        c.wlr_seat_keyboard_notify_key(seat, t, keycode, c.WL_KEYBOARD_KEY_STATE_PRESSED);
        c.wlr_seat_keyboard_notify_key(seat, t, keycode, c.WL_KEYBOARD_KEY_STATE_RELEASED);
        c.wlr_seat_keyboard_notify_modifiers(seat, &saved);
    }

    /// Inject a simulated key event through the exact same router path as hardware
    /// input (used by headless E2E tests and `segel ctl` automation).
    pub fn injectKey(self: *Compositor, mods: u8, keycode: u32, pressed: bool) void {
        self.dispatchKeyDecision(mods, keycode, pressed, false, 0, null);
    }

    pub fn injectEvdevEvents(_: *Compositor, _: evdev.DeviceKind, _: []const evdev.InputEvent) ?usize {
        return null;
    }

    pub fn tickInputDeadlines(_: *Compositor, _: i64) ?usize {
        return null;
    }

    pub fn dumpInputTrace(_: *const Compositor, _: []const u8) !usize {
        return error.Unsupported;
    }

    pub fn replayInputTrace(_: *Compositor, _: []const u8) !usize {
        return error.Unsupported;
    }

    /// Inject a simulated pointer motion to logical (lx, ly) (headless E2E & automation).
    pub fn injectPointerMotion(self: *Compositor, lx: f64, ly: f64) void {
        self.showCursor();
        if (self.cursor) |cur| {
            _ = c.wlr_cursor_warp(cur, null, lx, ly);
        }
        const t: u32 = @truncate(@as(u64, @intCast(@max(0, nowMs()))));
        self.updatePointerFocus(t);
        if (self.seat) |seat| c.wlr_seat_pointer_notify_frame(seat);
        self.scheduleAllOutputs();
    }

    /// Inject a simulated pointer button press/release at the current cursor position.
    pub fn injectPointerButton(self: *Compositor, button: u32, pressed: bool) void {
        const t: u32 = @truncate(@as(u64, @intCast(@max(0, nowMs()))));
        const st: c.wl_pointer_button_state = if (pressed) c.WL_POINTER_BUTTON_STATE_PRESSED else c.WL_POINTER_BUTTON_STATE_RELEASED;
        self.handlePointerButton(t, button, st);
        if (self.seat) |seat| c.wlr_seat_pointer_notify_frame(seat);
    }

    fn sendFrameDoneAll(self: *Compositor) void {
        var ts: c.timespec = undefined;
        _ = c.clock_gettime(c.CLOCK_MONOTONIC, &ts);
        for (&self.windows) |*w| {
            if (w.used and w.mapped) {
                // Hidden windows get no frame callbacks, as on sway: a video or
                // animation on another workspace must not run at 60 fps and
                // redraw the screen. One sized while hidden still gets
                // them until it has drawn that size.
                if (!self.scene.isPlaced(w.id) and !w.configureInFlight()) continue;
                // The whole surface tree: its subsurfaces and popups (menus)
                // wait for frame callbacks too.
                if (w.toplevel) |tl| c.wlr_xdg_surface_for_each_surface(tl.*.base, sendFrameDone, &ts);
            }
        }
        for (&self.layers) |*l| {
            if (!l.used or !l.mapped) continue;
            if (l.ls) |ls| c.wlr_layer_surface_v1_for_each_surface(ls, sendFrameDone, &ts);
        }
    }

    /// Visit the mapped top and overlay layer surfaces, bottom first, with
    /// their layout position: render/gpu.zig draws them over the windows.
    fn eachLayer(ctx: *anyopaque, visit: gpu_mod.LayerVisit, data: ?*anyopaque) void {
        const self: *Compositor = @ptrCast(@alignCast(ctx));
        for ([_]u32{ c.ZWLR_LAYER_SHELL_V1_LAYER_TOP, c.ZWLR_LAYER_SHELL_V1_LAYER_OVERLAY }) |layer| {
            for (&self.layers) |*l| {
                if (!l.above()) continue;
                const ls = l.ls orelse continue;
                if (ls.*.current.layer != layer) continue;
                visit(data, ls, l.x, l.y);
            }
        }
    }

    /// Bring every surface's wl_surface.enter and leave, and idle
    /// inhibition, in line with what segel shows now (presence.zig). Runs
    /// after each output frame, so it sees every layout flip, map, popup and
    /// output change. wlroots keeps each surface's entered outputs, ignores
    /// an enter or leave that changes nothing, and forgets a destroyed
    /// output, so this sends only real changes.
    fn syncPresence(self: *Compositor) void {
        var walk: PresenceWalk = .{};
        for (&self.outputs, 0..) |*slot, i| {
            if (!slot.used) continue;
            const out = slot.wlr_output orelse continue;
            // A disabled output (the panel with the lid shut) stays known, so
            // surfaces on it get their leave; it has no box, so none enter it.
            walk.outs[i] = out;
            if (!out.enabled) continue;
            const ol = self.output_layout orelse continue;
            var b: c.wlr_box = undefined;
            c.wlr_output_layout_get_box(ol, out, &b);
            walk.boxes[i] = .{ .x = b.x, .y = b.y, .w = b.width, .h = b.height };
        }
        for (&self.windows) |*w| {
            if (!w.used) continue;
            const tl = w.toplevel orelse continue;
            const xs = tl.*.base;
            const pw = if (w.mapped) self.scene.placed(w.id) else null;
            walk.shown = pw != null;
            if (pw) |p| {
                walk.ox = p.x - xs.*.geometry.x;
                walk.oy = p.y - xs.*.geometry.y;
            }
            c.wlr_xdg_surface_for_each_surface(xs, PresenceWalk.visit, &walk);
            // The taskbar handle is on the outputs its window is on.
            if (w.ftl) |h| {
                var present: presence.Mask = 0;
                for (walk.outs, 0..) |o, i| {
                    if (o != null) present |= presence.bit(i);
                }
                w.ftl_outputs &= present; // wlroots forgets a destroyed output
                const box: ?presence.Box = if (pw) |p| .{ .x = p.x, .y = p.y, .w = p.w, .h = p.h } else null;
                const ch = presence.change(w.ftl_outputs, presence.outputsOf(box, &walk.boxes));
                for (walk.outs, 0..) |o, i| {
                    const out = o orelse continue;
                    if (ch.enter & presence.bit(i) != 0) c.wlr_foreign_toplevel_handle_v1_output_enter(h, out);
                    if (ch.leave & presence.bit(i) != 0) c.wlr_foreign_toplevel_handle_v1_output_leave(h, out);
                }
                w.ftl_outputs = (w.ftl_outputs | ch.enter) & ~ch.leave;
            }
        }
        for (&self.layers) |*l| {
            if (!l.used) continue;
            const ls = l.ls orelse continue;
            walk.shown = l.above();
            walk.ox = l.x;
            walk.oy = l.y;
            c.wlr_layer_surface_v1_for_each_surface(ls, PresenceWalk.visit, &walk);
        }
        self.syncIdleInhibit();
        self.syncShortcutsInhibit();
    }

    const PresenceWalk = struct {
        boxes: [limits.outputs_max]?presence.Box = @splat(null),
        outs: [limits.outputs_max]?*c.wlr_output = @splat(null),
        shown: bool = false,
        ox: i32 = 0,
        oy: i32 = 0,

        fn visit(surf: [*c]c.wlr_surface, sx: c_int, sy: c_int, data: ?*anyopaque) callconv(.c) void {
            const self: *PresenceWalk = @ptrCast(@alignCast(data orelse return));
            const s: *c.wlr_surface = surf orelse return;
            const box: ?presence.Box = if (self.shown) .{
                .x = self.ox + sx,
                .y = self.oy + sy,
                .w = s.current.width,
                .h = s.current.height,
            } else null;
            // What wlroots says S has entered, as slots: it drops a destroyed
            // output from the list itself.
            var entered: presence.Mask = 0;
            var it: *c.wl_list = s.current_outputs.next;
            while (it != &s.current_outputs) : (it = it.next) {
                const so: *c.wlr_surface_output = @fieldParentPtr("link", it);
                for (self.outs, 0..) |o, i| {
                    if (o == so.output) entered |= presence.bit(i);
                }
            }
            const ch = presence.change(entered, presence.outputsOf(box, &self.boxes));
            if (ch.none()) return;
            for (self.outs, 0..) |o, i| {
                const out = o orelse continue;
                if (ch.enter & presence.bit(i) != 0) c.wlr_surface_send_enter(s, out);
                if (ch.leave & presence.bit(i) != 0) c.wlr_surface_send_leave(s, out);
            }
        }
    };

    /// Leave every output SURF is on: it unmapped (a subsurface or popup
    /// whose parent stays, which the frame walk no longer visits).
    fn leaveAllOutputs(surf: *c.wlr_surface) void {
        while (c.wl_list_empty(&surf.current_outputs) == 0) {
            const so: *c.wlr_surface_output = @fieldParentPtr("link", @as(*c.wl_list, surf.current_outputs.next));
            c.wlr_surface_send_leave(surf, so.output);
        }
    }

    /// Tell wlroots' idle notifier whether an inhibitor holds idle off.
    fn syncIdleInhibit(self: *Compositor) void {
        const notifier = self.idle_notifier orelse return;
        var views: [limits.idle_inhibitors_max]presence.Inhibitor = undefined;
        var n: usize = 0;
        for (&self.inhibitors) |*slot| {
            if (!slot.used) continue;
            const inh = slot.inh orelse continue;
            views[n] = self.inhibitorView(inh.surface);
            n += 1;
        }
        const want = presence.idleInhibited(views[0..n], false);
        if (want == self.idle_inhibited) return;
        self.idle_inhibited = want;
        c.wlr_idle_notifier_v1_set_inhibited(notifier, want);
    }

    /// How segel shows the surface an inhibitor is on: a window's tree shows
    /// while the window is placed, a layer surface's while it is drawn.
    fn inhibitorView(self: *Compositor, surf: *c.wlr_surface) presence.Inhibitor {
        const top = c.wlr_surface_get_root_surface(surf) orelse surf;
        const popup_win = if (c.wlr_xdg_popup_try_from_wlr_surface(top)) |pp| popupWindow(pp) else null;
        for (&self.windows) |*w| {
            if (!w.used) continue;
            const tl = w.toplevel orelse continue;
            if (tl.*.base.*.surface != top and popup_win != w) continue;
            return .{ .mapped = surf.mapped and w.mapped, .shown = self.scene.placed(w.id) != null };
        }
        for (&self.layers) |*l| {
            const ls = l.ls orelse continue;
            if (ls.surface != top) continue;
            return .{ .mapped = surf.mapped and l.mapped, .shown = l.above() };
        }
        return .{ .mapped = surf.mapped, .shown = false };
    }

    /// Input from the person (any keyboard, pointer, touchpad or switch,
    /// virtual ones too): every idle notification resumes and restarts.
    fn noteActivity(self: *Compositor) void {
        const notifier = self.idle_notifier orelse return;
        const seat = self.seat orelse return;
        c.wlr_idle_notifier_v1_notify_activity(notifier, seat);
    }

    fn onNewInhibitor(listener: [*c]c.wl_listener, data: ?*anyopaque) callconv(.c) void {
        const self: *Compositor = @fieldParentPtr("l_new_inhibitor", @as(*c.wl_listener, @ptrCast(listener)));
        const inh: *c.wlr_idle_inhibitor_v1 = @ptrCast(@alignCast(data orelse return));
        for (&self.inhibitors) |*slot| {
            if (slot.used) continue;
            slot.* = .{ .used = true, .comp = self, .inh = inh };
            addListener(&inh.events.destroy, &slot.l_destroy, onInhibitorDestroy);
            self.syncIdleInhibit();
            return;
        }
        std.debug.print("segel: {d} idle inhibitors; ignoring another\n", .{limits.idle_inhibitors_max});
    }

    fn onInhibitorDestroy(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const slot: *InhibitorSlot = @fieldParentPtr("l_destroy", @as(*c.wl_listener, @ptrCast(listener)));
        const comp = slot.comp;
        removeListener(&slot.l_destroy);
        slot.* = .{};
        comp.syncIdleInhibit();
    }

    /// zwlr_output_power_v1.set_mode: off disables the output (DPMS), on
    /// enables it again at its mode and scale. Then the mirror roles and
    /// every surface's outputs follow (applyOutputRoles).
    fn onOutputPowerSetMode(listener: [*c]c.wl_listener, data: ?*anyopaque) callconv(.c) void {
        const self: *Compositor = @fieldParentPtr("l_output_power_set_mode", @as(*c.wl_listener, @ptrCast(listener)));
        const ev: *c.wlr_output_power_v1_set_mode_event = @ptrCast(@alignCast(data orelse return));
        const out = ev.output;
        const on = ev.mode == c.ZWLR_OUTPUT_POWER_V1_MODE_ON;
        // The lid owns the panel while it is shut.
        if (on and self.lid_closed) {
            for (self.outputs) |slot| {
                if (slot.used and slot.wlr_output == out and slot.internal) return;
            }
        }
        var st: c.wlr_output_state = undefined;
        c.wlr_output_state_init(&st);
        defer c.wlr_output_state_finish(&st);
        c.wlr_output_state_set_enabled(&st, on);
        if (on) {
            for (self.outputs) |slot| {
                if (slot.used and slot.wlr_output == out) c.wlr_output_state_set_scale(&st, slot.scale);
            }
            if (c.wlr_output_preferred_mode(out)) |mode| c.wlr_output_state_set_mode(&st, mode);
        }
        _ = c.wlr_output_commit_state(out, &st);
        self.applyOutputRoles();
    }

    /// xdg_system_bell_v1.ring: generated via Phase-2 defwl-listener in src/hal/wl_hooks.malm.
    const onBellRing = wl_hooks.onBellRing;

    // ------------------------------------------------ foreign toplevels (T399)

    /// Title and app id as NUL-terminated copies for wlroots.
    fn ftlStrings(w: *Window, title: *[257]u8, app_id: *[129]u8) void {
        const t = w.titleSlice();
        const tn = @min(t.len, title.len - 1);
        @memcpy(title[0..tn], t[0..tn]);
        title[tn] = 0;
        const a = w.appIdSlice();
        const an = @min(a.len, app_id.len - 1);
        @memcpy(app_id[0..an], a[0..an]);
        app_id[an] = 0;
    }

    /// A mapped window gets a handle in both lists (waybar's taskbar, rofi and
    /// fuzzel window switchers, xdg-desktop-portal-wlr's share picker).
    fn ftlCreate(self: *Compositor, w: *Window) void {
        ftlDestroy(w);
        var title: [257]u8 = undefined;
        var app_id: [129]u8 = undefined;
        ftlStrings(w, &title, &app_id);
        if (self.ext_toplevel_list) |list| {
            var st = c.wlr_ext_foreign_toplevel_handle_v1_state{ .title = &title, .app_id = &app_id };
            w.ftl_ext = c.wlr_ext_foreign_toplevel_handle_v1_create(list, &st);
        }
        if (self.ftl_mgr) |mgr| {
            if (c.wlr_foreign_toplevel_handle_v1_create(mgr)) |h| {
                w.ftl = h;
                c.wlr_foreign_toplevel_handle_v1_set_title(h, &title);
                c.wlr_foreign_toplevel_handle_v1_set_app_id(h, &app_id);
                c.wlr_foreign_toplevel_handle_v1_set_activated(h, w.id == self.focused_win_id);
                addListener(&h.*.events.request_activate, &w.l_ftl_activate, onFtlActivate);
                addListener(&h.*.events.request_close, &w.l_ftl_close, onFtlClose);
                addListener(&h.*.events.request_fullscreen, &w.l_ftl_fullscreen, onFtlFullscreen);
            }
        }
    }

    fn ftlUpdate(self: *Compositor, w: *Window) void {
        _ = self;
        if (w.ftl_ext == null and w.ftl == null) return;
        var title: [257]u8 = undefined;
        var app_id: [129]u8 = undefined;
        ftlStrings(w, &title, &app_id);
        if (w.ftl_ext) |h| {
            var st = c.wlr_ext_foreign_toplevel_handle_v1_state{ .title = &title, .app_id = &app_id };
            c.wlr_ext_foreign_toplevel_handle_v1_update_state(h, &st);
        }
        if (w.ftl) |h| {
            c.wlr_foreign_toplevel_handle_v1_set_title(h, &title);
            c.wlr_foreign_toplevel_handle_v1_set_app_id(h, &app_id);
        }
    }

    fn ftlDestroy(w: *Window) void {
        if (w.ftl_ext) |h| c.wlr_ext_foreign_toplevel_handle_v1_destroy(h);
        w.ftl_ext = null;
        if (w.ftl) |h| {
            removeListener(&w.l_ftl_activate);
            removeListener(&w.l_ftl_close);
            removeListener(&w.l_ftl_fullscreen);
            c.wlr_foreign_toplevel_handle_v1_destroy(h);
        }
        w.ftl = null;
        w.ftl_outputs = 0;
    }

    /// Foreign-toplevel listeners generated via Phase-2 defwl-listener in src/hal/wl_hooks.malm.
    const onFtlActivate = wl_hooks.onFtlActivate;
    const onFtlClose = wl_hooks.onFtlClose;
    const onFtlFullscreen = wl_hooks.onFtlFullscreen;

    // ---------------------------------------------- pointer constraints (T399)

    /// Pointer motion by DX, DY (layout px): relative-pointer-v1 gets it all,
    /// as games and Pointer Lock want; the cursor moves only as far as an
    /// active lock (not at all) or confinement (inside its region) lets it.
    fn pointerMotion(self: *Compositor, time_msec: u32, dev: *c.wlr_input_device, dx_in: f64, dy_in: f64, ux: f64, uy: f64) void {
        const cur = self.cursor orelse return;
        if (self.relative_mgr) |rm| {
            if (self.seat) |seat| c.wlr_relative_pointer_manager_v1_send_relative_motion(rm, seat, @as(u64, time_msec) * 1000, dx_in, dy_in, ux, uy);
        }
        var dx = dx_in;
        var dy = dy_in;
        if (self.active_constraint) |pc| {
            if (pc.type == c.WLR_POINTER_CONSTRAINT_V1_LOCKED) {
                dx = 0;
                dy = 0;
            } else if (self.seat) |seat| {
                const sx = seat.pointer_state.sx;
                const sy = seat.pointer_state.sy;
                var nx: f64 = 0;
                var ny: f64 = 0;
                if (c.wlr_region_confine(&pc.region, sx, sy, sx + dx, sy + dy, &nx, &ny)) {
                    dx = nx - sx;
                    dy = ny - sy;
                }
            }
        }
        if (dx != 0 or dy != 0) c.wlr_cursor_move(cur, dev, dx, dy);
        self.updatePointerFocus(time_msec);
    }

    /// Activate the constraint of the surface under the pointer (once the
    /// pointer is inside its region) and deactivate any other. A lock with a
    /// cursor hint leaves the cursor where the client says on release.
    fn syncConstraint(self: *Compositor) void {
        const mgr = self.constraints_mgr orelse return;
        const seat = self.seat orelse return;
        var want: ?*c.wlr_pointer_constraint_v1 = null;
        if (seat.pointer_state.focused_surface) |s| {
            if (c.wlr_pointer_constraints_v1_constraint_for_surface(mgr, s, seat)) |pc| {
                // An empty region (no region given, before the surface's next
                // commit) is the whole surface, which has the pointer.
                const inside = c.pixman_region32_empty(&pc.*.region) != 0 or
                    c.pixman_region32_contains_point(&pc.*.region, @intFromFloat(@floor(seat.pointer_state.sx)), @intFromFloat(@floor(seat.pointer_state.sy)), null) != 0;
                if (pc == self.active_constraint or inside) want = pc;
            }
        }
        if (want == self.active_constraint) return;
        if (self.active_constraint) |old| {
            if (old.type == c.WLR_POINTER_CONSTRAINT_V1_LOCKED and old.current.cursor_hint.enabled) {
                if (self.cursor) |cur| {
                    const ox = cur.x - seat.pointer_state.sx;
                    const oy = cur.y - seat.pointer_state.sy;
                    _ = c.wlr_cursor_warp(cur, null, ox + old.current.cursor_hint.x, oy + old.current.cursor_hint.y);
                }
            }
            c.wlr_pointer_constraint_v1_send_deactivated(old);
        }
        self.active_constraint = want;
        if (want) |pc| c.wlr_pointer_constraint_v1_send_activated(pc);
    }

    fn onNewConstraint(listener: [*c]c.wl_listener, data: ?*anyopaque) callconv(.c) void {
        const self: *Compositor = @fieldParentPtr("l_new_constraint", @as(*c.wl_listener, @ptrCast(listener)));
        const pc: *c.wlr_pointer_constraint_v1 = @ptrCast(@alignCast(data orelse return));
        for (&self.constraints) |*slot| {
            if (slot.used) continue;
            slot.* = .{ .used = true, .comp = self, .pc = pc };
            addListener(&pc.events.destroy, &slot.l_destroy, onConstraintDestroy);
            addListener(&pc.events.set_region, &slot.l_set_region, onConstraintSetRegion);
            self.syncConstraint();
            return;
        }
    }

    fn onConstraintSetRegion(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const slot: *ConstraintSlot = @fieldParentPtr("l_set_region", @as(*c.wl_listener, @ptrCast(listener)));
        slot.comp.syncConstraint();
    }

    fn onConstraintDestroy(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const slot: *ConstraintSlot = @fieldParentPtr("l_destroy", @as(*c.wl_listener, @ptrCast(listener)));
        const comp = slot.comp;
        if (comp.active_constraint == slot.pc) comp.active_constraint = null;
        removeListener(&slot.l_destroy);
        removeListener(&slot.l_set_region);
        slot.* = .{};
    }

    // ---------------------------------------- keyboard shortcuts inhibit (T399)

    /// True while the surface with the keyboard holds an active inhibitor.
    fn shortcutsInhibited(self: *Compositor) bool {
        for (self.shortcuts) |slot| {
            const inh = slot.inh orelse continue;
            if (slot.used and inh.active) return true;
        }
        return false;
    }

    /// An inhibitor is active exactly while its surface has the keyboard.
    fn syncShortcutsInhibit(self: *Compositor) void {
        const seat = self.seat orelse return;
        const focused = seat.keyboard_state.focused_surface;
        for (&self.shortcuts) |*slot| {
            if (!slot.used) continue;
            const inh = slot.inh orelse continue;
            const want = focused != null and inh.surface == focused;
            if (want == inh.active) continue;
            if (want) c.wlr_keyboard_shortcuts_inhibitor_v1_activate(inh) else c.wlr_keyboard_shortcuts_inhibitor_v1_deactivate(inh);
        }
    }

    fn onNewShortcutsInhibitor(listener: [*c]c.wl_listener, data: ?*anyopaque) callconv(.c) void {
        const self: *Compositor = @fieldParentPtr("l_new_shortcuts", @as(*c.wl_listener, @ptrCast(listener)));
        const inh: *c.wlr_keyboard_shortcuts_inhibitor_v1 = @ptrCast(@alignCast(data orelse return));
        for (&self.shortcuts) |*slot| {
            if (slot.used) continue;
            slot.* = .{ .used = true, .comp = self, .inh = inh };
            addListener(&inh.events.destroy, &slot.l_destroy, onShortcutsInhibitorDestroy);
            self.syncShortcutsInhibit();
            return;
        }
    }

    fn onShortcutsInhibitorDestroy(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const slot: *ShortcutsSlot = @fieldParentPtr("l_destroy", @as(*c.wl_listener, @ptrCast(listener)));
        removeListener(&slot.l_destroy);
        slot.* = .{};
    }

    fn sendFrameDone(surf: [*c]c.wlr_surface, _: c_int, _: c_int, data: ?*anyopaque) callconv(.c) void {
        const ts: *c.timespec = @ptrCast(@alignCast(data orelse return));
        c.wlr_surface_send_frame_done(surf, ts);
    }

    fn lookupWindowSurface(ctx: *anyopaque, win_id: u64) ?*c.wlr_surface {
        const self: *Compositor = @ptrCast(@alignCast(ctx));
        const w = self.getWindowById(win_id) orelse return null;
        if (!w.mapped) return null;
        const tl = w.toplevel orelse return null;
        return tl.*.base.*.surface;
    }

    /// The lid turns the laptop's panel off or on, at once and in Zig, and
    /// leaves external monitors alone, so a closed lid on a monitor keeps working.
    pub fn setLid(self: *Compositor, closed: bool) void {
        self.lid_closed = closed;
        for (&self.outputs) |*slot| {
            if (!slot.used or !slot.internal) continue;
            const out = slot.wlr_output orelse continue;
            var st: c.wlr_output_state = undefined;
            c.wlr_output_state_init(&st);
            defer c.wlr_output_state_finish(&st);
            c.wlr_output_state_set_enabled(&st, !closed);
            if (!closed) {
                c.wlr_output_state_set_scale(&st, slot.natural_scale);
                if (c.wlr_output_preferred_mode(out)) |mode| c.wlr_output_state_set_mode(&st, mode);
            }
            _ = c.wlr_output_commit_state(out, &st);
        }
        self.events.push(.{ .kind = .lid_toggle, .a = if (closed) 1 else 0 });
        self.applyOutputRoles();
    }

    /// The primary output's logical size, which the layout fills.
    pub fn outputSize(self: *Compositor) struct { i32, i32 } {
        const slot = self.primarySlot() orelse return .{ limits.m1_logical_width, limits.m1_logical_height };
        const out = slot.wlr_output orelse return .{ limits.m1_logical_width, limits.m1_logical_height };
        return .{
            @intFromFloat(@round(@as(f32, @floatFromInt(out.width)) / slot.scale)),
            @intFromFloat(@round(@as(f32, @floatFromInt(out.height)) / slot.scale)),
        };
    }

    /// What layer surfaces' exclusive zones keep from the layout: nothing on
    /// this backend, whose layout keeps the whole output (LayerSlot).
    pub fn layerReserved(self: *const Compositor) [4]i32 {
        _ = self;
        return .{ 0, 0, 0, 0 };
    }

    /// The output the layout is sized for: the panel while it is on, else
    /// the first monitor that is on.
    pub fn primarySlot(self: *Compositor) ?*OutputSlot {
        var first: ?*OutputSlot = null;
        for (&self.outputs) |*slot| {
            if (!slot.used) continue;
            const out = slot.wlr_output orelse continue;
            if (!out.enabled) continue;
            if (slot.internal) return slot;
            if (first == null) first = slot;
        }
        if (first) |f| return f;
        for (&self.outputs) |*slot| {
            if (slot.used and slot.wlr_output != null) return slot;
        }
        return null;
    }

    /// Give the primary output its natural scale and every other one the
    /// scale that fits the primary's logical size in it, so a mirror shows
    /// the whole layout and the cursor lines up. Then tell clients the scale
    /// and Clojure the new size.
    pub fn applyOutputRoles(self: *Compositor) void {
        const prim = self.primarySlot() orelse return;
        const pout = prim.wlr_output orelse return;
        if (prim.scale != prim.natural_scale) self.configureOutputScale(pout, prim.natural_scale);
        const pw: f32 = @floatFromInt(@max(1, pout.width));
        const ph: f32 = @floatFromInt(@max(1, pout.height));
        const lw = pw / prim.natural_scale;
        const lh = ph / prim.natural_scale;
        for (&self.outputs) |*slot| {
            if (!slot.used or slot == prim) continue;
            const out = slot.wlr_output orelse continue;
            if (!out.enabled) continue;
            const fit = @min(@as(f32, @floatFromInt(out.width)) / lw, @as(f32, @floatFromInt(out.height)) / lh);
            const s = std.math.clamp(@floor(fit * 120.0) / 120.0, 0.5, 4.0);
            if (@abs(slot.scale - s) > 0.001) self.configureOutputScale(out, s);
        }
        if (@abs(self.client_scale - prim.natural_scale) > 0.001) {
            self.client_scale = prim.natural_scale;
            for (&self.windows) |*w| {
                if (!w.used) continue;
                const tl = w.toplevel orelse continue;
                c.wlr_fractional_scale_v1_notify_scale(tl.base.*.surface, self.client_scale);
                c.wlr_surface_set_preferred_buffer_scale(tl.base.*.surface, @intFromFloat(@ceil(self.client_scale)));
            }
        }
        self.scene.markFullDamage();
        self.scheduleAllOutputs();
        // A disabled or removed output draws no frame that would sync it.
        self.syncPresence();
        self.events.push(.{ .kind = .output_change });
    }

    fn configureOutputScale(self: *Compositor, out: *c.wlr_output, scale: f32) void {
        var st: c.wlr_output_state = undefined;
        c.wlr_output_state_init(&st);
        defer c.wlr_output_state_finish(&st);
        c.wlr_output_state_set_enabled(&st, true);
        c.wlr_output_state_set_scale(&st, scale);
        if (c.wlr_output_preferred_mode(out)) |mode| {
            c.wlr_output_state_set_mode(&st, mode);
        }
        _ = c.wlr_output_commit_state(out, &st);
        for (&self.outputs) |*slot| {
            if (slot.used and slot.wlr_output == out) {
                slot.scale = scale;
            }
        }
        if (self.xcursor_mgr) |mgr| {
            _ = c.wlr_xcursor_manager_load(mgr, scale);
        }
        if (!self.cursor_hidden) self.setDefaultCursor();
    }

    /// What the keyboard's xkb state makes of an overlay key, for typed
    /// text such as the greeter's password: id = its keysym, text = its UTF-8
    /// (layout, Shift and Caps Lock applied), extra = the active layout's name, and bit 16
    /// of b = Caps Lock. wlroots updates the state after the key signal, so
    /// a Caps Lock press flips the bit it reports now.
    fn overlayKeyText(ev: *Event, kbd: *c.wlr_keyboard, keycode: u32, pressed: bool) void {
        const st = kbd.xkb_state orelse return;
        var caps = c.xkb_state_mod_name_is_active(st, c.XKB_MOD_NAME_CAPS, c.XKB_STATE_MODS_EFFECTIVE) > 0;
        if (keycode == router_mod.Key.capslock and pressed) caps = !caps;
        if (caps) ev.b |= 1 << 16;
        ev.id = c.xkb_state_key_get_one_sym(st, keycode + 8);
        if (pressed) {
            var buf: [16]u8 = undefined;
            const n = c.xkb_state_key_get_utf8(st, keycode + 8, &buf, buf.len);
            if (n > 0 and n < buf.len) ev.setText(buf[0..@intCast(n)]);
        }
        if (kbd.keymap) |km| {
            const idx = c.xkb_state_serialize_layout(st, c.XKB_STATE_LAYOUT_EFFECTIVE);
            if (c.xkb_keymap_layout_get_name(km, idx)) |name| ev.setExtra(std.mem.span(name));
        }
    }

    fn dispatchKeyDecision(
        self: *Compositor,
        mods: u8,
        keycode: u32,
        pressed: bool,
        is_repeat: bool,
        time_msec: u32,
        wlr_kbd: ?*c.wlr_keyboard,
    ) void {
        self.syncShortcutsInhibit();
        const decision = if (self.shortcutsInhibited())
            self.router.processInhibited(mods, keycode, pressed)
        else
            self.router.process(self.getFocusedClass(), mods, keycode, pressed, is_repeat);
        switch (decision) {
            .forward => {
                if (self.seat) |seat| {
                    if (wlr_kbd) |k| c.wlr_seat_set_keyboard(seat, k);
                    c.wlr_seat_keyboard_notify_key(
                        seat,
                        time_msec,
                        keycode,
                        if (pressed) c.WL_KEYBOARD_KEY_STATE_PRESSED else c.WL_KEYBOARD_KEY_STATE_RELEASED,
                    );
                }
            },
            .swallow => {},
            .vt_switch => |vt| {
                // Drain any held keys (e.g. dictation) before leaving VT.
                while (self.router.drainActiveHold()) |hid| {
                    self.events.push(.{ .kind = .hold_end, .id = hid });
                }
                if (self.session) |sess| _ = c.wlr_session_change_vt(sess, vt);
            },
            .emergency_exit => {
                self.running = false;
            },
            .emergency_reload => {
                self.events.push(.{ .kind = .emergency_reload });
            },
            .overlay_key => |ok| {
                var ev: Event = .{
                    .kind = .overlay_key,
                    .a = ok.keycode,
                    .b = (@as(u32, ok.mods) << 1) | (if (ok.pressed) @as(u32, 1) else 0),
                };
                if (wlr_kbd) |k| overlayKeyText(&ev, k, ok.keycode, ok.pressed);
                self.events.push(ev);
            },
            .bind_fire => |id| {
                self.events.push(.{ .kind = .bind_fire, .id = id });
            },
            .hold_start => |id| {
                self.events.push(.{ .kind = .hold_start, .id = id });
            },
            .hold_end => |id| {
                self.events.push(.{ .kind = .hold_end, .id = id });
                while (self.router.drainHoldRelease(keycode)) |hid| {
                    self.events.push(.{ .kind = .hold_end, .id = hid });
                }
            },
            .leader_enter => |nid| {
                self.events.push(.{ .kind = .leader_enter, .id = nid });
            },
            .leader_fire => |aid| {
                self.events.push(.{ .kind = .leader_fire, .id = aid });
            },
            .leader_cancel => {
                self.events.push(.{ .kind = .leader_cancel });
            },
            .remap_send => |rs| {
                self.sendSyntheticKey(rs.mods, rs.keycode);
            },
        }
    }

    // ----------------------------- wlroots C callbacks -----------------------------

    /// Queue one IPC request. False when there is no room (too many IPC
    /// requests queued, or every payload slot taken): the IPC server keeps
    /// the line and offers it again next step.
    fn onIpcLine(self: *Compositor, ticket: u64, line: []const u8) bool {
        if (self.ipc_queued >= limits.ipc_events_max) return false;
        var ev = Event{ .kind = .ipc_eval, .id = ticket };
        if (line.len <= ev.text_buf.len) {
            ev.a = 0; // inline in ev.text_buf
            ev.setText(line);
        } else {
            const sidx = for (&self.ipc_payloads, 0..) |*slot, i| {
                if (!slot.used) break i;
            } else return false;
            const slot = &self.ipc_payloads[sidx];
            const n = @min(line.len, ipc_payload_cap);
            @memcpy(slot.buf[0..n], line[0..n]);
            slot.len = n;
            slot.used = true;
            ev.a = @intCast(sidx + 1); // 1-based slot index into ipc_payloads
        }
        // IPC events stay under ipc_events_max, far below the queue's max,
        // so this push does not fail.
        self.events.push(ev);
        self.ipc_queued += 1;
        return true;
    }

    fn onDbusNotification(ctx: *anyopaque, notif: *const dbus_mod.Notification) void {
        const self: *Compositor = @ptrCast(@alignCast(ctx));
        var ev = Event{
            .kind = .notification,
            .id = notif.id,
            .a = notif.urgency,
            .b = @bitCast(notif.timeout_ms),
        };
        ev.setText(notif.summarySlice());
        ev.setExtra(notif.bodySlice());
        self.events.push(ev);
    }

    fn onDbusNotificationClose(ctx: *anyopaque, id: u32) void {
        const self: *Compositor = @ptrCast(@alignCast(ctx));
        self.events.push(.{ .kind = .notification_close, .id = id });
    }

    fn onNewOutput(listener: [*c]c.wl_listener, data: ?*anyopaque) callconv(.c) void {
        const self: *Compositor = @fieldParentPtr("l_new_output", @as(*c.wl_listener, @ptrCast(listener)));
        const out: *c.wlr_output = @ptrCast(@alignCast(data orelse return));
        const r = self.renderer orelse return;
        const a = self.allocator orelse return;

        _ = c.wlr_output_init_render(out, a, r);

        const name: []const u8 = if (out.name != null) std.mem.span(out.name) else "";
        var any_used = false;
        for (self.outputs) |s| any_used = any_used or s.used;
        const internal = isInternalName(name) or (self.mode != .auto and !any_used);
        const natural = if (internal) limits.m1_scale else autoScale(out);

        var st: c.wlr_output_state = undefined;
        c.wlr_output_state_init(&st);
        defer c.wlr_output_state_finish(&st);
        c.wlr_output_state_set_enabled(&st, true);
        c.wlr_output_state_set_scale(&st, natural);
        if (c.wlr_output_preferred_mode(out)) |mode| {
            c.wlr_output_state_set_mode(&st, mode);
        }
        const committed = c.wlr_output_commit_state(out, &st);

        // Every output at 0,0: the others mirror the primary one, so the
        // pointer means the same window on each.
        if (self.output_layout) |ol| _ = c.wlr_output_layout_add(ol, out, 0, 0);
        if (self.xcursor_mgr) |mgr| {
            _ = c.wlr_xcursor_manager_load(mgr, natural);
        }

        for (&self.outputs) |*slot| {
            if (!slot.used) {
                const layer = c.wlr_output_layer_create(out);
                slot.* = .{ .used = true, .comp = self, .wlr_output = out, .overlay_layer = layer, .scale = natural, .internal = internal, .natural_scale = natural };
                addListener(&out.events.frame, &slot.l_frame, onOutputFrame);
                addListener(&out.events.request_state, &slot.l_request_state, onOutputRequestState);
                addListener(&out.events.destroy, &slot.l_destroy, onOutputDestroy);
                addListener(&out.events.needs_frame, &slot.l_needs_frame, onOutputNeedsFrame);
                break;
            }
        }

        self.applyOutputRoles();

        if (!self.cursor_initialized) {
            self.cursor_initialized = true;
            if (self.cursor) |cur| {
                const lw: f64 = @as(f64, @floatFromInt(out.width)) / @as(f64, natural);
                const lh: f64 = @as(f64, @floatFromInt(out.height)) / @as(f64, natural);
                _ = c.wlr_cursor_warp(cur, null, lw * 0.5, lh * 0.5);
            }
            self.setDefaultCursor();
        }
        std.debug.print("segel: output: \"{s}\" {d}x{d} scale {d:.2} commit {s}, cursor {s}\n", .{
            if (out.name != null) std.mem.span(out.name) else "",
            out.width,
            out.height,
            out.scale,
            if (committed) "ok" else "FAILED",
            if (out.hardware_cursor != null) "on a hardware plane" else "drawn by segel",
        });
    }

    fn onOutputFrame(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const slot: *OutputSlot = @fieldParentPtr("l_frame", @as(*c.wl_listener, @ptrCast(listener)));
        const self = slot.comp;
        const out = slot.wlr_output orelse return;
        const r = self.renderer orelse return;

        self.scene.perf.recordFrameStart(nowUs());
        // A resize glide draws every frame until it settles.
        const gliding = self.scene.tickMotion(nowMs());
        // GPU snapshot morphs, close ghosts, and workspace/tab crossfades.
        const snapping = self.gpu.snaps.tick(nowMs(), self.scene.has_pending);
        if (snapping) self.scene.markFullDamage();
        // Tab pills springing to their places (T440) draw every frame too.
        const springing = self.scene.tickUi(nowMs(), slot.scale);
        const refresh_mhz: u32 = if (out.refresh > 0) @intCast(out.refresh) else 60000;
        self.sched_focus.publishFrame(refresh_mhz, gliding or springing or snapping);
        self.auditFrame();
        self.fullDamageIfShared();
        self.gpu.force_frame = slot.copy_wanted;
        slot.copy_wanted = false;
        _ = self.gpu.renderOutput(r, out, &self.scene, slot.scale, .{
            .ctx = @ptrCast(self),
            .get_surface = lookupWindowSurface,
            .each_layer = eachLayer,
            .linux_dmabuf = self.linux_dmabuf,
            .scanout_surf = &self.scanout_feedback_surf,
            .overlay_layer = slot.overlay_layer,
            .cursor_surface = self.cursor_surface,
        });
        self.sendFrameDoneAll();
        self.syncPresence();
        if (gliding or springing or snapping) {
            self.own_schedule = true;
            c.wlr_output_schedule_frame(out);
            self.own_schedule = false;
        }
    }

    /// wlroots wants a frame on OUT: a screencopy or image-copy client (grim)
    /// waits for the next commit, which an idle segel would never make, as it
    /// draws only damage. segel's own schedules (scheduleDamaged) say so too
    /// and are told apart.
    fn onOutputNeedsFrame(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const slot: *OutputSlot = @fieldParentPtr("l_needs_frame", @as(*c.wl_listener, @ptrCast(listener)));
        if (slot.comp.own_schedule) return;
        slot.copy_wanted = true;
        if (slot.wlr_output) |out| c.wlr_output_schedule_frame(out);
    }

    fn onOutputRequestState(listener: [*c]c.wl_listener, data: ?*anyopaque) callconv(.c) void {
        const slot: *OutputSlot = @fieldParentPtr("l_request_state", @as(*c.wl_listener, @ptrCast(listener)));
        const ev: *c.wlr_output_event_request_state = @ptrCast(@alignCast(data orelse return));
        if (slot.wlr_output) |out| {
            _ = c.wlr_output_commit_state(out, ev.state);
            slot.comp.scene.markFullDamage();
        }
    }

    fn onOutputDestroy(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const slot: *OutputSlot = @fieldParentPtr("l_destroy", @as(*c.wl_listener, @ptrCast(listener)));
        removeListener(&slot.l_frame);
        removeListener(&slot.l_request_state);
        removeListener(&slot.l_destroy);
        removeListener(&slot.l_needs_frame);
        if (slot.wlr_output) |o| slot.comp.gpu.outputGone(o);
        if (slot.overlay_layer) |layer| {
            c.wlr_output_layer_destroy(layer);
            slot.overlay_layer = null;
        }
        slot.used = false;
        slot.wlr_output = null;
        slot.comp.applyOutputRoles();
    }

    fn onNewInput(listener: [*c]c.wl_listener, data: ?*anyopaque) callconv(.c) void {
        const self: *Compositor = @fieldParentPtr("l_new_input", @as(*c.wl_listener, @ptrCast(listener)));
        const dev: *c.wlr_input_device = @ptrCast(@alignCast(data orelse return));
        const kind: []const u8 = switch (dev.type) {
            c.WLR_INPUT_DEVICE_KEYBOARD => "keyboard",
            c.WLR_INPUT_DEVICE_POINTER => "pointer",
            c.WLR_INPUT_DEVICE_SWITCH => "switch",
            c.WLR_INPUT_DEVICE_TOUCH => "touch",
            else => "other",
        };
        std.debug.print("segel: input: {s} \"{s}\"\n", .{ kind, if (dev.name != null) std.mem.span(dev.name) else "" });

        switch (dev.type) {
            c.WLR_INPUT_DEVICE_KEYBOARD => self.attachKeyboard(c.wlr_keyboard_from_input_device(dev)),
            c.WLR_INPUT_DEVICE_POINTER => {
                self.configureAppleTrackpad(dev);
                if (self.cursor) |cur| c.wlr_cursor_attach_input_device(cur, dev);
            },
            c.WLR_INPUT_DEVICE_SWITCH => {
                const sw = c.wlr_switch_from_input_device(dev);
                for (&self.switches) |*slot| {
                    if (!slot.used) {
                        slot.* = .{ .used = true, .comp = self, .wlr_switch = sw };
                        addListener(&sw.*.events.toggle, &slot.l_toggle, onSwitchToggle);
                        addListener(&dev.events.destroy, &slot.l_destroy, onSwitchDestroy);
                        break;
                    }
                }
            },
            else => {},
        }
    }

    /// segel always has a cursor, so the seat always offers a pointer; it offers a
    /// keyboard while any keyboard (hardware or virtual) is attached.
    fn updateSeatCaps(self: *Compositor) void {
        const seat = self.seat orelse return;
        var caps: u32 = c.WL_SEAT_CAPABILITY_POINTER;
        for (self.keyboards) |k| {
            if (k.used) {
                caps |= c.WL_SEAT_CAPABILITY_KEYBOARD;
                break;
            }
        }
        c.wlr_seat_set_capabilities(seat, caps);
    }

    /// Apple SPI Trackpad tuning as under Hyprland (natural two-finger scroll,
    /// clickfinger, adaptive accel 0.3), with tap to click, drag and
    /// disable-while-typing from `touchpad` (init.clj's set-touchpad!).
    fn configureAppleTrackpad(self: *Compositor, dev: *c.wlr_input_device) void {
        if (!c.wlr_input_device_is_libinput(dev)) return;
        const li = c.wlr_libinput_get_device_handle(dev) orelse return;
        if (c.libinput_device_config_tap_get_finger_count(li) > 0) {
            self.trackTouchpad(dev);
            applyTouchpad(li, self.touchpad);
            _ = c.libinput_device_config_scroll_set_natural_scroll_enabled(li, 1);
            _ = c.libinput_device_config_scroll_set_method(li, c.LIBINPUT_CONFIG_SCROLL_2FG);
            _ = c.libinput_device_config_click_set_method(li, c.LIBINPUT_CONFIG_CLICK_METHOD_CLICKFINGER);
            _ = c.libinput_device_config_middle_emulation_set_enabled(li, c.LIBINPUT_CONFIG_MIDDLE_EMULATION_DISABLED);
        }
        if (c.libinput_device_config_accel_is_available(li) != 0) {
            _ = c.libinput_device_config_accel_set_profile(li, c.LIBINPUT_CONFIG_ACCEL_PROFILE_ADAPTIVE);
            _ = c.libinput_device_config_accel_set_speed(li, 0.3);
        }
    }

    fn applyTouchpad(li: *c.libinput_device, t: touchpad_mod.Config) void {
        _ = c.libinput_device_config_tap_set_enabled(li, if (t.tap) c.LIBINPUT_CONFIG_TAP_ENABLED else c.LIBINPUT_CONFIG_TAP_DISABLED);
        _ = c.libinput_device_config_tap_set_button_map(li, switch (t.tap_button_map) {
            .lrm => c.LIBINPUT_CONFIG_TAP_MAP_LRM,
            .lmr => c.LIBINPUT_CONFIG_TAP_MAP_LMR,
        });
        _ = c.libinput_device_config_tap_set_drag_enabled(li, if (t.tap_drag) c.LIBINPUT_CONFIG_DRAG_ENABLED else c.LIBINPUT_CONFIG_DRAG_DISABLED);
        _ = c.libinput_device_config_tap_set_drag_lock_enabled(li, switch (t.drag_lock) {
            .off => c.LIBINPUT_CONFIG_DRAG_LOCK_DISABLED,
            .timeout => c.LIBINPUT_CONFIG_DRAG_LOCK_ENABLED_TIMEOUT,
            .sticky => c.LIBINPUT_CONFIG_DRAG_LOCK_ENABLED_STICKY,
        });
        if (c.libinput_device_config_dwt_is_available(li) != 0) {
            _ = c.libinput_device_config_dwt_set_enabled(li, if (t.dwt) c.LIBINPUT_CONFIG_DWT_ENABLED else c.LIBINPUT_CONFIG_DWT_DISABLED);
        }
    }

    fn trackTouchpad(self: *Compositor, dev: *c.wlr_input_device) void {
        for (&self.touchpads) |*slot| {
            if (slot.used and slot.dev == dev) return;
        }
        for (&self.touchpads) |*slot| {
            if (!slot.used) {
                slot.* = .{ .used = true, .dev = dev };
                addListener(&dev.events.destroy, &slot.l_destroy, onTouchpadDestroy);
                return;
            }
        }
    }

    fn onTouchpadDestroy(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const slot: *TouchpadSlot = @fieldParentPtr("l_destroy", @as(*c.wl_listener, @ptrCast(listener)));
        removeListener(&slot.l_destroy);
        slot.used = false;
        slot.dev = null;
    }

    /// Take new touchpad settings and apply them to every touchpad now attached
    /// (and to any that attaches later). Returns how many were updated.
    pub fn setTouchpad(self: *Compositor, t: touchpad_mod.Config) u32 {
        self.touchpad = t;
        var n: u32 = 0;
        for (&self.touchpads) |*slot| {
            const dev = slot.dev orelse continue;
            if (!slot.used) continue;
            const li = c.wlr_libinput_get_device_handle(dev) orelse continue;
            applyTouchpad(li, t);
            n += 1;
        }
        return n;
    }

    pub fn setCursor(_: *Compositor, _: touchpad_mod.CursorConfig) void {}

    /// A FINGERS-finger tap as libinput reports it under the current settings: a
    /// press and release of the mapped button on the cursor's button signal, the
    /// path a real tap takes from wlroots' libinput backend (for tests and
    /// scripts). Returns the button, or null when such a tap does not click.
    pub fn injectTap(self: *Compositor, fingers: u32) ?u32 {
        const cur = self.cursor orelse return null;
        const button = self.touchpad.tapButton(fingers) orelse return null;
        const t: u32 = @truncate(@as(u64, @intCast(@max(0, nowMs()))));
        // Each event ends its frame, as wlroots' libinput backend sends them.
        var down: c.wlr_pointer_button_event = .{ .pointer = null, .time_msec = t, .button = button, .state = c.WL_POINTER_BUTTON_STATE_PRESSED };
        c.wl_signal_emit_mutable(&cur.*.events.button, &down);
        c.wl_signal_emit_mutable(&cur.*.events.frame, null);
        var up: c.wlr_pointer_button_event = .{ .pointer = null, .time_msec = t +% 1, .button = button, .state = c.WL_POINTER_BUTTON_STATE_RELEASED };
        c.wl_signal_emit_mutable(&cur.*.events.button, &up);
        c.wl_signal_emit_mutable(&cur.*.events.frame, null);
        return button;
    }

    /// One step of a two-finger scroll as libinput reports it: a vertical
    /// finger-source axis event of DY (0 is the stop that ends a scroll) and a
    /// frame, on the cursor's signals (for tests and scripts).
    pub fn injectScroll(self: *Compositor, dy: f64) bool {
        const cur = self.cursor orelse return false;
        const t: u32 = @truncate(@as(u64, @intCast(@max(0, nowMs()))));
        var ev: c.wlr_pointer_axis_event = .{
            .pointer = null,
            .time_msec = t,
            .source = c.WL_POINTER_AXIS_SOURCE_FINGER,
            .orientation = c.WL_POINTER_AXIS_VERTICAL_SCROLL,
            .relative_direction = c.WL_POINTER_AXIS_RELATIVE_DIRECTION_IDENTICAL,
            .delta = dy,
            .delta_discrete = 0,
        };
        c.wl_signal_emit_mutable(&cur.*.events.axis, &ev);
        c.wl_signal_emit_mutable(&cur.*.events.frame, null);
        return true;
    }

    // ---- The backend HAL's views (hal/types.zig), what natives reads ----

    fn outputInfoOf(self: *Compositor, slot: *OutputSlot, prim: ?*OutputSlot) ?types.OutputInfo {
        _ = self;
        if (!slot.used) return null;
        const out = slot.wlr_output orelse return null;
        return .{
            .name = if (out.name != null) std.mem.span(out.name) else "",
            .enabled = out.enabled,
            .internal = slot.internal,
            .primary = prim == slot,
            .w = @intCast(out.width),
            .h = @intCast(out.height),
            .scale = slot.scale,
        };
    }

    /// The outputs in slot order, into BUF.
    pub fn outputInfos(self: *Compositor, buf: *[limits.outputs_max]types.OutputInfo) []types.OutputInfo {
        const prim = self.primarySlot();
        var n: usize = 0;
        for (&self.outputs) |*slot| {
            const info = self.outputInfoOf(slot, prim) orelse continue;
            buf[n] = info;
            n += 1;
        }
        return buf[0..n];
    }

    /// The primary output: the panel, or the monitor when the lid is closed.
    pub fn primaryOutput(self: *Compositor) ?types.OutputInfo {
        const slot = self.primarySlot() orelse return null;
        return self.outputInfoOf(slot, slot);
    }

    /// The size a window drew itself at, logical: its xdg geometry when the
    /// client sets one (its buffer may carry a shadow), else its buffer.
    pub fn windowDrawnSize(self: *Compositor, win_id: u64) [2]i32 {
        const w = self.getWindowById(win_id) orelse return .{ 0, 0 };
        const tl = w.toplevel orelse return .{ 0, 0 };
        const g = tl.*.base.*.geometry;
        return .{
            if (g.width > 0) g.width else tl.*.base.*.surface.*.current.width,
            if (g.height > 0) g.height else tl.*.base.*.surface.*.current.height,
        };
    }

    pub fn cursorPos(self: *const Compositor) ?[2]f64 {
        const cur = self.cursor orelse return null;
        return .{ cur.x, cur.y };
    }

    /// Every output's cursor planes, into BUF.
    pub fn cursorInfos(self: *Compositor, buf: []types.CursorInfo) []types.CursorInfo {
        var n: usize = 0;
        for (&self.outputs) |*slot| {
            if (!slot.used) continue;
            const out = slot.wlr_output orelse continue;
            var link: ?*c.wl_list = out.cursors.next;
            while (link != null and link.? != &out.cursors and n < buf.len) {
                const oc: *c.wlr_output_cursor = @fieldParentPtr("link", link.?);
                link = link.?.next;
                buf[n] = .{
                    .enabled = oc.enabled,
                    .visible = oc.visible,
                    .hw = oc == out.hardware_cursor,
                    .has_tex = oc.texture != null,
                    .w = @intCast(oc.width),
                    .h = @intCast(oc.height),
                    .x = oc.x,
                    .y = oc.y,
                };
                n += 1;
            }
        }
        return buf[0..n];
    }

    pub fn cursorDetail(self: *const Compositor) types.CursorDetail {
        return .{
            .compositor_hidden = self.cursor_hidden,
            .mode = if (self.cursor_hidden) "hidden" else "shape",
        };
    }

    pub fn lockSoftwareCursors(self: *Compositor, lock: bool) void {
        for (&self.outputs) |*slot| {
            if (!slot.used) continue;
            if (slot.wlr_output) |out| c.wlr_output_lock_software_cursors(out, lock);
        }
    }

    /// Plug in a headless output of W x H pixels; false outside --headless.
    pub fn addHeadlessOutput(self: *Compositor, w: u32, h: u32) bool {
        if (self.mode != .headless) return false;
        const backend = self.backend orelse return false;
        return c.wlr_headless_add_output(backend, w, h) != null;
    }

    /// Unplug the I-th output in use (negative counts from the last); false
    /// outside --headless or when there is no such output.
    pub fn removeOutput(self: *Compositor, want: i64) bool {
        if (self.mode != .headless) return false;
        var used: [limits.outputs_max]*c.wlr_output = undefined;
        var n: usize = 0;
        for (&self.outputs) |*slot| {
            if (slot.used) if (slot.wlr_output) |out| {
                used[n] = out;
                n += 1;
            };
        }
        const i: i64 = if (want < 0) @as(i64, @intCast(n)) + want else want;
        if (i < 0 or i >= @as(i64, @intCast(n))) return false;
        c.wlr_output_destroy(used[@intCast(i)]);
        return true;
    }

    /// How many popups are mapped, and whether the seat's pointer is held by
    /// a grab (a popup's): for tests of the rule that no grab outlives its
    /// popup.
    pub fn popupState(self: *const Compositor) types.PopupState {
        var n: u32 = 0;
        for (&self.popups) |*slot| {
            if (!slot.used) continue;
            const p = slot.popup orelse continue;
            if (p.*.base.*.surface.*.mapped) n += 1;
        }
        const grab = if (self.seat) |seat| seat.*.pointer_state.grab != seat.*.pointer_state.default_grab else false;
        return .{ .mapped = n, .grab = grab };
    }

    fn attachKeyboard(self: *Compositor, kbd: *c.wlr_keyboard) void {
        const ctx = c.xkb_context_new(c.XKB_CONTEXT_NO_FLAGS);
        if (ctx != null) {
            defer c.xkb_context_unref(ctx);
            const km = c.xkb_keymap_new_from_names(ctx, null, c.XKB_KEYMAP_COMPILE_NO_FLAGS);
            if (km != null) {
                defer c.xkb_keymap_unref(km);
                _ = c.wlr_keyboard_set_keymap(kbd, km);
            }
        }
        // Match hyprland.lua: repeat_rate = 30 Hz, repeat_delay = 250 ms
        c.wlr_keyboard_set_repeat_info(kbd, 30, 250);
        if (self.seat) |seat| c.wlr_seat_set_keyboard(seat, kbd);

        for (&self.keyboards) |*slot| {
            if (!slot.used) {
                slot.* = .{ .used = true, .comp = self, .wlr_kbd = kbd };
                addListener(&kbd.events.modifiers, &slot.l_modifiers, onKbdModifiers);
                addListener(&kbd.events.key, &slot.l_key, onKbdKey);
                addListener(&kbd.base.events.destroy, &slot.l_destroy, onKbdDestroy);
                break;
            }
        }
        self.updateSeatCaps();
    }

    fn onNewVirtualKbd(listener: [*c]c.wl_listener, data: ?*anyopaque) callconv(.c) void {
        const self: *Compositor = @fieldParentPtr("l_new_vkbd", @as(*c.wl_listener, @ptrCast(listener)));
        const vk: *c.wlr_virtual_keyboard_v1 = @ptrCast(@alignCast(data orelse return));
        std.debug.print("segel: input: virtual keyboard\n", .{});
        self.attachKeyboard(&vk.keyboard);
    }

    fn onNewVirtualPtr(listener: [*c]c.wl_listener, data: ?*anyopaque) callconv(.c) void {
        const self: *Compositor = @fieldParentPtr("l_new_vptr", @as(*c.wl_listener, @ptrCast(listener)));
        const ev: *c.wlr_virtual_pointer_v1_new_pointer_event = @ptrCast(@alignCast(data orelse return));
        std.debug.print("segel: input: virtual pointer\n", .{});
        if (self.cursor) |cur| c.wlr_cursor_attach_input_device(cur, &ev.new_pointer.*.pointer.base);
    }

    fn onKbdModifiers(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const slot: *KeyboardSlot = @fieldParentPtr("l_modifiers", @as(*c.wl_listener, @ptrCast(listener)));
        const kbd = slot.wlr_kbd orelse return;
        if (slot.comp.seat) |seat| {
            c.wlr_seat_set_keyboard(seat, kbd);
            c.wlr_seat_keyboard_notify_modifiers(seat, &kbd.modifiers);
        }
    }

    fn onKbdKey(listener: [*c]c.wl_listener, data: ?*anyopaque) callconv(.c) void {
        const slot: *KeyboardSlot = @fieldParentPtr("l_key", @as(*c.wl_listener, @ptrCast(listener)));
        const ev: *c.wlr_keyboard_key_event = @ptrCast(@alignCast(data orelse return));
        const kbd = slot.wlr_kbd orelse return;
        slot.comp.noteActivity();
        const wlr_mods = c.wlr_keyboard_get_modifiers(kbd);
        var mods: u8 = 0;
        if ((wlr_mods & c.WLR_MODIFIER_SHIFT) != 0) mods |= router_mod.Mod.shift;
        if ((wlr_mods & c.WLR_MODIFIER_CTRL) != 0) mods |= router_mod.Mod.ctrl;
        if ((wlr_mods & c.WLR_MODIFIER_ALT) != 0) mods |= router_mod.Mod.alt;
        if ((wlr_mods & c.WLR_MODIFIER_LOGO) != 0) mods |= router_mod.Mod.super;

        const pressed = (ev.state == c.WL_KEYBOARD_KEY_STATE_PRESSED);
        slot.comp.dispatchKeyDecision(mods, ev.keycode, pressed, false, ev.time_msec, kbd);
    }

    fn onKbdDestroy(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const slot: *KeyboardSlot = @fieldParentPtr("l_destroy", @as(*c.wl_listener, @ptrCast(listener)));
        removeListener(&slot.l_modifiers);
        removeListener(&slot.l_key);
        removeListener(&slot.l_destroy);
        slot.used = false;
        slot.wlr_kbd = null;
        slot.comp.updateSeatCaps();
    }

    fn onSwitchToggle(listener: [*c]c.wl_listener, data: ?*anyopaque) callconv(.c) void {
        const slot: *SwitchSlot = @fieldParentPtr("l_toggle", @as(*c.wl_listener, @ptrCast(listener)));
        const ev: *c.wlr_switch_toggle_event = @ptrCast(@alignCast(data orelse return));
        slot.comp.noteActivity();
        if (ev.switch_type == c.WLR_SWITCH_TYPE_LID) {
            slot.comp.setLid(ev.switch_state == c.WLR_SWITCH_STATE_ON);
        }
    }

    fn onSwitchDestroy(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const slot: *SwitchSlot = @fieldParentPtr("l_destroy", @as(*c.wl_listener, @ptrCast(listener)));
        removeListener(&slot.l_toggle);
        removeListener(&slot.l_destroy);
        slot.used = false;
        slot.wlr_switch = null;
    }

    fn setCursorSurface(self: *Compositor, surf: ?*c.wlr_surface) void {
        if (self.cursor_surface == surf) return;
        removeListener(&self.l_cursor_surf_destroy);
        self.cursor_surface = surf;
        if (surf) |s| {
            addListener(&s.events.destroy, &self.l_cursor_surf_destroy, onCursorSurfaceDestroy);
        }
    }

    fn onCursorSurfaceDestroy(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const self: *Compositor = @fieldParentPtr("l_cursor_surf_destroy", @as(*c.wl_listener, @ptrCast(listener)));
        removeListener(&self.l_cursor_surf_destroy);
        self.cursor_surface = null;
    }

    fn setDefaultCursor(self: *Compositor) void {
        self.setCursorSurface(null);
        if (self.cursor) |cur| {
            if (self.xcursor_mgr) |mgr| {
                c.wlr_cursor_set_xcursor(cur, mgr, "default");
            }
        }
        self.scheduleAllOutputs();
    }

    fn showCursor(self: *Compositor) void {
        self.cursor_last_move_ms = nowMs();
        if (self.cursor_hidden) {
            self.cursor_hidden = false;
            self.setDefaultCursor();
        }
    }

    /// The popup surface (a menu) under layout point LX, LY, topmost window
    /// first, with the point in its coordinates; null when there is none.
    fn popupSurfaceAt(self: *Compositor, lx: f64, ly: f64, sx_out: *f64, sy_out: *f64) ?*c.wlr_surface {
        var i: usize = self.scene.active_len;
        while (i > 0) {
            i -= 1;
            const pw = self.scene.active_wins[i];
            const w = self.getWindowById(pw.win_id) orelse continue;
            if (!w.mapped) continue;
            const tl = w.toplevel orelse continue;
            if (c.wl_list_empty(&tl.*.base.*.popups) != 0) continue;
            const sx = lx - @as(f64, @floatFromInt(pw.x)) + @as(f64, @floatFromInt(tl.*.base.*.geometry.x));
            const sy = ly - @as(f64, @floatFromInt(pw.y)) + @as(f64, @floatFromInt(tl.*.base.*.geometry.y));
            if (c.wlr_xdg_surface_popup_surface_at(tl.*.base, sx, sy, sx_out, sy_out)) |s| return s;
        }
        return null;
    }

    fn updatePointerFocus(self: *Compositor, time_msec: u32) void {
        self.updatePointerFocusInner(time_msec);
        self.syncConstraint();
    }

    fn updatePointerFocusInner(self: *Compositor, time_msec: u32) void {
        const cur = self.cursor orelse return;
        const seat = self.seat orelse return;

        // Implicit grab, as sway's seatop_down: while a button is held, the
        // surface that got the press keeps the pointer, so its release
        // reaches it. wlroots forgets the held buttons when pointer focus
        // moves and drops their release: a menu opening under the pointer
        // on a right press, or a drag over a neighbour, left the client with
        // a button that never came up (T343).
        if (seat.pointer_state.button_count > 0 and seat.pointer_state.focused_surface != null) {
            c.wlr_seat_pointer_notify_motion(seat, time_msec, cur.x - self.down_ox, cur.y - self.down_oy);
            return;
        }
        const lx: f32 = @floatCast(cur.x);
        const ly: f32 = @floatCast(cur.y);

        // Layer surfaces (slurp's picker) sit over everything, segel's UI too.
        var lsx: f64 = 0;
        var lsy: f64 = 0;
        if (self.layerSurfaceAt(cur.x, cur.y, &lsx, &lsy)) |s| {
            if (seat.pointer_state.focused_surface != s and !self.cursor_hidden) self.setDefaultCursor();
            c.wlr_seat_pointer_notify_enter(seat, s, lsx, lsy);
            c.wlr_seat_pointer_notify_motion(seat, time_msec, lsx, lsy);
            return;
        }

        // Clickable compositor UI overlays (tab bar, palette, notifications, hints) sit above windows.
        if (self.scene.ui_tree.hitTest(lx, ly) != null) {
            if (seat.pointer_state.focused_surface != null) {
                c.wlr_seat_pointer_notify_clear_focus(seat);
                if (!self.cursor_hidden) self.setDefaultCursor();
            }
            return;
        }

        // Menus first: they sit over every window and may hang past their own.
        var psx: f64 = 0;
        var psy: f64 = 0;
        if (self.popupSurfaceAt(cur.x, cur.y, &psx, &psy)) |ps| {
            if (seat.pointer_state.focused_surface != ps and !self.cursor_hidden) self.setDefaultCursor();
            c.wlr_seat_pointer_notify_enter(seat, ps, psx, psy);
            c.wlr_seat_pointer_notify_motion(seat, time_msec, psx, psy);
            return;
        }

        if (self.scene.windowAt(lx, ly)) |pw| {
            if (self.getWindowById(pw.win_id)) |w| {
                if (w.toplevel) |tl| {
                    const sx = cur.x - @as(f64, @floatFromInt(pw.x));
                    const sy = cur.y - @as(f64, @floatFromInt(pw.y));
                    var sub_sx: f64 = sx;
                    var sub_sy: f64 = sy;
                    const geo_x: f64 = @floatFromInt(tl.*.base.*.geometry.x);
                    const geo_y: f64 = @floatFromInt(tl.*.base.*.geometry.y);
                    const hit_surf = c.wlr_xdg_surface_surface_at(tl.*.base, sx + geo_x, sy + geo_y, &sub_sx, &sub_sy);
                    const target_surf = hit_surf orelse tl.*.base.*.surface;
                    const final_sx = if (hit_surf != null) sub_sx else sx;
                    const final_sy = if (hit_surf != null) sub_sy else sy;

                    if (seat.pointer_state.focused_surface != target_surf and !self.cursor_hidden) {
                        self.setDefaultCursor();
                    }
                    c.wlr_seat_pointer_notify_enter(seat, target_surf, final_sx, final_sy);
                    c.wlr_seat_pointer_notify_motion(seat, time_msec, final_sx, final_sy);
                    return;
                }
            }
        }
        if (seat.pointer_state.focused_surface != null) {
            c.wlr_seat_pointer_notify_clear_focus(seat);
            if (!self.cursor_hidden) self.setDefaultCursor();
        }
    }

    /// One line in the session log for the first motion and the first button, so a
    /// bare-metal log shows whether the pointer reached segel and a client.
    fn logPointerOnce(self: *Compositor, what: []const u8, flag: *bool) void {
        if (flag.*) return;
        flag.* = true;
        const cur = self.cursor orelse return;
        const seat = self.seat orelse return;
        std.debug.print("segel: pointer: first {s} at {d:.0},{d:.0}; client focus {s}; seat caps {d}\n", .{
            what,
            cur.x,
            cur.y,
            if (seat.pointer_state.focused_surface != null) "yes" else "no",
            seat.capabilities,
        });
    }

    fn onCursorMotion(listener: [*c]c.wl_listener, data: ?*anyopaque) callconv(.c) void {
        const self: *Compositor = @fieldParentPtr("l_cursor_motion", @as(*c.wl_listener, @ptrCast(listener)));
        const ev: *c.wlr_pointer_motion_event = @ptrCast(@alignCast(data orelse return));
        self.noteActivity();
        self.showCursor();
        self.pointerMotion(ev.time_msec, &ev.pointer.*.base, ev.delta_x, ev.delta_y, ev.unaccel_dx, ev.unaccel_dy);
        self.logPointerOnce("motion", &self.logged_first_motion);
        self.scheduleDamaged();
    }

    fn onCursorMotionAbs(listener: [*c]c.wl_listener, data: ?*anyopaque) callconv(.c) void {
        const self: *Compositor = @fieldParentPtr("l_cursor_motion_abs", @as(*c.wl_listener, @ptrCast(listener)));
        const ev: *c.wlr_pointer_motion_absolute_event = @ptrCast(@alignCast(data orelse return));
        self.noteActivity();
        self.showCursor();
        // As relative motion (sway does the same), so a lock or confinement
        // holds for a tablet or an absolute virtual pointer too.
        if (self.cursor) |cur| {
            var lx: f64 = 0;
            var ly: f64 = 0;
            c.wlr_cursor_absolute_to_layout_coords(cur, &ev.pointer.*.base, ev.x, ev.y, &lx, &ly);
            const dx = lx - cur.x;
            const dy = ly - cur.y;
            self.pointerMotion(ev.time_msec, &ev.pointer.*.base, dx, dy, dx, dy);
        }
        self.logPointerOnce("motion", &self.logged_first_motion);
        self.scheduleDamaged();
    }

    fn handlePointerButton(self: *Compositor, time_msec: u32, button: u32, state: c.wl_pointer_button_state) void {
        self.showCursor();
        const cur = self.cursor orelse return;
        const lx: f32 = @floatCast(cur.x);
        const ly: f32 = @floatCast(cur.y);

        // A press segel's UI takes keeps its release: no client gets a
        // release it never saw the press of.
        const bit: u8 = if (button >= BTN_MOUSE and button < BTN_MOUSE + 8) @as(u8, 1) << @intCast(button - BTN_MOUSE) else 0;
        if (state != c.WL_POINTER_BUTTON_STATE_PRESSED and (self.ui_buttons & bit) != 0) {
            self.ui_buttons &= ~bit;
            return;
        }
        var on_layer_x: f64 = 0;
        var on_layer_y: f64 = 0;
        const on_layer = self.layerSurfaceAt(cur.x, cur.y, &on_layer_x, &on_layer_y) != null;
        if (state == c.WL_POINTER_BUTTON_STATE_PRESSED and !on_layer) {
            if (self.scene.ui_tree.hitTest(lx, ly)) |click_id| {
                self.ui_buttons |= bit;
                self.events.push(.{ .kind = .ui_click, .id = click_id, .a = button });
                return;
            }
            // A click on a menu is the menu's, even where it hangs over
            // another window: focus stays, so the menu is not dismissed.
            var psx: f64 = 0;
            var psy: f64 = 0;
            const on_popup = self.popupSurfaceAt(cur.x, cur.y, &psx, &psy) != null;
            if (!on_popup) {
                if (self.scene.windowAt(lx, ly)) |pw| {
                    if (pw.win_id != self.focused_win_id) {
                        self.focusWindow(pw.win_id);
                        self.events.push(.{ .kind = .window_focus, .id = pw.win_id });
                    }
                }
            }
        }
        self.logPointerOnce("button", &self.logged_first_button);
        if (self.seat) |seat| {
            if (state == c.WL_POINTER_BUTTON_STATE_PRESSED) {
                self.updatePointerFocus(time_msec);
                if (seat.pointer_state.button_count == 0) {
                    self.down_ox = cur.x - seat.pointer_state.sx;
                    self.down_oy = cur.y - seat.pointer_state.sy;
                }
                _ = c.wlr_seat_pointer_notify_button(seat, time_msec, button, state);
            } else {
                // The release goes where the press went; then the pointer
                // may move on (into a menu that opened under it).
                _ = c.wlr_seat_pointer_notify_button(seat, time_msec, button, state);
                self.updatePointerFocus(time_msec);
            }
        }
        self.scheduleAllOutputs();
    }

    fn onCursorButton(listener: [*c]c.wl_listener, data: ?*anyopaque) callconv(.c) void {
        const self: *Compositor = @fieldParentPtr("l_cursor_button", @as(*c.wl_listener, @ptrCast(listener)));
        const ev: *c.wlr_pointer_button_event = @ptrCast(@alignCast(data orelse return));
        self.noteActivity();
        self.handlePointerButton(ev.time_msec, ev.button, ev.state);
    }

    fn onCursorAxis(listener: [*c]c.wl_listener, data: ?*anyopaque) callconv(.c) void {
        const self: *Compositor = @fieldParentPtr("l_cursor_axis", @as(*c.wl_listener, @ptrCast(listener)));
        const ev: *c.wlr_pointer_axis_event = @ptrCast(@alignCast(data orelse return));
        self.noteActivity();
        self.showCursor();
        if (self.seat) |seat| {
            // Always refresh pointer focus against the current scene before routing
            // axis events so scrolling immediately targets the visible window after
            // keyboard tab/workspace switches or Tern-pair splits without needing
            // a prior pointer motion event.
            self.updatePointerFocus(ev.time_msec);
            // Apply Hyprland's touchpad scroll_factor = 0.5
            c.wlr_seat_pointer_notify_axis(
                seat,
                ev.time_msec,
                ev.orientation,
                ev.delta * 0.5,
                ev.delta_discrete,
                ev.source,
                ev.relative_direction,
            );
        }
    }

    fn onCursorFrame(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const self: *Compositor = @fieldParentPtr("l_cursor_frame", @as(*c.wl_listener, @ptrCast(listener)));
        if (self.seat) |seat| c.wlr_seat_pointer_notify_frame(seat);
    }

    // Touchpad gestures. libinput's swipe, pinch and hold reach the cursor
    // (wlroots' libinput backend turns them into wlr_pointer events) and go on
    // to the client under the pointer through zwp_pointer_gestures_v1.

    /// The gestures global and the seat, with pointer focus brought up to date,
    /// or null when either is missing.
    fn gestureSeat(self: *Compositor, time_msec: u32) ?struct { *c.wlr_pointer_gestures_v1, *c.wlr_seat } {
        self.noteActivity();
        const g = self.gestures orelse return null;
        const seat = self.seat orelse return null;
        self.showCursor();
        if (seat.pointer_state.focused_surface == null) self.updatePointerFocus(time_msec);
        self.logPointerOnce("gesture", &self.logged_first_gesture);
        return .{ g, seat };
    }

    fn onSwipeBegin(listener: [*c]c.wl_listener, data: ?*anyopaque) callconv(.c) void {
        const self: *Compositor = @fieldParentPtr("l_swipe_begin", @as(*c.wl_listener, @ptrCast(listener)));
        const ev: *c.wlr_pointer_swipe_begin_event = @ptrCast(@alignCast(data orelse return));
        const g, const seat = self.gestureSeat(ev.time_msec) orelse return;
        c.wlr_pointer_gestures_v1_send_swipe_begin(g, seat, ev.time_msec, ev.fingers);
    }

    fn onSwipeUpdate(listener: [*c]c.wl_listener, data: ?*anyopaque) callconv(.c) void {
        const self: *Compositor = @fieldParentPtr("l_swipe_update", @as(*c.wl_listener, @ptrCast(listener)));
        const ev: *c.wlr_pointer_swipe_update_event = @ptrCast(@alignCast(data orelse return));
        const g, const seat = self.gestureSeat(ev.time_msec) orelse return;
        c.wlr_pointer_gestures_v1_send_swipe_update(g, seat, ev.time_msec, ev.dx, ev.dy);
    }

    fn onSwipeEnd(listener: [*c]c.wl_listener, data: ?*anyopaque) callconv(.c) void {
        const self: *Compositor = @fieldParentPtr("l_swipe_end", @as(*c.wl_listener, @ptrCast(listener)));
        const ev: *c.wlr_pointer_swipe_end_event = @ptrCast(@alignCast(data orelse return));
        const g, const seat = self.gestureSeat(ev.time_msec) orelse return;
        c.wlr_pointer_gestures_v1_send_swipe_end(g, seat, ev.time_msec, ev.cancelled);
    }

    fn onPinchBegin(listener: [*c]c.wl_listener, data: ?*anyopaque) callconv(.c) void {
        const self: *Compositor = @fieldParentPtr("l_pinch_begin", @as(*c.wl_listener, @ptrCast(listener)));
        const ev: *c.wlr_pointer_pinch_begin_event = @ptrCast(@alignCast(data orelse return));
        const g, const seat = self.gestureSeat(ev.time_msec) orelse return;
        c.wlr_pointer_gestures_v1_send_pinch_begin(g, seat, ev.time_msec, ev.fingers);
    }

    fn onPinchUpdate(listener: [*c]c.wl_listener, data: ?*anyopaque) callconv(.c) void {
        const self: *Compositor = @fieldParentPtr("l_pinch_update", @as(*c.wl_listener, @ptrCast(listener)));
        const ev: *c.wlr_pointer_pinch_update_event = @ptrCast(@alignCast(data orelse return));
        const g, const seat = self.gestureSeat(ev.time_msec) orelse return;
        c.wlr_pointer_gestures_v1_send_pinch_update(g, seat, ev.time_msec, ev.dx, ev.dy, ev.scale, ev.rotation);
    }

    fn onPinchEnd(listener: [*c]c.wl_listener, data: ?*anyopaque) callconv(.c) void {
        const self: *Compositor = @fieldParentPtr("l_pinch_end", @as(*c.wl_listener, @ptrCast(listener)));
        const ev: *c.wlr_pointer_pinch_end_event = @ptrCast(@alignCast(data orelse return));
        const g, const seat = self.gestureSeat(ev.time_msec) orelse return;
        c.wlr_pointer_gestures_v1_send_pinch_end(g, seat, ev.time_msec, ev.cancelled);
    }

    fn onHoldBegin(listener: [*c]c.wl_listener, data: ?*anyopaque) callconv(.c) void {
        const self: *Compositor = @fieldParentPtr("l_hold_begin", @as(*c.wl_listener, @ptrCast(listener)));
        const ev: *c.wlr_pointer_hold_begin_event = @ptrCast(@alignCast(data orelse return));
        const g, const seat = self.gestureSeat(ev.time_msec) orelse return;
        c.wlr_pointer_gestures_v1_send_hold_begin(g, seat, ev.time_msec, ev.fingers);
    }

    fn onHoldEnd(listener: [*c]c.wl_listener, data: ?*anyopaque) callconv(.c) void {
        const self: *Compositor = @fieldParentPtr("l_hold_end", @as(*c.wl_listener, @ptrCast(listener)));
        const ev: *c.wlr_pointer_hold_end_event = @ptrCast(@alignCast(data orelse return));
        const g, const seat = self.gestureSeat(ev.time_msec) orelse return;
        c.wlr_pointer_gestures_v1_send_hold_end(g, seat, ev.time_msec, ev.cancelled);
    }

    pub const GestureKind = types.GestureKind;
    pub const GesturePhase = types.GesturePhase;

    /// A touchpad gesture as if libinput had sent it, emitted on the cursor's
    /// signals so it takes a real one's path (for tests and scripts). UPDATE
    /// carries dx, dy, scale and rotation (swipe uses dx and dy; hold has no
    /// update). False when there is no cursor or the phase does not apply.
    pub fn injectGesture(self: *Compositor, kind: GestureKind, phase: GesturePhase, fingers: u32, dx: f64, dy: f64, scale: f64, rotation: f64) bool {
        const cur = self.cursor orelse return false;
        const t: u32 = @truncate(@as(u64, @intCast(@max(0, nowMs()))));
        const cancelled = phase == .cancel;
        switch (kind) {
            .swipe => switch (phase) {
                .begin => {
                    var ev: c.wlr_pointer_swipe_begin_event = .{ .pointer = null, .time_msec = t, .fingers = fingers };
                    c.wl_signal_emit_mutable(&cur.*.events.swipe_begin, &ev);
                },
                .update => {
                    var ev: c.wlr_pointer_swipe_update_event = .{ .pointer = null, .time_msec = t, .fingers = fingers, .dx = dx, .dy = dy };
                    c.wl_signal_emit_mutable(&cur.*.events.swipe_update, &ev);
                },
                .end, .cancel => {
                    var ev: c.wlr_pointer_swipe_end_event = .{ .pointer = null, .time_msec = t, .cancelled = cancelled };
                    c.wl_signal_emit_mutable(&cur.*.events.swipe_end, &ev);
                },
            },
            .pinch => switch (phase) {
                .begin => {
                    var ev: c.wlr_pointer_pinch_begin_event = .{ .pointer = null, .time_msec = t, .fingers = fingers };
                    c.wl_signal_emit_mutable(&cur.*.events.pinch_begin, &ev);
                },
                .update => {
                    var ev: c.wlr_pointer_pinch_update_event = .{ .pointer = null, .time_msec = t, .fingers = fingers, .dx = dx, .dy = dy, .scale = scale, .rotation = rotation };
                    c.wl_signal_emit_mutable(&cur.*.events.pinch_update, &ev);
                },
                .end, .cancel => {
                    var ev: c.wlr_pointer_pinch_end_event = .{ .pointer = null, .time_msec = t, .cancelled = cancelled };
                    c.wl_signal_emit_mutable(&cur.*.events.pinch_end, &ev);
                },
            },
            .hold => switch (phase) {
                .begin => {
                    var ev: c.wlr_pointer_hold_begin_event = .{ .pointer = null, .time_msec = t, .fingers = fingers };
                    c.wl_signal_emit_mutable(&cur.*.events.hold_begin, &ev);
                },
                .update => return false,
                .end, .cancel => {
                    var ev: c.wlr_pointer_hold_end_event = .{ .pointer = null, .time_msec = t, .cancelled = cancelled };
                    c.wl_signal_emit_mutable(&cur.*.events.hold_end, &ev);
                },
            },
        }
        return true;
    }

    fn onRequestSetCursor(listener: [*c]c.wl_listener, data: ?*anyopaque) callconv(.c) void {
        const self: *Compositor = @fieldParentPtr("l_req_set_cursor", @as(*c.wl_listener, @ptrCast(listener)));
        const ev: *c.wlr_seat_pointer_request_set_cursor_event = @ptrCast(@alignCast(data orelse return));
        if (self.seat) |seat| {
            if (seat.pointer_state.focused_client != ev.seat_client) return;
        }
        if (self.cursor_hidden) return;
        if (self.cursor) |cur| {
            self.setCursorSurface(ev.surface);
            c.wlr_cursor_set_surface(cur, ev.surface, ev.hotspot_x, ev.hotspot_y);
            self.scheduleAllOutputs();
        }
    }

    fn onRequestCursorShape(listener: [*c]c.wl_listener, data: ?*anyopaque) callconv(.c) void {
        const self: *Compositor = @fieldParentPtr("l_req_cursor_shape", @as(*c.wl_listener, @ptrCast(listener)));
        const ev: *c.wlr_cursor_shape_manager_v1_request_set_shape_event = @ptrCast(@alignCast(data orelse return));
        if (ev.tablet_tool != null) return;
        if (self.seat) |seat| {
            if (seat.pointer_state.focused_client != ev.seat_client) return;
        }
        if (self.cursor_hidden) return;
        if (self.cursor) |cur| {
            if (self.xcursor_mgr) |mgr| {
                self.setCursorSurface(null);
                c.wlr_cursor_set_xcursor(cur, mgr, c.wlr_cursor_shape_v1_name(ev.shape));
                self.scheduleAllOutputs();
            }
        }
    }

    fn onRequestSetSelection(listener: [*c]c.wl_listener, data: ?*anyopaque) callconv(.c) void {
        const self: *Compositor = @fieldParentPtr("l_req_set_selection", @as(*c.wl_listener, @ptrCast(listener)));
        const ev: *c.wlr_seat_request_set_selection_event = @ptrCast(@alignCast(data orelse return));
        if (self.seat) |seat| c.wlr_seat_set_selection(seat, ev.source, ev.serial);
    }

    fn onNewToplevel(listener: [*c]c.wl_listener, data: ?*anyopaque) callconv(.c) void {
        const self: *Compositor = @fieldParentPtr("l_new_toplevel", @as(*c.wl_listener, @ptrCast(listener)));
        const tl: *c.wlr_xdg_toplevel = @ptrCast(@alignCast(data orelse return));

        for (&self.windows) |*slot| {
            if (!slot.used) {
                const wid = self.next_win_id;
                self.next_win_id += 1;
                slot.* = .{ .used = true, .mapped = false, .id = wid, .comp = self, .toplevel = tl };
                Window.copyStr(&slot.app_id, &slot.app_id_len, tl.app_id);
                Window.copyStr(&slot.title, &slot.title_len, tl.title);
                tl.base.*.data = @ptrCast(slot);

                // Notify client of exact 1.6x fractional scale immediately.
                c.wlr_fractional_scale_v1_notify_scale(tl.base.*.surface, if (self.client_scale > 0) self.client_scale else limits.m1_scale);

                addListener(&tl.base.*.surface.*.events.map, &slot.l_map, onWinMap);
                addListener(&tl.base.*.surface.*.events.unmap, &slot.l_unmap, onWinUnmap);
                addListener(&tl.base.*.surface.*.events.commit, &slot.l_commit, onWinCommit);
                addListener(&tl.events.destroy, &slot.l_destroy, onWinDestroy);
                addListener(&tl.events.set_title, &slot.l_set_title, onWinSetTitle);
                addListener(&tl.events.set_app_id, &slot.l_set_app_id, onWinSetAppId);
                addListener(&tl.events.request_fullscreen, &slot.l_req_fullscreen, onWinReqFullscreen);
                addListener(&tl.events.request_maximize, &slot.l_req_maximize, onWinReqMaximize);
                addListener(&tl.base.*.surface.*.events.new_subsurface, &slot.l_new_subsurface, onWinNewSubsurface);
                return;
            }
        }
        // Every slot taken: an untracked toplevel would never be configured
        // and its app would hang, so fail its client loudly instead.
        std.debug.print("segel: {d} windows open; refusing a new toplevel (no_memory)\n", .{limits.windows_max});
        c.wl_resource_post_no_memory(tl.resource);
    }

    // Layer shell (T353).

    fn onNewLayer(listener: [*c]c.wl_listener, data: ?*anyopaque) callconv(.c) void {
        const self: *Compositor = @fieldParentPtr("l_new_layer", @as(*c.wl_listener, @ptrCast(listener)));
        const ls: *c.wlr_layer_surface_v1 = @ptrCast(@alignCast(data orelse return));
        if (ls.output == null) {
            const slot = self.primarySlot() orelse {
                c.wlr_layer_surface_v1_destroy(ls);
                return;
            };
            ls.output = slot.wlr_output;
        }
        for (&self.layers) |*slot| {
            if (slot.used) continue;
            slot.* = .{ .used = true, .comp = self, .ls = ls };
            addListener(&ls.surface.*.events.commit, &slot.l_commit, onLayerCommit);
            addListener(&ls.surface.*.events.map, &slot.l_map, onLayerMap);
            addListener(&ls.surface.*.events.unmap, &slot.l_unmap, onLayerUnmap);
            addListener(&ls.events.destroy, &slot.l_destroy, onLayerDestroy);
            addListener(&ls.surface.*.events.new_subsurface, &slot.l_new_subsurface, onLayerNewSubsurface);
            return;
        }
        std.debug.print("segel: {d} layer surfaces open; refusing a new one\n", .{limits.layers_max});
        c.wlr_layer_surface_v1_destroy(ls);
    }

    /// Place SLOT's surface on the primary output from its anchors and
    /// margins, and configure it when its size changed or it never was.
    fn arrangeLayer(self: *Compositor, slot: *LayerSlot, initial: bool) void {
        const ls = slot.ls orelse return;
        const st = &ls.*.current;
        const ow, const oh = self.outputSize();
        const top = (st.anchor & c.ZWLR_LAYER_SURFACE_V1_ANCHOR_TOP) != 0;
        const bottom = (st.anchor & c.ZWLR_LAYER_SURFACE_V1_ANCHOR_BOTTOM) != 0;
        const left = (st.anchor & c.ZWLR_LAYER_SURFACE_V1_ANCHOR_LEFT) != 0;
        const right = (st.anchor & c.ZWLR_LAYER_SURFACE_V1_ANCHOR_RIGHT) != 0;
        const ml: i32 = st.margin.left;
        const mr: i32 = st.margin.right;
        const mt: i32 = st.margin.top;
        const mb: i32 = st.margin.bottom;
        const w: i32 = if (st.desired_width == 0) @max(0, ow - ml - mr) else @intCast(st.desired_width);
        const h: i32 = if (st.desired_height == 0) @max(0, oh - mt - mb) else @intCast(st.desired_height);
        slot.x = if (left and !right) ml else if (right and !left) ow - w - mr else @divTrunc(ow - w, 2);
        slot.y = if (top and !bottom) mt else if (bottom and !top) oh - h - mb else @divTrunc(oh - h, 2);
        const uw: u32 = @intCast(w);
        const uh: u32 = @intCast(h);
        if (initial or uw != slot.w or uh != slot.h) {
            slot.w = uw;
            slot.h = uh;
            _ = c.wlr_layer_surface_v1_configure(ls, uw, uh);
        }
    }

    fn onLayerCommit(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const slot: *LayerSlot = @fieldParentPtr("l_commit", @as(*c.wl_listener, @ptrCast(listener)));
        const ls = slot.ls orelse return;
        const comp = slot.comp;
        comp.arrangeLayer(slot, ls.*.initial_commit);
        comp.scene.markFullDamage();
        comp.scheduleAllOutputs();
    }

    /// Keyboard and pointer after a layer surface came or went.
    fn layersChanged(self: *Compositor) void {
        if (!self.running) return;
        self.focusWindow(self.focused_win_id);
        const t: u32 = @truncate(@as(u64, @intCast(@max(0, nowMs()))));
        self.updatePointerFocus(t);
        self.scene.markFullDamage();
        self.scheduleAllOutputs();
    }

    fn onLayerMap(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const slot: *LayerSlot = @fieldParentPtr("l_map", @as(*c.wl_listener, @ptrCast(listener)));
        slot.mapped = true;
        slot.comp.layersChanged();
    }

    fn onLayerUnmap(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const slot: *LayerSlot = @fieldParentPtr("l_unmap", @as(*c.wl_listener, @ptrCast(listener)));
        slot.mapped = false;
        slot.comp.layersChanged();
    }

    fn onLayerDestroy(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const slot: *LayerSlot = @fieldParentPtr("l_destroy", @as(*c.wl_listener, @ptrCast(listener)));
        const comp = slot.comp;
        removeListener(&slot.l_commit);
        removeListener(&slot.l_map);
        removeListener(&slot.l_unmap);
        removeListener(&slot.l_destroy);
        removeListener(&slot.l_new_subsurface);
        slot.* = .{};
        comp.layersChanged();
    }

    fn onWinNewSubsurface(listener: [*c]c.wl_listener, data: ?*anyopaque) callconv(.c) void {
        const w: *Window = @fieldParentPtr("l_new_subsurface", @as(*c.wl_listener, @ptrCast(listener)));
        w.comp.trackSubsurface(@ptrCast(@alignCast(data orelse return)));
    }

    fn onPopupNewSubsurface(listener: [*c]c.wl_listener, data: ?*anyopaque) callconv(.c) void {
        const slot: *PopupSlot = @fieldParentPtr("l_new_subsurface", @as(*c.wl_listener, @ptrCast(listener)));
        slot.comp.trackSubsurface(@ptrCast(@alignCast(data orelse return)));
    }

    fn onLayerNewSubsurface(listener: [*c]c.wl_listener, data: ?*anyopaque) callconv(.c) void {
        const slot: *LayerSlot = @fieldParentPtr("l_new_subsurface", @as(*c.wl_listener, @ptrCast(listener)));
        slot.comp.trackSubsurface(@ptrCast(@alignCast(data orelse return)));
    }

    fn onSubNewSubsurface(listener: [*c]c.wl_listener, data: ?*anyopaque) callconv(.c) void {
        const slot: *SubsurfaceSlot = @fieldParentPtr("l_new_subsurface", @as(*c.wl_listener, @ptrCast(listener)));
        slot.comp.trackSubsurface(@ptrCast(@alignCast(data orelse return)));
    }

    /// Follow SUB's commits, its own subsurfaces and its end, so the screen
    /// redraws when it changes (see SubsurfaceSlot).
    fn trackSubsurface(self: *Compositor, sub: *c.wlr_subsurface) void {
        for (&self.subsurfaces) |*slot| {
            if (slot.used) continue;
            slot.* = .{ .used = true, .comp = self, .sub = sub };
            addListener(&sub.surface.*.events.commit, &slot.l_commit, onSubCommit);
            addListener(&sub.surface.*.events.unmap, &slot.l_unmap, onSubUnmap);
            addListener(&sub.events.destroy, &slot.l_destroy, onSubDestroy);
            addListener(&sub.surface.*.events.new_subsurface, &slot.l_new_subsurface, onSubNewSubsurface);
            return;
        }
        if (!self.subsurfaces_full_logged) {
            self.subsurfaces_full_logged = true;
            std.debug.print("segel: {d} subsurfaces tracked; the commits of more add no damage\n", .{limits.subsurfaces_max});
        }
    }

    /// SURF's last commit carried no buffer, damage, region, transform,
    /// scale, viewport or offset, and SURF has no subsurfaces whose place it
    /// could have applied: nothing on screen changed.
    fn inertCommit(surf: *c.wlr_surface) bool {
        const visible: u32 = ~@as(u32, c.WLR_SURFACE_STATE_FRAME_CALLBACK_LIST | c.WLR_SURFACE_STATE_INPUT_REGION);
        if (surf.current.committed & visible != 0) return false;
        return c.wl_list_empty(&surf.current.subsurfaces_above) != 0 and c.wl_list_empty(&surf.current.subsurfaces_below) != 0;
    }

    fn onSubCommit(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const slot: *SubsurfaceSlot = @fieldParentPtr("l_commit", @as(*c.wl_listener, @ptrCast(listener)));
        // The video on the overlay plane: a new buffer for the plane, nothing
        // composed (render/plane.zig). The renderer recomposes if its size or
        // place changed.
        if (slot.sub) |sub| {
            // scheduleDamaged, not scheduleAllOutputs: that repaints everything.
            if (slot.comp.gpu.videoCommitted(sub.surface)) {
                slot.comp.scheduleDamaged();
                return;
            }
            // A commit that changes nothing drawn (mpv commits its empty OSD
            // subsurface above the video every frame): its frame callbacks
            // want a frame, not a repaint, so the video stays plane-only.
            if (inertCommit(sub.surface)) {
                slot.comp.scheduleDamaged();
                return;
            }
        }
        slot.comp.scene.markFullDamage();
        slot.comp.scheduleAllOutputs();
    }

    fn onSubUnmap(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const slot: *SubsurfaceSlot = @fieldParentPtr("l_unmap", @as(*c.wl_listener, @ptrCast(listener)));
        const sub = slot.sub orelse return;
        slot.comp.gpu.forgetSurface(sub.surface);
        leaveAllOutputs(sub.surface);
    }

    fn onSubDestroy(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const slot: *SubsurfaceSlot = @fieldParentPtr("l_destroy", @as(*c.wl_listener, @ptrCast(listener)));
        const comp = slot.comp;
        if (slot.sub) |sub| comp.gpu.forgetSurface(sub.surface);
        removeListener(&slot.l_commit);
        removeListener(&slot.l_unmap);
        removeListener(&slot.l_destroy);
        removeListener(&slot.l_new_subsurface);
        slot.* = .{};
        comp.scene.markFullDamage();
        comp.scheduleAllOutputs();
        // The pointer may now be over the window under where it was.
        const t: u32 = @truncate(@as(u64, @intCast(@max(0, nowMs()))));
        comp.updatePointerFocus(t);
    }

    /// The surface of the topmost mapped layer surface that asked for the
    /// keyboard exclusively, or null.
    fn exclusiveLayer(self: *Compositor) ?*c.wlr_surface {
        var found: ?*c.wlr_surface = null;
        for (&self.layers) |*l| {
            if (!l.above()) continue;
            const ls = l.ls orelse continue;
            if (ls.*.current.keyboard_interactive == c.ZWLR_LAYER_SURFACE_V1_KEYBOARD_INTERACTIVITY_EXCLUSIVE) found = ls.*.surface;
        }
        return found;
    }

    /// The layer surface (top or overlay) under layout point LX, LY, overlay
    /// first, with the point in its coordinates; null when there is none.
    fn layerSurfaceAt(self: *Compositor, lx: f64, ly: f64, sx_out: *f64, sy_out: *f64) ?*c.wlr_surface {
        for ([_]u32{ c.ZWLR_LAYER_SHELL_V1_LAYER_OVERLAY, c.ZWLR_LAYER_SHELL_V1_LAYER_TOP }) |layer| {
            var i: usize = self.layers.len;
            while (i > 0) {
                i -= 1;
                const l = &self.layers[i];
                if (!l.above()) continue;
                const ls = l.ls orelse continue;
                if (ls.*.current.layer != layer) continue;
                const sx = lx - @as(f64, @floatFromInt(l.x));
                const sy = ly - @as(f64, @floatFromInt(l.y));
                if (c.wlr_layer_surface_v1_surface_at(ls, sx, sy, sx_out, sy_out)) |s| return s;
            }
        }
        return null;
    }

    /// The window a popup belongs to: up its parents to the toplevel. Null for
    /// a popup of something else (a layer surface).
    fn popupWindow(popup: *c.wlr_xdg_popup) ?*Window {
        var parent: ?*c.wlr_surface = popup.parent;
        while (parent) |ps| {
            if (c.wlr_xdg_toplevel_try_from_wlr_surface(ps)) |tl| return @ptrCast(@alignCast(tl.*.base.*.data orelse return null));
            const pp = c.wlr_xdg_popup_try_from_wlr_surface(ps) orelse return null;
            parent = pp.*.parent;
        }
        return null;
    }

    fn onNewPopup(listener: [*c]c.wl_listener, data: ?*anyopaque) callconv(.c) void {
        const self: *Compositor = @fieldParentPtr("l_new_popup", @as(*c.wl_listener, @ptrCast(listener)));
        const popup: *c.wlr_xdg_popup = @ptrCast(@alignCast(data orelse return));
        for (&self.popups) |*slot| {
            if (slot.used) continue;
            slot.* = .{ .used = true, .comp = self, .popup = popup };
            addListener(&popup.base.*.surface.*.events.commit, &slot.l_commit, onPopupCommit);
            addListener(&popup.base.*.surface.*.events.unmap, &slot.l_unmap, onPopupUnmap);
            addListener(&popup.events.reposition, &slot.l_reposition, onPopupReposition);
            addListener(&popup.events.destroy, &slot.l_destroy, onPopupDestroy);
            addListener(&popup.base.*.surface.*.events.new_subsurface, &slot.l_new_subsurface, onPopupNewSubsurface);
            return;
        }
        // Every slot taken: an untracked popup would never be configured and
        // its grab would hold the pointer with nothing on screen.
        std.debug.print("segel: {d} popups open; refusing a new one (no_memory)\n", .{limits.popups_max});
        c.wl_resource_post_no_memory(popup.resource);
    }

    /// Keep a popup on the output its window is on, flipping or sliding it as
    /// its positioner allows (sway's popup_unconstrain), and schedule its
    /// configure. wlroots sends a popup no configure by itself: without this
    /// it never maps, while its grab holds the pointer and keyboard (T343).
    fn configurePopup(self: *Compositor, slot: *PopupSlot) void {
        const popup = slot.popup orelse return;
        const w = popupWindow(popup) orelse {
            _ = c.wlr_xdg_surface_schedule_configure(popup.base);
            return;
        };
        const tl = w.toplevel orelse return;
        const pw = self.scene.placed(w.id) orelse {
            _ = c.wlr_xdg_surface_schedule_configure(popup.base);
            return;
        };
        slot.placed_in = .{ pw.x, pw.y, pw.w, pw.h };
        const ow, const oh = self.outputSize();
        const box = c.wlr_box{
            .x = -pw.x + tl.*.base.*.geometry.x,
            .y = -pw.y + tl.*.base.*.geometry.y,
            .width = ow,
            .height = oh,
        };
        // Re-derive unconstrained geometry from rules before unconstraining:
        // wlroots mutates scheduled.geometry in place, so a reactive popup
        // previously shrunk/slid/flipped would otherwise stay constrained even
        // after its window or parent popup moves into space where it fits.
        c.wlr_xdg_positioner_rules_get_geometry(&popup.scheduled.rules, &popup.scheduled.geometry);
        c.wlr_xdg_popup_unconstrain_from_box(popup, &box);
    }

    fn onPopupCommit(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const slot: *PopupSlot = @fieldParentPtr("l_commit", @as(*c.wl_listener, @ptrCast(listener)));
        const popup = slot.popup orelse return;
        if (popup.base.*.initial_commit) slot.comp.configurePopup(slot);
        slot.comp.scene.markFullDamage();
        slot.comp.scheduleAllOutputs();
    }

    fn onPopupReposition(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const slot: *PopupSlot = @fieldParentPtr("l_reposition", @as(*c.wl_listener, @ptrCast(listener)));
        slot.comp.configurePopup(slot);
    }

    /// xdg_positioner.set_reactive: a reactive popup is placed again when its
    /// window's slot moves or resizes (a layout change), so it stays at its
    /// anchor and on the output. Called after each layout flip.
    fn replaceReactivePopups(self: *Compositor) void {
        for (&self.popups) |*slot| {
            if (!slot.used) continue;
            const popup = slot.popup orelse continue;
            if (!popup.scheduled.rules.reactive or !popup.base.*.initialized) continue;
            const w = popupWindow(popup) orelse continue;
            const pw = self.scene.placed(w.id) orelse continue;
            if (std.mem.eql(i32, &slot.placed_in, &[4]i32{ pw.x, pw.y, pw.w, pw.h })) continue;
            self.configurePopup(slot);
        }
    }

    fn onPopupUnmap(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const slot: *PopupSlot = @fieldParentPtr("l_unmap", @as(*c.wl_listener, @ptrCast(listener)));
        const popup = slot.popup orelse return;
        leaveAllOutputs(popup.base.*.surface);
    }

    fn releasePopup(slot: *PopupSlot) void {
        removeListener(&slot.l_commit);
        removeListener(&slot.l_unmap);
        removeListener(&slot.l_reposition);
        removeListener(&slot.l_destroy);
        removeListener(&slot.l_new_subsurface);
        slot.used = false;
        slot.popup = null;
    }

    fn onPopupDestroy(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const slot: *PopupSlot = @fieldParentPtr("l_destroy", @as(*c.wl_listener, @ptrCast(listener)));
        const comp = slot.comp;
        releasePopup(slot);
        comp.scene.markFullDamage();
        comp.scheduleAllOutputs();
        // The pointer may now be over the window under where the menu was.
        const t: u32 = @truncate(@as(u64, @intCast(@max(0, nowMs()))));
        comp.updatePointerFocus(t);
    }

    /// Dismiss every popup of W (popup_done to each, children first), which
    /// also ends their grab.
    fn closePopups(w: *Window) void {
        const tl = w.toplevel orelse return;
        const head: *c.wl_list = &tl.*.base.*.popups;
        while (c.wl_list_empty(head) == 0) {
            const popup: *c.wlr_xdg_popup = @fieldParentPtr("link", @as(*c.wl_list, head.next));
            c.wlr_xdg_popup_destroy(popup);
        }
    }

    fn onWinMap(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const w: *Window = @fieldParentPtr("l_map", @as(*c.wl_listener, @ptrCast(listener)));
        w.mapped = true;
        w.mapped_us = nowUs();
        w.shown_us = 0;
        if (w.toplevel) |tl| {
            Window.copyStr(&w.app_id, &w.app_id_len, tl.app_id);
            Window.copyStr(&w.title, &w.title_len, tl.title);
        }
        w.comp.ftlCreate(w);
        var ev = Event{ .kind = .window_map, .id = w.id };
        ev.setText(w.appIdSlice());
        ev.setExtra(w.titleSlice());
        w.comp.events.push(ev);
    }

    fn onWinUnmap(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const w: *Window = @fieldParentPtr("l_unmap", @as(*c.wl_listener, @ptrCast(listener)));
        // Latch a GPU close-ghost before the surface unmaps so closing a window
        // never punches a wallpaper hole while neighbors expand into its slot.
        if (w.comp.renderer) |r| {
            if (w.comp.scene.placed(w.id)) |pw| {
                if (w.toplevel) |tl| {
                    const scale: f32 = if (w.comp.client_scale > 0) w.comp.client_scale else limits.m1_scale;
                    const dur: u32 = if (w.comp.scene.motion_ms > 0) @min(w.comp.scene.motion_ms, 120) else 0;
                    w.comp.gpu.latchWindow(r, w.id, tl.*.base.*.surface, pw, scale, .close_ghost, dur, true);
                }
            }
        }
        w.mapped = false;
        if (w.toplevel) |tl| {
            if (w.comp.scanout_feedback_surf == tl.*.base.*.surface) {
                if (w.comp.linux_dmabuf) |dmabuf| _ = c.wlr_linux_dmabuf_v1_set_surface_feedback(dmabuf, tl.*.base.*.surface, null);
                w.comp.scanout_feedback_surf = null;
            }
        }
        ftlDestroy(w);
        w.comp.events.push(.{ .kind = .window_unmap, .id = w.id });
    }

    fn onWinCommit(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const w: *Window = @fieldParentPtr("l_commit", @as(*c.wl_listener, @ptrCast(listener)));
        const tl = w.toplevel orelse return;
        const surf = tl.base.*.surface;
        if (surf.*.buffer) |cbuf| {
            if (c.wlr_linux_drm_syncobj_v1_get_surface_state(surf)) |sync_st| {
                _ = c.wlr_linux_drm_syncobj_v1_state_signal_release_with_buffer(sync_st, &cbuf.*.base);
            }
        }
        if (tl.base.*.initial_commit) {
            // The first configure goes out here, once the surface is initialized;
            // wlroots aborts if anything schedules one earlier.
            if (w.deco) |deco| _ = c.wlr_xdg_toplevel_decoration_v1_set_mode(deco, c.WLR_XDG_TOPLEVEL_DECORATION_V1_MODE_SERVER_SIDE);
            // Clojure answers with the size it will map at (initialConfigure);
            // the step loop sends 0x0 if it has not within initial_configure_ms.
            Window.copyStr(&w.app_id, &w.app_id_len, tl.app_id);
            Window.copyStr(&w.title, &w.title_len, tl.title);
            w.awaiting_initial = true;
            w.created_ms = nowMs();
            var ev = Event{ .kind = .window_new, .id = w.id };
            ev.setText(w.appIdSlice());
            ev.setExtra(w.titleSlice());
            w.comp.events.push(ev);
            return;
        }
        if (w.comp.scene.onClientCommit(w.id, tl.base.*.current.configure_serial)) {
            w.comp.scene.perf.last_flip_wait_us = nowUs() - w.comp.scene.perf.staged_at_us;
            w.comp.applyStagedTransaction();
            w.comp.syncSuspendedStates();
            w.comp.replaceReactivePopups();
            w.comp.scheduleAllOutputs();
        }
        // Only commits for windows currently active in the committed scene
        // damage the screen: hidden windows AND windows waiting solely inside
        // pending_wins must NOT trigger a redraw of the old scene.
        const pw = w.comp.scene.placed(w.id) orelse return;
        {
            const scale: f32 = if (w.comp.client_scale > 0) w.comp.client_scale else limits.m1_scale;
            const ox = scene_mod.toPhysical(@floatFromInt(pw.x - tl.base.*.geometry.x), scale);
            const oy = scene_mod.toPhysical(@floatFromInt(pw.y - tl.base.*.geometry.y), scale);
            // A glass window's own frames leave the backdrop under it as it
            // was, so its live blur stays valid (render/glass.zig).
            const own = pw.glass;
            // Scaled bilinear sampling spreads a changed texel into the
            // physical pixel beside it: pad each rect by that.
            const pad: i32 = 2;
            var dmg: c.pixman_region32_t = undefined;
            c.pixman_region32_init(&dmg);
            defer c.pixman_region32_fini(&dmg);
            c.wlr_surface_get_effective_damage(surf, &dmg);
            // A new buffer size or geometry moves the buffer in its slot and
            // uncovers or covers the backdrop beside it (scene.placeBuffer),
            // which the surface's damage (its new extent only) misses:
            // repaint the whole slot. Also repaint whole slot if SGTG grid updated.
            const grid_updated = w.comp.gpu.termgrid.checkUpdated(@intCast(w.id));
            const g = tl.base.*.geometry;
            const drawn = [6]i32{ surf.*.current.width, surf.*.current.height, g.x, g.y, g.width, g.height };
            if (grid_updated or !std.mem.eql(i32, &drawn, &w.drawn)) {
                w.drawn = drawn;
                const slot = scene_mod.Rect{
                    .x = scene_mod.toPhysical(@floatFromInt(pw.x), scale) - pad,
                    .y = scene_mod.toPhysical(@floatFromInt(pw.y), scale) - pad,
                    .w = scene_mod.toPhysical(@floatFromInt(pw.w), scale) + 2 * pad,
                    .h = scene_mod.toPhysical(@floatFromInt(pw.h), scale) + 2 * pad,
                };
                if (own) w.comp.scene.addOwnDamage(w.id, slot) else w.comp.scene.addDamage(slot);
            }
            if (c.pixman_region32_not_empty(&dmg) != 0) {
                w.comp.scene.perf.client_commits += 1;
                var nrects: c_int = 0;
                const rects = c.pixman_region32_rectangles(&dmg, &nrects);
                const count: usize = @intCast(@max(0, nrects));
                for (0..count) |i| {
                    const r = rects[i];
                    const rx = ox + scene_mod.toPhysical(@floatFromInt(r.x1), scale);
                    const ry = oy + scene_mod.toPhysical(@floatFromInt(r.y1), scale);
                    const rw = scene_mod.toPhysical(@floatFromInt(r.x2 - r.x1), scale);
                    const rh = scene_mod.toPhysical(@floatFromInt(r.y2 - r.y1), scale);
                    if (rw > 0 and rh > 0) {
                        const r_dmg = scene_mod.Rect{ .x = rx - pad, .y = ry - pad, .w = rw + 2 * pad, .h = rh + 2 * pad };
                        if (own) w.comp.scene.addOwnDamage(w.id, r_dmg) else w.comp.scene.addDamage(r_dmg);
                    }
                }
            }
            // No damage (GTK commits only to ask for a frame callback):
            // nothing to repaint, but the frame still answers the callback.
        }
        w.comp.scheduleDamaged();
    }

    fn onWinDestroy(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const w: *Window = @fieldParentPtr("l_destroy", @as(*c.wl_listener, @ptrCast(listener)));
        const wid = w.id;
        const comp = w.comp;
        if (comp.renderer) |r| {
            if (comp.scene.placed(wid)) |pw| {
                if (w.toplevel) |tl| {
                    const scale: f32 = if (comp.client_scale > 0) comp.client_scale else limits.m1_scale;
                    const dur: u32 = if (comp.scene.motion_ms > 0) @min(comp.scene.motion_ms, 120) else 0;
                    comp.gpu.latchWindow(r, wid, tl.*.base.*.surface, pw, scale, .close_ghost, dur, true);
                }
            }
        }
        if (w.toplevel) |tl| {
            if (comp.scanout_feedback_surf == tl.*.base.*.surface) {
                comp.scanout_feedback_surf = null;
            }
        }
        comp.gpu.sgtg2.removeWindow(wid);
        comp.gpu.termgrid.remove(@intCast(wid));
        removeListener(&w.l_map);
        removeListener(&w.l_unmap);
        removeListener(&w.l_commit);
        removeListener(&w.l_destroy);
        removeListener(&w.l_set_title);
        removeListener(&w.l_set_app_id);
        removeListener(&w.l_req_fullscreen);
        removeListener(&w.l_req_maximize);
        removeListener(&w.l_new_subsurface);
        removeListener(&w.l_deco_destroy);
        removeListener(&w.l_deco_mode);
        w.deco = null;
        ftlDestroy(w);
        if (comp.focused_win_id == wid) comp.focused_win_id = 0;
        w.used = false;
        w.mapped = false;
        w.toplevel = null;
        comp.events.push(.{ .kind = .window_destroy, .id = wid });
    }

    fn onWinSetTitle(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const w: *Window = @fieldParentPtr("l_set_title", @as(*c.wl_listener, @ptrCast(listener)));
        if (w.toplevel) |tl| Window.copyStr(&w.title, &w.title_len, tl.title);
        w.comp.gpu.termgrid.bindTag(@intCast(w.id), w.titleSlice());
        w.comp.gpu.sgtg2.bindWindow(w.id, 0, w.titleSlice());
        w.comp.ftlUpdate(w);
        var ev = Event{ .kind = .window_title, .id = w.id };
        ev.setText(w.titleSlice());
        w.comp.events.push(ev);
    }

    fn onWinSetAppId(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const w: *Window = @fieldParentPtr("l_set_app_id", @as(*c.wl_listener, @ptrCast(listener)));
        if (w.toplevel) |tl| Window.copyStr(&w.app_id, &w.app_id_len, tl.app_id);
        w.comp.ftlUpdate(w);
        var ev = Event{ .kind = .window_class, .id = w.id };
        ev.setText(w.appIdSlice());
        w.comp.events.push(ev);
    }

    fn onWinReqFullscreen(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const w: *Window = @fieldParentPtr("l_req_fullscreen", @as(*c.wl_listener, @ptrCast(listener)));
        const tl = w.toplevel orelse return;
        w.comp.events.push(.{ .kind = .window_fullscreen_req, .id = w.id, .a = if (tl.requested.fullscreen) 1 else 0 });
    }

    fn onWinReqMaximize(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const w: *Window = @fieldParentPtr("l_req_maximize", @as(*c.wl_listener, @ptrCast(listener)));
        // Like hyprland.lua chrome-stay-tiled: suppress maximize requests by scheduling
        // a neutral configure so tiled windows (especially Chrome) never break tiling.
        // Before the first commit the initial configure answers the request.
        if (w.toplevel) |tl| {
            if (tl.base.*.initialized) _ = c.wlr_xdg_surface_schedule_configure(tl.base);
        }
    }

    fn onSetToplevelTag(listener: [*c]c.wl_listener, data: ?*anyopaque) callconv(.c) void {
        const self: *Compositor = @fieldParentPtr("l_set_tag", @as(*c.wl_listener, @ptrCast(listener)));
        const ev: *c.wlr_xdg_toplevel_tag_manager_v1_set_tag_event = @ptrCast(@alignCast(data orelse return));
        const raw = ev.toplevel.*.base.*.data orelse return;
        const w: *Window = @ptrCast(@alignCast(raw));
        Window.copyStr(&w.tag, &w.tag_len, ev.tag);
        self.gpu.termgrid.bindTag(@intCast(w.id), w.tagSlice());
        self.gpu.sgtg2.bindWindow(w.id, 0, w.tagSlice());
        var qev = Event{ .kind = .window_tag, .id = w.id };
        qev.setText(w.tagSlice());
        self.events.push(qev);
    }

    /// Clients such as Chrome create the decoration before their first commit, when
    /// setting a mode would configure an uninitialized surface. Keep the object on
    /// the window and send server-side mode now if initialized, else on the initial commit.
    fn onNewDecoration(_: [*c]c.wl_listener, data: ?*anyopaque) callconv(.c) void {
        const deco: *c.wlr_xdg_toplevel_decoration_v1 = @ptrCast(@alignCast(data orelse return));
        const raw = deco.toplevel.*.base.*.data orelse return;
        const w: *Window = @ptrCast(@alignCast(raw));
        removeListener(&w.l_deco_destroy);
        removeListener(&w.l_deco_mode);
        w.deco = deco;
        addListener(&deco.events.destroy, &w.l_deco_destroy, onDecoDestroy);
        addListener(&deco.events.request_mode, &w.l_deco_mode, onDecoRequestMode);
        applyServerSideDeco(w);
    }

    fn applyServerSideDeco(w: *Window) void {
        const deco = w.deco orelse return;
        if (!deco.toplevel.*.base.*.initialized) return;
        _ = c.wlr_xdg_toplevel_decoration_v1_set_mode(deco, c.WLR_XDG_TOPLEVEL_DECORATION_V1_MODE_SERVER_SIDE);
    }

    fn onDecoRequestMode(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const w: *Window = @fieldParentPtr("l_deco_mode", @as(*c.wl_listener, @ptrCast(listener)));
        applyServerSideDeco(w);
    }

    fn onDecoDestroy(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const w: *Window = @fieldParentPtr("l_deco_destroy", @as(*c.wl_listener, @ptrCast(listener)));
        removeListener(&w.l_deco_destroy);
        removeListener(&w.l_deco_mode);
        w.deco = null;
    }

    /// Note whether a new token's surface has the keyboard now.
    fn onNewToken(listener: [*c]c.wl_listener, data: ?*anyopaque) callconv(.c) void {
        const self: *Compositor = @fieldParentPtr("l_new_token", @as(*c.wl_listener, @ptrCast(listener)));
        const token: *c.wlr_xdg_activation_token_v1 = @ptrCast(@alignCast(data orelse return));
        const seat = self.seat orelse return;
        const focused = seat.keyboard_state.focused_surface;
        const from_focused = token.surface != null and focused != null and
            (c.wlr_surface_get_root_surface(token.surface) orelse token.surface) == focused;
        for (&self.tokens) |*slot| {
            if (slot.used) continue;
            slot.* = .{ .used = true, .token = token, .from_focused = from_focused };
            addListener(&token.events.destroy, &slot.l_destroy, onTokenDestroy);
            return;
        }
    }

    fn onTokenDestroy(listener: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const slot: *TokenSlot = @fieldParentPtr("l_destroy", @as(*c.wl_listener, @ptrCast(listener)));
        removeListener(&slot.l_destroy);
        slot.* = .{};
    }

    fn onRequestActivate(listener: [*c]c.wl_listener, data: ?*anyopaque) callconv(.c) void {
        const self: *Compositor = @fieldParentPtr("l_req_activate", @as(*c.wl_listener, @ptrCast(listener)));
        const ev: *c.wlr_xdg_activation_v1_request_activate_event = @ptrCast(@alignCast(data orelse return));
        for (&self.windows) |*w| {
            if (w.used) {
                if (w.toplevel) |tl| {
                    if (tl.base.*.surface == ev.surface) {
                        // a=1: the focused app passed focus on with the
                        // person's input (presence.activation); else the
                        // window is only marked urgent.
                        var from_focused = false;
                        for (self.tokens) |slot| {
                            if (slot.used and slot.token == ev.token) from_focused = slot.from_focused;
                        }
                        const act = presence.activation(.{ .seat = ev.token.*.seat != null, .from_focused = from_focused });
                        self.events.push(.{ .kind = .window_urgent, .id = w.id, .a = if (act == .focus) 1 else 0 });
                        break;
                    }
                }
            }
        }
    }
};
