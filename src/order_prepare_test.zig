//! In-memory contract only. Column and index bytes are independently encoded
//! here. Accept means that the test applies a delta to its private copy.
const std = @import("std");
const db = @import("table.zig");
const t = std.testing;
const Sha = std.crypto.hash.sha2.Sha256;
const Allocator = std.mem.Allocator;

const header_source = "#def MAX_ROWS = 128\n#def COL_ID_STRIDE = 8 // u64\n#def COL_TOTAL_STRIDE = 8 // i64\n";
const detail_source = "#def MAX_ROWS = 128\n#def COL_ORDERID_STRIDE = 8 // u64\n#def COL_LINE_STRIDE = 8 // u64\n#def COL_CENTS_STRIDE = 8 // i64\n";
const sale_sha = "832fa20ee89d0f2e2836efc7b48e67e9a733c2f19d3eb88fd6924cf1c5af3c1a";
const zero_sha = "a032e399d5d4e834b6d1a05eb948c853925cadfe100591b57ad2eaa1eef89ac1";
const split_sha = "f76dec9d8c5d477bcb0f5beb61a279c64b6b02f7e1555e150876a8010df4e6de";

fn hash(bytes: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    Sha.hash(bytes, &out, .{});
    return out;
}
fn get(bytes: []const u8, i: usize) i64 {
    return std.mem.readInt(i64, bytes[i * 8 ..][0..8], .little);
}
fn set(bytes: []u8, i: usize, x: i64) void {
    std.mem.writeInt(i64, bytes[i * 8 ..][0..8], x, .little);
}
const Ledger = struct {
    orders: [6][2]i64 = .{ .{ 301, 1200 }, .{ 302, 0 }, .{ 303, -120 }, .{ 304, 705 }, .{ 0, 0 }, .{ 0, 0 } },
    details: [10][3]i64 = .{
        .{ 301, 1, 1500 }, .{ 301, 2, -300 }, .{ 302, 1, 0 }, .{ 303, 1, -120 },
        .{ 304, 2, 300 },  .{ 304, 1, 400 },  .{ 304, 3, 5 }, .{ 0, 0, 0 },
        .{ 0, 0, 0 },      .{ 0, 0, 0 },
    },
    count: usize = 4,
    lines: usize = 7,

    fn apply(self: *Ledger, delta: anytype) !void {
        const order = delta.orderColumns();
        self.orders[self.count] = .{ get(order[0].bytes, 0), get(order[1].bytes, 0) };
        try t.expectEqual(@as(usize, 16), delta.order_index.len);
        try t.expect(get(&delta.order_index, 0) == self.orders[self.count][0] and
            get(&delta.order_index, 1) == self.count);
        self.count += 1;
        const lines = delta.detailColumns();
        const ix = delta.detailIndex();
        try t.expectEqual(delta.line_count * 24, ix.len);
        for (lines) |c| try t.expectEqual(delta.line_count * 8, c.bytes.len);
        for (0..delta.line_count) |i| {
            const line = [3]i64{ get(lines[0].bytes, i), get(lines[1].bytes, i), get(lines[2].bytes, i) };
            try t.expect(get(ix, i * 3) == line[0] and get(ix, i * 3 + 1) == line[1] and
                get(ix, i * 3 + 2) == self.lines);
            self.details[self.lines] = line;
            self.lines += 1;
        }
    }

    fn expect(self: Ledger, keep_sale: bool, keep_zero: bool) !void {
        var wanted: Ledger = .{};
        if (keep_sale) {
            wanted.orders[4] = .{ 305, 420 };
            wanted.details[7] = .{ 305, 1, 500 };
            wanted.details[8] = .{ 305, 2, -80 };
            wanted.count += 1;
            wanted.lines += 2;
        }
        if (keep_zero) {
            wanted.orders[wanted.count] = .{ 306, 0 };
            wanted.details[wanted.lines] = .{ 306, 1, 0 };
            wanted.count += 1;
            wanted.lines += 1;
        }
        try t.expectEqualDeep(wanted, self);
        var total: i64 = 0;
        for (self.orders[0..self.count]) |row| total += row[1];
        try t.expectEqual(@as(i64, if (keep_sale) 2205 else 1785), total);
    }
};

