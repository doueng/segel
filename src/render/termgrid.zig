//! Compositor-direct lock-free shared-memory terminal cell-grid protocol (SGTG v1).
//!
//! brygga-panes writes the visible terminal cell grid into a double-buffered
//! shared-memory file (`$XDG_RUNTIME_DIR/segel-grid-<WAYLAND_DISPLAY>/slot-<slot>.shm`).
//! segel maps it read-only and renders the terminal directly on the Apple M1 AGX GPU
//! via batched SDF-clipped shaders, eliminating 16+ MB dma-buf allocations and CPU
//! glyph blitting while enabling 0ms instant tab & workspace resumes.
const std = @import("std");
const sys = @import("sys");

pub const MAGIC: u32 = 0x53475447; // "SGTG"
pub const VERSION: u32 = 1;
pub const MAX_CELLS: usize = 32768;

pub const FLAG_READY: u32 = 1 << 0;
pub const FLAG_HAS_IMAGES: u32 = 1 << 1;
pub const FLAG_CURSOR_VIS: u32 = 1 << 2;
pub const FLAG_FOCUSED: u32 = 1 << 3;
pub const FLAG_OPAQUE: u32 = 1 << 4;

pub const ATTR_BOLD: u32 = 1 << 0;
pub const ATTR_ITALIC: u32 = 1 << 1;
pub const ATTR_WIDE: u32 = 1 << 2;
pub const ATTR_SPACER: u32 = 1 << 3;
pub const ATTR_BG_CUSTOM: u32 = 1 << 4;
pub const ATTR_STRIKETHROUGH: u32 = 1 << 5;
pub const ATTR_OVERLINE: u32 = 1 << 6;
pub const ATTR_UNDERLINE_SHIFT: u5 = 8;
pub const ATTR_UNDERLINE_MASK: u32 = 7 << 8;

pub const CURSOR_BLOCK: u8 = 0;
pub const CURSOR_BAR: u8 = 1;
pub const CURSOR_UNDERLINE: u8 = 2;
pub const CURSOR_BLOCK_HOLLOW: u8 = 3;

pub const TermCell = extern struct {
    cp: u32 = 0,
    fg_rgba: u32 = 0,
    bg_rgba: u32 = 0,
    attrs: u32 = 0,
};

pub const TermGridHeader = extern struct {
    magic: u32 = 0,
    version: u32 = 0,
    active_buf: u32 = 0,
    flags: u32 = 0,
    gen: u64 = 0,
    cols: u16 = 0,
    rows: u16 = 0,
    cell_w: u16 = 0,
    cell_h: u16 = 0,
    pad_x: u16 = 0,
    pad_y: u16 = 0,
    font_px: u16 = 0,
    asc: u16 = 0,
    ul_pos: u16 = 0,
    ul_th: u16 = 0,
    st_pos: u16 = 0,
    st_th: u16 = 0,
    cursor_x: i16 = -1,
    cursor_y: i16 = -1,
    cursor_style: u8 = 0,
    _pad0: [3]u8 = .{ 0, 0, 0 },
    bg_rgba: u32 = 0,
    fg_rgba: u32 = 0,
    cursor_rgba: u32 = 0,
    cursor_text_rgba: u32 = 0,
    pw: u32 = 0,
    ph: u32 = 0,
    buf_cols: [2]u16 = .{ 0, 0 },
    buf_rows: [2]u16 = .{ 0, 0 },
    buf_flags: [2]u32 = .{ 0, 0 },
    buf_cursor_x: [2]i16 = .{ -1, -1 },
    buf_cursor_y: [2]i16 = .{ -1, -1 },
    buf_cursor_style: [2]u8 = .{ 0, 0 },
    _pad1: [22]u8 = @splat(0),
};

pub const TermGridShm = extern struct {
    hdr: TermGridHeader,
    buf: [2][MAX_CELLS]TermCell,
};

