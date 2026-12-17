//! Direct Linux `evdev` input reader & Apple M1 SPI Force Touch trackpad
//! driver + minimal XKB keymap emitter for Wayland clients.
//!
//! Replaces `libinput` (+ `libevdev`, `libmtdev`, `libwacom`, `libgudev`,
//! `libgobject`, `libglib`, 2nd `libpcre2`) and `xkbcommon` with zero C input
//! libraries. Feeds raw `input_event` streams directly into Z3-verified
//! `gesture_malm.zig` and `keymap_malm.zig`, with deterministic bit-exact
//! replay support for tests.
const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys");
const gesture = @import("gesture_malm.zig");
const keymap = @import("keymap_malm.zig");
const touchpad = @import("touchpad.zig");

/// Linux `struct input_event` (64-bit kernel ABI: 24 bytes).
pub const InputEvent = extern struct {
    tv_sec: i64 = 0,
    tv_usec: i64 = 0,
    type: u16 = 0,
    code: u16 = 0,
    value: i32 = 0,

    pub fn timeMs(self: InputEvent) i64 {
        return self.tv_sec * 1000 + @divTrunc(self.tv_usec, 1000);
    }
};

/// Linux `struct input_absinfo` (24 bytes, returned by EVIOCGABS(axis)).
pub const InputAbsInfo = extern struct {
    value: i32 = 0,
    minimum: i32 = 0,
    maximum: i32 = 0,
    fuzz: i32 = 0,
    flat: i32 = 0,
    resolution: i32 = 0, // units per mm for ABS_MT_POSITION_{X,Y}
};

pub const EV_SYN: u16 = 0x00;
pub const EV_KEY: u16 = 0x01;
pub const EV_REL: u16 = 0x02;
pub const EV_ABS: u16 = 0x03;
pub const EV_SW: u16 = 0x05;

pub const SYN_REPORT: u16 = 0;
pub const REL_X: u16 = 0x00;
pub const REL_Y: u16 = 0x01;
pub const REL_WHEEL: u16 = 0x08;
pub const REL_HWHEEL: u16 = 0x06;

pub const ABS_MT_SLOT: u16 = 0x2F;
pub const ABS_MT_TOUCH_MAJOR: u16 = 0x30;
pub const ABS_MT_TOUCH_MINOR: u16 = 0x31;
pub const ABS_MT_POSITION_X: u16 = 0x35;
pub const ABS_MT_POSITION_Y: u16 = 0x36;
pub const ABS_MT_TRACKING_ID: u16 = 0x39;
pub const ABS_MT_PRESSURE: u16 = 0x3A;

pub const SW_LID: u16 = 0x00;

pub const DeviceKind = enum(u8) {
    unknown,
    keyboard,
    mouse,
    touchpad,
    lid_switch,
};

pub const AxisCalibration = struct {
    min: i32 = 0,
    max: i32 = 10000,
    res_per_mm: f32 = 90.0, // Apple M1 SPI trackpad default (~90 units/mm)

    pub fn toMm(self: AxisCalibration, raw: i32) f32 {
        const res = if (self.res_per_mm > 1.0) self.res_per_mm else 90.0;
        return @as(f32, @floatFromInt(raw - self.min)) / res;
    }

    pub fn spanMm(self: AxisCalibration) f32 {
        const res = if (self.res_per_mm > 1.0) self.res_per_mm else 90.0;
        const span = @max(self.max - self.min, 1);
        return @as(f32, @floatFromInt(span)) / res;
    }
};

pub const EmittedEvent = union(enum) {
    key: struct { evdev_code: u32, pressed: bool, keysym: u32, codepoint: u32, mods: u8 },
    pointer_motion: struct { dx: f32, dy: f32 },
    pointer_button: struct { button: u32, pressed: bool },
    scroll: struct { dx: f32, dy: f32 },
    pinch: struct { scale_delta: f32, fingers: u8 },
    swipe: struct { dx_mm: f32, dy_mm: f32, fingers: u8 },
    force_click: struct { fingers: u8 },
    lid: struct { closed: bool },
};

