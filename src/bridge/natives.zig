//! segel.core: Zig natives exposed to the embedded snabb Clojure runtime.
//!
//! Follows Tern's bridge discipline (editor/src/natives.zig):
//!   - Every Wayland window, output, binding, or click target crosses the
//!     boundary as an integer handle, never a raw C pointer.
//!   - The compositor instance is one static global so snabb's GC scans its
//!     writable segment without extra root registration.
//!   - Zero Clojure callbacks execute inside protocol handlers; step! returns
//!     queued events as a Clojure vector of maps cleanly on the main fiber.
const std = @import("std");
const sys = @import("sys");
const snabb = @import("snabb");
const api = snabb.api;
const Value = api.value.Value;
const E = api.err.Error;

const limits = @import("../limits.zig");
const paths = @import("../paths.zig");
const comp_mod = @import("../hal/native_adapter.zig");
const hal = @import("../hal/types.zig");
const touchpad_mod = @import("../input/touchpad.zig");
const evdev_mod = @import("../input/evdev.zig");
const router_mod = @import("../input/router.zig");
const scene_mod = @import("../render/scene.zig");
const ui_mod = @import("../render/ui.zig");
const annotations_mod = @import("../render/annotations.zig");
const db_mod = @import("db.zig");
const greetd_mod = @import("greetd.zig");
const codecs = @import("codecs_malm.zig");
const hotswap = @import("../hotswap.zig");

var comp_bytes: [@sizeOf(comp_mod.Compositor)]u8 align(@alignOf(comp_mod.Compositor)) = @splat(0);
pub const comp: *comp_mod.Compositor = @ptrCast(&comp_bytes);

fn fail(comptime fmt: []const u8, args: anytype) E {
    return api.err.throwf(.IllegalArgumentException, fmt, args);
}

fn arity(args: []Value, n: usize, name: []const u8) E!void {
    if (args.len != n) {
        return api.err.throwf(.ArityException, "Wrong number of args ({d}) passed to: segel.core/{s}", .{ args.len, name });
    }
}

fn asInt(v: Value, name: []const u8) E!i64 {
    if (v.isFix()) return v.fix();
    if (v.is(.double)) return @intFromFloat(v.as(api.value.Double).v);
    return fail("segel.core/{s}: expected integer", .{name});
}

fn asFloat(v: Value, name: []const u8) E!f32 {
    if (v.isFix()) return @floatFromInt(v.fix());
    if (v.is(.double)) return @floatCast(v.as(api.value.Double).v);
    return fail("segel.core/{s}: expected number", .{name});
}

fn asBool(v: Value) bool {
    return v != .nil and v != .false;
}

fn kwBytes(v: Value) []const u8 {
    return api.str.bytesOf(v.as(api.value.Keyword).sym.name);
}

fn asBytes(v: Value, name: []const u8) E![]const u8 {
    if (v.is(.string)) return api.str.bytesOf(v);
    if (v.is(.keyword)) return kwBytes(v);
    return fail("segel.core/{s}: expected string or keyword", .{name});
}

fn mapGet(m: Value, key_name: []const u8) E!Value {
    if (m == .nil or !api.coll.isMap(m)) return .nil;
    const k = try api.ns.kw(key_name);
    return api.coll.mapGet(m, k, .nil);
}

fn strV(s: []const u8) E!Value {
    return api.str.fromBytes(s);
}

fn dblV(x: f64) E!Value {
    const d = try api.heap.alloc(api.value.Double, 0);
    d.v = x;
    return Value.fromObj(d);
}

fn kwV(s: []const u8) E!Value {
    return api.ns.kw(s);
}

fn eventToMap(ev: *const comp_mod.Event) E!Value {
    const kind_name: []const u8 = codecs.eventKindName(ev.kind);
    if (ev.kind == .ipc_eval and comp.ipc_queued > 0) comp.ipc_queued -= 1;
    const text_slice: []const u8 = if (ev.kind == .ipc_eval and ev.a > 0 and ev.a <= comp_mod.ipc_payload_slots) blk: {
        const slot = &comp.ipc_payloads[ev.a - 1];
        const s = slot.buf[0..slot.len];
        slot.used = false;
        break :blk s;
    } else ev.textSlice();
    return api.coll.mapFromKvs(&.{
        try kwV("kind"),  try kwV(kind_name),
        try kwV("id"),    Value.makeFix(@intCast(ev.id)),
        try kwV("a"),     Value.makeFix(@intCast(ev.a)),
        try kwV("b"),     Value.makeFix(@intCast(ev.b)),
        try kwV("text"),  try strV(text_slice),
        try kwV("extra"), try strV(ev.extraSlice()),
    }, false);
}

// ------------------------------- native functions -------------------------------

fn stepF(args: []Value) E!Value {
    try arity(args, 1, "step!");
    const ms: i32 = @intCast(std.math.clamp(try asInt(args[0], "step!"), 0, 1000));
    comp.step(ms);

    // At most step_events_max per step; the rest stay queued for the next.
    var out: [limits.step_events_max]Value = undefined;
    var n: usize = 0;
    while (comp.events.pop()) |ev| {
        out[n] = try eventToMap(&ev);
        n += 1;
        if (n >= out.len) break;
    }
    return api.coll.vectorFrom(out[0..n]);
}

fn runningF(args: []Value) E!Value {
    try arity(args, 0, "running?");
    return if (comp.running) .true else .false;
}

fn quitF(args: []Value) E!Value {
    try arity(args, 0, "quit!");
    comp.running = false;
    return .nil;
}

fn socketNameF(args: []Value) E!Value {
    try arity(args, 0, "socket-name");
    return strV(comp.socketName());
}

fn ipcPathF(args: []Value) E!Value {
    try arity(args, 0, "ipc-path");
    return strV(comp.ipc.pathSlice());
}

fn outputSizeF(args: []Value) E!Value {
    try arity(args, 0, "output-size");
    var lw: i32 = limits.m1_logical_width;
    var lh: i32 = limits.m1_logical_height;
    var sc: f32 = limits.m1_scale;
    // The primary output's: the panel, or the monitor when the lid is closed.
    if (comp.primaryOutput()) |o| {
        sc = o.scale;
        lw, lh = o.logical();
    }
    return api.coll.vectorFrom(&.{
        Value.makeFix(lw),
        Value.makeFix(lh),
        try dblV(sc),
    });
}

/// (layer-reserved): [top right bottom left], what layer surfaces' exclusive
/// zones keep from the layout, logical px.
fn layerReservedF(args: []Value) E!Value {
    try arity(args, 0, "layer-reserved");
    const r = comp.layerReserved();
    return api.coll.vectorFrom(&.{ Value.makeFix(r[0]), Value.makeFix(r[1]), Value.makeFix(r[2]), Value.makeFix(r[3]) });
}

/// (outputs): [{:name :enabled :internal :primary :w :h :scale} ...].
fn outputsF(args: []Value) E!Value {
    try arity(args, 0, "outputs");
    var items: [limits.outputs_max]Value = undefined;
    var n: usize = 0;
    var infos: [limits.outputs_max]hal.OutputInfo = undefined;
    for (comp.outputInfos(&infos)) |o| {
        items[n] = try api.coll.mapFromKvs(&.{
            try kwV("name"),     try strV(o.name),
            try kwV("enabled"),  if (o.enabled) Value.true else Value.false,
            try kwV("internal"), if (o.internal) Value.true else Value.false,
            try kwV("primary"),  if (o.primary) Value.true else Value.false,
            try kwV("w"),        Value.makeFix(o.w),
            try kwV("h"),        Value.makeFix(o.h),
            try kwV("scale"),    try dblV(o.scale),
        }, false);
        n += 1;
    }
    return api.coll.vectorFrom(items[0..n]);
}

/// (set-lid! closed?): what the lid switch does, for tests and scripts.
fn setLidF(args: []Value) E!Value {
    try arity(args, 1, "set-lid!");
    comp.setLid(asBool(args[0]));
    return .nil;
}

/// (render-now!) draws a frame now; (render-now! :full) repaints all of it,
/// as the GPU budget's full-frame measure does.
fn renderNowF(args: []Value) E!Value {
    if (args.len > 1) try arity(args, 1, "render-now!");
    if (args.len == 1 and asBool(args[0])) comp.scene.markFullDamage();
    return if (comp.renderNow()) .true else .false;
}

/// Plug in a headless output of W x H pixels, as a monitor that appears (the
/// Bombadil harness tests hotplug with it). False outside --headless.
fn addHeadlessOutputF(args: []Value) E!Value {
    try arity(args, 2, "add-headless-output!");
    const w: c_uint = @intCast(std.math.clamp(try asInt(args[0], "add-headless-output!"), 1, 8192));
    const h: c_uint = @intCast(std.math.clamp(try asInt(args[1], "add-headless-output!"), 1, 8192));
    return if (comp.addHeadlessOutput(w, h)) .true else .false;
}

/// (gesture! kind phase fingers dx dy scale rotation): a touchpad gesture as if
/// libinput had sent it (kind :swipe, :pinch or :hold; phase :begin, :update,
/// :end or :cancel). Update takes dx, dy, scale and rotation, the others ignore
/// what they lack. True when it went out to the seat's gesture path.
fn gestureF(args: []Value) E!Value {
    try arity(args, 7, "gesture!");
    const kind = std.meta.stringToEnum(comp_mod.Compositor.GestureKind, try asBytes(args[0], "gesture!")) orelse
        return fail("segel.core/gesture!: kind is :swipe, :pinch or :hold", .{});
    const phase = std.meta.stringToEnum(comp_mod.Compositor.GesturePhase, try asBytes(args[1], "gesture!")) orelse
        return fail("segel.core/gesture!: phase is :begin, :update, :end or :cancel", .{});
    const fingers: u32 = @intCast(std.math.clamp(try asInt(args[2], "gesture!"), 1, 5));
    const ok = comp.injectGesture(kind, phase, fingers, try asFloat(args[3], "gesture!"), try asFloat(args[4], "gesture!"), try asFloat(args[5], "gesture!"), try asFloat(args[6], "gesture!"));
    return if (ok) .true else .false;
}

