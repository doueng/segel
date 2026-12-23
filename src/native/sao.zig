//! Secure Attention Overlay (SAO) & native Touch ID lockscreen controller for segel-native.
//!
//! Renders strictly above every Wayland client (xdg_toplevel, zwlr_layer_shell OVERLAY,
//! popups) and above ui_tree, while forcing OutputRenderer to drop the Apple DCP hardware
//! overlay plane & direct scanout, blocking zwlr_screencopy_manager_v1, dropping BUS_VIRTUAL
//! evdev devices (uinput/roder), and blocking Wayland virtual-keyboard/pointer injection.
const std = @import("std");
const linux = std.os.linux;
const dl = @import("draw_list.zig");
const font = @import("../render/font.zig");
const core = @import("sao_core_malm.zig");
const types = @import("../hal/types.zig");
const paths = @import("../paths.zig");

pub const SaoState = core.SaoState;

/// The biogate SAO socket a segel in MODE connects to: SEGEL_SAO_SOCKET (ENV) when
/// set, else /run/biogate/sao.sock for the login-session compositor alone. The
/// greeter never connects, since Touch ID prompts need a logged-in user. biogate
/// hands its one SAO slot, with the trust phrase and every prompt, to the first
/// live peer, so a test segel on that path whenever the session segel restarts
/// would keep the user's prompts where nobody sees them.
pub fn socketPath(buf: []u8, mode: types.BackendMode, greeter: bool, env: ?[]const u8) ?[]const u8 {
    if (greeter) return null;
    if (env) |path| return path;
    // Exhaustive, so a new mode must decide whether it is the user's session.
    return switch (mode) {
        .auto => paths.run(buf, "biogate/sao.sock") catch null,
        .headless, .sim => null,
    };
}

test "regression: a headless or sim segel with no SEGEL_SAO_SOCKET stays off the live SAO socket" {
    // Workers' headless segels used to fall back to /run/biogate/sao.sock and took the
    // user's Touch ID prompts from the session segel every few seconds.
    var buf: [std.posix.PATH_MAX]u8 = undefined;
    for (std.enums.values(types.BackendMode)) |mode| {
        if (mode == .auto) continue;
        try std.testing.expect(socketPath(&buf, mode, false, null) == null);
    }
}

pub const SaoRisk = enum(u8) {
    normal = 0,
    warn = 1,
    danger = 2,

    fn toCore(self: SaoRisk) core.SaoRisk {
        return switch (self) {
            .normal => .normal,
            .warn => .warn,
            .danger => .danger,
        };
    }

    pub fn fromSlice(s: []const u8) SaoRisk {
        if (std.mem.eql(u8, s, "danger")) return .danger;
        if (std.mem.eql(u8, s, "warn")) return .warn;
        return .normal;
    }

    /// Catppuccin / design-token border tint (tokens.edn: accent / warn / danger).
    pub fn borderColor(self: SaoRisk) dl.Color {
        return dl.Color.fromArgb(core.risk_border_argb(self.toCore()));
    }
};

pub const PhysicalKey = core.PhysicalKey;

pub const AuthMethod = enum(u8) {
    touchid_sep = 1,
    webauthn_phone = 2,
    pam_password = 3,
    mock_test = 255,

    fn toCore(self: AuthMethod) core.AuthMethod {
        return switch (self) {
            .touchid_sep => .touchid_sep,
            .webauthn_phone => .webauthn_phone,
            .pam_password => .pam_password,
            .mock_test => .mock_test,
        };
    }
};

pub const SaoEvent = union(enum) {
    biogate_show: PromptPayload,
    biogate_match_ok: AuthMethod,
    biogate_match_fail: u8, // remaining attempts before SEP lockout (0 => pw_fallback)
    biogate_cancel,
    physical_key: PhysicalKey, // filtered: bus != BUS_VIRTUAL and not Wayland virtual input
    lock_requested,
    settle_timer_done,

    fn toCore(self: SaoEvent) core.SaoEvent {
        return switch (self) {
            .biogate_show => .biogate_show,
            .biogate_match_ok => |m| .{ .biogate_match_ok = m.toCore() },
            .biogate_match_fail => |rem| .{ .biogate_match_fail = rem },
            .biogate_cancel => .biogate_cancel,
            .physical_key => |k| .{ .physical_key = k },
            .lock_requested => .lock_requested,
            .settle_timer_done => .settle_timer_done,
        };
    }
};

