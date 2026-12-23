//! segel's system paths.
//!
//! Mutable runtime sockets under `/run` resolve through virke's `runtime_ctx`
//! into a caller-provided buffer so `$VIRKE_SANDBOX` isolates test and
//! headless runs from live daemons without global mutable state.
//!
//! Immutable Guix OS profile assets (`/run/current-system/profile/...`:
//! fonts, icons, binaries) remain unprefixed so `$VIRKE_SANDBOX` never breaks
//! font or cursor loading.
const std = @import("std");
const runtime_ctx = @import("runtime_ctx");

/// Immutable Guix system profile directories (never `$VIRKE_SANDBOX`-prefixed).
pub const system_profile: [:0]const u8 = "/run/current-system/profile";
pub const system_bin: [:0]const u8 = system_profile ++ "/bin";
pub const system_icons: [:0]const u8 = system_profile ++ "/share/icons";
pub const system_fonts: [:0]const u8 = system_profile ++ "/share/fonts";
pub const system_fonts_truetype: [:0]const u8 = system_profile ++ "/share/fonts/truetype";

/// Resolve runtime path `rel` under `/run` (or `$VIRKE_SANDBOX/run`) into
/// caller-owned `buf`. Returns an error, never a live path, when
/// `$VIRKE_SANDBOX` is not a usable directory name.
pub fn run(buf: []u8, rel: []const u8) runtime_ctx.Error![:0]const u8 {
    return runtime_ctx.Ctx.fromEnv().pathZ(buf, .run, rel);
}

test "paths: immutable Guix profile assets stay unprefixed while runtime sockets use caller buffer" {
    try std.testing.expectEqualStrings("/run/current-system/profile/share/fonts/truetype", system_fonts_truetype);
    try std.testing.expectEqualStrings("/run/current-system/profile/share/icons", system_icons);
    try std.testing.expectEqualStrings("/run/current-system/profile/bin", system_bin);
    var b1: [std.posix.PATH_MAX]u8 = undefined;
    var b2: [std.posix.PATH_MAX]u8 = undefined;
    const p1 = try run(&b1, "roder.sock");
    const p2 = try run(&b2, "biogate/sao.sock");
    try std.testing.expect(std.mem.endsWith(u8, p1, "/run/roder.sock"));
    try std.testing.expect(std.mem.endsWith(u8, p2, "/run/biogate/sao.sock"));
    try std.testing.expect(p1.ptr != p2.ptr);
}
