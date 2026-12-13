//! A single append transition for an order and its lines. The storage owner
//! verifies and pins one root and the complete history before lending a Head.
//! No file format, slot count, paths, I/O, publication, sync or ACK authority.
//! Heads borrow immutable records. A proposed Placement is NOT a receipt of
//! success: the caller still owns selection and independent confirmation.
const std = @import("std");
const Digest = [32]u8;

fn sameRecords(a: anytype, b: @TypeOf(a)) bool {
    if (a.len != b.len) return false;
    for (a, b) |left, right| if (!std.meta.eql(left, right)) return false;
    return true;
}

fn word(bytes: []const u8, row: u64) u64 {
    const offset: usize = @intCast(row * 8);
    return std.mem.readInt(u64, bytes[offset..][0..8], .little);
}

pub fn ForOrder(comptime P: type) type {
    return struct {
        pub const Head = struct {
            base: P.Base,
            records: []const P.Receipt,

            // Lookup is for a complete pinned history only. A missing history
            // must never be interpreted as a fresh request at a nonempty tip.
            pub fn lookup(self: Head, number: u64) P.Check {
                var check: P.Check = .{ .parent = self.base, .number = number, .prior = .unavailable };
                if (self.records.len != self.base.generation) return check;
                for (self.records) |r| {
                    if (r.request.number == number) {
                        check.prior = .{ .chosen = .{ .record = r } };
                        return check;
                    }
                }
                check.prior = .checked_absent;
                return check;
            }

            // A pair digest names both table images, not the request numbers
            // that produced them. Compare the complete prefix at a handoff.
            pub fn requireSame(self: Head, observed: Head) !void {
                if (!std.meta.eql(self.base, observed.base)) return error.StaleParent;
                if (self.records.len != self.base.generation or
                    !sameRecords(self.records, observed.records)) return error.DifferentHistory;
            }

            pub fn advance(self: Head, candidate: *const P.Candidate) !Step {
                const pair = candidate.view;
                const plan = pair.pending;
                try plan.verify(self.lookup(plan.request.number), candidate);
                const parent = self.base;
                const lines = std.math.sub(u64, pair.details.rows, parent.details.rows) catch return error.CandidateMismatch;
                if (pair.orders.rows != try std.math.add(u64, parent.orders.rows, 1) or
                    lines == 0 or lines > P.max_lines) return error.CandidateMismatch;
                return .{
                    .parent = self,
                    .generation = plan.next_generation,
                    .orders = try nextVersion(parent.orders, pair.orders.rows),
                    .details = try nextVersion(parent.details, pair.details.rows),
                    .order = word(pair.orders.columns[0].bytes, parent.orders.rows),
                    .request = plan.request,
                    .decision_sha = plan.decision_sha,
                };
            }
        };

        fn nextVersion(prior: P.Version, rows: u64) !P.Version {
            return .{ .epoch = try std.math.add(u64, prior.epoch, 1), .rows = rows, .schema_sha = prior.schema_sha };
        }

        // Both member versions are known before staging either image. Bind
        // the owner-specific selection digest only after encoding the pair.
        pub const Step = struct {
            parent: Head,
            generation: u64,
            orders: P.Version,
            details: P.Version,
            order: u64,
            request: P.Identity,
            decision_sha: Digest,

            pub fn bind(self: Step, selection: Digest) Placement {
                const source = self.parent.base;
                return .{
                    .parent = self.parent,
                    .base = .{
                        .database_sha = source.database_sha,
                        .selected_sha = selection,
                        .generation = self.generation,
                        .orders = self.orders,
                        .details = self.details,
                    },
                    .record = .{
                        .database_sha = source.database_sha,
                        .generation = self.generation,
                        .selected_sha = selection,
                        .decision_sha = self.decision_sha,
                        .request = self.request,
                        .order_id = self.order,
                        .headers = 1,
                        .lines = self.details.rows - source.details.rows,
                    },
                };
            }
        };

        pub const Placement = struct {
            parent: Head,
            base: P.Base,
            record: P.Receipt,

            // Require the *original* prefix plus exactly this one new record.
            // This check neither publishes the pair nor establishes durability.
            pub fn verify(self: Placement, observed: Head) !void {
                if (!std.meta.eql(self.base, observed.base)) return error.DifferentSelection;
                const n = self.parent.records.len;
                if (observed.records.len != self.base.generation or observed.records.len == 0 or
                    observed.records.len - 1 != n) return error.MissingHistory;
                if (!sameRecords(self.parent.records, observed.records[0..n])) return error.DifferentHistory;
                if (!std.meta.eql(self.record, observed.records[n])) return error.UnverifiedReceipt;
            }

            // Common to staged and selected bytes. Reconstruct the expected
            // proposal fields in memory only. The staged copy has no authority
            // to supply an original, chosen result, confirmation or reply.
            pub fn verifyPrepared(self: Placement, original: Head, candidate: *const P.Candidate, observed: Head, pair: Snapshot) !void {
                try original.requireSame(self.parent);
                try self.verify(observed);
                if (!std.meta.eql(observed.base, pair.base)) return error.DifferentBase;
                const expected = (try original.advance(candidate)).bind(self.base.selected_sha);
                if (!std.meta.eql(expected.base, self.base) or !std.meta.eql(expected.record, self.record))
                    return error.CandidateMismatch;
                try pair.requireImages(candidate);
            }

            // Only the independent read through the selected root reaches
            // this step. A selection is not a durable or delivered result.
            pub fn readback(self: Placement, original: Head, candidate: *const P.Candidate, observed: Head, pair: Snapshot) !P.Chosen {
                try self.verifyPrepared(original, candidate, observed, pair);
                const picked = try candidate.reconcile(observed.lookup(self.record.request.number));
                if (picked != .chosen or !std.meta.eql(self.record, picked.chosen.record))
                    return error.UnverifiedReceipt;
                return picked.chosen;
            }
        };

        pub const Snapshot = struct {
            base: P.Base,
            orders: P.Capture,
            details: P.Capture,

            // Both members have passed native metadata and index validation.
            // Compare actual physical bytes, including unchanged prefix rows.
            pub fn requireImages(self: Snapshot, candidate: *const P.Candidate) !void {
                try checkImage(self.orders, candidate.view.orders);
                try checkImage(self.details, candidate.view.details);
            }
        };

        // The decoder supplies an authenticated parent link and complete
        // records through 'after'. Rebuild from the physical signed append,
        // not from a caller-provided request. Compare every existing row and
        // both indexes; the returned candidate owns its storage.
        pub fn reopen(allocator: std.mem.Allocator, parent: Head, before: Snapshot, after: Snapshot, parent_sha: Digest, records: []const P.Receipt) !P.Candidate {
            if (records.len == 0 or records.len != after.base.generation or
                records.len - 1 != before.base.generation) return error.MissingHistory;
            if (!std.meta.eql(parent_sha, before.base.selected_sha)) return error.StaleParent;
            const count = records.len - 1;
            try parent.requireSame(.{ .base = before.base, .records = records[0..count] });
            const entry = records[count];
            if (entry.headers != 1 or entry.lines == 0 or entry.lines > P.max_lines or
                after.base.orders.rows != try std.math.add(u64, before.base.orders.rows, 1) or
                after.base.details.rows != try std.math.add(u64, before.base.details.rows, entry.lines))
                return error.CandidateMismatch;
            // Validate fixed-width lengths, native metadata and both unique
            // index-to-row mappings before interpreting the new row offsets.
            try P.validatePair(after.base, after.orders, after.details);
            const order = after.orders.columns;
            const start = before.base.orders.rows;
            var parts: [1 + P.max_lines]P.Part = undefined;
            parts[0] = .{ .order = .{ .id = word(order[0].bytes, start), .total = @bitCast(word(order[1].bytes, start)) } };
            const detail = after.details.columns;
            const n: usize = @intCast(entry.lines);
            for (0..n) |i| {
                const row = before.base.details.rows + i;
                parts[i + 1] = .{ .line = .{
                    .order = word(detail[0].bytes, row),
                    .number = word(detail[1].bytes, row),
                    .cents = @bitCast(word(detail[2].bytes, row)),
                } };
            }
            const proof = parent.lookup(entry.request.number);
            var rebuilt = try P.materialize(allocator, proof, before.orders, before.details, parts[0 .. n + 1]);
            errdefer rebuilt.deinit();
            const expected = (try parent.advance(&rebuilt)).bind(after.base.selected_sha);
            try expected.verify(.{ .base = after.base, .records = records });
            try after.requireImages(&rebuilt);
            return rebuilt;
        }

        fn checkImage(saved: P.Capture, rebuilt: anytype) !void {
            if (saved.meta.row_count != rebuilt.rows or saved.columns.len != rebuilt.columns.len)
                return error.CandidateMismatch;
            if (!std.mem.eql(u8, saved.index, rebuilt.index.entries)) return error.DifferentIndexImage;
            for (saved.columns, rebuilt.columns) |column, expected| {
                if (!std.mem.eql(u8, column.bytes, expected.bytes)) return error.CandidateMismatch;
            }
        }
    };
}
