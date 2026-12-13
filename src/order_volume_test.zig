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
    try scratch.dir.createDir(t.io, "ledger", .default_dir);
    const initial = try scratch.dir.openDir(t.io, "ledger", .{ .iterate = true });
    var initial_open = true;
    defer if (initial_open) initial.close(t.io);
    const seed = try Store.create(t.io, a, initial, enabled, 2);
    const id = seed.database();
    try t.expectError(error.Disabled, Store.inspect(t.io, a, initial, .{}, id, seed, 1207));
    try t.expect(try Store.inspect(t.io, a, initial, enabled, id, seed, 1207) == .absent_at_boundary);
    try t.expect(try Store.inspect(t.io, a, initial, enabled, id, null, 1207) == .unknown);
    var empty = try Store.observe(t.io, a, initial, enabled, id);
    defer empty.deinit();
    try t.expect(try Store.submit(t.io, a, initial, enabled, null, 1207, &first) == .unconfirmed);
    try t.expectError(error.Disabled, Store.submit(t.io, a, initial, .{}, seed, 1207, &first));
    try t.expectEqual(2, try count(initial));
    {
        var independent = t.tmpDir(.{ .iterate = true });
        defer independent.cleanup();
        const separate = try Store.create(t.io, a, independent.dir, enabled, 2);
        try t.expectError(error.DifferentDatabase, Store.submit(t.io, a, independent.dir, enabled, seed, 1207, &first));
        try t.expectError(error.DifferentDatabase, Store.observe(t.io, a, initial, enabled, separate.database()));
        try t.expectError(error.DifferentDatabase, Store.inspect(t.io, a, independent.dir, enabled, separate.database(), seed, 1207));
        try t.expectEqual(2, try count(independent.dir));
    }
    {
        // Same existing owner legitimately holds a separate writer lease.
        const lease = try initial.openDir(t.io, ".", .{ .iterate = true });
        defer lease.close(t.io);
        const lock: std.Io.File = .{ .handle = lease.handle, .flags = .{ .nonblocking = false } };
        try t.expect(try lock.tryLock(t.io, .exclusive));
        try t.expectError(error.Busy, Store.submit(t.io, a, initial, enabled, seed, 1207, &first));
        try t.expectError(error.Busy, Store.observe(t.io, a, initial, enabled, id));
        try t.expectError(error.Busy, Store.inspect(t.io, a, initial, enabled, id, seed, 1207));
        try t.expectEqual(2, try count(initial));
    }
    const one = (try Store.submit(t.io, a, initial, enabled, seed, 1207, &first)).published;
    try t.expectEqual(1, one.chosen.record.generation);
    try t.expectEqual(93017, one.chosen.record.order_id);
    try t.expectEqual(2, one.chosen.record.lines);
    var held = try Store.observe(t.io, a, initial, enabled, id);
    defer held.deinit();
    try t.expectEqualDeep(one.chosen, held.read().chosen(1207).?);
    try t.expect(try Store.submit(t.io, a, initial, enabled, seed, 47, &second) == .unconfirmed);
    try t.expectEqual(3, try count(initial));

    // Keep only the owner's in-process boundary and detached views.
    // No descriptor for this volume remains open across either handoff.
    initial.close(t.io);
    initial_open = false;
    const resumed = try scratch.dir.openDir(t.io, "ledger", .{ .iterate = true });
    var resumed_open = true;
    defer if (resumed_open) resumed.close(t.io);
    const two = (try Store.submit(t.io, a, resumed, enabled, one.boundary, 47, &second)).published;
    try t.expectEqual(2, two.chosen.record.generation);
    try t.expectEqual(12, two.chosen.record.order_id);
    try t.expectEqual(1, two.chosen.record.lines);
    try t.expectEqual(4, try count(resumed));
    const names = [_][]const u8{ "sa-order-v1.head", "sa-order-v1.0.packet", "sa-order-v1.1.packet", "sa-order-v1.2.packet" };
    var before: [names.len]std.Io.File.Stat = undefined;
    var digests: [names.len][32]u8 = undefined;
    const directory = try resumed.statFile(t.io, ".", .{});
    for (names, &before, &digests) |name, *stat, *hash| {
        stat.* = try resumed.statFile(t.io, name, .{});
        hash.* = try fingerprint(resumed, name);
    }

    resumed.close(t.io);
    resumed_open = false;
    for (0..2) |_| {
        const dir = try scratch.dir.openDir(t.io, "ledger", .{ .iterate = true });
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
        const ordered = try Store.compareRequest(t.io, a, dir, enabled, id, one.boundary, 1207, &.{ first[1], first[2], first[0] });
        try t.expectEqualDeep(one.chosen, ordered.covered);
        const no_proof = try Store.compareRequest(t.io, a, dir, enabled, id, null, 1207, &first);
        try t.expectEqualDeep(one.chosen, no_proof.selected);
        try t.expect(try Store.compareRequest(t.io, a, dir, enabled, id, two.boundary, 1207, &split) == .different_content);
        try t.expect(try Store.compareRequest(t.io, a, dir, enabled, id, null, 1207, &split) == .different_content);
        try t.expect(try Store.compareRequest(t.io, a, dir, enabled, id, one.boundary, 99071, &other) == .unknown);
        try t.expect(try Store.compareRequest(t.io, a, dir, enabled, id, two.boundary, 99071, &other) == .absent_at_boundary);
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
    for ([_]Race{ .same, .conflict, .distinct }) |race| {
        for ([_]Schedule{ .left, .right, .together }) |when| try contend(P, Store, race, when);
    }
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

const Race = enum { same, conflict, distinct };
const Schedule = enum { left, right, together };

// Real independent opens by two workers of the same authorized native
// owner. Events order normal entry only. No callbacks in the commit path.
fn contend(comptime P: type, comptime Store: type, shape: Race, order: Schedule) !void {
    const Cursor = Store.WriterCursor;
    const Event = std.Io.Event;
    const Worker = struct {
        cursor: *Cursor,
        dir: std.Io.Dir,
        number: u64,
        parts: []const P.Part,
        ready: Event = .unset,
        start: *Event,
        done: Event = .unset,
        answer: anyerror!Store.Result = error.NotStarted,

        fn run(self: *@This()) void {
            self.ready.set(t.io);
            self.start.waitUncancelable(t.io);
            self.answer = self.cursor.advance(t.io, t.allocator, self.dir, enabled, self.number, self.parts);
            self.done.set(t.io);
        }
    };
    const a = t.allocator;
    var scratch = t.tmpDir(.{ .iterate = true });
    defer scratch.cleanup();
    const seed = try Store.create(t.io, a, scratch.dir, enabled, 4);
    var cursor = Cursor.initFromSync(seed);
    const control = [_]P.Part{
        .{ .order = .{ .id = 222, .total = 10 } },
        .{ .line = .{ .order = 222, .number = 1, .cents = 10 } },
    };
    {
        const dir = try scratch.dir.openDir(t.io, ".", .{ .iterate = true });
        defer dir.close(t.io);
        const shared: std.Io.File = .{ .handle = dir.handle, .flags = .{ .nonblocking = false } };
        try t.expect(try shared.tryLock(t.io, .shared));
        try t.expectError(error.Busy, cursor.advance(t.io, a, scratch.dir, enabled, 42, &control));
        try t.expect(!cursor.stopped);
        try t.expectEqual(2, try count(dir));
    }
    const keeper = (try cursor.advance(t.io, a, scratch.dir, enabled, 42, &control)).published;
    // An ordinary duplicate business key is rejected before staging and
    // does not prevent two other, legitimate submissions.
    try t.expectError(error.ConstraintViolation, cursor.advance(t.io, a, scratch.dir, enabled, 43, &control));
    try t.expect(!cursor.stopped);
    try t.expect(try cursor.inspectRequest(t.io, a, scratch.dir, enabled, 43) == .absent_at_boundary);
    try t.expectEqual(3, try count(scratch.dir));
    var held = try Store.observe(t.io, a, scratch.dir, enabled, seed.database());
    defer held.deinit();
    const left = [_]P.Part{
        .{ .order = .{ .id = 101, .total = 625 } },
        .{ .line = .{ .order = 101, .number = 1, .cents = 700 } },
        .{ .line = .{ .order = 101, .number = 2, .cents = -75 } },
    };
    var other = [_]P.Part{ left[2], left[0], left[1] };
    if (shape == .conflict) {
        other[0].line.cents = -95;
        other[2].line.cents = 720;
    }
    const second = [_]P.Part{
        .{ .order = .{ .id = 15, .total = -100 } },
        .{ .line = .{ .order = 15, .number = 1, .cents = -100 } },
    };
    const x = try scratch.dir.openDir(t.io, ".", .{ .iterate = true });
    defer x.close(t.io);
    const y = try scratch.dir.openDir(t.io, ".", .{ .iterate = true });
    defer y.close(t.io);
    var starts = [_]Event{ .unset, .unset };
    var workers = [_]Worker{
        .{ .cursor = &cursor, .dir = x, .number = 31, .parts = &left, .start = &starts[0] },
        .{ .cursor = &cursor, .dir = y, .number = if (shape == .distinct) 27 else 31, .parts = if (shape == .distinct) &second else &other, .start = &starts[if (order == .together) 0 else 1] },
    };
    {
        const first = try std.Thread.spawn(.{}, Worker.run, .{&workers[0]});
        defer {
            starts[0].set(t.io);
            first.join();
        }
        const last = try std.Thread.spawn(.{}, Worker.run, .{&workers[1]});
        defer {
            starts[1].set(t.io);
            last.join();
        }
        for (&workers) |*worker| worker.ready.waitUncancelable(t.io);
        if (order == .together) starts[0].set(t.io) else {
            const early: usize = if (order == .left) 0 else 1;
            starts[early].set(t.io);
            workers[early].done.waitUncancelable(t.io);
            starts[1 - early].set(t.io);
        }
    }
    const answers = [_]Store.Result{ try workers[0].answer, try workers[1].answer };
    const first: usize = if (answers[0] == .published and answers[0].published.chosen.record.generation == 2) 0 else 1;
    const latest = answers[first].published;
    try t.expectEqual(2, latest.chosen.record.generation);
    if (order != .together) try t.expectEqual(order == .left, first == 0);
    const other_result = answers[1 - first];
    switch (shape) {
        .same => try t.expectEqualDeep(latest.chosen, other_result.original.proof.chosen),
        .conflict => try t.expect(other_result == .conflict),
        .distinct => try t.expectEqual(3, other_result.published.chosen.record.generation),
    }
    const rows: usize = if (shape == .distinct) 3 else 2;
    const old = held.read();
    try t.expect(old.orderCents(222) == 10 and old.lineCents(222, 1) == 10 and old.orderCents(101) == null and old.orderCents(15) == null);
    try t.expectEqualDeep(keeper.chosen, old.chosen(42).?);
    // A stale copy must not refresh itself by reading the selected head.
    var earlier = Cursor.initFromSync(keeper.boundary);
    try t.expect(try earlier.advance(t.io, a, scratch.dir, enabled, 31, &left) == .unconfirmed);
    try t.expect(earlier.stopped and try earlier.inspectRequest(t.io, a, scratch.dir, enabled, 31) == .selected);
    try t.expect(try earlier.inspectRequest(t.io, a, scratch.dir, enabled, 42) == .covered);
    try t.expect(try earlier.advance(t.io, a, scratch.dir, enabled, 27, &second) == .unconfirmed);
    for (0..2) |_| {
        const dir = try scratch.dir.openDir(t.io, ".", .{ .iterate = true });
        defer dir.close(t.io);
        var fresh = try Store.observe(t.io, a, dir, enabled, seed.database());
        defer fresh.deinit();
        const view = fresh.read();
        try t.expectEqual(rows, view.base.generation);
        try t.expectEqual(rows, view.base.orders.rows);
        try t.expectEqual(rows + 1, view.base.details.rows);
        try t.expectEqual(rows, view.receipts.len);
        try t.expectEqualDeep(keeper.chosen, view.chosen(42).?);
        try t.expect(view.orderCents(222) == 10 and view.lineCents(222, 1) == 10);
        try t.expect(view.orderCents(101) == 625);
        const cents: i64 = if (shape == .conflict and first == 1) 720 else 700;
        try t.expect(view.lineCents(101, 1) == cents and view.lineCents(101, 2) == 625 - cents);
        if (shape == .distinct) {
            try t.expect(view.orderCents(15) == -100 and view.lineCents(15, 1) == -100);
        } else try t.expect(view.orderCents(15) == null and view.lineCents(15, 1) == null);
        for (answers) |answer| {
            if (answer != .published) continue;
            const chosen = answer.published.chosen;
            const request = chosen.record.request.number;
            try t.expectEqualDeep(chosen, view.chosen(request).?);
            const known = try cursor.inspectRequest(t.io, a, dir, enabled, request);
            try t.expectEqualDeep(chosen, known.covered);
        }
        const head_hash = try fingerprint(dir, "sa-order-v1.head");
        for (&workers, 0..) |*worker, i| {
            const query = try cursor.compare(t.io, a, dir, enabled, worker.number, worker.parts);
            if (answers[i] == .conflict) {
                try t.expect(query == .different_content);
            } else {
                const selected = view.chosen(worker.number).?;
                try t.expectEqualDeep(selected, query.covered);
                const without = try earlier.compare(t.io, a, dir, enabled, worker.number, worker.parts);
                try t.expectEqualDeep(selected, without.selected);
            }
        }
        try t.expectEqual(head_hash, try fingerprint(dir, "sa-order-v1.head"));
        try t.expect(try cursor.inspectRequest(t.io, a, dir, enabled, 99) == .absent_at_boundary);
        try t.expectEqual(rows + 2, try count(dir));
    }
}
