//! The hand-written Zig key router that input/router.malm replaced (T513),
//! kept as the oracle of tests.zig's differential test and of bench
//! router/keystroke-zig. Pure, bounded, zero-allocation key routing engine
//! for segel. Specified formally by specs/quint/segel.qnt.
//!
//! Processing order on every hardware/virtual key event:
//!   0. Hardwired Zig escape hatch (VT switch, emergency exit/reload)
//!   1. Active overlay exclusive grab (launcher, winhint, region-select)
//!   2. Active hold-to-talk release tracking (guaranteed release-once)
//!   3. Active Doom-style leader prefix trie (modifier presses never cancel)
//!   4. App-scoped overrides (Chrome Vimium remaps, Alt+Space routing)
//!   5. Global binding table (supports press, hold, locked, repeating)
//!   6. Forward raw key to focused Wayland client
const std = @import("std");
const limits = @import("../limits.zig");

/// Evdev key codes the router pairs presses and releases for (KEY_MAX is 0x2ff).
const keys_tracked: usize = 768;

pub const Mod = struct {
    pub const shift: u8 = 1 << 0;
    pub const ctrl: u8 = 1 << 1;
    pub const alt: u8 = 1 << 2;
    pub const super: u8 = 1 << 3;
};

// Linux evdev keycodes (matching linux/input-event-codes.h; xkb = evdev + 8).
pub const Key = struct {
    pub const esc: u32 = 1;
    pub const backspace: u32 = 14;
    pub const r: u32 = 19;
    pub const lctrl: u32 = 29;
    pub const lshift: u32 = 42;
    pub const rshift: u32 = 54;
    pub const lalt: u32 = 56;
    pub const capslock: u32 = 58;
    pub const f1: u32 = 59;
    pub const f6: u32 = 64;
    pub const rctrl: u32 = 97;
    pub const ralt: u32 = 100;
    pub const lmeta: u32 = 125;
    pub const rmeta: u32 = 126;
};

pub fn modBitForKeycode(keycode: u32) u8 {
    return switch (keycode) {
        Key.lshift, Key.rshift => Mod.shift,
        Key.lctrl, Key.rctrl => Mod.ctrl,
        Key.lalt, Key.ralt => Mod.alt,
        Key.lmeta, Key.rmeta => Mod.super,
        else => 0,
    };
}

pub fn isModifierKeycode(keycode: u32) bool {
    return modBitForKeycode(keycode) != 0;
}

pub const BindingKind = enum(u8) {
    press,
    hold,
};

pub const Binding = struct {
    id: u32 = 0,
    mods: u8 = 0,
    keycode: u32 = 0,
    kind: BindingKind = .press,
    locked: bool = false,
    repeating: bool = false,
};

pub const LeaderNodeKind = enum(u8) {
    root,
    prefix,
    leaf,
};

pub const LeaderNode = struct {
    id: u16 = 0,
    parent_id: u16 = 0,
    mods: u8 = 0,
    keycode: u32 = 0,
    allow_alt_held: bool = true,
    kind: LeaderNodeKind = .root,
    action_id: u32 = 0,
};

pub const AppRouteKind = enum(u8) {
    pass,
    remap,
    leader,
    action,
};

pub const AppRoute = struct {
    class_buf: [64]u8 = @splat(0),
    class_len: u8 = 0,
    mods: u8 = 0,
    keycode: u32 = 0,
    kind: AppRouteKind = .pass,
    out_mods: u8 = 0,
    out_keycode: u32 = 0,
    leader_root: u16 = 0,
    action_id: u32 = 0,

    pub fn classSlice(self: *const AppRoute) []const u8 {
        return self.class_buf[0..self.class_len];
    }
};

pub const ActiveHold = struct {
    active: bool = false,
    binding_id: u32 = 0,
    trigger_keycode: u32 = 0,
    trigger_mods: u8 = 0,
};

pub const Decision = union(enum) {
    forward,
    swallow,
    vt_switch: u8,
    emergency_exit,
    emergency_reload,
    overlay_key: struct { mods: u8, keycode: u32, pressed: bool },
    bind_fire: u32,
    hold_start: u32,
    hold_end: u32,
    leader_enter: u16,
    leader_fire: u32,
    leader_cancel,
    remap_send: struct { mods: u8, keycode: u32 },
};

