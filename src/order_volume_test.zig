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

fn fingerprint(dir: std.Io.Dir, name: []const u8) ![32]u8 {
    const bytes = try dir.readFileAlloc(t.io, name, t.allocator, .limited(11000));
    defer t.allocator.free(bytes);
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &hash, .{});
    return hash;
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

// A retained boundary belongs to this trusted owner only. Readers retain
// their original two images after the directory and writer close.
pub fn append(comptime P: type, comptime init: type) !void {
    if (comptime @import("builtin").os.tag != .linux) return;
    const Store = volume.ForOrder(P, init);
    const a = t.allocator;
    const first = [_]P.Part{
        .{ .line = .{ .order = 93017, .number = 2, .cents = -80 } },
        .{ .order = .{ .id = 93017, .total = 420 } },
        .{ .line = .{ .order = 93017, .number = 1, .cents = 500 } },
    };
    const second = [_]P.Part{
        .{ .order = .{ .id = 12, .total = -137 } },
        .{ .line = .{ .order = 12, .number = 1, .cents = -137 } },
    };
    const other = [_]P.Part{
        .{ .order = .{ .id = 25, .total = 0 } },
        .{ .line = .{ .order = 25, .number = 1, .cents = 0 } },
    };
    var scratch = t.tmpDir(.{ .iterate = true });
    defer scratch.cleanup();
    const seed = try Store.create(t.io, a, scratch.dir, enabled, 2);
    const id = seed.database();
    try t.expectError(error.Disabled, Store.inspect(t.io, a, scratch.dir, .{}, id, seed, 1207));
    try t.expect(try Store.inspect(t.io, a, scratch.dir, enabled, id, seed, 1207) == .absent_at_boundary);
    try t.expect(try Store.inspect(t.io, a, scratch.dir, enabled, id, null, 1207) == .unknown);
    var empty = try Store.observe(t.io, a, scratch.dir, enabled, id);
    defer empty.deinit();
    try t.expect(try Store.submit(t.io, a, scratch.dir, enabled, null, 1207, &first) == .unconfirmed);
    try t.expectError(error.Disabled, Store.submit(t.io, a, scratch.dir, .{}, seed, 1207, &first));
    try t.expectEqual(2, try count(scratch.dir));
    {
        var independent = t.tmpDir(.{ .iterate = true });
        defer independent.cleanup();
        const separate = try Store.create(t.io, a, independent.dir, enabled, 2);
        try t.expectError(error.DifferentDatabase, Store.submit(t.io, a, independent.dir, enabled, seed, 1207, &first));
        try t.expectError(error.DifferentDatabase, Store.observe(t.io, a, scratch.dir, enabled, separate.database()));
        try t.expectError(error.DifferentDatabase, Store.inspect(t.io, a, independent.dir, enabled, separate.database(), seed, 1207));
        try t.expectEqual(2, try count(independent.dir));
    }
    {
        // Same existing owner legitimately holds a separate writer lease.
        const lease = try scratch.dir.openDir(t.io, ".", .{ .iterate = true });
        defer lease.close(t.io);
        const lock: std.Io.File = .{ .handle = lease.handle, .flags = .{ .nonblocking = false } };
        try t.expect(try lock.tryLock(t.io, .exclusive));
        try t.expectError(error.Busy, Store.submit(t.io, a, scratch.dir, enabled, seed, 1207, &first));
        try t.expectError(error.Busy, Store.observe(t.io, a, scratch.dir, enabled, id));
        try t.expectError(error.Busy, Store.inspect(t.io, a, scratch.dir, enabled, id, seed, 1207));
        try t.expectEqual(2, try count(scratch.dir));
    }
    const one = (try Store.submit(t.io, a, scratch.dir, enabled, seed, 1207, &first)).published;
    try t.expectEqual(1, one.chosen.record.generation);
    try t.expectEqual(93017, one.chosen.record.order_id);
    try t.expectEqual(2, one.chosen.record.lines);
    var held = try Store.observe(t.io, a, scratch.dir, enabled, id);
    defer held.deinit();
    try t.expectEqualDeep(one.chosen, held.read().chosen(1207).?);
    try t.expect(try Store.submit(t.io, a, scratch.dir, enabled, seed, 47, &second) == .unconfirmed);
    try t.expectEqual(3, try count(scratch.dir));

    const two = blk: {
        const dir = try scratch.dir.openDir(t.io, ".", .{ .iterate = true });
        defer dir.close(t.io);
        break :blk (try Store.submit(t.io, a, dir, enabled, one.boundary, 47, &second)).published;
    };
    try t.expectEqual(2, two.chosen.record.generation);
    try t.expectEqual(12, two.chosen.record.order_id);
    try t.expectEqual(1, two.chosen.record.lines);
    try t.expectEqual(4, try count(scratch.dir));
    const names = [_][]const u8{ "sa-order-v1.head", "sa-order-v1.0.packet", "sa-order-v1.1.packet", "sa-order-v1.2.packet" };
    var before: [names.len]std.Io.File.Stat = undefined;
    var digests: [names.len][32]u8 = undefined;
    const directory = try scratch.dir.statFile(t.io, ".", .{});
    for (names, &before, &digests) |name, *stat, *hash| {
        stat.* = try scratch.dir.statFile(t.io, name, .{});
        hash.* = try fingerprint(scratch.dir, name);
    }

    for (0..2) |_| {
        const dir = try scratch.dir.openDir(t.io, ".", .{ .iterate = true });
        defer dir.close(t.io);
        var now = try Store.observe(t.io, a, dir, enabled, id);
        defer now.deinit();
        const view = now.read();
        try t.expectEqual(2, view.base.generation);
        try t.expectEqual(2, view.base.orders.rows);
        try t.expectEqual(3, view.base.details.rows);
        try t.expect(view.orderCents(93017) == 420 and view.lineCents(93017, 1) == 500 and view.lineCents(93017, 2) == -80);
        try t.expect(view.orderCents(12) == -137 and view.lineCents(12, 1) == -137 and view.lineCents(12, 2) == null);
        try t.expect(view.orderCents(25) == null and view.lineCents(25, 1) == null and view.chosen(99071) == null);
        try t.expectEqualDeep(one.chosen, view.chosen(1207).?);
        try t.expectEqualDeep(two.chosen, view.chosen(47).?);
        // Same current book, three independent evidence levels. Even
        // the historical result is the actual immutable original record.
        const old = try Store.inspect(t.io, a, dir, enabled, id, one.boundary, 1207);
        try t.expectEqualDeep(one.chosen, old.covered);
        const visible = try Store.inspect(t.io, a, dir, enabled, id, one.boundary, 47);
        try t.expectEqualDeep(two.chosen, visible.selected);
        const unproved = try Store.inspect(t.io, a, dir, enabled, id, null, 1207);
        try t.expectEqualDeep(one.chosen, unproved.selected);
        const latest = try Store.inspect(t.io, a, dir, enabled, id, two.boundary, 47);
        try t.expectEqualDeep(two.chosen, latest.covered);
        const earlier = try Store.inspect(t.io, a, dir, enabled, id, two.boundary, 1207);
        try t.expectEqualDeep(one.chosen, earlier.covered);
        try t.expect(try Store.inspect(t.io, a, dir, enabled, id, null, 99071) == .unknown);
        try t.expect(try Store.inspect(t.io, a, dir, enabled, id, one.boundary, 99071) == .unknown);
        try t.expect(try Store.inspect(t.io, a, dir, enabled, id, two.boundary, 99071) == .absent_at_boundary);
        try t.expect(try Store.submit(t.io, a, dir, enabled, one.boundary, 99071, &other) == .unconfirmed);
        try t.expect(try Store.submit(t.io, a, dir, enabled, null, 1207, &first) == .unconfirmed);
        const original = (try Store.submit(t.io, a, dir, enabled, two.boundary, 1207, &.{ first[1], first[2], first[0] })).original;
        try t.expectEqualDeep(one.chosen, original.proof.chosen);
        var split = first;
        split[0].line.cents = -100;
        split[2].line.cents = 520;
        try t.expect(try Store.submit(t.io, a, dir, enabled, two.boundary, 1207, &split) == .conflict);
        try t.expect(try Store.submit(t.io, a, dir, enabled, two.boundary, 99071, &other) == .full);
        try t.expectEqual(4, try count(dir));
        const current = try dir.statFile(t.io, ".", .{});
        try t.expectEqual(directory.inode, current.inode);
        try t.expectEqual(directory.mtime, current.mtime);
        for (names, before, digests) |name, was, hash| {
            try t.expectEqual(hash, try fingerprint(dir, name));
            const after = try dir.statFile(t.io, name, .{});
            try t.expectEqual(was.inode, after.inode);
            try t.expectEqual(was.mtime, after.mtime);
            try t.expectEqual(was.size, after.size);
        }
    }
    try t.expect(empty.read().orderCents(93017) == null and empty.read().receipts.len == 0);
    try t.expect(held.read().orderCents(93017) == 420 and held.read().lineCents(93017, 2) == -80);
    try t.expect(held.read().orderCents(12) == null and held.read().lineCents(12, 1) == null);
    try t.expect(held.read().chosen(47) == null and held.read().receipts.len == 1);
    try fullDetails(P, init);
}

