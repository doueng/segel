//! Direct SQLite 3.53 (with FTS5 + WAL) bridge using the sqlite3 amalgamation
//! already compiled into fastbb. Used for zero-fork keylog and clipboard history.
const std = @import("std");
const fastbb = @import("fastbb");
const api = fastbb.api;
const Value = api.value.Value;
const E = api.err.Error;

const sqlite3 = opaque {};
const sqlite3_stmt = opaque {};
const SQLITE_OK: c_int = 0;
const SQLITE_ROW: c_int = 100;
const SQLITE_DONE: c_int = 101;
const SQLITE_INTEGER: c_int = 1;
const SQLITE_FLOAT: c_int = 2;
const SQLITE_TEXT: c_int = 3;
const SQLITE_NULL: c_int = 5;
const SQLITE_TRANSIENT: isize = -1;

extern "c" fn sqlite3_open(filename: [*:0]const u8, ppDb: *?*sqlite3) c_int;
extern "c" fn sqlite3_close(db: *sqlite3) c_int;
extern "c" fn sqlite3_exec(db: *sqlite3, sql: [*:0]const u8, cb: ?*anyopaque, arg: ?*anyopaque, errmsg: ?*?[*:0]u8) c_int;
extern "c" fn sqlite3_prepare_v2(db: *sqlite3, zSql: [*]const u8, nByte: c_int, ppStmt: *?*sqlite3_stmt, pzTail: ?*?[*:0]const u8) c_int;
extern "c" fn sqlite3_bind_int64(stmt: *sqlite3_stmt, idx: c_int, val: i64) c_int;
extern "c" fn sqlite3_bind_text(stmt: *sqlite3_stmt, idx: c_int, val: [*]const u8, n: c_int, dtor: isize) c_int;
extern "c" fn sqlite3_step(stmt: *sqlite3_stmt) c_int;
extern "c" fn sqlite3_finalize(stmt: *sqlite3_stmt) c_int;
extern "c" fn sqlite3_column_count(stmt: *sqlite3_stmt) c_int;
extern "c" fn sqlite3_column_type(stmt: *sqlite3_stmt, col: c_int) c_int;
extern "c" fn sqlite3_column_int64(stmt: *sqlite3_stmt, col: c_int) i64;
extern "c" fn sqlite3_column_double(stmt: *sqlite3_stmt, col: c_int) f64;
extern "c" fn sqlite3_column_text(stmt: *sqlite3_stmt, col: c_int) ?[*]const u8;
extern "c" fn sqlite3_column_bytes(stmt: *sqlite3_stmt, col: c_int) c_int;

var g_db: ?*sqlite3 = null;

pub fn openDb(path: []const u8) bool {
    if (g_db) |old| {
        _ = sqlite3_close(old);
        g_db = null;
    }
    var buf: [512]u8 = undefined;
    if (path.len >= buf.len) return false;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;

    var db: ?*sqlite3 = null;
    if (sqlite3_open(@ptrCast(&buf), &db) != SQLITE_OK or db == null) {
        if (db) |d| _ = sqlite3_close(d);
        return false;
    }
    g_db = db;
    _ = sqlite3_exec(db.?, "PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL;", null, null, null);
    return true;
}

pub fn closeDb() void {
    if (g_db) |d| {
        _ = sqlite3_close(d);
        g_db = null;
    }
}

pub fn dbOpenF(args: []Value) E!Value {
    if (args.len != 1 or !args[0].is(.string)) {
        return api.err.throwf(.IllegalArgumentException, "vela.core/db-open!: expected path string", .{});
    }
    return if (openDb(api.str.bytesOf(args[0]))) .true else .false;
}