comptime {
    if (@sizeOf(TermCell) != 16) @compileError("TermCell ABI must be 16 bytes");
    if (@sizeOf(TermGridHeader) != 128) @compileError("TermGridHeader ABI must be 128 bytes");
    if (@offsetOf(TermGridShm, "buf") != 128) @compileError("TermGridShm.buf offset must be 128");
}

pub const Snapshot = struct {
    hdr: TermGridHeader,
    buf_idx: u1,
    cols: u16,
    rows: u16,
    flags: u32,
    cursor_x: i16,
    cursor_y: i16,
    cursor_style: u8,
    cells: []const TermCell,

    pub fn isReady(self: Snapshot) bool {
        return (self.flags & FLAG_READY) != 0 and
            (self.flags & FLAG_HAS_IMAGES) == 0 and
            self.cols > 0 and self.rows > 0 and
            self.hdr.cell_w > 0 and self.hdr.cell_h > 0 and
            self.hdr.font_px > 0;
    }

    pub fn isOpaque(self: Snapshot) bool {
        return (self.flags & FLAG_OPAQUE) != 0;
    }

    pub fn isFocused(self: Snapshot) bool {
        return (self.flags & FLAG_FOCUSED) != 0;
    }

    pub fn cursorVisible(self: Snapshot) bool {
        return (self.flags & FLAG_CURSOR_VIS) != 0 and self.cursor_x >= 0 and self.cursor_y >= 0;
    }
};

/// Wait-free, tear-free snapshot read of a mapped SGTG v1 shared-memory grid.
pub fn readSnapshot(shm: *const TermGridShm) ?Snapshot {
    const magic = @atomicLoad(u32, &shm.hdr.magic, .acquire);
    const version = @atomicLoad(u32, &shm.hdr.version, .acquire);
    if (magic != MAGIC or version != VERSION) return null;

    const gen0 = @atomicLoad(u64, &shm.hdr.gen, .acquire);
    if (gen0 == 0) return null;
    const raw_idx = @atomicLoad(u32, &shm.hdr.active_buf, .acquire);
    const idx: u1 = @intCast(raw_idx & 1);
    const hdr = shm.hdr;
    const cols = hdr.buf_cols[idx];
    const rows = hdr.buf_rows[idx];
    const flags = hdr.buf_flags[idx];
    const count = @as(usize, cols) * @as(usize, rows);
    if (count == 0 or count > MAX_CELLS) return null;
    return .{
        .hdr = hdr,
        .buf_idx = idx,
        .cols = cols,
        .rows = rows,
        .flags = flags,
        .cursor_x = hdr.buf_cursor_x[idx],
        .cursor_y = hdr.buf_cursor_y[idx],
        .cursor_style = hdr.buf_cursor_style[idx],
        .cells = shm.buf[idx][0..count],
    };
}

/// Coalesced horizontal run of adjacent cells sharing the same non-default background.
pub const BgRun = struct {
    x0: u16,
    x1: u16, // exclusive
    rgba: u32,
};

/// Emit coalesced horizontal background runs for one terminal row into `out`.
pub fn coalesceRowBg(row_cells: []const TermCell, out: []BgRun) usize {
    var n: usize = 0;
    var x: usize = 0;
    while (x < row_cells.len) {
        const cell = row_cells[x];
        if ((cell.attrs & ATTR_BG_CUSTOM) == 0) {
            x += 1;
            continue;
        }
        const rgba = cell.bg_rgba;
        const start: u16 = @intCast(x);
        x += 1;
        while (x < row_cells.len and
            (row_cells[x].attrs & ATTR_BG_CUSTOM) != 0 and
            row_cells[x].bg_rgba == rgba) : (x += 1)
        {}
        if (n < out.len) {
            out[n] = .{ .x0 = start, .x1 = @intCast(x), .rgba = rgba };
            n += 1;
        }
    }
    return n;
}

