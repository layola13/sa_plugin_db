//! Read-only test adapter. No path arguments, SDK, product root selection,
//! fallback, write or publication. The private runner supplies the expected
//! pair digest separately from the freshly created synthetic input.
const std = @import("std");
const db = @import("table.zig");
const state = @import("order_state.zig");
const t = std.testing;
const Digest = [32]u8;
const Role = enum { orders, details };
const Member = struct {
    epoch: u64,
    rows: u64,
    schema_sha: []const u8,
    meta_sha: []const u8,
};
const Input = struct {
    tag: enum { private_order_input_v1 },
    book: enum { north, south },
    generation: u64,
    parent_sha: ?Digest,
    orders: Member,
    details: Member,
};

fn digest(bytes: []const u8) Digest {
    var out: Digest = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &out, .{});
    return out;
}
fn hex(expected: []const u8, bytes: []const u8) !Digest {
    const sha = digest(bytes);
    try t.expectEqualStrings(expected, &std.fmt.bytesToHex(sha, .lower));
    return sha;
}

const Reader = struct {
    dir: std.Io.Dir,
    a: std.mem.Allocator,

    fn read(self: Reader, comptime leaf: []const u8) ![]const u8 {
        return self.dir.readFileAlloc(t.io, leaf ++ ".fixture", self.a, .limited(8192));
    }

    // Metadata labels are checked, never followed. Each file we open has a
    // compile-time name under this test's one directory handle.
    fn capture(self: Reader, comptime P: type, comptime init: type, comptime role: Role, input: Input, base: *P.Base) !P.Capture {
        const pair = role == .details;
        const name = if (pair) "OrderLines_2026" else "Orders_2026";
        const leaves = if (pair) [_][]const u8{ "details.id", "details.line", "details.cents" } else [_][]const u8{ "orders.id", "orders.total" };
        const prefix = @tagName(role);
        const member = @field(input, prefix);
        const source = try self.read(prefix ++ ".meta");
        _ = try hex(member.meta_sha, source);
        const meta = try self.a.create(db.TableMeta);
        meta.* = try init.parse_meta(self.a, source, name);
        try t.expectEqual(member.epoch, meta.epoch);
        try t.expectEqual(member.rows, meta.row_count);
        try t.expect(member.rows <= 128 and meta.columns.len == leaves.len);
        const schema = try self.read(prefix ++ ".schema");
        const schema_sha = try hex(member.schema_sha, schema);
        // The schema compiler derives its table identifier from this logical
        // name. Only the fixed private fixture above was opened.
        const label = name ++ ".sadb-schema";
        try t.expectEqualStrings(label, meta.schema_path);
        const compiled = try init.compile(self.a, name, label, schema);
        try t.expectEqualDeep(compiled.columns, meta.columns);
        try t.expectEqual(compiled.max_rows, meta.max_rows);
        try t.expectEqual(compiled.row_bytes, meta.row_bytes);
        try t.expect(!meta.locked and meta.dicts.len == 0 and meta.blobs.len == 0);
        try t.expectEqualStrings(compiled.schema_hash, meta.schema_hash);
        try t.expect(meta.segments.len == 1 and meta.segments[0].files.len == leaves.len and meta.indexes.len == 1);
        try t.expect(meta.segments[0].id == 0 and meta.segments[0].rows == member.rows and meta.next_segment_id == 1);
        const cols = try self.a.alloc(db.RawColumnBytes, leaves.len);
        inline for (leaves, 0..) |key, i| {
            try t.expectEqualStrings(key ++ ".fixture", meta.segments[0].files[i].path);
            cols[i] = .{ .bytes = try self.read(key) };
            try t.expectEqual(member.rows * 8, cols[i].bytes.len);
            const file = meta.segments[0].files[i];
            try t.expect(file.bytes == cols[i].bytes.len and file.block_size == 0 and file.block_sha256.len == 0);
            _ = try hex(file.sha256, cols[i].bytes);
        }
        try t.expectEqualStrings(prefix ++ ".index.fixture", meta.indexes[0].path);
        const keys = try self.read(prefix ++ ".index");
        const index = meta.indexes[0];
        try t.expect(index.bytes == keys.len and index.unique and index.store_name == null);
        try t.expect(index.block_size == 0 and index.block_sha256.len == 0);
        try t.expectEqualStrings(if (pair) "u64_pair" else "u64", index.kind);
        try t.expect(index.column_index == 0 and index.column_index2 == (if (pair) @as(?u64, 1) else null));
        _ = try hex(index.sha256, keys);
        @field(base.*, prefix) = .{ .epoch = member.epoch, .rows = member.rows, .schema_sha = schema_sha };
        // Native preparation will independently check metadata and every
        // column and index digest, unique key and physical row position.
        return .{ .database_sha = base.database_sha, .selected_sha = base.selected_sha, .meta = meta, .columns = cols, .index = keys };
    }

    fn readPair(self: Reader, comptime P: type, comptime init: type, pinned: Digest) !Snapshot(P) {
        const bytes = try self.read("pair");
        try t.expectEqual(pinned, digest(bytes));
        const input = try std.json.parseFromSliceLeaky(Input, self.a, bytes, .{});
        try t.expect(input.generation <= 3);
        try t.expect((input.generation == 0) == (input.parent_sha == null));
        const owner = if (input.book == .north) "private-native-order-input.v1/north" else "private-native-order-input.v1/south";
        var base: P.Base = .{ .database_sha = digest(owner), .selected_sha = pinned, .generation = input.generation, .orders = undefined, .details = undefined };
        const orders = try self.capture(P, init, .orders, input, &base);
        const details = try self.capture(P, init, .details, input, &base);
        return .{ .south = input.book == .south, .base = base, .parent_sha = input.parent_sha, .orders = orders, .details = details };
    }
};

