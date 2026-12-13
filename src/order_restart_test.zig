//! Run only via the existing opt-in native fixture runner. Three normal
//! volume processes and one separately launched historical reader under the
//! same Linux owner. No raw pointer, writer, DB fd or Boundary crosses exit.
const std = @import("std");
const volume = @import("order_volume.zig");
const t = std.testing;
const Dir = std.Io.Dir;
const on = volume.Options{ .mode = .linux_order_v1 };
const marker = "owned-normal-linux-v1-restart.fixture";
const arena_name = "native-v1-hand-off";
const first = "volume-restart-first";
const second = "volume-restart-second";
const third = "volume-restart-third";
const history_mode = "volume-restart-history";
const vault = "owner-only";
fn custody(base: Dir, name: []const u8) !Dir {
    const dir = try privateDir(base, vault);
    defer dir.close(t.io);
    return privateDir(dir, name);
}

fn privateDir(root: Dir, name: []const u8) !Dir {
    return root.openDir(t.io, name, .{ .iterate = true, .follow_symlinks = false });
}
fn write(dir: Dir, name: []const u8, data: []const u8) !void {
    const f = try dir.createFile(t.io, name, .{ .exclusive = true, .truncate = false, .permissions = .fromMode(0o600) });
    defer f.close(t.io);
    try f.writeStreamingAll(t.io, data);
}
fn read(dir: Dir, name: []const u8) ![]u8 {
    return dir.readFileAlloc(t.io, name, t.allocator, .limited(8192));
}
fn count(dir: Dir) !usize {
    var it = dir.iterate();
    var result: usize = 0;
    while (try it.next(t.io) != null) result += 1;
    return result;
}
// For this small fixture only: exact known members plus the parent;
// omit access times, which may change on a read.
const State = struct {
    const Stat = std.Io.File.Stat;
    const Stamp = struct { inode: @FieldType(Stat, "inode"), mtime: @FieldType(Stat, "mtime"), bytes: u64, sha: [32]u8 };
    inode: @FieldType(Stat, "inode"),
    mtime: @FieldType(Stat, "mtime"),
    files: [7]?Stamp = @splat(null),

    fn take(dir: Dir, comptime proof: bool) !State {
        const list = if (proof) [_][]const u8{ "sa-order-v1.1.closed", "sa-order-v1.3.closed" } else [_][]const u8{ "sa-order-v1.head", "sa-order-v1.0.packet", "sa-order-v1.1.packet", "sa-order-v1.2.packet", "sa-order-v1.3.packet" };
        return measure(dir, &list, false);
    }
    fn package(dir: Dir, full: bool) !State {
        const names = [_][]const u8{ "sa-order-v1.head", "sa-order-v1.0.packet", "sa-order-v1.1.packet", "sa-order-v1.1.closed", "sa-order-v1.2.packet", "sa-order-v1.3.packet", "sa-order-v1.3.closed" };
        return measure(dir, names[0..if (full) @as(usize, 7) else 4], true);
    }
    fn measure(dir: Dir, list: []const []const u8, sealed: bool) !State {
        const st = try dir.statFile(t.io, ".", .{});
        var result: State = .{ .inode = st.inode, .mtime = st.mtime };
        const n = try count(dir);
        try t.expect(if (sealed) n == list.len else n <= list.len);
        for (list[0..n], 0..) |name, i| {
            const f = try dir.statFile(t.io, name, .{});
            if (sealed) try t.expectEqual(0o400, f.permissions.toMode() & 0o7777);
            const data = try read(dir, name);
            defer t.allocator.free(data);
            var sha: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(data, &sha, .{});
            result.files[i] = .{ .inode = f.inode, .mtime = f.mtime, .bytes = f.size, .sha = sha };
        }
        return result;
    }
};
fn saveReceipt(dir: Dir, name: []const u8, value: anytype) !void {
    const bytes = try std.json.Stringify.valueAlloc(t.allocator, value, .{});
    defer t.allocator.free(bytes);
    try write(dir, name, bytes);
}
fn retained(comptime P: type, dir: Dir, name: []const u8) !P.Receipt {
    const bytes = try read(dir, name);
    defer t.allocator.free(bytes);
    const receipt = try std.json.parseFromSlice(P.Receipt, t.allocator, bytes, .{});
    defer receipt.deinit();
    return receipt.value;
}
fn noBackup(comptime Store: type, book: Dir, owner: ?Dir, dbid: [32]u8) !void {
    var result = try Store.openForBackup(t.io, t.allocator, book, owner, on, dbid);
    defer result.deinit();
    try t.expect(result == .unverified);
}

// Independent file reads for the two normal closed generations in this
// fixture. The other book has the same business rows and totals, not the
// same database identity, head, packet chain or owner-close evidence.
fn inventory(comptime Store: type, book: Dir, owner: Dir, other: Dir, backup: *const Store.Backup, last: bool) !void {
    const names = [_][]const u8{
        "sa-order-v1.head",     "sa-order-v1.0.packet",
        "sa-order-v1.1.packet", "sa-order-v1.2.packet",
        "sa-order-v1.3.packet", "sa-order-v1.1.closed",
        "sa-order-v1.3.closed",
    };
    const ordinals = [_]u64{ if (last) 3 else 1, 0, 1, 2, 3, 1, 3 };
    const before = try State.take(other, false);
    try t.expectEqual(if (last) @as(usize, 7) else 4, backup.members.len);
    try t.expectEqual(try count(book) + try count(owner), backup.members.len);
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var inputs: [names.len]Store.BackupFile = undefined;
    const files = inputs[0..backup.members.len];
    for (backup.members, 0..) |file, i| {
        const pos = if (!last and i == 3) 5 else i;
        var buf: [48]u8 = undefined;
        const leaf = try file.name(&buf);
        try t.expectEqualStrings(names[pos], leaf);
        try t.expectEqual(ordinals[pos], file.generation);
        try t.expect(if (pos == 0) file.role == .head else if (pos < 5) file.role == .packet else file.role == .owner_close);
        const source = if (pos >= 5) owner else book;
        const bytes = try source.readFileAlloc(t.io, names[pos], arena.allocator(), .limited(8192));
        files[i] = .{ .source = if (pos >= 5) .owner else .book, .leaf = names[pos], .bytes = bytes };
        try t.expect(file.matches(bytes));
    }
    std.mem.reverse(Store.BackupFile, files);
    try t.expect(backup.checkFiles(files) == .matched);
    try t.expect(backup.checkFiles(files[1..]) == .incomplete);
    // Decode the full generation-three package as well as the earlier
    // cutoff. Its physical generation order differs from the file order.
    if (last) {
        var pin = (try Store.pinCutoff(t.io, t.allocator, book, owner, on, backup.read().base.database_sha, 3)) orelse return error.MissingProof;
        defer pin.deinit();
        var detached = try pin.openFiles(t.allocator, files);
        defer detached.deinit();
        try t.expect(detached.status == .current_at_pin);
        try t.expectEqualDeep(backup.read(), detached.read());
        try t.expect(detached.read().orderCents(12) == -137);
        try t.expect(detached.read().lineCents(7712, 2) == -50);
    }
    // Two real, equal-length generation-one packets with the same
    // customer rows from two separate normal books are not interchangeable.
    const foreign = try read(other, names[2]);
    defer t.allocator.free(foreign);
    const g1 = &files[files.len - 3];
    try t.expectEqualStrings(names[2], g1.leaf);
    try t.expectEqual(g1.bytes.len, foreign.len);
    g1.bytes = foreign;
    try t.expect(backup.checkFiles(files) == .different);
    try t.expectEqualDeep(before, try State.take(other, false));
}