/// Unpack 0xRRGGBBAA into linear float4 [r, g, b, a].
pub inline fn unpackRgba(rgba: u32) [4]f32 {
    return .{
        @as(f32, @floatFromInt((rgba >> 24) & 0xFF)) / 255.0,
        @as(f32, @floatFromInt((rgba >> 16) & 0xFF)) / 255.0,
        @as(f32, @floatFromInt((rgba >> 8) & 0xFF)) / 255.0,
        @as(f32, @floatFromInt(rgba & 0xFF)) / 255.0,
    };
}

/// Extract `<slot>` from a `"brygga-slot <slot>"` tag or title.
pub fn parseSlotName(tag: []const u8) ?[]const u8 {
    const prefix = "brygga-slot ";
    if (!std.mem.startsWith(u8, tag, prefix)) return null;
    const rest = tag[prefix.len..];
    if (rest.len == 0 or rest.len > 63) return null;
    for (rest) |ch| {
        if (ch == '/' or ch == 0 or ch == ' ' or ch == '\t') return null;
    }
    return rest;
}

/// Fixed-capacity pool of read-only mapped SGTG v1 shared-memory grids.
/// Zero heap allocations after init (passes zig build check-allocations).
pub const POOL_MAX: usize = 32;

pub const GridEntry = struct {
    win_id: u32 = 0,
    active: bool = false,
    slot_buf: [64]u8 = @splat(0),
    slot_len: u8 = 0,
    mapping: ?[]align(std.heap.page_size_min) const u8 = null,
    last_gen: u64 = 0,

    pub fn shm(self: *const GridEntry) ?*const TermGridShm {
        const m = self.mapping orelse return null;
        if (m.len < @sizeOf(TermGridShm)) return null;
        return @ptrCast(@alignCast(m.ptr));
    }
};

