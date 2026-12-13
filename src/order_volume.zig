//! Opt-in, DB-internal Linux order store. No path arguments, ambient DB,
//! registered SDK or broker route. Only the trusted DB owner may lend a
//! dedicated, already-established, iterable & syncable directory. It owns
//! the directory (including the durability of its parent) throughout.
//! The directory lock coordinates participants of this domain ONLY.
//!
//! Immutable SAORDP01 packets; the single SAORDH01 head chooses a packet
//! by database ID, ordinal and SHA-256. Never guess the newest packet.
//! No reaping, in-place edits, default-store fallback, or automatic retry.
//! A selected view carries no caller-delivery or original sync evidence.
const std = @import("std");
const linux = std.os.linux;
const db = @import("table.zig");
const Dir = std.Io.Dir;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Digest = [32]u8;
const head_name = "sa-order-v1.head";
const pending_name = "sa-order-v1.pending";
const head_magic = "SAORDH01";
const packet_magic = "SAORDP01";
const header = "#def MAX_ROWS = 128\n#def COL_ID_STRIDE = 8 // u64\n#def COL_TOTAL_STRIDE = 8 // i64\n";
const detail = "#def MAX_ROWS = 128\n#def COL_ORDERID_STRIDE = 8 // u64\n#def COL_LINE_STRIDE = 8 // u64\n#def COL_CENTS_STRIDE = 8 // i64\n";
const max_rows = 128;
const prefix = 256;
const max_packet = prefix + max_rows * (32 + 48);
const FileId = struct { device_major: u32, device_minor: u32, mount: u64, inode: u64 };
pub const Options = struct { mode: enum { disabled, linux_order_v1 } = .disabled };

fn digest(bytes: []const u8) Digest {
    var sha: Digest = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &sha, .{});
    return sha;
}
fn word(bytes: []const u8, at: usize) u64 {
    return std.mem.readInt(u64, bytes[at..][0..8], .little);
}
fn put(bytes: []u8, at: usize, value: u64) void {
    std.mem.writeInt(u64, bytes[at..][0..8], value, .little);
}
fn identity(fd: i32, comptime directory: bool) !FileId {
    var st: linux.Statx = undefined;
    while (true) {
        const rc = linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true, .NLINK = true, .INO = true, .MNT_ID = true }, &st);
        switch (linux.errno(rc)) {
            .SUCCESS => break,
            .INTR => continue,
            else => return error.StorageUnavailable,
        }
    }
    if (!st.mask.TYPE or !st.mask.INO or !st.mask.MNT_ID) return error.StorageUnavailable;
    if (directory) {
        if (!linux.S.ISDIR(st.mode)) return error.InvalidOwner;
    } else if (!linux.S.ISREG(st.mode) or !st.mask.NLINK or st.nlink != 1) return error.InvalidMember;
    return .{ .device_major = st.dev_major, .device_minor = st.dev_minor, .mount = st.mnt_id, .inode = st.ino };
}
fn sync(fd: i32) !void {
    while (true) switch (linux.errno(linux.fsync(fd))) {
        .SUCCESS => return,
        .INTR => continue,
        else => return error.StorageUnavailable,
    };
}

