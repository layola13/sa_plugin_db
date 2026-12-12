//! One ordinary 1 -> 2 publication in a fresh, marked private Linux fixture.
//! The owner supplies the native memory pilot's already checked candidate.
//! No public entry, ability to choose paths, installation or recovery claim.
const std = @import("std");
const t = std.testing;
const gate = @import("order_pilot_preflight.zig");
const sci = @import("plugins");
const Allocator = std.mem.Allocator;
const Root = @FieldType(@FieldType(sci.Runtime, "host_authorization"), "project_root_object");
const Digest = [32]u8;
const Image = [4][]const u8; // order columns, detail columns, order index, detail index
const marker = "private-order-flat.identity";
const selector = "pilot.selected";
const lock_name = "pilot.write.lock";
const old_names = [_][]const u8{ "pilot.g1.orders", "pilot.g1.details", "pilot.g1.orders.index", "pilot.g1.details.index", "pilot.g1.receipt" };
const new_names = [_][]const u8{ "pilot.g2.orders", "pilot.g2.details", "pilot.g2.orders.index", "pilot.g2.details.index", "pilot.g2.receipt" };

const Receipt = struct {
    database_sha: Digest,
    decision_sha: Digest,
    generation: u64,
    headers: u64,
    lines: u64,
    order_id: u64,
    request: struct { content_sha: Digest, number: u64 },
    selected_sha: Digest,
};
const Decision = struct { digests: [4]Digest, parent: Digest, record: Receipt };
const Selection = struct { generation: u64, owner: Digest, receipt_sha: Digest };
const Proposal = struct { images: Image, parent: Digest, record: Receipt };
const Setup = struct {
    kind: enum { owned_flat_selection_v1 },
    fd: i32,
    label: []const u8,
    owner: Digest,
    caller: []const gate.Grant,
    policy: []const gate.Grant,
    proposal: ?Proposal,
};
const View = struct { current: Decision, first: Decision, images: Image, selection: Selection };

fn hash(bytes: []const u8) Digest {
    var d: Digest = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &d, .{});
    return d;
}
fn canonical(a: Allocator, val: anytype) ![]const u8 {
    return std.json.Stringify.valueAlloc(a, val, .{ .emit_strings_as_arrays = true });
}
fn stageName(a: Allocator, proposal: Proposal) ![]const u8 {
    return std.fmt.allocPrint(a, "pilot.stage.g2.r{d}", .{proposal.record.request.number});
}
fn requirements(a: Allocator, proposal: ?Proposal) ![]const gate.Grant {
    var plan: std.ArrayList(gate.Grant) = .empty;
    for ([_][]const u8{ marker, selector } ++ old_names ++ new_names) |name| {
        try plan.append(a, .{ .leaf = name, .op = .read });
    }
    const upload = proposal orelse return plan.items;
    for ([_]gate.Op{ .write, .create, .delete }) |op| try plan.append(a, .{ .leaf = selector, .op = op });
    for ([_]gate.Op{ .read, .write }) |op| try plan.append(a, .{ .leaf = lock_name, .op = op });
    for (new_names) |name| {
        for ([_]gate.Op{ .write, .create }) |op| try plan.append(a, .{ .leaf = name, .op = op });
    }
    const stage = try stageName(a, upload);
    for ([_]gate.Op{ .read, .write, .create, .delete }) |op| try plan.append(a, .{ .leaf = stage, .op = op });
    return plan.items;
}

fn readDocument(comptime T: type, a: Allocator, root: Root, name: []const u8) !T {
    const raw = try root.read(a, name);
    const data = try std.json.parseFromSliceLeaky(T, a, raw, .{});
    try t.expectEqualStrings(raw, try canonical(a, data));
    return data;
}
fn selected(a: Allocator, owner: Digest, item: Decision) !Selection {
    return .{ .generation = item.record.generation, .owner = owner, .receipt_sha = hash(try canonical(a, item)) };
}
fn readGroup(a: Allocator, root: Root, owner: Digest, generation: u64, images: *Image) !Decision {
    const names = if (generation == 1) old_names else new_names;
    const item = try readDocument(Decision, a, root, names[4]);
    try t.expectEqual(generation, item.record.generation);
    try t.expectEqual(owner, item.record.database_sha);
    try t.expect(item.record.headers == 1 and item.record.lines > 0 and item.record.lines <= 64);
    for (images, item.digests, names[0..4]) |*bytes, expected, name| {
        bytes.* = try root.read(a, name);
        try t.expectEqual(expected, hash(bytes.*));
    }
    return item;
}

