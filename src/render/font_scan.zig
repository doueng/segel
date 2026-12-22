//! Font file loading and the deterministic font directory fallback scanner
//! (replaces fontconfig). Pure: no GL, so `zig build test` can run it against
//! the host's real font directories.
const std = @import("std");
const sys = @import("sys");
const ttf = @import("ttf.zig");
const tm = @import("ttf_math_malm.zig");
const paths = @import("../paths.zig");

pub fn loadFontFile(path: []const u8) ?*ttf.FontFace {
    const gpa = std.heap.page_allocator;
    const fd = sys.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0) catch return null;
    defer sys.close(fd);
    const st = sys.fstat(fd) catch return null;
    if (st.size <= 12 or st.size > tm.max_font_bytes) return null;
    const size: usize = @intCast(st.size);
    const buf = gpa.alloc(u8, size) catch return null;
    var off: usize = 0;
    while (off < size) {
        const n = sys.pread(fd, buf[off..], off) catch {
            gpa.free(buf);
            return null;
        };
        if (n == 0) break;
        off += n;
    }
    const parsed = ttf.FontFace.initFromBytes(buf[0..off], true) orelse {
        gpa.free(buf);
        return null;
    };
    const ptr = gpa.create(ttf.FontFace) catch {
        gpa.free(buf);
        return null;
    };
    ptr.* = parsed;
    return ptr;
}

pub fn destroy(f: *ttf.FontFace) void {
    const gpa = std.heap.page_allocator;
    f.deinit(gpa);
    gpa.destroy(f);
}

/// The directories `findFontInDirs` scans: `$GUIX_ENVIRONMENT/share/fonts`,
/// `$HOME/.guix-home/profile/share/fonts`, Guix's system profile, then `/usr/share/fonts`.
pub const Dirs = struct {
    bufs: [2][256]u8 = undefined,
    list: [5][]const u8 = undefined,
    len: usize = 0,

    pub fn fromEnv(self: *Dirs) []const []const u8 {
        self.len = 0;
        if (sys.getenv("GUIX_ENVIRONMENT")) |ge| {
            if (std.fmt.bufPrint(&self.bufs[0], "{s}/share/fonts", .{ge})) |s| {
                self.list[self.len] = s;
                self.len += 1;
            } else |_| {}
        }
        if (sys.getenv("HOME")) |home| {
            if (std.fmt.bufPrint(&self.bufs[1], "{s}/.guix-home/profile/share/fonts", .{home})) |s| {
                self.list[self.len] = s;
                self.len += 1;
            } else |_| {}
        }
        const defaults = [_]anyerror![]const u8{
            paths.run(paths.system_fonts),
            paths.run(paths.system_profile ++ "/share/fonts"),
            "/usr/share/fonts",
        };
        for (defaults) |d| {
            self.list[self.len] = d catch continue;
            self.len += 1;
        }
        return self.list[0..self.len];
    }
};

/// Deterministic directory scanner replacing fontconfig: finds either the
/// colour emoji face or any non-colour face whose `cmap` covers `need_cp`.
pub fn findFontInDirs(dirs: []const []const u8, need_cp: ?u21, want_color: bool) ?*ttf.FontFace {
    const gpa = std.heap.page_allocator;
    for (dirs) |dir_path| {
        var dir = std.Io.Dir.openDirAbsolute(sys.io(), dir_path, .{ .iterate = true }) catch continue;
        defer dir.close(sys.io());
        var walker = dir.walk(gpa) catch continue;
        defer walker.deinit();
        var checked: usize = 0;
        while (checked < 256) : (checked += 1) {
            const entry = (walker.next(sys.io()) catch break) orelse break;
            // Guix profiles hold fonts only as symlinks into /gnu/store; open follows them.
            if (entry.kind != .file and entry.kind != .sym_link) continue;
            if (!std.mem.endsWith(u8, entry.path, ".ttf") and !std.mem.endsWith(u8, entry.path, ".otf")) continue;
            if (want_color and std.mem.indexOf(u8, entry.path, "Emoji") == null and std.mem.indexOf(u8, entry.path, "emoji") == null) continue;
            var pbuf: [512]u8 = undefined;
            const full = std.fmt.bufPrint(&pbuf, "{s}/{s}", .{ dir_path, entry.path }) catch continue;
            const f = loadFontFile(full) orelse continue;
            const color_ok = if (want_color) f.is_color else !f.is_color;
            const cp_ok = if (need_cp) |cp| f.hasChar(cp) else true;
            if (color_ok and cp_ok) return f;
            destroy(f);
        }
    }
    return null;
}