fn fixture(comptime P: type, comptime Store: type, base: Dir, stage: []const u8, comptime alternate: bool) !void {
    const a = t.allocator;
    const label = if (alternate) "control" else "orders";
    const book = try privateDir(base, label);
    defer book.close(t.io);
    const owner = try custody(base, label ++ "-owner");
    defer owner.close(t.io);
    const first_call = [_]P.Part{
        .{ .order = .{ .id = 93017, .total = 420 } },
        .{ .line = .{ .order = 93017, .number = 1, .cents = 500 } },
        .{ .line = .{ .order = 93017, .number = 2, .cents = -80 } },
    };
    const correction = [_]P.Part{
        .{ .order = .{ .id = 12, .total = -137 } },
        .{ .line = .{ .order = 12, .number = 1, .cents = -137 } },
    };
    const next_call = [_]P.Part{
        .{ .order = .{ .id = 7712, .total = 250 } },
        .{ .line = .{ .order = 7712, .number = 2, .cents = -50 } },
        .{ .line = .{ .order = 7712, .number = 1, .cents = 300 } },
    };
    if (std.mem.eql(u8, stage, first)) {
        const created = try Store.create(t.io, a, book, on, 4);
        var writer = Store.WriterCursor.initFromSync(created);
        const sale = (try writer.advance(t.io, a, book, on, 1207, &first_call)).published;
        try saveReceipt(base, label ++ "-first.json", sale.chosen.record);
        try writer.closeForRestart(t.io, a, book, owner, on);
        try t.expect(writer.stopped);
        try t.expect(try writer.advance(t.io, a, book, on, 47, &correction) == .unconfirmed);
        try t.expectEqual(3, try count(book));
        try t.expectEqual(1, try count(owner));
        return;
    }
    // Saved customer records are the independent oracle and expected book
    // ID. Never provide them to the recovery code as synchronization proof.
    const last = std.mem.eql(u8, stage, third);
    const sale = try retained(P, base, label ++ "-first.json");
    const dbid = sale.database_sha;
    const empty = try custody(base, "no-witness");
    defer empty.close(t.io);
    const unrelated = try custody(base, if (alternate) "orders-owner" else "control-owner");
    defer unrelated.close(t.io);
    const saved = try State.take(book, false);
    const seal = try State.take(owner, true);
    const foreign = try State.take(unrelated, true);
    const missing = try State.take(empty, true);
    try t.expect(try Store.reopenForWrite(t.io, a, book, null, on, dbid) == .read_only);
    try t.expectError(error.Disabled, Store.reopenForWrite(t.io, a, book, owner, .{}, dbid));
    try t.expect(try Store.reopenForWrite(t.io, a, book, empty, on, dbid) == .read_only);
    try t.expect(try Store.reopenForWrite(t.io, a, book, unrelated, on, dbid) == .read_only);
    try t.expectEqual(0, try count(empty));
    try t.expectError(error.Disabled, Store.openForBackup(t.io, a, book, owner, .{}, dbid));
    try noBackup(Store, book, null, dbid);
    try noBackup(Store, book, empty, dbid);
    try noBackup(Store, book, unrelated, dbid);
    var backup = try Store.openForBackup(t.io, a, book, owner, on, dbid);
    defer backup.deinit();
    var current = try Store.observe(t.io, a, book, on, dbid);
    defer current.deinit();
    const view = current.read();
    if (last and alternate) {
        // The independent archive is still at 1. This book really has
        // all three rows, but observation is not a confirmed backup.
        try t.expect(backup == .unverified);
    } else {
        try t.expect(backup == .confirmed);
        const pinned = backup.confirmed.read();
        try t.expectEqualDeep(view, pinned);
        try t.expectEqual(4, backup.confirmed.capacity);
        const other = try privateDir(base, if (alternate) "orders" else "control");
        defer other.close(t.io);
        try inventory(Store, book, owner, other, &backup.confirmed, last);
        const bytes = try read(owner, if (last) "sa-order-v1.3.closed" else "sa-order-v1.1.closed");
        defer a.free(bytes);
        try t.expectEqualSlices(u8, &pinned.base.database_sha, bytes[88..120]);
        try t.expectEqual(pinned.base.generation, std.mem.readInt(u64, bytes[120..128], .little));
        try t.expectEqualSlices(u8, &pinned.base.selected_sha, bytes[128..160]);
        try t.expectEqualSlices(u8, &backup.confirmed.history_sha, bytes[160..192]);
        try t.expectEqualSlices(u8, &backup.confirmed.seal_sha, bytes[224..256]);
    }
    try t.expectEqualDeep(sale, view.receipt(1207).?);
    try t.expect(view.orderCents(93017) == 420 and view.lineCents(93017, 1) == 500 and view.lineCents(93017, 2) == -80);
    try t.expect(view.orderCents(43) == null and view.lineCents(93017, 3) == null);
    const check = try Store.compareRequest(t.io, a, book, on, dbid, null, 1207, &first_call);
    try t.expectEqualDeep(sale, check.selected.record);
    var recovered = try Store.reopenForWrite(t.io, a, book, owner, on, dbid);
    try t.expectEqualDeep(saved, try State.take(book, false));
    try t.expectEqualDeep(seal, try State.take(owner, true));
    try t.expectEqualDeep(foreign, try State.take(unrelated, true));
    try t.expectEqualDeep(missing, try State.take(empty, true));
    if (!last) {
        try t.expect(recovered == .ready);
        try t.expect(view.base.generation == 1 and view.receipts.len == 1 and view.orderCents(12) == null);
        const covered = try recovered.ready.compare(t.io, a, book, on, 1207, &first_call);
        try t.expectEqualDeep(sale, covered.covered.record);
        const next = (try recovered.ready.advance(t.io, a, book, on, 47, &correction)).published;
        try t.expectEqual(2, next.chosen.record.generation);
        // A normal in-progress session is now exactly one generation
        // past the close. A fresh acquisition must not certify it.
        const between = try State.take(book, false);
        try noBackup(Store, book, owner, dbid);
        try t.expectEqualDeep(between, try State.take(book, false));
        try t.expectEqualDeep(seal, try State.take(owner, true));
        try saveReceipt(base, label ++ "-second.json", next.chosen.record);
        try t.expect(view.orderCents(12) == null and view.receipt(47) == null);
        // There is no handoff at generation two. A normal close after
        // multiple requests must bind the full prefix, not just the last.
        const added = (try recovered.ready.advance(t.io, a, book, on, 593, &next_call)).published;
        try t.expectEqual(3, added.chosen.record.generation);
        try saveReceipt(base, label ++ "-third.json", added.chosen.record);
        try t.expect(view.orderCents(7712) == null and view.receipt(593) == null);
        if (alternate) {
            // A different legitimate empty directory of the same owner
            // is not the archive of this restored writer.
            const before = try State.take(book, false);
            try t.expectError(error.DifferentOwnerArchive, recovered.ready.closeForRestart(t.io, a, book, empty, on));
            try t.expect(recovered.ready.stopped);
            try t.expectEqualDeep(before, try State.take(book, false));
            try t.expectEqualDeep(seal, try State.take(owner, true));
            try t.expectEqualDeep(missing, try State.take(empty, true));
        } else try recovered.ready.closeForRestart(t.io, a, book, owner, on);
        // No live handle or current-generation lookup is needed here.
        // The retained pair, indexes and proof remain at one.
        try t.expectEqualDeep(view, backup.confirmed.read());
        try t.expectEqualDeep(sale, backup.confirmed.read().receipt(1207).?);
        try t.expectEqual(4, backup.confirmed.members.len);
        const advanced = try read(book, "sa-order-v1.head");
        defer a.free(advanced);
        try t.expect(!backup.confirmed.members[0].matches(advanced));
        try t.expectEqual(1, backup.confirmed.members[0].generation);
        try t.expect(backup.confirmed.read().orderCents(12) == null and backup.confirmed.read().lineCents(7712, 1) == null);
        try t.expectEqual(@import("order_handoff.zig").history(&[_]P.Receipt{sale}), backup.confirmed.history_sha);
    } else {
        const next = try retained(P, base, label ++ "-second.json");
        try t.expectEqualDeep(next, view.receipt(47).?);
        const added = try retained(P, base, label ++ "-third.json");
        try t.expectEqualDeep(added, view.receipt(593).?);
        try t.expect(view.base.generation == 3 and view.receipts.len == 3 and view.base.orders.rows == 3 and view.base.details.rows == 5);
        try t.expect(view.orderCents(7712) == 250 and view.lineCents(7712, 1) == 300 and view.lineCents(7712, 2) == -50 and view.lineCents(7712, 3) == null);
        try t.expect(view.orderCents(12) == -137 and view.lineCents(12, 1) == -137 and view.lineCents(12, 2) == null);
        if (alternate) {
            try t.expect(recovered == .read_only);
            const visible = try Store.compareRequest(t.io, a, book, on, dbid, null, 47, &correction);
            try t.expectEqualDeep(next, visible.selected.record);
        } else {
            try t.expect(recovered == .ready);
            const expected = [_]P.Receipt{ sale, next, added };
            try t.expectEqualDeep(@as([]const P.Receipt, &expected), backup.confirmed.read().receipts);
            try t.expectEqual(@import("order_handoff.zig").history(&expected), backup.confirmed.history_sha);
            const old = try recovered.ready.compare(t.io, a, book, on, 1207, &first_call);
            const newest = try recovered.ready.compare(t.io, a, book, on, 47, &correction);
            try t.expectEqualDeep(sale, old.covered.record);
            try t.expectEqualDeep(next, newest.covered.record);
            const complete = try recovered.ready.compare(t.io, a, book, on, 593, &next_call);
            try t.expectEqualDeep(added, complete.covered.record);
            // No new commitment after this clean reopen. Closing a second
            // time at the same tip does not duplicate or replace a seal.
            try recovered.ready.closeForRestart(t.io, a, book, owner, on);
        }
    }
    if (last) {
        try t.expectEqualDeep(saved, try State.take(book, false));
        try t.expectEqualDeep(seal, try State.take(owner, true));
    }
    try t.expectEqual(5, try count(book));
    try t.expectEqual(if (alternate) @as(usize, 1) else 2, try count(owner));
}
// No database or owner handle is open on return.
fn sourceState(base: Dir, comptime label: []const u8) ![2]State {
    const book = try privateDir(base, label);
    defer book.close(t.io);
    const owner = try custody(base, label ++ "-owner");
    defer owner.close(t.io);
    return .{ try State.take(book, false), try State.take(owner, true) };
}

