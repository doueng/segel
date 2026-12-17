//! Frame-boundary live native hot-swap host runtime (Stage 1).
//!
//! Static .bss `hot_slots` keeps fixed addresses inside non-PIE `segel` so
//! `snabb`'s `--dump-image` heap never captures pointers into `dlopen`'d .so
//! modules. Every swapped call executes inside `HotGuard` (`sigsetjmp` +
//! `SIGSEGV`/`SIGBUS`/`SIGILL`/`SIGTRAP` + `malm_host_trap_unwind`), rolling
//! back `active_vtable = prev_vtable` within a single frame on fault.
const std = @import("std");
const ui_motion_malm = @import("render/ui_motion_malm.zig");

pub const MalmModuleHeader = ui_motion_malm.MalmModuleHeader;
pub const UiMotionVTable = ui_motion_malm.UiMotionVTable;

pub const magic_mlm1: u32 = 0x4D4C4D31;
pub const max_hot_mods: usize = 8;
pub const max_swaps_cap: u32 = 128;

pub const slot_ui_motion: usize = 0;
pub const slot_scene_state: usize = 1;
pub const slot_glass_shader: usize = 2;

pub const SwapError = error{
    InvalidSlot,
    SwapCapReached,
    DlOpenFailed,
    MissingEntrySymbol,
    InvalidMagic,
    AbiVersionMismatch,
    SchemaHashMismatch,
    VTableSizeMismatch,
    NullVTable,
};

extern fn malm_hot_guard_call(
    func: *const fn (*anyopaque) callconv(.c) void,
    ctx: *anyopaque,
    err_buf: [*]u8,
    err_cap: usize,
) callconv(.c) c_int;

extern fn malm_host_trap_unwind(msg: [*]const u8, len: usize) callconv(.c) noreturn;
extern fn malm_dlopen(path: [*:0]const u8) callconv(.c) ?*anyopaque;
extern fn malm_dlsym(handle: *anyopaque, sym: [*:0]const u8) callconv(.c) ?*anyopaque;
extern fn malm_dlclose(handle: *anyopaque) callconv(.c) c_int;
extern fn malm_so_is_mapped(path: [*:0]const u8) callconv(.c) c_int;

const EntryFn = *const fn () callconv(.c) *const MalmModuleHeader;
const TrapCb = *const fn ([*]const u8, usize) callconv(.c) noreturn;
const SetTrapFn = *const fn (?TrapCb) callconv(.c) void;

pub const HotSlot = struct {
    name: [*:0]const u8 = "",
    initialized: bool = false,
    expected_schema_hash: u64 = 0,
    expected_abi_version: u32 = 1,
    vtable_size: u32 = 0,
    static_vtable: ?*const anyopaque = null,
    active_vtable: ?*const anyopaque = null,
    prev_vtable: ?*const anyopaque = null,
    active_handle: ?*anyopaque = null,
    prev_handle: ?*anyopaque = null,
    retiring_handle: ?*anyopaque = null,
    retiring_path: [256]u8 = @splat(0),
    active_path: [256]u8 = @splat(0),
    prev_path: [256]u8 = @splat(0),
    active_seq: u64 = 0,
    prev_seq: u64 = 0,
    swap_count: u32 = 0,
    unmap_failures: u32 = 0,
    rollback_count: u32 = 0,
    quarantined_seq: u64 = 0,
    needs_reapply: bool = false,
    last_fault: [128]u8 = @splat(0),
    last_fault_len: usize = 0,

    pub fn lastFaultSlice(self: *const HotSlot) []const u8 {
        return self.last_fault[0..self.last_fault_len];
    }
};

/// Static .bss slot table — fixed address in non-PIE segel (`--dump-image` safe).
pub var hot_slots: [max_hot_mods]HotSlot = @splat(.{});

var initialized_defaults: bool = false;

pub fn initDefaults() void {
    if (initialized_defaults) return;
    registerSlot(
        slot_ui_motion,
        "ui-motion",
        ui_motion_malm.UiMotionVTable_schema_hash,
        ui_motion_malm.UiMotionVTable_abi_version,
        @sizeOf(UiMotionVTable),
        @ptrCast(&ui_motion_malm.UiMotionVTable_default),
    );
    initialized_defaults = true;
}

