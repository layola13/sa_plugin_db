const std = @import("std");
const pinned = @import("pinned");
const linux = @import("builtin").os.tag == .linux;

fn record(out: []u8, p: []const u8) usize {
    std.mem.writeInt(u32, out[0..4], @intCast(p.len), .little);
    @memcpy(out[4..][0..p.len], p);
    std.mem.writeInt(u64, out[4 + p.len ..][0..8], std.hash.crc.@"CRC-64/XZ".hash(p), .little);
    return p.len + 12;
}
// One genuinely framed, ordinary Orders_2026 integer insertion and commit.
fn order(id: u64, cents: i64) [96]u8 {
    const tx: u64 = 901;
    var raw: [96]u8 = undefined;
    var ctrl: [17]u8 = undefined;
    var row: [26]u8 = undefined;
    ctrl[0] = 1;
    std.mem.writeInt(u64, ctrl[1..9], tx, .little);
    std.mem.writeInt(u64, ctrl[9..17], 1, .little);
    var n = record(&raw, &ctrl);
    row[0] = 2;
    row[1] = 1;
    std.mem.writeInt(u64, row[2..10], 0, .little);
    std.mem.writeInt(u64, row[10..18], id, .little);
    std.mem.writeInt(i64, row[18..26], cents, .little);
    n += record(raw[n..], &row);
    ctrl[0] = 5;
    std.mem.writeInt(u64, ctrl[9..17], 2, .little);
    n += record(raw[n..], &ctrl);
    std.debug.assert(n == raw.len);
    return raw;
}
test "owned native BEGIN WAL reader uses the held directory, exact size and positional bytes" {
    if (!linux) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "first", .default_dir);
    try tmp.dir.createDir(io, "second", .default_dir);
    var first = try tmp.dir.openDir(io, "first", .{ .iterate = true });
    defer first.close(io);
    var second = try tmp.dir.openDir(io, "second", .{ .iterate = true });
    defer second.close(io);
    const table = "Orders_2026";
    try std.testing.expect((try pinned.openOverlayWal(first.handle, table)) == null);
    const x = order(62401, -495);
    const y = order(62401, 245);
    try pinned.append(first.handle, table, &x);
    try pinned.append(second.handle, table, &y);
    const one = (try pinned.openOverlayWal(first.handle, table)).?;
    defer one.close();
    const two = (try pinned.openOverlayWal(second.handle, table)).?;
    defer two.close();
    try std.testing.expectEqual(@as(u64, x.len), one.size);
    try std.testing.expect(one.isCurrent(first.handle, table) and two.isCurrent(second.handle, table));
    const a1 = try one.smallBytes(a, first.handle, table, 1024);
    defer a.free(a1);
    const b = try two.smallBytes(a, second.handle, table, 1024);
    defer a.free(b);
    const a2 = try one.smallBytes(a, first.handle, table, 1024);
    defer a.free(a2);
    try std.testing.expectEqualSlices(u8, &x, a1);
    try std.testing.expectEqualSlices(u8, &y, b);
    try std.testing.expectEqualSlices(u8, a1, a2);
    try std.testing.expectError(error.StorageUnavailable, one.smallBytes(a, first.handle, table, x.len));
}
