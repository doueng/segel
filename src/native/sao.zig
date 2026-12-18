//! Secure Attention Overlay (SAO) & native Touch ID lockscreen controller for segel-native.
//!
//! Renders strictly above every Wayland client (xdg_toplevel, zwlr_layer_shell OVERLAY,
//! popups) and above ui_tree, while forcing OutputRenderer to drop the Apple DCP hardware
//! overlay plane & direct scanout, blocking zwlr_screencopy_manager_v1, dropping BUS_VIRTUAL
//! evdev devices (uinput/roder), and blocking Wayland virtual-keyboard/pointer injection.
const std = @import("std");
const linux = std.os.linux;
const dl = @import("draw_list.zig");

pub const SaoState = enum(u8) {
    idle = 0, // Normal compositing; screencopy & virtual input permitted
    prompting = 1, // Liquid Glass SAO pill on top; untrusted IO & DCP overlay blocked
    pw_fallback = 2, // Password fallback (cold boot, SEP lockout, or physical Tab)
    settling = 3, // Brief visual confirmation before returning to idle
    locked = 4, // Native lockscreen active; zero client frames rendered
};

pub const SaoRisk = enum(u8) {
    normal = 0,
    warn = 1,
    danger = 2,

    pub fn fromSlice(s: []const u8) SaoRisk {
        if (std.mem.eql(u8, s, "danger")) return .danger;
        if (std.mem.eql(u8, s, "warn")) return .warn;
        return .normal;
    }

    /// Catppuccin / design-token border tint (tokens.edn: accent / warn / danger).
    pub fn borderColor(self: SaoRisk) dl.Color {
        return switch (self) {
            .normal => dl.Color.fromArgb(0xFF89B4FA), // :color :accent
            .warn => dl.Color.fromArgb(0xFFF9E2AF), // :color :warn
            .danger => dl.Color.fromArgb(0xFFF38BA8), // :color :danger
        };
    }
};

pub const PhysicalKey = enum {
    escape,
    tab_password,
    other,
};

pub const AuthMethod = enum(u8) {
    touchid_sep = 1,
    webauthn_phone = 2,
    pam_password = 3,
    mock_test = 255,
};

pub const SaoEvent = union(enum) {
    biogate_show: PromptPayload,
    biogate_match_ok: AuthMethod,
    biogate_match_fail: u8, // remaining attempts before SEP lockout (0 => pw_fallback)
    biogate_cancel,
    physical_key: PhysicalKey, // filtered: bus != BUS_VIRTUAL and not Wayland virtual input
    lock_requested,
    settle_timer_done,
};

pub const PromptPayload = struct {
    req_id: u64 = 0,
    risk: SaoRisk = .normal,
    action_buf: [48]u8 = @splat(0),
    action_len: usize = 0,
    hash8_buf: [8]u8 = @splat(0),
    hash8_len: usize = 0,
    summary_buf: [160]u8 = @splat(0),
    summary_len: usize = 0,

    pub fn action(self: *const PromptPayload) []const u8 {
        return self.action_buf[0..self.action_len];
    }

    pub fn summary(self: *const PromptPayload) []const u8 {
        return self.summary_buf[0..self.summary_len];
    }
};

/// Pure SAO state transition function.
/// Guarantees:
/// - Physical keyboard NEVER approves a biometric prompt (only Esc cancels, Tab switches to pw).
/// - lock_requested ALWAYS preempts any active prompt.
/// - Cold-boot lockscreen requires password once (boot_pw_cleared) before Touch ID unlocks.
pub fn stepSao(state: SaoState, ev: SaoEvent, boot_pw_cleared: bool) SaoState {
    return switch (state) {
        .idle => switch (ev) {
            .biogate_show => .prompting,
            .lock_requested => .locked,
            else => .idle,
        },
        .prompting => switch (ev) {
            .biogate_match_ok => .settling,
            .biogate_match_fail => |rem| if (rem == 0) .pw_fallback else .prompting,
            .biogate_cancel => .settling,
            .physical_key => |k| switch (k) {
                .escape => .settling,
                .tab_password => .pw_fallback,
                .other => .prompting, // keyboard NEVER approves
            },
            .lock_requested => .locked,
            else => .prompting,
        },
        .pw_fallback => switch (ev) {
            .biogate_match_ok => .settling,
            .biogate_cancel => .settling,
            .physical_key => |k| if (k == .escape) .settling else .pw_fallback,
            .lock_requested => .locked,
            else => .pw_fallback,
        },
        .locked => switch (ev) {
            .biogate_match_ok => |m| if (boot_pw_cleared or m == .pam_password) .idle else .locked,
            else => .locked,
        },
        .settling => switch (ev) {
            .settle_timer_done => .idle,
            .lock_requested => .locked,
            else => .settling,
        },
    };
}

