//! A read-only statement owned by a single managed invocation. No authority,
//! host context or input buffer is ever retained in this object.
const std = @import("std");
const sql = @import("read_select.zig");
const Allocator = std.mem.Allocator;

pub const Snapshot = struct {
    allocator: Allocator,
    current: bool,
    epoch: u64,
    names: [sql.max_columns]Name = undefined,
    width: usize = 0,
    cells: std.ArrayList(i64) = .empty,

    const Name = struct {
        bytes: [128]u8,
        len: usize,
    };

    pub fn deinit(self: *Snapshot) void {
        self.cells.deinit(self.allocator);
        self.* = undefined;
    }
    pub fn addColumn(self: *Snapshot, name: []const u8) !void {
        if (self.width == self.names.len or self.cells.items.len != 0 or name.len == 0 or name.len > 128)
            return error.UnsupportedSelect;
        // Only identifier names verified by this plan are eligible for JSON labels.
        for (name, 0..) |ch, i| if (!(std.ascii.isAlphabetic(ch) or ch == '_' or (i != 0 and std.ascii.isDigit(ch))))
            return error.UnsupportedSelect;
        const dest = &self.names[self.width];
        @memcpy(dest.bytes[0..name.len], name);
        dest.len = name.len;
        self.width += 1;
    }
    pub fn appendRow(self: *Snapshot, values: []const i64) !void {
        if (values.len != self.width or self.width == 0) return error.UnsupportedSelect;
        if (self.cells.items.len / self.width >= 4096) return error.SelectLimit;
        try self.cells.appendSlice(self.allocator, values);
    }
    pub fn columnName(self: *const Snapshot, i: usize) []const u8 {
        return self.names[i].bytes[0..self.names[i].len];
    }
};

pub const Statement = struct {
    allocator: Allocator,
    text: []u8,
    plan: sql.Plan, // references our own immutable text; never the caller's scratch
    binding: sql.Binding = .sql_null,
    phase: enum { ready, reading, done, failed } = .ready,
    capture: ?Snapshot = null,
    offset: usize = 0,

    pub fn init(a: Allocator, query: []const u8) !Statement {
        if (query.len == 0 or query.len > 4096) return error.UnsupportedSelect;
        const owned = try a.dupe(u8, query);
        errdefer a.free(owned);
        return .{ .allocator = a, .text = owned, .plan = try sql.prepare(owned) };
    }
    pub fn deinit(self: *Statement) void {
        self.reset();
        self.allocator.free(self.text);
        self.* = undefined;
    }
    pub fn bind(self: *Statement, position: u64, value: sql.Binding) !void {
        if (self.phase != .ready or position != 1) return error.InvalidParams;
        self.binding = value;
    }
    pub fn clearBindings(self: *Statement) void {
        // Does not change rows in the already captured result.
        self.binding = .sql_null;
    }
    pub fn reset(self: *Statement) void {
        if (self.capture) |*v| v.deinit();
        self.capture = null;
        self.phase = .ready;
        self.offset = 0;
    }

    /// Reader is borrowed only for this call, and must first fully authorize
    /// and verify the result. Returning a row never consults a different epoch.
    /// A step after DONE starts a fresh authorized SELECT, matching the measured
    /// read-only ABI. A failed capture is not retried implicitly.
    pub fn step(self: *Statement, reader: anytype) !?[]const i64 {
        if (self.phase == .failed) return error.StatementNeedsReset;
        if (self.phase == .done) self.reset();
        if (self.phase == .ready) {
            self.capture = reader.load(self.allocator, self.plan, self.binding) catch |err| {
                self.phase = .failed;
                return err;
            };
            if (self.capture.?.width != self.plan.len or self.plan.len == 0) {
                self.reset();
                self.phase = .failed;
                return error.VerifyFailed;
            }
            self.phase = .reading;
        }
        const v = &self.capture.?;
        if (self.offset == v.cells.items.len) {
            self.phase = .done;
            return null;
        }
        const row = v.cells.items[self.offset..][0..v.width];
        self.offset += v.width;
        return row;
    }

    /// The stable CLI response is still all-or-nothing; step only over one
    /// wholly verified result, then return owned bytes with the original shape.
    pub fn json(self: *Statement, reader: anytype) ![]u8 {
        var row = try self.step(reader);
        const v = &self.capture.?;
        var out: std.Io.Writer.Allocating = .init(self.allocator);
        defer out.deinit();
        const w = &out.writer;
        if (v.current) try w.print("{{\"view\":\"current-locked\",\"wal_tip\":\"read\",\"epoch\":{d},\"columns\":[", .{v.epoch}) else try w.print("{{\"view\":\"checkpointed-manifest\",\"wal_tip\":\"not-read\",\"epoch\":{d},\"columns\":[", .{v.epoch});
        for (0..v.width) |i| {
            if (i != 0) try w.writeByte(',');
            try w.print("\"{s}\"", .{v.columnName(i)});
        }
        try w.writeAll("],\"rows\":[");
        var first = true;
        while (row) |cols| : (row = try self.step(reader)) {
            if (!first) try w.writeByte(',');
            first = false;
            try w.writeByte('[');
            for (cols, 0..) |num, i| {
                if (i != 0) try w.writeByte(',');
                try w.print("{d}", .{num});
            }
            try w.writeByte(']');
        }
        try w.writeAll("]}\n");
        return self.allocator.dupe(u8, out.written());
    }
};