pub const EvdevDevice = struct {
    fd: i32 = -1,
    kind: DeviceKind = .unknown,
    name_buf: [128]u8 = @splat(0),
    name_len: usize = 0,

    // Touchpad multitouch state
    cal_x: AxisCalibration = .{},
    cal_y: AxisCalibration = .{},
    cur_slot: usize = 0,
    last_syn_ms: i64 = 0,
    tp: gesture.TouchpadState = .{},

    // Keyboard state
    km: keymap.ModState = .{},

    pub fn close(self: *EvdevDevice) void {
        if (self.fd >= 0) {
            _ = linux.close(self.fd);
            self.fd = -1;
        }
    }

    /// Classify a newly opened `/dev/input/eventN` fd via EVIOCGBIT/EVIOCGABS ioctls.
    pub fn initFromFd(fd: i32) EvdevDevice {
        var dev: EvdevDevice = .{ .fd = fd };
        // EVIOCGNAME(128) = _IOC(_IOC_READ, 'E', 0x06, 128) = 0x80804506
        const EVIOCGNAME_128: u32 = 0x8080_4506;
        const nrc = linux.ioctl(fd, EVIOCGNAME_128, @intFromPtr(&dev.name_buf));
        if (@as(isize, @bitCast(nrc)) > 0) {
            dev.name_len = std.mem.indexOfScalar(u8, &dev.name_buf, 0) orelse @min(@as(usize, @intCast(nrc)), dev.name_buf.len);
        }

        // EVIOCGBIT(0, 8) = _IOC(_IOC_READ, 'E', 0x20, 8) = 0x80084520
        var ev_bits: [8]u8 = @splat(0);
        _ = linux.ioctl(fd, 0x8008_4520, @intFromPtr(&ev_bits));
        const has_key = (ev_bits[0] & (1 << EV_KEY)) != 0;
        const has_rel = (ev_bits[0] & (1 << EV_REL)) != 0;
        const has_abs = (ev_bits[0] & (1 << EV_ABS)) != 0;
        const has_sw = (ev_bits[0] & (1 << EV_SW)) != 0;

        if (has_abs) {
            // Query ABS_MT_POSITION_X (0x35) & Y (0x36): EVIOCGABS(n) = 0x80184540 + n
            var ax: InputAbsInfo = .{};
            var ay: InputAbsInfo = .{};
            const rx = linux.ioctl(fd, 0x8018_4540 + ABS_MT_POSITION_X, @intFromPtr(&ax));
            const ry = linux.ioctl(fd, 0x8018_4540 + ABS_MT_POSITION_Y, @intFromPtr(&ay));
            if (@as(isize, @bitCast(rx)) >= 0 and @as(isize, @bitCast(ry)) >= 0 and ax.maximum > ax.minimum and ay.maximum > ay.minimum) {
                dev.kind = .touchpad;
                dev.cal_x = .{
                    .min = ax.minimum,
                    .max = ax.maximum,
                    .res_per_mm = if (ax.resolution > 0) @floatFromInt(ax.resolution) else 90.0,
                };
                dev.cal_y = .{
                    .min = ay.minimum,
                    .max = ay.maximum,
                    .res_per_mm = if (ay.resolution > 0) @floatFromInt(ay.resolution) else 90.0,
                };
                dev.tp.width_mm = dev.cal_x.spanMm();
                dev.tp.height_mm = dev.cal_y.spanMm();
                return dev;
            }
        }
        if (has_rel) {
            dev.kind = .mouse;
        } else if (has_key) {
            dev.kind = .keyboard;
        } else if (has_sw) {
            dev.kind = .lid_switch;
        }
        return dev;
    }

    /// Feed a single Linux `InputEvent` (live from kernel OR deterministic replay).
    /// Writes zero or more high-level semantic events into `out` and returns count.
    pub fn processEvent(
        self: *EvdevDevice,
        ev: InputEvent,
        tp_cfg: touchpad.Config,
        user_speed: f32,
        natural_scroll: bool,
        out: []EmittedEvent,
    ) usize {
        var n: usize = 0;
        const now_ms = ev.timeMs();

        switch (ev.type) {
            EV_KEY => {
                // Mouse/touchpad buttons (0x110..0x11F) vs keyboard keys
                if (ev.code >= 0x110 and ev.code <= 0x11F) {
                    if (n < out.len and (ev.value == 0 or ev.value == 1)) {
                        out[n] = .{ .pointer_button = .{ .button = ev.code, .pressed = ev.value == 1 } };
                        n += 1;
                    }
                } else if (ev.value == 0 or ev.value == 1) {
                    const pressed = (ev.value == 1);
                    const mods = keymap.mod_update(&self.km, ev.code, pressed);
                    const tr = keymap.translate_key(&self.km, ev.code);
                    if (pressed) self.tp.last_key_ms = now_ms;
                    if (n < out.len) {
                        out[n] = .{ .key = .{
                            .evdev_code = ev.code,
                            .pressed = pressed,
                            .keysym = tr.keysym,
                            .codepoint = tr.codepoint,
                            .mods = mods,
                        } };
                        n += 1;
                    }
                }
            },
            EV_REL => {
                if (ev.code == REL_X and n < out.len) {
                    out[n] = .{ .pointer_motion = .{ .dx = @floatFromInt(ev.value), .dy = 0 } };
                    n += 1;
                } else if (ev.code == REL_Y and n < out.len) {
                    out[n] = .{ .pointer_motion = .{ .dx = 0, .dy = @floatFromInt(ev.value) } };
                    n += 1;
                } else if (ev.code == REL_WHEEL and n < out.len) {
                    const sign: f32 = if (natural_scroll) -15.0 else 15.0;
                    out[n] = .{ .scroll = .{ .dx = 0, .dy = @as(f32, @floatFromInt(ev.value)) * sign } };
                    n += 1;
                } else if (ev.code == REL_HWHEEL and n < out.len) {
                    const sign: f32 = if (natural_scroll) -15.0 else 15.0;
                    out[n] = .{ .scroll = .{ .dx = @as(f32, @floatFromInt(ev.value)) * sign, .dy = 0 } };
                    n += 1;
                }
            },
            EV_ABS => {
                if (ev.code == ABS_MT_SLOT) {
                    self.cur_slot = @min(@as(usize, @intCast(@max(ev.value, 0))), gesture.max_slots - 1);
                } else {
                    const slot = &self.tp.slots[self.cur_slot];
                    switch (ev.code) {
                        ABS_MT_TRACKING_ID => {
                            if (ev.value < 0) {
                                slot.active = false;
                                slot.palm = false;
                                slot.tracking_id = -1;
                                slot.pressure = 0;
                            } else {
                                slot.active = true;
                                slot.palm = false;
                                slot.tracking_id = ev.value;
                                slot.start_x_mm = slot.x_mm;
                                slot.start_y_mm = slot.y_mm;
                            }
                        },
                        ABS_MT_POSITION_X => {
                            slot.x_mm = self.cal_x.toMm(ev.value);
                            if (gesture.is_palm(slot.x_mm, self.tp.width_mm, slot.major_mm, slot.minor_mm, now_ms, self.tp.last_key_ms, tp_cfg.dwt)) {
                                slot.palm = true;
                            }
                        },
                        ABS_MT_POSITION_Y => {
                            slot.y_mm = self.cal_y.toMm(ev.value);
                        },
                        ABS_MT_TOUCH_MAJOR => {
                            slot.major_mm = @as(f32, @floatFromInt(@max(ev.value, 0))) / self.cal_x.res_per_mm;
                            if (gesture.is_palm(slot.x_mm, self.tp.width_mm, slot.major_mm, slot.minor_mm, now_ms, self.tp.last_key_ms, tp_cfg.dwt)) {
                                slot.palm = true;
                            }
                        },
                        ABS_MT_TOUCH_MINOR => {
                            slot.minor_mm = @as(f32, @floatFromInt(@max(ev.value, 0))) / self.cal_y.res_per_mm;
                        },
                        ABS_MT_PRESSURE => {
                            slot.pressure = ev.value;
                        },
                        else => {},
                    }
                }
            },
            EV_SYN => {
                if (ev.code == SYN_REPORT and self.kind == .touchpad) {
                    const dt_ms = if (self.last_syn_ms > 0 and now_ms > self.last_syn_ms) now_ms - self.last_syn_ms else 8;
                    self.last_syn_ms = now_ms;
                    const dt_s: f32 = @as(f32, @floatFromInt(@min(dt_ms, 100))) / 1000.0;
                    const delta = gesture.commit_frame(&self.tp, now_ms, dt_s, user_speed, tp_cfg.dwt, natural_scroll);
                    if (delta.force_click_edge and n < out.len) {
                        out[n] = .{ .force_click = .{ .fingers = delta.fingers } };
                        n += 1;
                    }
                    if (delta.tap_fingers > 0) {
                        if (tp_cfg.tapButton(delta.tap_fingers)) |btn| {
                            if (n + 2 <= out.len) {
                                out[n] = .{ .pointer_button = .{ .button = btn, .pressed = true } };
                                out[n + 1] = .{ .pointer_button = .{ .button = btn, .pressed = false } };
                                n += 2;
                            }
                        }
                    }
                    switch (delta.gesture) {
                        .pointer => {
                            if ((delta.dx != 0 or delta.dy != 0) and n < out.len) {
                                out[n] = .{ .pointer_motion = .{ .dx = delta.dx, .dy = delta.dy } };
                                n += 1;
                            }
                        },
                        .scroll_2f => {
                            if ((delta.dx != 0 or delta.dy != 0) and n < out.len) {
                                out[n] = .{ .scroll = .{ .dx = delta.dx, .dy = delta.dy } };
                                n += 1;
                            }
                        },
                        .pinch_2f => {
                            if (n < out.len) {
                                out[n] = .{ .pinch = .{ .scale_delta = delta.scale_delta, .fingers = delta.fingers } };
                                n += 1;
                            }
                        },
                        .swipe_3f, .swipe_4f => {
                            if ((delta.dx != 0 or delta.dy != 0) and n < out.len) {
                                out[n] = .{ .swipe = .{ .dx_mm = delta.dx, .dy_mm = delta.dy, .fingers = delta.fingers } };
                                n += 1;
                            }
                        },
                        else => {},
                    }
                }
            },
            EV_SW => {
                if (ev.code == SW_LID and n < out.len) {
                    out[n] = .{ .lid = .{ .closed = ev.value != 0 } };
                    n += 1;
                }
            },
            else => {},
        }
        return n;
    }

    /// Non-blocking drain of pending `InputEvent`s from `self.fd`.
    pub fn readEvents(self: *EvdevDevice, buf: []InputEvent) usize {
        if (self.fd < 0) return 0;
        const raw = std.mem.sliceAsBytes(buf);
        const rc = linux.read(self.fd, raw.ptr, raw.len);
        if (linux.errno(rc) != .SUCCESS) return 0;
        return rc / @sizeOf(InputEvent);
    }
};

