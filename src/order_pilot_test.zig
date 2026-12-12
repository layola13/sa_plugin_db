//! Explicit validation only. There is no open, path, publication, SDK,
//! plugin entry or persistence. The test runner supplies typed synthetic
//! requests; the memory state owns complete native images and mock receipts.
const std = @import("std");
const db = @import("table.zig");
const t = std.testing;
const Allocator = std.mem.Allocator;
const Digest = [32]u8;
const Sha256 = std.crypto.hash.sha2.Sha256;

const Action = enum { submit, cancel, unavailable, uncertain };
const Call = struct {
    action: Action,
    request: u64,
    order: u64,
    total: i64,
    lines: []const struct { line: u64, cents: i64 },
};
const Input = struct {
    tag: enum { private_order_memory_v1 },
    owner: Digest,
    missing_order: u64,
    calls: []const Call,
};
const Outcome = enum { accepted, original, conflict, constraint, cancelled, unavailable, uncertain, full };

fn hash(bytes: []const u8) Digest {
    var sha: Digest = undefined;
    Sha256.hash(bytes, &sha, .{});
    return sha;
}
fn hex(a: Allocator, bytes: []const u8) ![]const u8 {
    return a.dupe(u8, &std.fmt.bytesToHex(hash(bytes), .lower));
}

