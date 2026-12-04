//! Lightweight non-blocking D-Bus org.freedesktop.Notifications server.
//! Replaces Dusk's Rust D-Bus notification daemon inside vela's main epoll loop.
const std = @import("std");
const c = @import("../c.zig").c;

pub const Notification = struct {
    id: u32 = 0,
    app_buf: [64]u8 = [_]u8{0} ** 64,
    app_len: usize = 0,
    summary_buf: [256]u8 = [_]u8{0} ** 256,
    summary_len: usize = 0,
    body_buf: [512]u8 = [_]u8{0} ** 512,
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

pub const DbusNotifications = struct {
    conn: ?*c.DBusConnection = null,
    next_id: u32 = 1,
    active: bool = false,

    pub fn start(self: *DbusNotifications) void {
        var err_buf: [64]u8 align(8) = std.mem.zeroes([64]u8);
        const err: *c.DBusError = @ptrCast(&err_buf);
        c.dbus_error_init(err);
        defer c.dbus_error_free(err);

        const conn = c.dbus_bus_get(c.DBUS_BUS_SESSION, err) orelse return;
        if (c.dbus_error_is_set(err) != 0) return;

        const ret = c.dbus_bus_request_name(
            conn,
            "org.freedesktop.Notifications",
            c.DBUS_NAME_FLAG_REPLACE_EXISTING,
            err,
        );
        if (c.dbus_error_is_set(err) != 0 or ret < 0) return;

        self.conn = conn;
        self.active = true;
    }

    pub fn stop(self: *DbusNotifications) void {
        if (self.conn) |conn| {
            c.dbus_connection_unref(conn);
            self.conn = null;
        }
        self.active = false;
    }

    pub fn poll(self: *DbusNotifications, ctx: *anyopaque, cb: NotifCallback, close_cb: CloseNotifCallback) void {
        const conn = self.conn orelse return;
        _ = c.dbus_connection_read_write(conn, 0);
        var guard: usize = 0;
        while (guard < 16) : (guard += 1) {
            const msg = c.dbus_connection_pop_message(conn) orelse break;
            defer c.dbus_message_unref(msg);
            self.handleMessage(conn, msg, ctx, cb, close_cb);
        }
    }

    fn handleMessage(
        self: *DbusNotifications,
        conn: *c.DBusConnection,
        msg: *c.DBusMessage,
        ctx: *anyopaque,
        cb: NotifCallback,
        close_cb: CloseNotifCallback,
    ) void {
        if (c.dbus_message_is_method_call(msg, "org.freedesktop.Notifications", "GetCapabilities") != 0) {
            const reply = c.dbus_message_new_method_return(msg) orelse return;
            defer c.dbus_message_unref(reply);
            var iter: c.DBusMessageIter = undefined;
            var arr: c.DBusMessageIter = undefined;
            c.dbus_message_iter_init_append(reply, &iter);
            _ = c.dbus_message_iter_open_container(&iter, c.DBUS_TYPE_ARRAY, "s", &arr);
            const caps = [_][*c]const u8{ "body", "actions", "persistence" };
            for (caps) |cap| {
                var p = cap;
                _ = c.dbus_message_iter_append_basic(&arr, c.DBUS_TYPE_STRING, @ptrCast(&p));
            }
            _ = c.dbus_message_iter_close_container(&iter, &arr);
            _ = c.dbus_connection_send(conn, reply, null);
            c.dbus_connection_flush(conn);
            return;
        }

        if (c.dbus_message_is_method_call(msg, "org.freedesktop.Notifications", "GetServerInformation") != 0) {
            const reply = c.dbus_message_new_method_return(msg) orelse return;
            defer c.dbus_message_unref(reply);
            var n1: [*c]const u8 = "vela";
            var n2: [*c]const u8 = "engstrand";
            var n3: [*c]const u8 = "0.1.0";
            var n4: [*c]const u8 = "1.2";
            _ = c.dbus_message_append_args(
                reply,
                c.DBUS_TYPE_STRING,
                &n1,
                c.DBUS_TYPE_STRING,
                &n2,
                c.DBUS_TYPE_STRING,
                &n3,
                c.DBUS_TYPE_STRING,
                &n4,
                c.DBUS_TYPE_INVALID,
            );
            _ = c.dbus_connection_send(conn, reply, null);
            c.dbus_connection_flush(conn);
            return;
        }

        if (c.dbus_message_is_method_call(msg, "org.freedesktop.Notifications", "CloseNotification") != 0) {
            var iter: c.DBusMessageIter = undefined;
            var cid: u32 = 0;
            if (c.dbus_message_iter_init(msg, &iter) != 0 and
                c.dbus_message_iter_get_arg_type(&iter) == c.DBUS_TYPE_UINT32)
            {
                c.dbus_message_iter_get_basic(&iter, @ptrCast(&cid));
            }
            if (c.dbus_message_new_method_return(msg)) |reply| {
                defer c.dbus_message_unref(reply);
                _ = c.dbus_connection_send(conn, reply, null);
                c.dbus_connection_flush(conn);
            }
            if (cid != 0) close_cb(ctx, cid);
            return;
        }

        if (c.dbus_message_is_method_call(msg, "org.freedesktop.Notifications", "Notify") != 0) {
            var iter: c.DBusMessageIter = undefined;
            if (c.dbus_message_iter_init(msg, &iter) == 0) return;

            var notif = Notification{};
            var app_p: [*c]const u8 = "";
            if (c.dbus_message_iter_get_arg_type(&iter) == c.DBUS_TYPE_STRING) {
                c.dbus_message_iter_get_basic(&iter, @ptrCast(&app_p));
                const s = std.mem.span(app_p);
                const n = @min(s.len, notif.app_buf.len);
                @memcpy(notif.app_buf[0..n], s[0..n]);
                notif.app_len = n;
            }
            _ = c.dbus_message_iter_next(&iter);

            var replaces_id: u32 = 0;
            if (c.dbus_message_iter_get_arg_type(&iter) == c.DBUS_TYPE_UINT32) {
                c.dbus_message_iter_get_basic(&iter, @ptrCast(&replaces_id));
            }
            _ = c.dbus_message_iter_next(&iter);
            // Skip app_icon
            _ = c.dbus_message_iter_next(&iter);

            var sum_p: [*c]const u8 = "";
            if (c.dbus_message_iter_get_arg_type(&iter) == c.DBUS_TYPE_STRING) {
                c.dbus_message_iter_get_basic(&iter, @ptrCast(&sum_p));
                const s = std.mem.span(sum_p);
                const n = @min(s.len, notif.summary_buf.len);
                @memcpy(notif.summary_buf[0..n], s[0..n]);
                notif.summary_len = n;
            }
            _ = c.dbus_message_iter_next(&iter);

            var body_p: [*c]const u8 = "";
            if (c.dbus_message_iter_get_arg_type(&iter) == c.DBUS_TYPE_STRING) {
                c.dbus_message_iter_get_basic(&iter, @ptrCast(&body_p));
                const s = std.mem.span(body_p);
                const n = @min(s.len, notif.body_buf.len);
                @memcpy(notif.body_buf[0..n], s[0..n]);
                notif.body_len = n;
            }
            _ = c.dbus_message_iter_next(&iter);
            // Skip actions array; inspect hints dict for urgency byte; then read timeout.
            _ = c.dbus_message_iter_next(&iter);
            if (c.dbus_message_iter_get_arg_type(&iter) == c.DBUS_TYPE_ARRAY) {
                var dict_iter: c.DBusMessageIter = undefined;
                c.dbus_message_iter_recurse(&iter, &dict_iter);
                while (c.dbus_message_iter_get_arg_type(&dict_iter) == c.DBUS_TYPE_DICT_ENTRY) {
                    var entry_iter: c.DBusMessageIter = undefined;
                    c.dbus_message_iter_recurse(&dict_iter, &entry_iter);
                    if (c.dbus_message_iter_get_arg_type(&entry_iter) == c.DBUS_TYPE_STRING) {
                        var key_p: [*c]const u8 = "";
                        c.dbus_message_iter_get_basic(&entry_iter, @ptrCast(&key_p));
                        if (std.mem.eql(u8, std.mem.span(key_p), "urgency") and
                            c.dbus_message_iter_next(&entry_iter) != 0 and
                            c.dbus_message_iter_get_arg_type(&entry_iter) == c.DBUS_TYPE_VARIANT)
                        {
                            var val_iter: c.DBusMessageIter = undefined;
                            c.dbus_message_iter_recurse(&entry_iter, &val_iter);
                            if (c.dbus_message_iter_get_arg_type(&val_iter) == c.DBUS_TYPE_BYTE) {
                                var urg: u8 = 1;
                                c.dbus_message_iter_get_basic(&val_iter, @ptrCast(&urg));
                                notif.urgency = urg;
                            }
                        }
                    }
                    if (c.dbus_message_iter_next(&dict_iter) == 0) break;
                }
            }
            _ = c.dbus_message_iter_next(&iter);
            if (c.dbus_message_iter_get_arg_type(&iter) == c.DBUS_TYPE_INT32) {
                c.dbus_message_iter_get_basic(&iter, @ptrCast(&notif.timeout_ms));
            }

            const assigned_id = if (replaces_id != 0) replaces_id else blk: {
                const id = self.next_id;
                self.next_id +%= 1;
                if (self.next_id == 0) self.next_id = 1;
                break :blk id;
            };
            notif.id = assigned_id;

            const reply = c.dbus_message_new_method_return(msg);
            if (reply) |r| {
                defer c.dbus_message_unref(r);
                var rid = assigned_id;
                _ = c.dbus_message_append_args(r, c.DBUS_TYPE_UINT32, &rid, c.DBUS_TYPE_INVALID);
                _ = c.dbus_connection_send(conn, r, null);
                c.dbus_connection_flush(conn);
            }

            cb(ctx, &notif);
        }
    }
};