/// Minimal self-contained XKB v1 keymap text blob sent to Wayland clients over
/// `wl_keyboard.keymap` so legacy Wayland apps decode keycodes without linking
/// libxkbcommon in the compositor.
pub fn minimalXkbKeymapText(layout: keymap.Layout) []const u8 {
    return switch (layout) {
        .us => xkb_keymap_us,
        .se => xkb_keymap_se,
    };
}

const xkb_keymap_us =
    \\xkb_keymap {
    \\  xkb_keycodes "evdev" {
    \\    minimum = 8; maximum = 255;
    \\    <ESC> = 9; <AE01> = 10; <AE02> = 11; <AE03> = 12; <AE04> = 13; <AE05> = 14;
    \\    <AE06> = 15; <AE07> = 16; <AE08> = 17; <AE09> = 18; <AE10> = 19; <AE11> = 20;
    \\    <AE12> = 21; <BKSP> = 22; <TAB> = 23; <AD01> = 24; <AD02> = 25; <AD03> = 26;
    \\    <AD04> = 27; <AD05> = 28; <AD06> = 29; <AD07> = 30; <AD08> = 31; <AD09> = 32;
    \\    <AD10> = 33; <AD11> = 34; <AD12> = 35; <RTRN> = 36; <LCTL> = 37; <AC01> = 38;
    \\    <AC02> = 39; <AC03> = 40; <AC04> = 41; <AC05> = 42; <AC06> = 43; <AC07> = 44;
    \\    <AC08> = 45; <AC09> = 46; <AC10> = 47; <AC11> = 48; <TLDE> = 49; <LFSH> = 50;
    \\    <BKSL> = 51; <AB01> = 52; <AB02> = 53; <AB03> = 54; <AB04> = 55; <AB05> = 56;
    \\    <AB06> = 57; <AB07> = 58; <AB08> = 59; <AB09> = 60; <AB10> = 61; <RTSH> = 62;
    \\    <LALT> = 64; <SPCE> = 65; <CAPS> = 66; <RCTL> = 105; <RALT> = 108; <LWIN> = 133;
    \\  };
    \\  xkb_types "complete" {
    \\    type "TWO_LEVEL" { modifiers = Shift; map[Shift] = Level2; };
    \\    type "ALPHABETIC" { modifiers = Shift+Lock; map[Shift] = Level2; map[Lock] = Level2; };
    \\  };
    \\  xkb_compatibility "complete" { interpret Any+AnyOf(all) { action = SetMods(modifiers=modMapMods,clearLocks); }; };
    \\  xkb_symbols "pc+us" {
    \\    key <ESC> { [ Escape ] }; key <BKSP> { [ BackSpace ] }; key <TAB> { [ Tab ] };
    \\    key <RTRN> { [ Return ] }; key <SPCE> { [ space ] };
    \\    key <AD01> { [ q, Q ] }; key <AD02> { [ w, W ] }; key <AD03> { [ e, E ] };
    \\    key <AD04> { [ r, R ] }; key <AD05> { [ t, T ] }; key <AD06> { [ y, Y ] };
    \\    key <AD07> { [ u, U ] }; key <AD08> { [ i, I ] }; key <AD09> { [ o, O ] }; key <AD10> { [ p, P ] };
    \\    key <AC01> { [ a, A ] }; key <AC02> { [ s, S ] }; key <AC03> { [ d, D ] };
    \\    key <AC04> { [ f, F ] }; key <AC05> { [ g, G ] }; key <AC06> { [ h, H ] };
    \\    key <AC07> { [ j, J ] }; key <AC08> { [ k, K ] }; key <AC09> { [ l, L ] };
    \\    key <AB01> { [ z, Z ] }; key <AB02> { [ x, X ] }; key <AB03> { [ c, C ] };
    \\    key <AB04> { [ v, V ] }; key <AB05> { [ b, B ] }; key <AB06> { [ n, N ] }; key <AB07> { [ m, M ] };
    \\    modifier_map Shift { <LFSH>, <RTSH> }; modifier_map Control { <LCTL>, <RCTL> };
    \\    modifier_map Mod1 { <LALT> }; modifier_map Mod4 { <LWIN> }; modifier_map Lock { <CAPS> };
    \\  };
    \\};
    \\
