//! Pure Zig + Malm non-blocking D-Bus org.freedesktop.Notifications server.
//! Zero libdbus-1 dependency: speaks D-Bus SASL EXTERNAL + binary wire protocol
//! directly over a non-blocking Unix domain socket, using Z3-verified framing
//! bounds from `dbus_wire.malm` (`dbus_wire_malm.zig`).
const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys");
const wire = @import("dbus_wire_malm.zig");

pub const Notification = struct {
    id: u32 = 0,
    app_buf: [64]u8 = @splat(0),
    app_len: usize = 0,
    summary_buf: [256]u8 = @splat(0),
    summary_len: usize = 0,
    body_buf: [512]u8 = @splat(0),
    body_len: usize = 0,
    urgency: u8 = 1, // 0=low, 1=normal, 2=critical
    timeout_ms: i32 = 5000,

    pub fn appSlice(self: *const Notification) []const u8 {
        return self.app_buf[0..self.app_len];
    }
    pub fn summarySlice(self: *const Notification) []const u8 {
        return self.summary_buf[0..self.summary_len];
    }
    pub fn bodySlice(self: *const Notification) []const u8 {
        return self.body_buf[0..self.body_len];
    }
};

pub const NotifCallback = *const fn (ctx: *anyopaque, notif: *const Notification) void;
pub const CloseNotifCallback = *const fn (ctx: *anyopaque, id: u32) void;

pub const BusState = enum { down, queued, owner };
const ProtoPhase = enum { disconnected, sasl_wait_ok, active };

const bus_name = "org.freedesktop.Notifications";
const retry_ms: i64 = 1000;

const HeaderInfo = struct {
    msg_type: u8 = 0,
    serial: u32 = 0,
    reply_serial: u32 = 0,
    interface: []const u8 = "",
    member: []const u8 = "",
    sender: []const u8 = "",
    signature: []const u8 = "",
};

