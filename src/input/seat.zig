//! Keyboard seat arbitration: decides which surface holds `wl_keyboard` focus
//! and where keys from each input source route.
//!
//! Priority order (highest wins):
//!   Lock > SAO > Overlay > PopupGrab > ExclusiveLayer > OnDemandLayer > Window
//!
//! Claims are updated atomically via `beginBatch()..commit()` or `syncClaims(...)`
//! so multi-claim updates (such as `syncKeyboard`) emit at most one `leave` and
//! one `enter`. `release` fires strictly on the `(!was_blocking and now_blocking)`
//! edge when lock or SAO engages, even if no surface held focus (so active holds
//! always end) and never spuriously when a lock surface maps while already locked.
const std = @import("std");

pub const Level = enum(u8) {
    none,
    window,
    on_demand,
    exclusive,
    popup,
    overlay,
    sao,
    lock,
};

/// Where a key comes from: hardware evdev, roder's uinput, or a client's virtual keyboard.
pub const Source = enum(u8) {
    evdev,
    roder,
    virtual,
};

/// Where a key goes: dropped, straight to the focused surface, to the SAO, or through the router.
pub const Route = enum(u8) {
    drop,
    focus,
    sao,
    router,
};

/// Wire actions required by a seat state transition, in order:
/// 1. If `release`, release held forwarded keys and end active router holds.
/// 2. If `leave != 0`, send `wl_keyboard.leave` to `leave`.
/// 3. If `enter != 0`, send `wl_keyboard.enter` to `enter`.
pub const Transition = struct {
    release: bool = false,
    leave: u64 = 0,
    enter: u64 = 0,
};

pub const Seat = struct {
    locked: bool = false,
    sao: bool = false,
    overlay: bool = false,
    lock_surface: u64 = 0,
    popup: u64 = 0,
    exclusive: u64 = 0,
    on_demand: u64 = 0,
    window: u64 = 0,
    focus: u64 = 0,

    pub const Batch = struct {
        seat: *Seat,
        was_blocking: bool,

        pub fn setLocked(b: *Batch, on: bool) void {
            b.seat.locked = on;
        }

        pub fn setSao(b: *Batch, on: bool) void {
            b.seat.sao = on;
        }

        pub fn setOverlay(b: *Batch, on: bool) void {
            b.seat.overlay = on;
        }

        pub fn setClaim(b: *Batch, level: Level, surface: u64) void {
            b.seat.assignClaim(level, surface);
        }

        pub fn clearSurface(b: *Batch, surface: u64) void {
            b.seat.clearClaim(surface);
        }

        pub fn commit(b: *Batch) Transition {
            return b.seat.refocus(b.was_blocking);
        }
    };

    pub fn beginBatch(self: *Seat) Batch {
        return .{ .seat = self, .was_blocking = self.isBlocking() };
    }

    pub fn isBlocking(self: Seat) bool {
        return self.locked or self.sao;
    }

    /// The highest active level.
    pub fn top(self: Seat) Level {
        if (self.locked) return .lock;
        if (self.sao) return .sao;
        if (self.overlay) return .overlay;
        if (self.popup != 0) return .popup;
        if (self.exclusive != 0) return .exclusive;
        if (self.on_demand != 0) return .on_demand;
        if (self.window != 0) return .window;
        return .none;
    }

    /// Surface that should hold `wl_keyboard` focus (0 for none).
    /// Overlay grabs keys in the router without taking Wayland focus.
    pub fn target(self: Seat) u64 {
        if (self.locked) return self.lock_surface;
        if (self.sao) return 0;
        if (self.popup != 0) return self.popup;
        if (self.exclusive != 0) return self.exclusive;
        if (self.on_demand != 0) return self.on_demand;
        return self.window;
    }

    /// Where keys from `source` route. Lock > SAO precedence is consistent
    /// across both `.evdev` and `.roder` (and `.virtual` is always dropped under
    /// either lock or SAO).
    pub fn route(self: Seat, source: Source) Route {
        if (self.locked) return if (source == .virtual) .drop else .focus;
        if (self.sao) return if (source == .evdev) .sao else .drop;
        if (source == .virtual and !self.overlay) return .focus;
        return .router;
    }

    pub fn setLocked(self: *Seat, on: bool) Transition {
        var b = self.beginBatch();
        b.setLocked(on);
        return b.commit();
    }

    pub fn setSao(self: *Seat, on: bool) Transition {
        var b = self.beginBatch();
        b.setSao(on);
        return b.commit();
    }

    pub fn setOverlay(self: *Seat, on: bool) Transition {
        var b = self.beginBatch();
        b.setOverlay(on);
        return b.commit();
    }

    pub fn claim(self: *Seat, level: Level, surface: u64) Transition {
        var b = self.beginBatch();
        b.setClaim(level, surface);
        return b.commit();
    }

    /// Atomically update exclusive, on_demand, and window claims in one transition.
    pub fn syncClaims(self: *Seat, exclusive: u64, on_demand: u64, window: u64) Transition {
        var b = self.beginBatch();
        b.setClaim(.exclusive, exclusive);
        b.setClaim(.on_demand, on_demand);
        b.setClaim(.window, window);
        return b.commit();
    }

    pub fn forget(self: *Seat, surface: u64) Transition {
        var b = self.beginBatch();
        b.clearSurface(surface);
        return b.commit();
    }

    fn assignClaim(self: *Seat, level: Level, surface: u64) void {
        switch (level) {
            .lock => self.lock_surface = surface,
            .popup => self.popup = surface,
            .exclusive => self.exclusive = surface,
            .on_demand => self.on_demand = surface,
            .window => self.window = surface,
            .none, .overlay, .sao => {},
        }
    }

    fn clearClaim(self: *Seat, surface: u64) void {
        if (surface == 0) return;
        if (self.lock_surface == surface) self.lock_surface = 0;
        if (self.popup == surface) self.popup = 0;
        if (self.exclusive == surface) self.exclusive = 0;
        if (self.on_demand == surface) self.on_demand = 0;
        if (self.window == surface) self.window = 0;
    }

    fn refocus(self: *Seat, was_blocking: bool) Transition {
        const from = self.focus;
        const to = self.target();
        self.focus = to;
        const release = !was_blocking and self.isBlocking();
        if (from == to) return .{ .release = release, .leave = 0, .enter = 0 };
        return .{ .release = release, .leave = from, .enter = to };
    }
};

