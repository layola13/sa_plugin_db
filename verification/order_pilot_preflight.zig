//! Test-only Linux authorization preflight. No DB/CLI entry point, no broker
//! dispatch, no file modification, not even opening the future writer lock.
const std = @import("std");
const t = std.testing;
const linux = std.os.linux;
const sci = @import("plugins");

// Use exactly the types carried by this SCI Runtime, without exporting an
// internal policy, copying its matcher or changing its caller defaults.
pub const Loaded = @typeInfo(@FieldType(@FieldType(sci.Runtime, "plugins"), "items")).pointer.child;
pub const Policy = @FieldType(Loaded, "permission_policy");
const Permission = @typeInfo(@FieldType(@FieldType(Policy, "fs_permissions"), "items")).pointer.child;
pub const Op = @FieldType(Permission, "op");
const Entry = @typeInfo(@FieldType(sci.RuntimeAuthorizationInput, "project_entries")).pointer.child;
pub const Grant = struct { leaf: []const u8, op: Op };
const Intent = enum { read, advance };
const Layer = enum { caller, policy };
const Setup = struct {
    kind: enum { owned_order_preflight_v1 },
    fd: i32,
    label: []const u8,
    owner: [32]u8,
    intent: Intent,
    caller: []const Grant,
    policy: []const Grant,
};
pub const Denied = struct { layer: Layer, grant: Grant };
pub const Checked = struct { intent: Intent, each_layer: usize, objects_read: usize, digest: [64]u8 };
const CheckOnly = struct {
    pub const Result = union(enum) { denied: Denied, checked: Checked };
    pub fn complete(_: std.mem.Allocator, _: *sci.Runtime, _: *const Policy, ready: Checked) !Result {
        return .{ .checked = ready };
    }
};

const marker = "private-order-pilot.identity";
const selector = "pilot.selected";
pub const selected = [_][]const u8{
    marker,                  selector,                 "pilot.g1.orders",  "pilot.g1.details",
    "pilot.g1.orders.index", "pilot.g1.details.index", "pilot.g1.receipt",
};

fn requirements(a: std.mem.Allocator, intent: Intent) ![]const Grant {
    var plan: std.ArrayList(Grant) = .empty;
    for (selected) |name| try plan.append(a, .{ .leaf = name, .op = .read });
    if (intent == .read) return plan.items;

    // Replace the existing selector, not the old images. No other removal.
    for ([_]Op{ .write, .create, .delete }) |op| try plan.append(a, .{ .leaf = selector, .op = op });
    for ([_]Op{ .read, .write }) |op| try plan.append(a, .{ .leaf = "pilot.write.lock", .op = op });
    for ([_][]const u8{
        "pilot.g2.orders",        "pilot.g2.details", "pilot.g2.orders.index",
        "pilot.g2.details.index", "pilot.g2.receipt",
    }) |name| {
        for ([_]Op{ .read, .write, .create }) |op| try plan.append(a, .{ .leaf = name, .op = op });
    }
    return plan.items;
}

// The owner supplies only exact subsets of this test's fixed object list.
// Never convert a free-form string into a grant or synthesize a missing one.
fn exact(plan: []const Grant, grant: Grant) !void {
    for (plan) |rule| {
        if (rule.op == grant.op and std.mem.eql(u8, rule.leaf, grant.leaf)) return;
    }
    return error.OutsideFixture;
}

fn directory(fd: i32) !linux.Statx {
    if (fd < 3) return error.NoOwnedRoot;
    var s: linux.Statx = undefined;
    while (true) {
        const status = linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true, .INO = true, .MNT_ID = true }, &s);
        switch (linux.errno(status)) {
            .INTR => continue,
            .SUCCESS => break,
            else => return error.NoOwnedRoot,
        }
    }
    if (!s.mask.TYPE or !s.mask.INO or !s.mask.MNT_ID or !linux.S.ISDIR(s.mode)) return error.NoOwnedRoot;
    return s;
}