// The detail capacity is independent of the number of retained requests.
// Filling the final line slot must not discard old receipts or admit a
// partial order that still fits the header.
fn fullDetails(comptime P: type, comptime init: type) !void {
    const Store = volume.ForOrder(P, init);
    const a = t.allocator;
    var scratch = t.tmpDir(.{ .iterate = true });
    defer scratch.cleanup();
    const start = try Store.create(t.io, a, scratch.dir, enabled, 8);
    const id = start.database();
    var part: [P.max_lines + 1]P.Part = undefined;
    part[0] = .{ .order = .{ .id = 56, .total = 0 } };
    for (part[1..], 1..) |*field, n| field.* = .{ .line = .{ .order = 56, .number = n, .cents = if (n % 2 == 0) @as(i64, -4) else 4 } };
    const one = (try Store.submit(t.io, a, scratch.dir, enabled, start, 673, &part)).published;
    var extra = part;
    extra[0] = .{ .order = .{ .id = 7, .total = -128 } };
    for (extra[1..], 1..) |*field, n| field.* = .{ .line = .{ .order = 7, .number = n, .cents = -2 } };
    const two = (try Store.submit(t.io, a, scratch.dir, enabled, one.boundary, 2, &extra)).published;
    const dir = try scratch.dir.openDir(t.io, ".", .{ .iterate = true });
    defer dir.close(t.io);
    const head = try fingerprint(dir, "sa-order-v1.head");
    const fresh = [_]P.Part{
        .{ .order = .{ .id = 88, .total = 30 } },
        .{ .line = .{ .order = 88, .number = 1, .cents = 30 } },
    };
    try t.expect(try Store.submit(t.io, a, dir, enabled, two.boundary, 29, &fresh) == .full);
    const repeat = (try Store.submit(t.io, a, dir, enabled, two.boundary, 673, &part)).original;
    try t.expectEqualDeep(one.chosen, repeat.proof.chosen);
    const previous = try Store.inspect(t.io, a, dir, enabled, id, one.boundary, 673);
    try t.expectEqualDeep(one.chosen, previous.covered);
    try t.expect(try Store.inspect(t.io, a, dir, enabled, id, two.boundary, 29) == .absent_at_boundary);
    var snapshot = try Store.observe(t.io, a, dir, enabled, id);
    defer snapshot.deinit();
    const view = snapshot.read();
    try t.expect(view.base.orders.rows == 2 and view.base.details.rows == 128 and view.receipts.len == 2);
    try t.expect(view.orderCents(56) == 0 and view.orderCents(7) == -128 and view.orderCents(88) == null);
    for (1..65) |n| {
        try t.expectEqual(if (n % 2 == 0) @as(i64, -4) else 4, view.lineCents(56, n).?);
        try t.expectEqual(@as(i64, -2), view.lineCents(7, n).?);
    }
    try t.expect(view.lineCents(88, 1) == null);
    try t.expectEqual(head, try fingerprint(dir, "sa-order-v1.head"));
    try t.expectEqual(4, try count(dir));
}
