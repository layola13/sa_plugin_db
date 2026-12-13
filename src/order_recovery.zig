//! Internal, read-only recovery of a single marked private order directory.
//! The caller, not this module, must already own that directory and establish
//! the provenance of any retained confirmation prefix. No path strings,
//! owner messaging, syncing, mutation, inferred ACK or retry in this layer.
const std = @import("std");
const linux = std.os.linux;
const Dir = std.Io.Dir;
const Allocator = std.mem.Allocator;
const reader = @import("order_read_test.zig");
const t = std.testing;

pub const Domain = enum { private_order_publisher_v1 };
pub const marker = "private signed order test only\n";
pub const Id = struct { major: u32, minor: u32, inode: u64 };

pub fn identity(dir: Dir) !Id {
    const flags = linux.fcntl(dir.handle, linux.F.GETFL, 0);
    if (linux.errno(flags) != .SUCCESS or flags & (@as(usize, 1) << @bitOffsetOf(linux.O, "PATH")) == 0)
        return error.ExpectedPathOnlyDirectory;
    var st: linux.Statx = undefined;
    const rc = linux.statx(dir.handle, "", linux.AT.EMPTY_PATH, .{ .TYPE = true, .INO = true }, &st);
    if (linux.errno(rc) != .SUCCESS or !st.mask.TYPE or !st.mask.INO or !linux.S.ISDIR(st.mode))
        return error.DirectoryIdentityUnavailable;
    return .{ .major = st.dev_major, .minor = st.dev_minor, .inode = st.ino };
}

// This is a caller trust boundary, not a parser for an application's
// statement of its own success. It is never built by reading the selector.
pub fn TrustedPrefix(comptime P: type) type {
    return struct { root: Id, history: reader.History(P) };
}

// Both entry points use exactly the same marked directory and decoder.
// Neither lets a caller supply a different pair, selection or receipt.
fn decode(comptime P: type, comptime init: type, a: Allocator, root: Dir) !reader.Captured(P) {
    if (!@import("builtin").is_test) @compileError("internal order test domain only");
    const mark = try root.readFileAlloc(t.io, "test-only.fixture", a, .limited(128));
    if (!std.mem.eql(u8, marker, mark)) return error.DifferentDomain;
    return reader.openSelectedAt(P, init, a, root);
}

pub fn openBook(comptime P: type, comptime init: type, comptime Book: type, allocator: Allocator, root: Dir) !*Book {
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const selected = try decode(P, init, scratch.allocator(), root);
    return Book.fromSelected(allocator, &selected);
}

// The caller's existing arena pins the decoded selection for this session.
// The commit path uses native metadata directly, not an imported memory book.
pub fn openCurrent(comptime P: type, comptime init: type, comptime Tx: type, a: Allocator, root: Dir) !Tx {
    const selected = try decode(P, init, a, root);
    return selected.transaction(Tx);
}

pub fn openSnapshot(comptime P: type, comptime init: type, comptime Tx: type, allocator: Allocator, root: Dir) !Tx.Held {
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const current = try openCurrent(P, init, Tx, scratch.allocator(), root);
    return current.read().retain(allocator);
}

// Exactly one root and one borrowed current view. The observer gets no
// coordinator, write API, directory, durable reply, or original receipt.
// It must copy any data it wants to keep beyond the callback.
pub fn inspect(comptime P: type, comptime init: type, comptime Tx: type, allocator: Allocator, domain: Domain, root: Dir, prefix: ?TrustedPrefix(P), observer: anytype) !void {
    switch (domain) {
        .private_order_publisher_v1 => {},
    }
    const id = try identity(root);
    var snapshot = try openSnapshot(P, init, Tx, allocator, root);
    defer snapshot.deinit();
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const view = snapshot.read();
    const report = try reconcile(P, scratch.allocator(), id, view, prefix);
    try observer.observe(view, report);
}

const StartupRow = struct {
    generation: u64,
    request: u64,
    order: u64,
    cents: i64,
    lines: u64,
    status: enum { historical, confirmed, visible_unconfirmed },
};
pub const Inventory = struct {
    action: enum { stop, report_only } = .stop,
    state: enum { unavailable, visible_unconfirmed, reconciled } = .unavailable,
    writes_permitted: bool = false,
    replay: bool = false,
    database_sha: ?[64]u8 = null,
    selected_sha: ?[64]u8 = null,
    generation: ?u64 = null,
    covered_through: ?u64 = null,
    unconfirmed_cents: ?i64 = null,
    rows: []const StartupRow = &.{},
};

// A receipt for a different root or a prefix that does not match every
// selected decision carries no evidence. Even an exact match is report-only.
pub fn reconcile(comptime P: type, a: Allocator, bound: Id, selected: anytype, prefix: ?TrustedPrefix(P)) !Inventory {
    const proof = prefix orelse return .{};
    if (!std.meta.eql(bound, proof.root)) return .{};
    const base = selected.base;
    const retained = proof.history.records;
    const cutoff = retained.len;
    if (cutoff == 0 or cutoff > base.generation or selected.receipts.len != base.generation or base.generation > 3) return .{};
    if (!std.meta.eql(proof.history.selected_sha, retained[cutoff - 1].selected_sha)) return .{};
    for (selected.receipts[0..cutoff], retained) |actual, recorded| {
        if (!std.meta.eql(actual, recorded)) return .{};
    }
    const entries = try a.alloc(StartupRow, selected.receipts.len);
    var difference: i64 = 0;
    for (selected.receipts, entries, 1..) |r, *item, generation| {
        if (r.generation != generation or !std.mem.eql(u8, &r.database_sha, &base.database_sha)) return .{};
        const picked = selected.chosen(r.request.number) orelse return .{};
        if (!std.meta.eql(r, picked.record)) return .{};
        const cents = selected.orderCents(r.order_id) orelse return .{};
        if (generation > cutoff) difference = std.math.add(i64, difference, cents) catch return .{};
        item.* = .{
            .generation = r.generation,
            .request = r.request.number,
            .order = r.order_id,
            .cents = cents,
            .lines = r.lines,
            .status = if (generation == 1) .historical else if (generation <= cutoff) .confirmed else .visible_unconfirmed,
        };
    }
    // Compare the frontier ordinal, not counts or the net amount of the gap.
    return .{
        .action = if (cutoff == base.generation) .report_only else .stop,
        .state = if (cutoff == base.generation) .reconciled else .visible_unconfirmed,
        .database_sha = std.fmt.bytesToHex(base.database_sha, .lower),
        .selected_sha = std.fmt.bytesToHex(base.selected_sha, .lower),
        .generation = base.generation,
        .covered_through = cutoff,
        .unconfirmed_cents = difference,
        .rows = entries,
    };
}