fn anchor(comptime Store: type, base: Dir, comptime label: []const u8, dbid: [32]u8, last: bool, generation: u64) !?Store.Cutoff {
    const book = try privateDir(base, label);
    defer book.close(t.io);
    const owner = try custody(base, label ++ "-owner");
    defer owner.close(t.io);
    const data = try State.take(book, false);
    const proof = try State.take(owner, true);
    const a = t.allocator;
    try t.expectError(error.Disabled, Store.pinCutoff(t.io, a, book, owner, .{}, dbid, 1));
    try t.expect(try Store.pinCutoff(t.io, a, book, null, on, dbid, 1) == null);
    // Generation two is a genuine committed order in the later book,
    // but was never an independently closed backup boundary.
    if (last) try t.expect(try Store.pinCutoff(t.io, a, book, owner, on, dbid, 2) == null);
    var result = try Store.pinCutoff(t.io, a, book, owner, on, dbid, generation);
    errdefer if (result) |*cut| cut.deinit();
    try t.expectEqualDeep(data, try State.take(book, false));
    try t.expectEqualDeep(proof, try State.take(owner, true));
    return result;
}

fn offline(comptime P: type, comptime Store: type, base: Dir, last: bool) !Store.Detached {
    const sale = try retained(P, base, "orders-first.json");
    const other = try retained(P, base, "control-first.json");
    var proof = (try anchor(Store, base, "orders", sale.database_sha, last, 1)) orelse return error.MissingProof;
    defer proof.deinit();
    var control = try anchor(Store, base, "control", other.database_sha, last, 1);
    defer if (control) |*cut| cut.deinit();
    var fresh = if (last) (try anchor(Store, base, "orders", sale.database_sha, true, 3)) orelse return error.MissingProof else null;
    defer if (fresh) |*cut| cut.deinit();
    // Both source and both owner directories are closed. The parent
    // wrote real package files, never a pointer, token or selector hint.
    const a = t.allocator;
    const package = try custody(base, "first-copy");
    defer package.close(t.io);
    const other_package = try custody(base, "control-copy");
    defer other_package.close(t.io);
    const before = try State.package(package, false);
    const foreign = try State.package(other_package, false);
    try t.expectError(error.Disabled, proof.openPackage(t.io, a, package, .{}));
    try t.expectError(error.DifferentBackup, proof.openPackage(t.io, a, other_package, on));
    const frozen = proof.expected.read();
    try t.expectEqualDeep(sale, frozen.receipt(1207).?);
    try t.expect(frozen.base.generation == 1 and frozen.receipts.len == 1 and frozen.orderCents(93017) == 420);
    try t.expect(frozen.lineCents(93017, 1) == 500 and frozen.lineCents(93017, 2) == -80);
    try t.expect(frozen.receipt(47) == null and frozen.orderCents(12) == null and frozen.lineCents(7712, 1) == null);
    if (last) {
        try t.expect(control == null);
        const complete = try custody(base, "third-copy");
        defer complete.close(t.io);
        const stamps = try State.package(complete, true);
        var newest = try fresh.?.openPackage(t.io, a, complete, on);
        defer newest.deinit();
        try t.expect(newest.status == .current_at_pin);
        try t.expectEqualDeep(fresh.?.expected.read(), newest.read());
        try t.expect(newest.read().base.generation == 3 and newest.read().receipts.len == 3);
        try t.expect(newest.read().orderCents(12) == -137 and newest.read().lineCents(7712, 2) == -50);
        try t.expectError(error.IncompleteBackup, fresh.?.openPackage(t.io, a, package, on));
        try t.expectError(error.DifferentBackup, proof.openPackage(t.io, a, complete, on));
        try t.expectEqualDeep(stamps, try State.package(complete, true));
        const exact = [_]P.Receipt{ try retained(P, base, "orders-second.json"), try retained(P, base, "orders-third.json") };
        try t.expectEqualDeep(@as([]const P.Receipt, &exact), proof.later);
    } else {
        var separate = try control.?.openPackage(t.io, a, other_package, on);
        defer separate.deinit();
        try t.expect(separate.status == .current_at_pin);
        try t.expectEqualDeep(other, separate.read().receipt(1207).?);
        try t.expect(proof.later.len == 0 and control.?.later.len == 0);
    }
    var result = try proof.openPackage(t.io, a, package, on);
    errdefer result.deinit();
    try t.expectEqualDeep(before, try State.package(package, false));
    try t.expectEqualDeep(foreign, try State.package(other_package, false));
    return result;
}

