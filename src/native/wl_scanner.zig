//! Pure Zig Wayland XML Protocol Scanner & Code Generator.
//! Replaces `wayland-scanner`, `libwayland-server` marshaling, and `libffi`:
//! parses standard Wayland protocol XML (`wayland.xml`, `xdg-shell.xml`,
//! `wlr-layer-shell-unstable-v1.xml`, etc.) directly into typed interface,
//! request, event, and enum tables and emits zero-alloc Zig protocol bindings.
const std = @import("std");

pub const ArgType = enum {
    int,
    uint,
    fixed,
    string,
    object,
    new_id,
    array,
    fd,
};

pub const Arg = struct {
    name: []const u8,
    arg_type: ArgType,
    interface: ?[]const u8 = null,
    allow_null: bool = false,
};

pub const Message = struct {
    name: []const u8,
    opcode: u16,
    is_destructor: bool = false,
    /// The interface version it first appears in.
    since: u32 = 1,
    args: []const Arg = &.{},
};

pub const EnumEntry = struct {
    name: []const u8,
    value: []const u8,
};

pub const EnumDef = struct {
    name: []const u8,
    bitfield: bool = false,
    entries: []const EnumEntry = &.{},
};

pub const Interface = struct {
    name: []const u8,
    version: u32,
    requests: []const Message = &.{},
    events: []const Message = &.{},
    enums: []const EnumDef = &.{},
};

pub const Protocol = struct {
    name: []const u8 = "",
    interfaces: []const Interface = &.{},
};

fn findAttr(tag_body: []const u8, key: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < tag_body.len) {
        while (i < tag_body.len and (tag_body[i] == ' ' or tag_body[i] == '\t' or tag_body[i] == '\n' or tag_body[i] == '\r')) : (i += 1) {}
        if (i >= tag_body.len) break;
        const k_start = i;
        while (i < tag_body.len and tag_body[i] != '=' and tag_body[i] != ' ' and tag_body[i] != '/' and tag_body[i] != '>') : (i += 1) {}
        const k = tag_body[k_start..i];
        while (i < tag_body.len and (tag_body[i] == ' ' or tag_body[i] == '=')) : (i += 1) {}
        if (i < tag_body.len and (tag_body[i] == '"' or tag_body[i] == '\'')) {
            const q = tag_body[i];
            i += 1;
            const v_start = i;
            while (i < tag_body.len and tag_body[i] != q) : (i += 1) {}
            const v = tag_body[v_start..i];
            if (i < tag_body.len) i += 1;
            if (std.mem.eql(u8, k, key)) return v;
        }
    }
    return null;
}

fn parseArgType(s: []const u8) ArgType {
    if (std.mem.eql(u8, s, "int")) return .int;
    if (std.mem.eql(u8, s, "uint")) return .uint;
    if (std.mem.eql(u8, s, "fixed")) return .fixed;
    if (std.mem.eql(u8, s, "string")) return .string;
    if (std.mem.eql(u8, s, "object")) return .object;
    if (std.mem.eql(u8, s, "new_id")) return .new_id;
    if (std.mem.eql(u8, s, "array")) return .array;
    return .fd;
}