pub const SaoController = struct {
    state: SaoState = .idle,
    boot_pw_cleared: bool = false,
    last_ok: bool = false,
    prompt: PromptPayload = .{},
    trust_phrase_buf: [48]u8 = @splat(0),
    trust_phrase_len: usize = 0,
    sock_fd: i32 = -1,
    rx_buf: [512]u8 = @splat(0),
    rx_len: usize = 0,

    pub fn trustPhrase(self: *const SaoController) []const u8 {
        return self.trust_phrase_buf[0..self.trust_phrase_len];
    }

    /// True whenever SAO or native lockscreen is active:
    /// forces Apple DCP overlay plane & direct scanout OFF, blocks screencopy,
    /// drops BUS_VIRTUAL evdev devices, and drops Wayland virtual input.
    pub fn blocksUntrustedIo(self: *const SaoController) bool {
        return self.state != .idle;
    }

    pub fn connectSocket(self: *SaoController, path: []const u8) bool {
        if (self.sock_fd >= 0) return true;
        const rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0);
        if (@as(isize, @bitCast(rc)) < 0) return false;
        const fd: i32 = @intCast(rc);
        var addr = linux.sockaddr.un{ .path = @splat(0) };
        if (path.len >= addr.path.len) {
            _ = linux.close(fd);
            return false;
        }
        @memcpy(addr.path[0..path.len], path);
        const crc = linux.connect(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.un));
        if (@as(isize, @bitCast(crc)) < 0) {
            _ = linux.close(fd);
            return false;
        }
        self.sock_fd = fd;
        return true;
    }

    pub fn deinit(self: *SaoController) void {
        if (self.sock_fd >= 0) {
            _ = linux.close(self.sock_fd);
            self.sock_fd = -1;
        }
    }

    pub fn applyEvent(self: *SaoController, ev: SaoEvent) void {
        switch (ev) {
            .biogate_show => |p| {
                if (self.state == .idle) self.prompt = p;
            },
            .biogate_match_ok => |m| {
                self.last_ok = true;
                if (m == .pam_password) self.boot_pw_cleared = true;
            },
            .biogate_cancel => self.last_ok = false,
            .lock_requested => self.prompt = .{},
            else => {},
        }
        self.state = stepSao(self.state, ev, self.boot_pw_cleared);
    }

    /// Parse one line from /run/biogate/sao.sock:
    ///   HELLO <trust_phrase>
    ///   SHOW <req_id> <action> <risk> <hash8> <trust_phrase> <summary...>
    ///   RESULT <req_id> OK|DENIED <detail>
    pub fn handleLine(self: *SaoController, line: []const u8) void {
        var it = std.mem.tokenizeScalar(u8, line, ' ');
        const verb = it.next() orelse return;
        if (std.mem.eql(u8, verb, "HELLO")) {
            const phrase = it.next() orelse return;
            const n = @min(phrase.len, self.trust_phrase_buf.len);
            @memcpy(self.trust_phrase_buf[0..n], phrase[0..n]);
            self.trust_phrase_len = n;
        } else if (std.mem.eql(u8, verb, "SHOW")) {
            const id_s = it.next() orelse return;
            const act = it.next() orelse return;
            const risk_s = it.next() orelse return;
            const h8 = it.next() orelse return;
            const phrase = it.next() orelse return;
            const summary_rest = it.rest();
            var p = PromptPayload{
                .req_id = std.fmt.parseInt(u64, id_s, 10) catch 0,
                .risk = SaoRisk.fromSlice(risk_s),
            };
            p.action_len = @min(act.len, p.action_buf.len);
            @memcpy(p.action_buf[0..p.action_len], act[0..p.action_len]);
            p.hash8_len = @min(h8.len, p.hash8_buf.len);
            @memcpy(p.hash8_buf[0..p.hash8_len], h8[0..p.hash8_len]);
            p.summary_len = @min(summary_rest.len, p.summary_buf.len);
            @memcpy(p.summary_buf[0..p.summary_len], summary_rest[0..p.summary_len]);
            if (self.trust_phrase_len == 0) {
                const pn = @min(phrase.len, self.trust_phrase_buf.len);
                @memcpy(self.trust_phrase_buf[0..pn], phrase[0..pn]);
                self.trust_phrase_len = pn;
            }
            self.applyEvent(.{ .biogate_show = p });
        } else if (std.mem.eql(u8, verb, "RESULT")) {
            _ = it.next() orelse return; // req_id
            const status = it.next() orelse return;
            if (std.mem.eql(u8, status, "OK")) {
                self.applyEvent(.{ .biogate_match_ok = .touchid_sep });
            } else {
                self.applyEvent(.biogate_cancel);
            }
        }
    }

    pub fn pollSocket(self: *SaoController) bool {
        if (self.sock_fd < 0) return false;
        var changed = false;
        while (self.rx_len < self.rx_buf.len) {
            const rc = linux.read(self.sock_fd, self.rx_buf[self.rx_len..].ptr, self.rx_buf.len - self.rx_len);
            if (@as(isize, @bitCast(rc)) <= 0) break;
            self.rx_len += rc;
            while (std.mem.indexOfScalar(u8, self.rx_buf[0..self.rx_len], '\n')) |nl| {
                self.handleLine(std.mem.trimEnd(u8, self.rx_buf[0..nl], "\r"));
                changed = true;
                const rem = self.rx_len - (nl + 1);
                if (rem > 0) std.mem.copyForwards(u8, self.rx_buf[0..rem], self.rx_buf[nl + 1 .. self.rx_len]);
                self.rx_len = rem;
            }
        }
        return changed;
    }

    /// Render the top-most Liquid Glass SAO backdrop wash + top-right Touch ID pill
    /// anchored near the J313 physical power button, strictly AFTER all Wayland
    /// client surfaces and ui_tree so no client can occlude a single pixel.
    pub fn renderIntoDrawList(self: *const SaoController, list: *dl.DrawList, scale: f32) void {
        if (self.state == .idle) return;
        const out = list.output();
        const s: f32 = if (scale > 0) scale else 1.0;

        // 1. Full-output backdrop wash (:color :bg-deep #11111b @ 0.55 alpha, opaque on lock)
        const wash_alpha: f32 = if (self.state == .locked) 1.0 else 0.55;
        list.addRect(.{
            .rect = out,
            .fill = .{ .r = 17.0 / 255.0, .g = 17.0 / 255.0, .b = 27.0 / 255.0, .a = wash_alpha },
            .clip = out,
        });

        // 2. Top-right Liquid Glass Touch ID pill anchored near the J313 power key
        const pill_w: f32 = @min(420.0 * s, out.w - 32.0 * s);
        const pill_h: f32 = @min(148.0 * s, out.h - 32.0 * s);
        const margin: f32 = 20.0 * s;
        const pill: dl.Rect = .{
            .x = @max(out.w - pill_w - margin, 0),
            .y = margin,
            .w = @max(pill_w, 1),
            .h = @max(pill_h, 1),
        };
        const radius: f32 = 11.0 * s; // :radius :lg

        // Border frame tinted by risk level (or green/red during settling)
        const border_col: dl.Color = switch (self.state) {
            .settling => if (self.last_ok) dl.Color.fromArgb(0xFFA6E3A1) else dl.Color.fromArgb(0xFFF38BA8),
            .locked => dl.Color.fromArgb(0xFF89B4FA),
            else => self.prompt.risk.borderColor(),
        };
        list.addRect(.{
            .rect = pill,
            .fill = .{ .r = 30.0 / 255.0, .g = 30.0 / 255.0, .b = 46.0 / 255.0, .a = 0.92 },
            .border = border_col,
            .border_w = 2.0 * s,
            .radius = radius,
            .clip = out,
        });

        // Touch ID ring indicator in top-right corner of the pill pointing to the sensor
        const ring_sz: f32 = 28.0 * s;
        list.addRect(.{
            .rect = .{
                .x = pill.x + pill.w - ring_sz - 14.0 * s,
                .y = pill.y + 14.0 * s,
                .w = ring_sz,
                .h = ring_sz,
            },
            .fill = border_col,
            .radius = ring_sz * 0.5,
            .clip = out,
        });
    }
};