pub fn registerSlot(
    id: usize,
    name: [*:0]const u8,
    schema_hash: u64,
    abi_version: u32,
    vtable_size: u32,
    static_vt: *const anyopaque,
) void {
    std.debug.assert(id < max_hot_mods);
    hot_slots[id] = .{
        .name = name,
        .initialized = true,
        .expected_schema_hash = schema_hash,
        .expected_abi_version = abi_version,
        .vtable_size = vtable_size,
        .static_vtable = static_vt,
        .active_vtable = static_vt,
        .prev_vtable = static_vt,
    };
}

pub fn slotIdByName(name: []const u8) ?usize {
    initDefaults();
    for (&hot_slots, 0..) |*s, i| {
        if (!s.initialized) continue;
        if (std.mem.eql(u8, std.mem.span(s.name), name)) return i;
    }
    return null;
}

fn copyPath(dst: *[256]u8, src: []const u8) void {
    @memset(dst, 0);
    const n = @min(src.len, dst.len - 1);
    @memcpy(dst[0..n], src[0..n]);
}

/// Frame-boundary fence: closes epoch - 2 handle via strict `dlclose` and
/// checks `/proc/self/maps` to track whether glibc unmapped the old .so.
pub fn frameFence() void {
    for (&hot_slots) |*slot| {
        if (slot.retiring_handle) |h| {
            _ = malm_dlclose(h);
            slot.retiring_handle = null;
            if (slot.retiring_path[0] != 0) {
                const mapped = malm_so_is_mapped(@ptrCast(&slot.retiring_path));
                if (mapped > 0) slot.unmap_failures += 1;
                @memset(&slot.retiring_path, 0);
            }
        }
    }
}

/// Atomically installs a pre-flighted .so into `slot_id` at a frame boundary.
/// Rejects invalid magic, ABI version, vtable size, or schema_hash mismatch
/// before touching `active_vtable`.
pub fn loadSlot(slot_id: usize, so_path: []const u8) SwapError!u64 {
    initDefaults();
    if (slot_id >= max_hot_mods or !hot_slots[slot_id].initialized) return error.InvalidSlot;
    const slot = &hot_slots[slot_id];

    // Fallback dev-session cap when glibc refuses to unmap older epochs.
    if (slot.unmap_failures >= max_swaps_cap) return error.SwapCapReached;

    // Retire epoch - 2 before opening a new epoch.
    frameFence();

    var path_z: [256]u8 = @splat(0);
    if (so_path.len >= path_z.len) return error.DlOpenFailed;
    @memcpy(path_z[0..so_path.len], so_path);

    const handle = malm_dlopen(@ptrCast(&path_z)) orelse return error.DlOpenFailed;
    errdefer _ = malm_dlclose(handle);

    const entry_raw = malm_dlsym(handle, "malm_hotswap_entry_v1") orelse return error.MissingEntrySymbol;
    const entry_fn: EntryFn = @ptrCast(@alignCast(entry_raw));
    const hdr = entry_fn();

    if (hdr.magic != magic_mlm1) return error.InvalidMagic;
    if (hdr.abi_version != slot.expected_abi_version) return error.AbiVersionMismatch;
    if (hdr.schema_hash != slot.expected_schema_hash) return error.SchemaHashMismatch;
    if (hdr.vtable_size != slot.vtable_size) return error.VTableSizeMismatch;

    // Register host panic unwind hook so Malm safety panics roll back instead of abort().
    if (malm_dlsym(handle, "malm_hotswap_set_trap_v1")) |set_raw| {
        const set_fn: SetTrapFn = @ptrCast(@alignCast(set_raw));
        set_fn(&malm_host_trap_unwind);
    }

    // Shift 2-slot epoch ring: prev -> retiring (closed on next frameFence).
    slot.retiring_handle = slot.prev_handle;
    slot.retiring_path = slot.prev_path;
    slot.prev_handle = slot.active_handle;
    slot.prev_path = slot.active_path;
    slot.prev_vtable = slot.active_vtable;
    slot.prev_seq = slot.active_seq;

    slot.active_handle = handle;
    copyPath(&slot.active_path, so_path);
    slot.active_vtable = hdr.vtable_ptr;
    slot.active_seq = hdr.build_seq;
    slot.swap_count += 1;
    return hdr.build_seq;
}