/// Parse a Wayland protocol XML document into a `Protocol` tree (arena-allocated).
pub fn parseProtocolXml(arena: std.mem.Allocator, xml: []const u8) !Protocol {
    var proto: Protocol = .{};
    var interfaces: std.ArrayList(Interface) = .empty;
    var cur_iface: ?Interface = null;
    var cur_reqs: std.ArrayList(Message) = .empty;
    var cur_evts: std.ArrayList(Message) = .empty;
    var cur_enums: std.ArrayList(EnumDef) = .empty;

    var cur_msg: ?Message = null;
    var cur_msg_is_event = false;
    var cur_args: std.ArrayList(Arg) = .empty;
    var cur_enum: ?EnumDef = null;
    var cur_entries: std.ArrayList(EnumEntry) = .empty;

    var pos: usize = 0;
    while (pos < xml.len) {
        const lt = std.mem.indexOfScalarPos(u8, xml, pos, '<') orelse break;
        if (lt + 4 <= xml.len and std.mem.eql(u8, xml[lt .. lt + 4], "<!--")) {
            const end_c = std.mem.indexOfPos(u8, xml, lt + 4, "-->") orelse break;
            pos = end_c + 3;
            continue;
        }
        const gt = std.mem.indexOfScalarPos(u8, xml, lt + 1, '>') orelse break;
        pos = gt + 1;
        const inner = std.mem.trim(u8, xml[lt + 1 .. gt], " \t\r\n");
        if (inner.len == 0 or inner[0] == '?' or inner[0] == '!') continue;

        const is_close = (inner[0] == '/');
        const self_close = (inner[inner.len - 1] == '/');
        const body = if (is_close) inner[1..] else if (self_close) inner[0 .. inner.len - 1] else inner;

        var sp: usize = 0;
        while (sp < body.len and body[sp] != ' ' and body[sp] != '\t' and body[sp] != '\n' and body[sp] != '\r') : (sp += 1) {}
        const tag = body[0..sp];
        const attrs = if (sp < body.len) body[sp..] else "";

        if (!is_close) {
            if (std.mem.eql(u8, tag, "protocol")) {
                proto.name = findAttr(attrs, "name") orelse "";
            } else if (std.mem.eql(u8, tag, "interface")) {
                const name = findAttr(attrs, "name") orelse "";
                const ver_s = findAttr(attrs, "version") orelse "1";
                const ver = std.fmt.parseInt(u32, ver_s, 10) catch 1;
                cur_iface = .{ .name = name, .version = ver };
                cur_reqs = .empty;
                cur_evts = .empty;
                cur_enums = .empty;
            } else if (std.mem.eql(u8, tag, "request") or std.mem.eql(u8, tag, "event")) {
                const is_evt = std.mem.eql(u8, tag, "event");
                const name = findAttr(attrs, "name") orelse "";
                const kind = findAttr(attrs, "type") orelse "";
                const opcode: u16 = @intCast(if (is_evt) cur_evts.items.len else cur_reqs.items.len);
                const msg: Message = .{
                    .name = name,
                    .opcode = opcode,
                    .is_destructor = std.mem.eql(u8, kind, "destructor"),
                    .since = if (findAttr(attrs, "since")) |s| try std.fmt.parseInt(u32, s, 10) else 1,
                };
                if (self_close) {
                    if (is_evt) try cur_evts.append(arena, msg) else try cur_reqs.append(arena, msg);
                } else {
                    cur_msg = msg;
                    cur_msg_is_event = is_evt;
                    cur_args = .empty;
                }
            } else if (std.mem.eql(u8, tag, "arg")) {
                if (cur_msg != null) {
                    const name = findAttr(attrs, "name") orelse "";
                    const ty = parseArgType(findAttr(attrs, "type") orelse "uint");
                    const iface = findAttr(attrs, "interface");
                    const allow_null = std.mem.eql(u8, findAttr(attrs, "allow-null") orelse "false", "true");
                    try cur_args.append(arena, .{ .name = name, .arg_type = ty, .interface = iface, .allow_null = allow_null });
                }
            } else if (std.mem.eql(u8, tag, "enum")) {
                const name = findAttr(attrs, "name") orelse "";
                const bf = std.mem.eql(u8, findAttr(attrs, "bitfield") orelse "false", "true");
                if (!self_close) {
                    cur_enum = .{ .name = name, .bitfield = bf };
                    cur_entries = .empty;
                }
            } else if (std.mem.eql(u8, tag, "entry")) {
                if (cur_enum != null) {
                    const name = findAttr(attrs, "name") orelse "";
                    const val = findAttr(attrs, "value") orelse "0";
                    try cur_entries.append(arena, .{ .name = name, .value = val });
                }
            }
        } else {
            if (std.mem.eql(u8, tag, "request") or std.mem.eql(u8, tag, "event")) {
                if (cur_msg) |*m| {
                    m.args = try cur_args.toOwnedSlice(arena);
                    if (cur_msg_is_event) try cur_evts.append(arena, m.*) else try cur_reqs.append(arena, m.*);
                    cur_msg = null;
                }
            } else if (std.mem.eql(u8, tag, "enum")) {
                if (cur_enum) |*e| {
                    e.entries = try cur_entries.toOwnedSlice(arena);
                    try cur_enums.append(arena, e.*);
                    cur_enum = null;
                }
            } else if (std.mem.eql(u8, tag, "interface")) {
                if (cur_iface) |*ifc| {
                    ifc.requests = try cur_reqs.toOwnedSlice(arena);
                    ifc.events = try cur_evts.toOwnedSlice(arena);
                    ifc.enums = try cur_enums.toOwnedSlice(arena);
                    try interfaces.append(arena, ifc.*);
                    cur_iface = null;
                }
            }
        }
    }
    proto.interfaces = try interfaces.toOwnedSlice(arena);
    return proto;
}

