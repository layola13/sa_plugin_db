//! One Linux test-only publisher. An owned, marked throwaway directory and
//! three fixed slots, never a DB SDK path or a production durability protocol.
const std = @import("std");
const t = std.testing;
const Dir = std.Io.Dir;
const Allocator = std.mem.Allocator;
const reader = @import("order_read_test.zig");
const Owner = @import("order_directory_test.zig").Owner;
pub const Confirmation = enum { files, owner_directories };
const pinned = @import("pinned_wal.zig");
const commit = @import("order_commit.zig");
const Record = commit.Record;
const octets = commit.octets;
const recovery = @import("order_recovery.zig");
const marker = recovery.marker;

fn say(bytes: []const u8) !void {
    try std.Io.File.stdout().writeStreamingAll(t.io, bytes);
}
fn command() !u8 {
    var buffer: [1]u8 = undefined;
    if (try std.Io.File.stdin().readStreaming(t.io, &.{&buffer}) != 1) return error.ExpectedAction;
    return buffer[0];
}
fn json(a: Allocator, value: anytype) ![]const u8 {
    return std.json.Stringify.valueAlloc(a, value, .{});
}
fn child(dir: Dir, comptime name: []const u8) !Dir {
    return dir.openDir(t.io, name, .{ .follow_symlinks = false });
}
fn read(a: Allocator, dir: Dir, comptime leaf: []const u8) ![]const u8 {
    return dir.readFileAlloc(t.io, leaf ++ ".fixture", a, .limited(8192));
}
fn writeReceipt(a: Allocator, comptime label: []const u8, picked: anytype) !void {
    try say(label ++ " ");
    try say(try json(a, Record.from(picked.record)));
    try say("\n");
}

fn owned(a: Allocator) !Dir {
    const root = try child(std.Io.Dir.cwd(), "owned-order-publisher.v1");
    errdefer root.close(t.io);
    try t.expectEqualStrings(marker, try read(a, root, "test-only"));
    return root;
}

// Return physical signed values, not counts or values from an expected
// ledger. Re-read the retained bytes even after another process advances.
fn rows(a: Allocator, comptime width: usize, captured: anytype) ![][width]i64 {
    const data = try a.alloc([width]i64, @intCast(captured.meta.row_count));
    for (data, 0..) |*row, i| {
        for (row, captured.columns) |*cell, column| {
            cell.* = std.mem.readInt(i64, column.bytes[i * 8 ..][0..8], .little);
        }
    }
    return data;
}

fn view(a: Allocator, inputs: anytype) ![]const u8 {
    const records = inputs.receipts orelse return error.MissingHistory;
    const history = try a.alloc(Record, records.len);
    for (history, records) |*r, receipt| r.* = Record.from(receipt);
    return json(a, .{
        .generation = inputs.tip.base.generation,
        .selected_sha = octets(inputs.tip.base.selected_sha),
        .previous = history,
        .orders = try rows(a, 2, inputs.tip.orders),
        .details = try rows(a, 3, inputs.tip.details),
    });
}

pub fn observe(comptime P: type, comptime init: type, a: Allocator, hold: bool) !void {
    const root = try owned(a);
    defer root.close(t.io);
    const captured = try reader.openSelectedAt(P, init, a, root);
    if (hold) {
        try t.expectEqual(@as(u64, 2), captured.tip.base.generation);
        try say(try view(a, captured));
        try say("\n");
        if (try command() != 'v') return error.ExpectedAction;
    }
    try say(try view(a, captured));
    try say("\n");
}

