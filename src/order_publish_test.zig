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
const space = "private-native-order-input.v1";
const recovery = @import("order_recovery.zig");
const marker = recovery.marker;
const Digest = [32]u8;

fn say(bytes: []const u8) !void {
    try std.Io.File.stdout().writeStreamingAll(t.io, bytes);
}
fn command() !u8 {
    var buffer: [1]u8 = undefined;
    if (try std.Io.File.stdin().readStreaming(t.io, &.{&buffer}) != 1) return error.ExpectedAction;
    return buffer[0];
}
fn hash(data: []const u8) Digest {
    var out: Digest = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &out, .{});
    return out;
}
// A digest must serialize as 32 numeric octets even if valid UTF-8.
fn octets(data: Digest) [32]u16 {
    var out: [32]u16 = undefined;
    for (&out, data) |*slot, b| slot.* = b;
    return out;
}
fn json(a: Allocator, value: anytype) ![]const u8 {
    return std.json.Stringify.valueAlloc(a, value, .{});
}
fn child(dir: Dir, comptime name: []const u8) !Dir {
    return dir.openDir(t.io, name, .{ .follow_symlinks = false });
}
fn make(dir: Dir, comptime name: []const u8) !Dir {
    try dir.createDir(t.io, name, .default_dir);
    return child(dir, name);
}
fn read(a: Allocator, dir: Dir, comptime leaf: []const u8) ![]const u8 {
    return dir.readFileAlloc(t.io, leaf ++ ".fixture", a, .limited(8192));
}
// Count only successful file syncs on the exact new handles. This does
// not persist directory entries or the selector rename across power loss.
const Staging = struct {
    synced: usize = 0,

    fn write(self: *Staging, dir: Dir, comptime leaf: []const u8, bytes: []const u8) !void {
        {
            const file = try dir.createFile(t.io, leaf ++ ".fixture", .{ .exclusive = true });
            defer file.close(t.io);
            try file.writeStreamingAll(t.io, bytes);
            try file.sync(t.io);
        }
        self.synced += 1;
    }
};
fn copyPair(staging: *Staging, a: Allocator, from: Dir, to: Dir) !void {
    inline for (.{ "pair", "orders.schema", "orders.meta", "orders.id", "orders.total", "orders.index", "details.schema", "details.meta", "details.id", "details.line", "details.cents", "details.index" }) |leaf| {
        try staging.write(to, leaf, try read(a, from, leaf));
    }
}

const File = struct { bytes: u64, path: []const u8, sha256: [64]u8 };
const Field = struct { name: []const u8, stride: u32, ty: []const u8 };
const Member = struct { epoch: u64, meta_sha: [64]u8, rows: u64, schema_sha: []const u8 };

// Encode the same private canonical metadata as the independent row oracle.
// No logical label in the metadata is ever used as a file path.
fn writeMember(staging: *Staging, a: Allocator, from: Dir, to: Dir, comptime pair: bool, before: anytype, image: anytype) !Member {
    const prefix = if (pair) "details" else "orders";
    const leaves = if (pair) .{ "details.id", "details.line", "details.cents" } else .{ "orders.id", "orders.total" };
    const meta = before.meta;
    try staging.write(to, prefix ++ ".schema", try read(a, from, prefix ++ ".schema"));
    var fields: [leaves.len]Field = undefined;
    var files: [leaves.len]File = undefined;
    inline for (leaves, 0..) |leaf, i| {
        const col = meta.columns[i];
        fields[i] = .{ .name = col.name, .stride = col.stride, .ty = col.ty };
        const raw = image.columns[i].bytes;
        try staging.write(to, leaf, raw);
        files[i] = .{ .bytes = raw.len, .path = leaf ++ ".fixture", .sha256 = std.fmt.bytesToHex(hash(raw), .lower) };
    }
    const keys = image.index.entries;
    try staging.write(to, prefix ++ ".index", keys);
    const index = .{
        .bytes = keys.len,
        .column_index = image.index.column_index,
        .column_index2 = image.index.column_index2,
        .kind = image.index.kind,
        .name = meta.indexes[0].name,
        .path = prefix ++ ".index.fixture",
        .sha256 = std.fmt.bytesToHex(hash(keys), .lower),
        .unique = image.index.unique,
    };
    const epoch = try std.math.add(u64, meta.epoch, 1);
    const bytes = try json(a, .{
        .columns = fields,
        .epoch = epoch,
        .indexes = .{index},
        .locked = false,
        .magic = meta.magic,
        .max_rows = meta.max_rows,
        .next_segment_id = 1,
        .row_bytes = meta.row_bytes,
        .row_count = image.rows,
        .schema_hash = meta.schema_hash,
        .schema_path = meta.schema_path,
        .segments = .{.{ .files = files, .id = 0, .rows = image.rows }},
        .table_name = meta.table_name,
        .version = meta.version,
    });
    try staging.write(to, prefix ++ ".meta", bytes);
    return .{ .epoch = epoch, .meta_sha = std.fmt.bytesToHex(hash(bytes), .lower), .rows = image.rows, .schema_sha = meta.schema_hash };
}

