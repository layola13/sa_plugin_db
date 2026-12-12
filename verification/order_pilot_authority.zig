//! Test-only host acquisition, not a new broker operation or db command.
//! Inputs intentionally contain NO book, request, generation or digest.
const std = @import("std");
const t = std.testing;
const sci = @import("plugins");
const plugin = @import("order_pilot_observer.zig");
const native = @import("order_pilot_selection.zig");
const Allocator = std.mem.Allocator;
const Digest = [32]u8;
const Sha = std.crypto.hash.sha2.Sha256;
const Setup = struct {
    kind: enum { owned_authority_v1 },
    fd: i32,
    label: []const u8,
    step: enum { stage, formal, current, hold, confirm },
    omit: plugin.Omit = .none,
};

fn sha(data: []const u8) Digest {
    var out: Digest = undefined;
    Sha.hash(data, &out, .{});
    return out;
}

// This is the trusted test host's adapter to the existing native selector.
// As in SCI project_read_leaf, labels serve only the two authorizers. Read
// each named object once from SCI's own bound project directory. Retain it
// until command verification and any held-reader check have finished.
const Capture = struct {
    runtime: *sci.Runtime,
    data: [plugin.roles.len]?[]const u8 = @splat(null),

    pub fn read(self: *Capture, a: Allocator, name: []const u8) ![]const u8 {
        const pos = for (plugin.roles, 0..) |role, i| {
            if (std.mem.eql(u8, name, role)) break i;
        } else return error.UnexpectedRole;
        if (self.data[pos] != null) return error.SecondSelection;
        const host = &self.runtime.host_authorization;
        const book = host.project_root orelse return error.NoOwnedDirectory;
        const label = try std.fs.path.join(a, &.{ book, name });
        const loaded = self.runtime.loadedPluginByName(plugin.command) orelse return error.NotLoaded;
        if (!try loaded.permission_policy.allowsFs(a, book, .read, label)) return error.ManifestRefused;
        if (!try host.allowsRead(a, label)) return error.CallerRefused;
        const object = try host.project_root_object.read(a, name);
        if (object.len > 8192) return error.OutsideFixture;
        self.data[pos] = object;
        return object;
    }

    fn select(self: *Capture, a: Allocator) !Pinned {
        const marker = try self.read(a, plugin.roles[0]);
        const prefix = "private-order-flat.v1\n";
        if (marker.len != prefix.len + 65 or !std.mem.startsWith(u8, marker, prefix)) return error.Unmarked;
        var owner: Digest = undefined;
        _ = try std.fmt.hexToBytes(&owner, marker[prefix.len..][0..64]);
        const exact = prefix.* ++ std.fmt.bytesToHex(owner, .lower) ++ "\n".*;
        if (!std.mem.eql(u8, &exact, marker)) return error.Unmarked;
        // Same native capture/validation used by the private publisher:
        // selected generation, owner, parent, exact two-table and index
        // digests, receipts, widths. Never select using a directory listing.
        const view = try native.observe(a, self, owner);
        const first = view.selection.generation == 1;
        const count: usize = if (first) 7 else 12;
        var sum = Sha.init(.{});
        sum.update("owned-observer.v1\x00");
        for (plugin.roles, self.data, 0..) |role, maybe, i| {
            if (i >= count) {
                if (maybe != null) return error.FutureGroup;
                continue;
            }
            const content = maybe orelse return error.Unverified;
            sum.update(role);
            sum.update(&.{0});
            sum.update(&sha(content));
        }
        return .{ .generation = view.selection.generation, .owner = owner, .seal = sum.finalResult(), .selector_sha = sha(self.data[1].?) };
    }

    fn check(self: *const Capture, a: Allocator, pin: Pinned) ![]const u8 {
        // The DSO reads through SCI operation 7. Its own selector read is
        // corroboration only: disagreement cannot choose a second root.
        const out = try plugin.request(a, self.runtime, if (pin.generation == 1) "first" else "second", pin.owner, pin.seal);
        const Group = [5][]const u8;
        const Packet = struct { selection: []const u8, first: Group, second: ?Group };
        const reply = try std.json.parseFromSliceLeaky(Packet, a, out, .{});
        try t.expectEqualSlices(u8, self.data[1].?, reply.selection);
        for (reply.first, 2..) |bytes, i| try t.expectEqualSlices(u8, self.data[i].?, bytes);
        try t.expectEqual(pin.generation == 2, reply.second != null);
        if (reply.second) |group| for (group, 7..) |bytes, i| try t.expectEqualSlices(u8, self.data[i].?, bytes);
        return out;
    }
};

const Pinned = struct { generation: u64, owner: Digest, seal: Digest, selector_sha: Digest };

fn meet(signal: []const u8) !void {
    try std.Io.File.stdout().writeStreamingAll(t.io, signal);
    var go: [1]u8 = undefined;
    if (try std.Io.File.stdin().readStreaming(t.io, &.{&go}) != 1 or go[0] != 'v') return error.NoConfirmation;
}

fn run(a: Allocator, setup: Setup) ![]const u8 {
    var runtime = try plugin.open(a, setup.fd, setup.label, false, setup.omit);
    defer runtime.deinit();
    try plugin.load(a, &runtime, setup.label, setup.step == .formal);
    if (setup.step == .formal) return "formal_unavailable";
    if (setup.step == .stage) return "staged";
    var captured = Capture{ .runtime = &runtime };
    const pin = captured.select(a) catch |err| switch (err) {
        error.ManifestRefused => return "manifest_refused",
        error.CallerRefused => return "caller_refused",
        else => return err,
    };
    if (setup.step == .confirm) try meet("selected\n");
    const out = captured.check(a, pin) catch |err| switch (err) {
        error.IdentityUnavailable => return "identity_unavailable",
        else => return err,
    };
    if (setup.step == .hold) try meet("held\n");
    // Once held, deliver only the previously checked bytes. No call to
    // current storage here, even when a separate writer has since advanced.
    return std.json.Stringify.valueAlloc(a, .{
        .scope = if (setup.step == .hold) @as([]const u8, "held") else "current",
        .generation = pin.generation,
        .selector = std.fmt.bytesToHex(pin.selector_sha, .lower)[0..],
        .seal = std.fmt.bytesToHex(pin.seal, .lower)[0..],
        .payload = out,
    }, .{});
}

test "order authority: select and retain a workspace book" {
    if (comptime @import("builtin").os.tag != .linux) return error.SkipZigTest;
    const enabled = t.environ.getPosix("SA_DB_PILOT_TEST") orelse return error.NotEnabled;
    if (!std.mem.eql(u8, enabled, "workspace-authority-v1") or t.environ.getPosix("SA_PLUGIN_DEV") != null) return error.NotEnabled;
    const input = t.environ.getPosix("SA_DB_PILOT_SETUP") orelse return error.NotEnabled;
    if (input.len > 4096) return error.OutsideFixture;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const setup = try std.json.parseFromSliceLeaky(Setup, a, input, .{});
    return std.Io.File.stdout().writeStreamingAll(t.io, try run(a, setup));
}
