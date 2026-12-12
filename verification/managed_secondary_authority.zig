//! Static ABI only. No test input can supply database filenames, grant paths,
//! SQL or index bytes. Every broker call goes to the pinned SCI runtime.
const std = @import("std");
const t = std.testing;
const api = @import("plugin_api");
const db = @import("db/plugin.zig");
const init = @import("managed_init_authority.zig");
const fixture = @import("managed_authority_fixture.zig");
const sci = @import("sci/plugins.zig");
const types = @import("sci/plugins/plugin_types.zig");
const broker = @import("sci/plugins/broker_runtime.zig");

const table = "Orders_2026";
const Case = struct {
    fd: i32,
    root: []const u8,
    epoch: u64,
    current: bool,
    miss: bool,
};

fn check(a: std.mem.Allocator, job: Case) !void {
    const owner = try fixture.directory(job.fd);
    try t.expectEqualStrings("owned-secondary-authority", std.fs.path.basename(job.root));
    if (job.epoch != 3 and job.epoch != 4) return error.OutsideFixture;
    const base = [_][]const u8{
        ".manifest",   if (job.epoch == 3) ".meta.3" else ".meta.4",
        ".col0.0.dat", ".col1.0.dat",
        ".col0.1.dat", ".col1.1.dat",
    };
    const all = base ++ [_][]const u8{
        ".meta",                                                  if (job.epoch == 3) ".meta.4" else ".meta.5",
        if (job.epoch == 3) ".tx.4.pending" else ".tx.5.pending", if (job.epoch == 3) ".tx.4.commit" else ".tx.5.commit",
        ".wal",                                                   ".write.lock",
    };
    const plan: []const []const u8 = if (job.current) &all else &base;
    var args: std.ArrayList([*:0]const u8) = .empty;
    try args.appendSlice(a, &.{
        "sa",                                               "db",                                        "select",                                             table,
        if (job.current) "--current" else "--checkpointed", "SELECT TOTAL FROM Orders_2026 WHERE ID=?1", if (job.miss) "--bind-i64=999" else "--bind-i64=303",
    });
    var policy: types.RuntimePermissionPolicy = .{ .has_manifest = true };
    defer policy.deinit(a);
    var reads: std.ArrayList([]const u8) = .empty;
    for (plan) |suffix| {
        const path = try std.mem.concat(a, u8, &.{ "$PROJECT/" ++ table, suffix });
        try reads.append(a, path);
        try policy.fs_permissions.append(a, .{ .op = .read, .path = path });
        try args.append(a, (try a.printSentinel("--allow-read={s}", .{path}, 0)).ptr);
    }
    try t.expectEqual(if (job.current) @as(usize, 12) else 6, reads.items.len);
    var runtime = try sci.Runtime.initWithAuthorization(a, .{ .project_root = job.root, .allow_read = reads.items });
    defer runtime.deinit();
    const host = &runtime.host_authorization;
    const bound = try fixture.directory(host.project_root_object.fd orelse return error.NoOwnedRoot);
    try t.expect(owner.ino == bound.ino and owner.mnt_id == bound.mnt_id and
        owner.dev_major == bound.dev_major and owner.dev_minor == bound.dev_minor);
    try t.expect(!host.dev_mode and !host.allow_read_declared and !host.allow_write_declared);
    try t.expectEqual(0, host.project_entries.entries.items.len);
    var scope = types.RuntimeBroker{ .allocator = a, .policy = &policy, .authorization = host };
    const ctx = api.Context{
        .allocator = a,
        .broker_abi_version = sci.broker_abi_version,
        .broker_call = broker.runtimeBrokerCall,
        .broker_ctx = &scope,
    };
    if (!job.current or job.epoch == 3) return init.checkCommand(a, &ctx, args.items, false);
    // An unsupported live view is neither a checkpoint fallback, a true
    // miss nor a refusal for lack of a grant.
    const command = db.saasm_plugin_descriptor_v1.handle_command orelse return error.NoCommand;
    var stdout = init.Capture{ .a = a };
    var stderr = init.Capture{ .a = a };
    var code: u8 = 255;
    const status = command(&ctx, args.items.ptr, args.items.len, stdout.stream(), stderr.stream(), &code);
    try t.expectEqual(@backingInt(api.AbiStatus.ok), status);
    try t.expectEqual(1, code);
    try t.expectEqual(0, stdout.bytes.items.len);
    try t.expect(std.mem.containsAtLeast(u8, stderr.bytes.items, 1, "current managed read unavailable"));
    try t.expect(!std.mem.containsAtLeast(u8, stderr.bytes.items, 1, "access denied"));
}

test "owned secondary metadata: static descriptor distinguishes unavailable from absent" {
    try fixture.run("owned-secondary-v1", Case, check);
}