/// (set-touchpad! {:tap true :tap-button-map :lrm :tap-drag true :drag-lock :off
/// :dwt true}): touchpad settings, each key falling back to that default (so a
/// key removed from init.clj reverts on reload). :tap-button-map :lrm taps one
/// finger left, two right, three middle; :lmr swaps right and middle.
/// :drag-lock is :off, :timeout or :sticky. Applies to every touchpad now and
/// later; returns how many attached touchpads it updated.
fn setTouchpadF(args: []Value) E!Value {
    try arity(args, 1, "set-touchpad!");
    const t = codecs.decodeTouchpadConfig(args[0]) catch |e| switch (e) {
        error.InvalidTapButtonMap => return fail("segel.core/set-touchpad!: :tap-button-map is :lrm or :lmr", .{}),
        error.InvalidDragLock => return fail("segel.core/set-touchpad!: :drag-lock is :off, :timeout or :sticky", .{}),
        else => return fail("segel.core/set-touchpad!: invalid config", .{}),
    };
    return Value.makeFix(@intCast(comp.setTouchpad(t)));
}

/// (set-cursor! {:size 20 :hide-on-type true :hide-idle-ms 0}): cursor size
/// (logical pt) and macOS hide-on-type / idle-hide settings.
fn setCursorF(args: []Value) E!Value {
    try arity(args, 1, "set-cursor!");
    const c = codecs.decodeCursorConfig(args[0]) catch return fail("segel.core/set-cursor!: invalid config", .{});
    comp.setCursor(c);
    return .true;
}

/// (tap! fingers): a FINGERS-finger touchpad tap as libinput sends it under the
/// current settings, a press and release of the mapped button on the cursor's
/// signals (for tests and scripts). Returns the button code (272 left, 273
/// right, 274 middle), or nil when such a tap does not click.
fn tapF(args: []Value) E!Value {
    try arity(args, 1, "tap!");
    const fingers: u32 = @intCast(std.math.clamp(try asInt(args[0], "tap!"), 1, 5));
    const b = comp.injectTap(fingers) orelse return .nil;
    return Value.makeFix(@intCast(b));
}

/// (scroll! dy): one step of a two-finger scroll as libinput sends it, a
/// vertical finger-source axis event and a frame on the cursor's signals (0 is
/// the stop that ends a scroll). For tests and scripts.
fn scrollF(args: []Value) E!Value {
    try arity(args, 1, "scroll!");
    return if (comp.injectScroll(try asFloat(args[0], "scroll!"))) .true else .false;
}

/// (popup-state): {:popups n :grab bool}, the popups (menus) mapped now and
/// whether a popup grab holds the pointer. For tests: no grab outlives its
/// popup.
fn popupStateF(args: []Value) E!Value {
    try arity(args, 0, "popup-state");
    const st = comp.popupState();
    return api.coll.mapFromKvs(&.{
        try kwV("popups"), Value.makeFix(@intCast(st.mapped)),
        try kwV("grab"),   if (st.grab) Value.true else Value.false,
    }, false);
}

/// (idle-state): {:inhibited bool :inhibitors n}, whether segel holds idle
/// off for an inhibitor whose window shows, and how many inhibitors exist.
/// For tests (test/idle_mbt.clj).
fn idleStateF(args: []Value) E!Value {
    try arity(args, 0, "idle-state");
    const n: i64 = @intCast(comp.nc.wl.idleInhibitorCount());
    return api.coll.mapFromKvs(&.{
        try kwV("inhibited"),  if (comp.idle_inhibited) Value.true else Value.false,
        try kwV("inhibitors"), Value.makeFix(n),
    }, false);
}

/// Unplug output slot I (negative counts from the last one in use), as a
/// monitor that goes away. False outside --headless or when no such output.
fn removeOutputF(args: []Value) E!Value {
    try arity(args, 1, "remove-output!");
    return if (comp.removeOutput(try asInt(args[0], "remove-output!"))) .true else .false;
}

fn focusF(args: []Value) E!Value {
    try arity(args, 1, "focus!");
    const wid: u64 = @intCast(@max(0, try asInt(args[0], "focus!")));
    comp.focusWindow(wid);
    return .nil;
}

fn closeF(args: []Value) E!Value {
    try arity(args, 1, "close!");
    const wid: u64 = @intCast(@max(0, try asInt(args[0], "close!")));
    comp.closeWindow(wid);
    return .nil;
}

fn windowsRawF(args: []Value) E!Value {
    try arity(args, 0, "windows-raw");
    var items: [limits.windows_max]Value = undefined;
    var n: usize = 0;
    for (&comp.windows) |*w| {
        if (!w.used or !w.mapped) continue;
        items[n] = try api.coll.mapFromKvs(&.{
            try kwV("id"),    Value.makeFix(@intCast(w.id)),
            try kwV("class"), try strV(w.appIdSlice()),
            try kwV("title"), try strV(w.titleSlice()),
            try kwV("tag"),   try strV(w.tagSlice()),
            try kwV("mapped-us"), Value.makeFix(@intCast(w.mapped_us)),
            try kwV("shown-us"),  Value.makeFix(@intCast(w.shown_us)),
        }, false);
        n += 1;
    }
    return api.coll.vectorFrom(items[0..n]);
}

/// (scene-windows): the layout on screen now, as [{:id :x :y :w :h :floating
/// :fullscreen :drawn-w :drawn-h :shown}], where drawn is the size the client drew its
/// window at (its xdg geometry, else its buffer), and shown is where this
/// frame draws it, [x y w h] logical: the slot, or on the way there while a
/// resize glides (set-visuals! :resize-ms).
/// What the person sees, for tests that compare it with the pure model.
fn sceneWindowsF(args: []Value) E!Value {
    try arity(args, 0, "scene-windows");
    var items: [limits.layout_rects_max]Value = undefined;
    var n: usize = 0;
    for (comp.scene.active_wins[0..comp.scene.active_len]) |pw| {
        const dw, const dh = comp.windowDrawnSize(pw.win_id);
        items[n] = try api.coll.mapFromKvs(&.{
            try kwV("id"),         Value.makeFix(@intCast(pw.win_id)),
            try kwV("x"),          Value.makeFix(pw.x),
            try kwV("y"),          Value.makeFix(pw.y),
            try kwV("w"),          Value.makeFix(pw.w),
            try kwV("h"),          Value.makeFix(pw.h),
            try kwV("floating"),   if (pw.floating) Value.true else Value.false,
            try kwV("fullscreen"), if (pw.fullscreen) Value.true else Value.false,
            try kwV("drawn-w"),    Value.makeFix(dw),
            try kwV("drawn-h"),    Value.makeFix(dh),
            try kwV("shown"),      try api.coll.vectorFrom(&.{
                Value.makeFix(@intFromFloat(@round(pw.draw.x))), Value.makeFix(@intFromFloat(@round(pw.draw.y))),
                Value.makeFix(@intFromFloat(@round(pw.draw.w))), Value.makeFix(@intFromFloat(@round(pw.draw.h))),
            }),
        }, false);
        n += 1;
    }
    return api.coll.vectorFrom(items[0..n]);
}

fn commitLayoutF(args: []Value) E!Value {
    try arity(args, 1, "commit-layout!");
    var placed: [limits.layout_rects_max]scene_mod.PlacedWindow = undefined;
    var n: usize = 0;

    var seq = try api.seq.seq(args[0]);
    while (seq != .nil and n < limits.layout_rects_max) {
        const item = try api.seq.first(seq);
        const wid_v = try mapGet(item, "id");
        const x_v = try mapGet(item, "x");
        const y_v = try mapGet(item, "y");
        const w_v = try mapGet(item, "w");
        const h_v = try mapGet(item, "h");
        const rad_v = try mapGet(item, "radius");
        const bw_v = try mapGet(item, "border-w");
        const bc_v = try mapGet(item, "border-color");
        const op_v = try mapGet(item, "opacity");
        const fl_v = try mapGet(item, "floating");
        const fs_v = try mapGet(item, "fullscreen");

        var bcol = ui_mod.Color{};
        if (bc_v.is(.string)) {
            bcol = ui_mod.Color.parseHex(api.str.bytesOf(bc_v), 1.0);
        }

        placed[n] = .{
            .win_id = @intCast(@max(0, try asInt(wid_v, "commit-layout!"))),
            .x = @intCast(try asInt(x_v, "commit-layout!")),
            .y = @intCast(try asInt(y_v, "commit-layout!")),
            .w = @intCast(try asInt(w_v, "commit-layout!")),
            .h = @intCast(try asInt(h_v, "commit-layout!")),
            .radius = if (rad_v == .nil) comp.scene.corner_radius else try asFloat(rad_v, "commit-layout!"),
            .border_w = if (bw_v == .nil) 0.0 else try asFloat(bw_v, "commit-layout!"),
            .border_col = bcol,
            .opacity = if (op_v == .nil) 1.0 else try asFloat(op_v, "commit-layout!"),
            .floating = asBool(fl_v),
            .fullscreen = asBool(fs_v),
            .opaque_surface = true,
        };
        // :glass is true or a map of this window's own glass parameters.
        const glass_v = try mapGet(item, "glass");
        placed[n].glass = asBool(glass_v);
        if (glass_v.is(.array_map) or glass_v.is(.hash_map)) placed[n].glass_over = try glassOverride(glass_v);
        // The drop-down: :drop 1 slides it down, 2 back up, over
        // :drop-ms (0 shows and hides it at once).
        const drop_v = try mapGet(item, "drop");
        if (drop_v != .nil) {
            placed[n].drop = @intCast(std.math.clamp(try asInt(drop_v, "commit-layout!"), 0, 2));
            const ms_v = try mapGet(item, "drop-ms");
            if (ms_v != .nil) comp.scene.drop_ms = @intCast(std.math.clamp(try asInt(ms_v, "commit-layout!"), 0, 5000));
        }
        n += 1;
        seq = try api.seq.next(seq);
    }

    comp.commitLayout(placed[0..n]);
    return Value.makeFix(@intCast(n));
}