pub const Router = struct {
    bindings: [limits.bindings_max]Binding = @splat(.{}),
    bindings_len: usize = 0,

    leader_nodes: [limits.leader_nodes_max]LeaderNode = @splat(.{}),
    leader_nodes_len: usize = 0,

    app_routes: [limits.app_routes_max]AppRoute = @splat(.{}),
    app_routes_len: usize = 0,

    holds: [limits.active_holds_max]ActiveHold = @splat(.{}),

    active_leader: ?u16 = null,
    overlay_grab: bool = false,
    session_locked: bool = false,

    /// Keys whose press segel kept (a bind, leader, overlay or remap): their
    /// release is segel's too, never a stray release in the newly focused
    /// window. Keys whose press went to a client: their release goes
    /// to it, even when an overlay grabbed the keyboard in between.
    consumed: std.StaticBitSet(keys_tracked) = .empty,
    forwarded: std.StaticBitSet(keys_tracked) = .empty,

    pub fn clearBindings(self: *Router) void {
        self.bindings_len = 0;
        self.leader_nodes_len = 0;
        self.app_routes_len = 0;
        self.active_leader = null;
    }

    pub fn addBinding(self: *Router, b: Binding) !void {
        if (self.bindings_len >= limits.bindings_max) return error.BindingsFull;
        self.bindings[self.bindings_len] = b;
        self.bindings_len += 1;
        std.debug.assert(self.bindings_len <= limits.bindings_max);
    }

    pub fn addLeaderNode(self: *Router, node: LeaderNode) !void {
        if (self.leader_nodes_len >= limits.leader_nodes_max) return error.LeaderNodesFull;
        self.leader_nodes[self.leader_nodes_len] = node;
        self.leader_nodes_len += 1;
        std.debug.assert(self.leader_nodes_len <= limits.leader_nodes_max);
    }

    pub fn addAppRoute(
        self: *Router,
        class_name: []const u8,
        mods: u8,
        keycode: u32,
        kind: AppRouteKind,
        out_mods: u8,
        out_keycode: u32,
        leader_root: u16,
        action_id: u32,
    ) !void {
        if (self.app_routes_len >= limits.app_routes_max) return error.AppRoutesFull;
        var r = AppRoute{
            .mods = mods,
            .keycode = keycode,
            .kind = kind,
            .out_mods = out_mods,
            .out_keycode = out_keycode,
            .leader_root = leader_root,
            .action_id = action_id,
        };
        const n = @min(class_name.len, r.class_buf.len);
        @memcpy(r.class_buf[0..n], class_name[0..n]);
        r.class_len = @intCast(n);
        self.app_routes[self.app_routes_len] = r;
        self.app_routes_len += 1;
        std.debug.assert(self.app_routes_len <= limits.app_routes_max);
    }

    pub fn activeHoldCount(self: *const Router) usize {
        var count: usize = 0;
        for (self.holds) |h| {
            if (h.active) count += 1;
        }
        return count;
    }

    /// Release all currently active holds (e.g., on VT switch or session lock).
    /// Returns the binding_id of the next ended hold, or null when none remain.
    pub fn drainActiveHold(self: *Router) ?u32 {
        for (&self.holds) |*h| {
            if (h.active) {
                const id = h.binding_id;
                h.active = false;
                return id;
            }
        }
        return null;
    }

    /// While the focused client inhibits shortcuts
    /// (keyboard-shortcuts-inhibit: a remote desktop, a VM), its keys reach
    /// it, bound ones included. The escape hatch (VT switch, emergency exit
    /// and reload) still works, and a hold begun before still ends on its
    /// release.
    pub fn processInhibited(self: *Router, mods: u8, keycode: u32, pressed: bool) Decision {
        if (checkEscapeHatch(mods, keycode, pressed)) |d| return d;
        if (!pressed) {
            if (self.checkHoldRelease(keycode)) |id| return .{ .hold_end = id };
        }
        return .forward;
    }

    fn checkEscapeHatch(mods: u8, keycode: u32, pressed: bool) ?Decision {
        if (!pressed) return null;
        const ctrl_alt = Mod.ctrl | Mod.alt;
        if ((mods & ctrl_alt) != ctrl_alt) return null;
        if (keycode >= Key.f1 and keycode <= Key.f6) {
            return .{ .vt_switch = @intCast(keycode - Key.f1 + 1) };
        }
        if (keycode == Key.backspace and (mods & Mod.shift) != 0) {
            return .emergency_exit;
        }
        if (keycode == Key.r and (mods & Mod.shift) != 0) {
            return .emergency_reload;
        }
        return null;
    }

    pub fn drainHoldRelease(self: *Router, keycode: u32) ?u32 {
        return self.checkHoldRelease(keycode);
    }

    fn checkHoldRelease(self: *Router, keycode: u32) ?u32 {
        const rel_mod = modBitForKeycode(keycode);
        for (&self.holds) |*h| {
            if (!h.active) continue;
            const key_match = (keycode == h.trigger_keycode);
            const mod_match = (rel_mod != 0 and (h.trigger_mods & rel_mod) != 0);
            if (key_match or mod_match) {
                const id = h.binding_id;
                h.active = false;
                return id;
            }
        }
        return null;
    }

    fn hasHoldForKey(self: *const Router, keycode: u32) bool {
        for (self.holds) |h| {
            if (h.active and h.trigger_keycode == keycode) return true;
        }
        return false;
    }

    fn recordHold(self: *Router, b: Binding) bool {
        for (&self.holds) |*h| {
            if (!h.active) {
                h.* = .{
                    .active = true,
                    .binding_id = b.id,
                    .trigger_keycode = b.keycode,
                    .trigger_mods = b.mods,
                };
                return true;
            }
        }
        return false;
    }

    fn handleLeader(self: *Router, current: u16, mods: u8, keycode: u32, pressed: bool) Decision {
        if (isModifierKeycode(keycode)) return .swallow;
        if (!pressed) return .swallow;
        if (keycode == Key.esc) {
            self.active_leader = null;
            return .leader_cancel;
        }
        for (self.leader_nodes[0..self.leader_nodes_len]) |node| {
            if (node.parent_id != current) continue;
            if (node.keycode != keycode) continue;
            const exact = (node.mods == mods);
            const alt_ok = (node.allow_alt_held and (node.mods | Mod.alt) == mods);
            if (exact or alt_ok) {
                if (node.kind == .prefix) {
                    self.active_leader = node.id;
                    return .{ .leader_enter = node.id };
                }
                self.active_leader = null;
                return .{ .leader_fire = node.action_id };
            }
        }
        self.active_leader = null;
        return .leader_cancel;
    }

    fn handleAppRoute(self: *Router, focused_class: []const u8, mods: u8, keycode: u32, is_repeat: bool) ?Decision {
        for (self.app_routes[0..self.app_routes_len]) |*r| {
            if (r.keycode != keycode or r.mods != mods) continue;
            const cls = r.classSlice();
            // Empty class matches as wildcard fallback (e.g. Alt+Space in unknown apps -> palette).
            if (cls.len == 0 or std.mem.eql(u8, cls, focused_class)) {
                return switch (r.kind) {
                    .pass => .forward,
                    .remap => if (is_repeat) .swallow else .{ .remap_send = .{ .mods = r.out_mods, .keycode = r.out_keycode } },
                    .leader => if (is_repeat) .swallow else blk: {
                        self.active_leader = r.leader_root;
                        break :blk .{ .leader_enter = r.leader_root };
                    },
                    .action => if (is_repeat) .swallow else .{ .bind_fire = r.action_id },
                };
            }
        }
        return null;
    }

    /// Route one key event, pairing each release with its press (see `consumed`).
    pub fn process(
        self: *Router,
        focused_class: []const u8,
        mods: u8,
        keycode: u32,
        pressed: bool,
        is_repeat: bool,
    ) Decision {
        const tracked = keycode < keys_tracked;
        if (!pressed and tracked) {
            const k: usize = keycode;
            if (self.consumed.isSet(k) or self.forwarded.isSet(k)) {
                const was_forwarded = self.forwarded.isSet(k);
                self.consumed.unset(k);
                self.forwarded.unset(k);
                if (self.checkHoldRelease(keycode)) |id| return .{ .hold_end = id };
                return if (was_forwarded) .forward else .swallow;
            }
        }
        const d = self.decide(focused_class, mods, keycode, pressed, is_repeat);
        if (pressed and tracked) {
            const k: usize = keycode;
            if (std.meta.activeTag(d) == .forward) {
                self.forwarded.set(k);
                self.consumed.unset(k);
            } else {
                self.consumed.set(k);
                self.forwarded.unset(k);
            }
        }
        return d;
    }

    /// Route one key event. Zero heap allocation, O(N) over tiny fixed tables (< 5 us).
    fn decide(
        self: *Router,
        focused_class: []const u8,
        mods: u8,
        keycode: u32,
        pressed: bool,
        is_repeat: bool,
    ) Decision {
        // 0. Hardwired Zig escape hatch (always active, even if Clojure crashed or locked).
        if (checkEscapeHatch(mods, keycode, pressed)) |d| return d;

        // 1. Hold-to-talk release runs BEFORE everything else so a release is never lost.
        if (!pressed) {
            if (self.checkHoldRelease(keycode)) |id| return .{ .hold_end = id };
        }

        // 2. Exclusive overlay grab (launcher, winhint, region selector).
        if (self.overlay_grab and !self.session_locked) {
            return .{ .overlay_key = .{ .mods = mods, .keycode = keycode, .pressed = pressed } };
        }

        // 3. Active leader prefix trie.
        if (self.active_leader) |cur| {
            if (!self.session_locked) {
                return self.handleLeader(cur, mods, keycode, pressed);
            }
            self.active_leader = null;
        }

        // 4. Only key presses trigger app routes and global bindings.
        if (!pressed) return .forward;

        // 5. App-scoped routes (ignored when locked; repeats pass through :pass and swallow others).
        if (!self.session_locked) {
            if (self.handleAppRoute(focused_class, mods, keycode, is_repeat)) |d| return d;
        }

        // 6. Global bindings. Prefer exact modifier matches (more modifiers first if registered that way).
        for (self.bindings[0..self.bindings_len]) |b| {
            if (b.keycode != keycode or b.mods != mods) continue;
            if (self.session_locked and !b.locked) continue;
            if (is_repeat and !b.repeating) return .swallow;
            if (b.kind == .hold) {
                // Never double-start a hold on the same physical key (prevents SUPER+M while SUPER+SHIFT+M held).
                if (self.hasHoldForKey(keycode)) return .swallow;
                if (self.recordHold(b)) return .{ .hold_start = b.id };
                return .swallow;
            }
            return .{ .bind_fire = b.id };
        }

        return .forward;
    }
};