// The normal synchronization points let the driver observe both stale
// preparations and actual exclusive lock contention without timing sleeps.
pub fn run(comptime P: type, comptime init: type, a: Allocator, number: u64, parts: []const P.Part) !void {
    if (comptime @import("builtin").os.tag != .linux) return error.SkipZigTest;
    const root = try owned(a);
    defer root.close(t.io);
    const start = try reader.openSelectedAt(P, init, a, root);
    // Rebuild the previously submitted request against a checked earlier
    // snapshot. This is not the lookup that grants permission to publish.
    const first = (if (number == 8305) start.seed else start.first) orelse return error.MissingFixture;
    const records = start.receipts orelse return error.MissingHistory;
    if (records.len == 0 or records[0].request.number != 8305) return error.OutsideFixture;
    const proof: P.Check = .{ .parent = first.base, .number = number, .prior = .checked_absent };
    var original = try P.materialize(t.allocator, proof, first.orders, first.details, parts);
    defer original.deinit();
    try say("prepared\n");
    if (try command() != 'g') return error.ExpectedAction;
    const file = pinned.lock(t.io, root.handle, "PrivateOrderPair", .nonblocking) catch |err| switch (err) {
        error.Locked => blk: {
            try say("busy\n");
            break :blk try pinned.lock(t.io, root.handle, "PrivateOrderPair", .blocking);
        },
        else => return err,
    };
    defer file.close(t.io);
    defer file.unlock(t.io);
    try say("owned\n");
    const action = try command();
    if (action == 'n') return say("cancelled\n");
    if (action != 'c' and action != 'r') return error.ExpectedAction;
    const current = try reader.openSelectedAt(P, init, a, root);
    const checked = current.lookup(number);
    switch (try original.reconcile(checked)) {
        .chosen => |picked| return writeReceipt(a, "chosen", picked),
        .reprepare => {
            try say("reprepare\n");
            // Ordinary stale submissions still stop at reprepare. Only the
            // explicit continuation can prepare again, never reuse the old
            // bytes. The writer stays owned throughout both checks.
            if (action != 'r') return;
            if (number != 8307 or current.tip.base.generation != 2 or try command() != 'c')
                return error.ExpectedAction;
            const latest = try reader.openSelectedAt(P, init, a, root);
            try t.expectEqualDeep(current.tip.base, latest.tip.base);
            const now = latest.lookup(number);
            try t.expect(try original.reconcile(now) == .reprepare);
            var replacement = try P.materialize(t.allocator, now, latest.tip.orders, latest.tip.details, parts);
            defer replacement.deinit();
            const old = original.view.pending;
            const new = replacement.view.pending;
            try t.expectEqualDeep(old.request, new.request);
            try t.expect(!std.meta.eql(old.decision_sha, new.decision_sha));
            const receipt = try commit.selectFilesForTest(P, init, a, root, latest, &replacement);
            const selected = try reader.openSelectedAt(P, init, a, root);
            try t.expectEqualDeep(receipt, (try original.reconcile(selected.lookup(number))).chosen);
            try writeReceipt(a, "published", receipt);
        },
        .candidate_current => {
            if (action != 'c') return error.ExpectedAction;
            var fresh = try P.materialize(t.allocator, checked, current.tip.orders, current.tip.details, parts);
            defer fresh.deinit();
            try original.view.pending.verify(checked, &fresh);
            const receipt = try commit.selectFilesForTest(P, init, a, root, current, &fresh);
            try writeReceipt(a, "published", receipt);
        },
    }
}

// Rehydrate one immutable, selected generation. Release all temporary
// decoder allocations before any caller can query or prepare with the book.
fn reopen(comptime P: type, comptime init: type, comptime Book: type, root: Dir) !*Book {
    return recovery.openBook(P, init, Book, t.allocator, root);
}