fn checkSizes(images: Image, generation: u64, first_lines: u64, last_lines: u64) !void {
    const lines = first_lines + if (generation == 2) last_lines else 0;
    try t.expect(images[0].len == generation * 16 and images[2].len == images[0].len);
    try t.expect(images[1].len == lines * 24 and images[3].len == images[1].len);
}

// The single selector read fixes the view. An unselected higher generation
// cannot become visible simply by being complete, and missing access never
// means "no newer generation".
fn observe(a: Allocator, root: Root, owner: Digest) !View {
    const top = try readDocument(Selection, a, root, selector);
    try t.expectEqual(owner, top.owner);
    try t.expect(top.generation == 1 or top.generation == 2);
    var images: Image = undefined;
    const first = try readGroup(a, root, owner, 1, &images);
    try t.expectEqual(@as(Digest, @splat(0)), first.parent);
    var current = first;
    if (top.generation == 2) {
        current = try readGroup(a, root, owner, 2, &images);
        try t.expectEqual(hash(try canonical(a, try selected(a, owner, first))), current.parent);
        try t.expect(first.record.request.number != current.record.request.number);
    }
    try t.expectEqualDeep(top, try selected(a, owner, current));
    try checkSizes(images, top.generation, first.record.lines, current.record.lines);
    return .{ .current = current, .first = first, .images = images, .selection = top };
}

fn create(a: Allocator, root: Root, name: []const u8, data: []const u8) !std.Io.File {
    const dir: std.Io.Dir = .{ .handle = root.fd orelse return error.NoRoot };
    const file = try dir.createFile(t.io, name, .{ .exclusive = true, .truncate = false, .resolve_beneath = true });
    errdefer file.close(t.io);
    try file.writeStreamingAll(t.io, data);
    try t.expect(try root.stillSameLeaf(a, name, file.handle));
    try t.expectEqualStrings(data, try root.read(a, name));
    return file;
}

fn receive(bytes: []u8) !void {
    var n: usize = 0;
    while (n < bytes.len) n += try std.Io.File.stdin().readStreaming(t.io, &.{bytes[n..]});
}

