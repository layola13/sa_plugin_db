//! Synthetic request adapter for the opt-in memory store. Only this test
//! target handles environment input, assertions and serialization.
const std = @import("std");
const storage = @import("order_store.zig");
const t = std.testing;
const Allocator = std.mem.Allocator;
const Digest = [32]u8;

const Action = enum { submit, cancel, unavailable, uncertain };
const Call = struct {
    action: Action,
    request: u64,
    order: u64,
    total: i64,
    lines: []const struct { line: u64, cents: i64 },
};
const Input = struct {
    tag: storage.Domain,
    owner: Digest,
    missing_order: u64,
    calls: []const Call,
};
const Outcome = enum { accepted, original, conflict, constraint, cancelled, unavailable, uncertain, full };

fn fill(comptime P: type, req: Call, parts: *[P.max_lines + 1]P.Part) !void {
    if (req.lines.len == 0 or req.lines.len > P.max_lines) return error.OutsidePlan;
    parts[0] = .{ .order = .{ .id = req.order, .total = req.total } };
    for (req.lines, 1..) |l, i| parts[i] = .{ .line = .{ .order = req.order, .number = l.line, .cents = l.cents } };
}

// The selected-root test accepts one ordinary typed submission, never a
// path, slot, generation or root digest. Reuse the exact memory call shape.
pub fn submission(comptime P: type, a: Allocator, number: *u64, parts: *[P.max_lines + 1]P.Part) ![]const P.Part {
    const raw = t.environ.getPosix("SA_DB_TEST_ORDER_CALL") orelse return error.MissingRequest;
    if (raw.len > 2048) return error.OutsidePlan;
    const req = try std.json.parseFromSliceLeaky(Call, a, raw, .{});
    if (req.action != .submit or req.lines.len > 2) return error.OutsidePlan;
    try fill(P, req, parts);
    number.* = req.request;
    return parts[0 .. req.lines.len + 1];
}

