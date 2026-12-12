//! Test-only single view decoder. No plugin, filesystem access or sandbox claim.
//! The host owns authorization and supplies a single checked, immutable view.
const std = @import("std");
const t = std.testing;

fn receive(bytes: []u8) !void {
    var n: usize = 0;
    while (n < bytes.len) n += try std.Io.File.stdin().readStreaming(t.io, &.{bytes[n..]});
}

fn send(data: []const u8) !void {
    try std.Io.File.stdout().writeStreamingAll(t.io, data);
}

fn word(bytes: *const [8]u8) u64 {
    return std.mem.readInt(u64, bytes, .little);
}

fn amount(bytes: *const [8]u8) i64 {
    return std.mem.readInt(i64, bytes, .little);
}

// One physical order and two lines in ascending line order. No SQL or paths.
fn matches(id: u64, image: *const [128]u8) bool {
    if (word(image[0..8]) != id) return false;
    if (word(image[64..72]) != id or word(image[72..80]) != 0) return false;
    inline for (0..2) |slot| {
        const key = 80 + 24 * slot;
        if (word(image[16 + 8 * slot ..][0..8]) != id) return false;
        if (word(image[32 + 8 * slot ..][0..8]) != slot + 1) return false;
        if (word(image[key..][0..8]) != id or word(image[key + 8 ..][0..8]) != slot + 1) return false;
        if (word(image[key + 16 ..][0..8]) != slot) return false;
    }
    const total = @as(i128, amount(image[48..56])) + amount(image[56..64]);
    return total == amount(image[8..16]);
}

test "owned companion schema: a single already verified view" {
    var hello: [24]u8 = undefined;
    try receive(&hello);
    const nonce = hello[8..24].*;
    if (!std.mem.eql(u8, hello[0..8], "PVREAD01"))
        return send(&("UNSUPPRT".* ++ nonce));
    try send(&("OKRDONLY".* ++ nonce));

    // Owner, selector digest, original receipt digest, request, order ID,
    // packed columns and both indexes. Only one fixed-size body is accepted.
    var binding: [32]u8 = undefined;
    var body: [240]u8 = undefined;
    try receive(&binding);
    try receive(&body);
    var computed: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(&(nonce ++ body), &computed, .{});
    const image = body[112..240];
    if (!std.meta.eql(binding, computed) or !matches(word(body[104..112]), image))
        return send(&("NORESULT".* ++ nonce));
    try send(&("VIEWONLY".* ++ nonce ++ binding ++ body[96..112].* ++ image[8..16].* ++ image[48..64].*));
}