fn Snapshot(comptime P: type) type {
    return struct {
        south: bool,
        base: P.Base,
        parent_sha: ?Digest,
        orders: P.Capture,
        details: P.Capture,

        pub fn pair(self: *const @This()) state.ForOrder(P).Snapshot {
            return .{ .base = self.base, .orders = self.orders, .details = self.details };
        }
    };
}

fn checkStep(comptime P: type, allocator: std.mem.Allocator, prior: Snapshot(P), after: Snapshot(P), records: []const P.Receipt) !P.Candidate {
    if (records.len == 0) return error.MissingHistory;
    // Each preceding step already validated its own record in load().
    const head = state.ForOrder(P).Head{ .base = prior.base, .records = records[0 .. records.len - 1] };
    return state.ForOrder(P).reopen(allocator, head, prior.pair(), after.pair(), after.parent_sha orelse return error.UnknownParent, records);
}

pub fn Captured(comptime P: type) type {
    return struct {
        tip: Snapshot(P),
        seed: ?Snapshot(P) = null,
        first: ?Snapshot(P) = null,
        receipts: ?[]const P.Receipt = null,
        expected_decision: ?[]const u8 = null,

        // Only openSelectedAt identifies a complete, selected receipt chain.
        // Current-only views and independently specified input pins do not.
        parent: ?Snapshot(P) = null,
        selected: bool = false,

        // Only the owner-selected adapter can admit a transaction. Neither
        // a body-only view nor an independent fixture pin transfers that role.
        pub fn transaction(self: *const @This(), comptime Tx: type) !Tx {
            const records = self.receipts orelse return error.ReceiptUnavailable;
            if (!self.selected or records.len == 0 or records.len > 3 or records.len != self.tip.base.generation)
                return error.UnverifiedReceipt;
            return Tx.bind(try self.head(), self.tip.pair());
        }

        pub fn ownTip(self: *const @This(), allocator: std.mem.Allocator) !P.Candidate {
            const records = self.receipts orelse return error.ReceiptUnavailable;
            if (!self.selected or records.len == 0 or records.len != self.tip.base.generation)
                return error.UnverifiedReceipt;
            // Repeat just the final ordinary append so its immutable native
            // image belongs to the caller, never to temporary decoder memory.
            const before = self.parent orelse return error.UnknownParent;
            return checkStep(P, allocator, before, self.tip, records);
        }

        pub fn head(self: *const @This()) !state.ForOrder(P).Head {
            return .{ .base = self.tip.base, .records = self.receipts orelse return error.MissingHistory };
        }

        pub fn lookup(self: *const @This(), number: u64) P.Check {
            const pinned = self.head() catch return .{ .parent = self.tip.base, .number = number, .prior = .unavailable };
            return pinned.lookup(number);
        }
    };
}

