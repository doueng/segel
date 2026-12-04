//! Unix domain control socket ($XDG_RUNTIME_DIR/vela.sock) for `vela ctl`,
//! live EDN/Clojure evaluation, and streaming event subscriptions.
//!
//! Wire framing: newline-delimited UTF-8 EDN/Clojure forms.
//!   - Request:  `(vela/windows)\n`  or  `{:op :subscribe}\n`
//!   - Response: `<printed EDN result>\n`
const std = @import("std");
const posix = std.posix;
const limits = @import("../limits.zig");

pub const Client = struct {
    fd: posix.fd_t = -1,
    subscriber: bool = false,
    half_closed: bool = false,
    pending_replies: u32 = 0,
    buf: [65536]u8 = undefined,
    len: usize = 0,
};

pub const IpcServer = struct {
    listen_fd: posix.fd_t = -1,
    path_buf: [256]u8 = [_]u8{0} ** 256,
    path_len: usize = 0,
    clients: [limits.ipc_clients_max]Client = [_]Client{.{}} ** limits.ipc_clients_max,

    pub fn start(self: *IpcServer, path: []const u8) !void {
        const n = @min(path.len, self.path_buf.len - 1);
        @memcpy(self.path_buf[0..n], path[0..n]);
        self.path_buf[n] = 0;
        self.path_len = n;

        // Remove stale socket file if present.
        posix.unlink(self.path_buf[0..n]) catch {};

        const fd = try posix.socket(posix.AF.UNIX, posix.SOCK.STREAM | posix.SOCK.NONBLOCK | posix.SOCK.CLOEXEC, 0);
        errdefer posix.close(fd);

        var addr: posix.sockaddr.un = .{ .family = posix.AF.UNIX, .path = [_]u8{0} ** 108 };
        if (n >= addr.path.len) return error.PathTooLong;
        @memcpy(addr.path[0..n], path[0..n]);

        try posix.bind(fd, @ptrCast(&addr), @sizeOf(posix.sockaddr.un));
        try posix.listen(fd, 16);
        self.listen_fd = fd;
    }

    pub fn stop(self: *IpcServer) void {
        for (&self.clients) |*cl| {
            if (cl.fd >= 0) {
                posix.close(cl.fd);
                cl.fd = -1;
            }
        }
        if (self.listen_fd >= 0) {
            posix.close(self.listen_fd);
            self.listen_fd = -1;
        }
        if (self.path_len > 0) {
            posix.unlink(self.path_buf[0..self.path_len]) catch {};
        }
    }

    pub fn pathSlice(self: *const IpcServer) []const u8 {
        return self.path_buf[0..self.path_len];
    }

    pub fn acceptPending(self: *IpcServer) void {
        if (self.listen_fd < 0) return;
        var guard: usize = 0;
        while (guard < limits.ipc_clients_max) : (guard += 1) {
            const cfd = posix.accept(self.listen_fd, null, null, posix.SOCK.NONBLOCK | posix.SOCK.CLOEXEC) catch break;
            var placed = false;
            for (&self.clients) |*cl| {
                if (cl.fd < 0) {
                    cl.* = .{ .fd = cfd, .subscriber = false, .len = 0 };
                    placed = true;
                    break;
                }
            }
            if (!placed) posix.close(cfd);
        }
    }

    /// Broadcast an EDN event line to every subscribed IPC client.
    pub fn broadcastEvent(self: *IpcServer, edn_line: []const u8) void {
        for (&self.clients) |*cl| {
            if (cl.fd < 0 or !cl.subscriber) continue;
            _ = writeAllNonBlocking(cl.fd, edn_line) catch {
                posix.close(cl.fd);
                cl.fd = -1;
                cl.subscriber = false;
            };
        }
    }

    /// Poll all connected clients and invoke `handler(client_idx, line)` for each
    /// complete newline-terminated command.
    pub fn drainClients(
        self: *IpcServer,
        ctx: anytype,
        comptime handler: fn (@TypeOf(ctx), usize, []const u8) void,
    ) void {
        for (&self.clients, 0..) |*cl, idx| {
            if (cl.fd < 0 or cl.half_closed) continue;
            while (true) {
                if (cl.len >= cl.buf.len) {
                    // Oversized message: drop client cleanly.
                    posix.close(cl.fd);
                    cl.fd = -1;
                    break;
                }
                const n = posix.read(cl.fd, cl.buf[cl.len..]) catch |e| switch (e) {
                    error.WouldBlock => break,
                    else => {
                        posix.close(cl.fd);
                        cl.fd = -1;
                        break;
                    },
                };
                if (n == 0) {
                    // Client half-closed write end (e.g. `vela ctl` waiting for reply).
                    if (cl.len > 0) {
                        cl.pending_replies += 1;
                        handler(ctx, idx, std.mem.trim(u8, cl.buf[0..cl.len], " \r\n\t"));
                        cl.len = 0;
                    }
                    cl.half_closed = true;
                    if (cl.pending_replies == 0 and !cl.subscriber) {
                        posix.close(cl.fd);
                        cl.fd = -1;
                        cl.half_closed = false;
                    }
                    break;
                }
                cl.len += n;
                while (std.mem.indexOfScalar(u8, cl.buf[0..cl.len], '\n')) |nl| {
                    const line = std.mem.trim(u8, cl.buf[0..nl], " \r\t");
                    if (line.len > 0) {
                        if (std.mem.eql(u8, line, ":subscribe")) {
                            cl.subscriber = true;
                            _ = writeAllNonBlocking(cl.fd, ":subscribed\n") catch {};
                        } else {
                            cl.pending_replies += 1;
                            handler(ctx, idx, line);
                        }
                    }
                    const rest = cl.len - (nl + 1);
                    if (rest > 0) {
                        std.mem.copyForwards(u8, cl.buf[0..rest], cl.buf[nl + 1 .. cl.len]);
                    }
                    cl.len = rest;
                }
            }
        }
    }

    pub fn reply(self: *IpcServer, client_idx: usize, payload: []const u8) void {
        if (client_idx >= limits.ipc_clients_max) return;
        const cl = &self.clients[client_idx];
        if (cl.fd < 0) return;
        _ = writeAllNonBlocking(cl.fd, payload) catch {};
        if (payload.len == 0 or payload[payload.len - 1] != '\n') {
            _ = writeAllNonBlocking(cl.fd, "\n") catch {};
        }
        if (cl.pending_replies > 0) cl.pending_replies -= 1;
        if (cl.half_closed and cl.pending_replies == 0 and !cl.subscriber) {
            posix.close(cl.fd);
            cl.fd = -1;
            cl.half_closed = false;
        }
    }
};

