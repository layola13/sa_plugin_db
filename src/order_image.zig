//! Reconstruct native metadata over one bounded, immutable in-memory image.
//! Borrow the physical column and unique-index bytes through the capture.
//! The source must authenticate the entire image before using this helper;
//! these generated segment hashes are not authentication of disk contents.
const std = @import("std");
const db = @import("table.zig");
const Allocator = std.mem.Allocator;
const Digest = [32]u8;
const Sha256 = std.crypto.hash.sha2.Sha256;
fn hash(bytes: []const u8) Digest {
    var sha: Digest = undefined;
    Sha256.hash(bytes, &sha, .{});
    return sha;
}
fn hex(a: Allocator, bytes: []const u8) ![]const u8 {
    return a.dupe(u8, &std.fmt.bytesToHex(hash(bytes), .lower));
}

pub fn ForOrder(comptime P: type, comptime init: type, comptime header: []const u8, comptime detail: []const u8) type {
    return struct {
        pub fn capture(a: Allocator, comptime pair: bool, base: P.Base, columns: []const db.RawColumnBytes, index: []const u8) !P.Capture {
            const name = if (pair) "OrderLines_2026" else "Orders_2026";
            const version = if (pair) base.details else base.orders;
            const meta = try a.create(db.TableMeta);
            meta.* = try init.compile(a, name, name ++ ".sadb-schema", if (pair) detail else header);
            meta.epoch = version.epoch;
            meta.row_count = version.rows;
            const files = try a.alloc(db.FileMeta, columns.len);
            for (files, columns) |*file, col| {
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
            return .{ .database_sha = base.database_sha, .selected_sha = base.selected_sha, .meta = meta, .columns = columns, .index = index };
        }
    };
}
