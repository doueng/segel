//! The keysyms of an XKB keymap a client uploads as text (wtype and other
//! zwp_virtual_keyboard_v1 clients), read without libxkbcommon: each key's
//! first-level keysym, by keycode. A virtual keyboard's keycodes mean only
//! what its own keymap says (wtype numbers the characters it types from 1),
//! so segel's router and overlays, which read keysyms and text, need this to
//! see what was typed. Levels, types and includes are not interpreted.

const std = @import("std");

/// XKB keycodes 0-255 (evdev code + 8).
pub const Keysyms = [256]u32;

/// Named keysyms a typing client uses, as xkb_keysym_get_name spells them.
pub const named = [_]struct { []const u8, u32 }{
    .{ "space", 0x20 },         .{ "exclam", 0x21 },       .{ "quotedbl", 0x22 },    .{ "numbersign", 0x23 },
    .{ "dollar", 0x24 },        .{ "percent", 0x25 },      .{ "ampersand", 0x26 },   .{ "apostrophe", 0x27 },
    .{ "parenleft", 0x28 },     .{ "parenright", 0x29 },   .{ "asterisk", 0x2a },    .{ "plus", 0x2b },
    .{ "comma", 0x2c },         .{ "minus", 0x2d },        .{ "period", 0x2e },      .{ "slash", 0x2f },
    .{ "colon", 0x3a },         .{ "semicolon", 0x3b },    .{ "less", 0x3c },        .{ "equal", 0x3d },
    .{ "greater", 0x3e },       .{ "question", 0x3f },     .{ "at", 0x40 },          .{ "bracketleft", 0x5b },
    .{ "backslash", 0x5c },     .{ "bracketright", 0x5d }, .{ "asciicircum", 0x5e }, .{ "underscore", 0x5f },
    .{ "grave", 0x60 },         .{ "braceleft", 0x7b },    .{ "bar", 0x7c },         .{ "braceright", 0x7d },
    .{ "asciitilde", 0x7e },    .{ "BackSpace", 0xff08 },  .{ "Tab", 0xff09 },       .{ "Return", 0xff0d },
    .{ "Escape", 0xff1b },      .{ "Delete", 0xffff },     .{ "Home", 0xff50 },      .{ "Left", 0xff51 },
    .{ "Up", 0xff52 },          .{ "Right", 0xff53 },      .{ "Down", 0xff54 },      .{ "Page_Up", 0xff55 },
    .{ "Page_Down", 0xff56 },   .{ "End", 0xff57 },        .{ "Insert", 0xff63 },    .{ "KP_Enter", 0xff8d },
    .{ "Shift_L", 0xffe1 },     .{ "Shift_R", 0xffe2 },    .{ "Control_L", 0xffe3 }, .{ "Control_R", 0xffe4 },
    .{ "Caps_Lock", 0xffe5 },   .{ "Alt_L", 0xffe9 },      .{ "Alt_R", 0xffea },     .{ "Super_L", 0xffeb },
    .{ "Super_R", 0xffec },     .{ "adiaeresis", 0xe4 },   .{ "odiaeresis", 0xf6 },  .{ "aring", 0xe5 },
    .{ "Adiaeresis", 0xc4 },    .{ "Odiaeresis", 0xd6 },   .{ "Aring", 0xc5 },       .{ "eacute", 0xe9 },
};

/// The keysym NAME spells: a named one, a single printable ASCII character,
/// U<hex> for a Unicode one, 0x<hex> for a raw one; null for any other.
pub fn keysymOf(name: []const u8) ?u32 {
    for (named) |n| if (std.mem.eql(u8, n[0], name)) return n[1];
    if (name.len == 1 and name[0] > 0x20 and name[0] < 0x7f) return name[0];
    if (name.len > 1 and name[0] == 'U') {
        const cp = std.fmt.parseInt(u32, name[1..], 16) catch return null;
        if (cp > 0x10ffff) return null;
        // Latin-1 has its own keysyms; xkb names them U00xx only for clarity.
        return if ((cp >= 0x20 and cp < 0x7f) or (cp >= 0xa0 and cp <= 0xff)) cp else 0x1000000 + cp;
    }
    if (name.len > 2 and name[0] == '0' and name[1] == 'x') return std.fmt.parseInt(u32, name[2..], 16) catch null;
    return null;
}

/// The character KEYSYM types, 0 for none (an editing or modifier key).
pub fn codepointOf(keysym: u32) u32 {
    if ((keysym >= 0x20 and keysym < 0x7f) or (keysym >= 0xa0 and keysym <= 0xff)) return keysym;
    if (keysym >= 0x1000100 and keysym <= 0x110ffff) return keysym - 0x1000000;
    return 0;
}

/// The first-level keysym of each keycode TEXT's xkb_keycodes and
/// xkb_symbols sections give one (0 elsewhere).
pub fn parse(text: []const u8) Keysyms {
    var out: Keysyms = @splat(0);
    // <NAME> = code; in xkb_keycodes, then key <NAME> { [ sym, ... ] }; in xkb_symbols.
    var names: [256][8]u8 = undefined;
    var name_len: [256]u8 = @splat(0);
    const kc = section(text, "xkb_keycodes") orelse return out;
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, kc, i, '<')) |lt| {
        const gt = std.mem.indexOfScalarPos(u8, kc, lt, '>') orelse break;
        i = gt + 1;
        const name = kc[lt + 1 .. gt];
        const semi = std.mem.indexOfScalarPos(u8, kc, gt, ';') orelse break;
        const rest = std.mem.trim(u8, kc[gt + 1 .. semi], " \t\r\n");
        if (rest.len < 2 or rest[0] != '=' or name.len == 0 or name.len > 8) continue;
        const code = std.fmt.parseInt(u32, std.mem.trim(u8, rest[1..], " \t\r\n"), 10) catch continue;
        if (code >= 256) continue;
        @memcpy(names[code][0..name.len], name);
        name_len[code] = @intCast(name.len);
    }
    const sy = section(text, "xkb_symbols") orelse return out;
    i = 0;
    while (std.mem.indexOfPos(u8, sy, i, "key")) |k| {
        i = k + 3;
        const lt = std.mem.indexOfScalarPos(u8, sy, i, '<') orelse break;
        if (std.mem.trim(u8, sy[i..lt], " \t\r\n").len != 0) continue;
        const gt = std.mem.indexOfScalarPos(u8, sy, lt, '>') orelse break;
        const name = sy[lt + 1 .. gt];
        const open = std.mem.indexOfScalarPos(u8, sy, gt, '[') orelse break;
        const close = std.mem.indexOfScalarPos(u8, sy, open, ']') orelse break;
        i = close + 1;
        var syms = std.mem.tokenizeAny(u8, sy[open + 1 .. close], " \t\r\n,");
        const first = syms.next() orelse continue;
        const sym = keysymOf(first) orelse continue;
        for (0..256) |code| {
            if (name_len[code] == name.len and std.mem.eql(u8, names[code][0..name.len], name)) out[code] = sym;
        }
    }
    return out;
}

/// The body of the section TEXT opens with KEYWORD: from its { to the
/// matching }.
fn section(text: []const u8, keyword: []const u8) ?[]const u8 {
    const at = std.mem.indexOf(u8, text, keyword) orelse return null;
    const open = std.mem.indexOfScalarPos(u8, text, at, '{') orelse return null;
    var depth: usize = 0;
    for (text[open..], open..) |ch, j| switch (ch) {
        '{' => depth += 1,
        '}' => {
            depth -= 1;
            if (depth == 0) return text[open + 1 .. j];
        },
        else => {},
    };
    return null;
}
