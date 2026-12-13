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
    orders: [7][2]i64 = .{ .{ 301, 1200 }, .{ 302, 0 }, .{ 303, -120 }, .{ 304, 705 }, .{ 0, 0 }, .{ 0, 0 }, .{ 0, 0 } },
    details: [12][3]i64 = .{
        .{ 301, 1, 1500 }, .{ 301, 2, -300 }, .{ 302, 1, 0 }, .{ 303, 1, -120 },
        .{ 304, 2, 300 },  .{ 304, 1, 400 },  .{ 304, 3, 5 }, .{ 0, 0, 0 },
        .{ 0, 0, 0 },      .{ 0, 0, 0 },      .{ 0, 0, 0 },   .{ 0, 0, 0 },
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

        const split = [_]P.Part{
            sale[0],
            .{ .line = .{ .order = 305, .number = 1, .cents = 520 } },
            .{ .line = .{ .order = 305, .number = 2, .cents = -100 } },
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
            return .{ .database_sha = hash("ordinary order fixture"), .selected_sha = selected, .meta = meta, .columns = cols, .index = ix };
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
                    .database_sha = hash("ordinary order fixture"),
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
            fn pair(self: *const @This()) @import("order_state.zig").ForOrder(P).Snapshot {
                return .{ .base = self.base, .orders = self.orders, .details = self.details };
            }
            fn observation(self: *const @This(), number: u64, prior: P.Prior) P.Check {
                return .{ .parent = self.base, .number = number, .prior = prior };
            }
            fn image(self: *const @This(), current: P.Check, parts: []const P.Part) !P.Candidate {
                return P.materialize(t.allocator, current, self.orders, self.details, parts);
            }
            fn plan(self: *const @This(), number: u64, prior: P.Prior, parts: []const P.Part) !P.Plan {
                return P.prepare(self.observation(number, prior), self.orders, self.details, parts);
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

        const six = [_][3]usize{ .{ 0, 1, 2 }, .{ 0, 2, 1 }, .{ 1, 0, 2 }, .{ 1, 2, 0 }, .{ 2, 0, 1 }, .{ 2, 1, 0 } };
        const two = [_][2]usize{ .{ 0, 1 }, .{ 1, 0 } };

        pub fn schedules() !void {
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
            try @import("order_volume_test.zig").initialize(P, init);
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

        // The expected ledger uses only the fixture's independent row encoder.
        // It never decodes a plan or asks the merge code for an expected key.
        fn expectedLedger(reverse: bool, count: usize) Ledger {
            var rows: Ledger = .{};
            for (0..count) |i| {
                if ((i == 0) == reverse) {
                    rows.orders[rows.count] = .{ 306, 0 };
                    rows.details[rows.lines] = .{ 306, 1, 0 };
                    rows.lines += 1;
                } else {
                    rows.orders[rows.count] = .{ 305, 420 };
                    rows.details[rows.lines] = .{ 305, 1, 500 };
                    rows.details[rows.lines + 1] = .{ 305, 2, -80 };
                    rows.lines += 2;
                }
                rows.count += 1;
            }
            return rows;
        }
        fn compareImage(expected: P.Capture, image: anytype) !void {
            try t.expectEqual(expected.meta.row_count, image.rows);
            for (expected.columns, image.columns) |want, have| {
                try t.expectEqualSlices(u8, want.bytes, have.bytes);
            }
            try t.expectEqualSlices(u8, expected.index, image.index.entries);
        }
        fn checkView(a: Allocator, candidate: *const P.Candidate, ledger: Ledger) !void {
            const independent = try Fixture.make(a, ledger);
            try compareImage(independent.orders, candidate.view.orders);
            try compareImage(independent.details, candidate.view.details);
            // Distinguish a legitimate zero from a missing ID, including
            // keys on either side of the out-of-order insertion.
            for ([_]u64{ 300, 301, 302, 303, 304, 305, 306, 307 }) |id| {
                var total: ?i64 = null;
                for (ledger.orders[0..ledger.count]) |h| {
                    if (h[0] == id) total = h[1];
                }
                try t.expectEqual(total, candidate.orderCents(id));
                for (1..5) |n| {
                    var amount: ?i64 = null;
                    for (ledger.details[0..ledger.lines]) |l| {
                        if (l[0] == id and l[1] == n) amount = l[2];
                    }
                    try t.expectEqual(amount, candidate.lineCents(id, n));
                }
            }
        }
        pub fn candidates() !void {
            try @import("order_volume_test.zig").append(P, init);
            for ([_]bool{ true, false }) |reverse| {
                var outer = std.heap.ArenaAllocator.init(t.allocator);
                defer outer.deinit();
                const a = outer.allocator();
                const source = try Fixture.make(a, .{});
                const original = try source.fingerprint(a);
                const first_id: u64 = if (reverse) 8306 else 8305;
                const second_id: u64 = if (reverse) 8305 else 8306;
                const first_rows = expectedLedger(reverse, 1);
                const final_rows = expectedLedger(reverse, 2);
                var final = blk: {
                    var held = try source.image(source.observation(first_id, .checked_absent), if (reverse) &zero else &sale);
                    defer held.deinit();
                    try t.expectEqualDeep(source.base, held.view.pending.parent);
                    try t.expectEqual(first_id, held.view.pending.request.number);
                    try checkView(a, &held, first_rows);

                    // Only this test provides the hypothetical next selection.
                    // Borrow the actual materialized columns and index images,
                    // with schema and digests from an independently made oracle.
                    var current = try Fixture.make(a, first_rows);
                    current.orders.columns = &held.view.orders.columns;
                    current.orders.index = held.view.orders.index.entries;
                    current.details.columns = &held.view.details.columns;
                    current.details.index = held.view.details.index.entries;
                    const before = try current.fingerprint(a);
                    const parts: []const P.Part = if (reverse) &sale else &zero;
                    var next = try current.image(current.observation(second_id, .checked_absent), parts);
                    errdefer next.deinit();
                    try t.expectEqualDeep(current.base, next.view.pending.parent);
                    try t.expectEqual(second_id, next.view.pending.request.number);
                    try t.expectEqualStrings(if (reverse) sale_sha else zero_sha, &std.fmt.bytesToHex(next.view.pending.request.content_sha, .lower));
                    try checkView(a, &next, final_rows);
                    try checkView(a, &held, first_rows);
                    try t.expectEqual(before, try current.fingerprint(a));
                    try t.expectEqual(original, try source.fingerprint(a));
                    break :blk next;
                };
                defer final.deinit();
                // Releasing the previous owner cannot invalidate the new view.
                try checkView(a, &final, final_rows);
                try t.expectEqual(original, try source.fingerprint(a));
            }
        }

        // The vectors come from verification/check_pending_order_vectors.py,
        // a separate row-to-image encoder with no dependency on the native DB.
        fn digestEqual(expected: []const u8, got: [32]u8) !void {
            try t.expectEqualStrings(expected, &std.fmt.bytesToHex(got, .lower));
        }

        pub fn pending() !void {
            var arena = std.heap.ArenaAllocator.init(t.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const base = try Fixture.make(a, .{});
            const before = try base.fingerprint(a);
            const proof = base.observation(8305, .checked_absent);
            var original = try base.image(proof, &sale);
            defer original.deinit();
            const decision = &original.view.pending;
            try t.expectEqualDeep(base.base, decision.parent);
            try t.expectEqual(@as(u64, 1), decision.next_generation);
            try digestEqual("370fb5130e4459564a9e57bb768db63fa3ae299dd18656ac233233891e171204", decision.orders_sha);
            try digestEqual("1183a6b0661c1168b645c97fcb8b2e27e7b371c46775cadb4f44f0bfe3b33812", decision.details_sha);
            try digestEqual("219a19e782887d858bd1229b1e5fbc4b56a71d4a6eb6f0de6c67e643fcd61218", decision.decision_sha);
            try decision.verify(proof, &original);
            for (six) |s| {
                var same = try base.image(proof, &.{ sale[s[0]], sale[s[1]], sale[s[2]] });
                defer same.deinit();
                try decision.verify(proof, &same);
                try t.expectEqualDeep(decision.*, same.view.pending);
            }
            const second = base.observation(8306, .checked_absent);
            for (two) |z| {
                var same = try base.image(second, &.{ zero[z[0]], zero[z[1]] });
                defer same.deinit();
                try same.view.pending.verify(second, &same);
                try digestEqual("b44040b2ac9ff02643ac0d6cbd3d413fcbc698337e9fd461fb003c3c4db08d25", same.view.pending.decision_sha);
            }

            // Both are legitimate orders with the same header and total.
            // One identical participant is insufficient to validate a pair.
            var different = try base.image(proof, &split);
            defer different.deinit();
            try t.expectEqual(decision.orders_sha, different.view.pending.orders_sha);
            try t.expect(!std.meta.eql(decision.details_sha, different.view.pending.details_sha));
            try digestEqual("4c4427572978a8be9fbd4c6e6f48c65510d185645eb15eee5b75999143eef334", different.view.pending.decision_sha);
            try t.expectError(error.CandidateMismatch, decision.verify(proof, &different));
            // Same two images, same request content, different request ID.
            const another = base.observation(9305, .checked_absent);
            var renamed = try base.image(another, &sale);
            defer renamed.deinit();
            try t.expectEqual(decision.orders_sha, renamed.view.pending.orders_sha);
            try t.expectEqual(decision.details_sha, renamed.view.pending.details_sha);
            try t.expectEqual(decision.request.content_sha, renamed.view.pending.request.content_sha);
            try digestEqual("d4bc5a251526e06872e0f79c63cb9bec845518c74d7adb82b190dbaf26030d97", renamed.view.pending.decision_sha);
            try t.expectError(error.DifferentRequest, decision.verify(another, &original));
            try t.expectError(error.CandidateMismatch, decision.verify(proof, &renamed));

            // Two independent normal histories can select the exact same
            // rows by different first requests, then append the same second
            // request. Even matching final records do not prove the prefix.
            const State = @import("order_state.zig").ForOrder(P);
            const seed = State.Head{ .base = base.base, .records = &.{} };
            const first = try Fixture.make(a, expectedLedger(false, 1));
            const final = try Fixture.make(a, expectedLedger(false, 2));
            const left = (try seed.advance(&original)).bind(first.base.selected_sha);
            const right = (try seed.advance(&renamed)).bind(first.base.selected_sha);
            const prior = State.Head{ .base = first.base, .records = &.{left.record} };
            const other_prior = State.Head{ .base = first.base, .records = &.{right.record} };
            try left.verify(prior);
            try right.verify(other_prior);
            try t.expectError(error.DifferentHistory, prior.requireSame(other_prior));
            var follow = try first.image(prior.lookup(8306), &zero);
            defer follow.deinit();
            const next = (try prior.advance(&follow)).bind(final.base.selected_sha);
            const other_next = (try other_prior.advance(&follow)).bind(final.base.selected_sha);
            try t.expectEqualDeep(next.record, other_next.record);
            const complete = State.Head{ .base = final.base, .records = &.{ left.record, next.record } };
            const other_complete = State.Head{ .base = final.base, .records = &.{ right.record, other_next.record } };
            try next.verify(complete);
            try other_next.verify(other_complete);
            try t.expectError(error.DifferentHistory, next.verify(other_complete));
            try t.expectError(error.DifferentHistory, State.reopen(t.allocator, prior, first.pair(), final.pair(), first.base.selected_sha, other_complete.records));
            for ([_]State.Head{ prior, other_prior }, [_]State.Head{ complete, other_complete }) |start, end| {
                var one = try State.reopen(t.allocator, seed, base.pair(), first.pair(), base.base.selected_sha, start.records);
                defer one.deinit();
                var both = try State.reopen(t.allocator, start, first.pair(), final.pair(), first.base.selected_sha, end.records);
                defer both.deinit();
                try checkView(a, &one, expectedLedger(false, 1));
                try checkView(a, &both, expectedLedger(false, 2));
            }
            const unknown = State.Head{ .base = first.base, .records = &.{} };
            try t.expect(unknown.lookup(8306).prior == .unavailable);
            try t.expectError(error.ReceiptUnavailable, unknown.advance(&follow));

            // The native transaction itself needs no directory, synthetic
            // metadata rebuild, coordinator or transport. Exercise both valid
            // first histories before handing any pair to a publisher.
            const Tx = @import("order_transaction.zig").ForOrder(P, header_source, detail_source);
            try t.expectError(error.MissingHistory, Tx.bind(unknown, first.pair()));
            try t.expectError(error.DifferentBase, Tx.bind(prior, final.pair()));
            const opening = try Tx.bind(seed, base.pair());
            const chosen = try Tx.bind(prior, first.pair());
            const alternative = try Tx.bind(other_prior, first.pair());
            const closed = try Tx.bind(complete, final.pair());
            var prepared = try opening.prepare(t.allocator, 8305, &sale);
            defer prepared.deinit();
            try t.expect(prepared == .pending);
            try t.expect(try prepared.pending.recheck(opening) == .candidate_current);
            try t.expectEqualDeep(left.record, (try prepared.pending.recheck(closed)).chosen.record);
            try t.expect(try prepared.pending.recheck(alternative) == .reprepare);
            var same = try closed.prepare(t.allocator, 8305, &sale);
            defer same.deinit();
            try t.expectEqualDeep(left.record, same.chosen.record);
            try t.expectError(error.RequestConflict, closed.prepare(t.allocator, 8305, &split));

            var next_order = try chosen.prepare(t.allocator, 8306, &zero);
            defer next_order.deinit();
            try t.expectError(error.DifferentHistory, next_order.pending.recheck(alternative));
            try t.expect(try next_order.pending.recheck(chosen) == .candidate_current);
            try t.expectEqualDeep(follow.view.*, next_order.pending.pair.view.*);
            try t.expectEqualDeep(next.record, (try next_order.pending.recheck(closed)).chosen.record);
            try t.expect(chosen.read().orderCents(306) == null and chosen.read().lineCents(306, 1) == null);
            try t.expect(closed.read().orderCents(306) == 0 and closed.read().lineCents(306, 1) == 0);
            try t.expect(closed.read().orderCents(305) == 420 and closed.read().lineCents(305, 2) == -80);

            // Before selection the exact same physical checks yield no
            // result value, and the previously held history stays unchanged.
            const staged = try next.verifyPrepared(chosen.parent, &next_order.pending.pair, complete, final.pair());
            if (@TypeOf(staged) != void) @compileError("staging must not produce a selection or receipt");
            try t.expect(chosen.read().chosen(8306) == null);
            try t.expectEqualDeep(left.record, chosen.read().receipt(8305).?);
            try t.expectError(error.DifferentHistory, next.verifyPrepared(prior, &follow, other_complete, final.pair()));
            try t.expectError(error.DifferentHistory, next.verifyPrepared(other_prior, &follow, complete, final.pair()));
            try t.expectError(error.CandidateMismatch, left.verifyPrepared(seed, &different, prior, first.pair()));
            try t.expectError(error.DifferentSelection, left.verifyPrepared(seed, &original, complete, final.pair()));

            // The adapter cannot skip the staged check, arm another
            // selection, or supply a different plan during selected readback.
            const Flow = @import("order_coordinator.zig").ForOrder(P);
            var prepared_step = try Flow.Prepared.begin(prior, chosen.parent, &next_order.pending.pair);
            try t.expectError(error.NotStaged, prepared_step.beforeSwitch(prior));
            try t.expectError(error.DifferentHistory, prepared_step.verifyStage(next, other_complete, final.pair()));
            try t.expectError(error.NotStaged, prepared_step.beforeSwitch(prior));
            try prepared_step.verifyStage(next, complete, final.pair());
            try t.expectError(error.StageConsumed, prepared_step.verifyStage(next, complete, final.pair()));
            var awaiting = try prepared_step.beforeSwitch(prior);
            try t.expectError(error.StageConsumed, prepared_step.beforeSwitch(prior));
            const selected: Flow.Selected = try awaiting.readback(closed.parent, closed.capture());
            try t.expectEqualDeep(next.record, selected.picked.record);
            try t.expectError(error.ReadbackConsumed, awaiting.readback(closed.parent, closed.capture()));
            var stale = try Flow.Prepared.begin(prior, chosen.parent, &follow);
            try stale.verifyStage(next, complete, final.pair());
            try t.expectError(error.StaleParent, stale.beforeSwitch(complete));
            try t.expectError(error.StageConsumed, stale.beforeSwitch(prior));

            // An immediate readback must be this proposal's own generation.
            // A later view can prove a historical retry (above), not this cut.
            const picked: P.Chosen = try next.readback(chosen.parent, &next_order.pending.pair, closed.parent, closed.capture());
            try t.expectEqualDeep(next.record, picked.record);
            try t.expectError(error.DifferentSelection, left.readback(seed, &original, complete, final.pair()));
            try t.expectError(error.DifferentHistory, next.readback(other_prior, &follow, complete, final.pair()));
            try t.expectError(error.DifferentHistory, next.readback(prior, &follow, other_complete, final.pair()));
            try t.expectError(error.CandidateMismatch, left.readback(seed, &different, prior, first.pair()));
            try t.expectError(error.CandidateMismatch, left.readback(seed, &renamed, prior, first.pair()));

            // Independent, valid images: identical signed totals and IDs,
            // but either a different allocation or different physical rows.
            const redistributed = try Fixture.make(a, signedLedger(true, 2));
            try t.expectError(error.CandidateMismatch, redistributed.pair().requireImages(&follow));
            const reversed = try Fixture.make(a, expectedLedger(true, 2));
            try t.expectError(error.DifferentIndexImage, reversed.pair().requireImages(&follow));
            var swapped = expectedLedger(false, 2);
            std.mem.swap([3]i64, &swapped.details[4], &swapped.details[5]);
            const detail_order = try Fixture.make(a, swapped);
            try t.expectEqualSlices(u8, final.orders.index, detail_order.orders.index);
            try t.expectError(error.DifferentIndexImage, detail_order.pair().requireImages(&follow));
            var split_total = expectedLedger(false, 2);
            split_total.details[7][2] += 20;
            split_total.details[8][2] -= 20;
            const alternate_lines = try Fixture.make(a, split_total);
            try t.expectEqualSlices(u8, final.details.index, alternate_lines.details.index);
            try t.expectError(error.CandidateMismatch, alternate_lines.pair().requireImages(&follow));

            const later = try Fixture.make(a, expectedLedger(true, 1));
            try t.expectError(error.StaleParent, decision.verify(later.observation(8305, .checked_absent), &original));
            var sibling = base;
            const db_id = hash("separate order fixture");
            sibling.base.database_sha = db_id;
            sibling.orders.database_sha = db_id;
            sibling.details.database_sha = db_id;
            const other = sibling.observation(8305, .checked_absent);
            var separate = try sibling.image(other, &sale);
            defer separate.deinit();
            try t.expect(!std.meta.eql(decision.decision_sha, separate.view.pending.decision_sha));
            try t.expectError(error.StaleParent, decision.verify(other, &original));

            const outcomes = [_]struct { prior: P.Prior, expected: anyerror }{
                .{ .prior = .unverified, .expected = error.UnverifiedReceipt },
                .{ .prior = .unavailable, .expected = error.ReceiptUnavailable },
                .{ .prior = .uncertain, .expected = error.ReceiptUncertain },
                .{ .prior = .{ .known = decision.request }, .expected = error.MatchingRequest },
                .{ .prior = .{ .known = different.view.pending.request }, .expected = error.RequestConflict },
            };
            for (outcomes) |case| {
                const current = base.observation(8305, case.prior);
                try t.expectError(case.expected, base.image(current, &sale));
                try t.expectError(case.expected, decision.verify(current, &original));
            }
            try decision.verify(proof, &original);
            try checkView(a, &original, expectedLedger(false, 1));
            try t.expectEqual(before, try base.fingerprint(a));
        }

        pub fn reconcile() !void {
            var arena = std.heap.ArenaAllocator.init(t.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const initial = try Fixture.make(a, .{});
            const before = try initial.fingerprint(a);
            const lookup = initial.observation(8305, .checked_absent);
            var first = try initial.image(lookup, &sale);
            defer first.deinit();
            var peer = try initial.image(lookup, &.{ sale[1], sale[0], sale[2] });
            defer peer.deinit();
            var adjusted = try initial.image(lookup, &split);
            defer adjusted.deinit();
            var second = try initial.image(initial.observation(8306, .checked_absent), &zero);
            defer second.deinit();
            try t.expect(try peer.reconcile(lookup) == .candidate_current);

            // The trusted fixture supplies an original receipt for the first
            // order and two newer observations. Nothing here selects a root.
            const one = try Fixture.make(a, expectedLedger(false, 1));
            const two_sales = try Fixture.make(a, expectedLedger(false, 2));
            const receipt: P.Receipt = .{
                .database_sha = one.base.database_sha,
                .generation = one.base.generation,
                .selected_sha = one.base.selected_sha,
                .decision_sha = first.view.pending.decision_sha,
                .request = first.view.pending.request,
                .order_id = 305,
                .headers = 1,
                .lines = 2,
            };
            try t.expectEqual(@as(u64, 1), receipt.generation);
            try t.expectEqual(@as(u64, 2), two_sales.base.generation);
            for ([_]Fixture{ one, two_sales }) |latest| {
                const selected = latest.observation(8305, .{ .chosen = .{ .record = receipt } });
                try t.expectError(error.StaleParent, peer.view.pending.verify(selected, &peer));
                const match = try peer.reconcile(selected);
                try t.expect(match == .chosen);
                try t.expectEqualDeep(receipt, match.chosen.record);
                try t.expectError(error.RequestConflict, adjusted.reconcile(selected));
                try t.expectError(error.MatchingRequest, latest.image(selected, &sale));
                try t.expectError(error.IncompleteReceipt, peer.reconcile(latest.observation(8305, .{ .known = receipt.request })));
                try t.expectError(error.UnverifiedReceipt, peer.reconcile(latest.observation(8305, .unverified)));
                try t.expectError(error.ReceiptUnavailable, peer.reconcile(latest.observation(8305, .unavailable)));
                try t.expectError(error.ReceiptUncertain, peer.reconcile(latest.observation(8305, .uncertain)));
            }

            // A different request advanced the root. Only an authoritative
            // absence permits the caller to prepare again from the new pair.
            const fresh = one.observation(8306, .checked_absent);
            try t.expect(try second.reconcile(fresh) == .reprepare);
            try t.expectError(error.StaleParent, second.view.pending.verify(fresh, &second));
            const one_before = try one.fingerprint(a);
            var rebased = try one.image(fresh, &zero);
            defer rebased.deinit();
            try t.expect(try rebased.reconcile(fresh) == .candidate_current);
            try t.expectEqualDeep(second.view.pending.request, rebased.view.pending.request);
            try t.expect(!std.meta.eql(second.view.pending.decision_sha, rebased.view.pending.decision_sha));
            const after_rebase: P.Receipt = .{
                .database_sha = two_sales.base.database_sha,
                .generation = 2,
                .selected_sha = two_sales.base.selected_sha,
                .decision_sha = rebased.view.pending.decision_sha,
                .request = rebased.view.pending.request,
                .order_id = 306,
                .headers = 1,
                .lines = 1,
            };
            const observed = two_sales.observation(8306, .{ .chosen = .{ .record = after_rebase } });
            const chosen_second = try second.reconcile(observed);
            try t.expect(chosen_second == .chosen);
            try t.expectEqualDeep(after_rebase, chosen_second.chosen.record);
            try t.expectError(error.DifferentRequest, peer.reconcile(observed));
            try t.expectError(error.StaleParent, rebased.reconcile(initial.observation(8306, .checked_absent)));
            try checkView(a, &rebased, expectedLedger(false, 2));
            try checkView(a, &second, expectedLedger(true, 1));
            try t.expectEqual(one_before, try one.fingerprint(a));
            try t.expectEqual(before, try initial.fingerprint(a));
        }

        const adjustment = [_]P.Part{
            .{ .order = .{ .id = 307, .total = -137 } },
            .{ .line = .{ .order = 307, .number = 1, .cents = 17 } },
            .{ .line = .{ .order = 307, .number = 2, .cents = -154 } },
        };

        fn signedLedger(south: bool, generation: usize) Ledger {
            var expected = expectedLedger(false, @min(generation, 2));
            if (south) {
                expected.orders[0][1] -= 100;
                expected.orders[3][1] += 100;
                expected.details[0][2] -= 100;
                expected.details[5][2] += 100;
            }
            if (generation == 3) {
                expected.orders[6] = .{ 307, -137 };
                expected.details[10] = .{ 307, 1, 17 };
                expected.details[11] = .{ 307, 2, -154 };
                expected.count = 7;
                expected.lines = 12;
            }
            return expected;
        }

        fn respond(a: Allocator, value: anytype) !void {
            // Column, index and digest bytes must round trip even when the
            // array happens to form valid UTF-8.
            const json = try std.json.Stringify.valueAlloc(a, value, .{ .emit_strings_as_arrays = true });
            try std.Io.File.stdout().writeStreamingAll(t.io, json);
        }

        // Private serial handoff only. The verifier either sees a complete
        // selected receipt, or obtains both native candidate images together.
        // No selected file is modified by this test executable.
        fn handoff(a: Allocator, inputs: anytype) !void {
            const tip = inputs.tip;
            const generation: usize = @intCast(tip.base.generation);
            const expected = try Fixture.make(a, signedLedger(tip.south, generation));
            for ([_]P.Capture{ expected.orders, expected.details }, [_]P.Capture{ tip.orders, tip.details }) |want, got| {
                try t.expectEqual(want.meta.row_count, got.meta.row_count);
                for (want.columns, got.columns) |w, r| try t.expectEqualSlices(u8, w.bytes, r.bytes);
                try t.expectEqualSlices(u8, want.index, got.index);
            }
            const checked = inputs.lookup(8306);
            const records = inputs.receipts orelse return error.MissingFixture;
            const first = inputs.first orelse return error.MissingFixture;
            const source = Fixture{ .base = first.base, .orders = first.orders, .details = first.details };
            try t.expectEqual(@as(u64, 8305), records[0].request.number);
            const begin = source.observation(8306, .checked_absent);
            var candidate = try source.image(begin, &zero);
            defer candidate.deinit();
            const result = try candidate.reconcile(checked);
            switch (result) {
                .candidate_current => {
                    try t.expectEqual(@as(usize, 1), generation);
                    try checkView(a, &candidate, signedLedger(tip.south, 2));
                    const view = candidate.view;
                    try respond(a, .{
                        .previous = records,
                        .pending = view.pending,
                        .orders = .{ .rows = view.orders.rows, .columns = view.orders.columns, .index = view.orders.index.entries },
                        .details = .{ .rows = view.details.rows, .columns = view.details.columns, .index = view.details.index.entries },
                    });
                },
                .chosen => |picked| {
                    const receipt = picked.record;
                    try t.expectEqual(@as(usize, 2), generation);
                    try t.expectEqualDeep(records[1], receipt);
                    try t.expectEqual(candidate.view.pending.decision_sha, receipt.decision_sha);
                    try t.expectError(error.MatchingRequest, P.prepare(checked, tip.orders, tip.details, &zero));
                    try respond(a, .{ .previous = records, .receipt = receipt });
                },
                .reprepare => return error.InconsistentFixture,
            }
        }

        pub fn readFixture() !void {
            var arena = std.heap.ArenaAllocator.init(t.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            if (comptime @import("builtin").os.tag != .linux) return error.SkipZigTest;
            const mode = t.environ.getPosix("SA_DB_TEST_INPUT_MODE") orelse return error.SkipZigTest;
            if (std.mem.startsWith(u8, mode, "volume-bench"))
                return @import("order_benchmark.zig").run(P, init, mode);
            if (std.mem.startsWith(u8, mode, "volume-restart"))
                return @import("order_restart_test.zig").run(P, init, mode);
            if (std.mem.eql(u8, mode, "pilot-memory"))
                return @import("order_pilot_test.zig").run(P, init, header_source, detail_source, a);
            const native = @import("order_publish_test.zig");
            const Book = @import("order_store.zig").ForOrder(P, init, header_source, detail_source);
            if (std.mem.eql(u8, mode, "store-current")) return native.bridge(P, init, Book, a, null, &.{}, .files);
            if (std.mem.eql(u8, mode, "store-inspect-root"))
                return native.inspectRoot(P, init, Book, a);
            if (std.mem.eql(u8, mode, "store-startup"))
                return native.startup(P, init, Book, a);
            if (std.mem.eql(u8, mode, "store-receipt")) {
                const raw = t.environ.getPosix("SA_DB_TEST_ORDER_QUERY") orelse return error.MissingRequest;
                if (raw.len == 0 or raw.len > 20) return error.OutsidePlan;
                const key = try std.fmt.parseInt(u64, raw, 10);
                if (key == 0) return error.OutsidePlan;
                return native.query(P, init, Book, a, key);
            }
            const confirm = std.mem.eql(u8, mode, "store-confirmed");
            if (confirm or std.mem.eql(u8, mode, "store-submit")) {
                var number: u64 = undefined;
                var buffer: [P.max_lines + 1]P.Part = undefined;
                const request = try @import("order_pilot_test.zig").submission(P, a, &number, &buffer);
                return native.bridge(P, init, Book, a, number, request, if (confirm) .owner_directories else .files);
            }
            // Compatibility vectors only. The publisher selects by ordinal.
            if (std.mem.eql(u8, mode, "store-8305")) return native.bridge(P, init, Book, a, 8305, &sale, .files);
            if (std.mem.eql(u8, mode, "store-8306")) return native.bridge(P, init, Book, a, 8306, &zero, .files);
            if (std.mem.eql(u8, mode, "store-8307")) return native.bridge(P, init, Book, a, 8307, &adjustment, .files);
            if (std.mem.eql(u8, mode, "native-selected") or std.mem.eql(u8, mode, "native-held"))
                return native.observe(P, init, a, std.mem.eql(u8, mode, "native-held"));
            if (std.mem.eql(u8, mode, "native-8305"))
                return native.run(P, init, a, 8305, &sale);
            if (std.mem.eql(u8, mode, "native-8306"))
                return native.run(P, init, a, 8306, &zero);
            if (std.mem.eql(u8, mode, "native-8307"))
                return native.run(P, init, a, 8307, &adjustment);
            const inputs = try @import("order_read_test.zig").open(P, init, a);
            const tip = inputs.tip;
            const snapshot = Fixture{ .base = tip.base, .orders = tip.orders, .details = tip.details };
            const before = try snapshot.fingerprint(a);
            const generation: usize = @intCast(tip.base.generation);
            const proof = inputs.lookup(8305 + generation);
            const parts: []const P.Part = switch (generation) {
                0 => &sale,
                1 => &zero,
                else => &adjustment,
            };
            if (std.mem.eql(u8, mode, "handoff")) return handoff(a, &inputs);
            if (std.mem.eql(u8, mode, "current-only")) {
                try t.expect(inputs.receipts == null and proof.prior == .unavailable);
                try t.expect(inputs.lookup(8305).prior == .unavailable and inputs.lookup(8306).prior == .unavailable);
                try t.expectError(error.ReceiptUnavailable, snapshot.image(proof, parts));
                try t.expectError(error.ReceiptUnavailable, Book.fromSelected(t.allocator, &inputs));
                try t.expectError(error.ReceiptUnavailable, inputs.transaction(Book.Transaction));
                try t.expectEqual(before, try snapshot.fingerprint(a));
                return;
            }
            try t.expectEqualStrings("complete", mode);
            // Complete but independently supplied pins are not a root selection.
            try t.expectError(error.UnverifiedReceipt, Book.fromSelected(t.allocator, &inputs));
            try t.expectError(error.UnverifiedReceipt, inputs.transaction(Book.Transaction));
            try t.expect(proof.prior == .checked_absent);
            const seed = inputs.seed orelse return error.MissingFixture;
            const records = inputs.receipts orelse return error.MissingFixture;
            try t.expectEqual(generation, records.len);
            // The held request can predate the parent on which it actually
            // succeeded. Only the retained record can give the exact result.
            for (records, 0..) |receipt, i| {
                const number: u64 = 8305 + i;
                const replay: []const P.Part = if (i == 0) &sale else &zero;
                const start = Fixture{ .base = seed.base, .orders = seed.orders, .details = seed.details };
                var original = try start.image(start.observation(number, .checked_absent), replay);
                defer original.deinit();
                const observed = inputs.lookup(number);
                const retry = try original.reconcile(observed);
                try t.expect(retry == .chosen);
                try t.expectEqualDeep(receipt, retry.chosen.record);
                try t.expectEqual(i + 1, retry.chosen.record.generation);
                try t.expectEqual(@as(u64, 305 + i), retry.chosen.record.order_id);
                try t.expectError(error.MatchingRequest, snapshot.image(observed, replay));
                if (i == 0) {
                    var changed = try start.image(start.observation(number, .checked_absent), &split);
                    defer changed.deinit();
                    try t.expectError(error.RequestConflict, changed.reconcile(observed));
                }
            }
            try t.expectEqual(before, try snapshot.fingerprint(a));
            // One new candidate from the same independently opened pair.
            var candidate = try snapshot.image(proof, parts);
            defer candidate.deinit();
            try candidate.view.pending.verify(proof, &candidate);
            try t.expectEqualDeep(tip.base, candidate.view.pending.parent);
            try digestEqual(inputs.expected_decision orelse return error.MissingFixture, candidate.view.pending.decision_sha);
            try checkView(a, &candidate, signedLedger(tip.south, generation + 1));
            try t.expectEqual(before, try snapshot.fingerprint(a));
        }
    };
}