fn worker(comptime P: type, comptime init: type, stage: []const u8) !void {
    if (!std.mem.eql(u8, stage, first) and !std.mem.eql(u8, stage, second) and !std.mem.eql(u8, stage, third)) return error.UnknownFixture;
    const base = try privateDir(Dir.cwd(), arena_name);
    defer base.close(t.io);
    const mark = try read(base, "test-only");
    defer t.allocator.free(mark);
    try t.expectEqualStrings(marker, mark);
    const Store = volume.ForOrder(P, init);
    if (!std.mem.eql(u8, stage, first)) {
        const last = std.mem.eql(u8, stage, third);
        const before = try sourceState(base, "orders");
        const second_book = try sourceState(base, "control");
        var detached = try offline(P, Store, base, last);
        defer detached.deinit();
        try t.expectEqualDeep(before, try sourceState(base, "orders"));
        try t.expectEqualDeep(second_book, try sourceState(base, "control"));
        // The source anchor and all raw input buffers were released by
        // offline(). Read the decoded result, not the source comparison.
        const view = detached.read();
        const first_record = try retained(P, base, "orders-first.json");
        try t.expect(if (last) detached.status == .historical_at_pin else detached.status == .current_at_pin);
        try t.expectEqualDeep(first_record, view.receipt(1207).?);
        try t.expect(view.base.generation == 1 and view.receipts.len == 1 and view.base.orders.rows == 1 and view.base.details.rows == 2);
        try t.expect(view.orderCents(93017) == 420 and view.lineCents(93017, 1) == 500 and view.lineCents(93017, 2) == -80);
        try t.expect(view.receipt(47) == null and view.orderCents(12) == null and view.lineCents(7712, 1) == null);
    }
    try fixture(P, Store, base, stage, false);
    try fixture(P, Store, base, stage, true);
    var pid: [24]u8 = undefined;
    try write(base, stage, try std.fmt.bufPrint(&pid, "{d}", .{std.os.linux.getpid()}));
}
// The observer is a different process from all three writers. It
// keeps only the sealed cut and ordinary bytes in memory across waits;
// no borrowed descriptor, lease, cursor or Boundary is handed to a child.
fn Observer(comptime P: type, comptime Store: type) type {
    return struct {
        const Self = @This();
        old: ?Store.BackupResult = null,
        files: []const Store.BackupFile = &.{},
        scratch: std.heap.ArenaAllocator,

        fn deinit(self: *Self) void {
            if (self.old) |*result| result.deinit();
            self.scratch.deinit();
        }

        fn capture(self: *Self, book: Dir, owner: Dir, dbid: [32]u8) !void {
            self.old = try Store.openForBackup(t.io, t.allocator, book, owner, on, dbid);
            try t.expect(self.old.? == .confirmed);
            const frozen = &self.old.?.confirmed;
            try t.expectEqual(1, frozen.read().base.generation);
            self.files = try collect(self.scratch.allocator(), book, owner, frozen);
        }

        fn collect(a: std.mem.Allocator, book: Dir, owner: Dir, frozen: *const Store.Backup) ![]Store.BackupFile {
            const files = try a.alloc(Store.BackupFile, frozen.members.len);
            for (frozen.members, files) |wanted, *out| {
                var buf: [48]u8 = undefined;
                const leaf = try a.dupe(u8, try wanted.name(&buf));
                const evidence = wanted.role == .owner_close;
                const dir = if (evidence) owner else book;
                out.* = .{
                    .source = if (evidence) .owner else .book,
                    .leaf = leaf,
                    .bytes = try dir.readFileAlloc(t.io, leaf, a, .limited(8192)),
                };
            }
            return files;
        }

        fn exportCopy(base: Dir, comptime label: []const u8, name: []const u8, generation: u64, other: []const Store.BackupFile) !void {
            const a = t.allocator;
            const before = try sourceState(base, label);
            const first_record = try retained(P, base, label ++ "-first.json");
            var proof = (try anchor(Store, base, label, first_record.database_sha, generation == 3, generation)) orelse return error.MissingProof;
            defer proof.deinit();
            var scratch = std.heap.ArenaAllocator.init(a);
            defer scratch.deinit();
            const files = blk: {
                const book = try privateDir(base, label);
                defer book.close(t.io);
                const owner = try custody(base, label ++ "-owner");
                defer owner.close(t.io);
                break :blk try collect(scratch.allocator(), book, owner, &proof.expected);
            };
            std.mem.reverse(Store.BackupFile, files);
            const holder = try privateDir(base, vault);
            defer holder.close(t.io);
            try holder.createDir(t.io, name, .fromMode(0o700));
            const destination = try privateDir(holder, name);
            defer destination.close(t.io);
            try t.expectError(error.Disabled, proof.exportPackage(t.io, a, destination, .{}, files));
            try t.expectError(error.IncompleteBackup, proof.openFiles(a, files[1..]));
            try t.expectError(error.IncompleteBackup, proof.exportPackage(t.io, a, destination, on, files[1..]));
            if (generation == 1) {
                try t.expectError(error.DifferentBackup, proof.openFiles(a, other));
                try t.expectError(error.DifferentBackup, proof.exportPackage(t.io, a, destination, on, other));
            }
            try t.expectEqual(0, try count(destination));
            try proof.exportPackage(t.io, a, destination, on, files);
            const saved = try State.package(destination, generation == 3);
            try t.expectError(error.NewRootRequired, proof.exportPackage(t.io, a, destination, on, files));
            for (files) |input| {
                const bytes = try read(destination, input.leaf);
                defer a.free(bytes);
                try t.expectEqualSlices(u8, input.bytes, bytes);
            }
            try t.expectEqualDeep(saved, try State.package(destination, generation == 3));
            try t.expectEqualDeep(before, try sourceState(base, label));
        }

        fn afterExit(self: *Self, base: Dir, comptime label: []const u8, stage: usize, comptime stale: bool) !void {
            const book = try privateDir(base, label);
            defer book.close(t.io);
            const owner = try custody(base, label ++ "-owner");
            defer owner.close(t.io);
            const before = try State.take(book, false);
            const seals = try State.take(owner, true);
            const first_record = try retained(P, base, label ++ "-first.json");
            if (stage == 0) try self.capture(book, owner, first_record.database_sha);
            const old = &self.old.?.confirmed;
            try t.expectEqualDeep(first_record, old.read().receipt(1207).?);
            try t.expect(old.read().receipt(47) == null and old.read().orderCents(7712) == null);
            var review = try Store.reviewBackup(t.io, t.allocator, book, owner, on, old, self.files);
            defer review.deinit();
            if (stage == 0) {
                try t.expect(review == .current);
                var absent = try Store.reviewBackup(t.io, t.allocator, book, null, on, old, self.files);
                defer absent.deinit();
                try t.expect(absent == .unverified);
                var short = try Store.reviewBackup(t.io, t.allocator, book, owner, on, old, self.files[1..]);
                defer short.deinit();
                try t.expect(short == .incomplete);
            } else if (stale) {
                var apparent = try Store.observe(t.io, t.allocator, book, on, first_record.database_sha);
                defer apparent.deinit();
                try t.expectEqual(3, apparent.read().base.generation);
                try t.expect(review == .unverified);
            } else {
                try t.expect(review == .historical);
                const after = &review.historical;
                const exact = [_]P.Receipt{
                    try retained(P, base, label ++ "-second.json"),
                    try retained(P, base, label ++ "-third.json"),
                };
                try t.expectEqualDeep(@as([]const P.Receipt, &exact), after.added());
                const now = after.fresh.read();
                try t.expectEqualDeep(first_record, now.receipts[0]);
                try t.expect(now.base.generation == 3 and now.receipts.len == 3);
                try t.expect(now.orderCents(12) == -137 and now.lineCents(12, 1) == -137);
                try t.expect(now.orderCents(7712) == 250 and now.lineCents(7712, 1) == 300 and now.lineCents(7712, 2) == -50);
                try t.expect(now.orderCents(99) == null and now.lineCents(7712, 3) == null);
            }
            try t.expectEqualDeep(before, try State.take(book, false));
            try t.expectEqualDeep(seals, try State.take(owner, true));
        }
    };
}