/// A :glass rule map's own parameters ({:tint \"#rrggbb\" :tint-alpha 0.2
/// :bezel 30 :refraction 12 :sharp 0.5 :highlight 0.8}); the rest stay global.
fn glassOverride(m: Value) E!scene_mod.GlassOverride {
    return codecs.decodeGlassOverride(m) catch return fail("segel.core/glass rule: expected number", .{});
}

/// (initial-configure! id w h tiled? fullscreen?): a new window's first size.
fn initialConfigureF(args: []Value) E!Value {
    try arity(args, 5, "initial-configure!");
    const id: u64 = @intCast(@max(0, try asInt(args[0], "initial-configure!")));
    const w: i32 = @intCast(std.math.clamp(try asInt(args[1], "initial-configure!"), 0, 16384));
    const h: i32 = @intCast(std.math.clamp(try asInt(args[2], "initial-configure!"), 0, 16384));
    comp.initialConfigure(id, w, h, asBool(args[3]), asBool(args[4]));
    return .nil;
}

/// (preconfigure! [{:id :w :h :fullscreen} ...]): size windows that do not show
/// yet to where they will.
fn preconfigureF(args: []Value) E!Value {
    try arity(args, 1, "preconfigure!");
    var n: i64 = 0;
    var sent = false;
    var seq = try api.seq.seq(args[0]);
    while (seq != .nil) {
        const item = try api.seq.first(seq);
        const id: u64 = @intCast(@max(0, try asInt(try mapGet(item, "id"), "preconfigure!")));
        const w: i32 = @intCast(std.math.clamp(try asInt(try mapGet(item, "w"), "preconfigure!"), 0, 16384));
        const h: i32 = @intCast(std.math.clamp(try asInt(try mapGet(item, "h"), "preconfigure!"), 0, 16384));
        if (comp.preconfigure(id, w, h, asBool(try mapGet(item, "fullscreen")))) sent = true;
        n += 1;
        seq = try api.seq.next(seq);
    }
    if (sent) comp.flushClients();
    return Value.makeFix(n);
}

/// (set-layout-wait! ms): how long a layout change waits for its clients.
fn setLayoutWaitF(args: []Value) E!Value {
    try arity(args, 1, "set-layout-wait!");
    comp.scene.barrier_timeout_ms = std.math.clamp(try asInt(args[0], "set-layout-wait!"), 0, 1000);
    return .nil;
}

fn clearBindingsF(args: []Value) E!Value {
    try arity(args, 0, "clear-bindings!");
    comp.router.clearBindings();
    return .nil;
}

fn addBindingF(args: []Value) E!Value {
    try arity(args, 6, "add-binding!");
    const id: u32 = @intCast(@max(0, try asInt(args[0], "add-binding!")));
    const mods: u8 = @intCast(try asInt(args[1], "add-binding!") & 0xff);
    const keycode: u32 = @intCast(@max(0, try asInt(args[2], "add-binding!")));
    const kind_s = try asBytes(args[3], "add-binding!");
    const kind: router_mod.BindingKind = codecs.parseBindingKind(kind_s) orelse .press;
    const locked = asBool(args[4]);
    const repeating = asBool(args[5]);

    comp.router.addBinding(.{
        .id = id,
        .mods = mods,
        .keycode = keycode,
        .kind = kind,
        .locked = locked,
        .repeating = repeating,
    }) catch return fail("segel.core/add-binding!: binding table full", .{});
    return .nil;
}

fn addLeaderNodeF(args: []Value) E!Value {
    try arity(args, 7, "add-leader-node!");
    const id: u16 = @intCast(@max(0, try asInt(args[0], "add-leader-node!")));
    const parent_id: u16 = @intCast(@max(0, try asInt(args[1], "add-leader-node!")));
    const mods: u8 = @intCast(try asInt(args[2], "add-leader-node!") & 0xff);
    const keycode: u32 = @intCast(@max(0, try asInt(args[3], "add-leader-node!")));
    const allow_alt = asBool(args[4]);
    const kind_s = try asBytes(args[5], "add-leader-node!");
    const kind: router_mod.LeaderNodeKind = codecs.parseLeaderNodeKind(kind_s) orelse .leaf;
    const action_id: u32 = @intCast(@max(0, try asInt(args[6], "add-leader-node!")));

    comp.router.addLeaderNode(.{
        .id = id,
        .parent_id = parent_id,
        .mods = mods,
        .keycode = keycode,
        .allow_alt_held = allow_alt,
        .kind = kind,
        .action_id = action_id,
    }) catch return fail("segel.core/add-leader-node!: leader table full", .{});
    return .nil;
}

fn addAppRouteF(args: []Value) E!Value {
    try arity(args, 8, "add-app-route!");
    const cls = try asBytes(args[0], "add-app-route!");
    const mods: u8 = @intCast(try asInt(args[1], "add-app-route!") & 0xff);
    const keycode: u32 = @intCast(@max(0, try asInt(args[2], "add-app-route!")));
    const kind_s = try asBytes(args[3], "add-app-route!");
    const kind: router_mod.AppRouteKind = codecs.parseAppRouteKind(kind_s) orelse .action;
    const out_mods: u8 = @intCast(try asInt(args[4], "add-app-route!") & 0xff);
    const out_keycode: u32 = @intCast(@max(0, try asInt(args[5], "add-app-route!")));
    const leader_root: u16 = @intCast(@max(0, try asInt(args[6], "add-app-route!")));
    const action_id: u32 = @intCast(@max(0, try asInt(args[7], "add-app-route!")));

    comp.router.addAppRoute(cls, mods, keycode, kind, out_mods, out_keycode, leader_root, action_id) catch
        return fail("segel.core/add-app-route!: app route table full", .{});
    return .nil;
}

fn setOverlayGrabF(args: []Value) E!Value {
    try arity(args, 1, "set-overlay-grab!");
    comp.setOverlayGrab(asBool(args[0]));
    return .nil;
}

fn setLeaderActiveF(args: []Value) E!Value {
    try arity(args, 1, "set-leader-active!");
    comp.router.active_leader = if (args[0] == .nil) null else @intCast(@max(0, try asInt(args[0], "set-leader-active!")));
    return .nil;
}

fn injectKeyF(args: []Value) E!Value {
    try arity(args, 3, "inject-key!");
    const mods: u8 = @intCast(try asInt(args[0], "inject-key!") & 0xff);
    const keycode: u32 = @intCast(@max(0, try asInt(args[1], "inject-key!")));
    const pressed = asBool(args[2]);
    comp.injectKey(mods, keycode, pressed);
    return .nil;
}

fn sendKeyF(args: []Value) E!Value {
    try arity(args, 2, "send-key!");
    const mods: u8 = @intCast(try asInt(args[0], "send-key!") & 0xff);
    const keycode: u32 = @intCast(@max(0, try asInt(args[1], "send-key!")));
    comp.sendSyntheticKey(mods, keycode);
    return .nil;
}

fn injectPointerF(args: []Value) E!Value {
    try arity(args, 2, "inject-pointer!");
    const lx: f64 = @floatCast(try asFloat(args[0], "inject-pointer!"));
    const ly: f64 = @floatCast(try asFloat(args[1], "inject-pointer!"));
    comp.injectPointerMotion(lx, ly);
    return .nil;
}

fn injectButtonF(args: []Value) E!Value {
    try arity(args, 2, "inject-button!");
    const btn: u32 = @intCast(@max(0, try asInt(args[0], "inject-button!")));
    const pressed = asBool(args[1]);
    comp.injectPointerButton(btn, pressed);
    return .nil;
}

/// "#rrggbb", "#rrggbbaa" or a u32 ARGB, where one without alpha is opaque.
fn annotationColor(v: Value) ?u32 {
    if (v == .nil) return annotations_mod.default_color;
    if (v.isFix()) {
        const argb = std.math.cast(u32, v.fix()) orelse return null;
        return if (argb >> 24 == 0) argb | 0xff000000 else argb;
    }
    if (!v.is(.string)) return null;
    const s = api.str.bytesOf(v);
    const hex = if (s.len > 0 and s[0] == '#') s[1..] else s;
    for (hex) |ch| if (!std.ascii.isHex(ch)) return null;
    const n = std.fmt.parseInt(u32, hex, 16) catch return null;
    return switch (hex.len) {
        6 => 0xff000000 | n,
        8 => std.math.rotr(u32, n, 8),
        else => null,
    };
}

const annotation_points = std.enums.EnumArray(annotations_mod.Kind, []const []const u8).init(.{
    .ring = &.{ "x", "y", "r" },
    .box = &.{ "x", "y", "w", "h" },
    .arrow = &.{ "x1", "y1", "x2", "y2" },
    .label = &.{ "x", "y" },
});

fn parseAnnotation(m: Value) E!annotations_mod.Annotation {
    const name = "set-annotations!";
    var a: annotations_mod.Annotation = .{};
    const kind = try asBytes(try mapGet(m, "kind"), name);
    a.kind = std.meta.stringToEnum(annotations_mod.Kind, kind) orelse
        return fail("segel.core/{s}: :kind must be :ring, :box, :arrow or :label", .{name});
    for (annotation_points.get(a.kind), 0..) |key, i| a.p[i] = try asFloat(try mapGet(m, key), name);
    a.argb = annotationColor(try mapGet(m, "color")) orelse
        return fail("segel.core/{s}: :color must be #rrggbb, #rrggbbaa or a u32 ARGB", .{name});
    const text = try mapGet(m, "label");
    if (text != .nil) a.setLabel(try asBytes(text, name)) catch
        return fail("segel.core/{s}: :label must be UTF-8 of at most {d} bytes", .{ name, limits.annotation_label_bytes_max });
    if (!a.valid()) return fail("segel.core/{s}: a {s} needs finite coordinates and a size or text", .{ name, @tagName(a.kind) });
    return a;
}

