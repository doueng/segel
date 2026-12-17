//! greetd IPC client for `segel --greeter` (https://man.sr.ht/~kennylevinsen/greetd/).
//!
//! Wire framing: a u32 length in native byte order, then that many bytes of
//! JSON, in both directions on the unix socket named by $GREETD_SOCK. segel
//! sends one request and waits for its one response before the next
//! (segel.greeter keeps that rule); the socket is non-blocking and its fd is
//! on the Wayland event loop, so a slow PAM check (a wrong password waits
//! about 2 s) never stalls a frame.
//!
//! A response becomes one `Reply`: success, error (auth_error or error, with
//! a description) or auth_message (visible, secret, info or error, with its
//! text). A closed or broken socket is `lost`.
const std = @import("std");
const sys = @import("sys");
const posix = std.posix;

pub const Reply = struct {
    pub const Kind = enum(u8) { success, @"error", auth_message, lost };
    kind: Kind,
    /// error_type for an error, auth_message_type for an auth message.
    subtype: []const u8 = "",
    /// description for an error, auth_message for an auth message.
    text: []const u8 = "",
};

pub const Request = union(enum) {
    create_session: []const u8,
    /// null answers an info or error message, which has nothing to answer.
    post_auth_message_response: ?[]const u8,
    start_session: struct { cmd: []const []const u8, env: []const []const u8 },
    cancel_session,
};

pub const frame_max = 16 * 1024;

pub const Client = struct {
    fd: posix.fd_t = -1,
    buf: [frame_max + 4]u8 = undefined,
    len: usize = 0,

    pub fn connected(self: *const Client) bool {
        return self.fd >= 0;
    }

    pub fn connect(self: *Client, path: []const u8) !void {
        self.close();
        var addr: posix.sockaddr.un = .{ .family = posix.AF.UNIX, .path = @splat(0) };
        if (path.len >= addr.path.len) return error.NameTooLong;
        @memcpy(addr.path[0..path.len], path);
        const fd = try sys.socket(posix.AF.UNIX, posix.SOCK.STREAM | posix.SOCK.NONBLOCK | posix.SOCK.CLOEXEC, 0);
        errdefer sys.close(fd);
        try sys.connect(fd, @ptrCast(&addr), @sizeOf(posix.sockaddr.un));
        self.fd = fd;
        self.len = 0;
    }

    pub fn close(self: *Client) void {
        if (self.fd >= 0) sys.close(self.fd);
        self.fd = -1;
        std.crypto.secureZero(u8, self.buf[0..self.len]);
        self.len = 0;
    }

    /// Send one request whole. The frame, which may hold a password, is
    /// zeroed after it is written.
    pub fn send(self: *Client, req: Request) !void {
        if (self.fd < 0) return error.SocketNotConnected;
        var frame: [frame_max + 4]u8 = undefined;
        defer std.crypto.secureZero(u8, &frame);
        var w: std.Io.Writer = .fixed(frame[4..]);
        const opts: std.json.Stringify.Options = .{};
        switch (req) {
            .create_session => |user| try std.json.Stringify.value(.{ .type = "create_session", .username = user }, opts, &w),
            .post_auth_message_response => |resp| try std.json.Stringify.value(.{ .type = "post_auth_message_response", .response = resp }, opts, &w),
            .start_session => |s| try std.json.Stringify.value(.{ .type = "start_session", .cmd = s.cmd, .env = s.env }, opts, &w),
            .cancel_session => try std.json.Stringify.value(.{ .type = "cancel_session" }, opts, &w),
        }
        const n = w.end;
        std.mem.writeInt(u32, frame[0..4], @intCast(n), .native);
        // A local socket takes a frame this small at once; wait for room
        // rather than drop part of a request.
        var off: usize = 0;
        while (off < n + 4) {
            off += sys.send(self.fd, frame[off .. n + 4]) catch |e| switch (e) {
                error.WouldBlock => {
                    var pfd = [_]posix.pollfd{.{ .fd = self.fd, .events = posix.POLL.OUT, .revents = 0 }};
                    _ = posix.poll(&pfd, 100) catch {};
                    continue;
                },
                else => return e,
            };
        }
    }

    /// Read what has arrived and return the next whole reply, if any. Call
    /// until null. `scratch` holds the reply's strings until the next call.
    pub fn next(self: *Client, scratch: []u8) ?Reply {
        if (self.fd < 0) return null;
        if (self.frameLen()) |flen| {
            if (flen > frame_max) return self.lost();
        }
        if (!self.hasFrame()) {
            const n = posix.read(self.fd, self.buf[self.len..]) catch |e| switch (e) {
                error.WouldBlock => return null,
                else => return self.lost(),
            };
            if (n == 0) return self.lost();
            self.len += n;
        }
        const flen = self.frameLen() orelse return null;
        if (flen > frame_max) return self.lost();
        if (self.len < 4 + flen) return null;
        const reply = parse(self.buf[4 .. 4 + flen], scratch);
        std.mem.copyForwards(u8, self.buf[0 .. self.len - 4 - flen], self.buf[4 + flen .. self.len]);
        self.len -= 4 + flen;
        return reply;
    }

    fn hasFrame(self: *const Client) bool {
        const flen = self.frameLen() orelse return false;
        return self.len >= 4 + flen;
    }

    fn frameLen(self: *const Client) ?usize {
        if (self.len < 4) return null;
        return std.mem.readInt(u32, self.buf[0..4], .native);
    }

    fn lost(self: *Client) Reply {
        self.close();
        return .{ .kind = .lost };
    }
};

const Wire = struct {
    type: []const u8,
    error_type: ?[]const u8 = null,
    description: ?[]const u8 = null,
    auth_message_type: ?[]const u8 = null,
    auth_message: ?[]const u8 = null,
};

/// One response frame as a Reply; JSON segel cannot read is an error reply,
/// so the greeter shows it and starts over instead of waiting forever.
pub fn parse(json: []const u8, scratch: []u8) Reply {
    var fba = std.heap.FixedBufferAllocator.init(scratch);
    const w = std.json.parseFromSliceLeaky(Wire, fba.allocator(), json, .{ .ignore_unknown_fields = true }) catch
        return .{ .kind = .@"error", .subtype = "error", .text = "greetd sent a reply segel cannot read" };
    if (std.mem.eql(u8, w.type, "success")) return .{ .kind = .success };
    if (std.mem.eql(u8, w.type, "auth_message"))
        return .{ .kind = .auth_message, .subtype = w.auth_message_type orelse "", .text = w.auth_message orelse "" };
    return .{ .kind = .@"error", .subtype = w.error_type orelse "error", .text = w.description orelse "" };
}

test "greetd replies parse into their kind, subtype and text" {
    var scratch: [4096]u8 = undefined;
    try std.testing.expectEqual(Reply.Kind.success, parse("{\"type\":\"success\"}", &scratch).kind);
    const a = parse("{\"type\":\"auth_message\",\"auth_message_type\":\"secret\",\"auth_message\":\"Password: \"}", &scratch);
    try std.testing.expectEqual(Reply.Kind.auth_message, a.kind);
    try std.testing.expectEqualStrings("secret", a.subtype);
    try std.testing.expectEqualStrings("Password: ", a.text);
    const e = parse("{\"type\":\"error\",\"error_type\":\"auth_error\",\"description\":\"pam_authenticate: AUTH_ERR\"}", &scratch);
    try std.testing.expectEqual(Reply.Kind.@"error", e.kind);
    try std.testing.expectEqualStrings("auth_error", e.subtype);
    try std.testing.expectEqual(Reply.Kind.@"error", parse("not json", &scratch).kind);
}