const Record = struct {
    database_sha: [32]u16,
    decision_sha: [32]u16,
    generation: u64,
    headers: u64,
    lines: u64,
    order_id: u64,
    request: struct { content_sha: [32]u16, number: u64 },
    selected_sha: [32]u16,
    fn from(source: anytype) Record {
        return .{
            .database_sha = octets(source.database_sha),
            .decision_sha = octets(source.decision_sha),
            .generation = source.generation,
            .headers = source.headers,
            .lines = source.lines,
            .order_id = source.order_id,
            .request = .{ .content_sha = octets(source.request.content_sha), .number = source.request.number },
            .selected_sha = octets(source.selected_sha),
        };
    }
};

fn publish(comptime P: type, comptime init: type, a: Allocator, root: Dir, current: anytype, candidate: *const P.Candidate, owner: ?Owner) !P.Chosen {
    const prior = current.receipts orelse return error.MissingHistory;
    const both = candidate.view;
    const plan = both.pending;
    const third = prior.len == 2;
    // Business keys and request numbers have no role in slot selection.
    if ((prior.len != 1 and !third) or current.tip.base.generation != prior.len or
        plan.next_generation != prior.len + 1)
        return error.OutsideFixture;
    try plan.verify(current.lookup(plan.request.number), candidate);
    // Under the original writer lock, before creating even the next slot,
    // prove every prior decision. A cutoff cannot authorize a later append.
    if (owner) |trusted| {
        for (prior) |r| {
            const proof = try Evidence(P).verify(a, root, trusted, .{ .record = r });
            if (proof == .unconfirmed) return error.UnconfirmedParent;
        }
    }
    const slot = if (third) try child(root, "next") else try child(root, "first");
    defer slot.close(t.io);
    const from = try child(slot, space);
    defer from.close(t.io);
    const seed = try child(from, "seed");
    defer seed.close(t.io);
    const next = if (third) try make(root, "third") else try make(root, "next");
    defer next.close(t.io);
    const to = try make(next, space);
    defer to.close(t.io);
    const older = try make(to, "seed");
    defer older.close(t.io);
    const previous = try make(to, "first");
    defer previous.close(t.io);
    const second = if (third) try make(to, "second") else null;
    defer if (second) |dir| dir.close(t.io);
    var staging: Staging = .{};
    try copyPair(&staging, a, seed, older);
    if (third) {
        const first = try child(from, "first");
        defer first.close(t.io);
        try copyPair(&staging, a, first, previous);
        try copyPair(&staging, a, from, second.?);
    } else {
        try copyPair(&staging, a, from, previous);
    }
    const orders = try writeMember(&staging, a, from, to, false, current.tip.orders, both.orders);
    const details = try writeMember(&staging, a, from, to, true, current.tip.details, both.details);
    const pair = try json(a, .{
        .book = if (current.tip.south) @as([]const u8, "south") else "north",
        .details = details,
        .generation = plan.next_generation,
        .orders = orders,
        .parent_sha = octets(plan.parent.selected_sha),
        .tag = "private_order_input_v1",
    });
    try staging.write(to, "pair", pair);
    const selected = hash(pair);
    const receipt: P.Receipt = .{
        .database_sha = plan.parent.database_sha,
        .generation = plan.next_generation,
        .selected_sha = selected,
        .decision_sha = plan.decision_sha,
        .request = plan.request,
        .order_id = std.mem.readInt(u64, both.orders.columns[0].bytes[@as(usize, @intCast(plan.parent.orders.rows)) * 8 ..][0..8], .little),
        .headers = both.orders.rows - plan.parent.orders.rows,
        .lines = both.details.rows - plan.parent.details.rows,
    };
    var records: [3]Record = undefined;
    for (prior, 0..) |r, i| records[i] = Record.from(r);
    records[prior.len] = Record.from(receipt);
    const history = try json(a, .{
        .records = records[0 .. prior.len + 1],
        .selected_sha = octets(selected),
        .tag = "private_order_receipts_v1",
    });
    try staging.write(to, "history", history);
    const staged = try reader.load(P, init, a, to, selected, hash(history));
    try t.expectEqualDeep(receipt, (try candidate.reconcile(staged.lookup(plan.request.number))).chosen.record);
    const selector = try json(a, .{
        .history_sha = octets(hash(history)),
        .selected_sha = octets(selected),
        .slot = if (third) @as([]const u8, "third") else "next",
        .tag = "private_order_selector_v1",
    });
    try staging.write(root, "pending", selector);
    const before = try reader.openSelectedAt(P, init, a, root);
    try plan.verify(before.lookup(plan.request.number), candidate);
    // 12 leaves for each historical pair (including the seed), then
    // 12 for the new pair, one complete history, one pending selector.
    try t.expectEqual(@as(usize, 14) + 12 * @as(usize, @intCast(plan.next_generation)), staging.synced);
    if (owner) |o| try o.staged(root, next, to, older, previous, second, staging.synced, hash(selector));
    try root.rename("pending.fixture", root, "selected.fixture", t.io);
    // Visibility is not a receipt. After selection a missing confirmation
    // can never be interpreted as a safe absence.
    if (owner) |o| o.selected(root, hash(selector)) catch return error.CommitUncertain;
    const after = try reader.openSelectedAt(P, init, a, root);
    const chosen_result = try candidate.reconcile(after.lookup(plan.request.number));
    try t.expectEqualDeep(receipt, chosen_result.chosen.record);
    return chosen_result.chosen;
}