fn Pilot(comptime P: type, comptime init: type, comptime header: []const u8, comptime detail: []const u8) type {
    return struct {
        const Self = @This();
        const Answer = struct {
            status: Outcome,
            receipt: ?P.Receipt = null,
        };
        const Step = struct {
            generation: u64,
            selected: Digest,
            answer: Answer,
        };

        base: P.Base,
        orders: P.Capture,
        details: P.Capture,
        records: []const P.Receipt = &.{},

        // Copy actual output bytes. Never synthesize the next parent from
        // the expected ledger, or keep a slice into a released candidate.
        fn capture(a: Allocator, comptime pair: bool, base: P.Base, columns: []const db.RawColumnBytes, index: []const u8) !P.Capture {
            const name = if (pair) "OrderLines_2026" else "Orders_2026";
            const version = if (pair) base.details else base.orders;
            const meta = try a.create(db.TableMeta);
            meta.* = try init.compile(a, name, name ++ ".sadb-schema", if (pair) detail else header);
            meta.epoch = version.epoch;
            meta.row_count = version.rows;
            const cols = try a.alloc(db.RawColumnBytes, columns.len);
            const files = try a.alloc(db.FileMeta, cols.len);
            for (cols, files, columns) |*col, *file, source| {
                col.* = .{ .bytes = try a.dupe(u8, source.bytes) };
                file.* = .{ .path = "", .bytes = col.bytes.len, .sha256 = try hex(a, col.bytes) };
            }
            if (version.rows != 0) {
                meta.segments = try a.alloc(db.SegmentMeta, 1);
                meta.segments[0] = .{ .id = 0, .rows = version.rows, .files = files };
                meta.next_segment_id = 1;
            }
            meta.indexes = try a.alloc(db.IndexMeta, 1);
            meta.indexes[0] = try init.make_index(a, .{
                .kind = if (pair) .u64_pair else .u64,
                .column_index = 0,
                .column_index2 = if (pair) 1 else null,
                .unique = true,
            });
            meta.indexes[0].bytes = index.len;
            meta.indexes[0].sha256 = try hex(a, index);
            return .{ .database_sha = base.database_sha, .selected_sha = base.selected_sha, .meta = meta, .columns = cols, .index = try a.dupe(u8, index) };
        }

        fn empty(a: Allocator, owner: Digest) !Self {
            const base: P.Base = .{
                .database_sha = owner,
                .selected_sha = hash(&("private-order-memory.empty\x00".* ++ owner)),
                .generation = 0,
                .orders = .{ .rows = 0, .epoch = 3, .schema_sha = hash(header) },
                .details = .{ .rows = 0, .epoch = 4, .schema_sha = hash(detail) },
            };
            const cols: [3]db.RawColumnBytes = @splat(.{ .bytes = &.{} });
            return .{
                .base = base,
                .orders = try capture(a, false, base, cols[0..2], &.{}),
                .details = try capture(a, true, base, &cols, &.{}),
            };
        }

        fn lookup(self: *const Self, req: Call) P.Check {
            var check: P.Check = .{ .parent = self.base, .number = req.request, .prior = .checked_absent };
            // Explicit input states, not simulated storage failures.
            switch (req.action) {
                .unavailable => check.prior = .unavailable,
                .uncertain => check.prior = .uncertain,
                else => for (self.records) |r| {
                    if (r.request.number == req.request) {
                        check.prior = .{ .confirmed = r };
                        break;
                    }
                },
            }
            return check;
        }

        fn apply(self: *Self, a: Allocator, req: Call, missing: u64) !Answer {
            if (req.lines.len == 0 or req.lines.len > P.max_lines) return error.OutsidePlan;
            var parts: [P.max_lines + 1]P.Part = undefined;
            parts[0] = .{ .order = .{ .id = req.order, .total = req.total } };
            for (req.lines, 1..) |l, i| parts[i] = .{ .line = .{ .order = req.order, .number = l.line, .cents = l.cents } };
            const checked = self.lookup(req);
            var candidate = P.materialize(t.allocator, checked, self.orders, self.details, parts[0 .. req.lines.len + 1]) catch |err| switch (err) {
                error.MatchingRequest => {
                    if (checked.prior != .confirmed) return error.MissingReceipt;
                    return .{ .status = .original, .receipt = checked.prior.confirmed };
                },
                error.RequestConflict => return .{ .status = .conflict },
                error.ConstraintViolation => return .{ .status = .constraint },
                error.ReceiptUnavailable => return .{ .status = .unavailable },
                error.ReceiptUncertain => return .{ .status = .uncertain },
                else => return err,
            };
            defer candidate.deinit();
            const both = candidate.view;
            const decision = both.pending;
            try decision.verify(checked, &candidate);
            try t.expectEqual(req.total, candidate.orderCents(req.order).?);
            try t.expect(candidate.orderCents(missing) == null);
            for (req.lines) |l| try t.expectEqual(l.cents, candidate.lineCents(req.order, l.line).?);
            try t.expect(candidate.lineCents(req.order, req.lines.len + 1) == null);
            if (req.action == .cancel) return .{ .status = .cancelled };
            if (self.records.len == 3) return .{ .status = .full };
            if (req.action != .submit) return error.MissingObservation;

            var base = self.base;
            base.generation = decision.next_generation;
            base.selected_sha = hash(&("private-order-memory.selected\x00".* ++ decision.decision_sha));
            base.orders.epoch += 1;
            base.orders.rows = both.orders.rows;
            base.details.epoch += 1;
            base.details.rows = both.details.rows;
            const receipt: P.Receipt = .{
                .database_sha = base.database_sha,
                .generation = base.generation,
                .selected_sha = base.selected_sha,
                .decision_sha = decision.decision_sha,
                .request = decision.request,
                .order_id = req.order,
                .headers = base.orders.rows - self.base.orders.rows,
                .lines = base.details.rows - self.base.details.rows,
            };
            const records = try a.alloc(P.Receipt, self.records.len + 1);
            @memcpy(records[0..self.records.len], self.records);
            records[self.records.len] = receipt;
            const successor: Self = .{
                .base = base,
                .orders = try capture(a, false, base, &both.orders.columns, both.orders.index.entries),
                .details = try capture(a, true, base, &both.details.columns, both.details.index.entries),
                .records = records,
            };
            try t.expectEqualDeep(receipt, (try candidate.reconcile(successor.lookup(req))).original);
            self.* = successor;
            return .{ .status = .accepted, .receipt = receipt };
        }

        fn execute(a: Allocator, input: Input) !void {
            var state = try empty(a, input.owner);
            const responses = try a.alloc(Step, input.calls.len);
            for (input.calls, responses) |req, *step| {
                const prior = state;
                const before = try std.json.Stringify.valueAlloc(a, prior, .{ .emit_strings_as_arrays = true });
                const outcome = try state.apply(a, req, input.missing_order);
                try t.expectEqualStrings(before, try std.json.Stringify.valueAlloc(a, prior, .{ .emit_strings_as_arrays = true }));
                if (outcome.status != .accepted) try t.expectEqualDeep(prior, state);
                step.* = .{ .generation = state.base.generation, .selected = state.base.selected_sha, .answer = outcome };
            }
            const data = try std.json.Stringify.valueAlloc(a, .{
                .steps = responses,
                .receipts = state.records,
                .orders = .{ .columns = state.orders.columns, .index = state.orders.index },
                .details = .{ .columns = state.details.columns, .index = state.details.index },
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
    try Pilot(P, init, header, detail).execute(a, input);
}