// ---- Unit & Adversarial Pixel Tests ----

test "SAO state machine: keyboard never approves, lock preempts prompt, cold boot needs password" {
    const t = std.testing;
    var ctrl = SaoController{};
    try t.expect(!ctrl.blocksUntrustedIo());

    // Show prompt via biogate protocol line
    ctrl.handleLine("HELLO amber-cedar");
    try t.expectEqualStrings("amber-cedar", ctrl.trustPhrase());
    ctrl.handleLine("SHOW 42 root_reboot danger deadbeef amber-cedar Reboot laptop");
    try t.expectEqual(SaoState.prompting, ctrl.state);
    try t.expect(ctrl.blocksUntrustedIo());
    try t.expectEqual(SaoRisk.danger, ctrl.prompt.risk);

    // Arbitrary physical keys NEVER approve
    ctrl.applyEvent(.{ .physical_key = .other });
    try t.expectEqual(SaoState.prompting, ctrl.state);

    // Lock ALWAYS preempts active prompt
    ctrl.applyEvent(.lock_requested);
    try t.expectEqual(SaoState.locked, ctrl.state);
    try t.expect(ctrl.blocksUntrustedIo());

    // Cold boot: Touch ID alone cannot unlock before password clears boot flag
    ctrl.applyEvent(.{ .biogate_match_ok = .touchid_sep });
    try t.expectEqual(SaoState.locked, ctrl.state);

    // Password clears cold boot and unlocks
    ctrl.applyEvent(.{ .biogate_match_ok = .pam_password });
    try t.expectEqual(SaoState.idle, ctrl.state);
    try t.expect(ctrl.boot_pw_cleared);
    try t.expect(!ctrl.blocksUntrustedIo());

    // Subsequent lock CAN unlock via Touch ID
    ctrl.applyEvent(.lock_requested);
    ctrl.applyEvent(.{ .biogate_match_ok = .touchid_sep });
    try t.expectEqual(SaoState.idle, ctrl.state);
}

