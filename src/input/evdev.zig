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
pub const REL_HWHEEL: u16 = 0x06;
pub const REL_WHEEL: u16 = 0x08;
pub const REL_WHEEL_HI_RES: u16 = 0x0b;
pub const REL_HWHEEL_HI_RES: u16 = 0x0c;

pub const ScrollSource = enum(u32) {
    wheel = 0,
    finger = 1,
    continuous = 2,
};

pub fn isModifierKey(evdev_code: u32) bool {
    return switch (evdev_code) {
        29, 42, 54, 56, 58, 97, 100, 125, 126 => true,
        else => false,
    };
}

pub const ABS_MT_SLOT: u16 = 0x2F;
pub const ABS_MT_TOUCH_MAJOR: u16 = 0x30;
pub const ABS_MT_TOUCH_MINOR: u16 = 0x31;
pub const ABS_MT_POSITION_X: u16 = 0x35;
pub const ABS_MT_POSITION_Y: u16 = 0x36;
pub const ABS_MT_TRACKING_ID: u16 = 0x39;
pub const ABS_MT_PRESSURE: u16 = 0x3A;

pub const BTN_TOOL_FINGER: u16 = 0x145;
pub const BTN_TOOL_QUINTTAP: u16 = 0x148;
pub const BTN_TOUCH: u16 = 0x14a;
pub const BTN_TOOL_DOUBLETAP: u16 = 0x14d;
pub const BTN_TOOL_TRIPLETAP: u16 = 0x14e;
pub const BTN_TOOL_QUADTAP: u16 = 0x14f;

pub const SW_LID: u16 = 0x00;
pub const BUS_VIRTUAL: u16 = 0x06;
pub const EVIOCGID: u32 = 0x8008_4502; // _IOR('E', 0x02, struct input_id)
pub const EVIOCSCLOCKID: u32 = 0x4004_45a0; // _IOW('E', 0xa0, int)
pub const CLOCK_MONOTONIC_ID: i32 = 1;

/// Request CLOCK_MONOTONIC timestamps from Linux evdev so input_event times
/// match `NativeCompositor`'s monotonic deadline clock (ignored on non-evdev fds).
pub fn setMonotonicClock(fd: i32) void {
    if (fd < 0) return;
    var clk: i32 = CLOCK_MONOTONIC_ID;
    _ = linux.ioctl(fd, EVIOCSCLOCKID, @intFromPtr(&clk));
}

/// Resolution (units/mm) for ABS_MT_TOUCH_MAJOR / MINOR given kernel absinfo.
/// When the kernel leaves resolution=0 (hid-magicmouse on Apple SPI/MTP and
/// Magic Trackpad 2), calibrate directly against libinput's AttrPalmSizeThreshold
/// so normal fingers are never misclassified as palms.
pub fn touchSizeResPerMm(info: InputAbsInfo, pos_res: f32) f32 {
    if (info.resolution > 0) return @floatFromInt(info.resolution);
    if (info.maximum == 5000) return 1600.0 / gesture.palm_major_mm;
    if (info.maximum == 1020) return 900.0 / gesture.palm_major_mm;
    return if (pos_res > 1.0) pos_res else 90.0;
}

pub const InputId = extern struct {
    bustype: u16 = 0,
    vendor: u16 = 0,
    product: u16 = 0,
    version: u16 = 0,
};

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
    scroll: struct { dx: f32, dy: f32, source: ScrollSource = .finger, natural: bool = true, v120_x: i32 = 0, v120_y: i32 = 0 },
    /// Fingers lifted from a 2-finger scroll: emits wl_pointer.axis_stop so clients can trigger native fling/snap-back.
    scroll_stop: struct { vertical: bool = false, horizontal: bool = false, source: ScrollSource = .finger },
    /// Two fingers landed on the touchpad before crossing scroll slop: lets clients cancel an in-flight fling immediately.
    hold_begin: struct { fingers: u8 },
    hold_end: struct { cancelled: bool = false },
    /// One touchpad frame of a 2-finger pinch: the span ratio to the last frame, centroid move, and rotation (degrees).
    pinch: struct { scale_delta: f32, fingers: u8, dx_mm: f32 = 0, dy_mm: f32 = 0, rotation_deg: f32 = 0 },
    swipe: struct { dx_mm: f32, dy_mm: f32, fingers: u8 },
    /// The pinch or swipe in progress ended: its fingers lifted or became a pointer or scroll.
    gesture_end: struct { cancelled: bool = false },
    force_click: struct { fingers: u8 },
    lid: struct { closed: bool },
};

/// Pinch and swipe: the touchpad gestures zwp_pointer_gestures_v1 carries.
fn isMultiFinger(g: gesture.GestureKind) bool {
    return switch (g) {
        .pinch_2f, .swipe_3f, .swipe_4f => true,
        else => false,
    };
}

/// Ensure `fd` has `O_NONBLOCK` set so non-blocking evdev drains never stall.
pub fn setNonBlock(fd: i32) void {
    if (fd < 0) return;
    const fl = linux.fcntl(fd, linux.F.GETFL, 0);
    if (@as(isize, @bitCast(fl)) < 0) return;
    const nb: usize = @as(u32, @bitCast(linux.O{ .NONBLOCK = true }));
    if ((fl & nb) == 0) {
        _ = linux.fcntl(fd, linux.F.SETFL, fl | nb);
    }
}