// A fresh open description of the SAME directory for each operation.
// An O_PATH-only caller cannot use this entry to acquire a sync handle.
const Root = struct {
    io: Io,
    dir: Dir,
    id: FileId,

    fn acquire(io: Io, borrowed: Dir, options: Options, comptime mode: std.Io.File.Lock) !Root {
        if (options.mode != .linux_order_v1) return error.Disabled;
        if (comptime @import("builtin").os.tag != .linux) return error.UnsupportedPlatform;
        const flags = linux.fcntl(borrowed.handle, linux.F.GETFL, 0);
        if (linux.errno(flags) != .SUCCESS or flags & (@as(usize, 1) << @bitOffsetOf(linux.O, "PATH")) != 0)
            return error.InvalidOwner;
        const id = try identity(borrowed.handle, true);
        const dir = try borrowed.openDir(io, ".", .{ .iterate = true, .follow_symlinks = false });
        errdefer dir.close(io);
        if (!std.meta.eql(id, try identity(dir.handle, true))) return error.InvalidOwner;
        const lock: std.Io.File = .{ .handle = dir.handle, .flags = .{ .nonblocking = false } };
        if (!try lock.tryLock(io, mode)) return error.Busy;
        return .{ .io = io, .dir = dir, .id = id };
    }
    fn release(self: Root) void {
        // No descriptor of this open description escapes. Closing it also
        // releases the directory lock, not the owner's borrowed descriptor.
        self.dir.close(self.io);
    }
    fn requireEmpty(self: Root) !void {
        var it = self.dir.iterate();
        if (try it.next(self.io) != null) return error.NewRootRequired;
    }
    fn writeFresh(self: Root, leaf: []const u8, bytes: []const u8) !FileId {
        const file = try self.dir.createFile(self.io, leaf, .{
            .exclusive = true,
            .truncate = false,
            .permissions = .fromMode(0o600),
        });
        defer file.close(self.io);
        const id = try identity(file.handle, false);
        if (id.mount != self.id.mount) return error.InvalidMember;
        try file.writeStreamingAll(self.io, bytes);
        try sync(file.handle);
        return id;
    }
    fn read(self: Root, a: Allocator, leaf: []const u8, bound: usize, expected: ?FileId) ![]const u8 {
        const file = try self.dir.openFile(self.io, leaf, .{ .follow_symlinks = false, .allow_directory = false });
        defer file.close(self.io);
        const id = try identity(file.handle, false);
        if (id.mount != self.id.mount) return error.InvalidMember;
        if (expected) |wanted| if (!std.meta.eql(id, wanted)) return error.DifferentMember;
        const length = try file.length(self.io);
        if (length > bound) return error.InvalidMember;
        const bytes = try a.alloc(u8, @intCast(length));
        if (try file.readPositionalAll(self.io, bytes, 0) != length) return error.InvalidMember;
        return bytes;
    }
    fn stageHead(self: Root, a: Allocator, tip: Tip) !FileId {
        const bytes = tip.encode();
        const id = try self.writeFresh(pending_name, &bytes);
        const readback = try self.read(a, pending_name, bytes.len, id);
        if (!std.mem.eql(u8, &bytes, readback)) return error.DifferentMember;
        // Make the immutable packet and pending head entries stable first.
        try sync(self.dir.handle);
        return id;
    }
    fn confirmHead(self: Root, a: Allocator, tip: Tip, staged: FileId) !void {
        try sync(self.dir.handle);
        if (!std.meta.eql(try self.selected(a, staged), tip)) return error.DifferentSelection;
    }
    fn selected(self: Root, a: Allocator, staged: ?FileId) !Tip {
        const raw = try self.read(a, head_name, 80, staged);
        if (raw.len != 80 or !std.mem.eql(u8, raw[0..8], head_magic) or word(raw, 40) > max_rows)
            return error.UnsupportedVolume;
        return .{ .database = raw[8..40].*, .ordinal = word(raw, 40), .sha = raw[48..80].* };
    }
};
const Tip = struct {
    database: Digest,
    ordinal: u64,
    sha: Digest,

    fn encode(self: Tip) [80]u8 {
        var raw: [80]u8 = undefined;
        @memcpy(raw[0..8], head_magic);
        @memcpy(raw[8..40], &self.database);
        put(&raw, 40, self.ordinal);
        @memcpy(raw[48..80], &self.sha);
        return raw;
    }
};
fn member(buf: *[48]u8, ordinal: u64) ![]const u8 {
    if (ordinal > max_rows) return error.InvalidMember;
    return std.fmt.bufPrint(buf, "sa-order-v1.{d}.packet", .{ordinal});
}