fn argZigType(arg: Arg) []const u8 {
    return switch (arg.arg_type) {
        .int => "i32",
        .uint => "u32",
        .fixed => "i32",
        .string => if (arg.allow_null) "?[]const u8" else "[]const u8",
        .object => "u32",
        .new_id => "u32",
        .array => "[]const u8",
        .fd => "i32",
    };
}

fn hasDuplicateEnumValues(entries: []const EnumEntry) bool {
    for (entries, 0..) |a, i| {
        const av = std.fmt.parseInt(i64, a.value, 0) catch continue;
        for (entries[i + 1 ..]) |b| {
            const bv = std.fmt.parseInt(i64, b.value, 0) catch continue;
            if (av == bv) return true;
        }
    }
    return false;
}

fn appendMsgArgStructs(gpa: std.mem.Allocator, out: *std.ArrayList(u8), container_name: []const u8, msgs: []const Message) !void {
    const open_s = try std.fmt.allocPrint(gpa, "    pub const {s} = struct {{\n", .{container_name});
    defer gpa.free(open_s);
    try out.appendSlice(gpa, open_s);
    for (msgs) |m| {
        const mhdr = try std.fmt.allocPrint(gpa, "        pub const @\"{s}\" = struct {{\n", .{m.name});
        defer gpa.free(mhdr);
        try out.appendSlice(gpa, mhdr);
        for (m.args) |arg| {
            const field = try std.fmt.allocPrint(gpa, "            @\"{s}\": {s},\n", .{ arg.name, argZigType(arg) });
            defer gpa.free(field);
            try out.appendSlice(gpa, field);
        }
        try out.appendSlice(gpa, "        };\n");
    }
    try out.appendSlice(gpa, "    };\n");
}

/// Emit a zero-dependency Zig protocol module (opcodes, enums, and typed
/// RequestArgs/EventArgs structs) from `proto`.
pub fn emitZigProtocol(gpa: std.mem.Allocator, proto: Protocol) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "//! Generated by segel native wl_scanner (zero wayland-scanner / libffi).\n");
    for (proto.interfaces) |ifc| {
        const hdr = try std.fmt.allocPrint(gpa, "pub const {s} = struct {{\n    pub const name = \"{s}\";\n    pub const version: u32 = {d};\n", .{ ifc.name, ifc.name, ifc.version });
        defer gpa.free(hdr);
        try out.appendSlice(gpa, hdr);
        try out.appendSlice(gpa, "    pub const Request = enum(u16) {\n");
        for (ifc.requests) |req| {
            const line = try std.fmt.allocPrint(gpa, "        @\"{s}\" = {d},\n", .{ req.name, req.opcode });
            defer gpa.free(line);
            try out.appendSlice(gpa, line);
        }
        try out.appendSlice(gpa, "    };\n    pub const Event = enum(u16) {\n");
        for (ifc.events) |ev| {
            const line = try std.fmt.allocPrint(gpa, "        @\"{s}\" = {d},\n", .{ ev.name, ev.opcode });
            defer gpa.free(line);
            try out.appendSlice(gpa, line);
        }
        try out.appendSlice(gpa, "    };\n");

        try appendMsgArgStructs(gpa, &out, "RequestArgs", ifc.requests);
        try appendMsgArgStructs(gpa, &out, "EventArgs", ifc.events);

        try out.appendSlice(gpa, "    pub const Enums = struct {\n");
        for (ifc.enums) |en| {
            const emit_struct = en.bitfield or hasDuplicateEnumValues(en.entries);
            if (emit_struct) {
                const ehdr = try std.fmt.allocPrint(gpa, "        pub const @\"{s}\" = struct {{\n", .{en.name});
                defer gpa.free(ehdr);
                try out.appendSlice(gpa, ehdr);
                for (en.entries) |ent| {
                    const line = try std.fmt.allocPrint(gpa, "            pub const @\"{s}\": u32 = {s};\n", .{ ent.name, ent.value });
                    defer gpa.free(line);
                    try out.appendSlice(gpa, line);
                }
                try out.appendSlice(gpa, "        };\n");
            } else {
                const ehdr = try std.fmt.allocPrint(gpa, "        pub const @\"{s}\" = enum(u32) {{\n", .{en.name});
                defer gpa.free(ehdr);
                try out.appendSlice(gpa, ehdr);
                for (en.entries) |ent| {
                    const line = try std.fmt.allocPrint(gpa, "            @\"{s}\" = {s},\n", .{ ent.name, ent.value });
                    defer gpa.free(line);
                    try out.appendSlice(gpa, line);
                }
                try out.appendSlice(gpa, "            _,\n        };\n");
            }
        }
        try out.appendSlice(gpa, "    };\n};\n");
    }
    return out.toOwnedSlice(gpa);
}
