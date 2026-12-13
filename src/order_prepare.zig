//! Internal, pure order preparation. A trusted owner supplies an already
//! captured immutable base, including the result of checking a request number.
//! No loader, clock, lock, publication or receipt. The plan allocates nothing;
//! the optional candidate owns complete copies in a caller-backed arena.
const std = @import("std");
const db = @import("table.zig");
const Sha256 = std.crypto.hash.sha2.Sha256;
const Digest = [32]u8;

const Role = enum { orders, details };
const Header = struct { id: u64, total: i64 };
const Line = struct { order: u64, number: u64, cents: i64 };

fn put(comptime T: type, out: []u8, row: usize, value: T) void {
    std.mem.writeInt(T, out[row * 8 ..][0..8], value, .little);
}
fn key(bytes: []const u8, row: usize) u64 {
    return std.mem.readInt(u64, bytes[row * 8 ..][0..8], .little);
}

// table.zig passes its private scalar and pair codecs, not a second
// implementation of the on-disk index order or search rules.
pub fn ForIndex(comptime ix: type) type {
    return struct {
        pub const max_lines = 64;
        const max_base_rows = 65_536;
        pub const Part = union(enum) { order: Header, line: Line };
        pub const Version = struct { epoch: u64, rows: u64, schema_sha: Digest };
        pub const Base = struct {
            database_sha: Digest,
            selected_sha: Digest,
            generation: u64,
            orders: Version,
            details: Version,
        };
        pub const Capture = struct {
            database_sha: Digest,
            selected_sha: Digest,
            meta: *const db.TableMeta,
            columns: []const db.RawColumnBytes, // verified, flattened, in physical row order
            index: []const u8,
        };
        pub const Identity = struct { number: u64, content_sha: Digest };
        // Bind the request lookup to the same selected owner, generation
        // and request number as the input captures. This is supplied evidence,
        // not a receipt lookup or an authorization decision.
        // Supplied historical evidence, not synthesized from the latest
        // selection. Its owner must establish membership in retained history.
        pub const Receipt = struct {
            database_sha: Digest,
            generation: u64,
            selected_sha: Digest,
            decision_sha: Digest,
            request: Identity,
            order_id: u64,
            headers: u64,
            lines: u64,
        };
        // A complete selected record proves content, not a durable result.
        // This no-I/O layer cannot mint a confirmation or a replayable ACK.
        pub const Chosen = struct { record: Receipt };
        pub const Retry = union(enum) { chosen: Chosen, reprepare, candidate_current };
        pub const Prior = union(enum) {
            unverified,
            unavailable,
            uncertain,
            checked_absent,
            known: Identity,
            chosen: Chosen,
        };
        pub const Check = struct {
            parent: Base,
            number: u64,
            prior: Prior,

            fn history(self: Check, request: Identity) !?Chosen {
                if (self.number != request.number) return error.DifferentRequest;
                const old = switch (self.prior) {
                    .unverified => return error.UnverifiedReceipt,
                    .unavailable => return error.ReceiptUnavailable,
                    .uncertain => return error.ReceiptUncertain,
                    .checked_absent => return null,
                    .known => |identity| identity,
                    .chosen => |picked| blk: {
                        const receipt = picked.record;
                        if (!std.meta.eql(receipt.database_sha, self.parent.database_sha)) return error.DifferentDatabase;
                        if (receipt.generation == 0 or receipt.generation > self.parent.generation or
                            (receipt.generation == self.parent.generation and !std.meta.eql(receipt.selected_sha, self.parent.selected_sha)))
                            return error.UnverifiedReceipt;
                        break :blk receipt.request;
                    },
                };
                if (old.number != request.number) return error.DifferentRequest;
                if (!std.meta.eql(old.content_sha, request.content_sha)) return error.RequestConflict;
                // An identity alone prevents a duplicate, but cannot be
                // returned in place of an authoritative full receipt.
                return if (self.prior == .chosen) self.prior.chosen else error.IncompleteReceipt;
            }

            fn confirm(self: Check, request: Identity) !void {
                const prior = self.history(request) catch |err| switch (err) {
                    error.IncompleteReceipt => return error.MatchingRequest,
                    else => return err,
                };
                if (prior != null) return error.MatchingRequest;
            }
        };
        pub const Plan = struct {
            base: Base,
            request: Identity,
            line_count: usize,
            order_columns: [2][8]u8,
            detail_columns: [3][max_lines * 8]u8,
            order_index: [ix.single_width]u8,
            detail_index: [max_lines * ix.pair_width]u8,

            // The plan owns all bytes. Views borrow it, never the input.
            pub fn orderColumns(self: *const Plan) [2]db.RawColumnBytes {
                return .{ .{ .bytes = &self.order_columns[0] }, .{ .bytes = &self.order_columns[1] } };
            }
            pub fn detailColumns(self: *const Plan) [3]db.RawColumnBytes {
                var cols: [3]db.RawColumnBytes = undefined;
                for (&cols, 0..) |*col, i| col.* = .{ .bytes = self.detail_columns[i][0 .. self.line_count * 8] };
                return cols;
            }
            pub fn detailIndex(self: *const Plan) []const u8 {
                return self.detail_index[0 .. self.line_count * ix.pair_width];
            }
        };

        // A bounded first adapter. The owner still verifies the metadata,
        // segment contents and root authorization before lending the views.
        fn check(comptime role: Role, base: Base, input: Capture) !db.ReadIndexSnapshot {
            const pair = role == .details;
            const version = if (pair) base.details else base.orders;
            const name = if (pair) "OrderLines_2026" else "Orders_2026";
            const names: []const []const u8 = if (pair) &.{ "ORDERID", "LINE", "CENTS" } else &.{ "ID", "TOTAL" };
            const meta = input.meta;
            if (!std.meta.eql(base.database_sha, input.database_sha) or
                !std.meta.eql(base.selected_sha, input.selected_sha) or meta.epoch != version.epoch or
                meta.row_count != version.rows) return error.DifferentBase;
            if (meta.locked) return error.Locked;
            if (!std.mem.eql(u8, meta.magic, "sa-db-table-meta") or meta.version != 1 or
                !std.mem.eql(u8, meta.table_name, name) or
                !std.mem.eql(u8, meta.schema_hash, &std.fmt.bytesToHex(version.schema_sha, .lower)) or
                meta.columns.len != names.len or meta.row_bytes != names.len * 8 or
                meta.indexes.len != 1 or meta.dicts.len != 0 or meta.blobs.len != 0 or
                meta.row_count > meta.max_rows or meta.row_count > max_base_rows) return error.UnsupportedShape;
            if (input.columns.len != names.len) return error.UnsupportedShape;
            for (meta.columns, input.columns, names, 0..) |col, raw, expected, i| {
                const ty = if (i + 1 == names.len) "i64" else "u64";
                if (!std.mem.eql(u8, col.name, expected) or !std.mem.eql(u8, col.ty, ty) or
                    col.stride != 8 or col.logical_type != 0 or col.logical_scale != 0 or col.nullable or
                    raw.bytes.len != meta.row_count * 8) return error.UnsupportedShape;
            }
            var used: usize = 0;
            for (meta.segments) |segment| {
                if (segment.files.len != input.columns.len or segment.rows == 0 or
                    segment.rows > meta.row_count - used) return error.VerifyFailed;
                const nrows: usize = @intCast(segment.rows);
                for (segment.files, input.columns) |file, col| {
                    const bytes = col.bytes[used * 8 .. (used + nrows) * 8];
                    if (file.bytes != bytes.len or file.sha256.len != 64) return error.VerifyFailed;
                    try ix.check_digest(file.sha256, bytes);
                    try db.validateFileBlockHashes(file, bytes);
                }
                used += nrows;
            }
            if (used != meta.row_count) return error.VerifyFailed;
            const idx = meta.indexes[0];
            if (idx.store_name != null or !(if (pair) ix.has_pair(meta.*, 0, 1) else ix.has_single(meta.*, 0)))
                return error.UnsupportedShape;
            if (idx.bytes != input.index.len or idx.bytes != version.rows * (if (pair) ix.pair_width else ix.single_width))
                return error.VerifyFailed;
            if (idx.sha256.len != 64) return error.VerifyFailed;
            try ix.check_digest(idx.sha256, input.index);
            try ix.check_blocks(idx, input.index);
            return checkedIndex(pair, input.columns, input.index, version.rows);
        }

        // Reopening a complete pair has the same input contract as preparing
        // the next append. In particular, do not trust the final generation
        // merely because no later append reads it.
        pub fn validatePair(base: Base, orders: Capture, details: Capture) !void {
            _ = try check(.orders, base, orders);
            _ = try check(.details, base, details);
        }

        fn indexShape(comptime pair: bool, entries: []const u8) db.ReadIndexSnapshot {
            return .{
                .kind = if (pair) "u64_pair" else "u64",
                .column_index = 0,
                .column_index2 = if (pair) 1 else null,
                .unique = true,
                .entries = entries,
            };
        }

        // The selected read view uses the same native codecs as a candidate.
        // Inputs are immutable bytes from a previously checked member.
        pub fn indexedTotal(entries: []const u8, totals: []const u8, id: u64) ?i64 {
            const hit = ix.lookup_single(indexShape(false, entries), id);
            return if (hit.found) @as(i64, @bitCast(key(totals, @intCast(hit.row_index)))) else null;
        }

        pub fn indexedAmount(entries: []const u8, amounts: []const u8, id: u64, line: u64) ?i64 {
            const hit = ix.lookup_pair(indexShape(true, entries), id, line);
            return if (hit.found) @as(i64, @bitCast(key(amounts, @intCast(hit.row_index)))) else null;
        }

        fn checkedIndex(comptime pair: bool, columns: []const db.RawColumnBytes, entries: []const u8, rows: u64) !db.ReadIndexSnapshot {
            if (pair) try ix.check_pair(entries, rows, true) else try ix.check_single(entries, rows, true);
            const index = indexShape(pair, entries);
            // Sorted index shape alone does not prove row-to-key agreement.
            for (0..@as(usize, @intCast(rows))) |row| {
                const id = key(columns[0].bytes, row);
                const hit = if (pair) ix.lookup_pair(index, id, key(columns[1].bytes, row)) else ix.lookup_single(index, id);
                if (!hit.found or hit.row_index != row) return error.VerifyFailed;
            }
            return index;
        }

        pub fn prepare(observed: Check, orders: Capture, details: Capture, parts: []const Part) !Plan {
            const base = observed.parent;
            if (parts.len < 2 or parts.len > max_lines + 1) return error.OutsidePlan;
            const n = parts.len - 1;
            var head: ?Header = null;
            var lines: [max_lines]?Line = @splat(null);
            for (parts) |part| switch (part) {
                .order => |h| {
                    if (head != null) return error.ConstraintViolation;
                    head = h;
                },
                .line => |item| {
                    if (item.number == 0 or item.number > n) return error.OutsidePlan;
                    const pos: usize = @intCast(item.number - 1);
                    if (lines[pos] != null) return error.ConstraintViolation;
                    lines[pos] = item;
                },
            };
            const h = head orelse return error.OutsidePlan;
            const single = try check(.orders, base, orders);
            const pair = try check(.details, base, details);

            // Domain-tagged LE encoding: header ID, signed total, length,
            // then (line number, signed cents) ordered by business line.
            // The stable request number is separate from its content hash.
            var hash = Sha256.init(.{});
            hash.update("sa-db.order-append.v1\x00");
            var prefix: [24]u8 = undefined;
            put(u64, &prefix, 0, h.id);
            put(i64, &prefix, 1, h.total);
            put(u64, &prefix, 2, @intCast(n));
            hash.update(&prefix);
            var total: i128 = 0;
            for (lines[0..n]) |slot| {
                const l = slot orelse return error.OutsidePlan;
                if (l.order != h.id) return error.ConstraintViolation;
                total += l.cents;
                var row: [16]u8 = undefined;
                put(u64, &row, 0, l.number);
                put(i64, &row, 1, l.cents);
                hash.update(&row);
            }
            if (total != h.total) return error.ConstraintViolation;
            var sha: Digest = undefined;
            hash.final(&sha);
            const identity = Identity{ .number = observed.number, .content_sha = sha };
            try observed.confirm(identity);
            if (base.orders.rows == @min(max_base_rows, orders.meta.max_rows) or
                n > @min(max_base_rows, details.meta.max_rows) - base.details.rows)
                return error.OutsidePlan;
            const exists = ix.lookup_single(single, h.id).found;
            for (1..n + 1) |i| if (ix.lookup_pair(pair, h.id, @intCast(i)).found) return error.ConstraintViolation;
            if (exists) return error.ConstraintViolation;

            // Sorted deltas with absolute row positions, not a merged index
            // or an instruction to append bytes to an existing index file.
            var result = std.mem.zeroes(Plan);
            result.base = base;
            result.request = identity;
            result.line_count = n;
            put(u64, &result.order_columns[0], 0, h.id);
            put(i64, &result.order_columns[1], 0, h.total);
            ix.encode_single(&result.order_index, 0, .{ .key = h.id, .row = base.orders.rows });
            for (lines[0..n], 0..) |slot, i| {
                const l = slot.?;
                put(u64, &result.detail_columns[0], i, h.id);
                put(u64, &result.detail_columns[1], i, l.number);
                put(i64, &result.detail_columns[2], i, l.cents);
                ix.encode_pair(&result.detail_index, i, .{ .key1 = h.id, .key2 = l.number, .row = base.details.rows + i });
            }
            return result;
        }

        fn Image(comptime width: usize) type {
            return struct {
                rows: u64,
                columns: [width]db.RawColumnBytes,
                index: db.ReadIndexSnapshot,
            };
        }

        fn numberBytes(hash: *Sha256, v: u64) void {
            var bytes: [8]u8 = undefined;
            put(u64, &bytes, 0, v);
            hash.update(&bytes);
        }

        fn field(hash: *Sha256, bytes: []const u8) void {
            numberBytes(hash, @intCast(bytes.len));
            hash.update(bytes);
        }

        // Each domain specifies its exact column types/order and unique
        // index layout. Hash the *full* physical bytes, not just the delta,
        // and never hash struct padding, pointer values or unused capacity.
        fn imageDigest(comptime role: Role, schema_sha: Digest, image: Image(if (role == .orders) 2 else 3)) !Digest {
            const pair = role == .details;
            const idx = image.index;
            if (!idx.unique or idx.store_name != null or idx.column_index != 0 or
                idx.column_index2 != (if (pair) @as(?u64, 1) else null) or
                !std.mem.eql(u8, idx.kind, if (pair) "u64_pair" else "u64")) return error.CandidateMismatch;
            var sha = Sha256.init(.{});
            sha.update(if (pair) "sa-db.order-line-image.v1\x00" else "sa-db.order-head-image.v1\x00");
            sha.update(&schema_sha);
            numberBytes(&sha, image.rows);
            for (image.columns) |col| field(&sha, col.bytes);
            field(&sha, idx.entries);
            return sha.finalResult();
        }

        // An immutable in-memory proposal, never a commit receipt. There is
        // no path to obtain or validate an independent single-table decision.
        const Pending = struct {
            parent: Base,
            next_generation: u64,
            request: Identity,
            orders_sha: Digest,
            details_sha: Digest,
            decision_sha: Digest,

            fn bind(parent: Base, request: Identity, orders: Image(2), details: Image(3)) !Pending {
                const next = std.math.add(u64, parent.generation, 1) catch return error.NoNextGeneration;
                const heads = try imageDigest(.orders, parent.orders.schema_sha, orders);
                const lines = try imageDigest(.details, parent.details.schema_sha, details);
                var sha = Sha256.init(.{});
                sha.update("sa-db.pending-order-root.v1\x00");
                sha.update(&parent.database_sha);
                sha.update(&parent.selected_sha);
                numberBytes(&sha, parent.generation);
                for ([_]Version{ parent.orders, parent.details }) |version| {
                    numberBytes(&sha, version.epoch);
                    numberBytes(&sha, version.rows);
                    sha.update(&version.schema_sha);
                }
                numberBytes(&sha, next);
                sha.update(&heads);
                sha.update(&lines);
                numberBytes(&sha, request.number);
                sha.update(&request.content_sha);
                return .{
                    .parent = parent,
                    .next_generation = next,
                    .request = request,
                    .orders_sha = heads,
                    .details_sha = lines,
                    .decision_sha = sha.finalResult(),
                };
            }

            // Require a current, explicit observation. Compare complete
            // freshly hashed images, not pointer identities or cached tags.
            pub fn verify(self: *const Pending, current: Check, candidate: *const Candidate) !void {
                if (!std.meta.eql(self.parent, current.parent)) return error.StaleParent;
                try current.confirm(self.request);
                const pair = candidate.view;
                const fresh = try bind(pair.pending.parent, pair.pending.request, pair.orders, pair.details);
                if (!std.meta.eql(fresh, pair.pending) or !std.meta.eql(fresh, self.*)) return error.CandidateMismatch;
            }
        };

        const Pair = struct { orders: Image(2), details: Image(3), pending: Pending };
        // The one const view and its storage have the same lifetime.
        pub const Candidate = struct {
            owner: std.heap.ArenaAllocator,
            view: *const Pair,

            // Request reconciliation is separate from reuse of the pending
            // candidate. A later selected root can still retain an earlier
            // request. Never replace the original generation with its tip.
            pub fn reconcile(self: *const Candidate, current: Check) !Retry {
                const intent = &self.view.pending;
                if (!std.meta.eql(current.parent.database_sha, intent.parent.database_sha))
                    return error.DifferentDatabase;
                if (current.parent.generation < intent.parent.generation or
                    (current.parent.generation == intent.parent.generation and !std.meta.eql(current.parent, intent.parent)))
                    return error.StaleParent;
                if (try current.history(intent.request)) |picked| {
                    const receipt = picked.record;
                    const order = key(self.view.orders.columns[0].bytes, @intCast(intent.parent.orders.rows));
                    if (receipt.generation <= intent.parent.generation or receipt.order_id != order or receipt.headers != 1 or
                        receipt.lines != self.view.details.rows - intent.parent.details.rows)
                        return error.UnverifiedReceipt;
                    return .{ .chosen = picked };
                }
                // Only a *checked* absence can reach this point. Require a
                // fresh preparation on a newer parent, never auto-resubmit.
                if (current.parent.generation > intent.parent.generation) return .reprepare;
                try intent.verify(current, self);
                return .candidate_current;
            }

            pub fn deinit(self: *Candidate) void {
                self.owner.deinit();
                self.* = undefined;
            }
            pub fn orderCents(self: *const Candidate, id: u64) ?i64 {
                return indexedTotal(self.view.orders.index.entries, self.view.orders.columns[1].bytes, id);
            }
            pub fn lineCents(self: *const Candidate, id: u64, line: u64) ?i64 {
                return indexedAmount(self.view.details.index.entries, self.view.details.columns[2].bytes, id, line);
            }
        };

        fn assemble(comptime width: usize, a: std.mem.Allocator, old: Capture, delta: [width]db.RawColumnBytes, keys: []const u8, count: u64) !Image(width) {
            const pair = width == 3;
            const rows = old.meta.row_count + count; // both counts bounded by prepare
            var columns: [width]db.RawColumnBytes = undefined;
            for (old.columns, delta, &columns) |from, add, *out| {
                const bytes = try a.alloc(u8, @intCast(rows * 8));
                @memcpy(bytes[0..from.bytes.len], from.bytes);
                @memcpy(bytes[from.bytes.len..], add.bytes);
                out.* = .{ .bytes = bytes };
            }
            // Physical rows are appended. Index rows are merged by business
            // key, preserving their physical row IDs even for reverse inserts.
            const merged = if (pair)
                try ix.merge_pair(a, old.index, keys, rows, true)
            else
                try ix.merge_single(a, old.index, keys, rows, true);
            const checked = try checkedIndex(pair, &columns, merged, rows);
            return .{ .rows = rows, .columns = columns, .index = checked };
        }

        // Prepare and consume in one call: no arbitrary or stale delta can
        // be passed in independently. The caller owns one result or neither.
        pub fn materialize(allocator: std.mem.Allocator, observed: Check, orders: Capture, details: Capture, parts: []const Part) !Candidate {
            const plan = try prepare(observed, orders, details, parts);
            var owner = std.heap.ArenaAllocator.init(allocator);
            errdefer owner.deinit();
            const a = owner.allocator();
            const head = try assemble(2, a, orders, plan.orderColumns(), &plan.order_index, 1);
            const lines = try assemble(3, a, details, plan.detailColumns(), plan.detailIndex(), @intCast(plan.line_count));
            const pair = try a.create(Pair);
            pair.* = .{
                .orders = head,
                .details = lines,
                .pending = try Pending.bind(plan.base, plan.request, head, lines),
            };
            return .{ .owner = owner, .view = pair };
        }
    };
}