/// (set-annotations! ops): replaces the marks on the screen, all or, when an
/// op is bad, none. Returns how many show.
fn setAnnotationsF(args: []Value) E!Value {
    try arity(args, 1, "set-annotations!");
    var list: [limits.annotations_max]annotations_mod.Annotation = undefined;
    var n: usize = 0;
    var s = try api.seq.seq(args[0]);
    while (s != .nil) : (s = try api.seq.next(s)) {
        if (n == list.len) return fail("segel.core/set-annotations!: more than {d} annotations", .{list.len});
        list[n] = try parseAnnotation(try api.seq.first(s));
        n += 1;
    }
    comp.setAnnotations(list[0..n]);
    return Value.makeFix(@intCast(n));
}

fn annotationsF(args: []Value) E!Value {
    try arity(args, 0, "annotations");
    var items: [limits.annotations_max]Value = undefined;
    for (comp.annotations.items(), 0..) |*a, i| {
        var kvs: [14]Value = undefined;
        kvs[0] = try kwV("kind");
        kvs[1] = try kwV(@tagName(a.kind));
        kvs[2] = try kwV("color");
        kvs[3] = Value.makeFix(a.argb);
        var k: usize = 4;
        for (annotation_points.get(a.kind), 0..) |key, j| {
            kvs[k] = try kwV(key);
            kvs[k + 1] = try dblV(a.p[j]);
            k += 2;
        }
        if (a.label_len > 0) {
            kvs[k] = try kwV("label");
            kvs[k + 1] = try strV(a.label());
            k += 2;
        }
        items[i] = try api.coll.mapFromKvs(kvs[0..k], false);
    }
    return api.coll.vectorFrom(items[0..comp.annotations.len]);
}

fn frameStateF(args: []Value) E!Value {
    try arity(args, 0, "frame-state");
    var buf: [16]u8 = undefined;
    const hex = std.fmt.bufPrint(&buf, "{x:0>16}", .{comp.frameHash()}) catch unreachable;
    return api.coll.mapFromKvs(&.{
        try kwV("frame-hash"), try strV(hex),
        try kwV("damage-seq"), Value.makeFix(@intCast(comp.damage_seq)),
    }, false);
}

fn agentSeatStateF(args: []Value) E!Value {
    try arity(args, 0, "agent-seat-state");
    return api.coll.mapFromKvs(&.{
        try kwV("active"),    if (comp.router.agent_seat_active) Value.true else Value.false,
        try kwV("preempted"), if (comp.router.human_preempted) Value.true else Value.false,
    }, false);
}

fn setAgentSeatF(args: []Value) E!Value {
    try arity(args, 1, "set-agent-seat!");
    comp.router.setAgentSeat(asBool(args[0]));
    return agentSeatStateF(&.{});
}

fn agentKeyF(args: []Value) E!Value {
    try arity(args, 2, "agent-key!");
    const mods: u8 = @intCast(try asInt(args[0], "agent-key!") & 0xff);
    const code = std.math.cast(u32, try asInt(args[1], "agent-key!")) orelse return .false;
    return if (comp.agentKey(mods, code)) .true else .false;
}

fn agentPointerF(args: []Value) E!Value {
    try arity(args, 2, "agent-pointer!");
    const x = try asFloat(args[0], "agent-pointer!");
    const y = try asFloat(args[1], "agent-pointer!");
    if (!std.math.isFinite(x) or !std.math.isFinite(y)) return fail("segel.core/agent-pointer!: expected finite numbers", .{});
    return if (comp.agentPointer(x, y)) .true else .false;
}

fn agentClickF(args: []Value) E!Value {
    try arity(args, 1, "agent-click!");
    const button = std.math.cast(u32, try asInt(args[0], "agent-click!")) orelse return .false;
    return if (comp.agentClick(button)) .true else .false;
}

/// (inject-evdev! dev-kind [[ms type code value] ...]): feed raw Linux
/// input_event tuples through the full EvdevManager -> gesture.malm -> onInput
/// -> wl_server pipeline (headless/sim only). Returns emitted event count or nil.
fn injectEvdevF(args: []Value) E!Value {
    try arity(args, 2, "inject-evdev!");
    const kname = try asBytes(args[0], "inject-evdev!");
    const kind: evdev_mod.DeviceKind = if (std.mem.eql(u8, kname, "touchpad"))
        .touchpad
    else if (std.mem.eql(u8, kname, "keyboard"))
        .keyboard
    else if (std.mem.eql(u8, kname, "mouse"))
        .mouse
    else
        return fail("segel.core/inject-evdev!: kind must be :touchpad, :keyboard or :mouse", .{});

    var evs: [512]evdev_mod.InputEvent = undefined;
    var n: usize = 0;
    var seq = try api.seq.seq(args[1]);
    while (seq != .nil) : (seq = try api.seq.next(seq)) {
        if (n >= evs.len) return fail("segel.core/inject-evdev!: batch too large (max 512)", .{});
        const item = try api.seq.first(seq);
        var s = try api.seq.seq(item);
        if (s == .nil) return fail("segel.core/inject-evdev!: expected [ms type code value]", .{});
        const ms = try asInt(try api.seq.first(s), "inject-evdev!");
        s = try api.seq.next(s);
        if (s == .nil) return fail("segel.core/inject-evdev!: expected [ms type code value]", .{});
        const etype: u16 = @intCast(@max(0, try asInt(try api.seq.first(s), "inject-evdev!")));
        s = try api.seq.next(s);
        if (s == .nil) return fail("segel.core/inject-evdev!: expected [ms type code value]", .{});
        const ecode: u16 = @intCast(@max(0, try asInt(try api.seq.first(s), "inject-evdev!")));
        s = try api.seq.next(s);
        if (s == .nil) return fail("segel.core/inject-evdev!: expected [ms type code value]", .{});
        const eval: i32 = @intCast(try asInt(try api.seq.first(s), "inject-evdev!"));
        evs[n] = .{
            .tv_sec = @divTrunc(ms, 1000),
            .tv_usec = @mod(ms, 1000) * 1000,
            .type = etype,
            .code = ecode,
            .value = eval,
        };
        n += 1;
    }
    const emitted = comp.injectEvdevEvents(kind, evs[0..n]) orelse return .nil;
    return Value.makeFix(@intCast(emitted));
}

/// (tick-input-deadlines! now-ms): expire touchpad deadlines (e.g. 3-finger drag clutch)
/// at NOW-MS in headless/sim mode; returns emitted event count or nil.
fn tickInputDeadlinesF(args: []Value) E!Value {
    try arity(args, 1, "tick-input-deadlines!");
    const ms = try asInt(args[0], "tick-input-deadlines!");
    const emitted = comp.tickInputDeadlines(ms) orelse return .nil;
    return Value.makeFix(@intCast(emitted));
}

/// (dump-input-trace! path): dump the rolling privacy-safe evdev flight recorder
/// to PATH; returns record count or nil on error/unsupported backend.
fn dumpInputTraceF(args: []Value) E!Value {
    try arity(args, 1, "dump-input-trace!");
    const path = try asBytes(args[0], "dump-input-trace!");
    const n = comp.dumpInputTrace(path) catch return .nil;
    return Value.makeFix(@intCast(n));
}

/// (replay-input-trace! path): replay a `.evtrace` file through EvdevManager -> onInput
/// -> wl_server (headless/sim only); returns emitted event count or nil.
fn replayInputTraceF(args: []Value) E!Value {
    try arity(args, 1, "replay-input-trace!");
    const path = try asBytes(args[0], "replay-input-trace!");
    const n = comp.replayInputTrace(path) catch return .nil;
    return Value.makeFix(@intCast(n));
}

fn cursorPosF(args: []Value) E!Value {
    try arity(args, 0, "cursor-pos");
    if (comp.cursorPos()) |p| {
        return api.coll.vectorFrom(&.{ try dblV(p[0]), try dblV(p[1]) });
    }
    return api.coll.vectorFrom(&.{ try dblV(0.0), try dblV(0.0) });
}

fn cursorInfoF(args: []Value) E!Value {
    try arity(args, 0, "cursor-info");
    const cx, const cy = comp.cursorPos() orelse .{ 0, 0 };
    var list: [16]Value = undefined;
    var cbuf: [16]hal.CursorInfo = undefined;
    const curs = comp.cursorInfos(&cbuf);
    for (curs, 0..) |oc, i| {
        list[i] = try api.coll.mapFromKvs(&.{
            try kwV("enabled"), if (oc.enabled) .true else .false,
            try kwV("visible"), if (oc.visible) .true else .false,
            try kwV("hw"),      if (oc.hw) .true else .false,
            try kwV("has-tex"), if (oc.has_tex) .true else .false,
            try kwV("w"),       Value.makeFix(oc.w),
            try kwV("h"),       Value.makeFix(oc.h),
            try kwV("x"),       try dblV(oc.x),
            try kwV("y"),       try dblV(oc.y),
        }, false);
    }
    const n = curs.len;
    const det = comp.cursorDetail();
    const drawn_box: Value = if (det.drawn) try api.coll.mapFromKvs(&.{
        try kwV("x"), Value.makeFix(det.drawn_x),
        try kwV("y"), Value.makeFix(det.drawn_y),
        try kwV("w"), Value.makeFix(det.drawn_w),
        try kwV("h"), Value.makeFix(det.drawn_h),
    }, false) else .nil;
    return api.coll.mapFromKvs(&.{
        try kwV("x"),                 try dblV(cx),
        try kwV("y"),                 try dblV(cy),
        try kwV("hidden"),            if (comp.cursor_hidden) .true else .false,
        try kwV("compositor-hidden"), if (det.compositor_hidden) .true else .false,
        try kwV("client-hidden"),     if (det.client_hidden) .true else .false,
        try kwV("mode"),              try kwV(det.mode),
        try kwV("shape"),             Value.makeFix(@intCast(det.shape)),
        try kwV("surface-id"),        Value.makeFix(@intCast(det.surface_id)),
        try kwV("reveal-dist"),       try dblV(det.reveal_dist),
        try kwV("ptr-win"),           Value.makeFix(@intCast(det.ptr_win)),
        try kwV("drawn-box"),         drawn_box,
        try kwV("cursors"),           try api.coll.vectorFrom(list[0..n]),
    }, false);
}

