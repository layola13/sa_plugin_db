//! Static read-only command ABI, deliberately not a loader test. The same
//! callback as the interface fixture must consume the actual argument flags.
const std = @import("std");
const t = std.testing;
const fixture = @import("managed_authority_fixture.zig");
const init = @import("managed_init_authority.zig");
const sci = @import("sci/plugins.zig");
const types = @import("sci/plugins/plugin_types.zig");
const broker = @import("sci/plugins/broker_runtime.zig");
const api = @import("plugin_api");

const table = "Orders_2026";
const request = "SELECT TOTAL FROM Orders_2026 WHERE ID=?1";
const base = [_][]const u8{ table ++ ".manifest", table ++ ".meta.3" };
const second = [_][]const u8{ table ++ ".col0.1.dat", table ++ ".col1.1.dat" };
const row = base ++ second;
const selection = base ++ [_][]const u8{ table ++ ".col0.0.dat", table ++ ".col1.0.dat" } ++ second;
const live = selection ++ [_][]const u8{
    table ++ ".meta",         table ++ ".meta.4",
    table ++ ".tx.4.pending", table ++ ".tx.4.commit",
    table ++ ".wal",          table ++ ".write.lock",
};
const Case = struct {
    fd: i32,
    root: []const u8,
    mode: enum { status, row, checkpointed, current },
    omit: ?struct { side: enum { caller, policy }, name: []const u8 },
};

fn check(a: std.mem.Allocator, job: Case) !void {
    const owned = try fixture.directory(job.fd);
    try t.expectEqualStrings("owned-command-authority", std.fs.path.basename(job.root));
    const argv: []const [*:0]const u8 = switch (job.mode) {
        .status => &.{ "sa", "db", "status", table, "--checkpointed" },
        .row => &.{ "sa", "db", "row", table, "2", "--checkpointed" },
        .checkpointed => &.{ "sa", "db", "select", table, "--checkpointed", request, "--bind-i64=5001" },
        .current => &.{ "sa", "db", "select", table, "--current", request, "--bind-i64=5001" },
    };
    const leaves: []const []const u8 = switch (job.mode) {
        .status => &base,
        .row => &row,
        .checkpointed => &selection,
        .current => &live,
    };

    var args: std.ArrayList([*:0]const u8) = .empty;
    try args.appendSlice(a, argv);
    var reads: std.ArrayList([]const u8) = .empty;
    var policy: types.RuntimePermissionPolicy = .{ .has_manifest = true };
    defer policy.deinit(a);
    for (leaves) |leaf| {
        const skip = if (job.omit) |one| std.mem.eql(u8, leaf, one.name) else false;
        const path = try std.mem.concat(a, u8, &.{ "$PROJECT/", leaf });
        if (!skip or job.omit.?.side != .policy)
            try policy.fs_permissions.append(a, .{ .op = .read, .path = path });
        if (!skip or job.omit.?.side != .caller) {
            try reads.append(a, path);
            try args.append(a, (try a.printSentinel("--allow-read={s}", .{path}, 0)).ptr);
        }
    }
    try t.expectEqual(leaves.len - @as(usize, @intFromBool(job.omit != null and job.omit.?.side == .caller)), reads.items.len);
    try t.expectEqual(leaves.len - @as(usize, @intFromBool(job.omit != null and job.omit.?.side == .policy)), policy.fs_permissions.items.len);
    var runtime = try sci.Runtime.initWithAuthorization(a, .{ .project_root = job.root, .allow_read = reads.items });
    defer runtime.deinit();
    const host = &runtime.host_authorization;
    const bound = try fixture.directory(host.project_root_object.fd orelse return error.NoOwnedRoot);
    try t.expect(owned.ino == bound.ino and owned.mnt_id == bound.mnt_id and
        owned.dev_major == bound.dev_major and owned.dev_minor == bound.dev_minor);
    try t.expect(!host.dev_mode and !host.allow_read_declared and !host.allow_write_declared);
    try t.expectEqual(0, host.project_entries.entries.items.len);
    var scope = types.RuntimeBroker{ .allocator = a, .policy = &policy, .authorization = host };
    const ctx = api.Context{
        .allocator = a,
        .broker_abi_version = sci.broker_abi_version,
        .broker_call = broker.runtimeBrokerCall,
        .broker_ctx = &scope,
    };
    try init.checkCommand(a, &ctx, args.items, job.omit != null);
}

test "owned read command: descriptor to runtime broker with an ordinary pending order" {
    try fixture.run("owned-command-v1", Case, check);
}
