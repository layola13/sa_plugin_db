//! Private test-only order coordinator. One process, two typed participants,
//! one cooperative writer. Every published slot stays alive until all readers
//! join. No production module, SDK, table file or SQLite is used here.
const std = @import("std");
const expect = std.testing.expect;
const equal = std.testing.expectEqual;
const Header = struct { id: u64, cents: i64 };
const Line = struct { id: u64, number: u64, cents: i64 };
const Receipt = struct { request: u64, generation: usize, id: u64, headers: usize, lines: usize };

const headers = [_]Header{
    .{ .id = 301, .cents = 1200 }, .{ .id = 302, .cents = 0 },
    .{ .id = 303, .cents = -120 }, .{ .id = 304, .cents = 705 },
};
const lines = [_]Line{
    .{ .id = 301, .number = 1, .cents = 1500 }, .{ .id = 301, .number = 2, .cents = -300 },
    .{ .id = 302, .number = 1, .cents = 0 },    .{ .id = 303, .number = 1, .cents = -120 },
    .{ .id = 304, .number = 2, .cents = 300 },  .{ .id = 304, .number = 1, .cents = 400 },
    .{ .id = 304, .number = 3, .cents = 5 },
};
const max_sales = 2;
const max_details = 3;

const Root = struct {
    generation: usize = 0,
    orders: [headers.len + max_sales]Header = @splat(.{ .id = 0, .cents = 0 }),
    details: [lines.len + max_sales * max_details]Line = @splat(.{ .id = 0, .number = 0, .cents = 0 }),
    line_count: usize = lines.len,
    receipts: [max_sales]Receipt = @splat(.{ .request = 0, .generation = 0, .id = 0, .headers = 0, .lines = 0 }),

    fn orderRows(self: *const Root) []const Header {
        return self.orders[0 .. headers.len + self.generation];
    }
    fn lineRows(self: *const Root) []const Line {
        return self.details[0..self.line_count];
    }
    fn receiptRows(self: *const Root) []const Receipt {
        return self.receipts[0..self.generation];
    }
    fn lookup(self: *const Root, id: u64) ?i64 {
        for (self.orderRows()) |row| if (row.id == id) return row.cents;
        return null;
    }
    fn detail(self: *const Root, id: u64, n: u64) ?i64 {
        for (self.lineRows()) |row| if (row.id == id and row.number == n) return row.cents;
        return null;
    }
};
const View = *const Root;

const Store = struct {
    slots: [1 + max_sales]Root = @splat(.{}),
    published: std.atomic.Value(usize) = .init(0),
    writer: std.atomic.Value(bool) = .init(false),

    fn init() Store {
        var store = Store{};
        @memcpy(store.slots[0].orders[0..headers.len], &headers);
        @memcpy(store.slots[0].details[0..lines.len], &lines);
        return store;
    }
    fn view(self: *const Store) View {
        // Load once, never independently for the second participant.
        return &self.slots[self.published.load(.acquire)];
    }
    fn begin(self: *Store, request: u64, id: u64) !Draft {
        if (self.writer.cmpxchgStrong(false, true, .acquire, .monotonic) != null) return error.Busy;
        errdefer self.writer.store(false, .release);
        const base = self.view();
        if (base.generation == max_sales) return error.Full;
        if (base.lookup(id) != null) return error.Duplicate;
        for (base.receiptRows()) |r| if (r.request == request) return error.Duplicate;
        return .{ .owner = self, .base = base, .request = request, .id = id };
    }
};