fn describe(a: Allocator, view_data: anytype) ![]const u8 {
    const order_count: usize = @intCast(view_data.base.orders.rows);
    const line_count: usize = @intCast(view_data.base.details.rows);
    const headers = try a.alloc(i64, order_count);
    const lines = try a.alloc(i64, line_count);
    for (headers, 0..) |*cents, i| {
        const id = std.mem.readInt(u64, view_data.orders.columns[0].bytes[i * 8 ..][0..8], .little);
        cents.* = view_data.orderCents(id) orelse return error.MissingOrder;
    }
    for (lines, 0..) |*cents, i| {
        const id = std.mem.readInt(u64, view_data.details.columns[0].bytes[i * 8 ..][0..8], .little);
        const line = std.mem.readInt(u64, view_data.details.columns[1].bytes[i * 8 ..][0..8], .little);
        cents.* = view_data.lineCents(id, line) orelse return error.MissingLine;
    }
    for (view_data.receipts) |r|
        try t.expectEqualDeep(r, view_data.receipt(r.request.number) orelse return error.MissingReceipt);
    // Derive absent probes from the selected rows, not a reserved ID.
    const first = std.mem.readInt(u64, view_data.orders.columns[0].bytes[0..8], .little);
    var absent_order: u64 = 1;
    while (absent_order <= order_count and view_data.orderCents(absent_order) != null) absent_order += 1;
    var absent_line: u64 = 1;
    while (absent_line <= line_count and view_data.lineCents(first, absent_line) != null) absent_line += 1;
    return std.json.Stringify.valueAlloc(a, .{
        .base = view_data.base,
        .orders = view_data.orders,
        .details = view_data.details,
        .receipts = view_data.receipts,
        .header_cents = headers,
        .line_cents = lines,
        .missing_header = view_data.orderCents(absent_order),
        .missing_line = view_data.lineCents(first, absent_line),
    }, .{ .emit_strings_as_arrays = true });
}

// This is just a lookup in one checked selection. Not selected is not a
// receipt of non-commit and never starts preparation or a write.
pub fn query(comptime P: type, comptime init: type, comptime Book: type, a: Allocator, id: u64) !void {
    const root = try owned(a);
    defer root.close(t.io);
    const owner = try Owner.attach(root);
    var snapshot = try recovery.openSnapshot(P, init, Book.Transaction, t.allocator, root);
    defer snapshot.deinit();
    const picked = snapshot.read().chosen(id) orelse return say("not_selected\n");
    switch (try commit.Evidence(P).verify(a, root, owner, picked)) {
        .historical => return writeReceipt(a, "historical", picked),
        .unconfirmed => return say("unconfirmed\n"),
        .confirmed => |proof| return writeReceipt(a, "confirmed", proof.chosen),
    }
}

// The test transport can format a result, never assemble a confirmation.
// Exercise exactly the same session and require one submission per session.
fn submitConfirmed(comptime P: type, comptime init: type, comptime Book: type, a: Allocator, root: Dir, id: u64, parts: []const P.Part) !void {
    const Session = commit.ForStore(P, init, Book.Transaction, Owner);
    var session = try Session.open(t.allocator, .private_order_publisher_v1, root, try Owner.attach(root));
    var open = true;
    defer if (open) session.close();
    const held = session.read();
    var original_view = try held.retain(t.allocator);
    defer original_view.deinit();
    const before = try describe(a, held);
    var result = try session.submit(id, parts);
    defer result.deinit();
    try t.expectError(error.SessionConsumed, session.submit(id, parts));
    try t.expectEqualStrings(before, try describe(a, held));
    try t.expectEqualStrings(before, try describe(a, session.read()));
    session.close();
    open = false;
    // Both the retained old snapshot and any returned new one must work
    // after releasing the entire originating decoder, drafts and session.
    try t.expectEqualStrings(before, try describe(a, original_view.read()));
    switch (result) {
        .published => |accepted| {
            const current = accepted.selected.read();
            try t.expectEqualDeep(accepted.proof.chosen, current.chosen(id) orelse return error.MissingReceipt);
            const after = try describe(a, current);
            {
                var fresh = try recovery.openSnapshot(P, init, Book.Transaction, t.allocator, root);
                defer fresh.deinit();
                try t.expectEqualStrings(after, try describe(a, fresh.read()));
            }
            try t.expectEqualStrings(after, try describe(a, accepted.selected.read()));
            try t.expectEqualStrings(before, try describe(a, original_view.read()));
            try t.expect(original_view.read().chosen(id) == null);
            try writeReceipt(a, "published", accepted.proof.chosen);
            try say(before);
            try say("\n");
            try say(after);
            try say("\n");
        },
        .original => |original| return writeReceipt(a, "original", original.proof.chosen),
        .historical => |picked| return writeReceipt(a, "historical", picked),
        inline else => |_, status| return say(@tagName(status) ++ "\n"),
    }
}

