//! Linux compatibility check, not a writer. Exercise the DB read helper
//! through a real SCI command dispatch in this test executable. No library
//! from the filesystem is loaded and no new broker operation is registered.
const std = @import("std");
const t = std.testing;
const sci = @import("plugins");
const db = @import("plugin_api");
const gate = @import("order_pilot_preflight.zig");

const Snapshot = struct {
    digest: [64]u8,
    selector: []const u8,
    prior_receipt: []const u8,
};

// The synthetic plugin gets only SCI's command context. In particular, it
// does not receive the test owner's descriptor, label or permission lists.
fn readSet(ctx: *const sci.Context) !Snapshot {
    const callback: db.Context = .{
        .allocator = ctx.allocator,
        .host_version = ctx.host_version,
        .broker_abi_version = ctx.broker_abi_version,
        .broker_call = ctx.broker_call,
        .broker_ctx = ctx.broker_ctx,
    };
    var sha = std.crypto.hash.sha2.Sha256.init(.{});
    var selector: ?[]const u8 = null;
    var old: ?[]const u8 = null;
    for (gate.selected) |leaf| {
        const data = try db.projectLeafBytesLimited(&callback, ctx.allocator, leaf, 8192);
        if (std.mem.eql(u8, leaf, "pilot.selected")) selector = data;
        if (std.mem.eql(u8, leaf, "pilot.g1.receipt")) old = data;
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
        sha.update(leaf);
        sha.update(&.{0});
        sha.update(&digest);
    }
    return .{
        .digest = std.fmt.bytesToHex(sha.finalResult(), .lower),
        .selector = selector orelse return error.MissingSelection,
        .prior_receipt = old orelse return error.MissingReceipt,
    };
}

fn handle(ctx: *const sci.Context, _: [*]const [*:0]const u8, _: usize, out: sci.HostStream, _: sci.HostStream, code: *u8) callconv(.c) u32 {
    const fail = @backingInt(sci.AbiStatus.failed);
    const sink: *?Snapshot = @ptrCast(@alignCast(out.ctx orelse return fail));
    sink.* = readSet(ctx) catch return fail;
    code.* = 0;
    return @backingInt(sci.AbiStatus.ok);
}

fn observe(runtime: *sci.Runtime, policy: *const gate.Policy, checked: gate.Checked) !Snapshot {
    // Invoke the embedded descriptor only. The library reference is to
    // this executable itself. The policy and memory arena remain borrowed.
    var embedded: gate.Loaded = .{
        .path = "embedded-order-reader",
        .lib = .{ .inner = .{ .handle = std.c.dlopen(null, .{ .LAZY = true }) orelse return error.NoSelf } },
        .descriptor = .{
            .name = "owned-order-reader",
            .abi_version = sci.abi_version,
            .descriptor_size = @sizeOf(sci.PluginDescriptor),
            .init = null,
            .prebuild = null,
            .postbuild = null,
            .handle_command = handle,
            .skills_ptr = &.{},
            .skills_len = 0,
        },
        .permission_policy = policy.*,
    };
    defer embedded.lib.close();
    var result: ?Snapshot = null;
    var errors: [512]u8 = undefined;
    var stderr = std.Io.Writer.fixed(&errors);
    const code = try runtime.invokePluginCommand(&embedded, &.{"observe"}, false, .{ .ctx = &result, .write_all = null }, .{ .ctx = null, .write_all = null }, &stderr);
    if (code == null or code.? != 0 or stderr.buffered().len != 0) return error.ReadFailed;
    const snapshot = result orelse return error.ReadFailed;
    try t.expectEqualStrings(&checked.digest, &snapshot.digest);
    return snapshot;
}

const Compatibility = struct {
    pub const Result = union(enum) {
        denied: gate.Denied,
        observed: Snapshot,
        publisher_unavailable: struct { under_existing_lock: Snapshot },
    };

    pub fn complete(a: std.mem.Allocator, runtime: *sci.Runtime, policy: *const gate.Policy, checked: gate.Checked) !Result {
        const old = try observe(runtime, policy, checked);
        if (checked.intent == .read) return .{ .observed = old };

        // The trusted test owner can acquire only its pre-existing lock.
        // Do not call pinned_wal.lock: that API may create a missing lock.
        const root = runtime.host_authorization.project_root_object;
        const name = "pilot.write.lock";
        const file: std.Io.File = .{
            .handle = try root.openDbRegular(a, name, .lock),
            .flags = .{ .nonblocking = true },
        };
        defer file.close(t.io);
        if (!try file.tryLock(t.io, .exclusive)) return error.NotOwned;
        defer file.unlock(t.io);
        try t.expect(try root.stillSameLeaf(a, name, file.handle));
        const same = try observe(runtime, policy, checked);
        try t.expectEqualDeep(old, same);
        // The prior verification writer needs a different root, nested
        // slots and a named pending entry. No authorization for those
        // objects is derived from these flat grants. Never call it here.
        return .{ .publisher_unavailable = .{ .under_existing_lock = same } };
    }
};

test "owned order readback: issued receipts only, no publisher" {
    try gate.run("readback-v1", Compatibility);
}