fn lockSoftwareCursorsF(args: []Value) E!Value {
    try arity(args, 1, "lock-software-cursors!");
    comp.lockSoftwareCursors(asBool(args[0]));
    return .nil;
}

/// Strings of a Clojure seq into SLOTS, for greetd's cmd and env lists.
fn stringList(v: Value, slots: [][]const u8, name: []const u8) E![]const []const u8 {
    var n: usize = 0;
    var seq = try api.seq.seq(v);
    while (seq != .nil) : (seq = try api.seq.next(seq)) {
        if (n == slots.len) return fail("segel.core/{s}: list too long", .{name});
        slots[n] = try asBytes(try api.seq.first(seq), name);
        n += 1;
    }
    return slots[0..n];
}

/// (greetd-connect!) connects to $GREETD_SOCK; true, or false when greetd
/// is not there (yet).
fn greetdConnectF(args: []Value) E!Value {
    try arity(args, 0, "greetd-connect!");
    const path = sys.getenv("GREETD_SOCK") orelse return .false;
    comp.greetdConnect(path) catch return .false;
    return .true;
}

fn greetdConnectedF(args: []Value) E!Value {
    try arity(args, 0, "greetd-connected?");
    return if (comp.greetd.connected()) .true else .false;
}

/// (greetd-send! :create-session user), (greetd-send! :post-auth-message-response
/// text-or-nil), (greetd-send! :start-session cmd env), (greetd-send! :cancel-session).
/// False when greetd is gone; its `:greetd` lost event follows.
fn greetdSendF(args: []Value) E!Value {
    if (args.len < 1) return fail("segel.core/greetd-send!: needs a request", .{});
    const kind = try asBytes(args[0], "greetd-send!");
    var cmd_slots: [32][]const u8 = undefined;
    var env_slots: [32][]const u8 = undefined;
    const req: greetd_mod.Request = if (std.mem.eql(u8, kind, "create-session")) blk: {
        try arity(args, 2, "greetd-send!");
        break :blk .{ .create_session = try asBytes(args[1], "greetd-send!") };
    } else if (std.mem.eql(u8, kind, "post-auth-message-response")) blk: {
        try arity(args, 2, "greetd-send!");
        break :blk .{ .post_auth_message_response = if (args[1] == .nil) null else try asBytes(args[1], "greetd-send!") };
    } else if (std.mem.eql(u8, kind, "start-session")) blk: {
        try arity(args, 3, "greetd-send!");
        break :blk .{ .start_session = .{
            .cmd = try stringList(args[1], &cmd_slots, "greetd-send!"),
            .env = try stringList(args[2], &env_slots, "greetd-send!"),
        } };
    } else if (std.mem.eql(u8, kind, "cancel-session")) blk: {
        try arity(args, 1, "greetd-send!");
        break :blk .cancel_session;
    } else return fail("segel.core/greetd-send!: unknown request {s}", .{kind});
    comp.greetd.send(req) catch {
        comp.greetdClose();
        comp.events.push(.{ .kind = .greetd, .a = @intFromEnum(greetd_mod.Reply.Kind.lost) });
        return .false;
    };
    return .true;
}

/// _exit(2): leave without the parent's atexit handlers.
fn exitNow(status: u8) noreturn {
    std.os.linux.exit_group(status);
}

/// The $PATH of a process that has none: Guix's system profile, then /bin and /usr/bin.
fn defaultPath(buf: []u8) []const u8 {
    const fhs = "/bin:/usr/bin";
    return std.fmt.bufPrint(buf, "{s}:" ++ fhs, .{paths.system_bin}) catch fhs;
}

/// execvp(3) in system calls: FILE as a path when it has a slash, else the
/// first $PATH directory where execve(2) runs it; the errno it failed with
/// (EACCES when some match was not executable, as execvp reports). A file
/// execve(2) rejects as ENOEXEC (a script with no #! line) runs under /bin/sh,
/// as execvp does.
fn execvp(file: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) std.posix.E {
    const envp = sys.environZ();
    const name = std.mem.span(file);
    if (std.mem.indexOfScalar(u8, name, '/') != null) return execOrSh(file, argv, envp);
    var default_buf: [std.posix.PATH_MAX]u8 = undefined;
    const path = sys.getenv("PATH") orelse defaultPath(&default_buf);
    var saw_eacces = false;
    var last: std.posix.E = .NOENT;
    var dirs = std.mem.splitScalar(u8, path, ':');
    var buf: [std.posix.PATH_MAX]u8 = undefined;
    while (dirs.next()) |d| {
        const dir = if (d.len == 0) "." else d;
        if (dir.len + 1 + name.len + 1 > buf.len) continue;
        @memcpy(buf[0..dir.len], dir);
        buf[dir.len] = '/';
        @memcpy(buf[dir.len + 1 ..][0..name.len], name);
        buf[dir.len + 1 + name.len] = 0;
        last = execOrSh(@ptrCast(&buf), argv, envp);
        switch (last) {
            .ACCES => saw_eacces = true,
            .NOENT, .NOTDIR, .PERM => {},
            else => return last,
        }
    }
    return if (saw_eacces) .ACCES else last;
}

/// execve(PATH, ARGV), and on ENOEXEC /bin/sh PATH ARGV[1..]; the errno
/// (the raw syscall's: std.posix.errno would read libc's errno when it is linked).
fn execOrSh(path: [*:0]const u8, argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8) std.posix.E {
    const e = std.os.linux.errno(std.os.linux.execve(path, argv, envp));
    if (e != .NOEXEC) return e;
    var sh_argv: [66:null]?[*:0]const u8 = @splat(null);
    sh_argv[0] = "sh";
    sh_argv[1] = path;
    var i: usize = 1;
    while (argv[i]) |a| : (i += 1) {
        if (i + 1 >= sh_argv.len) return e;
        sh_argv[i + 1] = a;
    }
    _ = std.os.linux.execve("/bin/sh", &sh_argv, envp);
    return e;
}

fn spawnDetachedF(args: []Value) E!Value {
    try arity(args, 1, "spawn-detached!");
    var arg_buf: [4096]u8 = undefined;
    var off: usize = 0;
    var argv: [33:null]?[*:0]const u8 = @splat(null);
    var argc: usize = 0;

    var seq = try api.seq.seq(args[0]);
    while (seq != .nil and argc < 32) {
        const s = try asBytes(try api.seq.first(seq), "spawn-detached!");
        if (off + s.len + 1 > arg_buf.len) return fail("segel.core/spawn-detached!: command too long", .{});
        @memcpy(arg_buf[off .. off + s.len], s);
        arg_buf[off + s.len] = 0;
        argv[argc] = @ptrCast(&arg_buf[off]);
        off += s.len + 1;
        argc += 1;
        seq = try api.seq.next(seq);
    }
    if (argc == 0) return .false;
    argv[argc] = null;

    // The forked children are copies of the compositor: they leave with _exit so
    // they never run its atexit handlers (Mesa's tear down GPU state shared with
    // the parent through the DRM file description).
    //
    // A close-on-exec pipe carries exec's errno back: it closes empty when
    // the command starts, so a launcher typo or a missing binary is reported to
    // the caller instead of vanishing in the grandchild.
    const pipe = sys.pipe2(.{ .CLOEXEC = true }) catch return .false;
    const pid1 = sys.fork() catch {
        sys.close(pipe[0]);
        sys.close(pipe[1]);
        return .false;
    };
    if (pid1 == 0) {
        const pid2 = sys.fork() catch exitNow(127);
        if (pid2 > 0) exitNow(0);
        _ = std.os.linux.setsid();
        const devnull = sys.open("/dev/null", .{ .ACCMODE = .RDWR }, 0) catch -1;
        if (devnull >= 0) {
            _ = sys.dup2(devnull, 0) catch {};
            _ = sys.dup2(devnull, 1) catch {};
            _ = sys.dup2(devnull, 2) catch {};
            if (devnull > 2) sys.close(devnull);
        }
        const err: i32 = @intFromEnum(execvp(argv[0].?, &argv));
        _ = sys.write(pipe[1], std.mem.asBytes(&err)) catch {};
        exitNow(127);
    }
    sys.close(pipe[1]);
    defer sys.close(pipe[0]);
    const res = sys.waitpid(pid1, 0);
    // Status 0: the intermediate child forked the command and left cleanly.
    if (res.status != 0) return .false;
    var err: i32 = 0;
    const n = std.posix.read(pipe[0], std.mem.asBytes(&err)) catch 0;
    if (n != @sizeOf(i32)) return .true;
    const e: std.posix.E = @enumFromInt(@as(u16, @intCast(err & 0xfff)));
    return strV(switch (e) {
        .NOENT => "command not found",
        .ACCES => "permission denied",
        .NOEXEC => "not an executable",
        else => @tagName(e),
    });
}

fn parseAlign(v: Value) ui_mod.Align {
    if (!v.is(.keyword) and !v.is(.string)) return .start;
    const s = if (v.is(.string)) api.str.bytesOf(v) else kwBytes(v);
    return codecs.parseAlign(s);
}

fn parseColorField(v: Value, default_col: ui_mod.Color) ui_mod.Color {
    if (v == .nil) return default_col;
    if (v.is(.string)) return ui_mod.Color.parseHex(api.str.bytesOf(v), 1.0);
    return default_col;
}