pub fn Suite(comptime P: type, comptime init: type) type {
    return struct {
        const sale = [_]P.Part{
            .{ .order = .{ .id = 305, .total = 420 } },
            .{ .line = .{ .order = 305, .number = 1, .cents = 500 } },
            .{ .line = .{ .order = 305, .number = 2, .cents = -80 } },
        };
        const zero = [_]P.Part{
            .{ .order = .{ .id = 306, .total = 0 } },
            .{ .line = .{ .order = 306, .number = 1, .cents = 0 } },
        };

        fn capture(a: Allocator, comptime pair: bool, rows: anytype, selected: [32]u8, epoch: u64) !P.Capture {
            const name = if (pair) "OrderLines_2026" else "Orders_2026";
            const width = if (pair) 3 else 2;
            const meta = try a.create(db.TableMeta);
            meta.* = try init.compile(a, name, name ++ ".sadb-schema", if (pair) detail_source else header_source);
            meta.epoch = epoch;
            meta.row_count = rows.len;
            const cols = try a.alloc(db.RawColumnBytes, width);
            const files = try a.alloc(db.FileMeta, width);
            for (cols, files, 0..) |*col, *file, i| {
                const bytes = try a.alloc(u8, rows.len * 8);
                for (rows, 0..) |row, j| set(bytes, j, row[i]);
                col.* = .{ .bytes = bytes };
                file.* = .{ .path = "", .sha256 = try a.dupe(u8, &std.fmt.bytesToHex(hash(bytes), .lower)), .bytes = bytes.len };
            }
            meta.segments = try a.alloc(db.SegmentMeta, 1);
            meta.segments[0] = .{ .id = 0, .rows = rows.len, .files = files };
            meta.next_segment_id = 1;
            // Rank by business key, not physical row. Lines 304/2 and 304/1
            // deliberately have the opposite physical order.
            const ix = try a.alloc(u8, rows.len * width * 8);
            for (rows, 0..) |row, physical| {
                var rank: usize = 0;
                for (rows) |peer| {
                    if (peer[0] < row[0] or (pair and peer[0] == row[0] and peer[1] < row[1])) rank += 1;
                }
                set(ix, rank * width, row[0]);
                if (pair) set(ix, rank * width + 1, row[1]);
                set(ix, rank * width + width - 1, @intCast(physical));
            }
            meta.indexes = try a.alloc(db.IndexMeta, 1);
            meta.indexes[0] = try init.make_index(a, .{
                .kind = if (pair) .u64_pair else .u64,
                .column_index = 0,
                .column_index2 = if (pair) 1 else null,
                .unique = true,
            });
            meta.indexes[0].bytes = ix.len;
            meta.indexes[0].sha256 = try a.dupe(u8, &std.fmt.bytesToHex(hash(ix), .lower));
            return .{ .selected_sha = selected, .meta = meta, .columns = cols, .index = ix };
        }

        const Fixture = struct {
            base: P.Base,
            orders: P.Capture,
            details: P.Capture,

            fn make(a: Allocator, data: Ledger) !@This() {
                const generation = data.count - 4;
                // Synthetic owner token, not a production root encoding.
                const selected = hash(&.{ @intCast(data.count), @intCast(data.lines) });
                const base: P.Base = .{
                    .selected_sha = selected,
                    .generation = generation,
                    .orders = .{ .epoch = 3 + generation, .rows = data.count, .schema_sha = hash(header_source) },
                    .details = .{ .epoch = 4 + generation, .rows = data.lines, .schema_sha = hash(detail_source) },
                };
                return .{
                    .base = base,
                    .orders = try capture(a, false, data.orders[0..data.count], selected, base.orders.epoch),
                    .details = try capture(a, true, data.details[0..data.lines], selected, base.details.epoch),
                };
            }
            fn plan(self: *const @This(), number: u64, prior: P.Prior, parts: []const P.Part) !P.Plan {
                return P.prepare(self.base, self.orders, self.details, number, prior, parts);
            }
            fn fingerprint(self: *const @This(), a: Allocator) ![32]u8 {
                var sha = Sha.init(.{});
                for ([_]P.Capture{ self.orders, self.details }) |view| {
                    sha.update(try std.json.Stringify.valueAlloc(a, view.meta.*, .{}));
                    sha.update(view.index);
                    for (view.columns) |col| sha.update(col.bytes);
                }
                var digest: [32]u8 = undefined;
                sha.final(&digest);
                return digest;
            }
        };

        pub fn schedules() !void {
            const six = [_][3]usize{ .{ 0, 1, 2 }, .{ 0, 2, 1 }, .{ 1, 0, 2 }, .{ 1, 2, 0 }, .{ 2, 0, 1 }, .{ 2, 1, 0 } };
            const two = [_][2]usize{ .{ 0, 1 }, .{ 1, 0 } };
            var counts: [4]usize = @splat(0);
            for (six) |s| for (two) |z| {
                for (0..4) |outcome| {
                    var arena = std.heap.ArenaAllocator.init(t.allocator);
                    defer arena.deinit();
                    const a = arena.allocator();
                    const keep_sale = outcome & 2 != 0;
                    const keep_zero = outcome & 1 != 0;
                    var data: Ledger = .{};
                    const initial = try Fixture.make(a, data);
                    const first_sha = try initial.fingerprint(a);
                    const first = try initial.plan(8305, .checked_absent, &.{ sale[s[0]], sale[s[1]], sale[s[2]] });
                    try t.expectEqualDeep(initial.base, first.base);
                    try t.expectEqualStrings(sale_sha, &std.fmt.bytesToHex(first.request.content_sha, .lower));
                    try t.expect(first.request.number == 8305 and first.line_count == 2);
                    if (keep_sale) try data.apply(&first);
                    try data.expect(keep_sale, false);
                    const second_base = try Fixture.make(a, data);
                    const second_sha = try second_base.fingerprint(a);
                    const second = try second_base.plan(8306, .checked_absent, &.{ zero[z[0]], zero[z[1]] });
                    try t.expectEqualDeep(second_base.base, second.base);
                    try t.expectEqualStrings(zero_sha, &std.fmt.bytesToHex(second.request.content_sha, .lower));
                    try t.expect(second.request.number == 8306 and second.line_count == 1);
                    if (keep_zero) try data.apply(&second);
                    try data.expect(keep_sale, keep_zero);
                    try t.expectEqual(first_sha, try initial.fingerprint(a));
                    try t.expectEqual(second_sha, try second_base.fingerprint(a));
                    counts[outcome] += 1;
                }
            };
            try t.expectEqual([_]usize{ 12, 12, 12, 12 }, counts);
        }

        pub fn requests() !void {
            var arena = std.heap.ArenaAllocator.init(t.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const start = try Fixture.make(a, .{});
            const before = try start.fingerprint(a);
            const first = try start.plan(8305, .checked_absent, &sale);
            const split = [_]P.Part{
                sale[0],
                .{ .line = .{ .order = 305, .number = 1, .cents = 520 } },
                .{ .line = .{ .order = 305, .number = 2, .cents = -100 } },
            };
            const alternative = try start.plan(8305, .checked_absent, &split);
            try t.expectEqualStrings(split_sha, &std.fmt.bytesToHex(alternative.request.content_sha, .lower));
            try t.expectError(error.ConstraintViolation, start.plan(8305, .checked_absent, &.{ sale[0], sale[1], sale[1] }));
            var data: Ledger = .{};
            try data.apply(&first);
            const next = try Fixture.make(a, data);
            const later = try next.fingerprint(a);
            const prior: P.Prior = .{ .known = first.request };
            try t.expectError(error.MatchingRequest, next.plan(8305, prior, &.{ sale[2], sale[0], sale[1] }));
            try t.expectError(error.RequestConflict, next.plan(8305, prior, &split));
            try t.expectError(error.DifferentRequest, next.plan(8306, prior, &zero));
            try t.expectError(error.ConstraintViolation, next.plan(8315, .checked_absent, &sale));
            const second = try next.plan(8306, .checked_absent, &zero);
            try data.apply(&second);
            try data.expect(true, true);
            try t.expectEqual(before, try start.fingerprint(a));
            try t.expectEqual(later, try next.fingerprint(a));
        }

        pub fn schema() !void {
            var arena = std.heap.ArenaAllocator.init(t.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const original = try Fixture.make(a, .{});
            const before = try original.fingerprint(a);
            var different = original;
            different.details.selected_sha = hash("newer order selection");
            try t.expectError(error.DifferentBase, different.plan(8305, .checked_absent, &sale));
            different = original;
            different.base.orders.schema_sha = hash("a separate schema version");
            try t.expectError(error.UnsupportedShape, different.plan(8305, .checked_absent, &sale));
            var details = original.details.meta.*;
            var single = [_]db.IndexMeta{original.orders.meta.indexes[0]};
            details.indexes = &single;
            different = original;
            different.details.meta = &details;
            try t.expectError(error.UnsupportedShape, different.plan(8305, .checked_absent, &sale));
            try t.expectEqual(before, try original.fingerprint(a));
        }
    };
}