pub const TermGridPool = struct {
    entries: [POOL_MAX]GridEntry = @splat(.{}),
    display_buf: [128]u8 = @splat(0),
    display_len: usize = 0,
    enabled: bool = true,

    pub fn init(self: *TermGridPool, wayland_display: []const u8) void {
        self.entries = @splat(.{});
        const env_off = sys.getenv("SEGEL_GRID");
        self.enabled = !(env_off != null and std.mem.eql(u8, env_off.?, "0"));
        const n = @min(wayland_display.len, self.display_buf.len);
        for (0..n) |i| {
            self.display_buf[i] = if (wayland_display[i] == '/') '_' else wayland_display[i];
        }
        self.display_len = n;
    }

    pub fn deinit(self: *TermGridPool) void {
        for (&self.entries) |*e| {
            self.unmapEntry(e);
        }
    }

    fn unmapEntry(_: *TermGridPool, e: *GridEntry) void {
        if (e.mapping) |m| {
            _ = std.c.munmap(@constCast(@ptrCast(m.ptr)), m.len);
            e.mapping = null;
        }
        e.active = false;
        e.win_id = 0;
        e.slot_len = 0;
        e.last_gen = 0;
    }

    pub fn remove(self: *TermGridPool, win_id: u32) void {
        for (&self.entries) |*e| {
            if (e.active and e.win_id == win_id) {
                self.unmapEntry(e);
                return;
            }
        }
    }

    /// Register or update `win_id` with a `"brygga-slot <slot>"` tag/title and
    /// attempt to map its shm grid file if present.
    pub fn bindTag(self: *TermGridPool, win_id: u32, tag: []const u8) void {
        if (!self.enabled or win_id == 0) return;
        const slot = parseSlotName(tag) orelse return;
        var target: ?*GridEntry = null;
        for (&self.entries) |*e| {
            if (e.active and e.win_id == win_id) {
                target = e;
                break;
            }
        }
        if (target == null) {
            for (&self.entries) |*e| {
                if (!e.active) {
                    target = e;
                    break;
                }
            }
        }
        const entry = target orelse return;
        if (entry.active and entry.slot_len == slot.len and std.mem.eql(u8, entry.slot_buf[0..entry.slot_len], slot)) {
            if (entry.mapping == null) self.tryMap(entry);
            return;
        }
        if (entry.mapping != null) {
            _ = std.c.munmap(@constCast(@ptrCast(entry.mapping.?.ptr)), entry.mapping.?.len);
            entry.mapping = null;
        }
        entry.active = true;
        entry.win_id = win_id;
        @memcpy(entry.slot_buf[0..slot.len], slot);
        entry.slot_len = @intCast(slot.len);
        entry.last_gen = 0;
        self.tryMap(entry);
    }

    fn tryMap(self: *TermGridPool, entry: *GridEntry) void {
        if (self.display_len == 0 or entry.slot_len == 0) return;
        const rt = sys.getenv("XDG_RUNTIME_DIR") orelse "/tmp";
        var path_buf: [512]u8 = undefined;
        const s = std.fmt.bufPrint(path_buf[0 .. path_buf.len - 1], "{s}/segel-grid-{s}/slot-{s}.shm", .{
            rt,
            self.display_buf[0..self.display_len],
            entry.slot_buf[0..entry.slot_len],
        }) catch return;
        path_buf[s.len] = 0;
        const path: [:0]const u8 = path_buf[0..s.len :0];
        const fd = std.c.open(path.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
        if (fd < 0) return;
        defer _ = std.c.close(fd);
        const end_off = std.c.lseek(fd, 0, std.c.SEEK.END);
        if (end_off < @as(std.c.off_t, @intCast(@sizeOf(TermGridShm)))) return;
        const raw = std.c.mmap(
            null,
            @sizeOf(TermGridShm),
            .{ .READ = true },
            .{ .TYPE = .SHARED },
            fd,
            0,
        );
        if (raw == std.c.MAP_FAILED) return;
        const aligned: [*]align(std.heap.page_size_min) const u8 = @ptrCast(@alignCast(raw));
        entry.mapping = aligned[0..@sizeOf(TermGridShm)];
    }

    /// Look up a ready, image-free SGTG snapshot for `win_id`.
    /// Lazily opens the shm file if brygga-panes created it after the tag arrived.
    pub fn snapshotFor(self: *TermGridPool, win_id: u32) ?Snapshot {
        if (!self.enabled or win_id == 0) return null;
        for (&self.entries) |*e| {
            if (!e.active or e.win_id != win_id) continue;
            if (e.mapping == null) self.tryMap(e);
            const s = e.shm() orelse return null;
            const snap = readSnapshot(s) orelse return null;
            if (!snap.isReady()) return null;
            return snap;
        }
        return null;
    }

    /// Returns true if `win_id` has a new grid generation since last checked
    /// (updating `last_gen`). Used on surface commits to trigger redraw damage.
    pub fn checkUpdated(self: *TermGridPool, win_id: u32) bool {
        if (!self.enabled or win_id == 0) return false;
        for (&self.entries) |*e| {
            if (!e.active or e.win_id != win_id) continue;
            if (e.mapping == null) self.tryMap(e);
            const s = e.shm() orelse return false;
            const g = @atomicLoad(u64, &s.hdr.gen, .acquire);
            if (g != 0 and g != e.last_gen) {
                e.last_gen = g;
                return true;
            }
            return false;
        }
        return false;
    }

    pub fn hasReadyGrid(self: *TermGridPool, win_id: u32) bool {
        return self.snapshotFor(win_id) != null;
    }

    /// True if `win_id` was tagged as a brygga-panes terminal slot (regardless of
    /// whether SGTG rendering is active or dmabuf fallback is in use).
    pub fn isKnownSlot(self: *const TermGridPool, win_id: u32) bool {
        if (win_id == 0) return false;
        for (self.entries) |e| {
            if (e.active and e.win_id == win_id) return true;
        }
        return false;
    }
};