// File-only compatibility runs do not own any directory confirmation.
pub fn bridge(comptime P: type, comptime init: type, comptime Book: type, a: Allocator, number: ?u64, parts: []const P.Part, confirmation: Confirmation) !void {
    const root = try owned(a);
    defer root.close(t.io);
    if (confirmation == .owner_directories)
        return submitConfirmed(P, init, Book, a, root, number orelse return error.ExpectedRequest, parts);
    const book = try reopen(P, init, Book, root);
    defer book.destroy();
    const held = book.read();
    const before = try describe(a, held);
    const id = number orelse return say(before);
    // Imported roots cannot use the pure-memory original-result path.
    try t.expectError(error.ExternalSelectionOnly, book.prepare(id, parts, .complete));
    var draft = book.prepareHeld(id, parts, .complete) catch |err| switch (err) {
        error.RequestConflict => return say("conflict\n"),
        else => return err,
    };
    defer draft.deinit();
    if (draft == .chosen) return writeReceipt(a, "chosen", draft.chosen);
    try t.expectError(error.ExternalSelectionOnly, book.select(&draft.pending));
    const candidate = book.forPublisher(&draft.pending) catch |err| switch (err) {
        error.HistoryFull => return say("full\n"),
        else => return err,
    };

    const file = try pinned.lock(t.io, root.handle, "PrivateOrderPair", .nonblocking);
    defer file.close(t.io);
    defer file.unlock(t.io);
    const current = try reader.openSelectedAt(P, init, a, root);
    switch (try candidate.reconcile(current.lookup(id))) {
        .chosen => |picked| return writeReceipt(a, "chosen", picked),
        .reprepare => return say("reprepare\n"),
        .candidate_current => {},
    }
    const receipt = try commit.selectFilesForTest(P, init, a, root, current, candidate);
    const next = try reopen(P, init, Book, root);
    defer next.destroy();
    try t.expectEqualDeep(receipt, next.read().chosen(id) orelse return error.MissingReceipt);
    try t.expectEqualStrings(before, try describe(a, held));
    try t.expectEqualStrings(before, try describe(a, book.read()));
    try writeReceipt(a, "published", receipt);
    try say(before);
    try say("\n");
    try say(try describe(a, next.read()));
    try say("\n");
}

// Adapt the earlier test owner's synchronous answers to the same read-only
// inventory. Only records independently accepted by it may enter the prefix.
fn reconcileSelection(comptime P: type, a: Allocator, root: Dir, owner: Owner, selected: anytype) !recovery.Inventory {
    const base = selected.base;
    const cutoff = (try owner.cutoff(root, base.database_sha, base.generation, base.selected_sha)) orelse return .{};
    if (cutoff == 0 or cutoff > base.generation or selected.receipts.len != base.generation or base.generation > 3) return .{};
    const Source = commit.Evidence(P);
    const Finish = @import("order_coordinator.zig").ForOrder(P).WithEvidence(Source);
    var earlier: ?Source.Durable = null;
    var verified: [3]P.Receipt = undefined;
    for (selected.receipts, 1..) |r, generation| {
        const picked = selected.chosen(r.request.number) orelse return .{};
        switch (try commit.Evidence(P).verify(a, root, owner, picked)) {
            .historical => if (generation == 1) {
                verified[0] = picked.record;
            } else return .{},
            .confirmed => |proof| if (generation > 1 and generation <= cutoff) {
                // Only actual responses from the ordinary owner. An older
                // confirmed order cannot acknowledge a different request.
                if (earlier) |old| try t.expectError(error.DifferentReceiptEvidence, Finish.original(picked, old));
                verified[generation - 1] = (try Finish.original(picked, proof)).proof.chosen.record;
                earlier = proof;
            } else return .{},
            .unconfirmed => if (generation <= cutoff) return .{},
        }
    }
    const records = verified[0..@intCast(cutoff)];
    return recovery.reconcile(P, a, try recovery.identity(root), selected, .{
        .root = owner.root,
        .history = .{ .tag = .private_order_receipts_v1, .records = records, .selected_sha = records[records.len - 1].selected_sha },
    });
}