// Only this test-only boundary can turn a selected record into a durable
// result. The independent owner has to recognize that exact root, request,
// generation and complete record digest, including the database and decision.
// A successful lookup never implies that the submitting client got a reply.
fn Evidence(comptime P: type) type {
    return struct {
        const Durable = struct { chosen: P.Chosen };
        const Original = struct { proof: Durable };
        const Verified = union(enum) { historical, unconfirmed, confirmed: Durable };

        fn verify(a: Allocator, root: Dir, owner: Owner, picked: P.Chosen) !Verified {
            const r = picked.record;
            const raw = try json(a, Record.from(r));
            return switch (try owner.lookup(root, r.request.number, r.generation, hash(raw))) {
                .historical => if (r.generation == 1) .historical else error.UnverifiedReceipt,
                .unconfirmed => .unconfirmed,
                .confirmed => if (r.generation > 1) .{ .confirmed = .{ .chosen = picked } } else error.UnverifiedReceipt,
            };
        }

        fn payload(a: Allocator, picked: P.Chosen) !void {
            try say(try json(a, Record.from(picked.record)));
            try say("\n");
        }

        // The files-only driver can report a selection, never an ACK.
        fn visible(a: Allocator, comptime kind: enum { chosen, published, historical }, picked: P.Chosen) !void {
            try say(@tagName(kind) ++ " ");
            try payload(a, picked);
        }

        fn confirmed(a: Allocator, proof: Durable) !void {
            try say("confirmed ");
            try payload(a, proof.chosen);
        }

        fn original(a: Allocator, result: Original) !void {
            try say("original ");
            try payload(a, result.proof.chosen);
        }

        fn existing(a: Allocator, root: Dir, owner: ?Owner, picked: P.Chosen, reading: bool) !void {
            const trusted = owner orelse return visible(a, .chosen, picked);
            switch (try verify(a, root, trusted, picked)) {
                .historical => return visible(a, .historical, picked),
                .unconfirmed => return say("unconfirmed\n"),
                .confirmed => |proof| if (reading) return confirmed(a, proof) else return original(a, .{ .proof = proof }),
            }
        }

        fn published(a: Allocator, root: Dir, owner: ?Owner, picked: P.Chosen) !void {
            const trusted = owner orelse return visible(a, .published, picked);
            // Reopen and confirm the exact receipt even after the sync barrier.
            const result = verify(a, root, trusted, picked) catch return error.CommitUncertain;
            if (result != .confirmed) return error.CommitUncertain;
            try say("published ");
            try payload(a, result.confirmed.chosen);
        }
    };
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
        .chosen => |picked| return Evidence(P).visible(a, .chosen, picked),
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
            const receipt = try publish(P, init, a, root, latest, &replacement, null);
            const selected = try reader.openSelectedAt(P, init, a, root);
            try t.expectEqualDeep(receipt, (try original.reconcile(selected.lookup(number))).chosen);
            try Evidence(P).visible(a, .published, receipt);
        },
        .candidate_current => {
            if (action != 'c') return error.ExpectedAction;
            var fresh = try P.materialize(t.allocator, checked, current.tip.orders, current.tip.details, parts);
            defer fresh.deinit();
            try original.view.pending.verify(checked, &fresh);
            const receipt = try publish(P, init, a, root, current, &fresh, null);
            try Evidence(P).visible(a, .published, receipt);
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
    const book = try reopen(P, init, Book, root);
    defer book.destroy();
    const picked = book.read().chosen(id) orelse return say("not_selected\n");
    return Evidence(P).existing(a, root, owner, picked, true);
}