/// Rolls `slot_id` back to `prev_vtable` (or `static_vtable` if prev == active),
/// records fault details, and optionally flags `needs_reapply` for large Scene recovery.
pub fn rollbackSlot(slot_id: usize, fault_msg: []const u8, mark_reapply: bool) void {
    const slot = &hot_slots[slot_id];
    slot.quarantined_seq = slot.active_seq;
    slot.active_vtable = if (slot.prev_vtable != slot.active_vtable and slot.prev_vtable != null)
        slot.prev_vtable
    else
        slot.static_vtable;
    slot.active_seq = slot.prev_seq;
    slot.rollback_count += 1;
    if (mark_reapply) slot.needs_reapply = true;
    const n = @min(fault_msg.len, slot.last_fault.len);
    @memcpy(slot.last_fault[0..n], fault_msg[0..n]);
    slot.last_fault_len = n;
}

pub fn callGuarded(
    slot_id: usize,
    comptime Ctx: type,
    ctx: *Ctx,
    comptime thunk: fn (*Ctx) void,
    mark_reapply_on_fault: bool,
) bool {
    const Trampoline = struct {
        fn run(raw: *anyopaque) callconv(.c) void {
            const c: *Ctx = @ptrCast(@alignCast(raw));
            thunk(c);
        }
    };
    var err_buf: [128]u8 = @splat(0);
    const code = malm_hot_guard_call(&Trampoline.run, @ptrCast(ctx), &err_buf, err_buf.len);
    if (code == 0) return true;
    const msg = std.mem.sliceTo(&err_buf, 0);
    rollbackSlot(slot_id, if (msg.len > 0) msg else "trap", mark_reapply_on_fault);
    return false;
}

/// Guarded dispatch for UiMotion spring/ease (automatically rolls back to
/// `prev_vtable` on panic or SIGSEGV and re-runs safely inside the same frame).
pub fn uiMotionEase(kind: ui_motion_malm.Kind, t: f32) f32 {
    initDefaults();
    const Ctx = struct {
        vt: *const UiMotionVTable,
        kind: ui_motion_malm.Kind,
        t: f32,
        out: f32 = 0.0,
    };
    const vt: *const UiMotionVTable = @ptrCast(@alignCast(hot_slots[slot_ui_motion].active_vtable.?));
    var ctx = Ctx{ .vt = vt, .kind = kind, .t = t };
    const ok = callGuarded(slot_ui_motion, Ctx, &ctx, struct {
        fn f(c: *Ctx) void {
            c.out = c.vt.ease(c.kind, c.t);
        }
    }.f, false);
    if (ok) return ctx.out;
    // Same-frame recovery: run rolled-back vtable immediately.
    const fb: *const UiMotionVTable = @ptrCast(@alignCast(hot_slots[slot_ui_motion].active_vtable.?));
    return fb.ease(kind, t);
}

/// Guarded dispatch for small-POD state mutation (<= 32 KiB) with full
/// transactional shadow-copy rollback on trap/signal.
pub fn runWithPodRollback(
    comptime State: type,
    slot_id: usize,
    state: *State,
    comptime op: fn (*const anyopaque, *State) void,
) bool {
    comptime {
        if (@sizeOf(State) > 32 * 1024)
            @compileError("State exceeds 32 KiB shadow-copy limit; use large-state reapply recovery");
    }
    const shadow: State = state.*;
    const Ctx = struct {
        vt: *const anyopaque,
        st: *State,
    };
    var ctx = Ctx{ .vt = hot_slots[slot_id].active_vtable.?, .st = state };
    const ok = callGuarded(slot_id, Ctx, &ctx, struct {
        fn f(c: *Ctx) void {
            op(c.vt, c.st);
        }
    }.f, false);
    if (!ok) {
        state.* = shadow;
        // Re-execute on rolled-back vtable so the frame completes cleanly.
        op(hot_slots[slot_id].active_vtable.?, state);
    }
    return ok;
}

