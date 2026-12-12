//! Internal, pure order preparation. A trusted owner supplies an already
//! captured immutable base, including the result of checking a request number.
//! This module has no loader, clock, allocation, lock, publication or receipt.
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
            selected_sha: Digest,
            generation: u64,
            orders: Version,
            details: Version,
        };
        pub const Capture = struct {
            selected_sha: Digest,
            meta: *const db.TableMeta,
            columns: []const db.RawColumnBytes, // verified, flattened, in physical row order
            index: []const u8,
        };
        pub const Identity = struct { number: u64, content_sha: Digest };
        // Selecting a matching request is the owner's job; missing or
        // uncertain evidence is never implicitly interpreted as absence.
        pub const Prior = union(enum) { checked_absent, known: Identity };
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
            if (!std.meta.eql(base.selected_sha, input.selected_sha) or meta.epoch != version.epoch or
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
            if (pair) try ix.check_pair(input.index, version.rows, true) else try ix.check_single(input.index, version.rows, true);
            const index: db.ReadIndexSnapshot = .{
                .kind = idx.kind,
                .column_index = idx.column_index,
                .column_index2 = idx.column_index2,
                .unique = true,
                .entries = input.index,
            };
            // Sorted index shape alone does not prove row-to-key agreement.
            for (0..@as(usize, @intCast(version.rows))) |row| {
                const id = key(input.columns[0].bytes, row);
                const hit = if (pair) ix.lookup_pair(index, id, key(input.columns[1].bytes, row)) else ix.lookup_single(index, id);
                if (!hit.found or hit.row_index != row) return error.VerifyFailed;
            }
            return index;
        }

        pub fn prepare(base: Base, orders: Capture, details: Capture, number: u64, prior: Prior, parts: []const Part) !Plan {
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
            switch (prior) {
                .known => |old| {
                    if (old.number != number) return error.DifferentRequest;
                    if (!std.meta.eql(old.content_sha, sha)) return error.RequestConflict;
                    return error.MatchingRequest;
                },
                .checked_absent => {},
            }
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
            result.request = .{ .number = number, .content_sha = sha };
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
    };
}