pub const PromptPayload = struct {
    req_id: u64 = 0,
    risk: SaoRisk = .normal,
    action_buf: [core.action_buf_max]u8 = @splat(0),
    action_len: usize = 0,
    hash8_buf: [core.hash8_buf_max]u8 = @splat(0),
    hash8_len: usize = 0,
    summary_buf: [core.summary_buf_max]u8 = @splat(0),
    summary_len: usize = 0,

    pub fn action(self: *const PromptPayload) []const u8 {
        return self.action_buf[0..self.action_len];
    }

    pub fn summary(self: *const PromptPayload) []const u8 {
        return self.summary_buf[0..self.summary_len];
    }
};

/// Pure SAO state transition function (delegates to Z3-verified sao_core.malm).
/// Guarantees:
/// - Physical keyboard NEVER approves a biometric prompt (only Esc cancels, Tab switches to pw).
/// - lock_requested ALWAYS preempts any active prompt.
/// - Cold-boot lockscreen requires password once (boot_pw_cleared) before Touch ID unlocks.
pub fn stepSao(state: SaoState, ev: SaoEvent, boot_pw_cleared: bool) SaoState {
    return core.step_sao(state, ev.toCore(), boot_pw_cleared);
}

pub const SaoController = struct {
    state: SaoState = .idle,
    boot_pw_cleared: bool = false,
    last_ok: bool = false,
    prompt: PromptPayload = .{},
    trust_phrase_buf: [core.trust_phrase_max]u8 = @splat(0),
    trust_phrase_len: usize = 0,
    sock_fd: i32 = -1,
    rx_buf: [512]u8 = @splat(0),
    rx_len: usize = 0,
    settle_until_ms: i64 = 0,
    last_connect_attempt_ms: i64 = -10_000,

    pub const settle_duration_ms: i64 = core.settle_duration_ms;
    pub const reconnect_backoff_ms: i64 = core.reconnect_backoff_ms;

    pub fn trustPhrase(self: *const SaoController) []const u8 {
        return self.trust_phrase_buf[0..self.trust_phrase_len];
    }

    /// True whenever SAO or native lockscreen is active:
    /// forces Apple DCP overlay plane & direct scanout OFF, blocks screencopy,
    /// drops BUS_VIRTUAL evdev devices, and drops Wayland virtual input.
    pub fn blocksUntrustedIo(self: *const SaoController) bool {
        return core.blocks_untrusted_io(self.state);
    }

    pub fn allowsScreencopy(self: *const SaoController) bool {
        return core.allows_screencopy(self.state);
    }

    pub fn blocksDcpOverlay(self: *const SaoController) bool {
        return core.blocks_dcp_overlay(self.state);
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
        self.rx_len = 0;
        return true;
    }

    pub fn connectIfNeeded(self: *SaoController, path: []const u8, now_ms: i64) bool {
        if (self.sock_fd >= 0) return false;
        if (!core.reconnect_allowed(self.last_connect_attempt_ms, now_ms)) return false;
        self.last_connect_attempt_ms = now_ms;
        return self.connectSocket(path);
    }

    pub fn deinit(self: *SaoController) void {
        if (self.sock_fd >= 0) {
            _ = linux.close(self.sock_fd);
            self.sock_fd = -1;
        }
    }

    pub fn sendCancel(self: *SaoController) void {
        if (self.sock_fd < 0 or self.prompt.req_id == 0) return;
        var buf: [64]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, "CANCEL {d}\n", .{self.prompt.req_id}) catch return;
        _ = linux.write(self.sock_fd, line.ptr, line.len);
    }

    pub fn applyEvent(self: *SaoController, ev: SaoEvent) void {
        switch (ev) {
            .biogate_show => |p| {
                if (self.state == .idle or self.state == .settling) self.prompt = p;
            },
            .lock_requested => self.prompt = .{},
            else => {},
        }
        var m: core.SaoMachine = .{
            .state = self.state,
            .boot_pw_cleared = self.boot_pw_cleared,
            .last_ok = self.last_ok,
        };
        core.step_machine(&m, ev.toCore());
        self.state = m.state;
        self.boot_pw_cleared = m.boot_pw_cleared;
        self.last_ok = m.last_ok;
    }

    pub fn handlePhysicalKey(self: *SaoController, k: PhysicalKey, now_ms: i64) bool {
        const prev = self.state;
        if (k == .escape and (self.state == .prompting or self.state == .pw_fallback)) {
            self.sendCancel();
        }
        self.applyEvent(.{ .physical_key = k });
        if (self.state == .settling and prev != .settling) {
            self.settle_until_ms = @max(now_ms, 0) + settle_duration_ms;
        }
        return self.state != prev;
    }

    pub fn tick(self: *SaoController, now_ms: i64) bool {
        if (core.settle_expired(self.state, self.settle_until_ms, now_ms)) {
            self.settle_until_ms = 0;
            self.applyEvent(.settle_timer_done);
            return true;
        }
        return false;
    }

    /// Parse one line from /run/biogate/sao.sock:
    ///   HELLO <trust_phrase>
    ///   SHOW <req_id> <action> <risk> <hash8> <trust_phrase> <summary...>
    ///   RESULT <req_id> OK|DENIED <detail>
    pub fn handleLine(self: *SaoController, line: []const u8) void {
        self.handleLineAt(line, 0);
    }

    pub fn handleLineAt(self: *SaoController, line: []const u8, now_ms: i64) void {
        var it = std.mem.tokenizeScalar(u8, line, ' ');
        const verb = it.next() orelse return;
        if (std.mem.eql(u8, verb, "HELLO")) {
            const phrase = it.next() orelse return;
            const n = core.clamp_trust_phrase_len(phrase.len);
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
            p.action_len = core.clamp_action_len(act.len);
            @memcpy(p.action_buf[0..p.action_len], act[0..p.action_len]);
            p.hash8_len = core.clamp_hash8_len(h8.len);
            @memcpy(p.hash8_buf[0..p.hash8_len], h8[0..p.hash8_len]);
            p.summary_len = core.clamp_summary_len(summary_rest.len);
            @memcpy(p.summary_buf[0..p.summary_len], summary_rest[0..p.summary_len]);
            if (self.trust_phrase_len == 0) {
                const pn = core.clamp_trust_phrase_len(phrase.len);
                @memcpy(self.trust_phrase_buf[0..pn], phrase[0..pn]);
                self.trust_phrase_len = pn;
            }
            self.applyEvent(.{ .biogate_show = p });
            if (self.state == .prompting) self.settle_until_ms = 0;
        } else if (std.mem.eql(u8, verb, "RESULT")) {
            _ = it.next() orelse return; // req_id
            const status = it.next() orelse return;
            const prev = self.state;
            if (std.mem.eql(u8, status, "OK")) {
                self.applyEvent(.{ .biogate_match_ok = .touchid_sep });
            } else {
                self.applyEvent(.biogate_cancel);
            }
            if (self.state == .settling and prev != .settling) {
                self.settle_until_ms = @max(now_ms, 0) + settle_duration_ms;
            }
        }
    }

    pub fn pollSocket(self: *SaoController, now_ms: i64) bool {
        if (self.sock_fd < 0) return false;
        var changed = false;
        while (self.rx_len < self.rx_buf.len) {
            const rc = linux.read(self.sock_fd, self.rx_buf[self.rx_len..].ptr, self.rx_buf.len - self.rx_len);
            const s: isize = @bitCast(rc);
            if (s == 0) {
                // biogate closed connection (e.g. daemon restart): close and clear any stale prompt.
                _ = linux.close(self.sock_fd);
                self.sock_fd = -1;
                self.rx_len = 0;
                if (self.state == .prompting or self.state == .pw_fallback) {
                    self.state = .idle;
                    self.settle_until_ms = 0;
                    changed = true;
                }
                break;
            }
            if (s < 0) {
                const err = linux.errno(rc);
                if (err != .AGAIN and err != .INTR) {
                    _ = linux.close(self.sock_fd);
                    self.sock_fd = -1;
                    self.rx_len = 0;
                    if (self.state == .prompting or self.state == .pw_fallback) {
                        self.state = .idle;
                        self.settle_until_ms = 0;
                        changed = true;
                    }
                }
                break;
            }
            self.rx_len += rc;
            while (std.mem.indexOfScalar(u8, self.rx_buf[0..self.rx_len], '\n')) |nl| {
                self.handleLineAt(std.mem.trimEnd(u8, self.rx_buf[0..nl], "\r"), now_ms);
                changed = true;
                const rem = self.rx_len - (nl + 1);
                if (rem > 0) std.mem.copyForwards(u8, self.rx_buf[0..rem], self.rx_buf[nl + 1 .. self.rx_len]);
                self.rx_len = rem;
            }
        }
        return changed;
    }

    fn drawText(
        list: *dl.DrawList,
        atlas: *font.FontAtlas,
        text: []const u8,
        x: f32,
        base_y: f32,
        max_w: f32,
        px: u16,
        bold: bool,
        color: dl.Color,
        clip: dl.Rect,
    ) void {
        if (text.len == 0 or max_w <= 0) return;
        var it = atlas.layout(text, px, bold);
        while (it.next()) |p| {
            if (p.pen_x > max_w) break;
            if (p.g.w <= 0 or p.g.h <= 0) continue;
            list.addGlyph(.{
                .rect = .{
                    .x = @round(x + p.pen_x) + @as(f32, @floatFromInt(p.g.bearing_x)),
                    .y = @round(base_y) - @as(f32, @floatFromInt(p.g.bearing_y)),
                    .w = @floatFromInt(p.g.w),
                    .h = @floatFromInt(p.g.h),
                },
                .uv = .{ p.g.u0, p.g.v0, p.g.u1, p.g.v1 },
                .color = color,
                .color_glyph = p.g.color,
                .clip = clip,
            });
        }
    }

    /// Backwards-compatible SAO draw helper (no atlas / glass blur).
    pub fn renderIntoDrawList(self: *const SaoController, list: *dl.DrawList, scale: f32) void {
        self.renderIntoDrawListEx(list, null, null, scale);
    }

    /// Render the top-most Liquid Glass SAO backdrop wash + top-right Touch ID pill
    /// anchored near the J313 physical power button, strictly AFTER all Wayland
    /// client surfaces and ui_tree so no client can occlude a single pixel.
    pub fn renderIntoDrawListEx(
        self: *const SaoController,
        list: *dl.DrawList,
        atlas: ?*font.FontAtlas,
        glass: ?dl.GlassParams,
        scale: f32,
    ) void {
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
        const pill_w: f32 = @min(440.0 * s, out.w - 32.0 * s);
        const pill_h: f32 = @min(164.0 * s, out.h - 32.0 * s);
        const margin: f32 = 20.0 * s;
        const pill: dl.Rect = .{
            .x = @max(out.w - pill_w - margin, 0),
            .y = margin,
            .w = @max(pill_w, 1),
            .h = @max(pill_h, 1),
        };
        const radius: f32 = 12.0 * s;

        // Border frame tinted by risk level (or green/red during settling)
        const border_col: dl.Color = switch (self.state) {
            .settling => if (self.last_ok) dl.Color.fromArgb(0xFFA6E3A1) else dl.Color.fromArgb(0xFFF38BA8),
            .locked => dl.Color.fromArgb(0xFF89B4FA),
            else => self.prompt.risk.borderColor(),
        };

        // Liquid Glass Kawase blur backdrop when compositor supplies glass params
        const pane = if (glass) |base|
            list.addGlass(pill, radius, 1.0, dl.scaledGlass(base, s), out)
        else
            null;

        const fill_alpha: f32 = if (pane != null) 0.78 else 0.92;
        list.addRect(.{
            .rect = pill,
            .fill = .{ .r = 30.0 / 255.0, .g = 30.0 / 255.0, .b = 46.0 / 255.0, .a = fill_alpha },
            .border = border_col,
            .border_w = 2.0 * s,
            .radius = radius,
            .clip = out,
        });
        list.addGlassRim(pane);

        // Touch ID ring indicator in top-right corner of the pill pointing to the sensor
        const ring_sz: f32 = 30.0 * s;
        const ring_rect: dl.Rect = .{
            .x = pill.x + pill.w - ring_sz - 16.0 * s,
            .y = pill.y + 16.0 * s,
            .w = ring_sz,
            .h = ring_sz,
        };
        list.addRect(.{
            .rect = ring_rect,
            .fill = .{ .r = border_col.r, .g = border_col.g, .b = border_col.b, .a = 0.22 },
            .border = border_col,
            .border_w = 2.0 * s,
            .radius = ring_sz * 0.5,
            .clip = out,
        });
        const core_sz: f32 = 12.0 * s;
        list.addRect(.{
            .rect = .{
                .x = ring_rect.x + (ring_sz - core_sz) * 0.5,
                .y = ring_rect.y + (ring_sz - core_sz) * 0.5,
                .w = core_sz,
                .h = core_sz,
            },
            .fill = border_col,
            .radius = core_sz * 0.5,
            .clip = out,
        });

        // 3. Crisp compositor-rendered text (immune to client spoofing)
        const a = atlas orelse return;
        const pad_x = 18.0 * s;
        const tx = pill.x + pad_x;
        const max_w = @max(pill.w - pad_x * 2.0 - ring_sz - 12.0 * s, 40.0 * s);
        const full_w = @max(pill.w - pad_x * 2.0, 40.0 * s);
        const clip = pill;

        const title: []const u8 = switch (self.state) {
            .prompting => "Touch ID",
            .pw_fallback => "Password Required",
            .settling => if (self.last_ok) "Approved" else "Denied",
            .locked => "Locked",
            .idle => "",
        };
        const title_px: u16 = @intFromFloat(@max(10.0, @round(16.0 * s)));
        const body_px: u16 = @intFromFloat(@max(9.0, @round(13.0 * s)));
        const hint_px: u16 = @intFromFloat(@max(8.0, @round(11.0 * s)));

        drawText(list, a, title, tx, pill.y + 32.0 * s, max_w, title_px, true, dl.Color.fromArgb(0xFFCDD6F4), clip);

        if (self.trust_phrase_len > 0) {
            var phrase_buf: [64]u8 = undefined;
            const pline = std.fmt.bufPrint(&phrase_buf, "trust: {s}", .{self.trustPhrase()}) catch self.trustPhrase();
            drawText(list, a, pline, tx, pill.y + 52.0 * s, max_w, hint_px, false, dl.Color.fromArgb(0xFFA6ADC8), clip);
        }

        if (self.prompt.action_len > 0) {
            var act_buf: [80]u8 = undefined;
            const act_line = if (self.prompt.hash8_len > 0)
                std.fmt.bufPrint(&act_buf, "{s}  [{s}]", .{ self.prompt.action(), self.prompt.hash8_buf[0..self.prompt.hash8_len] }) catch self.prompt.action()
            else
                self.prompt.action();
            drawText(list, a, act_line, tx, pill.y + 82.0 * s, full_w, body_px, true, border_col, clip);
        }

        if (self.prompt.summary_len > 0) {
            drawText(list, a, self.prompt.summary(), tx, pill.y + 108.0 * s, full_w, body_px, false, dl.Color.fromArgb(0xFFCDD6F4), clip);
        }

        const footer: []const u8 = switch (self.state) {
            .prompting => "Touch power key or approve on iPhone  ·  Esc cancels",
            .pw_fallback => "Enter password  ·  Esc cancels",
            .settling => if (self.last_ok) "Capability minted" else "Request cancelled",
            .locked => "Touch ID or password to unlock",
            .idle => "",
        };
        drawText(list, a, footer, tx, pill.y + pill.h - 18.0 * s, full_w, hint_px, false, dl.Color.fromArgb(0xFF9399B2), clip);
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

test "SAO settle timer, Liquid Glass cmd, and Esc CANCEL wire-back" {
    const t = std.testing;
    var fds: [2]i32 = undefined;
    try t.expectEqual(@as(usize, 0), linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0, &fds));
    defer _ = linux.close(fds[0]);
    defer _ = linux.close(fds[1]);

    var ctrl = SaoController{ .sock_fd = fds[0] };
    // Avoid double-closing fds[0] on deinit by detaching at end.
    defer ctrl.sock_fd = -1;

    const show = "HELLO falcon-cobalt\nSHOW 19 root_herd_op warn 8f4a21c0 falcon-cobalt Shepherd service op: restart tailscaled\n";
    _ = linux.write(fds[1], show.ptr, show.len);
    try t.expect(ctrl.pollSocket(1000));
    try t.expectEqual(SaoState.prompting, ctrl.state);
    try t.expectEqualStrings("falcon-cobalt", ctrl.trustPhrase());
    try t.expectEqualStrings("root_herd_op", ctrl.prompt.action());

    // Render with Liquid Glass params emits a GlassCmd + rim
    var cmds: [64]dl.Cmd = undefined;
    var list = dl.DrawList.init(&cmds, 1280, 800, dl.Color.fromArgb(0xFF000000));
    ctrl.renderIntoDrawListEx(&list, null, .{}, 1.0);
    var glass_count: usize = 0;
    for (list.items()) |cmd| {
        if (cmd == .glass) glass_count += 1;
    }
    try t.expect(glass_count >= 1);

    // Physical Esc cancels and writes CANCEL 19 back to biogate
    try t.expect(ctrl.handlePhysicalKey(.escape, 1200));
    try t.expectEqual(SaoState.settling, ctrl.state);
    var buf: [64]u8 = undefined;
    const n = linux.read(fds[1], &buf, buf.len);
    try t.expectEqualStrings("CANCEL 19\n", buf[0..n]);

    // Settle timer completes after settle_duration_ms
    try t.expect(!ctrl.tick(1500));
    try t.expectEqual(SaoState.settling, ctrl.state);
    try t.expect(ctrl.tick(1200 + SaoController.settle_duration_ms));
    try t.expectEqual(SaoState.idle, ctrl.state);
}