pub fn startup(comptime P: type, comptime init: type, comptime Book: type, a: Allocator) !void {
    const root = try owned(a);
    defer root.close(t.io);
    const owner = try Owner.attach(root);
    var snapshot = try recovery.openSnapshot(P, init, Book.Transaction, t.allocator, root);
    defer snapshot.deinit();
    const report = try reconcileSelection(P, a, root, owner, snapshot.read());
    try say(try json(a, report));
    try say("\n");
}

// Test adapter only. It receives one path-only DB directory capability and
// optionally two pre-opened, read-only evidence files retained by the test
// operator. No path from the database is used to find the evidence.
fn inherited(name: []const u8) !?i32 {
    const value = t.environ.getPosix(name) orelse return null;
    const fd = try std.fmt.parseInt(i32, value, 10);
    if (fd < 3) return error.UnknownFixture;
    return fd;
}

fn retainedBytes(a: Allocator, fd: i32) ![]const u8 {
    const linux = std.os.linux;
    const flags = linux.fcntl(fd, linux.F.GETFL, 0);
    if (linux.errno(flags) != .SUCCESS or flags & 3 != 0) return error.ExpectedReadOnlyEvidence;
    var st: linux.Statx = undefined;
    const rc = linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true, .SIZE = true }, &st);
    if (linux.errno(rc) != .SUCCESS or !st.mask.TYPE or !st.mask.SIZE or !linux.S.ISREG(st.mode) or
        st.size == 0 or st.size > 8192) return error.ExpectedBoundedEvidence;
    const data = try a.alloc(u8, @intCast(st.size));
    var pos: usize = 0;
    while (pos < data.len) {
        const n = linux.read(fd, data[pos..].ptr, data.len - pos);
        switch (linux.errno(n)) {
            .INTR => continue,
            .SUCCESS => if (n == 0) return error.IncompleteEvidence,
            else => return error.IncompleteEvidence,
        }
        pos += n;
    }
    return data;
}

pub fn inspectRoot(comptime P: type, comptime init: type, comptime Book: type, a: Allocator) !void {
    const root: Dir = .{ .handle = try inherited("SA_DB_TEST_SELECTED_FD") orelse return error.NoOwnedRoot };
    const binding = try inherited("SA_DB_TEST_BOUND_FD");
    const sealed = try inherited("SA_DB_TEST_CONFIRMED_FD");
    if ((binding == null) != (sealed == null)) return error.IncompleteEvidence;
    const prefix: ?recovery.TrustedPrefix(P) = if (binding) |fd| .{
        .root = try std.json.parseFromSliceLeaky(recovery.Id, a, try retainedBytes(a, fd), .{}),
        .history = try std.json.parseFromSliceLeaky(reader.History(P), a, try retainedBytes(a, sealed.?), .{}),
    } else null;
    const Observer = struct {
        allocator: Allocator,
        pub fn observe(self: @This(), current: Book.View, acknowledgement: recovery.Inventory) !void {
            const view_data = try describe(self.allocator, current);
            const evidence = try json(self.allocator, acknowledgement);
            try say("{\"current\":");
            try say(view_data);
            try say(",\"owner_evidence\":");
            try say(evidence);
            try say("}\n");
        }
    };
    try recovery.inspect(P, init, Book.Transaction, t.allocator, .private_order_publisher_v1, root, prefix, Observer{ .allocator = a });
}
