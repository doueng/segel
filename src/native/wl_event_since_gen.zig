//! Protocol XML on stdin to wl_event_since.zig on stdout; wl_event_since.sh runs it.
const std = @import("std");
const wl_scanner = @import("wl_scanner.zig");
const linux = std.os.linux;

pub fn main() !void {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var xml: std.ArrayList(u8) = .empty;
    var chunk: [65536]u8 = undefined;
    while (true) {
        const n = linux.read(0, &chunk, chunk.len);
        if (linux.errno(n) != .SUCCESS) return error.ReadFailed;
        if (n == 0) break;
        try xml.appendSlice(arena, chunk[0..n]);
    }
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena,
        \\//! Generated from the protocol XML by wl_event_since.sh; do not edit.
        \\//! Per interface, the version each event first appears in, by opcode.
        \\
    );
    const proto = try wl_scanner.parseProtocolXml(arena, xml.items);
    for (proto.interfaces) |ifc| {
        try out.appendSlice(arena, try std.fmt.allocPrint(arena, "pub const {s} = [_]u8{{", .{ifc.name}));
        for (ifc.events, 0..) |ev, i| {
            try out.appendSlice(arena, try std.fmt.allocPrint(arena, "{s}{d}", .{ if (i > 0) ", " else if (ifc.events.len > 1) " " else "", ev.since }));
        }
        try out.appendSlice(arena, if (ifc.events.len > 1) " };\n" else "};\n");
    }
    var off: usize = 0;
    while (off < out.items.len) {
        const n = linux.write(1, out.items[off..].ptr, out.items.len - off);
        if (linux.errno(n) != .SUCCESS) return error.WriteFailed;
        off += n;
    }
}
