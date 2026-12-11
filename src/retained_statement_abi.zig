//! Typed SELECT against an ALREADY OPEN trusted native read handle. No path,
//! context, fallback provider or permission grant can be supplied by this API.
//! This deliberately denotes a held snapshot, never a fresh/current read.
const std = @import("std");
const api = @import("db_saasm_api.zig");
const table = @import("table.zig");
const sql = @import("read_select.zig");
const prepared = @import("prepared_select.zig");
const Allocator = std.mem.Allocator;
const alloc = std.heap.page_allocator;
const ok: u32 = 0;
const invalid: u32 = 1;
const unsupported: u32 = 2;
const busy: u32 = 4;
const limit: u32 = 5;
const failed: u32 = 6;
const oom: u32 = 7;
const max_statements = 256;

fn status(e: anyerror) u32 {
    return switch (e) {
        error.InvalidParams, error.StatementNeedsReset => invalid,
        error.UnsupportedSelect => unsupported,
        error.SelectLimit, error.CursorOverflow => limit,
        error.OutOfMemory => oom,
        else => failed,
    };
}

const Reader = struct {
    view: *const table.ReadSnapshot,
    offsets: [8]usize = undefined,
    projection: [8]usize = undefined,
    width: usize = 0,
    predicate: usize = 0,

    fn columnIndex(v: *const table.ReadSnapshot, name: []const u8) !usize {
        var found: ?usize = null;
        for (v.columns, 0..) |col, i| if (std.ascii.eqlIgnoreCase(col.name, name)) {
            if (found != null) return error.UnsupportedSelect;
            found = i;
        };
        return found orelse error.UnsupportedSelect;
    }

    fn init(v: *const table.ReadSnapshot, plan: sql.Plan) !Reader {
        if (!std.ascii.eqlIgnoreCase(v.table_name, plan.from) or v.columns.len == 0 or v.columns.len > 8)
            return error.UnsupportedSelect;
        if (v.row_count > 65536) return error.SelectLimit;
        var r: Reader = .{ .view = v };
        for (v.columns, 0..) |c, i| {
            if (c.nullable or c.logical_type != 0 or c.logical_scale != 0) return error.UnsupportedSelect;
            var matched = false;
            for ([_][]const u8{ "u8", "i8", "u16", "i16", "u32", "i32", "u64", "i64" }, [_]u32{ 1, 1, 2, 2, 4, 4, 8, 8 }) |t, w| {
                if (std.mem.eql(u8, t, c.ty) and c.stride == w) matched = true;
            }
            if (!matched) return error.UnsupportedSelect;
            r.offsets[i] = r.width;
            r.width += c.stride;
        }
        r.predicate = try columnIndex(v, plan.predicate);
        for (plan.columns[0..plan.len], 0..) |col, i| r.projection[i] = try columnIndex(v, col);
        return r;
    }

    fn value(r: *const Reader, row: []const u8, pos: usize) !i128 {
        const c = r.view.columns[pos];
        return sql.cell(row[r.offsets[pos]..], 0, c.stride, c.ty[0] == 'i');
    }

    pub fn load(r: *const Reader, a: Allocator, plan: sql.Plan, binding: sql.Binding) !prepared.Snapshot {
        var result: prepared.Snapshot = .{ .allocator = a, .current = false, .epoch = r.view.epoch };
        errdefer result.deinit();
        for (r.projection[0..plan.len]) |col| try result.addColumn(r.view.columns[col].name);
        if (binding == .sql_null) return result;
        var row: [64]u8 = undefined;
        var selected: [8]i64 = undefined;
        for (0..@intCast(r.view.row_count)) |i| {
            try table.snapshotGetRow(r.view, i, row[0..r.width]);
            if (try r.value(row[0..r.width], r.predicate) != binding.integer) continue;
            for (r.projection[0..plan.len], 0..) |idx, n|
                selected[n] = std.math.cast(i64, try r.value(row[0..r.width], idx)) orelse return error.SelectLimit;
            try result.appendRow(selected[0..plan.len]);
        }
        return result;
    }
};

const Entry = struct {
    mutex: std.atomic.Mutex = .unlocked,
    owner: *table.ReadSnapshot,
    reader: Reader,
    statement: prepared.Statement,
};
var registry_lock = std.atomic.Mutex.unlocked;
var registry = std.AutoHashMap(u64, *Entry).init(alloc);
var last_id: u64 = 0;

fn lockRegistry() void {
    while (!registry_lock.tryLock()) std.atomic.spinLoopHint();
}

const Access = union(enum) { entry: *Entry, status: u32 };
fn entryFor(owner: ?*anyopaque, id: u64, remove: bool) Access {
    const ptr = owner orelse return .{ .status = invalid };
    lockRegistry();
    defer registry_lock.unlock();
    const e = registry.get(id) orelse return .{ .status = invalid };
    if (@intFromPtr(e.owner) != @intFromPtr(ptr)) return .{ .status = invalid };
    if (!e.mutex.tryLock()) return .{ .status = busy };
    if (remove) {
        const removed = registry.remove(id);
        std.debug.assert(removed);
        // Return the registry backing storage when no reader statements remain.
        // IDs are deliberately never recycled, even after an empty registry.
        if (registry.count() == 0) registry.clearAndFree();
    }
    return .{ .entry = e };
}