// ---- Unit tests: HotGuard panic + SIGSEGV rollback, shadow restore, schema reject ----

test "hotswap HotGuard catches panic unwind and SIGSEGV with same-frame POD rollback" {
    const SmallPod = extern struct { val: i32 };
    const TestVT = extern struct {
        step: *const fn (*SmallPod) callconv(.c) void,
    };
    const good_step = struct {
        fn f(s: *SmallPod) callconv(.c) void {
            s.val += 10;
        }
    }.f;
    const panic_step = struct {
        fn f(s: *SmallPod) callconv(.c) void {
            s.val = 9999; // corrupt state before panicking
            const m = "planted malm trap";
            malm_host_trap_unwind(m.ptr, m.len);
        }
    }.f;
    const segv_step = struct {
        fn f(s: *SmallPod) callconv(.c) void {
            s.val = -9999; // corrupt state before SIGSEGV
            const bad: *volatile u8 = @ptrFromInt(0x10);
            bad.* = 1;
        }
    }.f;

    const good_vt = TestVT{ .step = &good_step };
    const panic_vt = TestVT{ .step = &panic_step };
    const segv_vt = TestVT{ .step = &segv_step };

    const test_slot: usize = 7;
    registerSlot(test_slot, "test-pod", 0x1122334455667788, 1, @sizeOf(TestVT), @ptrCast(&good_vt));

    // 1. Panic unwind rolls back vtable + restores POD snapshot + re-runs good_vt
    hot_slots[test_slot].prev_vtable = @ptrCast(&good_vt);
    hot_slots[test_slot].active_vtable = @ptrCast(&panic_vt);
    hot_slots[test_slot].active_seq = 42;

    var st = SmallPod{ .val = 5 };
    const ok1 = runWithPodRollback(SmallPod, test_slot, &st, struct {
        fn run(vt_raw: *const anyopaque, s: *SmallPod) void {
            const vt: *const TestVT = @ptrCast(@alignCast(vt_raw));
            vt.step(s);
        }
    }.run);
    try std.testing.expect(!ok1);
    try std.testing.expectEqual(@as(i32, 15), st.val); // 5 restored + 10 from good_vt!
    try std.testing.expectEqual(@as(u32, 1), hot_slots[test_slot].rollback_count);
    try std.testing.expectEqual(@as(u64, 42), hot_slots[test_slot].quarantined_seq);
    try std.testing.expectEqualStrings("planted malm trap", hot_slots[test_slot].lastFaultSlice());

    // 2. Hardware SIGSEGV rolls back vtable + restores POD snapshot + re-runs good_vt
    hot_slots[test_slot].prev_vtable = @ptrCast(&good_vt);
    hot_slots[test_slot].active_vtable = @ptrCast(&segv_vt);
    hot_slots[test_slot].active_seq = 43;

    const ok2 = runWithPodRollback(SmallPod, test_slot, &st, struct {
        fn run(vt_raw: *const anyopaque, s: *SmallPod) void {
            const vt: *const TestVT = @ptrCast(@alignCast(vt_raw));
            vt.step(s);
        }
    }.run);
    try std.testing.expect(!ok2);
    try std.testing.expectEqual(@as(i32, 25), st.val); // 15 restored + 10 from good_vt!
    try std.testing.expectEqual(@as(u32, 2), hot_slots[test_slot].rollback_count);
    try std.testing.expectEqualStrings("SIGSEGV", hot_slots[test_slot].lastFaultSlice());
}

test "hotswap uiMotionEase dispatches through static HotSlot cleanly" {
    initDefaults();
    const v = uiMotionEase(.move, 0.5);
    try std.testing.expect(v > 0.5 and v < 1.2);
}
