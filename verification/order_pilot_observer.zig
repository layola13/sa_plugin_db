//! Linux harness for a private, source-staged command plugin. The owner
//! alone supplies an existing marked directory and expected view. No
//! handwritten lock, development mode or product CLI registration here.
const std = @import("std");
const t = std.testing;
const linux = std.os.linux;
const sci = @import("plugins");

pub const command = "order-view-fixture";
pub const roles = [_][]const u8{
    "private-order-flat.identity", "pilot.selected",
    "pilot.g1.orders",             "pilot.g1.details",
    "pilot.g1.orders.index",       "pilot.g1.details.index",
    "pilot.g1.receipt",            "pilot.g2.orders",
    "pilot.g2.details",            "pilot.g2.orders.index",
    "pilot.g2.details.index",      "pilot.g2.receipt",
};
pub const Omit = enum { none, marker, selector, origin, last_index, prior_only };
const Setup = struct {
    kind: enum { owned_observer_v1 },
    fd: i32,
    label: []const u8,
    owner: [32]u8,
    step: enum { stage, formal, first, second },
    omit: Omit = .none,
    pin: ?[32]u8 = null,
};

fn identity(fd: i32) !linux.Statx {
    if (fd < 3) return error.NoOwnedDirectory;
    var stat: linux.Statx = undefined;
    const rc = linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true, .INO = true, .MNT_ID = true }, &stat);
    if (linux.errno(rc) != .SUCCESS or !stat.mask.MNT_ID or !stat.mask.INO or !stat.mask.TYPE or !linux.S.ISDIR(stat.mode)) return error.NoOwnedDirectory;
    return stat;
}

pub fn open(a: std.mem.Allocator, fd: i32, label: []const u8, prior: bool, omit: Omit) !sci.Runtime {
    const held = try identity(fd);
    var grants: std.ArrayList([]const u8) = .empty;
    for (roles, 0..) |name, i| {
        if ((prior or omit == .prior_only) and i >= 7) continue;
        if ((omit == .marker and i == 0) or (omit == .selector and i == 1)) continue;
        if ((omit == .origin and i == 6) or (omit == .last_index and i == 10)) continue;
        try grants.append(a, try std.mem.concat(a, u8, &.{ "$PROJECT/", name }));
    }
    var runtime = try sci.Runtime.initWithAuthorization(a, .{ .project_root = label, .allow_read = grants.items });
    errdefer runtime.deinit();
    const host = &runtime.host_authorization;
    try t.expect(!host.dev_mode and !host.allow_read_declared and !host.allow_write_declared);
    try t.expectEqual(@as(usize, 0), host.project_entries.entries.items.len);
    const bound = try identity(host.project_root_object.fd orelse return error.NoOwnedDirectory);
    if (bound.dev_major != held.dev_major or bound.dev_minor != held.dev_minor or
        bound.ino != held.ino or bound.mnt_id != held.mnt_id) return error.NoOwnedDirectory;

    return runtime;
}

pub fn load(a: std.mem.Allocator, runtime: *sci.Runtime, label: []const u8, formal_check: bool) !void {
    const current = try std.fs.path.join(a, &.{ label, ".sa-cache/workspace-plugins/installed", command, "current" });
    if (formal_check) {
        // A separate runtime with no workspace declaration must make
        // its own decision. Never turn a formal refusal into success.
        try runtime.loadDirectory(current);
        try t.expectEqual(@as(usize, 0), runtime.plugins.items.len);
        try t.expectEqual(@as(usize, 1), runtime.diagnostics.items.len);
        try t.expect(std.mem.indexOf(u8, runtime.diagnostics.items[0].reason, "SA-PLUGIN-SANDBOX-NOT-ENFORCED") != null);
        return;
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
}

pub fn request(a: std.mem.Allocator, runtime: *sci.Runtime, step: []const u8, owner: [32]u8, expected: ?[32]u8) ![]const u8 {
    var bytes: [32768]u8 = undefined;
    var errors: [1024]u8 = undefined;
    var out = std.Io.Writer.fixed(&bytes);
    var err = std.Io.Writer.fixed(&errors);
    const book = std.fmt.bytesToHex(owner, .lower);
    const pin = std.fmt.bytesToHex(expected orelse @as([32]u8, @splat(0)), .lower);
    const status = try runtime.dispatchCommand(&.{ "sa", command, step, &book, if (expected == null) "none" else &pin }, &out, &err, false) orelse return error.NotHandled;
    try t.expectEqual(@as(usize, 0), err.buffered().len);
    if (status == 0) {
        try t.expect(out.buffered().len > 0);
        return a.dupe(u8, out.buffered());
    }
    // Only the harness reports these states. No business data may have
    // been delivered by the plugin, even on a denial of the last leaf.
    try t.expectEqual(@as(usize, 0), out.buffered().len);
    return switch (status) {
        1 => error.ReadRefused,
        2 => error.IdentityUnavailable,
        else => error.UnexpectedCode,
    };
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
    var runtime = try open(a, setup.fd, setup.label, setup.step == .first, setup.omit);
    defer runtime.deinit();
    try load(a, &runtime, setup.label, setup.step == .formal);
    const text = switch (setup.step) {
        .stage => "staged",
        .formal => "formal_unavailable",
        .first, .second => request(a, &runtime, @tagName(setup.step), setup.owner, setup.pin) catch |err| switch (err) {
            error.ReadRefused => "read_refused",
            error.IdentityUnavailable => "identity_unavailable",
            else => return err,
        },
    };
    return std.Io.File.stdout().writeStreamingAll(t.io, text);
}
