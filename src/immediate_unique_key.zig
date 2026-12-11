//! Read-only immediate UNIQUE witness on an already-owned Linux transaction.
const std = @import("std");
const Packed = @import("bound_tx_row.zig").Packed;

/// This optional immediate UNIQUE witness is specifically for an append-only
/// source with a locked Linux disk directory. No ambient path or index lookup
/// is used. A final commit still runs the engine's independent constraint.
pub fn uniqueNow(tx: *@import("table.zig").WriteTransaction, key_name: []const u8, row: Packed) !void {
    if (comptime @import("builtin").os.tag != .linux) return error.UnsupportedInsert;
    const v = tx.meta;
    const dir = tx.write_lock.receipt_dir orelse return error.UnsupportedInsert;
    if (tx.write_lock.file == null or v.indexes.len != 1 or v.row_count > 65536 or v.segments.len > 4096 or
        tx.buffers.len != 0 or tx.deleted_rows.len != 0 or tx.full_index_rebuild_required or tx.metadata_dirty) return error.UnsupportedInsert;
    const ix = v.indexes[0];
    if (!ix.unique or !std.mem.eql(u8, ix.kind, "u64") or ix.column_index2 != null or ix.store_name != null or ix.column_index >= v.columns.len)
        return error.UnsupportedInsert;
    const cidx: usize = @intCast(ix.column_index);
    const col = v.columns[cidx];
    if (!std.ascii.eqlIgnoreCase(col.name, key_name) or !std.mem.eql(u8, col.ty, "u64") or col.stride != 8) return error.UnsupportedInsert;
    var offset: usize = 0;
    for (v.columns[0..cidx]) |c| offset += c.stride;
    if (row.len < 8 or offset > row.len - 8) return error.VerifyFailed;
    const key = std.mem.readInt(u64, row.bytes[offset..][0..8], .little);
    if (tx.base_row_count > v.row_count or tx.pending_append_row_count != v.row_count - tx.base_row_count) return error.VerifyFailed;
    var base_rows: u64 = 0;
    var hits: usize = 0;
    var seen = std.AutoHashMap(u64, void).init(tx.allocator);
    defer seen.deinit();
    for (v.segments) |seg| {
        if (seg.files.len != v.columns.len or seg.rows > tx.base_row_count - base_rows) return error.VerifyFailed;
        // Segment identity and generated leaf must occur once in this view.
        if ((try seen.getOrPut(seg.id)).found_existing) return error.VerifyFailed;
        base_rows += seg.rows;
        const f = seg.files[cidx];
        hits += try @import("pinned_wal.zig").countKeyColumn(tx.allocator, dir.fd(), tx.table_name, cidx, seg.id, v.epoch, f.path, seg.rows, f.bytes, f.sha256, key);
    }
    if (base_rows != tx.base_row_count) return error.VerifyFailed;
    if (tx.pending_append_buffers.len != 0) {
        if (tx.pending_append_buffers.len != v.columns.len) return error.VerifyFailed;
        const off = tx.pending_append_buffers[cidx].items;
        if (off.len != tx.pending_append_row_count * 8) return error.VerifyFailed;
        for (0..@intCast(tx.pending_append_row_count)) |i| if (std.mem.readInt(u64, off[i * 8 ..][0..8], .little) == key) {
            hits += 1;
        };
    } else if (tx.pending_append_row_count != 0) return error.VerifyFailed;
    if (hits > 1) return error.VerifyFailed;
    if (hits == 1) return error.ConstraintViolation;
}
