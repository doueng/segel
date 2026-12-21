//! Frame-boundary live native hot-swap host runtime (Stage 1).
//!
//! Static .bss `hot_slots` keeps fixed addresses inside non-PIE `segel` so
//! `snabb`'s `--dump-image` heap never captures pointers into `dlopen`'d .so
//! modules. Every swapped call executes inside pure-Zig `HotGuard`
//! (`saveCtx`/`restoreCtx` + `SIGSEGV`/`SIGBUS`/`SIGILL`/`SIGTRAP` +
//! `malmHostTrapUnwind`), rolling back `active_vtable = prev_vtable` within a
//! single frame on fault. Zero `.c` source files.
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const ui_motion_malm = @import("render/ui_motion_malm.zig");
const ui_motion_ease = @import("render/ui_motion_ease.zig");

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

// =========================================================================
// Pure-Zig dlopen / dlsym / dlclose (libc when linked, stubs otherwise)
// =========================================================================

const RTLD_LOCAL: c_int = 0;
const RTLD_NOW: c_int = 2;

const dl_c = if (builtin.link_libc) struct {
    extern "c" fn dlopen(filename: ?[*:0]const u8, flags: c_int) ?*anyopaque;
    extern "c" fn dlsym(handle: ?*anyopaque, symbol: [*:0]const u8) ?*anyopaque;
    extern "c" fn dlclose(handle: *anyopaque) c_int;
} else struct {
    fn dlopen(_: ?[*:0]const u8, _: c_int) ?*anyopaque {
        return null;
    }
    fn dlsym(_: ?*anyopaque, _: [*:0]const u8) ?*anyopaque {
        return null;
    }
    fn dlclose(_: *anyopaque) c_int {
        return 0;
    }
};

fn dlOpen(path: [*:0]const u8) ?*anyopaque {
    return dl_c.dlopen(path, RTLD_LOCAL | RTLD_NOW);
}

fn dlSym(handle: *anyopaque, sym: [*:0]const u8) ?*anyopaque {
    return dl_c.dlsym(handle, sym);
}

fn dlClose(handle: *anyopaque) c_int {
    return dl_c.dlclose(handle);
}

// =========================================================================
// Pure-Zig `/proc/self/maps` scanner via Linux syscalls (zero libc FILE*)
// =========================================================================

