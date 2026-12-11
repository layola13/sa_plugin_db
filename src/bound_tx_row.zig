//! Pure bound INSERT packing; no paths, storage access or durable receipt.
const std = @import("std");
const sql = @import("read_select.zig");

pub const Packed = struct { bytes: [64]u8 = undefined, len: usize = 0 };

pub fn pack(table_name: []const u8, columns: anytype, plan: sql.Insert, values: []const i64) !Packed {
    if (!std.ascii.eqlIgnoreCase(plan.into, table_name) or columns.len == 0 or columns.len > 8 or
        plan.len != columns.len or values.len != columns.len) return error.UnsupportedInsert;
    var result: Packed = .{};
    var used: [8]bool = @splat(false);
    for (columns) |c| {
        if (c.nullable or c.logical_type != 0 or c.logical_scale != 0 or c.stride == 0 or c.stride > result.bytes.len - result.len)
            return error.UnsupportedInsert;
        var src: ?usize = null;
        for (plan.columns[0..plan.len], 0..) |name, i| if (std.ascii.eqlIgnoreCase(name, c.name)) {
            if (src != null or used[i]) return error.UnsupportedInsert;
            src = i;
        };
        const i = src orelse return error.UnsupportedInsert;
        used[i] = true;
        inline for (.{ u8, i8, u16, i16, u32, i32, u64, i64 }) |T| {
            if (std.mem.eql(u8, c.ty, @typeName(T)) and c.stride == @sizeOf(T)) {
                const v = std.math.cast(T, values[i]) orelse return error.UnsupportedInsert;
                std.mem.writeInt(T, result.bytes[result.len..][0..@sizeOf(T)], v, .little);
                break;
            }
        } else return error.UnsupportedInsert;
        result.len += c.stride;
    }
    return result;
}

test "normal bound SQL packs signed values in schema order, with no partial row" {
    const C = struct { name: []const u8, ty: []const u8, stride: u32, logical_type: u32 = 0, logical_scale: u32 = 0, nullable: bool = false };
    const c = [_]C{ .{ .name = "ID", .ty = "u64", .stride = 8 }, .{ .name = "CENTS", .ty = "i16", .stride = 2 } };
    const p = try sql.prepareInsert("INSERT INTO Orders_2026(CENTS,ID) VALUES(?1,?2)");
    const v = try pack("Orders_2026", &c, p, &.{ -495, 62401 });
    try std.testing.expectEqual(@as(usize, 10), v.len);
    try std.testing.expectEqual(@as(u64, 62401), std.mem.readInt(u64, v.bytes[0..8], .little));
    try std.testing.expectEqual(@as(i16, -495), std.mem.readInt(i16, v.bytes[8..10], .little));
    try std.testing.expectError(error.UnsupportedInsert, pack("Orders_2026", &c, p, &.{ 40000, 62401 }));
    try std.testing.expectError(error.UnsupportedInsert, pack("Orders_2026", &c, p, &.{ -495, -1 }));
    try std.testing.expectError(error.UnsupportedInsert, pack("Another", &c, p, &.{ 10, 50 }));
}