// Packet fields are little-endian, never a dump of a native struct.
// 0 magic, 8 book, 40 parent packet digest, 72/104 fixed schema digests,
// 136 order count (= ordinal), 144 detail count, 152 request, 160 order,
// 168 added lines, 176 request digest, 208 decision digest, 240 capacity,
// 248 maximum detail rows. Then order columns + unique index followed
// by detail columns + composite unique index. Empty images use zero bytes.
// The packet digest itself supplies selected_sha, avoiding a self-hash.
fn genesis(database: Digest, capacity: u64) ![prefix]u8 {
    if (capacity == 0 or capacity > max_rows) return error.InvalidCapacity;
    var raw: [prefix]u8 = @splat(0);
    @memcpy(raw[0..8], packet_magic);
    @memcpy(raw[8..40], &database);
    @memcpy(raw[72..104], &digest(header));
    @memcpy(raw[104..136], &digest(detail));
    put(&raw, 240, capacity);
    put(&raw, 248, max_rows);
    return raw;
}

// Only a successful synchronization under the owner's directory lock can
// issue this in-process boundary. It is neither serialized nor implied by
// a successful reopen. It does not attest delivery to any client.
pub const Boundary = struct {
    root: FileId,
    tip: Tip,
    pub fn database(self: Boundary) Digest {
        return self.tip.database;
    }
};

pub fn ForOrder(comptime P: type, comptime init: type) type {
    return struct {
        const Tx = @import("order_transaction.zig").ForOrder(P, header, detail);
        const capture = @import("order_image.zig").ForOrder(P, init, header, detail).capture;
        const empty: [3]db.RawColumnBytes = @splat(.{ .bytes = &.{} });

        fn initial(a: Allocator, root: Root, tip: Tip, expected: ?FileId) !Tx {
            if (tip.ordinal != 0) return error.UnsupportedGeneration;
            var buf: [48]u8 = undefined;
            const raw = try root.read(a, try member(&buf, 0), max_packet, expected);
            if (raw.len != prefix or !std.meta.eql(tip.sha, digest(raw))) return error.InvalidMember;
            const canonical = try genesis(tip.database, word(raw, 240));
            if (!std.mem.eql(u8, &canonical, raw)) return error.InvalidMember;
            const base: P.Base = .{
                .database_sha = tip.database,
                .selected_sha = tip.sha,
                .generation = 0,
                .orders = .{ .epoch = 0, .rows = 0, .schema_sha = digest(header) },
                .details = .{ .epoch = 0, .rows = 0, .schema_sha = digest(detail) },
            };
            return Tx.bind(.{ .base = base, .records = &.{} }, .{
                .base = base,
                .orders = try capture(a, false, base, empty[0..2], &.{}),
                .details = try capture(a, true, base, &empty, &.{}),
            });
        }

        pub fn create(io: Io, allocator: Allocator, directory: Dir, options: Options, capacity: u64) !Boundary {
            const root = try Root.acquire(io, directory, options, .exclusive);
            defer root.release();
            try root.requireEmpty();
            var arena = std.heap.ArenaAllocator.init(allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var database: Digest = undefined;
            try io.randomSecure(&database);
            const raw = try genesis(database, capacity);
            const tip: Tip = .{ .database = database, .ordinal = 0, .sha = digest(&raw) };
            var buf: [48]u8 = undefined;
            const packet = try root.writeFresh(try member(&buf, 0), &raw);
            _ = try initial(a, root, tip, packet);
            const staged = try root.stageHead(a, tip);
            // Creation never replaces an existing head. A partial setup
            // must be set aside by its owner, never auto-repaired here.
            root.dir.renamePreserve(pending_name, root.dir, head_name, io) catch return error.CommitUncertain;
            root.confirmHead(a, tip, staged) catch return error.CommitUncertain;
            _ = initial(a, root, tip, packet) catch return error.CommitUncertain;
            return .{ .root = root.id, .tip = tip };
        }

        // Opening never creates a lock file, picks a generation by listing,
        // refreshes owner evidence or returns a write-capable session.
        pub fn observe(io: Io, allocator: Allocator, directory: Dir, options: Options, database: Digest) !Tx.Held {
            const root = try Root.acquire(io, directory, options, .shared);
            defer root.release();
            var arena = std.heap.ArenaAllocator.init(allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const tip = try root.selected(a, null);
            if (!std.meta.eql(tip.database, database)) return error.DifferentDatabase;
            const current = try initial(a, root, tip, null);
            return current.read().retain(allocator);
        }
    };
}
