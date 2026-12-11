const std = @import("std");
const pinned = @import("pinned");
const builtin = @import("builtin");

fn bytesOf(a: std.mem.Allocator, dir: std.Io.Dir, k: pinned.CatalogKind) ![]u8 {
    const h = (try pinned.openCatalog(dir.handle, "Orders_2026", k)) orelse return error.MissingOwnedObject;
    defer h.close();
    return h.read(a, dir.handle);
}
test "owned native BEGIN catalog objects retain their canonical epoch and original directory across a normal relocation" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "red", .default_dir);
    try tmp.dir.createDir(io, "blue", .default_dir);
    var red = try tmp.dir.openDir(io, "red", .{ .iterate = true });
    defer red.close(io);
    var blue = try tmp.dir.openDir(io, "blue", .{ .iterate = true });
    defer blue.close(io);
    const schema = "#def MAX_ROWS = 32\n#def COL_ID_STRIDE = 8 // u64\n";
    const m1 = "{\"magic\":\"sa-db-table-manifest\",\"version\":1,\"table_name\":\"Orders_2026\",\"epoch\":1,\"meta_path\":\"Orders_2026.meta.1\"}";
    const m2 = "{\"magic\":\"sa-db-table-manifest\",\"version\":1,\"table_name\":\"Orders_2026\",\"epoch\":2,\"meta_path\":\"Orders_2026.meta.2\"}";
    const v1 = "{\"table_name\":\"Orders_2026\",\"epoch\":1}";
    const v2 = "{\"table_name\":\"Orders_2026\",\"epoch\":2}";
    // File binding only in this direct module test; actual full on-disk format
    // and publisher digests are exercised separately by the installed engine.
    try red.writeFile(io, .{ .sub_path = "Orders_2026.manifest", .data = m1 });
    try blue.writeFile(io, .{ .sub_path = "Orders_2026.manifest", .data = m2 });
    try red.writeFile(io, .{ .sub_path = "Orders_2026.meta.1", .data = v1 });
    try blue.writeFile(io, .{ .sub_path = "Orders_2026.meta.2", .data = v2 });
    try red.writeFile(io, .{ .sub_path = "Orders_2026.sadb-schema", .data = schema });
    try std.testing.expect(try pinned.hasCatalogHistory(io, red.handle, "Orders_2026"));
    try std.testing.expect(try pinned.hasCatalogHistory(io, blue.handle, "Orders_2026"));
    try red.writeFile(io, .{ .sub_path = "New_orders.sadb-schema", .data = schema });
    try std.testing.expect(!(try pinned.hasCatalogHistory(io, red.handle, "New_orders")));
    const held = (try pinned.openCatalog(red.handle, "Orders_2026", .manifest)).?;
    defer held.close();
    try tmp.dir.rename("red", tmp.dir, "archived", io);
    const old = try held.read(a, red.handle);
    defer a.free(old);
    const other = try bytesOf(a, blue, .manifest);
    defer a.free(other);
    try std.testing.expectEqualSlices(u8, m1, old);
    try std.testing.expectEqualSlices(u8, m2, other);
    const rv = try bytesOf(a, red, .{ .meta_epoch = 1 });
    defer a.free(rv);
    const bv = try bytesOf(a, blue, .{ .meta_epoch = 2 });
    defer a.free(bv);
    try std.testing.expectEqualSlices(u8, v1, rv);
    try std.testing.expectEqualSlices(u8, v2, bv);
    const actual = try bytesOf(a, red, .schema_source);
    defer a.free(actual);
    try std.testing.expectEqualSlices(u8, schema, actual);
    try std.testing.expect((try pinned.openCatalog(blue.handle, "Orders_2026", .schema_source)) == null);
    try std.testing.expect((try pinned.openCatalog(red.handle, "Orders_2026", .{ .meta_epoch = 2 })) == null);
}