// One private draft. Its owner must resolve it exactly once; no borrowing
// or copying a live writer. These bounds are test limits, not product limits.
const Draft = struct {
    owner: *Store,
    base: View,
    request: u64,
    id: u64,
    total: ?i64 = null,
    items: [max_details]?i64 = @splat(null),

    fn header(self: *Draft, cents: i64) !void {
        if (self.total != null) return error.Duplicate;
        self.total = cents;
    }
    fn line(self: *Draft, number: usize, cents: i64) !void {
        if (number == 0 or number > self.items.len) return error.Range;
        if (self.items[number - 1] != null) return error.Duplicate;
        self.items[number - 1] = cents;
    }
    fn close(self: *Draft) void {
        const owner = self.owner;
        self.* = undefined;
        owner.writer.store(false, .release);
    }
    fn rollback(self: *Draft) void {
        self.close();
    }
    fn commit(self: *Draft) !Receipt {
        defer self.close();
        const total = self.total orelse return error.MissingHeader;
        var next = self.base.*;
        var count: usize = 0;
        var sum: i128 = 0;
        for (self.items, 0..) |maybe, i| {
            const amount = maybe orelse continue;
            if (count != i) return error.MissingLine;
            next.details[next.line_count] = .{ .id = self.id, .number = i + 1, .cents = amount };
            next.line_count += 1;
            count += 1;
            sum += amount;
        }
        if (count == 0 or sum != total) return error.Mismatch;
        next.orders[headers.len + next.generation] = .{ .id = self.id, .cents = total };
        const receipt: Receipt = .{
            .request = self.request,
            .generation = next.generation + 1,
            .id = self.id,
            .headers = 1,
            .lines = count,
        };
        next.receipts[next.generation] = receipt;
        next.generation += 1;
        // New slot is private until this single release. There is no
        // per-table commit, and no published slot is ever reused.
        self.owner.slots[next.generation] = next;
        self.owner.published.store(next.generation, .release);
        return receipt;
    }
};

const Expected = struct { first: bool = false, second: bool = false };

fn check(view: View, want: Expected) !void {
    const a: usize = @intFromBool(want.first);
    const b: usize = @intFromBool(want.second);
    try equal(a + b, view.generation);
    try equal(4 + a + b, view.orderRows().len);
    try equal(7 + 2 * a + b, view.lineRows().len);
    try equal(a + b, view.receiptRows().len);
    for (headers) |h| try equal(@as(?i64, h.cents), view.lookup(h.id));
    for (lines) |l| try equal(@as(?i64, l.cents), view.detail(l.id, l.number));
    try equal(@as(?i64, if (want.first) 420 else null), view.lookup(305));
    try equal(@as(?i64, if (want.first) 500 else null), view.detail(305, 1));
    try equal(@as(?i64, if (want.first) -80 else null), view.detail(305, 2));
    try equal(@as(?i64, if (want.second) 0 else null), view.lookup(306));
    try equal(@as(?i64, if (want.second) 0 else null), view.detail(306, 1));
    var total: i128 = 0;
    for (view.orderRows()) |row| {
        var subtotal: i128 = 0;
        for (view.lineRows()) |item| {
            if (item.id == row.id) subtotal += item.cents;
        }
        try equal(@as(i128, row.cents), subtotal);
        total += row.cents;
    }
    try equal(@as(i128, if (want.first) 2205 else 1785), total);
    for (view.receiptRows(), 0..) |r, i| {
        const first = i == 0 and want.first;
        try equal(Receipt{ .request = if (first) 8305 else 8306, .generation = i + 1, .id = if (first) 305 else 306, .headers = 1, .lines = if (first) 2 else 1 }, r);
    }
}

fn resolve(store: *Store, draft: *Draft, commit: bool, expected: Expected) !void {
    const old = store.view();
    if (commit) {
        const receipt = try draft.commit();
        const fresh = store.view();
        try expect(fresh != old);
        try equal(old.generation + 1, fresh.generation);
        try equal(receipt, fresh.receiptRows()[old.generation]);
    } else {
        draft.rollback();
        try expect(store.view() == old);
    }
    try check(store.view(), expected);
}