fn writeAllNonBlocking(fd: posix.fd_t, data: []const u8) !void {
    var off: usize = 0;
    var retries: usize = 0;
    while (off < data.len and retries < 64) {
        const n = posix.write(fd, data[off..]) catch |e| switch (e) {
            error.WouldBlock => {
                retries += 1;
                continue;
            },
            else => return e,
        };
        off += n;
    }
}

/// Synchronous `vela ctl` client: sends `expr` to `sock_path` and writes reply to stdout.
pub fn runCtlClient(sock_path: []const u8, expr: []const u8) !void {
    const fd = try posix.socket(posix.AF.UNIX, posix.SOCK.STREAM | posix.SOCK.CLOEXEC, 0);
    defer posix.close(fd);

    var addr: posix.sockaddr.un = .{ .family = posix.AF.UNIX, .path = [_]u8{0} ** 108 };
    if (sock_path.len >= addr.path.len) return error.PathTooLong;
    @memcpy(addr.path[0..sock_path.len], sock_path);
    try posix.connect(fd, @ptrCast(&addr), @sizeOf(posix.sockaddr.un));

    _ = try posix.write(fd, expr);
    _ = try posix.write(fd, "\n");
    try posix.shutdown(fd, .send);

    var buf: [4096]u8 = undefined;
    while (true) {
        const n = try posix.read(fd, &buf);
        if (n == 0) break;
        _ = try posix.write(posix.STDOUT_FILENO, buf[0..n]);
    }
}