// The only writer remains publish() above. Imported books are immutable
// projections, not memory selections and not independent per-table stores.
pub fn bridge(comptime P: type, comptime init: type, comptime Book: type, a: Allocator, number: ?u64, parts: []const P.Part, confirmation: Confirmation) !void {
    const root = try owned(a);
    defer root.close(t.io);
    const owner: ?Owner = switch (confirmation) {
        .files => null,
        .owner_directories => try Owner.attach(root),
    };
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
    if (draft == .chosen) return Evidence(P).existing(a, root, owner, draft.chosen, false);
    try t.expectError(error.ExternalSelectionOnly, book.select(&draft.pending));
    const candidate = book.forPublisher(&draft.pending) catch |err| switch (err) {
        error.HistoryFull => return say("full\n"),
        else => return err,
    };

    const file = pinned.lock(t.io, root.handle, "PrivateOrderPair", .nonblocking) catch |err| switch (err) {
        error.Locked => if (owner != null) return say("busy\n") else return err,
        else => return err,
    };
    defer file.close(t.io);
    defer file.unlock(t.io);
    const current = try reader.openSelectedAt(P, init, a, root);
    const check = current.lookup(id);
    switch (try candidate.reconcile(check)) {
        .chosen => |picked| return Evidence(P).existing(a, root, owner, picked, false),
        .reprepare => return say("reprepare\n"),
        .candidate_current => {},
    }
    const receipt = publish(P, init, a, root, current, candidate, owner) catch |err| switch (err) {
        error.UnconfirmedParent => return say("unconfirmed\n"),
        else => return err,
    };
    const next = try reopen(P, init, Book, root);
    defer next.destroy();
    try t.expectEqualDeep(receipt, next.read().chosen(id) orelse return error.MissingReceipt);
    try t.expectEqualStrings(before, try describe(a, held));
    try t.expectEqualStrings(before, try describe(a, book.read()));
    try Evidence(P).published(a, root, owner, receipt);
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
    var verified: [3]P.Receipt = undefined;
    for (selected.receipts, 1..) |r, generation| {
        const picked = selected.chosen(r.request.number) orelse return .{};
        switch (try Evidence(P).verify(a, root, owner, picked)) {
            .historical => if (generation == 1) {
                verified[0] = picked.record;
            } else return .{},
            .confirmed => |proof| if (generation > 1 and generation <= cutoff) {
                verified[generation - 1] = proof.chosen.record;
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
    const book = try reopen(P, init, Book, root);
    defer book.destroy();
    const report = try reconcileSelection(P, a, root, owner, book.read());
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
    try recovery.inspect(P, init, Book, t.allocator, .private_order_publisher_v1, root, prefix, Observer{ .allocator = a });
}
