//! This source is copied ONLY into a disposable, workspace-declared test
//! plugin. No SDK operations or product commands. All reads use DB's
//! bounded helper; no path, fd, manifest or fabricated broker enters.
const std = @import("std");
const db = @import("plugin_api");
const command = "order-view-fixture";
const marker = "private-order-flat.identity";
const selector = "pilot.selected";
const g1 = [_][]const u8{ "pilot.g1.orders", "pilot.g1.details", "pilot.g1.orders.index", "pilot.g1.details.index", "pilot.g1.receipt" };
const g2 = [_][]const u8{ "pilot.g2.orders", "pilot.g2.details", "pilot.g2.orders.index", "pilot.g2.details.index", "pilot.g2.receipt" };
const Sha = std.crypto.hash.sha2.Sha256;
const Digest = [32]u8;
const Group = [5][]const u8;

fn digest(data: []const u8) Digest {
    var bytes: Digest = undefined;
    Sha.hash(data, &bytes, .{});
    return bytes;
}

const Reader = struct {
    context: *const db.Context,
    a: std.mem.Allocator,
    sum: Sha,

    fn leaf(self: *Reader, name: []const u8) ![]const u8 {
        const content = try db.projectLeafBytesLimited(self.context, self.a, name, 8192);
        self.sum.update(name);
        self.sum.update(&.{0});
        self.sum.update(&digest(content));
        return content;
    }

    fn group(self: *Reader, names: [5][]const u8) !Group {
        var result: Group = undefined;
        for (&result, names) |*content, name| content.* = try self.leaf(name);
        return result;
    }
};

fn read(ctx: *const db.Context, a: std.mem.Allocator, step: []const u8, tag: []const u8, expected: []const u8) ![]const u8 {
    // The independent test owner certifies the exact expected view:
    // named immutable groups, both original receipts, selector and book.
    // An operation-7-only plugin cannot issue this proof by itself.
    if (tag.len != 64 or expected.len != 64) return error.NoIdentity;
    const n: u8 = if (std.mem.eql(u8, step, "first")) 1 else if (std.mem.eql(u8, step, "second")) 2 else return error.NoIdentity;
    var owner: Digest = undefined;
    _ = try std.fmt.hexToBytes(&owner, tag);
    var r = Reader{ .context = ctx, .a = a, .sum = Sha.init(.{}) };
    r.sum.update("owned-observer.v1\x00");
    const identity = "private-order-flat.v1\n".* ++ std.fmt.bytesToHex(owner, .lower) ++ "\n".*;
    if (!std.mem.eql(u8, &identity, try r.leaf(marker))) return error.NoIdentity;
    const top = try r.leaf(selector);
    const first = try r.group(g1);
    const second: ?Group = if (n == 2) try r.group(g2) else null;
    const current = second orelse first;
    const wanted = try std.json.Stringify.valueAlloc(a, .{ .generation = n, .owner = owner, .receipt_sha = digest(current[4]) }, .{ .emit_strings_as_arrays = true });
    if (!std.mem.eql(u8, top, wanted)) return error.NoIdentity;
    const observed = std.fmt.bytesToHex(r.sum.finalResult(), .lower);
    if (!std.mem.eql(u8, &observed, expected)) return error.NoIdentity;
    return std.json.Stringify.valueAlloc(a, .{ .selection = top, .first = first, .second = second }, .{ .emit_strings_as_arrays = true });
}

fn handle(ctx: *const db.Context, argv: [*]const [*:0]const u8, len: usize, out: db.HostStream, _: db.HostStream, code: *u8) callconv(.c) u32 {
    if (len != 5 or !std.mem.eql(u8, std.mem.span(argv[1]), command)) return @backingInt(db.AbiStatus.unknown_command);
    // Keep allocation entirely inside the test DSO. Only the C broker
    // and stream callbacks cross module and optimization boundaries.
    var scratch: [256 * 1024]u8 = undefined;
    var arena = std.heap.FixedBufferAllocator.init(&scratch);
    const payload = read(ctx, arena.allocator(), std.mem.span(argv[2]), std.mem.span(argv[3]), std.mem.span(argv[4])) catch |err| {
        // Unsupported/denied cannot be distinguished by today's DB helper.
        // Neither status, nor an unavailable identity, is a data miss.
        code.* = switch (err) {
            error.AccessDenied => 1,
            error.NoIdentity => 2,
            else => 3,
        };
        return @backingInt(db.AbiStatus.ok);
    };
    const write = out.write_all orelse return @backingInt(db.AbiStatus.failed);
    code.* = 0;
    return write(out.ctx, payload.ptr, payload.len);
}

pub export const saasm_plugin_descriptor_v1: db.PluginDescriptor = .{
    .abi_version = db.abi_version,
    .descriptor_size = @sizeOf(db.PluginDescriptor),
    .name = command,
    .init = null,
    .prebuild = null,
    .postbuild = null,
    .handle_command = handle,
    .skills_ptr = &.{},
    .skills_len = 0,
};