test "owned SELECT reauthorizes after DONE or reset and retains only verified rows" {
    const a = std.testing.allocator;
    var scratch: [64]u8 = undefined;
    const text = "SELECT ID FROM Orders_2026 WHERE CENTS=?1";
    @memcpy(scratch[0..text.len], text);
    var stmt = try Statement.init(a, scratch[0..text.len]);
    defer stmt.deinit();
    @memset(&scratch, 'x'); // normal reuse of the parser's caller-owned buffer
    const Reader = struct {
        epochs: u64 = 0,
        permitted: bool = true,
        fn load(self: *@This(), al: Allocator, plan: sql.Plan, binding: sql.Binding) !Snapshot {
            self.epochs += 1;
            if (!self.permitted) return error.AccessDenied;
            try std.testing.expectEqualStrings("Orders_2026", plan.from);
            try std.testing.expectEqualStrings("CENTS", plan.predicate);
            var v: Snapshot = .{ .allocator = al, .current = true, .epoch = self.epochs };
            errdefer v.deinit();
            var output_name = [_]u8{ 'I', 'D' };
            try v.addColumn(&output_name);
            @memset(&output_name, 'Z');
            if (binding == .integer and binding.integer == -495) {
                try v.appendRow(&.{62401});
                try v.appendRow(&.{62402});
            }
            return v;
        }
    };
    var r = Reader{};
    try stmt.bind(1, .{ .integer = -495 });
    try std.testing.expectEqualSlices(i64, &.{62401}, (try stmt.step(&r)).?);
    try std.testing.expectEqualStrings("ID", stmt.capture.?.columnName(0));
    try std.testing.expectError(error.InvalidParams, stmt.bind(1, .{ .integer = 725 }));
    stmt.clearBindings();
    try std.testing.expectEqualSlices(i64, &.{62402}, (try stmt.step(&r)).?);
    try std.testing.expect((try stmt.step(&r)) == null and r.epochs == 1);
    try std.testing.expect((try stmt.step(&r)) == null and r.epochs == 2);
    stmt.reset();
    try stmt.bind(1, .{ .integer = -495 });
    try std.testing.expectEqualSlices(i64, &.{62401}, (try stmt.step(&r)).?);
    stmt.reset();
    try std.testing.expectEqualSlices(i64, &.{62401}, (try stmt.step(&r)).?);
    try std.testing.expectEqualSlices(i64, &.{62402}, (try stmt.step(&r)).?);
    try std.testing.expect((try stmt.step(&r)) == null);
    r.permitted = false;
    try std.testing.expectError(error.AccessDenied, stmt.step(&r));
    try std.testing.expect(stmt.capture == null);
    try std.testing.expectError(error.StatementNeedsReset, stmt.step(&r));
    r.permitted = true;
    stmt.reset();
    const j = try stmt.json(&r);
    defer a.free(j);
    try std.testing.expectEqualStrings("{\"view\":\"current-locked\",\"wal_tip\":\"read\",\"epoch\":6,\"columns\":[\"ID\"],\"rows\":[[62401],[62402]]}\n", j);
}
