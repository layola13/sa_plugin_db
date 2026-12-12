//! Read-only test adapter. No path arguments, SDK, product root selection,
//! fallback, write or publication. The private runner supplies the expected
//! pair digest separately from the freshly created synthetic input.
const std = @import("std");
const db = @import("table.zig");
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
    known_requests: []const u64,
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
        const schema = try self.read(prefix ++ ".schema");
        const schema_sha = try hex(member.schema_sha, schema);
        // The schema compiler derives its table identifier from this logical
        // name. Only the fixed private fixture above was opened.
        const label = name ++ ".sadb-schema";
        try t.expectEqualStrings(label, meta.schema_path);
        const compiled = try init.compile(self.a, name, label, schema);
        try t.expectEqualDeep(compiled.columns, meta.columns);
        try t.expectEqual(compiled.max_rows, meta.max_rows);
        try t.expectEqualStrings(compiled.schema_hash, meta.schema_hash);
        try t.expect(meta.segments.len == 1 and meta.segments[0].files.len == leaves.len and meta.indexes.len == 1);
        const cols = try self.a.alloc(db.RawColumnBytes, leaves.len);
        inline for (leaves, 0..) |key, i| {
            try t.expectEqualStrings(key ++ ".fixture", meta.segments[0].files[i].path);
            cols[i] = .{ .bytes = try self.read(key) };
        }
        try t.expectEqualStrings(prefix ++ ".index.fixture", meta.indexes[0].path);
        const keys = try self.read(prefix ++ ".index");
        @field(base.*, prefix) = .{ .epoch = member.epoch, .rows = member.rows, .schema_sha = schema_sha };
        // Native preparation will independently check metadata and every
        // column and index digest, unique key and physical row position.
        return .{ .database_sha = base.database_sha, .selected_sha = base.selected_sha, .meta = meta, .columns = cols, .index = keys };
    }
};

fn Captured(comptime P: type) type {
    return struct {
        south: bool,
        observation: P.Check,
        orders: P.Capture,
        details: P.Capture,
        expected_decision: []const u8,
    };
}

pub fn open(comptime P: type, comptime init: type, a: std.mem.Allocator) !Captured(P) {
    if (comptime @import("builtin").os.tag != .linux) return error.SkipZigTest;
    const pinned = t.environ.getPosix("SA_DB_TEST_INPUT_SHA256") orelse return error.SkipZigTest;
    const expected = t.environ.getPosix("SA_DB_TEST_DECISION_SHA256") orelse return error.MissingFixture;
    const dir = try std.Io.Dir.cwd().openDir(t.io, "private-native-order-input.v1", .{ .follow_symlinks = false });
    defer dir.close(t.io);
    const reader = Reader{ .dir = dir, .a = a };
    const bytes = try reader.read("pair");
    const selected = try hex(pinned, bytes);
    const input = try std.json.parseFromSliceLeaky(Input, a, bytes, .{});
    try t.expect(input.generation <= 1);
    try t.expectEqual(input.generation, input.known_requests.len);
    if (input.generation == 1) try t.expectEqual(@as(u64, 8305), input.known_requests[0]);
    const number: u64 = if (input.generation == 0) 8305 else 8306;
    try t.expect(std.mem.indexOfScalar(u64, input.known_requests, number) == null);
    const owner = if (input.book == .north) "private-native-order-input.v1/north" else "private-native-order-input.v1/south";
    var base: P.Base = .{ .database_sha = digest(owner), .selected_sha = selected, .generation = input.generation, .orders = undefined, .details = undefined };
    const orders = try reader.capture(P, init, .orders, input, &base);
    const details = try reader.capture(P, init, .details, input, &base);
    return .{ .south = input.book == .south, .observation = .{ .parent = base, .number = number, .prior = .checked_absent }, .orders = orders, .details = details, .expected_decision = expected };
}
