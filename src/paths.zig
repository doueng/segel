//! segel's system paths, all resolved here through virke's runtime_ctx:
//! $VIRKE_SANDBOX moves every one of them under a sandbox directory, so a test
//! or headless segel started with it cannot reach the running system's sockets.
const std = @import("std");
const runtime_ctx = @import("runtime_ctx");

/// Guix's system profile, relative to /run (for `run`).
pub const system_profile = "current-system/profile";
/// The system profile's TrueType fonts, relative to /run.
pub const system_fonts = system_profile ++ "/share/fonts/truetype";

/// `rel` under /run (or the sandbox's /run). An error, never a live path, when
/// $VIRKE_SANDBOX is not a usable directory name.
/// The result lives as long as the process, since callers keep it in configs
/// and clients; the environment does not change, so each call writes the same bytes.
pub fn run(comptime rel: []const u8) runtime_ctx.Error![:0]const u8 {
    const S = struct {
        // Names the instance: without a use of rel, all of them would share one buffer.
        const for_rel = rel;
        var buf: [std.posix.PATH_MAX]u8 = undefined;
    };
    return runtime_ctx.Ctx.fromEnv().pathZ(&S.buf, .run, S.for_rel);
}