fn bindParams(stmt: *sqlite3_stmt, params: Value) E!void {
    if (params.isNil()) return;
    var seq = try api.seq.seq(params);
    var idx: c_int = 1;
    while (!seq.isNil() and idx <= 32) {
        const v = try api.seq.first(seq);
        if (v.isFix()) {
            _ = sqlite3_bind_int64(stmt, idx, v.fix());
        } else if (v.is(.string)) {
            const b = api.str.bytesOf(v);
            _ = sqlite3_bind_text(stmt, idx, b.ptr, @intCast(b.len), SQLITE_TRANSIENT);
        } else if (v.is(.keyword)) {
            const b = api.str.bytesOf(v.as(api.value.Keyword).sym.name);
            _ = sqlite3_bind_text(stmt, idx, b.ptr, @intCast(b.len), SQLITE_TRANSIENT);
        }
        idx += 1;
        seq = try api.seq.next(seq);
    }
}

pub fn dbExecF(args: []Value) E!Value {
    if (args.len < 1 or args.len > 2 or !args[0].is(.string)) {
        return api.err.throwf(.ArityException, "vela.core/db-exec!: expected (sql) or (sql params)", .{});
    }
    const db = g_db orelse return .false;
    const sql = api.str.bytesOf(args[0]);
    if (args.len == 1) {
        var buf: [2048]u8 = undefined;
        if (sql.len >= buf.len) return .false;
        @memcpy(buf[0..sql.len], sql);
        buf[sql.len] = 0;
        return if (sqlite3_exec(db, @ptrCast(&buf), null, null, null) == SQLITE_OK) .true else .false;
    }
    var stmt: ?*sqlite3_stmt = null;
    if (sqlite3_prepare_v2(db, sql.ptr, @intCast(sql.len), &stmt, null) != SQLITE_OK or stmt == null) {
        return .false;
    }
    defer _ = sqlite3_finalize(stmt.?);
    try bindParams(stmt.?, args[1]);
    const rc = sqlite3_step(stmt.?);
    return if (rc == SQLITE_DONE or rc == SQLITE_ROW) .true else .false;
}

pub fn dbQueryF(args: []Value) E!Value {
    if (args.len < 1 or args.len > 2 or !args[0].is(.string)) {
        return api.err.throwf(.ArityException, "vela.core/db-query: expected (sql) or (sql params)", .{});
    }
    const db = g_db orelse return api.coll.empty_vector;
    const sql = api.str.bytesOf(args[0]);
    var stmt: ?*sqlite3_stmt = null;
    if (sqlite3_prepare_v2(db, sql.ptr, @intCast(sql.len), &stmt, null) != SQLITE_OK or stmt == null) {
        return api.coll.empty_vector;
    }
    defer _ = sqlite3_finalize(stmt.?);
    if (args.len == 2) try bindParams(stmt.?, args[1]);

    var rows: [256]Value = undefined;
    var rlen: usize = 0;
    const cols: usize = @intCast(@max(0, sqlite3_column_count(stmt.?)));

    while (rlen < rows.len and sqlite3_step(stmt.?) == SQLITE_ROW) {
        var row_vals: [16]Value = undefined;
        const cn = @min(cols, row_vals.len);
        for (0..cn) |ci| {
            const c_idx: c_int = @intCast(ci);
            row_vals[ci] = switch (sqlite3_column_type(stmt.?, c_idx)) {
                SQLITE_INTEGER => Value.makeFix(sqlite3_column_int64(stmt.?, c_idx)),
                SQLITE_FLOAT => blk: {
                    const d = try api.heap.alloc(api.value.Double, 0);
                    d.v = sqlite3_column_double(stmt.?, c_idx);
                    break :blk Value.fromObj(d);
                },
                SQLITE_TEXT => blk: {
                    const p = sqlite3_column_text(stmt.?, c_idx);
                    const blen: usize = @intCast(@max(0, sqlite3_column_bytes(stmt.?, c_idx)));
                    break :blk if (p) |ptr| try api.str.fromBytes(ptr[0..blen]) else try api.str.fromBytes("");
                },
                SQLITE_NULL => .nil,
                else => .nil,
            };
        }
        rows[rlen] = try api.coll.vectorFrom(row_vals[0..cn]);
        rlen += 1;
    }
    return api.coll.vectorFrom(rows[0..rlen]);
}
