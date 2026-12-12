//! Native commit protocol for the private three-generation order domain.
//! A caller lends one marked path-only root and its existing trusted directory
//! owner. The owner never supplies a record or chooses a path. Its callbacks
//! do not imply client delivery. No SDK linkage, broker or default DB path.
const std = @import("std");
const t = std.testing;
const Dir = std.Io.Dir;
const Allocator = std.mem.Allocator;
const reader = @import("order_read_test.zig");
const pinned = @import("pinned_wal.zig");
const recovery = @import("order_recovery.zig");
const space = "private-native-order-input.v1";
const Digest = [32]u8;

comptime {
    if (!@import("builtin").is_test) @compileError("private order commit test domain only");
}

fn hash(data: []const u8) Digest {
    var out: Digest = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &out, .{});
    return out;
}
// A digest must serialize as 32 numeric octets even if valid UTF-8.
pub fn octets(data: Digest) [32]u16 {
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

pub const Record = struct {
    database_sha: [32]u16,
    decision_sha: [32]u16,
    generation: u64,
    headers: u64,
    lines: u64,
    order_id: u64,
    request: struct { content_sha: [32]u16, number: u64 },
    selected_sha: [32]u16,
    pub fn from(source: anytype) Record {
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

// This is a private intermediate, never a positive result. Only the
// files-only comparison path may omit the directory owner.
fn Selection(comptime P: type) type {
    return struct { chosen: P.Chosen, selector: Digest };
}

fn selectPair(comptime P: type, comptime init: type, a: Allocator, root: Dir, current: anytype, candidate: *const P.Candidate, owner: anytype) !Selection(P) {
    const prior = current.receipts orelse return error.MissingHistory;
    const both = candidate.view;
    const plan = both.pending;
    const third = prior.len == 2;
    // Business keys and request numbers have no role in slot selection.
    if ((prior.len != 1 and !third) or current.tip.base.generation != prior.len or
        plan.next_generation != prior.len + 1)
        return error.OutsideFixture;
    try plan.verify(current.lookup(plan.request.number), candidate);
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
    const staged_match = try candidate.reconcile(staged.lookup(plan.request.number));
    if (staged_match != .chosen or !std.meta.eql(receipt, staged_match.chosen.record)) return error.UnverifiedReceipt;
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
    const expected: usize = 14 + 12 * @as(usize, @intCast(plan.next_generation));
    if (staging.synced != expected) return error.IncompletePlacement;
    const selector_sha = hash(selector);
    if (@TypeOf(owner) != @TypeOf(null)) try owner.staged(root, next, to, older, previous, second, staging.synced, selector_sha);
    try root.rename("pending.fixture", root, "selected.fixture", t.io);
    // Nothing fallible between selection and transfer to the confirmation
    // boundary. From here on every missing proof means an uncertain result.
    return .{ .chosen = .{ .record = receipt }, .selector = selector_sha };
}

// Existing visibility-only compatibility tests hold the same writer lock.
// They can inspect a selection; the return type carries no confirmation.
pub fn selectFilesForTest(comptime P: type, comptime init: type, a: Allocator, root: Dir, current: anytype, candidate: *const P.Candidate) !P.Chosen {
    const result = try selectPair(P, init, a, root, current, candidate, null);
    const after = try reader.openSelectedAt(P, init, a, root);
    const observed = try candidate.reconcile(after.lookup(result.chosen.record.request.number));
    if (observed != .chosen or !std.meta.eql(result.chosen, observed.chosen)) return error.UnverifiedReceipt;
    return observed.chosen;
}

pub fn Evidence(comptime P: type) type {
    return struct {
        const Durable = struct { chosen: P.Chosen };
        const Original = struct { proof: Durable };
        const Verified = union(enum) { historical, unconfirmed, confirmed: Durable };

        pub fn verify(a: Allocator, root: Dir, owner: anytype, picked: P.Chosen) !Verified {
            const r = picked.record;
            const raw = try json(a, Record.from(r));
            return switch (try owner.lookup(root, r.request.number, r.generation, hash(raw))) {
                .historical => if (r.generation == 1) .historical else error.UnverifiedReceipt,
                .unconfirmed => .unconfirmed,
                .confirmed => if (r.generation > 1) .{ .confirmed = .{ .chosen = picked } } else error.UnverifiedReceipt,
            };
        }
    };
}

// Neither the directory owner nor the selected store can acknowledge a
// submission alone. This session owns one held view for one request. The
// root and its attached owner must remain valid through close.
pub fn ForStore(comptime P: type, comptime init: type, comptime Book: type, comptime Owner: type) type {
    return struct {
        const Self = @This();
        const Proof = Evidence(P);
        pub const Result = union(enum) {
            published: struct { proof: Proof.Durable, selected: *Book },
            original: Proof.Original,
            historical: P.Chosen,
            busy,
            conflict,
            reprepare,
            full,
            unconfirmed,
            uncertain,

            pub fn deinit(result: *Result) void {
                if (result.* == .published) result.published.selected.destroy();
                result.* = undefined;
            }
        };

        allocator: Allocator,
        root: Dir,
        owner: Owner,
        held: *Book,
        submitted: bool = false,

        pub fn open(allocator: Allocator, domain: recovery.Domain, root: Dir, owner: Owner) !Self {
            switch (domain) {
                .private_order_publisher_v1 => {},
            }
            if (!std.meta.eql(try recovery.identity(root), owner.root)) return error.DifferentDirectory;
            return .{ .allocator = allocator, .root = root, .owner = owner, .held = try recovery.openBook(P, init, Book, allocator, root) };
        }
        pub fn close(self: *Self) void {
            self.held.destroy();
            self.* = undefined;
        }
        pub fn read(self: *const Self) Book.View {
            return self.held.read();
        }

        fn existing(self: *const Self, a: Allocator, picked: P.Chosen) !Result {
            return switch (try Proof.verify(a, self.root, self.owner, picked)) {
                .historical => .{ .historical = picked },
                .unconfirmed => .unconfirmed,
                .confirmed => |proof| .{ .original = .{ .proof = proof } },
            };
        }

        // No success branch is reachable by selection alone. The directory
        // barrier, complete independent reopen and exact owner receipt all
        // happen under the same writer ownership, in that order.
        fn confirm(self: *const Self, a: Allocator, choice: Selection(P)) !Result {
            try self.owner.selected(self.root, choice.selector);
            const next = try recovery.openBook(P, init, Book, self.allocator, self.root);
            errdefer next.destroy();
            const view = next.read();
            const expected = choice.chosen.record;
            if (view.base.generation != expected.generation or
                !std.meta.eql(view.base.selected_sha, expected.selected_sha) or
                !std.meta.eql(view.base.database_sha, expected.database_sha)) return error.DifferentSelection;
            const actual = view.chosen(expected.request.number) orelse return error.MissingReceipt;
            if (!std.meta.eql(choice.chosen, actual)) return error.UnverifiedReceipt;
            const evidence = try Proof.verify(a, self.root, self.owner, actual);
            if (evidence != .confirmed) return error.UnverifiedReceipt;
            return .{ .published = .{ .proof = evidence.confirmed, .selected = next } };
        }

        pub fn submit(self: *Self, id: u64, parts: []const P.Part) !Result {
            if (self.submitted) return error.SessionConsumed;
            self.submitted = true;
            var scratch = std.heap.ArenaAllocator.init(self.allocator);
            defer scratch.deinit();
            const a = scratch.allocator();
            var draft = self.held.prepareHeld(id, parts, .complete) catch |err| switch (err) {
                error.RequestConflict => return .conflict,
                else => return err,
            };
            defer draft.deinit();
            // A selected match is readable during an ongoing publication.
            // It is not an original receipt until the owner confirms it.
            if (draft == .chosen) return self.existing(a, draft.chosen);
            const candidate = self.held.forPublisher(&draft.pending) catch |err| switch (err) {
                error.HistoryFull => return .full,
                else => return err,
            };
            const file = pinned.lock(t.io, self.root.handle, "PrivateOrderPair", .nonblocking) catch |err| switch (err) {
                error.Locked => return .busy,
                else => return err,
            };
            defer file.close(t.io);
            defer file.unlock(t.io);
            const current = try reader.openSelectedAt(P, init, a, self.root);
            const checked = candidate.reconcile(current.lookup(id)) catch |err| switch (err) {
                error.RequestConflict => return .conflict,
                else => return err,
            };
            switch (checked) {
                .chosen => |picked| return self.existing(a, picked),
                .reprepare => return .reprepare,
                .candidate_current => {},
            }
            // Before creating any slot, prove the entire selected ancestry.
            for (current.receipts orelse return error.MissingHistory) |r| {
                const prior = try Proof.verify(a, self.root, self.owner, .{ .record = r });
                if (prior == .unconfirmed) return .unconfirmed;
            }
            const choice = try selectPair(P, init, a, self.root, current, candidate, self.owner);
            return self.confirm(a, choice) catch .uncertain;
        }
    };
}
