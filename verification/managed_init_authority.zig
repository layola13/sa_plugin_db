//! Source-level ABI unit. No dynamic module, plugin installation or loader.
//! Only an owner-prepared schema and the one interface it generates are used.
const std = @import("std");
const t = std.testing;
const fixture = @import("managed_authority_fixture.zig");
const sci = @import("sci/plugins.zig");
const types = @import("sci/plugins/plugin_types.zig");
const entries = @import("sci/plugins/project_entry_grants.zig");
const broker = @import("sci/plugins/broker_runtime.zig");
const api = @import("plugin_api");
const db = @import("db/plugin.zig");

const schema = "Orders_2026.sadb-schema";
const output = "Orders_2026.sai";
const Op = types.FsPermissionOp;
const Case = struct {
    fd: i32,
    root: []const u8,
    mode: enum { stream, create, replace },
    omit: ?struct { side: enum { caller, policy }, op: Op },
};

pub const Capture = struct {
    bytes: std.ArrayList(u8) = .empty,
    a: std.mem.Allocator,

    pub fn stream(c: *Capture) api.HostStream {
        return .{ .ctx = c, .write_all = append };
    }

    fn append(raw: ?*anyopaque, data: [*]const u8, len: usize) callconv(.c) u32 {
        const capture: *Capture = @ptrCast(@alignCast(raw.?));
        capture.bytes.appendSlice(capture.a, data[0..len]) catch return @backingInt(api.AbiStatus.failed);
        return @backingInt(api.AbiStatus.ok);
    }
};

fn check(a: std.mem.Allocator, job: Case) !void {
    const owner = try fixture.directory(job.fd);
    try t.expectEqualStrings("owned-init-authority", std.fs.path.basename(job.root));
    const grants = [_]Op{ .read, .write, .create, .delete };
    const n: usize = switch (job.mode) {
        .stream => 1,
        .create => 3,
        .replace => 4,
    };
    var policy: types.RuntimePermissionPolicy = .{ .has_manifest = true };
    defer policy.deinit(a);
    var directory_grants: entries.Set = .{};
    defer directory_grants.deinit(a);
    var host_grants: sci.RuntimeAuthorizationInput = .{ .project_root = job.root };
    var args: std.ArrayList([*:0]const u8) = .empty;
    try args.appendSlice(a, &.{ "sa", "db", "init", schema });
    if (job.mode == .stream) try args.append(a, "--stdout");
    const first = args.items.len;
    for (grants[0..n]) |op| {
        const leaf = if (op == .read) @as([]const u8, schema) else output;
        const label = try std.mem.concat(a, u8, &.{ "$PROJECT/", leaf });
        const skip = if (job.omit) |m| m.op == op else false;
        if (!skip or job.omit.?.side != .policy)
            try policy.fs_permissions.append(a, .{ .op = op, .path = label });
        if (skip and job.omit.?.side == .caller) continue;
        const arg = try a.printSentinel("--allow-{s}={s}", .{ @tagName(op), label }, 0);
        try args.append(a, arg.ptr);
        switch (op) {
            .read => host_grants.allow_read = &.{"$PROJECT/" ++ schema},
            .write => host_grants.allow_write = &.{"$PROJECT/" ++ output},
            .create, .delete => try t.expect(try directory_grants.parseOption(a, arg)),
            else => return error.OutsideFixture,
        }
    }
    try t.expectEqual(n - @as(usize, @intFromBool(job.omit != null and job.omit.?.side == .caller)), args.items.len - first);
    try t.expectEqual(n - @as(usize, @intFromBool(job.omit != null and job.omit.?.side == .policy)), policy.fs_permissions.items.len);
    host_grants.project_entries = directory_grants.entries.items;
    var runtime = try sci.Runtime.initWithAuthorization(a, host_grants);
    defer runtime.deinit();
    const host = &runtime.host_authorization;
    const bound = try fixture.directory(host.project_root_object.fd orelse return error.NoOwnedRoot);
    try t.expect(owner.ino == bound.ino and owner.mnt_id == bound.mnt_id and
        owner.dev_major == bound.dev_major and owner.dev_minor == bound.dev_minor);
    try t.expect(!host.dev_mode and !host.allow_read_declared and !host.allow_write_declared);
    try t.expectEqual(directory_grants.entries.items.len, host.project_entries.entries.items.len);
    var scope = types.RuntimeBroker{ .allocator = a, .policy = &policy, .authorization = host };
    const ctx = api.Context{
        .allocator = a,
        .broker_abi_version = sci.broker_abi_version,
        .broker_call = broker.runtimeBrokerCall,
        .broker_ctx = &scope,
    };
    try checkCommand(a, &ctx, args.items, job.omit != null);
}

/// Keep the command ABI, both output streams and refusal assertions identical
/// for the ordinary interface and read-only descriptor tests.
pub fn checkCommand(a: std.mem.Allocator, ctx: *const api.Context, args: []const [*:0]const u8, denied: bool) !void {
    const desc = db.saasm_plugin_descriptor_v1;
    try t.expectEqual(api.abi_version, desc.abi_version);
    try t.expectEqual(@sizeOf(api.PluginDescriptor), desc.descriptor_size);
    var stdout: Capture = .{ .a = a };
    var stderr: Capture = .{ .a = a };
    var code: u8 = 255;
    const handle = desc.handle_command orelse return error.NoCommand;
    const status = handle(ctx, args.ptr, args.len, stdout.stream(), stderr.stream(), &code);
    try t.expectEqual(@backingInt(api.AbiStatus.ok), status);
    if (denied) {
        try t.expectEqual(1, code);
        try t.expectEqual(0, stdout.bytes.items.len);
        try t.expect(std.mem.containsAtLeast(u8, stderr.bytes.items, 1, "access denied"));
        return;
    }
    try t.expectEqual(0, code);
    try t.expectEqual(0, stderr.bytes.items.len);
    try std.Io.File.stdout().writeStreamingAll(t.io, stdout.bytes.items);
}

test "owned interface grants: real DB callback with both runtime policy sources" {
    try fixture.run("owned-init-v1", Case, check);
}