fn make(owner: ?*anyopaque, text: []const u8) !u64 {
    const v = api.retainForNativeStatement(owner) orelse return error.InvalidParams;
    errdefer api.releaseNativeStatementRead(v);
    var stmt = try prepared.Statement.init(alloc, text);
    errdefer stmt.deinit();
    const r = try Reader.init(v, stmt.plan);
    const e = try alloc.create(Entry);
    errdefer alloc.destroy(e);
    e.* = .{ .owner = v, .reader = r, .statement = stmt };
    lockRegistry();
    defer registry_lock.unlock();
    if (registry.count() >= max_statements or last_id == std.math.maxInt(u64)) return error.SelectLimit;
    const id = last_id + 1;
    try registry.put(id, e);
    last_id = id;
    return id;
}

pub export fn sa_db_read_stmt_prepare(owner: ?*anyopaque, sql_ptr: ?[*]const u8, len: u64, out_id: ?*u64) u32 {
    const dest = out_id orelse return invalid;
    dest.* = 0;
    if (len == 0 or len > 4096) return unsupported;
    const q = sql_ptr orelse return invalid;
    dest.* = make(owner, q[0..@intCast(len)]) catch |err| return status(err);
    return ok;
}

fn bind(owner: ?*anyopaque, id: u64, pos: u64, value: sql.Binding) u32 {
    const e = switch (entryFor(owner, id, false)) {
        .entry => |v| v,
        .status => |v| return v,
    };
    defer e.mutex.unlock();
    e.statement.bind(pos, value) catch |err| return status(err);
    return ok;
}
pub export fn sa_db_read_stmt_bind_i64(owner: ?*anyopaque, id: u64, pos: u64, value: i64) u32 {
    return bind(owner, id, pos, .{ .integer = value });
}
pub export fn sa_db_read_stmt_bind_null(owner: ?*anyopaque, id: u64, pos: u64) u32 {
    return bind(owner, id, pos, .sql_null);
}
pub export fn sa_db_read_stmt_reset(owner: ?*anyopaque, id: u64) u32 {
    const e = switch (entryFor(owner, id, false)) {
        .entry => |v| v,
        .status => |v| return v,
    };
    defer e.mutex.unlock();
    e.statement.reset();
    return ok;
}
pub export fn sa_db_read_stmt_clear_bindings(owner: ?*anyopaque, id: u64) u32 {
    const e = switch (entryFor(owner, id, false)) {
        .entry => |v| v,
        .status => |v| return v,
    };
    defer e.mutex.unlock();
    e.statement.clearBindings();
    return ok;
}

// Fixed 80-byte caller-owned output: no borrowed values or allocator crossing
// the ABI; ready=0 and zero cells at DONE, zeroed output on any failure.
pub const Row = extern struct { ready: u32 = 0, columns: u32 = 0, epoch: u64 = 0, values: [8]i64 = @splat(0) };
pub export fn sa_db_read_stmt_step_i64(owner: ?*anyopaque, id: u64, out: ?*Row) u32 {
    const dest = out orelse return invalid;
    dest.* = .{};
    const e = switch (entryFor(owner, id, false)) {
        .entry => |v| v,
        .status => |v| return v,
    };
    defer e.mutex.unlock();
    const maybe = e.statement.step(&e.reader) catch |err| return status(err);
    dest.epoch = e.owner.epoch;
    if (maybe) |row| {
        dest.ready = 1;
        dest.columns = @intCast(row.len);
        @memcpy(dest.values[0..row.len], row);
    }
    return ok;
}

// Canonical physical column name, order identical to step_i64 values.
pub const Name = extern struct { len: u64 = 0, bytes: [128]u8 = @splat(0) };
pub export fn sa_db_read_stmt_column_name(owner: ?*anyopaque, id: u64, index: u64, out: ?*Name) u32 {
    const dest = out orelse return invalid;
    dest.* = .{};
    const e = switch (entryFor(owner, id, false)) {
        .entry => |v| v,
        .status => |v| return v,
    };
    defer e.mutex.unlock();
    if (index >= e.statement.plan.len) return invalid;
    const name = e.owner.columns[e.reader.projection[@intCast(index)]].name;
    if (name.len > dest.bytes.len) return unsupported;
    dest.len = name.len;
    @memcpy(dest.bytes[0..name.len], name);
    return ok;
}
pub export fn sa_db_read_stmt_finalize(owner: ?*anyopaque, id: u64) u32 {
    const e = switch (entryFor(owner, id, true)) {
        .entry => |v| v,
        .status => |v| return v,
    };
    // Already removed, with no executing operation. No waiting threads can
    // acquire the entry afterward, and no registry lock is held during cleanup.
    const v = e.owner;
    e.statement.deinit();
    e.mutex.unlock();
    alloc.destroy(e);
    api.releaseNativeStatementRead(v);
    return ok;
}
comptime {
    if (@sizeOf(Row) != 80 or @sizeOf(Name) != 136) @compileError("read statement ABI size");
}