test "SAO adversarial spoof test: renders strictly above fullscreen solid-red client surface" {
    const t = std.testing;
    const w: u32 = 640;
    const h: u32 = 400;
    var cmds: [32]dl.Cmd = undefined;
    var list = dl.DrawList.init(&cmds, w, h, dl.Color.fromArgb(0xFF000000));

    // Malicious Wayland client covers the entire screen with bright solid red (#FF0000).
    list.addRect(.{
        .rect = .{ .x = 0, .y = 0, .w = @floatFromInt(w), .h = @floatFromInt(h) },
        .fill = dl.Color.fromArgb(0xFFFF0000),
        .clip = list.output(),
    });

    // SAO activates and renders in final pass.
    var ctrl = SaoController{};
    ctrl.handleLine("SHOW 7 root_system_switch danger 12345678 quartz-fjord Switch system");
    ctrl.renderIntoDrawList(&list, 1.0);

    var fb: [w * h]u32 = @splat(0);
    const target: dl.SoftTarget = .{ .pixels = &fb, .width = w, .height = h, .stride_px = w };
    const no_tex: dl.SoftTextures = .{};
    _ = dl.rasterizeCached(&list, &target, no_tex, null, null);

    // 1. Bottom-left pixel (outside pill) MUST be dimmed by #11111b @ 0.55 wash (not pure red 0xFFFF0000!).
    const bg_px = fb[(h - 20) * w + 20];
    const bg_r = (bg_px >> 16) & 0xFF;
    try t.expect(bg_r < 140); // dimmed well below 255

    // 2. Top-right pill center MUST show dark glass pill surface (~#1e1e2e), NOT red spoof surface!
    const pill_px = fb[80 * w + (w - 180)];
    const pill_r = (pill_px >> 16) & 0xFF;
    const pill_b = pill_px & 0xFF;
    try t.expect(pill_r < 80);
    try t.expect(pill_b > 25);
}
