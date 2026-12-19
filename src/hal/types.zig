//! What every compositor backend hands segel's runtime (main.zig,
//! bridge/natives.zig): its event queue, IPC payload slots and the plain
//! views of outputs, windows and cursors that natives reads. hal/backend.zig
//! picks the backend (wlroots, hal/compositor.zig, or the native stack,
//! hal/native_adapter.zig); neither of these types names a C library.

const std = @import("std");
const limits = @import("../limits.zig");
const ring_mod = @import("../ring.zig");

pub const BackendMode = enum {
    auto,
    nested,
    headless,
    /// Single-process deterministic simulation mode (Stage 2 of virke.sim).
    /// Zero GPU, DRM, or real Wayland display server; driven by SimCompositor.
    sim,
};

pub const EventKind = @import("../bridge/codecs_malm.zig").EventKind;

pub const Event = struct {
    kind: EventKind = .window_map,
    id: u64 = 0, // win_id, binding_id, leader_node_id, click_id, client_idx
    a: u32 = 0, // keycode, urgency, lid_closed, etc.
    b: u32 = 0, // mods, pressed, etc.
    text_buf: [512]u8 = @splat(0),
    text_len: usize = 0,
    extra_buf: [256]u8 = @splat(0),
    extra_len: usize = 0,

    pub fn setText(self: *Event, s: []const u8) void {
        const n = @min(s.len, self.text_buf.len);
        @memcpy(self.text_buf[0..n], s[0..n]);
        self.text_len = n;
    }

    pub fn setExtra(self: *Event, s: []const u8) void {
        const n = @min(s.len, self.extra_buf.len);
        @memcpy(self.extra_buf[0..n], s[0..n]);
        self.extra_len = n;
    }

    pub fn textSlice(self: *const Event) []const u8 {
        return self.text_buf[0..self.text_len];
    }

    pub fn extraSlice(self: *const Event) []const u8 {
        return self.extra_buf[0..self.extra_len];
    }
};

pub const ipc_payload_slots: usize = 8;
pub const ipc_payload_cap: usize = 65536;

pub const IpcPayloadSlot = struct {
    used: bool = false,
    len: usize = 0,
    buf: [ipc_payload_cap]u8 = undefined,
};

/// Grows to `limits.event_queue_max` events, so a burst of window or input
/// events (128 windows closing at once is 384 of them) is never cut short.
/// IPC requests are held back at `limits.ipc_events_max` (see onIpcLine).
pub const EventQueue = struct {
    ring: ring_mod.Ring(Event, limits.event_queue_initial, limits.event_queue_max) = .{},
    dropped: u64 = 0,

    pub fn push(self: *EventQueue, ev: Event) void {
        if (!self.ring.push(ev, std.heap.c_allocator)) {
            self.dropped += 1;
            if (self.dropped == 1) std.debug.print("segel: event queue full at {d}; dropping events\n", .{limits.event_queue_max});
        }
    }

    pub fn pop(self: *EventQueue) ?Event {
        return self.ring.pop();
    }

    pub fn len(self: *const EventQueue) usize {
        return self.ring.count;
    }
};

/// One output as natives reports it (outputs, output-size, commit-ui!).
pub const OutputInfo = struct {
    name: []const u8 = "",
    enabled: bool = true,
    internal: bool = false,
    primary: bool = false,
    /// Physical pixels.
    w: i32 = 0,
    h: i32 = 0,
    scale: f32 = limits.m1_scale,

    /// Logical size, rounded.
    pub fn logical(self: OutputInfo) [2]i32 {
        return .{
            @intFromFloat(@round(@as(f32, @floatFromInt(self.w)) / self.scale)),
            @intFromFloat(@round(@as(f32, @floatFromInt(self.h)) / self.scale)),
        };
    }
};

/// One output cursor plane (cursor-info), as tests read it.
pub const CursorInfo = struct {
    enabled: bool = false,
    visible: bool = false,
    hw: bool = false,
    has_tex: bool = false,
    w: i32 = 0,
    h: i32 = 0,
    x: f64 = 0,
    y: f64 = 0,
};

/// Detailed cursor visibility & visual state breakdown for `segel.core/cursor-info`.
pub const CursorDetail = struct {
    compositor_hidden: bool = false,
    client_hidden: bool = false,
    mode: []const u8 = "shape",
    shape: u32 = 1,
    surface_id: u32 = 0,
    reveal_dist: f64 = 0,
    ptr_win: u64 = 0,
    drawn: bool = false,
    drawn_x: i32 = 0,
    drawn_y: i32 = 0,
    drawn_w: i32 = 0,
    drawn_h: i32 = 0,
};

pub const GestureKind = enum { swipe, pinch, hold };
pub const GesturePhase = enum { begin, update, end, cancel };

pub const PopupState = struct { mapped: u32, grab: bool };