fn buildUiNode(tree: *ui_mod.UiTree, parent: i16, m: Value, depth: usize) E!void {
    if (m == .nil or depth > 24) return;
    var node = ui_mod.Node{};

    const kind_v = try mapGet(m, "kind");
    if (kind_v != .nil) {
        node.kind = codecs.parseNodeKind(try asBytes(kind_v, "commit-ui!")) orelse .box;
    }

    const pos_v = try mapGet(m, "position");
    if (pos_v != .nil) {
        const ps = try asBytes(pos_v, "commit-ui!");
        if (std.mem.eql(u8, ps, "absolute")) node.absolute = true;
    }
    const left_v = try mapGet(m, "left");
    if (left_v != .nil) node.left = try asFloat(left_v, "commit-ui!");
    const top_v = try mapGet(m, "top");
    if (top_v != .nil) node.top = try asFloat(top_v, "commit-ui!");

    const w_v = try mapGet(m, "width");
    if (w_v.is(.keyword)) {
        const ws = kwBytes(w_v);
        node.w_spec = if (std.mem.eql(u8, ws, "full")) .full else .auto;
    } else if (w_v != .nil) {
        node.w_spec = .fixed;
        node.w_val = try asFloat(w_v, "commit-ui!");
    }

    const h_v = try mapGet(m, "height");
    if (h_v.is(.keyword)) {
        const hs = kwBytes(h_v);
        node.h_spec = if (std.mem.eql(u8, hs, "full")) .full else .auto;
    } else if (h_v != .nil) {
        node.h_spec = .fixed;
        node.h_val = try asFloat(h_v, "commit-ui!");
    }

    node.grow = asBool(try mapGet(m, "grow"));

    const pad_v = try mapGet(m, "padding");
    if (pad_v != .nil) {
        if (pad_v.isFix() or pad_v.is(.double)) {
            const p = try asFloat(pad_v, "commit-ui!");
            node.pad_top = p;
            node.pad_right = p;
            node.pad_bottom = p;
            node.pad_left = p;
        } else {
            var ps = try api.seq.seq(pad_v);
            var vals = [_]f32{ 0, 0, 0, 0 };
            var pn: usize = 0;
            while (ps != .nil and pn < 4) {
                vals[pn] = try asFloat(try api.seq.first(ps), "commit-ui!");
                pn += 1;
                ps = try api.seq.next(ps);
            }
            if (pn == 2) {
                node.pad_top = vals[0];
                node.pad_bottom = vals[0];
                node.pad_left = vals[1];
                node.pad_right = vals[1];
            } else if (pn == 4) {
                node.pad_top = vals[0];
                node.pad_right = vals[1];
                node.pad_bottom = vals[2];
                node.pad_left = vals[3];
            }
        }
    }

    const gap_v = try mapGet(m, "gap");
    if (gap_v != .nil) node.gap = try asFloat(gap_v, "commit-ui!");

    node.align_items = parseAlign(try mapGet(m, "align"));
    node.justify = parseAlign(try mapGet(m, "justify"));
    node.bg = parseColorField(try mapGet(m, "bg"), .{});
    const bw_v = try mapGet(m, "border");
    if (bw_v != .nil) node.border_w = try asFloat(bw_v, "commit-ui!");
    node.border_col = parseColorField(try mapGet(m, "border-color"), .{});
    const rad_v = try mapGet(m, "radius");
    if (rad_v != .nil) node.radius = try asFloat(rad_v, "commit-ui!");
    const sh_v = try mapGet(m, "shadow");
    if (sh_v != .nil) {
        if (sh_v.is(.keyword)) {
            const ss = kwBytes(sh_v);
            node.shadow_sigma = if (std.mem.eql(u8, ss, "lg")) 14.0 else if (std.mem.eql(u8, ss, "md")) 8.0 else 4.0;
        } else {
            node.shadow_sigma = try asFloat(sh_v, "commit-ui!");
        }
    }
    // :blur true, or a map of glass parameters as a window rule's :glass
    // (T440: a tab pill's lens fits its height).
    const blur_v = try mapGet(m, "blur");
    if (blur_v.is(.array_map) or blur_v.is(.hash_map)) {
        node.blur = true;
        node.glass = try glassOverride(blur_v);
    } else node.blur = asBool(blur_v);

    const txt_v = try mapGet(m, "text");
    if (txt_v.is(.string)) {
        const ref = tree.internText(api.str.bytesOf(txt_v));
        node.text_off = ref.off;
        node.text_len = ref.len;
    }
    const fs_v = try mapGet(m, "font-size");
    if (fs_v != .nil) node.font_size = try asFloat(fs_v, "commit-ui!");
    node.text_col = parseColorField(try mapGet(m, "color"), node.text_col);
    node.text_align = parseAlign(try mapGet(m, "text-align"));
    node.bold = asBool(try mapGet(m, "bold"));

    const pval_v = try mapGet(m, "value");
    if (pval_v != .nil and node.kind == .progress) node.progress_val = try asFloat(pval_v, "commit-ui!");
    node.progress_fill = parseColorField(try mapGet(m, "fill"), .{ .r = 0.796, .g = 0.651, .b = 0.969, .a = 1.0 });
    node.progress_track = parseColorField(try mapGet(m, "track"), .{ .r = 0.192, .g = 0.196, .b = 0.267, .a = 1.0 });

    const click_v = try mapGet(m, "click-id");
    if (click_v != .nil) node.click_id = @intCast(@max(0, try asInt(click_v, "commit-ui!")));
    const anim_v = try mapGet(m, "anim-id");
    if (anim_v != .nil) node.anim_id = @intCast(@max(0, try asInt(anim_v, "commit-ui!")));

    const idx = tree.addNode(parent, node) catch return;

    const children_v = try mapGet(m, "children");
    if (children_v != .nil) {
        var cs = try api.seq.seq(children_v);
        while (cs != .nil) {
            const ch = try api.seq.first(cs);
            try buildUiNode(tree, idx, ch, depth + 1);
            cs = try api.seq.next(cs);
        }
    }
}

var measure_scale: f32 = 1.0;

/// ui.zig's text measure: the run as the renderer will lay it out at the output's scale.
fn measureText(ctx: *anyopaque, text: []const u8, font_size: f32, bold: bool) f32 {
    const atlas: *@TypeOf(comp.gpu.atlas) = @ptrCast(@alignCast(ctx));
    const px: u16 = @intFromFloat(@max(8.0, @round(font_size * measure_scale)));
    var it = atlas.layout(text, px, bold);
    var w: f32 = 0;
    while (it.next()) |p| w = p.pen_x + p.g.advance_x;
    return w / measure_scale;
}

/// The logical box the UI tree draws in (cards with their shadows, and text),
/// padded for glyphs that hang past their run; null when it draws nothing.
fn uiBounds(tree: *const ui_mod.UiTree) ?scene_mod.FRect {
    return codecs.uiBounds(tree);
}

/// Damage the UI tree's box at the output's scale (physical px).
fn damageUi(b: scene_mod.FRect, scale: f32) void {
    const x0: i32 = @intFromFloat(@floor(b.x * scale));
    const y0: i32 = @intFromFloat(@floor(b.y * scale));
    const x1: i32 = @intFromFloat(@ceil((b.x + b.w) * scale));
    const y1: i32 = @intFromFloat(@ceil((b.y + b.h) * scale));
    comp.scene.addDamage(.{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 });
}

fn commitUiF(args: []Value) E!Value {
    try arity(args, 1, "commit-ui!");
    var lw: f32 = @floatFromInt(limits.m1_logical_width);
    var lh: f32 = @floatFromInt(limits.m1_logical_height);
    var scale: ?f32 = null;
    var infos: [limits.outputs_max]hal.OutputInfo = undefined;
    if (comp.outputInfos(&infos).len > 0) {
        const o = infos[0];
        lw = @as(f32, @floatFromInt(o.w)) / o.scale;
        lh = @as(f32, @floatFromInt(o.h)) / o.scale;
        measure_scale = o.scale;
        scale = o.scale;
    }
    // Atomic SceneTransaction: while a layout barrier is pending, stage the
    // new UI tree separately so the active frame never renders the new tab bar
    // or pills ahead of the windows they belong to. applyStagedTransaction()
    // commits it and starts ui_motion on the exact barrier-flip frame.
    if (comp.scene.has_pending) {
        comp.staged_ui_tree.reset();
        if (args[0] != .nil) {
            try buildUiNode(&comp.staged_ui_tree, -1, args[0], 0);
            if (comp.gpu.atlas.isReady()) comp.staged_ui_tree.measure = .{ .ctx = &comp.gpu.atlas, .width = measureText };
            comp.staged_ui_tree.solve(lw, lh);
        }
        comp.has_staged_ui = true;
        return Value.makeFix(@intCast(comp.staged_ui_tree.quads_len));
    }
    comp.has_staged_ui = false;
    // Only what the old and the new tree cover changes on screen.
    const before = uiBounds(&comp.scene.ui_tree);
    // Where each tab pill is drawn now, mid-spring too (T440).
    comp.scene.ui_motion.capture(&comp.scene.ui_tree);
    comp.scene.ui_tree.reset();
    if (args[0] != .nil) {
        try buildUiNode(&comp.scene.ui_tree, -1, args[0], 0);
        if (comp.gpu.atlas.isReady()) comp.scene.ui_tree.measure = .{ .ctx = &comp.gpu.atlas, .width = measureText };
        comp.scene.ui_tree.solve(lw, lh);
    }
    // Pills that moved spring from where they were (drawn so already).
    comp.scene.ui_motion.start(&comp.scene.ui_tree);
    if (scale) |s| {
        if (before) |b| damageUi(b, s);
        if (uiBounds(&comp.scene.ui_tree)) |b| damageUi(b, s);
        comp.scheduleDamaged();
    } else {
        comp.scheduleAllOutputs();
    }
    return Value.makeFix(@intCast(comp.scene.ui_tree.quads_len));
}