fn trace(first: [3]usize, second: [2]usize, want: Expected, control: std.json.Value) !void {
    var store = Store.init();
    const original = store.view();
    var a = try store.begin(8305, 305);
    try check(store.view(), .{});
    for (first) |part| {
        switch (part) {
            0 => try a.header(420),
            1 => try a.line(1, 500),
            2 => try a.line(2, -80),
            else => unreachable,
        }
        try expect(store.view() == original);
        try check(store.view(), .{});
    }
    const partial = Expected{ .first = want.first };
    try resolve(&store, &a, want.first, partial);
    try check(original, .{});
    const middle = store.view();
    var b = try store.begin(8306, 306);
    for (second) |part| {
        if (part == 0) try b.header(0) else try b.line(1, 0);
        try expect(store.view() == middle);
        try check(store.view(), partial);
    }
    try resolve(&store, &b, want.second, want);
    try check(original, .{});
    try check(middle, partial);
    const end = store.view();
    var cents: i64 = 0;
    for (end.orderRows()) |row| cents += row.cents;
    try equal(control.object.get("headers").?.integer, @as(i64, @intCast(end.orderRows().len)));
    try equal(control.object.get("lines").?.integer, @as(i64, @intCast(end.lineRows().len)));
    try equal(control.object.get("total_cents").?.integer, cents);
}

test "order root: 48 complete signed order and rollback schedules" {
    // Compare against the checked-in single-database SQLite control. It
    // supplies counts and sums, never an implementation of root receipts.
    const ref = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, @embedFile("evidence/order-sqlite-reference.json"), .{});
    defer ref.deinit();
    const outcomes = ref.value.object.get("outcomes").?;
    var schedules: usize = 0;
    for ([_]bool{ false, true }) |first| {
        for ([_]bool{ false, true }) |second| {
            const key = if (first)
                (if (second) "commit/commit" else "commit/rollback")
            else
                (if (second) "rollback/commit" else "rollback/rollback");
            const control = outcomes.object.get(key).?;
            var count: usize = 0;
            for (0..3) |i| {
                for (0..3) |j| {
                    if (i == j) continue;
                    for (0..2) |k| {
                        try trace(.{ i, j, 3 - i - j }, .{ k, 1 - k }, .{ .first = first, .second = second }, control);
                        count += 1;
                    }
                }
            }
            try equal(@as(usize, 12), count);
            try equal(control.object.get("staging_orders").?.integer, @as(i64, @intCast(count)));
            schedules += count;
        }
    }
    try equal(@as(usize, 48), schedules);
}

const Reader = struct {
    store: *const Store,
    ready: std.atomic.Value(bool) = .init(false),
    stop: std.atomic.Value(bool) = .init(false),
    ok: bool = false,

    fn run(self: *Reader) void {
        const held = self.store.view();
        const header_count = held.orderRows().len;
        const old_value = held.lookup(305);
        self.ready.store(true, .release);
        while (!self.stop.load(.monotonic)) {
            const fresh = self.store.view();
            if (fresh != held) {
                // No writer-to-reader signal other than the root publication.
                // Read the old details *after* seeing the new generation.
                if (header_count != 4 or old_value != null or held.lineRows().len != 7) return;
                check(held, .{}) catch return;
                check(fresh, .{ .first = true }) catch return;
                self.ok = true;
                return;
            }
            std.Thread.yield() catch {};
        }
    }
};

test "one reader pins old order headers and sees matching details across publication" {
    var store = Store.init();
    var reader: Reader = .{ .store = &store };
    var sale = try store.begin(8305, 305);
    try sale.line(2, -80);
    try sale.header(420);
    try sale.line(1, 500);
    {
        const thread = try std.Thread.spawn(.{}, Reader.run, .{&reader});
        errdefer {
            reader.stop.store(true, .monotonic);
            thread.join();
        }
        while (!reader.ready.load(.acquire)) std.Thread.yield() catch {};
        const prior = store.view();
        _ = try sale.commit();
        // An absent publication must fail rather than leave the reader waiting.
        try expect(store.view() != prior);
        thread.join();
    }
    try expect(reader.ok);
}

test "an occupied writer returns busy without reserving an order or root" {
    var store = Store.init();
    const original = store.view();
    var first = try store.begin(8305, 305);
    try first.header(420);
    try first.line(1, 500);
    try first.line(2, -80);
    try std.testing.expectError(error.Busy, store.begin(8306, 306));
    try expect(store.view() == original);
    try check(store.view(), .{});
    first.rollback();
    var second = try store.begin(8306, 306);
    try second.line(1, 0);
    try second.header(0);
    try resolve(&store, &second, true, .{ .second = true });
    try check(original, .{});
}
