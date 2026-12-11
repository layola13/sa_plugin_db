//! A read-only view of the epoch named by one published manifest. This never
//! claims to have read the WAL tip or verified segment/index contents.
const std = @import("std");
const plugin = @import("plugin_api");
const schema = @import("schema.zig");

const Manifest = struct {
    magic: []const u8,
    version: u32,
    table_name: []const u8,
    epoch: u64,
    meta_path: []const u8,
    meta_sha256: []const u8,
    meta_bytes: u64,
};
const Segment = struct { rows: u64 };
const Metadata = struct {
    magic: []const u8,
    version: u32,
    table_name: []const u8,
    epoch: u64,
    row_count: u64,
    max_rows: u64,
    locked: bool,
    segments: []const Segment,
};

pub const View = struct { rows: u64, segments: usize, epoch: u64, locked: bool };

pub fn load(ctx: *const plugin.Context, alloc: std.mem.Allocator, table_name: []const u8) !View {
    if (!schema.isTableIdentifier(table_name)) return error.InvalidPath;
    const manifest_leaf = try std.fmt.allocPrint(alloc, "{s}.manifest", .{table_name});
    defer alloc.free(manifest_leaf);
    const manifest_bytes = try plugin.projectLeafBytes(ctx, alloc, manifest_leaf);
    defer alloc.free(manifest_bytes);
    if (manifest_bytes.len > 1024 * 1024) return error.InvalidFormat;
    const manifest = std.json.parseFromSlice(Manifest, alloc, manifest_bytes, .{}) catch |err|
        return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidFormat;
    defer manifest.deinit();
    const m = manifest.value;
    if (!std.mem.eql(u8, m.magic, "sa-db-table-manifest") or m.version != 1 or
        !std.mem.eql(u8, m.table_name, table_name) or m.meta_sha256.len != 64 or
        m.meta_bytes == 0 or m.meta_bytes > 16 * 1024 * 1024) return error.VerifyFailed;
    // A manifest is data, not authorization. Construct the only permitted
    // versioned filename from the validated logical name and the typed epoch.
    const meta_leaf = try std.fmt.allocPrint(alloc, "{s}.meta.{d}", .{ table_name, m.epoch });
    defer alloc.free(meta_leaf);
    if (!std.mem.eql(u8, m.meta_path, meta_leaf)) return error.VerifyFailed;
    const meta_bytes = try plugin.projectLeafBytes(ctx, alloc, meta_leaf);
    defer alloc.free(meta_bytes);
    if (meta_bytes.len != m.meta_bytes) return error.VerifyFailed;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(meta_bytes, &digest, .{});
    const text = std.fmt.bytesToHex(digest, .lower);
    if (!std.mem.eql(u8, &text, m.meta_sha256)) return error.VerifyFailed;

    const meta = std.json.parseFromSlice(Metadata, alloc, meta_bytes, .{ .ignore_unknown_fields = true }) catch |err|
        return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidFormat;
    defer meta.deinit();
    const v = meta.value;
    if (!std.mem.eql(u8, v.magic, "sa-db-table-meta") or v.version != 1 or
        !std.mem.eql(u8, v.table_name, table_name) or v.epoch != m.epoch or v.row_count > v.max_rows) return error.VerifyFailed;
    var total: u64 = 0;
    for (v.segments) |seg| total = std.math.add(u64, total, seg.rows) catch return error.VerifyFailed;
    if (total != v.row_count) return error.VerifyFailed;
    return .{ .rows = total, .segments = v.segments.len, .epoch = v.epoch, .locked = v.locked };
}