pub const DbusNotifications = struct {
    connected: bool = false,
    fd: i32 = -1,
    phase: ProtoPhase = .disconnected,
    next_id: u32 = 1,
    next_serial: u32 = 1,
    req_name_serial: u32 = 0,
    state: BusState = .down,
    retry_at_ms: i64 = 0,

    rx_buf: [wire.dbus_max_msg_bytes]u8 = undefined,
    rx_len: usize = 0,
    tx_buf: [16384]u8 = undefined,
    tx_len: usize = 0,
    tx_off: usize = 0,

    /// Expose socket fd for epoll registration when connected.
    pub fn socketFd(self: *const DbusNotifications) i32 {
        return if (self.connected) self.fd else -1;
    }

    /// One non-blocking step: connect while down (at most once a second), advance
    /// SASL handshake, flush queued replies, and serve incoming D-Bus frames.
    pub fn tick(self: *DbusNotifications, now_ms: i64, ctx: *anyopaque, cb: NotifCallback, close_cb: CloseNotifCallback) void {
        if (!self.connected) {
            if (now_ms < self.retry_at_ms) return;
            self.retry_at_ms = now_ms + retry_ms;
            self.connect();
            if (!self.connected) return;
        }
        if (!self.flushTx()) {
            self.drop(now_ms, "write error");
            return;
        }
        if (!self.pumpRx()) {
            self.drop(now_ms, "disconnected");
            return;
        }
        if (self.phase == .sasl_wait_ok) {
            if (!self.stepSasl()) {
                self.drop(now_ms, "sasl auth rejected");
                return;
            }
            if (!self.flushTx()) {
                self.drop(now_ms, "write error");
                return;
            }
            // Also try immediate read in case Hello/RequestName reply arrived fast
            if (!self.pumpRx()) {
                self.drop(now_ms, "disconnected");
                return;
            }
        }
        if (self.phase == .active) {
            var guard: usize = 0;
            while (guard < 32) : (guard += 1) {
                if (self.rx_len < 16) break;
                const endian = self.rx_buf[0];
                const ver = self.rx_buf[3];
                const body_len = std.mem.readInt(u32, self.rx_buf[4..8], .little);
                const fields_len = std.mem.readInt(u32, self.rx_buf[12..16], .little);
                const fb = wire.frame_bounds(endian, ver, fields_len, body_len, self.rx_len);
                if (!fb.valid) {
                    self.drop(now_ms, "invalid dbus frame");
                    return;
                }
                if (!fb.complete) break;
                self.handleFrame(self.rx_buf[0..fb.total_len], fb.fields_end, fb.body_start, ctx, cb, close_cb);
                const rem = self.rx_len - fb.total_len;
                if (rem > 0) {
                    std.mem.copyForwards(u8, self.rx_buf[0..rem], self.rx_buf[fb.total_len..self.rx_len]);
                }
                self.rx_len = rem;
            }
            _ = self.flushTx();
        }
    }

    pub fn close(self: *DbusNotifications) void {
        if (self.connected and self.fd >= 0) {
            _ = linux.close(self.fd);
        }
        self.connected = false;
        self.fd = -1;
        self.phase = .disconnected;
        self.state = .down;
        self.rx_len = 0;
        self.tx_len = 0;
        self.tx_off = 0;
        self.next_serial = 1;
        self.req_name_serial = 0;
    }

    fn drop(self: *DbusNotifications, now_ms: i64, why: []const u8) void {
        self.close();
        self.retry_at_ms = now_ms + retry_ms;
        std.debug.print("segel: dbus: {s}; retrying every {d} ms\n", .{ why, retry_ms });
    }

    fn parseSessionAddress(addr_buf: *[108]u8) ?struct { len: usize, abstract: bool } {
        if (sys.getenv("DBUS_SESSION_BUS_ADDRESS")) |raw| {
            // Take first address before ';'
            const first = if (std.mem.indexOfScalar(u8, raw, ';')) |i| raw[0..i] else raw;
            if (std.mem.startsWith(u8, first, "unix:")) {
                var it = std.mem.splitScalar(u8, first["unix:".len..], ',');
                while (it.next()) |kv| {
                    if (std.mem.startsWith(u8, kv, "path=")) {
                        const p = kv["path=".len..];
                        const dec = unescapeBusPath(p, addr_buf) orelse return null;
                        return .{ .len = dec, .abstract = false };
                    } else if (std.mem.startsWith(u8, kv, "abstract=")) {
                        const p = kv["abstract=".len..];
                        addr_buf[0] = 0;
                        const dec = unescapeBusPath(p, addr_buf[1..]) orelse return null;
                        return .{ .len = dec + 1, .abstract = true };
                    }
                }
            }
            return null;
        }
        if (sys.getenv("XDG_RUNTIME_DIR")) |xdg| {
            const s = std.fmt.bufPrint(addr_buf, "{s}/bus", .{xdg}) catch return null;
            return .{ .len = s.len, .abstract = false };
        }
        return null;
    }

    fn unescapeBusPath(src: []const u8, dst: []u8) ?usize {
        var i: usize = 0;
        var o: usize = 0;
        while (i < src.len) {
            if (o >= dst.len) return null;
            if (src[i] == '%' and i + 2 < src.len) {
                const hi = hexVal(src[i + 1]) orelse return null;
                const lo = hexVal(src[i + 2]) orelse return null;
                dst[o] = (hi << 4) | lo;
                o += 1;
                i += 3;
            } else {
                dst[o] = src[i];
                o += 1;
                i += 1;
            }
        }
        return o;
    }

    fn hexVal(ch: u8) ?u8 {
        return switch (ch) {
            '0'...'9' => ch - '0',
            'a'...'f' => ch - 'a' + 10,
            'A'...'F' => ch - 'A' + 10,
            else => null,
        };
    }

    fn connect(self: *DbusNotifications) void {
        var addr: linux.sockaddr.un = .{ .family = linux.AF.UNIX, .path = @splat(0) };
        const parsed = parseSessionAddress(&addr.path) orelse return;
        const fd_rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0);
        if (@as(isize, @bitCast(fd_rc)) < 0) return;
        const fd: i32 = @intCast(fd_rc);

        const addr_len: linux.socklen_t = @intCast(@offsetOf(linux.sockaddr.un, "path") + parsed.len + @as(usize, if (parsed.abstract) 0 else 1));
        const rc = linux.connect(fd, @ptrCast(&addr), addr_len);
        const err = linux.errno(rc);
        if (err != .SUCCESS and err != .INPROGRESS and err != .AGAIN) {
            _ = linux.close(fd);
            return;
        }
        self.connected = true;
        self.fd = fd;
        self.phase = .sasl_wait_ok;
        self.rx_len = 0;
        self.tx_len = 0;
        self.tx_off = 0;
        self.next_serial = 1;

        // Send NUL credentials byte + AUTH EXTERNAL <hex(uid)>\r\n
        const uid = linux.getuid();
        var uid_dec_buf: [24]u8 = undefined;
        const uid_dec = std.fmt.bufPrint(&uid_dec_buf, "{d}", .{uid}) catch "0";
        var sasl_buf: [96]u8 = undefined;
        sasl_buf[0] = 0;
        const prefix = "AUTH EXTERNAL ";
        @memcpy(sasl_buf[1 .. 1 + prefix.len], prefix);
        var pos: usize = 1 + prefix.len;
        const hex = "0123456789abcdef";
        for (uid_dec) |ch| {
            sasl_buf[pos] = hex[ch >> 4];
            sasl_buf[pos + 1] = hex[ch & 0x0f];
            pos += 2;
        }
        sasl_buf[pos] = '\r';
        sasl_buf[pos + 1] = '\n';
        pos += 2;
        self.queueTx(sasl_buf[0..pos]);
    }

    fn queueTx(self: *DbusNotifications, bytes: []const u8) void {
        if (self.tx_off > 0 and self.tx_off == self.tx_len) {
            self.tx_off = 0;
            self.tx_len = 0;
        } else if (self.tx_off > 0 and self.tx_len + bytes.len > self.tx_buf.len) {
            const rem = self.tx_len - self.tx_off;
            std.mem.copyForwards(u8, self.tx_buf[0..rem], self.tx_buf[self.tx_off..self.tx_len]);
            self.tx_off = 0;
            self.tx_len = rem;
        }
        if (self.tx_len + bytes.len > self.tx_buf.len) return;
        @memcpy(self.tx_buf[self.tx_len .. self.tx_len + bytes.len], bytes);
        self.tx_len += bytes.len;
    }

    fn flushTx(self: *DbusNotifications) bool {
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

    fn pumpRx(self: *DbusNotifications) bool {
        while (self.rx_len < self.rx_buf.len) {
            const rc = linux.read(self.fd, self.rx_buf[self.rx_len..].ptr, self.rx_buf.len - self.rx_len);
            switch (linux.errno(rc)) {
                .SUCCESS => {
                    if (rc == 0) return false; // EOF
                    self.rx_len += rc;
                },
                .AGAIN => break,
                .INTR => continue,
                else => return false,
            }
        }
        return true;
    }

    fn stepSasl(self: *DbusNotifications) bool {
        const line_end = std.mem.indexOf(u8, self.rx_buf[0..self.rx_len], "\r\n") orelse return true;
        const line = self.rx_buf[0..line_end];
        if (!std.mem.startsWith(u8, line, "OK ")) return false;
        const consumed = line_end + 2;
        const rem = self.rx_len - consumed;
        if (rem > 0) std.mem.copyForwards(u8, self.rx_buf[0..rem], self.rx_buf[consumed..self.rx_len]);
        self.rx_len = rem;

        self.phase = .active;
        self.queueTx("BEGIN\r\n");
        self.sendHello();
        self.sendRequestName();
        return true;
    }

    fn allocSerial(self: *DbusNotifications) u32 {
        const s = self.next_serial;
        self.next_serial +%= 1;
        if (self.next_serial == 0) self.next_serial = 1;
        return s;
    }

    fn setState(self: *DbusNotifications, s: BusState) void {
        self.state = s;
        switch (s) {
            .owner => std.debug.print("segel: dbus: connected, owner of " ++ bus_name ++ "\n", .{}),
            .queued => std.debug.print("segel: dbus: connected, queued for " ++ bus_name ++ " (another daemon owns it)\n", .{}),
            .down => {},
        }
    }

    // --------------------------------------------------------- wire encoder

    const Writer = struct {
        buf: []u8,
        pos: usize = 0,

        fn pad(self: *Writer, align_to: usize) void {
            const target = if (align_to == 4) wire.align4(self.pos) else if (align_to == 8) wire.align8(self.pos) else self.pos;
            while (self.pos < target and self.pos < self.buf.len) : (self.pos += 1) {
                self.buf[self.pos] = 0;
            }
        }

        fn putU8(self: *Writer, v: u8) void {
            if (self.pos < self.buf.len) {
                self.buf[self.pos] = v;
                self.pos += 1;
            }
        }

        fn putU32(self: *Writer, v: u32) void {
            self.pad(4);
            if (self.pos + 4 <= self.buf.len) {
                std.mem.writeInt(u32, self.buf[self.pos..][0..4], v, .little);
                self.pos += 4;
            }
        }

        fn putString(self: *Writer, s: []const u8) void {
            self.putU32(@intCast(s.len));
            if (self.pos + s.len + 1 <= self.buf.len) {
                @memcpy(self.buf[self.pos .. self.pos + s.len], s);
                self.buf[self.pos + s.len] = 0;
                self.pos += s.len + 1;
            }
        }

        fn putSignature(self: *Writer, sig: []const u8) void {
            self.putU8(@intCast(sig.len));
            if (self.pos + sig.len + 1 <= self.buf.len) {
                @memcpy(self.buf[self.pos .. self.pos + sig.len], sig);
                self.buf[self.pos + sig.len] = 0;
                self.pos += sig.len + 1;
            }
        }

        fn putHdrString(self: *Writer, code: u8, sig_char: []const u8, val: []const u8) void {
            self.pad(8);
            self.putU8(code);
            self.putSignature(sig_char);
            if (std.mem.eql(u8, sig_char, "g")) {
                self.putSignature(val);
            } else {
                self.putString(val);
            }
        }

        fn putHdrU32(self: *Writer, code: u8, val: u32) void {
            self.pad(8);
            self.putU8(code);
            self.putSignature("u");
            self.putU32(val);
        }
    };

    fn sendMessage(
        self: *DbusNotifications,
        msg_type: u8,
        serial: u32,
        path: ?[]const u8,
        iface: ?[]const u8,
        member: ?[]const u8,
        dest: ?[]const u8,
        reply_serial: ?u32,
        sig: ?[]const u8,
        body: []const u8,
    ) void {
        var msg_buf: [2048]u8 = undefined;
        var w: Writer = .{ .buf = &msg_buf };
        w.putU8(wire.dbus_endian_le);
        w.putU8(msg_type);
        w.putU8(0); // flags
        w.putU8(wire.dbus_proto_ver);
        w.putU32(@intCast(body.len));
        w.putU32(serial);
        w.putU32(0); // placeholder for header fields array byte length
        const fields_start = w.pos;
        if (path) |p| w.putHdrString(wire.dbus_hdr_path, "o", p);
        if (iface) |i| w.putHdrString(wire.dbus_hdr_interface, "s", i);
        if (member) |m| w.putHdrString(wire.dbus_hdr_member, "s", m);
        if (dest) |d| w.putHdrString(wire.dbus_hdr_destination, "s", d);
        if (reply_serial) |rs| w.putHdrU32(wire.dbus_hdr_reply_serial, rs);
        if (sig) |sg| {
            if (sg.len > 0) w.putHdrString(wire.dbus_hdr_signature, "g", sg);
        }
        const fields_len: u32 = @intCast(w.pos - fields_start);
        std.mem.writeInt(u32, msg_buf[12..16], fields_len, .little);
        w.pad(8);
        if (w.pos + body.len <= msg_buf.len) {
            @memcpy(msg_buf[w.pos .. w.pos + body.len], body);
            w.pos += body.len;
            self.queueTx(msg_buf[0..w.pos]);
        }
    }

    fn sendHello(self: *DbusNotifications) void {
        const ser = self.allocSerial();
        self.sendMessage(
            wire.dbus_msg_method_call,
            ser,
            "/org/freedesktop/DBus",
            "org.freedesktop.DBus",
            "Hello",
            "org.freedesktop.DBus",
            null,
            null,
            &.{},
        );
    }

    fn sendRequestName(self: *DbusNotifications) void {
        var body_buf: [128]u8 = undefined;
        var bw: Writer = .{ .buf = &body_buf };
        bw.putString(bus_name);
        bw.putU32(2); // DBUS_NAME_FLAG_REPLACE_EXISTING
        const ser = self.allocSerial();
        self.req_name_serial = ser;
        self.sendMessage(
            wire.dbus_msg_method_call,
            ser,
            "/org/freedesktop/DBus",
            "org.freedesktop.DBus",
            "RequestName",
            "org.freedesktop.DBus",
            null,
            "su",
            body_buf[0..bw.pos],
        );
    }

    fn sendReply(self: *DbusNotifications, req: *const HeaderInfo, sig: ?[]const u8, body: []const u8) void {
        const ser = self.allocSerial();
        const dest: ?[]const u8 = if (req.sender.len > 0) req.sender else null;
        self.sendMessage(wire.dbus_msg_method_return, ser, null, null, null, dest, req.serial, sig, body);
    }

    // --------------------------------------------------------- wire decoder

    fn readU32(buf: []const u8, pos: *usize) ?u32 {
        const aligned = wire.align4(pos.*);
        if (aligned + 4 > buf.len) return null;
        const v = std.mem.readInt(u32, buf[aligned..][0..4], .little);
        pos.* = aligned + 4;
        return v;
    }

    fn readI32(buf: []const u8, pos: *usize) ?i32 {
        const u = readU32(buf, pos) orelse return null;
        return @bitCast(u);
    }

    fn readString(buf: []const u8, pos: *usize) ?[]const u8 {
        const slen = readU32(buf, pos) orelse return null;
        const end = wire.next_after_string(pos.*, buf.len, slen);
        if (end == 0) return null;
        const s = buf[pos.* .. pos.* + slen];
        pos.* = end;
        return s;
    }

    fn readSig(buf: []const u8, pos: *usize) ?[]const u8 {
        if (pos.* >= buf.len) return null;
        const slen: usize = buf[pos.*];
        pos.* += 1;
        if (pos.* + slen + 1 > buf.len) return null;
        const s = buf[pos.* .. pos.* + slen];
        pos.* += slen + 1;
        return s;
    }

    fn sigAlignment(ch: u8) usize {
        return switch (ch) {
            'y', 'g', 'v' => 1,
            'n', 'q' => 2,
            'b', 'i', 'u', 'h', 's', 'o', 'a' => 4,
            'x', 't', 'd', '(', '{' => 8,
            else => 1,
        };
    }

    fn skipOneType(sig: []const u8, si: *usize, buf: []const u8, pos: *usize, depth: u8) bool {
        if (depth > 8 or si.* >= sig.len) return false;
        const ch = sig[si.*];
        si.* += 1;
        switch (ch) {
            'y' => {
                if (pos.* + 1 > buf.len) return false;
                pos.* += 1;
                return true;
            },
            'n', 'q' => {
                const a = (pos.* + 1) & ~@as(usize, 1);
                if (a + 2 > buf.len) return false;
                pos.* = a + 2;
                return true;
            },
            'b', 'i', 'u', 'h' => {
                _ = readU32(buf, pos) orelse return false;
                return true;
            },
            'x', 't', 'd' => {
                const a = wire.align8(pos.*);
                if (a + 8 > buf.len) return false;
                pos.* = a + 8;
                return true;
            },
            's', 'o' => {
                _ = readString(buf, pos) orelse return false;
                return true;
            },
            'g' => {
                _ = readSig(buf, pos) orelse return false;
                return true;
            },
            'v' => {
                const inner = readSig(buf, pos) orelse return false;
                var ii: usize = 0;
                return skipOneType(inner, &ii, buf, pos, depth + 1);
            },
            'a' => {
                if (si.* >= sig.len) return false;
                const elem_align = sigAlignment(sig[si.*]);
                const arr_len = readU32(buf, pos) orelse return false;
                const aligned = if (elem_align == 8) wire.align8(pos.*) else if (elem_align == 4) wire.align4(pos.*) else pos.*;
                if (aligned + arr_len > buf.len) return false;
                pos.* = aligned + arr_len;
                // Advance si past the element complete type
                skipSigType(sig, si, 0);
                return true;
            },
            '(', '{' => {
                const close_ch: u8 = if (ch == '(') ')' else '}';
                pos.* = wire.align8(pos.*);
                while (si.* < sig.len and sig[si.*] != close_ch) {
                    if (!skipOneType(sig, si, buf, pos, depth + 1)) return false;
                }
                if (si.* >= sig.len or sig[si.*] != close_ch) return false;
                si.* += 1;
                return true;
            },
            else => return false,
        }
    }

    fn skipSigType(sig: []const u8, si: *usize, depth: u8) void {
        if (depth > 8 or si.* >= sig.len) return;
        const ch = sig[si.*];
        si.* += 1;
        switch (ch) {
            'a' => skipSigType(sig, si, depth + 1),
            '(', '{' => {
                const close_ch: u8 = if (ch == '(') ')' else '}';
                while (si.* < sig.len and sig[si.*] != close_ch) {
                    skipSigType(sig, si, depth + 1);
                }
                if (si.* < sig.len and sig[si.*] == close_ch) si.* += 1;
            },
            else => {},
        }
    }

    fn parseHeader(frame: []const u8, fields_end: usize) HeaderInfo {
        var hdr: HeaderInfo = .{
            .msg_type = frame[1],
            .serial = std.mem.readInt(u32, frame[8..12], .little),
        };
        var pos: usize = 16;
        while (pos < fields_end) {
            pos = wire.align8(pos);
            if (pos >= fields_end) break;
            const code = frame[pos];
            pos += 1;
            const sig = readSig(frame[0..fields_end], &pos) orelse break;
            switch (code) {
                wire.dbus_hdr_interface => hdr.interface = readString(frame[0..fields_end], &pos) orelse break,
                wire.dbus_hdr_member => hdr.member = readString(frame[0..fields_end], &pos) orelse break,
                wire.dbus_hdr_sender => hdr.sender = readString(frame[0..fields_end], &pos) orelse break,
                wire.dbus_hdr_signature => hdr.signature = readSig(frame[0..fields_end], &pos) orelse break,
                wire.dbus_hdr_reply_serial => hdr.reply_serial = readU32(frame[0..fields_end], &pos) orelse break,
                else => {
                    var si: usize = 0;
                    if (!skipOneType(sig, &si, frame[0..fields_end], &pos, 0)) break;
                },
            }
        }
        return hdr;
    }

    fn handleFrame(
        self: *DbusNotifications,
        frame: []const u8,
        fields_end: usize,
        body_start: usize,
        ctx: *anyopaque,
        cb: NotifCallback,
        close_cb: CloseNotifCallback,
    ) void {
        const hdr = parseHeader(frame, fields_end);
        const body = frame[body_start..];

        if (hdr.msg_type == wire.dbus_msg_method_return and hdr.reply_serial == self.req_name_serial and self.req_name_serial != 0) {
            var pos: usize = 0;
            if (readU32(body, &pos)) |ret| {
                self.setState(if (ret == 1 or ret == 4) .owner else .queued);
            }
            return;
        }

        if (hdr.msg_type == wire.dbus_msg_signal and std.mem.eql(u8, hdr.interface, "org.freedesktop.DBus")) {
            var pos: usize = 0;
            const name = readString(body, &pos) orelse return;
            if (!std.mem.eql(u8, name, bus_name)) return;
            if (std.mem.eql(u8, hdr.member, "NameAcquired") and self.state != .owner) {
                self.setState(.owner);
            } else if (std.mem.eql(u8, hdr.member, "NameLost") and self.state == .owner) {
                self.setState(.queued);
            }
            return;
        }

        if (hdr.msg_type != wire.dbus_msg_method_call) return;

        if (std.mem.eql(u8, hdr.interface, "org.freedesktop.DBus.Peer") and std.mem.eql(u8, hdr.member, "Ping")) {
            self.sendReply(&hdr, null, &.{});
            return;
        }

        if (self.state != .owner) return;
        if (!std.mem.eql(u8, hdr.interface, "org.freedesktop.Notifications")) return;

        if (std.mem.eql(u8, hdr.member, "GetCapabilities")) {
            var b: [128]u8 = undefined;
            var bw: Writer = .{ .buf = &b };
            bw.putU32(0); // array byte len placeholder
            const start = bw.pos;
            bw.putString("body");
            bw.putString("actions");
            bw.putString("persistence");
            std.mem.writeInt(u32, b[0..4], @intCast(bw.pos - start), .little);
            self.sendReply(&hdr, "as", b[0..bw.pos]);
            return;
        }

        if (std.mem.eql(u8, hdr.member, "GetServerInformation")) {
            var b: [128]u8 = undefined;
            var bw: Writer = .{ .buf = &b };
            bw.putString("segel");
            bw.putString("segel");
            bw.putString("0.1.0");
            bw.putString("1.2");
            self.sendReply(&hdr, "ssss", b[0..bw.pos]);
            return;
        }

        if (std.mem.eql(u8, hdr.member, "CloseNotification")) {
            var pos: usize = 0;
            const cid = readU32(body, &pos) orelse 0;
            self.sendReply(&hdr, null, &.{});
            if (cid != 0) close_cb(ctx, cid);
            return;
        }

        if (std.mem.eql(u8, hdr.member, "Notify")) {
            var pos: usize = 0;
            var notif = Notification{};
            const app = readString(body, &pos) orelse return;
            const app_n = @min(app.len, notif.app_buf.len);
            @memcpy(notif.app_buf[0..app_n], app[0..app_n]);
            notif.app_len = app_n;

            const replaces_id = readU32(body, &pos) orelse return;
            _ = readString(body, &pos) orelse return; // app_icon

            const sum = readString(body, &pos) orelse return;
            const sum_n = @min(sum.len, notif.summary_buf.len);
            @memcpy(notif.summary_buf[0..sum_n], sum[0..sum_n]);
            notif.summary_len = sum_n;

            const bdy = readString(body, &pos) orelse return;
            const bdy_n = @min(bdy.len, notif.body_buf.len);
            @memcpy(notif.body_buf[0..bdy_n], bdy[0..bdy_n]);
            notif.body_len = bdy_n;

            // actions: as
            const actions_len = readU32(body, &pos) orelse return;
            pos = wire.align4(pos);
            if (pos + actions_len > body.len) return;
            pos += actions_len;

            // hints: a{sv}
            const hints_len = readU32(body, &pos) orelse return;
            pos = wire.align8(pos);
            if (pos + hints_len > body.len) return;
            const hints_end = pos + hints_len;
            while (pos < hints_end) {
                pos = wire.align8(pos);
                if (pos >= hints_end) break;
                const key = readString(body[0..hints_end], &pos) orelse break;
                const vsig = readSig(body[0..hints_end], &pos) orelse break;
                if (std.mem.eql(u8, key, "urgency") and std.mem.eql(u8, vsig, "y") and pos < hints_end) {
                    notif.urgency = body[pos];
                    pos += 1;
                } else {
                    var si: usize = 0;
                    if (!skipOneType(vsig, &si, body[0..hints_end], &pos, 0)) break;
                }
            }
            pos = hints_end;

            if (readI32(body, &pos)) |timeout| {
                notif.timeout_ms = timeout;
            }

            const assigned_id = if (replaces_id != 0) replaces_id else blk: {
                const id = self.next_id;
                self.next_id +%= 1;
                if (self.next_id == 0) self.next_id = 1;
                break :blk id;
            };
            notif.id = assigned_id;

            var rbuf: [4]u8 = undefined;
            std.mem.writeInt(u32, &rbuf, assigned_id, .little);
            self.sendReply(&hdr, "u", &rbuf);

            cb(ctx, &notif);
        }
    }
};
