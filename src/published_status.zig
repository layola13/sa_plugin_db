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
const File = struct { path: []const u8, bytes: u64, sha256: []const u8 };
const Segment = struct { id: u64, rows: u64, files: []const File };
const Column = struct {
    stride: u32, ty: []const u8, logical_type: u32 = 0, logical_scale: i64 = 0, nullable: bool = false,
};
const Metadata = struct {
    magic: []const u8,
    version: u32,
    table_name: []const u8,
    epoch: u64,
    row_count: u64,
    max_rows: u64,
    row_bytes: u64,
    columns: []const Column,
    locked: bool,
    segments: []const Segment,
};

pub const View = struct { rows: u64, segments: usize, epoch: u64, locked: bool };

fn details(ctx: *const plugin.Context, alloc: std.mem.Allocator, table_name: []const u8) !std.json.Parsed(Metadata) {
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

    const meta = std.json.parseFromSlice(Metadata, alloc, meta_bytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err|
        return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidFormat;
    errdefer meta.deinit();
    const v = meta.value;
    if (!std.mem.eql(u8, v.magic, "sa-db-table-meta") or v.version != 1 or
        !std.mem.eql(u8, v.table_name, table_name) or v.epoch != m.epoch or v.row_count > v.max_rows) return error.VerifyFailed;
    var total: u64 = 0;
    for (v.segments) |seg| total = std.math.add(u64, total, seg.rows) catch return error.VerifyFailed;
    if (total != v.row_count) return error.VerifyFailed;
    return meta;
}

pub fn load(ctx: *const plugin.Context, alloc: std.mem.Allocator, table_name: []const u8) !View {
    const m = try details(ctx, alloc, table_name);
    defer m.deinit();
    return .{ .rows = m.value.row_count, .segments = m.value.segments.len, .epoch = m.value.epoch, .locked = m.value.locked };
}

pub const Row = struct { epoch: u64, bytes: []u8 };

fn supportedInteger(c: Column) bool {
    if (c.nullable or c.logical_type != 0 or c.logical_scale != 0) return false;
    const types = [_][]const u8{ "u8", "i8", "u16", "i16", "u32", "i32", "u64", "i64" };
    const widths = [_]u32{ 1, 1, 2, 2, 4, 4, 8, 8 };
    for (types, widths) |t, w| if (std.mem.eql(u8, c.ty, t)) return c.stride == w;
    return false;
}

/// Only the engine's generated column name for this exact table, segment and
/// column, optionally its canonical earlier rewrite epoch. A metadata string
/// is not a grant and cannot name a different column even in the same table.
fn columnName(allocator: std.mem.Allocator, table_name: []const u8, seg: u64, col: usize, epoch: u64, stored: []const u8) ![]u8 {
    const base = try std.fmt.allocPrint(allocator, "{s}.col{d}.{d}.dat", .{ table_name, col, seg });
    if (std.mem.eql(u8, base, stored)) return base;
    defer allocator.free(base);
    if (!std.mem.startsWith(u8, stored, base)) return error.VerifyFailed;
    const suffix = stored[base.len..];
    if (suffix.len < 3 or !std.mem.eql(u8, suffix[0..2], ".e")) return error.VerifyFailed;
    const n = std.fmt.parseUnsigned(u64, suffix[2..], 10) catch return error.VerifyFailed;
    if (n > epoch) return error.VerifyFailed;
    const version = try std.fmt.allocPrint(allocator, "{s}.e{d}", .{ base, n });
    errdefer allocator.free(version);
    if (!std.mem.eql(u8, version, stored)) return error.VerifyFailed;
    return version;
}

/// Return a fixed-width integer row from the selected published generation.
/// Each selected segment column requires its own host-granted pinned object.
pub fn readRow(ctx: *const plugin.Context, alloc: std.mem.Allocator, table_name: []const u8, row: u64) !Row {
    const meta = try details(ctx, alloc, table_name);
    defer meta.deinit();
    const m = meta.value;
    if (row >= m.row_count) return error.RowNotCheckpointed;
    if (m.columns.len == 0 or m.columns.len > 64 or m.row_bytes == 0 or m.row_bytes > 512)
        return error.UnsupportedPublishedRow;
    var prior: u64 = 0;
    const segment = for (m.segments) |segment| {
        if (row - prior < segment.rows) break segment;
        prior += segment.rows; // details() verified the complete sum without overflow.
    } else return error.VerifyFailed;
    if (segment.files.len != m.columns.len) return error.VerifyFailed;
    const names = try alloc.alloc([]u8, m.columns.len);
    var count: usize = 0;
    defer {
        for (names[0..count]) |name| alloc.free(name);
        alloc.free(names);
    }
    var width: u64 = 0;
    var aggregate: u64 = 0;
    for (m.columns, segment.files, 0..) |col, file, i| {
        if (!supportedInteger(col)) return error.UnsupportedPublishedRow;
        width += col.stride;
        const expected = std.math.mul(u64, segment.rows, col.stride) catch return error.VerifyFailed;
        if (file.bytes != expected or file.sha256.len != 64) return error.VerifyFailed;
        if (file.bytes > 16 * 1024 * 1024) return error.UnsupportedPublishedRow;
        aggregate += file.bytes;
        if (aggregate > 64 * 1024 * 1024) return error.UnsupportedPublishedRow;
        names[i] = try columnName(alloc, table_name, segment.id, i, m.epoch, file.path);
        count += 1;
    }
    if (width != m.row_bytes) return error.VerifyFailed;
    const out = try alloc.alloc(u8, @intCast(width));
    errdefer alloc.free(out);
    var dest: usize = 0;
    for (m.columns, segment.files, names) |col, file, name| {
        const data = try plugin.projectLeafBytes(ctx, alloc, name);
        defer alloc.free(data);
        if (data.len != file.bytes) return error.VerifyFailed;
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
        const hex = std.fmt.bytesToHex(digest, .lower);
        if (!std.mem.eql(u8, &hex, file.sha256)) return error.VerifyFailed;
        const off: usize = @intCast((row - prior) * col.stride);
        @memcpy(out[dest..][0..col.stride], data[off..][0..col.stride]);
        dest += col.stride;
    }
    return .{ .epoch = m.epoch, .bytes = out };
}