;

const xkb_keymap_se =
    \\xkb_keymap {
    \\  xkb_keycodes "evdev" {
    \\    minimum = 8; maximum = 255;
    \\    <ESC> = 9; <BKSP> = 22; <TAB> = 23; <RTRN> = 36; <SPCE> = 65;
    \\    <AD11> = 34; <AC10> = 47; <AC11> = 48; <LFSH> = 50; <RTSH> = 62;
    \\    <LCTL> = 37; <RCTL> = 105; <LALT> = 64; <RALT> = 108; <LWIN> = 133; <CAPS> = 66;
    \\  };
    \\  xkb_types "complete" {
    \\    type "ALPHABETIC" { modifiers = Shift+Lock; map[Shift] = Level2; map[Lock] = Level2; };
    \\  };
    \\  xkb_compatibility "complete" { interpret Any+AnyOf(all) { action = SetMods(modifiers=modMapMods,clearLocks); }; };
    \\  xkb_symbols "pc+se" {
    \\    key <AD11> { [ aring, Aring ] }; key <AC10> { [ odiaeresis, Odiaeresis ] }; key <AC11> { [ adiaeresis, Adiaeresis ] };
    \\    modifier_map Shift { <LFSH>, <RTSH> }; modifier_map Control { <LCTL>, <RCTL> };
    \\    modifier_map Mod1 { <LALT> }; modifier_map Mod4 { <LWIN> }; modifier_map Lock { <CAPS> };
    \\  };
    \\};
    \\
;