fn setVisualsF(args: []Value) E!Value {
    try arity(args, 1, "set-visuals!");
    const m = args[0];
    const blur_v = try mapGet(m, "blur");
    if (blur_v != .nil) comp.scene.blur_enabled = asBool(blur_v);
    const passes_v = try mapGet(m, "blur-passes");
    if (passes_v != .nil) comp.scene.blur_passes = @intCast(std.math.clamp(try asInt(passes_v, "set-visuals!"), 1, 4));
    const off_v = try mapGet(m, "blur-offset");
    if (off_v != .nil) comp.scene.blur_offset = try asFloat(off_v, "set-visuals!");
    const rad_v = try mapGet(m, "radius");
    if (rad_v != .nil) comp.scene.corner_radius = try asFloat(rad_v, "set-visuals!");
    const g = &comp.scene.glass;
    const refr_v = try mapGet(m, "glass-refraction");
    if (refr_v != .nil) g.refraction = try asFloat(refr_v, "set-visuals!");
    const bezel_v = try mapGet(m, "glass-bezel");
    if (bezel_v != .nil) g.bezel = try asFloat(bezel_v, "set-visuals!");
    const sharp_v = try mapGet(m, "glass-sharp");
    if (sharp_v != .nil) g.sharp = std.math.clamp(try asFloat(sharp_v, "set-visuals!"), 0.0, 1.0);
    const hl_v = try mapGet(m, "glass-highlight");
    if (hl_v != .nil) g.highlight = try asFloat(hl_v, "set-visuals!");
    const tint_v = try mapGet(m, "glass-tint");
    if (tint_v.is(.string)) {
        const tc = ui_mod.Color.parseHex(api.str.bytesOf(tint_v), 1.0);
        g.tint = .{ tc.r, tc.g, tc.b, g.tint[3] };
    }
    const lv_v = try mapGet(m, "glass-blur");
    if (lv_v != .nil) g.levels = @intCast(std.math.clamp(try asInt(lv_v, "set-visuals!"), 1, 3));
    const tint_a_v = try mapGet(m, "glass-tint-alpha");
    if (tint_a_v != .nil) g.tint[3] = std.math.clamp(try asFloat(tint_a_v, "set-visuals!"), 0.0, 1.0);
    // :glass false turns every glass off at once, whatever the rules say.
    const glass_v = try mapGet(m, "glass");
    if (glass_v != .nil) comp.scene.glass_enabled = asBool(glass_v);
    const layers_v = try mapGet(m, "glass-layers");
    if (layers_v != .nil) comp.scene.glass_layers = asBool(layers_v);
    // :resize-ms glides window and pane resizes over that many ms; 0 is instant.
    const motion_v = try mapGet(m, "resize-ms");
    if (motion_v != .nil) comp.scene.motion_ms = @intCast(std.math.clamp(try asInt(motion_v, "set-visuals!"), 0, 1000));
    // :tab-ms springs tab pills to their new places (T440); 0 is instant.
    const tab_v = try mapGet(m, "tab-ms");
    if (tab_v != .nil) comp.scene.ui_motion.ms = @intCast(std.math.clamp(try asInt(tab_v, "set-visuals!"), 0, 1000));
    comp.gpu.glass.invalidateAll();
    comp.scheduleAllOutputs();
    return .nil;
}

fn loadWallpaperF(args: []Value) E!Value {
    try arity(args, 1, "load-wallpaper!");
    const path = try asBytes(args[0], "load-wallpaper!");
    const ok = comp.gpu.loadWallpaperJpeg(path);
    comp.scene.wallpaper_loaded = ok;
    comp.scene.markFullDamage();
    comp.scheduleAllOutputs();
    return if (ok) .true else .false;
}

/// (set-damage-check! on?): compare every composed frame with a full redraw
/// that rebuilds every glass blur, counting frames that differ in perf
/// (:damage-checked, :damage-mismatch). For tests: it doubles each frame.
fn setDamageCheckF(args: []Value) E!Value {
    try arity(args, 1, "set-damage-check!");
    comp.gpu.damage_check = asBool(args[0]);
    return .nil;
}

/// (set-frame-audit! on?): enable/disable compositor-internal flicker & pixel oracle.
fn setFrameAuditF(args: []Value) E!Value {
    try arity(args, 1, "set-frame-audit!");
    comp.gpu.audit.enabled = asBool(args[0]);
    return .nil;
}

/// (reset-frame-audit!): zero all frame-audit counters while keeping enabled state.
fn resetFrameAuditF(args: []Value) E!Value {
    try arity(args, 0, "reset-frame-audit!");
    comp.gpu.audit.reset(comp.scene.perf.mismatch_frames, comp.scene.perf.gap_frames);
    return .nil;
}

/// (frame-audit): return flicker & invariant oracle counters.
fn frameAuditF(args: []Value) E!Value {
    try arity(args, 0, "frame-audit");
    const a = &comp.gpu.audit;
    const p = &comp.scene.perf;
    const dm = p.mismatch_frames -| a.base_mismatch_frames;
    const dg = p.gap_frames -| a.base_gap_frames;
    return api.coll.mapFromKvs(&.{
        try kwV("enabled"),         if (a.enabled) Value.true else Value.false,
        try kwV("frames-audited"),  Value.makeFix(@intCast(a.frames_audited)),
        try kwV("ui-desync"),       Value.makeFix(@intCast(a.ui_desync_frames)),
        try kwV("tab-leak"),        Value.makeFix(@intCast(a.tab_leak_frames)),
        try kwV("blank-pane"),      Value.makeFix(@intCast(a.blank_pane_frames)),
        try kwV("hole"),            Value.makeFix(@intCast(a.hole_frames)),
        try kwV("reversal"),        Value.makeFix(@intCast(a.reversal_frames)),
        try kwV("grid-frames"),     Value.makeFix(@intCast(a.grid_frames)),
        try kwV("mismatch-frames"), Value.makeFix(@intCast(dm)),
        try kwV("gap-frames"),      Value.makeFix(@intCast(dg)),
    }, false);
}

/// (set-video-plane! on?): whether a video subsurface may go on the overlay
/// plane (T477, render/plane.zig); off composes every video as before, for
/// comparing the two (test/video_power.bb). On by default.
fn setVideoPlaneF(args: []Value) E!Value {
    try arity(args, 1, "set-video-plane!");
    comp.gpu.video_plane_off = !asBool(args[0]);
    comp.scheduleAllOutputs();
    return .nil;
}

/// Reset the GPU-time ring, so perf's :gpu-p50-us and :gpu-p99-us cover
/// only frames from now on.
fn resetGpuTimesF(args: []Value) E!Value {
    try arity(args, 0, "reset-gpu-times!");
    comp.scene.perf.gpu_count = 0;
    comp.scene.perf.gpu_idx = 0;
    return .nil;
}

fn screenshotF(args: []Value) E!Value {
    try arity(args, 1, "screenshot!");
    const path = try asBytes(args[0], "screenshot!");
    comp.gpu.requestScreenshot(path);
    comp.scheduleAllOutputs();
    return .nil;
}

fn lastPixelHashF(args: []Value) E!Value {
    try arity(args, 0, "last-pixel-hash");
    return Value.makeFix(@intCast(comp.gpu.last_pixel_hash & 0x0000_ffff_ffff_ffff));
}

fn ipcReplyF(args: []Value) E!Value {
    try arity(args, 2, "ipc-reply!");
    const ticket: u64 = @intCast(@max(0, try asInt(args[0], "ipc-reply!")));
    const txt = try asBytes(args[1], "ipc-reply!");
    comp.ipc.reply(ticket, txt);
    return .nil;
}

fn ipcBroadcastF(args: []Value) E!Value {
    try arity(args, 1, "ipc-broadcast!");
    const txt = try asBytes(args[0], "ipc-broadcast!");
    comp.ipc.broadcastEvent(txt);
    return .nil;
}

fn perfF(args: []Value) E!Value {
    try arity(args, 0, "perf");
    const p = &comp.scene.perf;
    return api.coll.mapFromKvs(&.{
        try kwV("frames"),          Value.makeFix(@intCast(p.frames_total)),
        try kwV("direct-scanout"),  Value.makeFix(@intCast(p.direct_scanout_frames)),
        try kwV("dmabuf-feedback"), Value.makeFix(@intCast(p.dmabuf_feedback_sent)),
        try kwV("acquire-waits"),   Value.makeFix(@intCast(p.acquire_waits)),
        try kwV("overlay-frames"),  Value.makeFix(@intCast(p.overlay_frames)),
        try kwV("video-plane"),     Value.makeFix(@intCast(p.video_plane_frames)),
        try kwV("video-plane-rejected"), Value.makeFix(@intCast(p.video_plane_rejected)),
        try kwV("partial-damage"),  Value.makeFix(@intCast(p.partial_damage_frames)),
        try kwV("full-damage"),     Value.makeFix(@intCast(p.full_damage_frames)),
        try kwV("wp-cpu-bytes"),    Value.makeFix(@intCast(comp.gpu.wallpaperCpuBytes())),
        try kwV("p50-us"),          Value.makeFix(@intCast(p.percentileUs(50))),
        try kwV("p99-us"),          Value.makeFix(@intCast(p.percentileUs(99))),
        try kwV("last-us"),         Value.makeFix(@intCast(p.last_render_us)),
        try kwV("blur-run"),        Value.makeFix(@intCast(p.blur_passes_run)),
        try kwV("blur-skipped"),    Value.makeFix(@intCast(p.blur_passes_skipped)),
        try kwV("glass-bg"),        Value.makeFix(@intCast(p.glass_bg_builds)),
        try kwV("glass-live"),      Value.makeFix(@intCast(p.glass_live_builds)),
        try kwV("glass-reused"),    Value.makeFix(@intCast(p.glass_live_reused)),
        try kwV("client-commits"),  Value.makeFix(@intCast(p.client_commits)),
        try kwV("repaint-px"),      Value.makeFix(@intCast(p.repaint_px)),
        try kwV("gpu-frames"),      Value.makeFix(@intCast(p.gpu_frames)),
        try kwV("gpu-p50-us"),      Value.makeFix(@intCast(p.gpuPercentileUs(50))),
        try kwV("gpu-p99-us"),      Value.makeFix(@intCast(p.gpuPercentileUs(99))),
        try kwV("lat-n"),           Value.makeFix(@intCast(p.lat_count)),
        try kwV("lat-p50-us"),      Value.makeFix(@intCast(p.latencyPercentileUs(50))),
        try kwV("lat-p99-us"),      Value.makeFix(@intCast(p.latencyPercentileUs(99))),
        try kwV("damage-checked"),  Value.makeFix(@intCast(p.damage_checked)),
        try kwV("damage-mismatch"), Value.makeFix(@intCast(p.damage_mismatch_frames)),
        try kwV("damage-mismatch-px"), Value.makeFix(@intCast(p.damage_mismatch_px_max)),
        try kwV("barriers"),        Value.makeFix(@intCast(p.barriers_committed)),
        try kwV("barrier-timeout"), Value.makeFix(@intCast(p.barriers_timed_out)),
        try kwV("roder-ok"),       Value.makeFix(@intCast(comp.roder.pushes_ok)),
        try kwV("roder-err"),      Value.makeFix(@intCast(comp.roder.pushes_err)),
        try kwV("dropped-events"),  Value.makeFix(@intCast(comp.events.dropped)),
        try kwV("dbus"),            try strV(if (!comp.dbus_wanted) "off" else @tagName(comp.dbus.state)),
        try kwV("mismatch-frames"), Value.makeFix(@intCast(p.mismatch_frames)),
        try kwV("gap-frames"),      Value.makeFix(@intCast(p.gap_frames)),
        try kwV("opened-now"),      Value.makeFix(@intCast(p.layouts_opened_now)),
        try kwV("staged-at-us"),    Value.makeFix(@intCast(p.staged_at_us)),
        try kwV("flip-wait-us"),    Value.makeFix(@intCast(@max(0, p.last_flip_wait_us))),
        try kwV("seat-focus"),      Value.makeFix(@intCast(comp.focused_win_id)),
        try kwV("layout-pending"),  if (comp.scene.has_pending) Value.true else Value.false,
    }, false);
}

