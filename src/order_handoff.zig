//! Owner-private Linux v1 clean-close evidence. The trusted, separately
//! provisioned directory is the authority. The SHA-256 is a consistency
//! check, not authentication of caller-supplied files. No secrets or keys
//! are read from the database and no read of a head creates a seal.
const std = @import("std");
const linux = std.os.linux;
const Sha = std.crypto.hash.sha2.Sha256;
const Digest = [32]u8;
pub const size = 256;
pub const pending = "sa-order-v1.pending-close";
const tag = "SAORDC01";

pub fn requirePrivate(fd: i32) !void {
    const uid = linux.geteuid();
    if (linux.getuid() != uid) return error.InvalidOwner;
    var st: linux.Statx = undefined;
    while (true) switch (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .UID = true, .MODE = true }, &st))) {
        .SUCCESS => break,
        .INTR => continue,
        else => return error.StorageUnavailable,
    };
    if (!st.mask.UID or !st.mask.MODE or st.uid != uid or st.mode & 0o077 != 0) return error.InvalidOwner;
}

pub fn name(buf: *[48]u8, generation: u64) ![]const u8 {
    return std.fmt.bufPrint(buf, "sa-order-v1.{d}.closed", .{generation});
}

fn put(bytes: []u8, at: usize, n: u64) void {
    std.mem.writeInt(u64, bytes[at..][0..8], n, .little);
}
fn location(bytes: []u8, at: usize, id: anytype) void {
    put(bytes, at, id.device_major);
    put(bytes, at + 8, id.device_minor);
    put(bytes, at + 16, id.mount);
    put(bytes, at + 24, id.inode);
}

// Domain-separated digest of EVERY field of each receipt, in order.
// No padding, pointers or assumptions about in-memory struct layout.
pub fn history(records: anytype) Digest {
    var h = Sha.init(.{});
    h.update("sa-db.order-complete-receipts.v1\x00");
    var field: [8]u8 = undefined;
    put(&field, 0, records.len);
    h.update(&field);
    for (records) |r| {
        for ([_]u64{ r.generation, r.request.number, r.order_id, r.headers, r.lines }) |n| {
            put(&field, 0, n);
            h.update(&field);
        }
        h.update(&r.database_sha);
        h.update(&r.selected_sha);
        h.update(&r.decision_sha);
        h.update(&r.request.content_sha);
    }
    var result: Digest = undefined;
    h.final(&result);
    return result;
}

// 8-byte magic, UID, both directory identities, canonical tip, complete
// history digest, previous seal checksum, current checksum. Only actual
// clean handoffs make records; commits between handoffs need no seal.
// Neither wall time nor process IDs confer any ownership or freshness.
pub fn encode(book: anytype, owner: anytype, tip: [80]u8, records: Digest, previous: Digest) [size]u8 {
    var bytes: [size]u8 = undefined;
    @memcpy(bytes[0..8], tag);
    put(&bytes, 8, linux.geteuid());
    location(&bytes, 16, book);
    location(&bytes, 48, owner);
    @memcpy(bytes[80..160], &tip);
    @memcpy(bytes[160..192], &records);
    @memcpy(bytes[192..224], &previous);
    Sha.hash(bytes[0..224], bytes[224..256], .{});
    return bytes;
}