fn receive(file: std.Io.File, out: []u8) !void {
    var received: usize = 0;
    while (received != out.len) {
        const n = try file.readStreaming(t.io, &.{out[received..]});
        if (n == 0) return error.ShortReport;
        received += n;
    }
}

// This process starts in the private custody area only. No original
// volume, saved customer receipt, prebuilt view or expected packet hash
// is passed to the reader. The only test input on stdin is the trusted
// database identity from each customer's first acknowledged order.
fn historyWorker(comptime Store: type) !void {
    const a = t.allocator;
    const root = Dir.cwd();
    const mark = try read(root, "test-only");
    defer a.free(mark);
    try t.expectEqualStrings(marker, mark);
    var primary: [32]u8 = undefined;
    var other: [32]u8 = undefined;
    try receive(.stdin(), &primary);
    try receive(.stdin(), &other);
    try t.expect(!std.meta.eql(primary, other));
    const first_package = try privateDir(root, "first-copy");
    defer first_package.close(t.io);
    const last_package = try privateDir(root, "third-copy");
    defer last_package.close(t.io);
    const control_package = try privateDir(root, "control-copy");
    defer control_package.close(t.io);
    const original = try privateDir(root, "orders-owner");
    defer original.close(t.io);
    const alternate = try privateDir(root, "control-owner");
    defer alternate.close(t.io);
    const empty = try privateDir(root, "no-witness");
    defer empty.close(t.io);
    try t.expectError(error.Disabled, Store.openHistoricalPackage(t.io, a, original, first_package, .{}, primary, 1));
    try t.expect(try Store.openHistoricalPackage(t.io, a, null, first_package, on, primary, 1) == .unverified);
    try t.expect(try Store.openHistoricalPackage(t.io, a, empty, first_package, on, primary, 1) == .unverified);
    try t.expect(try Store.openHistoricalPackage(t.io, a, alternate, first_package, on, primary, 1) == .unverified);
    try t.expect(try Store.openHistoricalPackage(t.io, a, original, first_package, on, other, 1) == .unverified);
    try t.expect(try Store.openHistoricalPackage(t.io, a, original, control_package, on, primary, 1) == .unverified);
    try t.expect(try Store.openHistoricalPackage(t.io, a, original, last_package, on, primary, 2) == .unverified);
    try t.expect(try Store.openHistoricalPackage(t.io, a, original, first_package, on, primary, 3) == .unverified);
    var old = try Store.openHistoricalPackage(t.io, a, original, first_package, on, primary, 1);
    defer old.deinit();
    var third_cut = try Store.openHistoricalPackage(t.io, a, original, last_package, on, primary, 3);
    defer third_cut.deinit();
    var control = try Store.openHistoricalPackage(t.io, a, alternate, control_package, on, other, 1);
    defer control.deinit();
    try t.expect(old == .historical and third_cut == .historical and control == .historical);
    const x = old.historical.read();
    const y = third_cut.historical.read();
    const z = control.historical.read();
    try t.expectEqualDeep(x.receipt(1207).?, y.receipt(1207).?);
    try t.expect(x.base.generation == 1 and x.receipts.len == 1 and x.receipt(47) == null and x.orderCents(12) == null);
    try t.expect(x.orderCents(93017) == 420 and x.lineCents(93017, 1) == 500 and x.lineCents(93017, 2) == -80);
    try t.expectEqual(other, z.base.database_sha);
    try t.expect(z.base.generation == 1 and z.orderCents(93017) == 420 and z.lineCents(93017, 2) == -80);
    try t.expectEqual(primary, y.base.database_sha);
    try t.expect(y.base.generation == 3 and y.receipts.len == 3 and y.base.orders.rows == 3 and y.base.details.rows == 5);
    try t.expect(y.orderCents(93017) == 420 and y.lineCents(93017, 1) == 500 and y.lineCents(93017, 2) == -80);
    try t.expect(y.orderCents(12) == -137 and y.lineCents(12, 1) == -137);
    try t.expect(y.orderCents(7712) == 250 and y.lineCents(7712, 1) == 300 and y.lineCents(7712, 2) == -50);
    try t.expect(y.orderCents(43) == null and y.lineCents(7712, 3) == null and y.receipt(43) == null);
    // Return every field to the observer for comparison with the saved
    // test ledger. No authority, history or result is written to disk.
    const report = try std.json.Stringify.valueAlloc(a, y.receipts, .{});
    defer a.free(report);
    try std.Io.File.stdout().writeStreamingAll(t.io, report);
}