const Trial = struct {
    pub const Result = union(enum) {
        denied: gate.Denied,
        observed: []const u8,
        published: []const u8,
        original: []const u8,
    };

    pub fn granted(a: Allocator, runtime: *sci.Runtime, _: *const gate.Policy, setup: Setup, count: usize) !Result {
        const root = runtime.host_authorization.project_root_object;
        const tag = "private-order-flat.v1\n".* ++ std.fmt.bytesToHex(setup.owner, .lower) ++ "\n".*;
        try t.expectEqualStrings(&tag, try root.read(a, marker));
        try t.expectEqual(@as(usize, if (setup.proposal == null) 12 else 31), count);
        const candidate = setup.proposal orelse return .{ .observed = try canonical(a, try observe(a, root, setup.owner)) };

        const lock: std.Io.File = .{
            .handle = try root.openDbRegular(a, lock_name, .lock),
            .flags = .{ .nonblocking = true },
        };
        defer lock.close(t.io);
        if (!try lock.tryLock(t.io, .exclusive)) return error.NotOwned;
        defer lock.unlock(t.io);
        try t.expect(try root.stillSameLeaf(a, lock_name, lock.handle));
        const prior = try observe(a, root, setup.owner);
        if (prior.selection.generation == 2) {
            // Only the matching complete request and decision can replay.
            try t.expectEqualDeep(prior.current.record, candidate.record);
            try t.expectEqual(prior.current.parent, candidate.parent);
            try t.expectEqualDeep(prior.images, candidate.images);
            return .{ .original = try canonical(a, prior) };
        }

        try t.expectEqual(hash(try canonical(a, prior.selection)), candidate.parent);
        try t.expectEqual(setup.owner, candidate.record.database_sha);
        try t.expect(candidate.record.generation == 2 and candidate.record.headers == 1);
        try t.expect(candidate.record.lines > 0 and candidate.record.lines <= 64);
        try t.expect(candidate.record.request.number != prior.first.record.request.number);
        try checkSizes(candidate.images, 2, prior.first.record.lines, candidate.record.lines);
        const stage_name = try stageName(a, candidate);
        for (new_names) |name| try t.expect(!try root.hasLeaf(a, name));
        try t.expect(!try root.hasLeaf(a, stage_name));

        const dst: std.Io.Dir = .{ .handle = root.fd orelse return error.NoRoot };
        const ref = try root.openDbRegular(a, selector, .read);
        defer _ = std.os.linux.close(ref);
        var next = Decision{ .parent = candidate.parent, .record = candidate.record, .digests = undefined };
        for (new_names[0..4], candidate.images, &next.digests) |leaf, bytes, *digest| {
            digest.* = hash(bytes);
            const file = try create(a, root, leaf, bytes);
            file.close(t.io);
        }
        const record = try create(a, root, new_names[4], try canonical(a, next));
        record.close(t.io);
        const top = try selected(a, setup.owner, next);
        const stage = try create(a, root, stage_name, try canonical(a, top));
        defer stage.close(t.io);
        var images: Image = undefined;
        try t.expectEqualDeep(next, try readGroup(a, root, setup.owner, 2, &images));
        try t.expectEqualDeep(candidate.images, images);
        try t.expectEqualDeep(prior, try observe(a, root, setup.owner));

        // Ordinary two-party handoff: the owner observes the old selection
        // from another process with all candidate files already complete.
        try std.Io.File.stdout().writeStreamingAll(t.io, "prepared\n");
        var proceed: [1]u8 = undefined;
        try receive(&proceed);
        if (proceed[0] != 'c') return error.ExpectedConfirmation;
        try t.expect(try root.stillSameLeaf(a, lock_name, lock.handle));
        try t.expect(try root.stillSameLeaf(a, selector, ref));
        try t.expect(try root.stillSameLeaf(a, stage_name, stage.handle));
        try t.expectEqualDeep(prior, try observe(a, root, setup.owner));
        try t.expectEqualDeep(next, try readGroup(a, root, setup.owner, 2, &images));
        try t.expectEqualDeep(candidate.images, images);
        try t.expectEqualDeep(top, try readDocument(Selection, a, root, stage_name));
        // The sole selection action. No DDL/table commit, no second selector.
        try dst.rename(stage_name, dst, selector, t.io);
        try t.expect(try root.stillSameLeaf(a, selector, stage.handle));
        const after = try observe(a, root, setup.owner);
        try t.expectEqualDeep(next, after.current);
        try t.expectEqualDeep(prior.first, after.first);
        try t.expectEqualDeep(candidate.images, after.images);
        return .{ .published = try canonical(a, after) };
    }
};

test "owned flat selection: exact per-request stage, one selector" {
    if (comptime @import("builtin").os.tag != .linux) return error.SkipZigTest;
    const opt = t.environ.getPosix("SA_DB_PILOT_TEST") orelse return error.NotEnabled;
    if (!std.mem.eql(u8, opt, "owned-flat-v1")) return error.NotEnabled;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var size: [4]u8 = undefined;
    try receive(&size);
    const n = std.mem.readInt(u32, &size, .little);
    if (n == 0 or n > 32768) return error.OutsideFixture;
    const input = try a.alloc(u8, n);
    try receive(input);
    const setup = try std.json.parseFromSliceLeaky(Setup, a, input, .{});
    const result = try gate.inScope(a, setup, try requirements(a, setup.proposal), Trial);
    try std.Io.File.stdout().writeStreamingAll(t.io, try std.json.Stringify.valueAlloc(a, result, .{}));
}
