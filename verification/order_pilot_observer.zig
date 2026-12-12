//! Linux harness for a private, source-staged command plugin. The owner
//! alone supplies an existing marked directory and expected view. No
//! generated lock, development mode or product CLI registration here.
const std = @import("std");
const t = std.testing;
const linux = std.os.linux;
const sci = @import("plugins");

const command = "order-view-fixture";
const roles = [_][]const u8{
    "private-order-flat.identity", "pilot.selected",
    "pilot.g1.orders",             "pilot.g1.details",
    "pilot.g1.orders.index",       "pilot.g1.details.index",
    "pilot.g1.receipt",            "pilot.g2.orders",
    "pilot.g2.details",            "pilot.g2.orders.index",
    "pilot.g2.details.index",      "pilot.g2.receipt",
};
const Setup = struct {
    kind: enum { owned_observer_v1 },
    fd: i32,
    label: []const u8,
    owner: [32]u8,
    step: enum { stage, formal, first, second },
    omit: enum { none, origin, last_index, prior_only } = .none,
    pin: ?[32]u8 = null,
};

fn identity(fd: i32) !linux.Statx {
    if (fd < 3) return error.NoOwnedDirectory;
    var stat: linux.Statx = undefined;
    const rc = linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true, .INO = true, .MNT_ID = true }, &stat);
    if (linux.errno(rc) != .SUCCESS or !stat.mask.MNT_ID or !stat.mask.INO or !stat.mask.TYPE or !linux.S.ISDIR(stat.mode)) return error.NoOwnedDirectory;
    return stat;
}

test "order observer: workspace loader and read-only command dispatch" {
    if (comptime @import("builtin").os.tag != .linux) return error.SkipZigTest;
    const enabled = t.environ.getPosix("SA_DB_PILOT_TEST") orelse return error.NotEnabled;
    if (!std.mem.eql(u8, enabled, "workspace-observer-v1") or t.environ.getPosix("SA_PLUGIN_DEV") != null) return error.NotEnabled;
    const message = t.environ.getPosix("SA_DB_PILOT_SETUP") orelse return error.NotEnabled;
    if (message.len > 4096) return error.OutsideFixture;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const setup = try std.json.parseFromSliceLeaky(Setup, a, message, .{});
    const held = try identity(setup.fd);
    var grants: std.ArrayList([]const u8) = .empty;
    for (roles, 0..) |name, i| {
        if ((setup.step == .first or setup.omit == .prior_only) and i >= 7) continue;
        if ((setup.omit == .origin and i == 6) or (setup.omit == .last_index and i == 10)) continue;
        try grants.append(a, try std.mem.concat(a, u8, &.{ "$PROJECT/", name }));
    }
    var runtime = try sci.Runtime.initWithAuthorization(a, .{ .project_root = setup.label, .allow_read = grants.items });
    defer runtime.deinit();
    const host = &runtime.host_authorization;
    try t.expect(!host.dev_mode and !host.allow_read_declared and !host.allow_write_declared);
    try t.expectEqual(@as(usize, 0), host.project_entries.entries.items.len);
    const bound = try identity(host.project_root_object.fd orelse return error.NoOwnedDirectory);
    if (bound.dev_major != held.dev_major or bound.dev_minor != held.dev_minor or
        bound.ino != held.ino or bound.mnt_id != held.mnt_id) return error.NoOwnedDirectory;

    const current = try std.fs.path.join(a, &.{ setup.label, ".sa-cache/workspace-plugins/installed", command, "current" });
    if (setup.step == .formal) {
        // A separate runtime with no workspace declaration must make
        // its own decision. Never turn a formal refusal into success.
        try runtime.loadDirectory(current);
        try t.expectEqual(@as(usize, 0), runtime.plugins.items.len);
        try t.expectEqual(@as(usize, 1), runtime.diagnostics.items.len);
        try t.expect(std.mem.indexOf(u8, runtime.diagnostics.items[0].reason, "SA-PLUGIN-SANDBOX-NOT-ENFORCED") != null);
        return std.Io.File.stdout().writeStreamingAll(t.io, "formal_unavailable");
    }
    runtime.loadWorkspacePlugins();
    for (runtime.diagnostics.items) |d| std.debug.print("workspace diagnostic: {s}\n", .{d.reason});
    try t.expectEqual(@as(usize, 0), runtime.diagnostics.items.len);
    try t.expectEqual(@as(usize, 1), runtime.plugins.items.len);
    try t.expectEqual(@as(usize, 1), runtime.workspace_plugin_dirs.items.len);
    try t.expectEqualStrings(current, runtime.workspace_plugin_dirs.items[0]);
    try t.expectEqualStrings(command, runtime.commandClaimant(command) orelse return error.NotClaimed);
    const loaded = runtime.loadedPluginByName(command) orelse return error.NotLoaded;
    try t.expect(loaded.permission_policy.has_manifest);
    const manifest = loaded.permission_policy.fs_permissions.items;
    try t.expect(manifest.len == 12 or manifest.len == 11);
    for (manifest) |g| try t.expect(g.op == .read);
    if (setup.step == .stage) return std.Io.File.stdout().writeStreamingAll(t.io, "staged");

    var bytes: [32768]u8 = undefined;
    var errors: [1024]u8 = undefined;
    var out = std.Io.Writer.fixed(&bytes);
    var err = std.Io.Writer.fixed(&errors);
    const book = std.fmt.bytesToHex(setup.owner, .lower);
    const pin = std.fmt.bytesToHex(setup.pin orelse @as([32]u8, @splat(0)), .lower);
    const status = try runtime.dispatchCommand(&.{ "sa", command, @tagName(setup.step), &book, if (setup.pin == null) "none" else &pin }, &out, &err, false) orelse return error.NotHandled;
    try t.expectEqual(@as(usize, 0), err.buffered().len);
    if (status == 0) {
        try t.expect(out.buffered().len > 0);
        return std.Io.File.stdout().writeStreamingAll(t.io, out.buffered());
    }
    // Only the harness reports these states. No business data may have
    // been delivered by the plugin, even on a denial of the last leaf.
    try t.expectEqual(@as(usize, 0), out.buffered().len);
    return std.Io.File.stdout().writeStreamingAll(t.io, switch (status) {
        1 => "read_refused",
        2 => "identity_unavailable",
        else => return error.UnexpectedCode,
    });
}