fn packageStates(owner: Dir) ![3]State {
    var result: [3]State = undefined;
    for ([_][]const u8{ "first-copy", "control-copy", "third-copy" }, &result, 0..) |name, *out, i| {
        const package = try privateDir(owner, name);
        defer package.close(t.io);
        out.* = try State.package(package, i == 2);
    }
    return result;
}

fn independentHistory(comptime P: type, base: Dir, exe: []const u8) !void {
    const a = t.allocator;
    const before = try sourceState(base, "orders");
    const other = try sourceState(base, "control");
    const ledger = [_]P.Receipt{
        try retained(P, base, "orders-first.json"),
        try retained(P, base, "orders-second.json"),
        try retained(P, base, "orders-third.json"),
    };
    const control = try retained(P, base, "control-first.json");
    const expected = try std.json.Stringify.valueAlloc(a, &ledger, .{});
    defer a.free(expected);
    const actual = try a.alloc(u8, expected.len);
    defer a.free(actual);
    const owner = try privateDir(base, vault);
    defer owner.close(t.io);
    const packages = try packageStates(owner);
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("SA_DB_TEST_INPUT_MODE", history_mode);
    var child = try std.process.spawn(t.io, .{ .argv = &.{exe}, .environ_map = &env, .cwd = .{ .dir = owner }, .stdin = .pipe, .stdout = .pipe });
    const output = blk: {
        const pipe = child.stdin.?;
        defer {
            pipe.close(t.io);
            child.stdin = null;
        }
        try pipe.writeStreamingAll(t.io, &ledger[0].database_sha);
        try pipe.writeStreamingAll(t.io, &control.database_sha);
        break :blk child.stdout.?;
    };
    const received = receive(output, actual);
    const term = try child.wait(t.io);
    if (!term.success()) return error.HistoricalReaderFailed;
    try received;
    try t.expectEqualSlices(u8, expected, actual);
    try t.expectEqualDeep(before, try sourceState(base, "orders"));
    try t.expectEqualDeep(other, try sourceState(base, "control"));
    try t.expectEqualDeep(packages, try packageStates(owner));
}

