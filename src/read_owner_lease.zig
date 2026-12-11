//! Keep an existing trusted immutable native read owner alive for another
//! component. The token CANNOT open, query, refresh or write anything.
const std = @import("std");
const sio = @import("sio");
const core = @import("db_saasm_api.zig");
const table = @import("table.zig");
const Token = extern struct { generation: u64 = 0, proof: [16]u8 = @splat(0) };
const Entry = struct { owner: ?*anyopaque = null, snapshot: ?*table.ReadSnapshot = null, token: Token = .{} };
const max_leases = 256;
var entries: [max_leases]Entry = @splat(.{});
var mutex: std.atomic.Mutex = .unlocked;
var next: u64 = 1;
const ok: u32 = 0;
const invalid: u32 = 1;
const limit: u32 = 5;
const io_error: u32 = 8;

fn lock() void {
    while (!mutex.tryLock()) std.atomic.spinLoopHint();
}

/// Successful retainer gets one lease in a caller-owned 24-byte output.
/// No fallback if secure randomness is unavailable. Neither token field
/// alone grants a release; caller still needs the original owner as well.
pub export fn sa_db_read_owner_lease_acquire(owner: ?*anyopaque, out: ?*Token) u32 {
    const result = out orelse return invalid;
    result.* = .{};
    const ref = owner orelse return invalid;
    const snapshot = core.retainForNativeStatement(ref) orelse return invalid;
    var moved = false;
    defer if (!moved) core.releaseNativeStatementRead(snapshot);
    var proof: [16]u8 = undefined;
    defer std.crypto.secureZero(u8, &proof);
    sio.io().randomSecure(&proof) catch return io_error;
    lock();
    defer mutex.unlock();
    if (next == 0) return limit;
    for (&entries) |*e| {
        if (e.owner != null) continue;
        const token = Token{ .generation = next, .proof = proof };
        next = std.math.add(u64, next, 1) catch 0;
        e.* = .{ .owner = ref, .snapshot = snapshot, .token = token };
        moved = true;
        result.* = token;
        return ok;
    }
    return limit;
}

/// Consume precisely one lease. Invalid or differently-owned tokens do not
/// change the caller's buffer or any other lease. On success erase the
/// caller's token; a second copy cannot consume the same reference again.
pub export fn sa_db_read_owner_lease_release(owner: ?*anyopaque, inout: ?*Token) u32 {
    const ref = owner orelse return invalid;
    const provided = inout orelse return invalid;
    if (provided.generation == 0) return invalid;
    var drop: ?*table.ReadSnapshot = null;
    {
        lock();
        defer mutex.unlock();
        for (&entries) |*e| {
            if (e.owner != ref or e.token.generation != provided.generation) continue;
            if (!std.crypto.timing_safe.eql([16]u8, e.token.proof, provided.proof)) return invalid;
            drop = e.snapshot;
            std.crypto.secureZero(u8, &e.token.proof);
            e.* = .{};
            provided.generation = 0;
            std.crypto.secureZero(u8, &provided.proof);
            break;
        }
    }
    const actual = drop orelse return invalid;
    // Never nest the lease registry lock with a snapshot shard lock.
    core.releaseNativeStatementRead(actual);
    return ok;
}
comptime {
    if (@sizeOf(Token) != 24 or @offsetOf(Token, "proof") != 8) @compileError("native read-owner lease ABI");
}