// The only selector is a test-owned, fixed leaf. Open exactly one
// descriptor and one slot. Never choose latest participants separately.
pub fn openSelectedAt(comptime P: type, comptime init: type, a: std.mem.Allocator, cwd: std.Io.Dir) !Captured(P) {
    const Selector = struct {
        tag: enum { private_order_selector_v1 },
        slot: enum { first, next, third },
        selected_sha: Digest,
        history_sha: Digest,
    };
    const bytes = try cwd.readFileAlloc(t.io, "selected.fixture", a, .limited(2048));
    const selected = try std.json.parseFromSliceLeaky(Selector, a, bytes, .{});
    const slot = try cwd.openDir(t.io, @tagName(selected.slot), .{ .follow_symlinks = false });
    defer slot.close(t.io);
    const dir = try slot.openDir(t.io, "private-native-order-input.v1", .{ .follow_symlinks = false });
    defer dir.close(t.io);
    var inputs = try load(P, init, a, dir, selected.selected_sha, selected.history_sha);
    const expected: u64 = switch (selected.slot) {
        .first => 1,
        .next => 2,
        .third => 3,
    };
    try t.expectEqual(expected, inputs.tip.base.generation);
    inputs.selected = true;
    return inputs;
}

pub fn open(comptime P: type, comptime init: type, a: std.mem.Allocator) !Captured(P) {
    if (comptime @import("builtin").os.tag != .linux) return error.SkipZigTest;
    const mode = t.environ.getPosix("SA_DB_TEST_INPUT_MODE") orelse return error.SkipZigTest;
    if (std.mem.eql(u8, mode, "handoff")) return openSelectedAt(P, init, a, std.Io.Dir.cwd());
    const pinned = t.environ.getPosix("SA_DB_TEST_INPUT_SHA256") orelse return error.SkipZigTest;
    const dir = try std.Io.Dir.cwd().openDir(t.io, "private-native-order-input.v1", .{ .follow_symlinks = false });
    defer dir.close(t.io);
    var selected: Digest = undefined;
    try t.expectEqual(selected.len, (try std.fmt.hexToBytes(&selected, pinned)).len);
    const history: ?Digest = if (t.environ.getPosix("SA_DB_TEST_HISTORY_SHA256")) |pin| blk: {
        var sha: Digest = undefined;
        try t.expectEqual(sha.len, (try std.fmt.hexToBytes(&sha, pin)).len);
        break :blk sha;
    } else null;
    return load(P, init, a, dir, selected, history);
}

pub fn load(comptime P: type, comptime init: type, a: std.mem.Allocator, dir: std.Io.Dir, selected: Digest, history_pin: ?Digest) !Captured(P) {
    const reader = Reader{ .dir = dir, .a = a };
    const tip = try reader.readPair(P, init, selected);
    // A current-only reader has no authenticated history. It cannot infer
    // absence, even if every currently visible row is known to that reader.
    const history_sha = history_pin orelse return .{ .tip = tip };
    const raw = try reader.read("history");
    try t.expectEqual(history_sha, digest(raw));
    const history = try std.json.parseFromSliceLeaky(History(P), a, raw, .{});
    try t.expectEqual(selected, history.selected_sha);
    try t.expectEqual(tip.base.generation, history.records.len);
    var chain: [4]Snapshot(P) = undefined;
    chain[history.records.len] = tip;
    inline for ([_]usize{ 2, 1, 0 }) |i| {
        if (history.records.len > i) {
            const child = try dir.openDir(t.io, ([_][]const u8{ "seed", "first", "second" })[i], .{ .follow_symlinks = false });
            defer child.close(t.io);
            const source = Reader{ .dir = child, .a = a };
            chain[i] = try source.readPair(P, init, chain[i + 1].parent_sha orelse return error.UnknownParent);
            try t.expectEqual(i, chain[i].base.generation);
        }
    }
    for (0..history.records.len) |i| {
        var image = try checkStep(P, t.allocator, chain[i], chain[i + 1], history.records[0 .. i + 1]);
        image.deinit();
    }
    return .{ .tip = tip, .parent = if (history.records.len != 0) chain[history.records.len - 1] else null, .seed = chain[0], .first = if (history.records.len >= 1) chain[1] else null, .receipts = history.records, .expected_decision = t.environ.getPosix("SA_DB_TEST_DECISION_SHA256") };
}

pub fn History(comptime P: type) type {
    return struct { tag: enum { private_order_receipts_v1 }, selected_sha: Digest, records: []const P.Receipt };
}
