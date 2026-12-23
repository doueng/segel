//! Direct non-blocking client for roder (/run/roder.sock).
//! Migrated to Malm (src/hal/roder.malm -> roder_malm.zig).
const m = @import("roder_malm.zig");
const types = @import("types.zig");
const paths = @import("../paths.zig");

pub const RoderClient = m.RoderClient;

pub fn pathSlice(self: *const RoderClient) []const u8 {
    return self.sock_path_buf[0..self.sock_path_len];
}

/// The roder socket a segel in MODE talks to: RODER_SOCKET (ENV) when set, else
/// /run/roder.sock for the session compositor alone (auto mode with no outer
/// Wayland display, OUTER_WAYLAND). A headless, nested or sim segel, or an auto
/// one inside another compositor, is a test or a guest; with no socket it pushes nothing (an empty path
/// makes RoderClient a no-op). Defaulting it to /run/roder.sock let every test
/// segel push its own focus into the user's roder, which remaps keys per app:
/// a test's Kaj or Ghostty window made Cmd+W in the user's Chrome the
/// terminal's Ctrl+Shift+W, closing the window (T624).
pub fn socketPath(buf: []u8, mode: types.BackendMode, env: ?[]const u8, outer_wayland: bool) []const u8 {
    if (env) |path| return path;
    return switch (mode) {
        .auto => if (outer_wayland) "" else paths.run(buf, "roder.sock") catch "",
        .headless, .sim => "",
    };
}

test "socketPath: only the login session falls back to /run/roder.sock" {
    const std = @import("std");
    // Every mode x RODER_SOCKET set/unset x outer Wayland display or not.
    for ([_]types.BackendMode{ .auto, .headless, .sim }) |mode| {
        for ([_]?[]const u8{ null, "/tmp/x/roder.sock" }) |env| {
            for ([_]bool{ false, true }) |outer| {
                var got_buf: [std.posix.PATH_MAX]u8 = undefined;
                var want_buf: [std.posix.PATH_MAX]u8 = undefined;
                const got = socketPath(&got_buf, mode, env, outer);
                const want: []const u8 = if (env) |e| e else if (mode == .auto and !outer) try paths.run(&want_buf, "roder.sock") else "";
                try std.testing.expectEqualStrings(want, got);
            }
        }
    }
}