// Each fixture builds its own bounded plan from fixed roles. Only the
// trusted harness supplies the two independent lists and an owned root.
pub fn inScope(a: std.mem.Allocator, setup: anytype, plan: []const Grant, comptime Next: type) !Next.Result {
    const owned = try directory(setup.fd);
    var reads: std.ArrayList([]const u8) = .empty;
    var writes: std.ArrayList([]const u8) = .empty;
    var entries: std.ArrayList(Entry) = .empty;
    for (setup.caller) |grant| {
        try exact(plan, grant);
        switch (grant.op) {
            .read => try reads.append(a, try std.mem.concat(a, u8, &.{ "$PROJECT/", grant.leaf })),
            .write => try writes.append(a, try std.mem.concat(a, u8, &.{ "$PROJECT/", grant.leaf })),
            .create => try entries.append(a, .{ .op = .create, .leaf = grant.leaf }),
            .delete => try entries.append(a, .{ .op = .delete, .leaf = grant.leaf }),
            else => return error.OutsideFixture,
        }
    }
    var runtime = try sci.Runtime.initWithAuthorization(a, .{
        .project_root = setup.label,
        .allow_read = reads.items,
        .allow_write = writes.items,
        .project_entries = entries.items,
    });
    defer runtime.deinit();
    const host = &runtime.host_authorization;
    const bound = try directory(host.project_root_object.fd orelse return error.NoOwnedRoot);
    if (bound.dev_major != owned.dev_major or bound.dev_minor != owned.dev_minor or
        bound.mnt_id != owned.mnt_id or bound.ino != owned.ino) return error.NoOwnedRoot;
    try t.expect(!host.dev_mode and !host.allow_read_declared and !host.allow_write_declared);
    try t.expectEqual(entries.items.len, host.project_entries.entries.items.len);

    // This second list stands for the test plugin's narrow manifest. It is
    // not the caller list and no installed plugin manifest is edited.
    var policy: Policy = .{ .has_manifest = true };
    defer policy.deinit(a);
    for (setup.policy) |grant| {
        try exact(plan, grant);
        try policy.fs_permissions.append(a, .{
            .op = grant.op,
            .path = try std.mem.concat(a, u8, &.{ "$PROJECT/", grant.leaf }),
        });
    }
    const root = host.effectiveProjectRoot();
    for (plan) |rule| {
        const label = try std.fs.path.join(a, &.{ root, rule.leaf });
        const permitted = switch (rule.op) {
            .read => try host.allowsRead(a, label),
            .write => try host.allowsWrite(a, label),
            .create => host.project_entries.permits(.create, rule.leaf),
            .delete => host.project_entries.permits(.delete, rule.leaf),
            else => return error.OutsideFixture,
        };
        if (!permitted) return .{ .denied = .{ .layer = .caller, .grant = rule } };
        if (!try policy.allowsFs(a, root, rule.op, label)) return .{ .denied = .{ .layer = .policy, .grant = rule } };
    }

    return Next.granted(a, &runtime, &policy, setup, plan.len);
}

fn Original(comptime Next: type) type {
    return struct {
        pub const Result = Next.Result;

        pub fn granted(a: std.mem.Allocator, runtime: *sci.Runtime, policy: *const Policy, setup: Setup, n: usize) !Result {
            // Only the seven current objects are ever read. No lookup of future
            // entries, readiness flag or lock. The fixture's marker is checked first.
            var sha = std.crypto.hash.sha2.Sha256.init(.{});
            for (selected, 0..) |leaf, i| {
                const bytes = try runtime.host_authorization.project_root_object.read(a, leaf);
                if (i == 0) {
                    const wanted = "private-order-pilot.v1\n".* ++ std.fmt.bytesToHex(setup.owner, .lower) ++ "\n".*;
                    if (!std.mem.eql(u8, &wanted, bytes)) return error.OutsideFixture;
                }
                sha.update(leaf);
                sha.update(&.{0});
                var hash: [32]u8 = undefined;
                std.crypto.hash.sha2.Sha256.hash(bytes, &hash, .{});
                sha.update(&hash);
            }
            // Both policies and the checked directory are still alive for the
            // optional compatibility check. Never hand a grant or FD to a plugin.
            return Next.complete(a, runtime, policy, .{
                .intent = setup.intent,
                .each_layer = n,
                .objects_read = selected.len,
                .digest = std.fmt.bytesToHex(sha.finalResult(), .lower),
            });
        }
    };
}

pub fn run(comptime opt: []const u8, comptime Next: type) !void {
    if (comptime @import("builtin").os.tag != .linux) return error.SkipZigTest;
    const opt_in = t.environ.getPosix("SA_DB_PILOT_TEST") orelse return error.NotEnabled;
    if (!std.mem.eql(u8, opt_in, opt)) return error.NotEnabled;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var input: [8192]u8 = undefined;
    var n: usize = 0;
    while (n < input.len) {
        n += std.Io.File.stdin().readStreaming(t.io, &.{input[n..]}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
    }
    if (n == input.len) return error.OutsideFixture;
    const setup = try std.json.parseFromSliceLeaky(Setup, a, input[0..n], .{});
    const output = try std.json.Stringify.valueAlloc(a, try inScope(a, setup, try requirements(a, setup.intent), Original(Next)), .{});
    try std.Io.File.stdout().writeStreamingAll(t.io, output);
}

test "owned order preflight: explicit rights for the whole plan before reading a single leaf" {
    try run("preflight-v1", CheckOnly);
}
