//! Owned, normally opened Linux directories. No external paths or SDK.
const std = @import("std");
const t = std.testing;
const volume = @import("order_volume.zig");
const enabled = volume.Options{ .mode = .linux_order_v1 };

fn count(dir: std.Io.Dir) !usize {
    var it = dir.iterate();
    var n: usize = 0;
    while (try it.next(t.io)) |_| n += 1;
    return n;
}

pub fn initialize(comptime P: type, comptime init: type) !void {
    if (comptime @import("builtin").os.tag != .linux) return;
    const Store = volume.ForOrder(P, init);
    var scratch = t.tmpDir(.{ .iterate = true });
    defer scratch.cleanup();
    const a = t.allocator;
    try t.expectError(error.Disabled, Store.create(t.io, a, scratch.dir, .{}, 8));
    try t.expectError(error.InvalidCapacity, Store.create(t.io, a, scratch.dir, enabled, 0));
    try t.expectEqual(0, try count(scratch.dir));
    try scratch.dir.createDir(t.io, "owned", .default_dir);
    try t.expectError(error.NewRootRequired, Store.create(t.io, a, scratch.dir, enabled, 8));
    try t.expectEqual(1, try count(scratch.dir));

    const proof = blk: {
        const root = try scratch.dir.openDir(t.io, "owned", .{ .iterate = true });
        defer root.close(t.io);
        const created = try Store.create(t.io, a, root, enabled, 8);
        try t.expectEqual(2, try count(root));
        try t.expectError(error.NewRootRequired, Store.create(t.io, a, root, enabled, 8));
        break :blk created;
    };
    for (0..2) |_| {
        const root = try scratch.dir.openDir(t.io, "owned", .{ .iterate = true });
        defer root.close(t.io);
        const head = try root.readFileAlloc(t.io, "sa-order-v1.head", a, .limited(81));
        defer a.free(head);
        const packet = try root.readFileAlloc(t.io, "sa-order-v1.0.packet", a, .limited(257));
        defer a.free(packet);
        try t.expect(head.len == 80 and packet.len == 256);
        try t.expectEqualStrings("SAORDH01", head[0..8]);
        try t.expectEqualStrings("SAORDP01", packet[0..8]);
        try t.expectEqual(proof.database(), head[8..40].*);
        try t.expectEqual(proof.database(), packet[8..40].*);
        try t.expectEqual(8, std.mem.readInt(u64, packet[240..248], .little));
        try t.expect(std.mem.allEqual(u8, packet[136..240], 0));
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(packet, &digest, .{});
        try t.expectEqual(digest, head[48..80].*);
        try t.expectError(error.Disabled, Store.observe(t.io, a, root, .{}, proof.database()));
        var held = try Store.observe(t.io, a, root, enabled, proof.database());
        defer held.deinit();
        const view = held.read();
        try t.expectEqual(0, view.base.generation);
        try t.expectEqual(digest, view.base.selected_sha);
        try t.expectEqual(0, view.receipts.len);
        try t.expect(view.orders.columns.len == 2 and view.details.columns.len == 3);
        try t.expect(view.orderCents(305) == null and view.lineCents(305, 1) == null);
        try t.expectEqual(2, try count(root));
    }
}