test "Seat: batched syncClaims, release edge transitions, and consistent locked+sao routing" {
    var s: Seat = .{};

    // 1. Batched syncClaims transitions directly from window A to exclusive B in one leave+enter.
    const t0 = s.syncClaims(0, 0, 10);
    try std.testing.expect(!t0.release);
    try std.testing.expectEqual(@as(u64, 0), t0.leave);
    try std.testing.expectEqual(@as(u64, 10), t0.enter);
    const t1 = s.syncClaims(30, 20, 11);
    try std.testing.expect(!t1.release);
    try std.testing.expectEqual(@as(u64, 10), t1.leave);
    try std.testing.expectEqual(@as(u64, 30), t1.enter);
    try std.testing.expectEqual(@as(u64, 30), s.focus);

    // 2. Release fires on !was_blocking -> now_blocking even with focus == 0,
    //    and does NOT fire spuriously when lock_surface maps while already locked.
    var s2: Seat = .{};
    const lock_empty = s2.setLocked(true);
    try std.testing.expect(lock_empty.release);
    try std.testing.expectEqual(@as(u64, 0), lock_empty.leave);
    try std.testing.expectEqual(@as(u64, 0), lock_empty.enter);
    const map_lock = s2.claim(.lock, 99);
    try std.testing.expect(!map_lock.release);
    try std.testing.expectEqual(@as(u64, 0), map_lock.leave);
    try std.testing.expectEqual(@as(u64, 99), map_lock.enter);

    var s3: Seat = .{};
    const sao_empty = s3.setSao(true);
    try std.testing.expect(sao_empty.release);
    try std.testing.expectEqual(@as(u64, 0), sao_empty.leave);
    try std.testing.expectEqual(@as(u64, 0), sao_empty.enter);
    // Already blocking (sao): engaging lock does not spuriously double-release.
    const lock_while_sao = s3.setLocked(true);
    try std.testing.expect(!lock_while_sao.release);

    // 3. Consistent locked && sao precedence across .evdev and .roder.
    try std.testing.expectEqual(Level.lock, s3.top());
    try std.testing.expectEqual(Route.focus, s3.route(.evdev));
    try std.testing.expectEqual(Route.focus, s3.route(.roder));
    try std.testing.expectEqual(Route.drop, s3.route(.virtual));

    // SAO alone: hardware only (.evdev -> .sao, .roder/.virtual -> .drop).
    _ = s3.setLocked(false);
    try std.testing.expectEqual(Level.sao, s3.top());
    try std.testing.expectEqual(Route.sao, s3.route(.evdev));
    try std.testing.expectEqual(Route.drop, s3.route(.roder));
    try std.testing.expectEqual(Route.drop, s3.route(.virtual));
}