fn Pilot(comptime P: type, comptime init: type, comptime header: []const u8, comptime detail: []const u8) type {
    return struct {
        const Book = storage.ForOrder(P, init, header, detail);
        const Answer = struct { status: Outcome, receipt: ?P.Receipt = null };
        const Step = struct { generation: u64, selected: Digest, answer: Answer };

        fn stage(book: *const Book, req: Call) !Book.Stage {
            var parts: [P.max_lines + 1]P.Part = undefined;
            try fill(P, req, &parts);
            return book.prepare(req.request, parts[0 .. req.lines.len + 1], switch (req.action) {
                .unavailable => .unavailable,
                .uncertain => .uncertain,
                else => .complete,
            });
        }

        fn apply(book: *Book, req: Call) !Answer {
            var work = stage(book, req) catch |err| switch (err) {
                error.RequestConflict => return .{ .status = .conflict },
                error.ConstraintViolation => return .{ .status = .constraint },
                error.ReceiptUnavailable => return .{ .status = .unavailable },
                error.ReceiptUncertain => return .{ .status = .uncertain },
                else => return err,
            };
            defer work.deinit();
            if (work == .original) return .{ .status = .original, .receipt = work.original };
            if (req.action == .cancel) return .{ .status = .cancelled };
            if (req.action != .submit) return error.MissingObservation;
            return switch (try book.select(&work.pending)) {
                .accepted => |r| .{ .status = .accepted, .receipt = r },
                .original => |r| .{ .status = .original, .receipt = r },
                .full => .{ .status = .full },
                .reprepare => error.UnexpectedStale,
            };
        }

        fn visible(view: Book.View, req: Call, receipt: ?P.Receipt) !void {
            try t.expectEqualDeep(receipt, view.receipt(req.request));
            try t.expectEqual(if (receipt != null) @as(?i64, req.total) else null, view.orderCents(req.order));
            for (req.lines) |l| try t.expectEqual(if (receipt != null) @as(?i64, l.cents) else null, view.lineCents(req.order, l.line));
            try t.expect(view.lineCents(req.order, req.lines.len + 1) == null);
        }

        // Four preparations share one empty base. Choose one, then inspect
        // the other normal proposals against the actual selected history.
        fn siblings(input: Input, first: Call, second: Call) !void {
            const book = try Book.create(t.allocator, input.tag, input.owner);
            defer book.destroy();
            const other = try Book.create(t.allocator, input.tag, input.owner);
            defer other.destroy();
            const empty = book.read();
            var first_try = try stage(book, first);
            defer first_try.deinit();
            var same = try stage(book, first);
            defer same.deinit();
            var late = try stage(book, second);
            defer late.deinit();
            var changed = second;
            changed.request = first.request;
            var conflict = try stage(book, changed);
            defer conflict.deinit();
            try t.expectError(error.DifferentDatabase, other.select(&first_try.pending));
            try visible(book.read(), first, null);
            try visible(book.read(), second, null);
            const a = (try book.select(&first_try.pending)).accepted;
            try t.expectError(error.AlreadySelected, book.select(&first_try.pending));
            const middle = book.read();
            try visible(middle, first, a);
            try visible(middle, second, null);
            try t.expectEqualDeep(a, (try book.select(&same.pending)).original);
            try t.expectError(error.RequestConflict, book.select(&conflict.pending));
            try t.expect((try book.select(&late.pending)) == .reprepare);
            try t.expectEqualDeep(middle.base, book.read().base);
            const b = (try apply(book, second)).receipt.?;
            const latest = book.read();
            try t.expectEqual(@as(u64, 2), latest.base.generation);
            try t.expectEqual(@as(usize, 2), latest.receipts.len);
            try visible(latest, first, a);
            try visible(latest, second, b);
            try visible(middle, first, a);
            try visible(middle, second, null);
            try visible(empty, first, null);
            try visible(empty, second, null);
            try visible(other.read(), first, null);
            try t.expectEqualDeep(a, (try book.select(&same.pending)).original);
            try t.expectEqualDeep(latest.base, book.read().base);
        }

        fn encoded(a: Allocator, view: Book.View) ![]const u8 {
            return std.json.Stringify.valueAlloc(a, .{
                .base = view.base,
                .orders = view.orders,
                .details = view.details,
                .receipts = view.receipts,
            }, .{ .emit_strings_as_arrays = true });
        }

        fn execute(a: Allocator, input: Input) !void {
            const book = try Book.create(t.allocator, input.tag, input.owner);
            var alive = true;
            defer if (alive) book.destroy();
            var empty = try book.read().retain(t.allocator);
            defer empty.deinit();
            var prior: ?Book.Held = null;
            defer if (prior) |*snapshot| snapshot.deinit();
            var saved: []const u8 = &.{};
            const responses = try a.alloc(Step, input.calls.len);
            var first: ?Call = null;
            for (input.calls, responses) |req, *step| {
                const held = book.read();
                const before = try encoded(a, held);
                const answer = try apply(book, req);
                const fresh = book.read();
                try t.expectEqualStrings(before, try encoded(a, held));
                try t.expect(fresh.orderCents(input.missing_order) == null);
                if (answer.status != .accepted) {
                    try t.expectEqualStrings(before, try encoded(a, fresh));
                } else {
                    try visible(held, req, null);
                    try visible(fresh, req, answer.receipt);
                    if (fresh.base.generation == 1) {
                        first = req;
                        prior = try fresh.retain(t.allocator);
                        const detached = prior.?.read();
                        try t.expect(detached.receipts.ptr != fresh.receipts.ptr);
                        inline for (.{ "orders", "details" }) |member| {
                            const left = @field(fresh, member);
                            const right = @field(detached, member);
                            try t.expect(left.index.ptr != right.index.ptr and left.columns.ptr != right.columns.ptr);
                            for (left.columns, right.columns) |src, dst| try t.expect(src.bytes.ptr != dst.bytes.ptr);
                        }
                        saved = try encoded(a, fresh);
                    }
                    if (fresh.base.generation == 2) try siblings(input, first.?, req);
                }
                step.* = .{ .generation = fresh.base.generation, .selected = fresh.base.selected_sha, .answer = answer };
            }
            var retained = try book.read().retain(t.allocator);
            defer retained.deinit();
            const final = try encoded(a, book.read());
            book.destroy();
            alive = false;
            try t.expectEqual(@as(u64, 0), empty.read().base.generation);
            try t.expect(empty.read().orderCents(input.missing_order) == null);
            if (prior) |*snapshot| {
                try t.expectEqualStrings(saved, try encoded(a, snapshot.read()));
                try visible(snapshot.read(), first.?, snapshot.read().receipt(first.?.request).?);
            }
            const selected = retained.read();
            try t.expectEqualStrings(final, try encoded(a, selected));
            const data = try std.json.Stringify.valueAlloc(a, .{
                .steps = responses,
                .receipts = selected.receipts,
                .orders = selected.orders,
                .details = selected.details,
            }, .{ .emit_strings_as_arrays = true });
            try std.Io.File.stdout().writeStreamingAll(t.io, data);
        }
    };
}

pub fn run(comptime P: type, comptime init: type, comptime header: []const u8, comptime detail: []const u8, a: Allocator) !void {
    const bytes = t.environ.getPosix("SA_DB_TEST_MEMORY_REQUESTS") orelse return error.SkipZigTest;
    if (bytes.len > 32768) return error.OutsidePlan;
    const input = try std.json.parseFromSliceLeaky(Input, a, bytes, .{});
    if (input.calls.len == 0 or input.calls.len > 24) return error.OutsidePlan;
    const Driver = Pilot(P, init, header, detail);
    if (t.environ.getPosix("SA_DB_TEST_ORDER_THREADS")) |release|
        return @import("order_store_threads_test.zig").run(P, Driver.Book, Call, Driver.stage, a, input, release);
    try Driver.execute(a, input);
}