pub const EvdevDevice = struct {
    fd: i32 = -1,
    kind: DeviceKind = .unknown,
    bus_type: u16 = 0,
    is_virtual: bool = false,
    is_evdev: bool = false,
    name_buf: [128]u8 = @splat(0),
    name_len: usize = 0,

    // Touchpad multitouch state
    cal_x: AxisCalibration = .{},
    cal_y: AxisCalibration = .{},
    cal_major_res: f32 = 90.0,
    cal_minor_res: f32 = 90.0,
    cur_slot: usize = 0,
    last_syn_ms: i64 = 0,
    tp: gesture.TouchpadState = .{},
    scroll_active_v: bool = false,
    scroll_active_h: bool = false,
    hold_active: bool = false,
    drag3_down: bool = false,
    drag3_clutch_deadline_ms: i64 = 0,
    pinch_angle_valid: bool = false,
    prev_pinch_angle_rad: f32 = 0.0,
    has_hi_res_wheel: bool = false,
    last_mouse_ms: i64 = 0,

    // Keyboard state
    km: keymap.ModState = .{},

    pub fn name(self: *const EvdevDevice) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    pub fn close(self: *EvdevDevice) void {
        if (self.fd >= 0) {
            _ = linux.close(self.fd);
            self.fd = -1;
        }
    }

    /// Classify a newly opened `/dev/input/eventN` fd via EVIOCGBIT/EVIOCGABS ioctls.
    pub fn initFromFd(fd: i32) EvdevDevice {
        setNonBlock(fd);
        setMonotonicClock(fd);
        var dev: EvdevDevice = .{ .fd = fd };
        var id: InputId = .{};
        if (@as(isize, @bitCast(linux.ioctl(fd, EVIOCGID, @intFromPtr(&id)))) >= 0) {
            dev.bus_type = id.bustype;
            dev.is_virtual = (id.bustype == BUS_VIRTUAL);
        }
        // EVIOCGNAME(128) = _IOC(_IOC_READ, 'E', 0x06, 128) = 0x80804506
        const EVIOCGNAME_128: u32 = 0x8080_4506;
        const nrc = linux.ioctl(fd, EVIOCGNAME_128, @intFromPtr(&dev.name_buf));
        if (@as(isize, @bitCast(nrc)) > 0) {
            dev.name_len = std.mem.indexOfScalar(u8, &dev.name_buf, 0) orelse @min(@as(usize, @intCast(nrc)), dev.name_buf.len);
        }

        // EVIOCGBIT(0, 8) = _IOC(_IOC_READ, 'E', 0x20, 8) = 0x80084520
        var ev_bits: [8]u8 = @splat(0);
        const bit_rc = linux.ioctl(fd, 0x8008_4520, @intFromPtr(&ev_bits));
        if (@as(isize, @bitCast(bit_rc)) < 0) return dev;
        dev.is_evdev = true;
        const has_key = (ev_bits[0] & (1 << EV_KEY)) != 0;
        const has_rel = (ev_bits[0] & (1 << EV_REL)) != 0;
        const has_abs = (ev_bits[0] & (1 << EV_ABS)) != 0;
        const has_sw = (ev_bits[0] & (1 << EV_SW)) != 0;

        if (has_abs) {
            // Query ABS_MT_POSITION_X (0x35) & Y (0x36): EVIOCGABS(n) = 0x80184540 + n
            var ax: InputAbsInfo = .{};
            var ay: InputAbsInfo = .{};
            const rx = linux.ioctl(fd, @as(u32, 0x8018_4540) + ABS_MT_POSITION_X, @intFromPtr(&ax));
            const ry = linux.ioctl(fd, @as(u32, 0x8018_4540) + ABS_MT_POSITION_Y, @intFromPtr(&ay));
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
                var amaj: InputAbsInfo = .{};
                var amin: InputAbsInfo = .{};
                const rmaj = linux.ioctl(fd, @as(u32, 0x8018_4540) + ABS_MT_TOUCH_MAJOR, @intFromPtr(&amaj));
                const rmin = linux.ioctl(fd, @as(u32, 0x8018_4540) + ABS_MT_TOUCH_MINOR, @intFromPtr(&amin));
                dev.cal_major_res = if (@as(isize, @bitCast(rmaj)) >= 0) touchSizeResPerMm(amaj, dev.cal_x.res_per_mm) else dev.cal_x.res_per_mm;
                dev.cal_minor_res = if (@as(isize, @bitCast(rmin)) >= 0) touchSizeResPerMm(amin, dev.cal_y.res_per_mm) else dev.cal_y.res_per_mm;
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
                        const pressed = (ev.value == 1);
                        var btn: u32 = ev.code;
                        if (self.kind == .touchpad and ev.code == gesture.btn_left) {
                            if (pressed) {
                                // Cancel any active 3-finger drag clutch before handling a physical click.
                                if (self.drag3_down) {
                                    self.drag3_down = false;
                                    self.drag3_clutch_deadline_ms = 0;
                                    if (n < out.len) {
                                        out[n] = .{ .pointer_button = .{ .button = gesture.btn_left, .pressed = false } };
                                        n += 1;
                                    }
                                }
                                // Physical click overrides DWT on non-ellipse contacts and cancels any pending tap.
                                self.tp.tap_cancelled = true;
                                self.tp.click_guard_until_ms = now_ms + gesture.click_guard_ms;
                                self.tp.click_x_mm = self.tp.prev_cx_mm;
                                self.tp.click_y_mm = self.tp.prev_cy_mm;
                                var click_fingers: u8 = self.tp.valid_fingers;
                                if (click_fingers == 0) {
                                    for (&self.tp.slots) |*s| {
                                        if (s.active and !(s.major_mm > gesture.palm_major_mm or s.major_mm * s.minor_mm > gesture.palm_area_mm2)) {
                                            s.palm = false;
                                            s.dwt_palm = false;
                                            click_fingers +|= 1;
                                        }
                                    }
                                }
                                const lmr = (tp_cfg.tap_button_map == .lmr);
                                btn = gesture.clickfinger_button(click_fingers, lmr);
                                self.tp.phys_btn_latched = btn;
                            } else {
                                if (self.tp.phys_btn_latched != 0) {
                                    btn = self.tp.phys_btn_latched;
                                    self.tp.phys_btn_latched = 0;
                                }
                                self.tp.click_guard_until_ms = now_ms + gesture.click_guard_ms;
                                self.tp.click_x_mm = self.tp.prev_cx_mm;
                                self.tp.click_y_mm = self.tp.prev_cy_mm;
                            }
                        }
                        out[n] = .{ .pointer_button = .{ .button = btn, .pressed = pressed } };
                        n += 1;
                    }
                } else if (self.kind == .touchpad or self.kind == .mouse or (ev.code >= 0x100 and ev.code <= 0x15F)) {
                    // Linux MT Protocol B trackpads emit BTN_TOUCH (0x14a) and BTN_TOOL_*
                    // (0x145..0x14f) on every touch and finger-count change. Never treat
                    // pointer/touchpad EV_KEY or BTN_MISC..BTN_DIGI codes as keyboard keys
                    // (which would trigger hide-on-type, self-trigger DWT, and leak bogus keys).
                } else if (ev.value == 0 or ev.value == 1) {
                    const pressed = (ev.value == 1);
                    const mods = keymap.mod_update(&self.km, ev.code, pressed);
                    const tr = keymap.translate_key(&self.km, ev.code);
                    if (pressed and !isModifierKey(ev.code)) self.tp.last_key_ms = now_ms;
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
                if ((ev.code == REL_X or ev.code == REL_Y) and n < out.len) {
                    const raw: f32 = @floatFromInt(ev.value);
                    var scaled = raw;
                    if (user_speed > 0.0) {
                        const dt_ms = if (self.last_mouse_ms > 0 and now_ms > self.last_mouse_ms) @min(now_ms - self.last_mouse_ms, 50) else 8;
                        self.last_mouse_ms = now_ms;
                        // Approximate 1000 CPI mouse: counts/ms -> smooth macOS S-curve gain
                        const v_cps = @abs(raw) / (@as(f32, @floatFromInt(@max(dt_ms, 1))) / 1000.0);
                        const vn = v_cps / 1400.0;
                        const v2 = vn * vn;
                        const base = std.math.clamp(0.55 + user_speed * 1.15, 0.35, 2.2);
                        const gain = base * (0.65 + 2.35 * (v2 / (v2 + 0.85)));
                        scaled = raw * gain;
                    }
                    if (ev.code == REL_X) {
                        out[n] = .{ .pointer_motion = .{ .dx = scaled, .dy = 0 } };
                    } else {
                        out[n] = .{ .pointer_motion = .{ .dx = 0, .dy = scaled } };
                    }
                    n += 1;
                } else if (ev.code == REL_WHEEL_HI_RES and n < out.len) {
                    self.has_hi_res_wheel = true;
                    const sign: f32 = if (natural_scroll) 1.0 else -1.0;
                    const v120: i32 = if (natural_scroll) ev.value else -ev.value;
                    out[n] = .{ .scroll = .{
                        .dx = 0,
                        .dy = (@as(f32, @floatFromInt(ev.value)) / 120.0) * 15.0 * sign,
                        .source = .wheel,
                        .natural = natural_scroll,
                        .v120_y = v120,
                    } };
                    n += 1;
                } else if (ev.code == REL_HWHEEL_HI_RES and n < out.len) {
                    self.has_hi_res_wheel = true;
                    const sign: f32 = if (natural_scroll) -1.0 else 1.0;
                    const v120: i32 = if (natural_scroll) -ev.value else ev.value;
                    out[n] = .{ .scroll = .{
                        .dx = (@as(f32, @floatFromInt(ev.value)) / 120.0) * 15.0 * sign,
                        .dy = 0,
                        .source = .wheel,
                        .natural = natural_scroll,
                        .v120_x = v120,
                    } };
                    n += 1;
                } else if (ev.code == REL_WHEEL and !self.has_hi_res_wheel and n < out.len) {
                    const sign: f32 = if (natural_scroll) 15.0 else -15.0;
                    const v120: i32 = ev.value * (if (natural_scroll) @as(i32, 120) else @as(i32, -120));
                    out[n] = .{ .scroll = .{ .dx = 0, .dy = @as(f32, @floatFromInt(ev.value)) * sign, .source = .wheel, .natural = natural_scroll, .v120_y = v120 } };
                    n += 1;
                } else if (ev.code == REL_HWHEEL and !self.has_hi_res_wheel and n < out.len) {
                    const sign: f32 = if (natural_scroll) -15.0 else 15.0;
                    const v120: i32 = ev.value * (if (natural_scroll) @as(i32, -120) else @as(i32, 120));
                    out[n] = .{ .scroll = .{ .dx = @as(f32, @floatFromInt(ev.value)) * sign, .dy = 0, .source = .wheel, .natural = natural_scroll, .v120_x = v120 } };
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
                                slot.edge_palm = false;
                                slot.dwt_palm = false;
                                slot.just_touched = false;
                                slot.tracking_id = -1;
                                slot.pressure = 0;
                                slot.major_mm = 0;
                                slot.minor_mm = 0;
                            } else if (!slot.active or slot.tracking_id != ev.value) {
                                slot.active = true;
                                slot.palm = false;
                                slot.edge_palm = false;
                                slot.dwt_palm = false;
                                slot.just_touched = true;
                                slot.tracking_id = ev.value;
                            }
                        },
                        ABS_MT_POSITION_X => {
                            slot.x_mm = self.cal_x.toMm(ev.value);
                        },
                        ABS_MT_POSITION_Y => {
                            slot.y_mm = self.cal_y.toMm(ev.value);
                        },
                        ABS_MT_TOUCH_MAJOR => {
                            const res = if (self.cal_major_res > 1.0) self.cal_major_res else self.cal_x.res_per_mm;
                            slot.major_mm = @as(f32, @floatFromInt(@max(ev.value, 0))) / res;
                        },
                        ABS_MT_TOUCH_MINOR => {
                            const res = if (self.cal_minor_res > 1.0) self.cal_minor_res else self.cal_y.res_per_mm;
                            slot.minor_mm = @as(f32, @floatFromInt(@max(ev.value, 0))) / res;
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
                    const was = self.tp.gesture;
                    const delta = gesture.commit_frame_ex(
                        &self.tp,
                        now_ms,
                        dt_s,
                        user_speed,
                        tp_cfg.scroll_speed,
                        tp_cfg.dwt,
                        @as(i64, tp_cfg.dwt_ms),
                        natural_scroll,
                        tp_cfg.scroll_axis_lock,
                        tp_cfg.three_finger_drag,
                    );
                    // 3-finger drag clutch management:
                    // - Lifting all fingers from drag_3f arms a 300ms clutch so the user can reposition.
                    // - Touching down with 1/2/4 fingers or switching gesture releases BTN_LEFT immediately.
                    if (self.drag3_down and delta.gesture != .drag_3f) {
                        if (was == .drag_3f and delta.fingers == 0 and self.drag3_clutch_deadline_ms == 0) {
                            self.drag3_clutch_deadline_ms = now_ms + gesture.drag_3f_clutch_ms;
                        } else if ((delta.fingers > 0 and delta.fingers != 3) or (self.drag3_clutch_deadline_ms > 0 and now_ms >= self.drag3_clutch_deadline_ms)) {
                            self.drag3_down = false;
                            self.drag3_clutch_deadline_ms = 0;
                            if (n < out.len) {
                                out[n] = .{ .pointer_button = .{ .button = gesture.btn_left, .pressed = false } };
                                n += 1;
                            }
                        }
                    }
                    if (self.hold_active and delta.gesture != .hold_2f and n < out.len) {
                        self.hold_active = false;
                        out[n] = .{ .hold_end = .{ .cancelled = delta.gesture != .idle } };
                        n += 1;
                    }
                    if (was == .scroll_2f and delta.gesture != .scroll_2f and (self.scroll_active_v or self.scroll_active_h) and n < out.len) {
                        out[n] = .{ .scroll_stop = .{ .vertical = self.scroll_active_v, .horizontal = self.scroll_active_h, .source = .finger } };
                        self.scroll_active_v = false;
                        self.scroll_active_h = false;
                        n += 1;
                    }
                    if (isMultiFinger(was) and !isMultiFinger(delta.gesture) and n < out.len) {
                        self.pinch_angle_valid = false;
                        out[n] = .{ .gesture_end = .{} };
                        n += 1;
                    }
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
                        .hold_2f => {
                            if (!self.hold_active and n < out.len) {
                                self.hold_active = true;
                                out[n] = .{ .hold_begin = .{ .fingers = delta.fingers } };
                                n += 1;
                            }
                        },
                        .drag_3f => {
                            self.drag3_clutch_deadline_ms = 0;
                            if (!self.drag3_down and n < out.len) {
                                self.drag3_down = true;
                                out[n] = .{ .pointer_button = .{ .button = gesture.btn_left, .pressed = true } };
                                n += 1;
                            }
                            if ((delta.dx != 0 or delta.dy != 0) and n < out.len) {
                                out[n] = .{ .pointer_motion = .{ .dx = delta.dx, .dy = delta.dy } };
                                n += 1;
                            }
                        },
                        .pointer => {
                            if ((delta.dx != 0 or delta.dy != 0) and n < out.len) {
                                out[n] = .{ .pointer_motion = .{ .dx = delta.dx, .dy = delta.dy } };
                                n += 1;
                            }
                        },
                        .scroll_2f => {
                            if ((delta.dx != 0 or delta.dy != 0) and n < out.len) {
                                if (delta.dy != 0) self.scroll_active_v = true;
                                if (delta.dx != 0) self.scroll_active_h = true;
                                out[n] = .{ .scroll = .{ .dx = delta.dx, .dy = delta.dy, .source = .finger, .natural = natural_scroll } };
                                n += 1;
                            }
                        },
                        .pinch_2f => {
                            var rot_deg: f32 = 0.0;
                            var f0: ?[2]f32 = null;
                            var f1: ?[2]f32 = null;
                            for (self.tp.slots) |s| {
                                if (s.active and !s.palm and !s.edge_palm and !s.dwt_palm) {
                                    if (f0 == null) f0 = .{ s.x_mm, s.y_mm } else if (f1 == null) {
                                        f1 = .{ s.x_mm, s.y_mm };
                                        break;
                                    }
                                }
                            }
                            if (f0 != null and f1 != null) {
                                const ang = std.math.atan2(f1.?[1] - f0.?[1], f1.?[0] - f0.?[0]);
                                if (self.pinch_angle_valid) {
                                    var diff = ang - self.prev_pinch_angle_rad;
                                    while (diff > std.math.pi) diff -= 2.0 * std.math.pi;
                                    while (diff < -std.math.pi) diff += 2.0 * std.math.pi;
                                    rot_deg = diff * (180.0 / std.math.pi);
                                }
                                self.prev_pinch_angle_rad = ang;
                                self.pinch_angle_valid = true;
                            }
                            if (n < out.len) {
                                out[n] = .{ .pinch = .{ .scale_delta = delta.scale_delta, .fingers = delta.fingers, .dx_mm = delta.dx, .dy_mm = delta.dy, .rotation_deg = rot_deg } };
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

    /// Expire any timed touchpad state (e.g. 3-finger drag 300ms clutch) at `now_ms`.
    pub fn tickDeadlines(self: *EvdevDevice, now_ms: i64, out: []EmittedEvent) usize {
        if (self.drag3_down and self.drag3_clutch_deadline_ms > 0 and now_ms >= self.drag3_clutch_deadline_ms) {
            self.drag3_down = false;
            self.drag3_clutch_deadline_ms = 0;
            if (out.len > 0) {
                out[0] = .{ .pointer_button = .{ .button = gesture.btn_left, .pressed = false } };
                return 1;
            }
        }
        return 0;
    }

    /// Milliseconds until this device's next active deadline, or null if none.
    pub fn nextDeadlineMs(self: *const EvdevDevice, now_ms: i64) ?i32 {
        if (self.drag3_down and self.drag3_clutch_deadline_ms > 0) {
            const rem = self.drag3_clutch_deadline_ms - now_ms;
            if (rem <= 0) return 0;
            return @intCast(@min(rem, 1000));
        }
        return null;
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

/// Privacy-safe evdev flight-recorder entry (32 bytes).
/// Touchpad and mouse events preserve raw `InputEvent` values; keyboard events
/// are anonymized to placeholder keycodes (`KEY_A`=30 non-mod, `KEY_LEFTSHIFT`=42 mod)
/// so traces never store typed text/passwords while preserving exact DWT and
/// hide-on-type timing.
pub const TraceRecord = extern struct {
    tv_sec: i64 = 0,
    tv_usec: i64 = 0,
    type: u16 = 0,
    code: u16 = 0,
    value: i32 = 0,
    dev_kind: u8 = 0,
    flags: u8 = 0, // bit 0 = is_virtual
    _pad: [6]u8 = @splat(0),

    pub fn toInputEvent(self: TraceRecord) InputEvent {
        return .{
            .tv_sec = self.tv_sec,
            .tv_usec = self.tv_usec,
            .type = self.type,
            .code = self.code,
            .value = self.value,
        };
    }
};

/// Binary header for dumped `.evtrace` files (`dump-input-trace!` / `replay-input-trace!`).
pub const TraceHeader = extern struct {
    pub const MAGIC: [8]u8 = "SGLEVTR1".*;
    magic: [8]u8 = MAGIC,
    version: u32 = 1,
    count: u32 = 0,
    cal_x_min: i32 = -5600,
    cal_x_max: i32 = 5705,
    cal_y_min: i32 = -7400,
    cal_y_max: i32 = 200,
    cal_x_res: f32 = 95.0,
    cal_y_res: f32 = 95.0,
    cal_major_res: f32 = 1600.0 / gesture.palm_major_mm,
    cal_minor_res: f32 = 1600.0 / gesture.palm_major_mm,
};

/// Multi-device Linux `evdev` manager backed by a single `epoll` fd with
/// hotplug add/remove hooks (zero libinput / libudev).
pub const EvdevManager = struct {
    pub const MAX_DEVICES: usize = 32;
    pub const TRACE_CAP: usize = 8192;

    pub const Slot = struct {
        used: bool = false,
        paused: bool = false,
        session_owned: bool = false,
        dev_id: i32 = -1,
        path_buf: [128]u8 = @splat(0),
        path_len: usize = 0,
        dev: EvdevDevice = .{},

        pub fn path(self: *const Slot) []const u8 {
            return self.path_buf[0..self.path_len];
        }
    };

    pub const HotplugHook = *const fn (ctx: ?*anyopaque, slot_idx: usize, kind: DeviceKind, path: []const u8) void;

    epoll_fd: i32 = -1,
    /// When true (SAO or lockscreen active), drain and drop all BUS_VIRTUAL (uinput/roder) events.
    drop_virtual: bool = false,
    /// Cross-device DWT timestamp (ms): last non-modifier key press across all keyboards (including roder uinput).
    last_typing_key_ms: i64 = 0,
    slots: [MAX_DEVICES]Slot = @splat(.{}),
    on_add_ctx: ?*anyopaque = null,
    on_add: ?HotplugHook = null,
    on_remove_ctx: ?*anyopaque = null,
    on_remove: ?HotplugHook = null,
    /// Hears each raw key, relative or absolute event before it is decoded.
    /// A finger that moves nothing emits no event but is still the person's.
    on_physical_ctx: ?*anyopaque = null,
    on_physical: ?*const fn (ctx: ?*anyopaque, ie: InputEvent) void = null,
    /// Rolling flight-recorder ring buffer (page-allocated lazily; zero stack bloat).
    trace_ring: ?*[TRACE_CAP]TraceRecord = null,
    trace_head: usize = 0,
    trace_count: usize = 0,

    pub fn init() !EvdevManager {
        const rc = linux.epoll_create1(linux.EPOLL.CLOEXEC);
        if (@as(isize, @bitCast(rc)) < 0) return error.EpollCreateFailed;
        return .{ .epoll_fd = @intCast(rc) };
    }

    pub fn deinit(self: *EvdevManager) void {
        for (0..MAX_DEVICES) |i| {
            if (self.slots[i].used) self.removeDevice(i);
        }
        if (self.trace_ring) |ring| {
            std.heap.page_allocator.destroy(ring);
            self.trace_ring = null;
        }
        self.trace_head = 0;
        self.trace_count = 0;
        if (self.epoll_fd >= 0) {
            _ = linux.close(self.epoll_fd);
            self.epoll_fd = -1;
        }
    }

    pub fn setHotplugHooks(
        self: *EvdevManager,
        add_ctx: ?*anyopaque,
        add_fn: ?HotplugHook,
        rem_ctx: ?*anyopaque,
        rem_fn: ?HotplugHook,
    ) void {
        self.on_add_ctx = add_ctx;
        self.on_add = add_fn;
        self.on_remove_ctx = rem_ctx;
        self.on_remove = rem_fn;
    }

    pub fn activeCount(self: *const EvdevManager) usize {
        var c: usize = 0;
        for (self.slots) |s| if (s.used) {
            c += 1;
        };
        return c;
    }

    pub fn findByPath(self: *const EvdevManager, path: []const u8) ?usize {
        for (&self.slots, 0..) |*s, i| {
            if (s.used and std.mem.eql(u8, s.path(), path)) return i;
        }
        return null;
    }

    pub fn findByDevId(self: *const EvdevManager, dev_id: i32) ?usize {
        if (dev_id < 0) return null;
        for (&self.slots, 0..) |*s, i| {
            if (s.used and s.dev_id == dev_id) return i;
        }
        return null;
    }

    /// Add an already-configured `EvdevDevice` (supports both live evdev fds and test pipes/socketpairs).
    pub fn addDevice(self: *EvdevManager, dev: EvdevDevice, dev_id: i32, path: []const u8) ?usize {
        if (dev.fd < 0) return null;
        setNonBlock(dev.fd);
        if (path.len > 0) {
            if (self.findByPath(path)) |existing| return existing;
        }
        for (&self.slots, 0..) |*s, i| {
            if (!s.used) {
                s.* = .{ .used = true, .paused = false, .dev_id = dev_id, .dev = dev };
                const n = @min(path.len, s.path_buf.len);
                @memcpy(s.path_buf[0..n], path[0..n]);
                s.path_len = n;
                if (self.epoll_fd >= 0) {
                    var ev: linux.epoll_event = .{
                        .events = linux.EPOLL.IN | linux.EPOLL.ERR | linux.EPOLL.HUP,
                        .data = .{ .u64 = i },
                    };
                    _ = linux.epoll_ctl(self.epoll_fd, linux.EPOLL.CTL_ADD, dev.fd, &ev);
                }
                if (self.on_add) |cb| cb(self.on_add_ctx, i, s.dev.kind, s.path());
                return i;
            }
        }
        return null;
    }

    /// Classify and attach a freshly opened `/dev/input/eventN` fd.
    pub fn addDeviceFd(self: *EvdevManager, fd: i32, dev_id: i32, path: []const u8) ?usize {
        const dev = EvdevDevice.initFromFd(fd);
        return self.addDevice(dev, dev_id, path);
    }

    /// Attach an in-memory (fd = -1) device slot for deterministic headless injection
    /// and `.evtrace` replay through the full `EvdevManager` pipeline.
    pub fn addVirtualDevice(self: *EvdevManager, dev: EvdevDevice, path: []const u8) ?usize {
        if (path.len > 0) {
            if (self.findByPath(path)) |existing| return existing;
        }
        for (&self.slots, 0..) |*s, i| {
            if (!s.used) {
                s.* = .{ .used = true, .paused = false, .dev_id = -1, .dev = dev };
                s.dev.fd = -1;
                const n = @min(path.len, s.path_buf.len);
                @memcpy(s.path_buf[0..n], path[0..n]);
                s.path_len = n;
                if (self.on_add) |cb| cb(self.on_add_ctx, i, s.dev.kind, s.path());
                return i;
            }
        }
        return null;
    }

    /// Append one raw evdev event to the rolling privacy-safe flight recorder.
    pub fn recordTrace(self: *EvdevManager, kind: DeviceKind, is_virtual: bool, ie: InputEvent) void {
        if (kind == .unknown or kind == .lid_switch) return;
        const ring = self.trace_ring orelse blk: {
            const alloc = std.heap.page_allocator.create([TRACE_CAP]TraceRecord) catch return;
            self.trace_ring = alloc;
            break :blk alloc;
        };
        var rec: TraceRecord = .{
            .tv_sec = ie.tv_sec,
            .tv_usec = ie.tv_usec,
            .type = ie.type,
            .code = ie.code,
            .value = ie.value,
            .dev_kind = @intFromEnum(kind),
            .flags = if (is_virtual) 1 else 0,
        };
        if (kind == .keyboard) {
            if (ie.type != EV_KEY or (ie.value != 0 and ie.value != 1)) return;
            // Anonymize keycodes so traces never contain typed text or passwords.
            rec.code = if (isModifierKey(ie.code)) 42 else 30;
        }
        ring[self.trace_head] = rec;
        self.trace_head = (self.trace_head + 1) % TRACE_CAP;
        if (self.trace_count < TRACE_CAP) self.trace_count += 1;
    }

    /// Snapshot touchpad calibration from the first active touchpad slot (or Apple SPI defaults).
    pub fn traceHeader(self: *const EvdevManager) TraceHeader {
        var hdr: TraceHeader = .{ .count = @intCast(self.trace_count) };
        for (self.slots) |s| {
            if (s.used and s.dev.kind == .touchpad) {
                hdr.cal_x_min = s.dev.cal_x.min;
                hdr.cal_x_max = s.dev.cal_x.max;
                hdr.cal_y_min = s.dev.cal_y.min;
                hdr.cal_y_max = s.dev.cal_y.max;
                hdr.cal_x_res = s.dev.cal_x.res_per_mm;
                hdr.cal_y_res = s.dev.cal_y.res_per_mm;
                hdr.cal_major_res = s.dev.cal_major_res;
                hdr.cal_minor_res = s.dev.cal_minor_res;
                break;
            }
        }
        return hdr;
    }

    fn writeAllFd(fd: i32, bytes: []const u8) bool {
        var off: usize = 0;
        while (off < bytes.len) {
            const rc = linux.write(fd, bytes[off..].ptr, bytes.len - off);
            if (@as(isize, @bitCast(rc)) <= 0) return false;
            off += rc;
        }
        return true;
    }

    /// Dump the rolling flight recorder (`TraceHeader` + oldest-to-newest `TraceRecord`s)
    /// to `path` using pure Linux syscalls. Returns number of records written.
    pub fn dumpTrace(self: *const EvdevManager, path: []const u8) !usize {
        if (path.len == 0 or path.len >= 512) return error.InvalidPath;
        var zpath: [513]u8 = @splat(0);
        @memcpy(zpath[0..path.len], path);
        const rc = linux.open(@ptrCast(&zpath), .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o600);
        if (@as(isize, @bitCast(rc)) < 0) return error.OpenFailed;
        const fd: i32 = @intCast(rc);
        defer _ = linux.close(fd);

        const hdr = self.traceHeader();
        if (!writeAllFd(fd, std.mem.asBytes(&hdr))) return error.WriteFailed;
        if (self.trace_ring) |ring| {
            if (self.trace_count > 0) {
                const start = (self.trace_head + TRACE_CAP - self.trace_count) % TRACE_CAP;
                const first_len = @min(self.trace_count, TRACE_CAP - start);
                if (!writeAllFd(fd, std.mem.sliceAsBytes(ring[start .. start + first_len]))) return error.WriteFailed;
                if (first_len < self.trace_count) {
                    const rem = self.trace_count - first_len;
                    if (!writeAllFd(fd, std.mem.sliceAsBytes(ring[0..rem]))) return error.WriteFailed;
                }
            }
        }
        return self.trace_count;
    }

    /// Load a `.evtrace` binary file written by `dumpTrace` into `hdr_out` and `recs_out`.
    pub fn loadTraceFile(path: []const u8, hdr_out: *TraceHeader, recs_out: []TraceRecord) !usize {
        if (path.len == 0 or path.len >= 512) return error.InvalidPath;
        var zpath: [513]u8 = @splat(0);
        @memcpy(zpath[0..path.len], path);
        const rc = linux.open(@ptrCast(&zpath), .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
        if (@as(isize, @bitCast(rc)) < 0) return error.OpenFailed;
        const fd: i32 = @intCast(rc);
        defer _ = linux.close(fd);

        const hdr_bytes = std.mem.asBytes(hdr_out);
        var h_off: usize = 0;
        while (h_off < hdr_bytes.len) {
            const n = linux.read(fd, hdr_bytes[h_off..].ptr, hdr_bytes.len - h_off);
            if (@as(isize, @bitCast(n)) <= 0) return error.TruncatedHeader;
            h_off += n;
        }
        if (!std.mem.eql(u8, &hdr_out.magic, &TraceHeader.MAGIC) or hdr_out.version != 1) return error.BadMagic;

        const want = @min(@as(usize, hdr_out.count), recs_out.len);
        const rec_bytes = std.mem.sliceAsBytes(recs_out[0..want]);
        var r_off: usize = 0;
        while (r_off < rec_bytes.len) {
            const n = linux.read(fd, rec_bytes[r_off..].ptr, rec_bytes.len - r_off);
            if (@as(isize, @bitCast(n)) <= 0) break;
            r_off += n;
        }
        return r_off / @sizeOf(TraceRecord);
    }

    /// Feed raw `InputEvent`s through slot `idx` using the exact same cross-device DWT,
    /// flight-recorder, and `EvdevDevice.processEvent` path as live `pollEvents`.
    pub fn feedDeviceEvents(
        self: *EvdevManager,
        idx: usize,
        raw_events: []const InputEvent,
        tp_cfg: touchpad.Config,
        user_speed: f32,
        natural_scroll: bool,
        out: []EmittedEvent,
    ) usize {
        if (idx >= MAX_DEVICES or !self.slots[idx].used) return 0;
        // Before drop_virtual: roder grabs the real keyboard, so the person's
        // keys may arrive only on its uinput device.
        if (self.on_physical) |hook| for (raw_events) |ie| {
            if (ie.type == EV_KEY or ie.type == EV_REL or ie.type == EV_ABS) hook(self.on_physical_ctx, ie);
        };
        if (self.drop_virtual and self.slots[idx].dev.is_virtual) {
            self.slots[idx].dev.km = .{};
            return 0;
        }
        var total: usize = 0;
        const kind = self.slots[idx].dev.kind;
        const is_virt = self.slots[idx].dev.is_virtual;
        for (raw_events) |ie| {
            self.recordTrace(kind, is_virt, ie);
            if (total >= out.len) break;
            // Cross-device DWT: propagate non-modifier typing timestamps from any keyboard
            // (physical Apple SPI Keyboard or roder's uinput virtual keyboard) to every touchpad.
            if (kind == .keyboard and ie.type == EV_KEY and ie.value == 1 and ie.code < 0x100 and !isModifierKey(ie.code)) {
                const tms = ie.timeMs();
                if (tms > self.last_typing_key_ms) {
                    self.last_typing_key_ms = tms;
                    for (&self.slots) |*ts| {
                        if (ts.used and ts.dev.kind == .touchpad) ts.dev.tp.last_key_ms = tms;
                    }
                }
            }
            total += self.slots[idx].dev.processEvent(ie, tp_cfg, user_speed, natural_scroll, out[total..]);
        }
        return total;
    }

    /// Detach and close a slot's revoked fd while keeping its `dev_id`, path, and layout
    /// so elogind's `ResumeDevice` (or seatd reopen) can swap in a fresh fd after VT switch.
    pub fn suspendDevice(self: *EvdevManager, slot_idx: usize) void {
        if (slot_idx >= MAX_DEVICES or !self.slots[slot_idx].used) return;
        const s = &self.slots[slot_idx];
        if (self.epoll_fd >= 0 and s.dev.fd >= 0) {
            _ = linux.epoll_ctl(self.epoll_fd, linux.EPOLL.CTL_DEL, s.dev.fd, null);
        }
        s.dev.close();
        s.dev.km = .{ .layout = s.dev.km.layout };
        s.paused = true;
    }

    pub fn suspendDeviceByDevId(self: *EvdevManager, dev_id: i32) bool {
        const idx = self.findByDevId(dev_id) orelse return false;
        self.suspendDevice(idx);
        return true;
    }

    /// Swap a freshly granted fd into a tracked slot (after elogind `ResumeDevice` or reopen).
    /// Returns false if `dev_id` is unknown (caller keeps ownership and must close `new_fd`).
    pub fn resumeDeviceByDevId(self: *EvdevManager, dev_id: i32, new_fd: i32) bool {
        if (new_fd < 0) return false;
        const idx = self.findByDevId(dev_id) orelse return false;
        const s = &self.slots[idx];
        if (self.epoll_fd >= 0 and s.dev.fd >= 0) {
            _ = linux.epoll_ctl(self.epoll_fd, linux.EPOLL.CTL_DEL, s.dev.fd, null);
        }
        s.dev.close();
        setNonBlock(new_fd);
        setMonotonicClock(new_fd);
        s.dev.fd = new_fd;
        s.dev.km = .{ .layout = s.dev.km.layout };
        s.paused = false;
        if (self.epoll_fd >= 0) {
            var ev: linux.epoll_event = .{
                .events = linux.EPOLL.IN | linux.EPOLL.ERR | linux.EPOLL.HUP,
                .data = .{ .u64 = idx },
            };
            _ = linux.epoll_ctl(self.epoll_fd, linux.EPOLL.CTL_ADD, new_fd, &ev);
        }
        return true;
    }

    pub fn removeDevice(self: *EvdevManager, slot_idx: usize) void {
        if (slot_idx >= MAX_DEVICES or !self.slots[slot_idx].used) return;
        const s = &self.slots[slot_idx];
        const kind = s.dev.kind;
        var pbuf: [128]u8 = s.path_buf;
        const plen = s.path_len;
        if (self.epoll_fd >= 0 and s.dev.fd >= 0) {
            _ = linux.epoll_ctl(self.epoll_fd, linux.EPOLL.CTL_DEL, s.dev.fd, null);
        }
        s.dev.close();
        s.* = .{};
        if (self.on_remove) |cb| cb(self.on_remove_ctx, slot_idx, kind, pbuf[0..plen]);
    }

    pub fn removeDeviceByPath(self: *EvdevManager, path: []const u8) bool {
        const idx = self.findByPath(path) orelse return false;
        self.removeDevice(idx);
        return true;
    }

    pub fn removeDeviceByDevId(self: *EvdevManager, dev_id: i32) bool {
        const idx = self.findByDevId(dev_id) orelse return false;
        self.removeDevice(idx);
        return true;
    }

    /// Poll all registered evdev fds via `epoll_wait`, decode raw `InputEvent`s,
    /// and append semantic `EmittedEvent`s into `out`.
    pub fn pollEvents(
        self: *EvdevManager,
        timeout_ms: i32,
        tp_cfg: touchpad.Config,
        user_speed: f32,
        natural_scroll: bool,
        out: []EmittedEvent,
    ) usize {
        if (self.epoll_fd < 0 or out.len == 0) return 0;
        var events: [MAX_DEVICES]linux.epoll_event = undefined;
        const rc = linux.epoll_wait(self.epoll_fd, &events, MAX_DEVICES, timeout_ms);
        if (@as(isize, @bitCast(rc)) <= 0) return 0;
        const n_ready: usize = @intCast(rc);

        var total: usize = 0;
        var raw_buf: [64]InputEvent = undefined;
        for (events[0..n_ready]) |ev| {
            const idx: usize = @intCast(ev.data.u64);
            if (idx >= MAX_DEVICES or !self.slots[idx].used) continue;
            if ((ev.events & linux.EPOLL.IN) != 0) {
                const count = self.slots[idx].dev.readEvents(&raw_buf);
                total += self.feedDeviceEvents(idx, raw_buf[0..count], tp_cfg, user_speed, natural_scroll, out[total..]);
            }
            if ((ev.events & (linux.EPOLL.HUP | linux.EPOLL.ERR)) != 0) {
                // Session-managed devices hit EPOLLERR|EPOLLHUP on EVIOCREVOKE during
                // VT switch: detach/close the dead fd to avoid busy-spinning, but keep
                // the slot so elogind's ResumeDevice (or seatd reopen) can swap in the
                // new fd; uevent remove / PauseDevice("gone") frees unplugged slots.
                if (self.slots[idx].dev_id >= 0) {
                    self.suspendDevice(idx);
                } else {
                    self.removeDevice(idx);
                }
            }
        }
        return total;
    }

    /// Earliest active touchpad deadline across all slots (ms), for epoll_wait timeout capping.
    pub fn nextDeadlineMs(self: *const EvdevManager, now_ms: i64) ?i32 {
        var best: ?i32 = null;
        for (self.slots) |s| {
            if (!s.used or s.paused) continue;
            if (s.dev.nextDeadlineMs(now_ms)) |d| {
                best = if (best) |b| @min(b, d) else d;
            }
        }
        return best;
    }

    /// Emit any expired deadline events (e.g. 3-finger drag clutch release) across all slots.
    pub fn tickDeadlines(self: *EvdevManager, now_ms: i64, out: []EmittedEvent) usize {
        var total: usize = 0;
        for (&self.slots) |*s| {
            if (!s.used or s.paused or total >= out.len) continue;
            total += s.dev.tickDeadlines(now_ms, out[total..]);
        }
        return total;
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
    \\    <LALT> = 64; <SPCE> = 65; <CAPS> = 66;
    \\    <FK01> = 67; <FK02> = 68; <FK03> = 69; <FK04> = 70; <FK05> = 71; <FK06> = 72;
    \\    <FK07> = 73; <FK08> = 74; <FK09> = 75; <FK10> = 76; <FK11> = 95; <FK12> = 96;
    \\    <LSGT> = 94; <RCTL> = 105; <RALT> = 108; <HOME> = 110; <UP> = 111; <PGUP> = 112;
    \\    <LEFT> = 113; <RGHT> = 114; <END> = 115; <DOWN> = 116; <PGDN> = 117;
    \\    <INS> = 118; <DELE> = 119; <LWIN> = 133; <RWIN> = 134;
    \\  };
    \\  xkb_types "complete" {
    \\    type "ONE_LEVEL" { modifiers = none; };
    \\    type "TWO_LEVEL" { modifiers = Shift; map[Shift] = Level2; };
    \\    type "ALPHABETIC" { modifiers = Shift+Lock; map[Shift] = Level2; map[Lock] = Level2; };
    \\  };
    \\  xkb_compatibility "complete" { interpret Any+AnyOf(all) { action = SetMods(modifiers=modMapMods,clearLocks); }; };
    \\  xkb_symbols "pc+us" {
    \\    key <ESC> { [ Escape ] }; key <BKSP> { [ BackSpace ] }; key <TAB> { [ Tab ] };
    \\    key <RTRN> { [ Return ] }; key <SPCE> { [ space ] };
    \\    key <HOME> { [ Home ] }; key <UP> { [ Up ] }; key <PGUP> { [ Prior ] };
    \\    key <LEFT> { [ Left ] }; key <RGHT> { [ Right ] }; key <END> { [ End ] };
    \\    key <DOWN> { [ Down ] }; key <PGDN> { [ Next ] }; key <INS> { [ Insert ] }; key <DELE> { [ Delete ] };
    \\    key <FK01> { [ F1 ] }; key <FK02> { [ F2 ] }; key <FK03> { [ F3 ] }; key <FK04> { [ F4 ] };
    \\    key <FK05> { [ F5 ] }; key <FK06> { [ F6 ] }; key <FK07> { [ F7 ] }; key <FK08> { [ F8 ] };
    \\    key <FK09> { [ F9 ] }; key <FK10> { [ F10 ] }; key <FK11> { [ F11 ] }; key <FK12> { [ F12 ] };
    \\    key <TLDE> { [ grave, asciitilde ] };
    \\    key <AE01> { [ 1, exclam ] }; key <AE02> { [ 2, at ] }; key <AE03> { [ 3, numbersign ] };
    \\    key <AE04> { [ 4, dollar ] }; key <AE05> { [ 5, percent ] }; key <AE06> { [ 6, asciicircum ] };
    \\    key <AE07> { [ 7, ampersand ] }; key <AE08> { [ 8, asterisk ] }; key <AE09> { [ 9, parenleft ] };
    \\    key <AE10> { [ 0, parenright ] }; key <AE11> { [ minus, underscore ] }; key <AE12> { [ equal, plus ] };
    \\    key <AD01> { [ q, Q ] }; key <AD02> { [ w, W ] }; key <AD03> { [ e, E ] };
    \\    key <AD04> { [ r, R ] }; key <AD05> { [ t, T ] }; key <AD06> { [ y, Y ] };
    \\    key <AD07> { [ u, U ] }; key <AD08> { [ i, I ] }; key <AD09> { [ o, O ] }; key <AD10> { [ p, P ] };
    \\    key <AD11> { [ bracketleft, braceleft ] }; key <AD12> { [ bracketright, braceright ] };
    \\    key <AC01> { [ a, A ] }; key <AC02> { [ s, S ] }; key <AC03> { [ d, D ] };
    \\    key <AC04> { [ f, F ] }; key <AC05> { [ g, G ] }; key <AC06> { [ h, H ] };
    \\    key <AC07> { [ j, J ] }; key <AC08> { [ k, K ] }; key <AC09> { [ l, L ] };
    \\    key <AC10> { [ semicolon, colon ] }; key <AC11> { [ apostrophe, quotedbl ] };
    \\    key <BKSL> { [ backslash, bar ] }; key <LSGT> { [ less, greater ] };
    \\    key <AB01> { [ z, Z ] }; key <AB02> { [ x, X ] }; key <AB03> { [ c, C ] };
    \\    key <AB04> { [ v, V ] }; key <AB05> { [ b, B ] }; key <AB06> { [ n, N ] }; key <AB07> { [ m, M ] };
    \\    key <AB08> { [ comma, less ] }; key <AB09> { [ period, greater ] }; key <AB10> { [ slash, question ] };
    \\    key <LFSH> { [ Shift_L ] }; key <RTSH> { [ Shift_R ] };
    \\    key <LCTL> { [ Control_L ] }; key <RCTL> { [ Control_R ] };
    \\    key <LALT> { [ Alt_L ] }; key <RALT> { [ Alt_R ] };
    \\    key <LWIN> { [ Super_L ] }; key <RWIN> { [ Super_R ] }; key <CAPS> { [ Caps_Lock ] };
    \\    modifier_map Shift { <LFSH>, <RTSH> }; modifier_map Control { <LCTL>, <RCTL> };
    \\    modifier_map Mod1 { <LALT>, <RALT> }; modifier_map Mod4 { <LWIN>, <RWIN> }; modifier_map Lock { <CAPS> };
    \\  };
    \\};
    \\
;

const xkb_keymap_se =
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
    \\    <LALT> = 64; <SPCE> = 65; <CAPS> = 66;
    \\    <FK01> = 67; <FK02> = 68; <FK03> = 69; <FK04> = 70; <FK05> = 71; <FK06> = 72;
    \\    <FK07> = 73; <FK08> = 74; <FK09> = 75; <FK10> = 76; <FK11> = 95; <FK12> = 96;
    \\    <LSGT> = 94; <RCTL> = 105; <RALT> = 108; <HOME> = 110; <UP> = 111; <PGUP> = 112;
    \\    <LEFT> = 113; <RGHT> = 114; <END> = 115; <DOWN> = 116; <PGDN> = 117;
    \\    <INS> = 118; <DELE> = 119; <LWIN> = 133; <RWIN> = 134;
    \\  };
    \\  xkb_types "complete" {
    \\    virtual_modifiers LevelThree;
    \\    type "ONE_LEVEL" { modifiers = none; };
    \\    type "TWO_LEVEL" { modifiers = Shift; map[Shift] = Level2; };
    \\    type "ALPHABETIC" { modifiers = Shift+Lock; map[Shift] = Level2; map[Lock] = Level2; };
    \\    type "FOUR_LEVEL" {
    \\      modifiers = Shift+LevelThree;
    \\      map[Shift] = Level2;
    \\      map[LevelThree] = Level3;
    \\      map[Shift+LevelThree] = Level4;
    \\    };
    \\  };
    \\  xkb_compatibility "complete" {
    \\    virtual_modifiers LevelThree;
    \\    interpret ISO_Level3_Shift+AnyOf(all) { virtualModifier = LevelThree; action = SetMods(modifiers=LevelThree); };
    \\    interpret Any+AnyOf(all) { action = SetMods(modifiers=modMapMods,clearLocks); };
    \\  };
    \\  xkb_symbols "pc+se" {
    \\    key <ESC> { [ Escape ] }; key <BKSP> { [ BackSpace ] }; key <TAB> { [ Tab ] };
    \\    key <RTRN> { [ Return ] }; key <SPCE> { [ space ] };
    \\    key <HOME> { [ Home ] }; key <UP> { [ Up ] }; key <PGUP> { [ Prior ] };
    \\    key <LEFT> { [ Left ] }; key <RGHT> { [ Right ] }; key <END> { [ End ] };
    \\    key <DOWN> { [ Down ] }; key <PGDN> { [ Next ] }; key <INS> { [ Insert ] }; key <DELE> { [ Delete ] };
    \\    key <FK01> { [ F1 ] }; key <FK02> { [ F2 ] }; key <FK03> { [ F3 ] }; key <FK04> { [ F4 ] };
    \\    key <FK05> { [ F5 ] }; key <FK06> { [ F6 ] }; key <FK07> { [ F7 ] }; key <FK08> { [ F8 ] };
    \\    key <FK09> { [ F9 ] }; key <FK10> { [ F10 ] }; key <FK11> { [ F11 ] }; key <FK12> { [ F12 ] };
    \\    key <TLDE> { [ section, onehalf ] };
    \\    key <AE01> { [ 1, exclam ] };
    \\    key <AE02> { type="FOUR_LEVEL", [ 2, quotedbl, at, at ] };
    \\    key <AE03> { type="FOUR_LEVEL", [ 3, numbersign, sterling, sterling ] };
    \\    key <AE04> { type="FOUR_LEVEL", [ 4, currency, dollar, dollar ] };
    \\    key <AE05> { [ 5, percent ] };
    \\    key <AE06> { [ 6, ampersand ] };
    \\    key <AE07> { type="FOUR_LEVEL", [ 7, slash, braceleft, braceleft ] };
    \\    key <AE08> { type="FOUR_LEVEL", [ 8, parenleft, bracketleft, bracketleft ] };
    \\    key <AE09> { type="FOUR_LEVEL", [ 9, parenright, bracketright, bracketright ] };
    \\    key <AE10> { type="FOUR_LEVEL", [ 0, equal, braceright, braceright ] };
    \\    key <AE11> { type="FOUR_LEVEL", [ plus, question, backslash, backslash ] };
    \\    key <AE12> { [ dead_acute, dead_grave ] };
    \\    key <AD01> { [ q, Q ] }; key <AD02> { [ w, W ] }; key <AD03> { [ e, E ] };
    \\    key <AD04> { [ r, R ] }; key <AD05> { [ t, T ] }; key <AD06> { [ y, Y ] };
    \\    key <AD07> { [ u, U ] }; key <AD08> { [ i, I ] }; key <AD09> { [ o, O ] }; key <AD10> { [ p, P ] };
    \\    key <AD11> { [ aring, Aring ] };
    \\    key <AD12> { type="FOUR_LEVEL", [ dead_diaeresis, dead_circumflex, asciitilde, asciitilde ] };
    \\    key <AC01> { [ a, A ] }; key <AC02> { [ s, S ] }; key <AC03> { [ d, D ] };
    \\    key <AC04> { [ f, F ] }; key <AC05> { [ g, G ] }; key <AC06> { [ h, H ] };
    \\    key <AC07> { [ j, J ] }; key <AC08> { [ k, K ] }; key <AC09> { [ l, L ] };
    \\    key <AC10> { [ odiaeresis, Odiaeresis ] }; key <AC11> { [ adiaeresis, Adiaeresis ] };
    \\    key <BKSL> { [ apostrophe, asterisk ] };
    \\    key <LSGT> { type="FOUR_LEVEL", [ less, greater, bar, bar ] };
    \\    key <AB01> { [ z, Z ] }; key <AB02> { [ x, X ] }; key <AB03> { [ c, C ] };
    \\    key <AB04> { [ v, V ] }; key <AB05> { [ b, B ] }; key <AB06> { [ n, N ] }; key <AB07> { [ m, M ] };
    \\    key <AB08> { [ comma, semicolon ] }; key <AB09> { [ period, colon ] }; key <AB10> { [ minus, underscore ] };
    \\    key <LFSH> { [ Shift_L ] }; key <RTSH> { [ Shift_R ] };
    \\    key <LCTL> { [ Control_L ] }; key <RCTL> { [ Control_R ] };
    \\    key <LALT> { [ Alt_L ] }; key <RALT> { [ ISO_Level3_Shift ] };
    \\    key <LWIN> { [ Super_L ] }; key <RWIN> { [ Super_R ] }; key <CAPS> { [ Caps_Lock ] };
    \\    modifier_map Shift { <LFSH>, <RTSH> }; modifier_map Control { <LCTL>, <RCTL> };
    \\    modifier_map Mod1 { <LALT> }; modifier_map Mod5 { <RALT> };
    \\    modifier_map Mod4 { <LWIN>, <RWIN> }; modifier_map Lock { <CAPS> };
    \\  };
    \\};
    \\
;
