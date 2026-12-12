//! Source contract, not a plugin loader. A private Zig test root contains the
//! pinned DB and SCI sources side by side; neither checkout is modified.
//! No external inputs beyond the fixture owner's directory and case choices.
const std = @import("std");
const linux = std.os.linux;
const t = std.testing;
const sci = @import("sci/plugins.zig");
const types = @import("sci/plugins/plugin_types.zig");
const broker = @import("sci/plugins/broker_runtime.zig");
const api = @import("plugin_api");
const dispatch = @import("db/managed_dispatch.zig");
const prepared = @import("db/prepared_select.zig");
const view = @import("db/published_status.zig");

const table = "Orders_2026";
const query = "SELECT TOTAL FROM Orders_2026 WHERE ID=?1";
const checkpoint = [_][]const u8{
    table ++ ".manifest",   table ++ ".meta.3",
    table ++ ".col0.0.dat", table ++ ".col1.0.dat",
    table ++ ".col0.1.dat", table ++ ".col1.1.dat",
};
const current = checkpoint ++ [_][]const u8{
    table ++ ".meta",         table ++ ".meta.4",
    table ++ ".tx.4.pending", table ++ ".tx.4.commit",
    table ++ ".write.lock",   table ++ ".wal",
};
const Case = struct {
    fd: i32,
    root: []const u8,
    mode: enum { checkpointed, current },
    key: u64,
    omit: ?struct { side: enum { caller, policy }, name: []const u8 },
};

fn directory(fd: i32) !linux.Statx {
    if (fd < 3) return error.NoOwnedRoot;
    var s: linux.Statx = undefined;
    while (true) {
        const rc = linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true, .INO = true, .MNT_ID = true }, &s);
        switch (linux.errno(rc)) {
            .INTR => continue,
            .SUCCESS => break,
            else => return error.NoOwnedRoot,
        }
    }
    if (!s.mask.TYPE or !s.mask.INO or !s.mask.MNT_ID or !linux.S.ISDIR(s.mode)) return error.NoOwnedRoot;
    return s;
}

fn read(a: std.mem.Allocator, job: Case) !void {
    const owned = try directory(job.fd);
    try t.expectEqualStrings("owned-read-authority", std.fs.path.basename(job.root));
    const flag: []const u8 = if (job.mode == .current) "--current" else "--checkpointed";
    const value: []const u8 = switch (job.key) {
        301 => "--bind-i64=301",
        303 => "--bind-i64=303",
        399 => "--bind-i64=399",
        else => return error.OutsideFixture,
    };
    const route = try dispatch.classify(&.{ "sa", "db", "select", table, flag, query, value });
    const live = route == .select_current;
    try t.expect(route == .select_checkpointed or live);
    try t.expectEqual(job.mode == .current, live);

    // Separate exact grants; the host and plugin each get only the planned
    // read rights. In particular, no index, signal, entry or mutation grant.
    const plan: []const []const u8 = if (live) &current else &checkpoint;
    var reads: std.ArrayList([]const u8) = .empty;
    var policy: types.RuntimePermissionPolicy = .{ .has_manifest = true };
    defer policy.deinit(a);
    for (plan) |leaf| {
        const drop = if (job.omit) |skip| std.mem.eql(u8, leaf, skip.name) else false;
        if (!drop or job.omit.?.side != .caller)
            try reads.append(a, try std.mem.concat(a, u8, &.{ "$PROJECT/", leaf }));
        if (!drop or job.omit.?.side != .policy)
            try policy.fs_permissions.append(a, .{
                .op = .read,
                .path = try std.mem.concat(a, u8, &.{ "$PROJECT/", leaf }),
            });
    }
    try t.expectEqual(plan.len - @as(usize, @intFromBool(job.omit != null and job.omit.?.side == .caller)), reads.items.len);
    try t.expectEqual(plan.len - @as(usize, @intFromBool(job.omit != null and job.omit.?.side == .policy)), policy.fs_permissions.items.len);
    var runtime = try sci.Runtime.initWithAuthorization(a, .{ .project_root = job.root, .allow_read = reads.items });
    defer runtime.deinit();
    const host = &runtime.host_authorization;
    const bound = try directory(host.project_root_object.fd orelse return error.NoOwnedRoot);
    try t.expect(owned.ino == bound.ino and owned.mnt_id == bound.mnt_id and
        owned.dev_major == bound.dev_major and owned.dev_minor == bound.dev_minor);
    try t.expect(!host.dev_mode and !host.allow_read_declared and !host.allow_write_declared);
    try t.expectEqual(0, host.project_entries.entries.items.len);

    // Use the actual SCI implementation of both read operations, without
    // substituting a policy matcher, setting loader flags, or loading a DSO.
    var scope = types.RuntimeBroker{ .allocator = a, .policy = &policy, .authorization = host };
    const ctx = api.Context{
        .allocator = a,
        .broker_abi_version = sci.broker_abi_version,
        .broker_call = broker.runtimeBrokerCall,
        .broker_ctx = &scope,
    };
    var stmt = try prepared.Statement.init(a, query);
    defer stmt.deinit();
    try stmt.bind(1, .{ .integer = @intCast(job.key) });
    const reader = view.StatementReader{ .ctx = &ctx, .table_name = table, .current = live };
    if (job.omit != null) {
        try t.expectError(error.AccessDenied, stmt.json(&reader));
        try t.expect(stmt.phase == .failed and stmt.capture == null and stmt.offset == 0);
        return;
    }
    const bytes = try stmt.json(&reader);
    defer a.free(bytes);
    try std.Io.File.stdout().writeStreamingAll(t.io, bytes);
}

test "owned current read authority: both policies authorize the exact plan" {
    if (comptime @import("builtin").os.tag != .linux) return error.SkipZigTest;
    const opt = t.environ.getPosix("SA_DB_READ_CONTRACT") orelse return error.NotEnabled;
    try t.expectEqualStrings("owned-order-v1", opt);
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var line: [4096]u8 = undefined;
    var len: usize = 0;
    while (len < line.len) {
        len += std.Io.File.stdin().readStreaming(t.io, &.{line[len..]}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
    }
    if (len == line.len) return error.OutsideFixture;
    try read(a, try std.json.parseFromSliceLeaky(Case, a, line[0..len], .{}));
}