pub fn soIsMapped(path: []const u8) i32 {
    if (path.len == 0) return 0;
    const fd_rc = linux.open("/proc/self/maps", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (@as(isize, @bitCast(fd_rc)) < 0) return -1;
    const fd: i32 = @intCast(fd_rc);
    defer _ = linux.close(fd);

    const overlap: usize = @min(path.len, 512);
    var buf: [4096]u8 = undefined;
    var carry: usize = 0;

    while (true) {
        const rc = linux.read(fd, buf[carry..].ptr, buf.len - carry);
        const s: isize = @bitCast(rc);
        if (s < 0) {
            if (linux.errno(rc) == .INTR) continue;
            break;
        }
        if (rc == 0) break;
        const total = carry + rc;
        if (std.mem.indexOf(u8, buf[0..total], path) != null) return 1;
        if (total > overlap and overlap > 1) {
            const keep = overlap - 1;
            std.mem.copyForwards(u8, buf[0..keep], buf[total - keep .. total]);
            carry = keep;
        } else {
            carry = 0;
        }
    }
    return 0;
}

// =========================================================================
// Pure-Zig signal-safe saveCtx / restoreCtx (aarch64 + x86_64) & HotGuard
// =========================================================================

const JmpBuf = extern struct {
    regs: [22]u64 = @splat(0),
};

threadlocal var tls_jmp: JmpBuf = .{};
threadlocal var tls_active: bool = false;
threadlocal var tls_err_buf: ?[*]u8 = null;
threadlocal var tls_err_cap: usize = 0;

const SaveCtxFn = *const fn (*JmpBuf) callconv(.c) i32;
const RestoreCtxFn = *const fn (*const JmpBuf, i32) callconv(.c) noreturn;

fn saveCtxNaked() callconv(.naked) void {
    switch (builtin.cpu.arch) {
        .aarch64 => asm volatile (
            \\stp x19, x20, [x0, #0]
            \\stp x21, x22, [x0, #16]
            \\stp x23, x24, [x0, #32]
            \\stp x25, x26, [x0, #48]
            \\stp x27, x28, [x0, #64]
            \\stp x29, x30, [x0, #80]
            \\mov x1, sp
            \\str x1, [x0, #96]
            \\stp d8, d9, [x0, #104]
            \\stp d10, d11, [x0, #120]
            \\stp d12, d13, [x0, #136]
            \\stp d14, d15, [x0, #152]
            \\mov w0, #0
            \\ret
        ),
        .x86_64 => asm volatile (
            \\movq %rbx, 0(%rdi)
            \\movq %rbp, 8(%rdi)
            \\movq %r12, 16(%rdi)
            \\movq %r13, 24(%rdi)
            \\movq %r14, 32(%rdi)
            \\movq %r15, 40(%rdi)
            \\leaq 8(%rsp), %rax
            \\movq %rax, 48(%rdi)
            \\movq (%rsp), %rax
            \\movq %rax, 56(%rdi)
            \\xorl %eax, %eax
            \\retq
        ),
        else => @compileError("hotswap saveCtx supports aarch64 and x86_64"),
    }
}

fn restoreCtxNaked() callconv(.naked) void {
    switch (builtin.cpu.arch) {
        .aarch64 => asm volatile (
            \\ldp x19, x20, [x0, #0]
            \\ldp x21, x22, [x0, #16]
            \\ldp x23, x24, [x0, #32]
            \\ldp x25, x26, [x0, #48]
            \\ldp x27, x28, [x0, #64]
            \\ldp x29, x30, [x0, #80]
            \\ldr x2, [x0, #96]
            \\mov sp, x2
            \\ldp d8, d9, [x0, #104]
            \\ldp d10, d11, [x0, #120]
            \\ldp d12, d13, [x0, #136]
            \\ldp d14, d15, [x0, #152]
            \\cmp w1, #0
            \\csinc w0, w1, wzr, ne
            \\ret
        ),
        .x86_64 => asm volatile (
            \\movq 0(%rdi), %rbx
            \\movq 8(%rdi), %rbp
            \\movq 16(%rdi), %r12
            \\movq 24(%rdi), %r13
            \\movq 32(%rdi), %r14
            \\movq 40(%rdi), %r15
            \\movq 48(%rdi), %rsp
            \\movl %esi, %eax
            \\testl %eax, %eax
            \\jnz 1f
            \\movl $1, %eax
            \\1:
            \\jmpq *56(%rdi)
        ),
        else => @compileError("hotswap restoreCtx supports aarch64 and x86_64"),
    }
}

fn writeErr(msg: []const u8) void {
    const cap = @as(*volatile usize, &tls_err_cap).*;
    const buf = @as(*volatile ?[*]u8, &tls_err_buf).* orelse return;
    if (cap == 0) return;
    const n = @min(msg.len, cap - 1);
    for (0..n) |i| buf[i] = msg[i];
    buf[n] = 0;
}

fn unblockFaultSignals() void {
    var mask = linux.sigemptyset();
    linux.sigaddset(&mask, .SEGV);
    linux.sigaddset(&mask, .BUS);
    linux.sigaddset(&mask, .ILL);
    linux.sigaddset(&mask, .TRAP);
    _ = linux.sigprocmask(linux.SIG.UNBLOCK, &mask, null);
}

fn hotSignalHandler(sig: linux.SIG) callconv(.c) void {
    if (!@as(*volatile bool, &tls_active).*) {
        const dfl: linux.Sigaction = .{
            .handler = .{ .handler = linux.SIG.DFL },
            .mask = linux.sigemptyset(),
            .flags = 0,
        };
        _ = linux.sigaction(sig, &dfl, null);
        _ = linux.tkill(linux.gettid(), sig);
        return;
    }
    const name: []const u8 = switch (sig) {
        .SEGV => "SIGSEGV",
        .BUS => "SIGBUS",
        .ILL => "SIGILL",
        .TRAP => "SIGTRAP",
        else => "signal",
    };
    writeErr(name);
    @as(*volatile bool, &tls_active).* = false;
    unblockFaultSignals();
    const restore_fn: RestoreCtxFn = @ptrCast(&restoreCtxNaked);
    const sig_num: i32 = @intCast(@intFromEnum(sig));
    restore_fn(&tls_jmp, if (sig_num != 0) sig_num else 1);
}

pub fn malmHostTrapUnwind(msg: [*]const u8, len: usize) callconv(.c) noreturn {
    if (@as(*volatile bool, &tls_active).*) {
        writeErr(msg[0..len]);
        @as(*volatile bool, &tls_active).* = false;
        const restore_fn: RestoreCtxFn = @ptrCast(&restoreCtxNaked);
        restore_fn(&tls_jmp, 255);
    }
    @trap();
}

noinline fn runProtected(func: *const fn (*anyopaque) callconv(.c) void, ctx: *anyopaque) void {
    @as(*volatile bool, &tls_active).* = true;
    func(ctx);
    @as(*volatile bool, &tls_active).* = false;
}

var save_ctx_ptr: SaveCtxFn = @ptrCast(&saveCtxNaked);

noinline fn hotGuardCall(
    func: *const fn (*anyopaque) callconv(.c) void,
    ctx: *anyopaque,
    err_buf: [*]u8,
    err_cap: usize,
) i32 {
    const sa: linux.Sigaction = .{
        .handler = .{ .handler = &hotSignalHandler },
        .mask = linux.sigemptyset(),
        .flags = linux.SA.NODEFER,
    };
    var old_segv: linux.Sigaction = undefined;
    var old_bus: linux.Sigaction = undefined;
    var old_ill: linux.Sigaction = undefined;
    var old_trap: linux.Sigaction = undefined;

    _ = linux.sigaction(.SEGV, &sa, &old_segv);
    _ = linux.sigaction(.BUS, &sa, &old_bus);
    _ = linux.sigaction(.ILL, &sa, &old_ill);
    _ = linux.sigaction(.TRAP, &sa, &old_trap);

    @as(*volatile ?[*]u8, &tls_err_buf).* = err_buf;
    @as(*volatile usize, &tls_err_cap).* = err_cap;
    if (err_cap > 0) err_buf[0] = 0;

    // Volatile indirection prevents LLVM from assuming saveCtx returns once.
    const save_fn = @as(*volatile SaveCtxFn, &save_ctx_ptr).*;
    const code = save_fn(&tls_jmp);
    if (code == 0) {
        runProtected(func, ctx);
    }

    @as(*volatile bool, &tls_active).* = false;
    @as(*volatile ?[*]u8, &tls_err_buf).* = null;
    @as(*volatile usize, &tls_err_cap).* = 0;
    _ = linux.sigaction(.SEGV, &old_segv, null);
    _ = linux.sigaction(.BUS, &old_bus, null);
    _ = linux.sigaction(.ILL, &old_ill, null);
    _ = linux.sigaction(.TRAP, &old_trap, null);
    return code;
}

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
    // UiMotion.apply eases through this hook on every frame a pill moves.
    ui_motion_ease.ease = &uiMotionEaseHook;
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
            _ = dlClose(h);
            slot.retiring_handle = null;
            if (slot.retiring_path[0] != 0) {
                const mapped = soIsMapped(std.mem.sliceTo(&slot.retiring_path, 0));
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

    const handle = dlOpen(@ptrCast(&path_z)) orelse return error.DlOpenFailed;
    errdefer _ = dlClose(handle);

    const entry_raw = dlSym(handle, "malm_hotswap_entry_v1") orelse return error.MissingEntrySymbol;
    const entry_fn: EntryFn = @ptrCast(@alignCast(entry_raw));
    const hdr = entry_fn();

    if (hdr.magic != magic_mlm1) return error.InvalidMagic;
    if (hdr.abi_version != slot.expected_abi_version) return error.AbiVersionMismatch;
    if (hdr.schema_hash != slot.expected_schema_hash) return error.SchemaHashMismatch;
    if (hdr.vtable_size != slot.vtable_size) return error.VTableSizeMismatch;

    // Register host panic unwind hook so Malm safety panics roll back instead of abort().
    if (dlSym(handle, "malm_hotswap_set_trap_v1")) |set_raw| {
        const set_fn: SetTrapFn = @ptrCast(@alignCast(set_raw));
        set_fn(&malmHostTrapUnwind);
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
    const code = hotGuardCall(&Trampoline.run, @ptrCast(ctx), &err_buf, err_buf.len);
    if (code == 0) return true;
    const msg = std.mem.sliceTo(&err_buf, 0);
    rollbackSlot(slot_id, if (msg.len > 0) msg else "trap", mark_reapply_on_fault);
    return false;
}

fn uiMotionEaseHook(kind: u8, t: f32) f32 {
    return uiMotionEase(@enumFromInt(kind), t);
}

/// UiMotion's ease, through the ui-motion slot. The static ease runs
/// unguarded; a swapped-in .so runs under the trap guard, and a panic or
/// signal rolls back to `prev_vtable` and reruns it in the same frame.
pub fn uiMotionEase(kind: ui_motion_malm.Kind, t: f32) f32 {
    initDefaults();
    if (hot_slots[slot_ui_motion].active_vtable == hot_slots[slot_ui_motion].static_vtable)
        return ui_motion_malm.ease(kind, t);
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
            malmHostTrapUnwind(m.ptr, m.len);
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

test "hotswap pure-Zig /proc/self/maps scanner finds mapped regions and rejects absent paths" {
    try std.testing.expectEqual(@as(i32, 0), soIsMapped("/nonexistent-segel-hotswap-test-module.so"));
    try std.testing.expectEqual(@as(i32, 1), soIsMapped("[stack]"));
}