pub fn run(comptime P: type, comptime init: type, mode: []const u8) !void {
    if (std.mem.eql(u8, mode, restored_mode)) return restoredReader(P, volume.ForRestored(P, init));
    if (std.mem.eql(u8, mode, history_mode)) return historyWorker(volume.ForOrder(P, init));
    if (!std.mem.eql(u8, mode, "volume-restart")) return worker(P, init, mode);
    var space = t.tmpDir(.{ .iterate = true });
    defer space.cleanup();
    try space.dir.createDir(t.io, arena_name, .fromMode(0o700));
    {
        const dir = try privateDir(space.dir, arena_name);
        defer dir.close(t.io);
        try write(dir, "test-only", marker);
        for ([_][]const u8{ "orders", "control", vault }) |leaf| try dir.createDir(t.io, leaf, .fromMode(0o700));
        const owner = try privateDir(dir, vault);
        defer owner.close(t.io);
        try write(owner, "test-only", marker);
        for ([_][]const u8{ "orders-owner", "control-owner", "no-witness" }) |leaf| try owner.createDir(t.io, leaf, .fromMode(0o700));
    }
    const exe = try std.process.executablePathAlloc(t.io, t.allocator);
    defer t.allocator.free(exe);
    const Reader = Observer(P, volume.ForOrder(P, init));
    var orders = Reader{ .scratch = .init(t.allocator) };
    defer orders.deinit();
    var control = Reader{ .scratch = .init(t.allocator) };
    defer control.deinit();
    var pids: [3]i32 = undefined;
    for ([_][]const u8{ first, second, third }, 0..) |stage, i| {
        var env = std.process.Environ.Map.init(t.allocator);
        defer env.deinit();
        try env.put("SA_DB_TEST_INPUT_MODE", stage);
        var process = try std.process.spawn(t.io, .{ .argv = &.{exe}, .environ_map = &env, .cwd = .{ .dir = space.dir }, .stdin = .ignore, .stdout = .ignore });
        const term = try process.wait(t.io);
        if (!term.success()) return error.OwnerProcessFailed;
        const dir = try privateDir(space.dir, arena_name);
        defer dir.close(t.io);
        const pid = try read(dir, stage);
        defer t.allocator.free(pid);
        pids[i] = try std.fmt.parseInt(i32, pid, 10);
        for (pids[0..i]) |other| try t.expect(other != pids[i]);
        try orders.afterExit(dir, "orders", i, false);
        try control.afterExit(dir, "control", i, true);
        if (i == 0) {
            try Reader.exportCopy(dir, "orders", "first-copy", 1, control.files);
            try Reader.exportCopy(dir, "control", "control-copy", 1, orders.files);
        } else if (i == 1) {
            try Reader.exportCopy(dir, "orders", "third-copy", 3, &.{});
        }
    }
    const base = try privateDir(space.dir, arena_name);
    defer base.close(t.io);
    try independentHistory(P, base, exe);
    try forkChecks(P, init, base, exe, 1);
    try forkChecks(P, init, base, exe, 3);
    try std.Io.File.stdout().writeStreamingAll(t.io, "v1 restored: g1 and g3 cuts, inherited number retention, one new dual-table append per fork, 2 fresh readers each; source unchanged\n");
    try std.Io.File.stdout().writeStreamingAll(t.io, "v1: 3 normal volume processes + separate archive-only process (no volume inputs); g1 and g3 historical only, exact ledger and indexes; 2 independent books; 1 to 3 handoff; owner archive pinned; original receipts and both indexes verified; 3 read-only packages (4/4/7 raw files) reopened in fresh processes after closing sources; original directories unchanged; verified after releasing pins and inputs; closed backup current at 1, historic at 3 with two confirmed additions; missing, stale and other-book evidence not certified\n");
}

const restored_mode = "volume-restart-restored";

fn forkFiles(book: Dir, witness: Dir) ![2]State {
    return .{
        try State.measure(book, &.{ "sa-order-v1.head", "sa-order-v1.0.packet", "sa-order-v1.1.packet", "sa-order-v1.2.packet" }, false),
        try State.measure(witness, &.{ "sa-order-v1.0.closed", "sa-order-v1.1.closed", "sa-order-v1.2.closed" }, false),
    };
}

fn checkRestored(held: anytype, cutoff: u64, generation: u64) !void {
    const old = held.historical.read();
    const now = held.current.read();
    const earlier: u64 = if (cutoff == 1) 2 else 5;
    try t.expect(!std.meta.eql(now.base.database_sha, old.base.database_sha));
    try t.expectEqual(cutoff, old.base.generation);
    try t.expectEqual(cutoff, old.receipts.len);
    try t.expectEqual(generation, now.base.generation);
    try t.expectEqual(generation, now.receipts.len);
    try t.expectEqual(cutoff + generation, now.base.orders.rows);
    try t.expectEqual(earlier + 2 * generation, now.base.details.rows);
    for ([_]@TypeOf(old){ old, now }) |view| {
        try t.expect(view.orderCents(93017) == 420 and view.lineCents(93017, 1) == 500 and view.lineCents(93017, 2) == -80);
        try t.expect(view.orderCents(999) == null and view.lineCents(93017, 3) == null);
        if (cutoff == 3) {
            try t.expect(view.orderCents(12) == -137 and view.lineCents(12, 1) == -137);
            try t.expect(view.orderCents(7712) == 250 and view.lineCents(7712, 1) == 300 and view.lineCents(7712, 2) == -50);
        } else {
            try t.expect(view.orderCents(12) == null and view.lineCents(12, 1) == null);
            try t.expect(view.orderCents(7712) == null and view.lineCents(7712, 1) == null);
        }
    }
    for (old.receipts) |receipt| try t.expect(now.receipt(receipt.request.number) == null);
    try t.expect(old.orderCents(315) == null and old.receipt(9001) == null);
    if (generation != 0) {
        try t.expect(now.orderCents(315) == 250 and now.lineCents(315, 1) == 300 and now.lineCents(315, 2) == -50);
        try t.expectEqual(now.base.database_sha, now.receipt(9001).?.database_sha);
    } else try t.expect(now.orderCents(315) == null and now.lineCents(315, 1) == null);
}

fn restoredReader(comptime P: type, comptime Store: type) !void {
    const a = t.allocator;
    const root = Dir.cwd();
    const mark = try read(root, "test-only");
    defer a.free(mark);
    try t.expectEqualStrings(marker, mark);
    var book_id: [32]u8 = undefined;
    try receive(.stdin(), &book_id);
    var request: [1]u8 = undefined;
    try receive(.stdin(), &request);
    const cut = request[0];
    try t.expect(cut == 1 or cut == 3);
    const book = try privateDir(root, if (cut == 1) "fork-one" else "fork-three");
    defer book.close(t.io);
    const owner = try privateDir(root, if (cut == 1) "evidence-one" else "evidence-three");
    defer owner.close(t.io);
    const wrong = try privateDir(root, "control-owner");
    defer wrong.close(t.io);
    for ([_]?Dir{ null, wrong }) |missing| {
        var visible = try Store.observe(t.io, a, book, missing, on, book_id);
        defer visible.deinit();
        try t.expect(visible.status == .unconfirmed);
        try checkRestored(visible, cut, 1);
    }
    var held = try Store.observe(t.io, a, book, owner, on, book_id);
    defer held.deinit();
    try t.expect(held.status == .confirmed);
    try checkRestored(held, cut, 1);
    var report: [4]P.Receipt = undefined;
    @memcpy(report[0..cut], held.historical.read().receipts);
    report[cut] = held.current.read().receipt(9001).?;
    const bytes = try std.json.Stringify.valueAlloc(a, report[0 .. cut + 1], .{});
    defer a.free(bytes);
    try std.Io.File.stdout().writeStreamingAll(t.io, bytes);
}