/// The clock frame-times and perf use, in us, so tests can line them up.
fn clockUsF(args: []Value) E!Value {
    try arity(args, 0, "clock-us");
    return Value.makeFix(@intCast(comp.nowUs()));
}

/// (advance-clock! ms): from the first call that clock stands still, and each
/// call moves it ms on. Headless only: a session would freeze.
fn advanceClockF(args: []Value) E!Value {
    try arity(args, 1, "advance-clock!");
    if (comp.mode != .headless) return fail("advance-clock!: only with --headless", .{});
    const ms = std.math.cast(u31, try asInt(args[0], "advance-clock!")) orelse return fail("advance-clock!: ms out of range", .{});
    comp.advanceClock(ms);
    return .nil;
}

/// Start times (us, oldest first) of the last frames, for pacing checks.
fn frameTimesF(args: []Value) E!Value {
    try arity(args, 0, "frame-times");
    const p = &comp.scene.perf;
    var out: [limits.perf_ring_max]Value = undefined;
    var n: usize = 0;
    var i: usize = 0;
    while (i < limits.perf_ring_max) : (i += 1) {
        const t = p.frame_start_us[(p.frame_ts_idx + i) % limits.perf_ring_max];
        if (t == 0) continue;
        out[n] = Value.makeFix(@intCast(t));
        n += 1;
    }
    return api.coll.vectorFrom(out[0..n]);
}

fn defN(n: *api.value.Namespace, name: []const u8, f: *const fn ([]Value) E!Value) !void {
    var full: [64]u8 = undefined;
    const s = std.fmt.bufPrint(&full, "segel.core/{s}", .{name}) catch name;
    _ = try api.ns.defNative(n, name, try api.builtins.makeNative(s, f));
}

fn hotswapLoadF(args: []Value) E!Value {
    try arity(args, 2, "hotswap-load!");
    const slot_name = try asBytes(args[0], "hotswap-load!");
    if (!args[1].is(.string)) return fail("hotswap-load!: path must be string", .{});
    const path = api.str.bytesOf(args[1]);
    const id = hotswap.slotIdByName(slot_name) orelse return fail("hotswap-load!: unknown slot {s}", .{slot_name});
    const seq = hotswap.loadSlot(id, path) catch |err| return fail("hotswap-load!: {s}", .{@errorName(err)});
    return Value.makeFix(@intCast(seq));
}

fn hotswapSchemaF(args: []Value) E!Value {
    try arity(args, 1, "hotswap-schema");
    const slot_name = try asBytes(args[0], "hotswap-schema");
    const id = hotswap.slotIdByName(slot_name) orelse return Value.nil;
    var buf: [16]u8 = undefined;
    const hex = std.fmt.bufPrint(&buf, "{x:0>16}", .{hotswap.hot_slots[id].expected_schema_hash}) catch unreachable;
    return strV(hex);
}

fn hotswapStatusF(args: []Value) E!Value {
    try arity(args, 1, "hotswap-status");
    const slot_name = try asBytes(args[0], "hotswap-status");
    const id = hotswap.slotIdByName(slot_name) orelse return Value.nil;
    const s = &hotswap.hot_slots[id];
    var hex_buf: [16]u8 = undefined;
    const hex = std.fmt.bufPrint(&hex_buf, "{x:0>16}", .{s.expected_schema_hash}) catch unreachable;
    return api.coll.mapFromKvs(&.{
        try kwV("schema-hash"),    try strV(hex),
        try kwV("active-seq"),     Value.makeFix(@intCast(s.active_seq)),
        try kwV("swap-count"),     Value.makeFix(@intCast(s.swap_count)),
        try kwV("rollback-count"), Value.makeFix(@intCast(s.rollback_count)),
        try kwV("needs-reapply"),  Value.bool_(s.needs_reapply),
        try kwV("last-fault"),     try strV(s.lastFaultSlice()),
    }, false);
}

pub fn define() !void {
    try codecs.initKeywordCache();
    const n = try api.ns.findOrCreateNs(try api.ns.intern(null, "segel.core"));
    try defN(n, "step!", stepF);
    try defN(n, "running?", runningF);
    try defN(n, "quit!", quitF);
    try defN(n, "socket-name", socketNameF);
    try defN(n, "ipc-path", ipcPathF);
    try defN(n, "output-size", outputSizeF);
    try defN(n, "layer-reserved", layerReservedF);
    try defN(n, "render-now!", renderNowF);
    try defN(n, "set-damage-check!", setDamageCheckF);
    try defN(n, "set-frame-audit!", setFrameAuditF);
    try defN(n, "reset-frame-audit!", resetFrameAuditF);
    try defN(n, "frame-audit", frameAuditF);
    try defN(n, "set-video-plane!", setVideoPlaneF);
    try defN(n, "reset-gpu-times!", resetGpuTimesF);
    try defN(n, "set-lid!", setLidF);
    try defN(n, "outputs", outputsF);
    try defN(n, "focus!", focusF);
    try defN(n, "add-headless-output!", addHeadlessOutputF);
    try defN(n, "remove-output!", removeOutputF);
    try defN(n, "gesture!", gestureF);
    try defN(n, "set-touchpad!", setTouchpadF);
    try defN(n, "set-cursor!", setCursorF);
    try defN(n, "tap!", tapF);
    try defN(n, "scroll!", scrollF);
    try defN(n, "popup-state", popupStateF);
    try defN(n, "idle-state", idleStateF);
    try defN(n, "close!", closeF);
    try defN(n, "windows-raw", windowsRawF);
    try defN(n, "scene-windows", sceneWindowsF);
    try defN(n, "commit-layout!", commitLayoutF);
    try defN(n, "clear-bindings!", clearBindingsF);
    try defN(n, "initial-configure!", initialConfigureF);
    try defN(n, "preconfigure!", preconfigureF);
    try defN(n, "set-layout-wait!", setLayoutWaitF);
    try defN(n, "add-binding!", addBindingF);
    try defN(n, "add-leader-node!", addLeaderNodeF);
    try defN(n, "add-app-route!", addAppRouteF);
    try defN(n, "set-overlay-grab!", setOverlayGrabF);
    try defN(n, "set-leader-active!", setLeaderActiveF);
    try defN(n, "inject-key!", injectKeyF);
    try defN(n, "send-key!", sendKeyF);
    try defN(n, "inject-pointer!", injectPointerF);
    try defN(n, "inject-button!", injectButtonF);
    try defN(n, "set-annotations!", setAnnotationsF);
    try defN(n, "annotations", annotationsF);
    try defN(n, "frame-state", frameStateF);
    try defN(n, "agent-seat-state", agentSeatStateF);
    try defN(n, "set-agent-seat!", setAgentSeatF);
    try defN(n, "agent-key!", agentKeyF);
    try defN(n, "agent-pointer!", agentPointerF);
    try defN(n, "agent-click!", agentClickF);
    try defN(n, "inject-evdev!", injectEvdevF);
    try defN(n, "tick-input-deadlines!", tickInputDeadlinesF);
    try defN(n, "dump-input-trace!", dumpInputTraceF);
    try defN(n, "replay-input-trace!", replayInputTraceF);
    try defN(n, "cursor-pos", cursorPosF);
    try defN(n, "cursor-info", cursorInfoF);
    try defN(n, "lock-software-cursors!", lockSoftwareCursorsF);
    try defN(n, "spawn-detached!", spawnDetachedF);
    try defN(n, "greetd-connect!", greetdConnectF);
    try defN(n, "greetd-send!", greetdSendF);
    try defN(n, "greetd-connected?", greetdConnectedF);
    try defN(n, "commit-ui!", commitUiF);
    try defN(n, "set-visuals!", setVisualsF);
    try defN(n, "load-wallpaper!", loadWallpaperF);
    try defN(n, "screenshot!", screenshotF);
    try defN(n, "last-pixel-hash", lastPixelHashF);
    try defN(n, "ipc-reply!", ipcReplyF);
    try defN(n, "ipc-broadcast!", ipcBroadcastF);
    try defN(n, "perf", perfF);
    try defN(n, "frame-times", frameTimesF);
    try defN(n, "clock-us", clockUsF);
    try defN(n, "advance-clock!", advanceClockF);
    try defN(n, "db-open!", db_mod.dbOpenF);
    try defN(n, "db-exec!", db_mod.dbExecF);
    try defN(n, "db-query", db_mod.dbQueryF);
    try defN(n, "hotswap-load!", hotswapLoadF);
    try defN(n, "hotswap-schema", hotswapSchemaF);
    try defN(n, "hotswap-status", hotswapStatusF);
}