test "SAO regression: back-to-back SHOW during settling never wedges settle timer" {
    const t = std.testing;
    var ctrl = SaoController{};

    // First prompt completes -> enters settling with deadline 1450.
    ctrl.handleLineAt("SHOW 1 root_herd_op warn 11111111 amber-cedar First prompt", 1000);
    try t.expectEqual(SaoState.prompting, ctrl.state);
    ctrl.handleLineAt("RESULT 1 OK touchid_sep", 1000);
    try t.expectEqual(SaoState.settling, ctrl.state);
    try t.expectEqual(@as(i64, 1000 + SaoController.settle_duration_ms), ctrl.settle_until_ms);

    // Second SHOW arrives 50ms later while still in settling (biogate transitions immediately to idle).
    // Previously this zeroed settle_until_ms while staying in .settling, freezing SAO forever.
    ctrl.handleLineAt("SHOW 2 ssh_sign normal 22222222 amber-cedar Second prompt", 1050);
    try t.expectEqual(SaoState.prompting, ctrl.state);
    try t.expectEqual(@as(u64, 2), ctrl.prompt.req_id);
    try t.expectEqualStrings("ssh_sign", ctrl.prompt.action());
    try t.expectEqual(@as(i64, 0), ctrl.settle_until_ms);

    // Second RESULT enters settling with a fresh monotonic deadline and cleanly returns to idle.
    ctrl.handleLineAt("RESULT 2 DENIED attestation_failed", 1100);
    try t.expectEqual(SaoState.settling, ctrl.state);
    try t.expect(!ctrl.last_ok);
    try t.expectEqual(@as(i64, 1100 + SaoController.settle_duration_ms), ctrl.settle_until_ms);
    try t.expect(!ctrl.tick(1500));
    try t.expect(ctrl.tick(1100 + SaoController.settle_duration_ms));
    try t.expectEqual(SaoState.idle, ctrl.state);

    // Zero/invalid settle deadline in settling must expire immediately rather than wedging.
    ctrl.state = .settling;
    ctrl.settle_until_ms = 0;
    try t.expect(ctrl.tick(2000));
    try t.expectEqual(SaoState.idle, ctrl.state);
}