fn forkChecks(comptime P: type, comptime init: type, base: Dir, exe: []const u8, comptime cut: usize) !void {
    const a = t.allocator;
    const Store = volume.ForRestored(P, init);
    const before = try sourceState(base, "orders");
    const original = try custody(base, "orders-owner");
    defer original.close(t.io);
    const alternate = try custody(base, "control-owner");
    defer alternate.close(t.io);
    const area = try privateDir(base, vault);
    defer area.close(t.io);
    const packages = try packageStates(area);
    const package = try privateDir(area, if (cut == 1) "first-copy" else "third-copy");
    defer package.close(t.io);
    const label = if (cut == 1) "one" else "three";
    try area.createDir(t.io, "fork-" ++ label, .fromMode(0o700));
    try area.createDir(t.io, "evidence-" ++ label, .fromMode(0o700));
    const book = try privateDir(area, "fork-" ++ label);
    defer book.close(t.io);
    const owner = try privateDir(area, "evidence-" ++ label);
    defer owner.close(t.io);
    var ledger: [cut + 1]P.Receipt = undefined;
    for (([_][]const u8{ "orders-first.json", "orders-second.json", "orders-third.json" })[0..cut], 0..) |name, i| ledger[i] = try retained(P, base, name);
    const source = ledger[0].database_sha;
    const empty = try forkFiles(book, owner);
    try t.expectError(error.Disabled, Store.restore(t.io, a, original, package, source, cut, book, owner, .{}));
    for ([_]?Dir{ null, alternate }) |bad| try t.expect(try Store.restore(t.io, a, bad, package, source, cut, book, owner, on) == .unverified);
    try t.expect(try Store.restore(t.io, a, original, package, source, 2, book, owner, on) == .unverified);
    try t.expectEqualDeep(empty, try forkFiles(book, owner));

    var opened = try Store.restore(t.io, a, original, package, source, cut, book, owner, on);
    try t.expect(opened == .ready);
    const writer = &opened.ready;
    defer writer.deinit();
    var initial = try writer.read(a);
    defer initial.deinit();
    try t.expect(initial.status == .confirmed);
    try checkRestored(initial, cut, 0);
    try t.expectEqualDeep(ledger[0..cut], initial.historical.read().receipts);
    const target = initial.current.read().base.database_sha;
    const after_create = try forkFiles(book, owner);
    try t.expectEqual(2, try count(book));
    try t.expectEqual(1, try count(owner));
    const first_parts = [_]P.Part{
        .{ .line = .{ .order = 93017, .number = 2, .cents = -80 } },
        .{ .order = .{ .id = 93017, .total = 420 } },
        .{ .line = .{ .order = 93017, .number = 1, .cents = 500 } },
    };
    var changed = first_parts;
    changed[0].line.cents = -100;
    changed[2].line.cents = 520;
    for ([_][32]u8{ source, target }) |domain| {
        const result = try writer.submit(a, domain, 1207, &first_parts);
        try t.expect(result == .historical);
        try t.expectEqualDeep(ledger[0], result.historical);
        try t.expect(try writer.submit(a, domain, 1207, &changed) == .conflict);
    }
    const later = [_]P.Part{
        .{ .order = .{ .id = 12, .total = -137 } },
        .{ .line = .{ .order = 12, .number = 1, .cents = -137 } },
    };
    const second_receipt = try retained(P, base, "orders-second.json");
    const after_cutoff = try writer.submit(a, source, second_receipt.request.number, &later);
    if (cut == 1) try t.expect(after_cutoff == .wrong_database) else try t.expectEqualDeep(second_receipt, after_cutoff.historical);
    const parts = [_]P.Part{
        .{ .order = .{ .id = 315, .total = 250 } },
        .{ .line = .{ .order = 315, .number = 2, .cents = -50 } },
        .{ .line = .{ .order = 315, .number = 1, .cents = 300 } },
    };
    try t.expect(try writer.submit(a, source, 9001, &parts) == .wrong_database);
    try t.expectEqualDeep(after_create, try forkFiles(book, owner));
    const sale = try writer.submit(a, target, 9001, &parts);
    try t.expect(sale == .published);
    ledger[cut] = sale.published;
    try t.expectEqual(target, ledger[cut].database_sha);
    try t.expectEqual(1, ledger[cut].generation);
    const saved = try forkFiles(book, owner);
    const again = try writer.submit(a, target, 9001, &.{ parts[2], parts[0], parts[1] });
    try t.expectEqualDeep(sale.published, again.original);
    var different = parts;
    different[1].line.cents = -40;
    different[2].line.cents = 290;
    try t.expect(try writer.submit(a, target, 9001, &different) == .conflict);
    try t.expect(try writer.submit(a, source, 9001, &parts) == .wrong_database);
    try t.expectEqualDeep(ledger[0], (try writer.submit(a, target, 1207, &first_parts)).historical);
    try t.expectEqualDeep(saved, try forkFiles(book, owner));
    try writer.closeForRestart(a);
    try t.expect(try writer.submit(a, target, 9001, &parts) == .unconfirmed);
    const sealed = try forkFiles(book, owner);
    try t.expectEqual(3, try count(book));
    try t.expectEqual(2, try count(owner));
    try t.expectError(error.NewRootRequired, Store.restore(t.io, a, original, package, source, cut, book, owner, on));
    const expected = try std.json.Stringify.valueAlloc(a, &ledger, .{});
    defer a.free(expected);
    const actual = try a.alloc(u8, expected.len);
    defer a.free(actual);
    for (0..2) |_| {
        var env = std.process.Environ.Map.init(a);
        defer env.deinit();
        try env.put("SA_DB_TEST_INPUT_MODE", restored_mode);
        var child = try std.process.spawn(t.io, .{ .argv = &.{exe}, .environ_map = &env, .cwd = .{ .dir = area }, .stdin = .pipe, .stdout = .pipe });
        const pipe = child.stdin.?;
        try pipe.writeStreamingAll(t.io, &target);
        try pipe.writeStreamingAll(t.io, &.{cut});
        pipe.close(t.io);
        child.stdin = null;
        const received = receive(child.stdout.?, actual);
        const term = try child.wait(t.io);
        if (!term.success()) return error.RestoredReaderFailed;
        try received;
        try t.expectEqualSlices(u8, expected, actual);
        try t.expectEqualDeep(sealed, try forkFiles(book, owner));
    }
    try checkRestored(initial, cut, 0);
    try t.expectEqualDeep(before, try sourceState(base, "orders"));
    try t.expectEqualDeep(packages, try packageStates(area));
}
