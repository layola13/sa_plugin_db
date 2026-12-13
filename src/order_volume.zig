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
const handoff = @import("order_handoff.zig");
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
    owner_only: bool = false,
    // Only the dedicated offline package. The live volume and the
    // separate owner archive keep their existing permissions.
    package_only: bool = false,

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
    // Only after load has checked every required entry. Any additional
    // staging keeps this from being a clean boundary for a miss or advance.
    fn onlySelection(self: Root, tip: Tip) !bool {
        var entries = self.dir.iterate();
        var count: usize = 0;
        while (try entries.next(self.io) != null) {
            count += 1;
            if (count > tip.ordinal + 2) return false;
        }
        return count == tip.ordinal + 2;
    }
    fn writeFresh(self: Root, leaf: []const u8, bytes: []const u8) !FileId {
        const file = try self.dir.createFile(self.io, leaf, .{
            .exclusive = true,
            .truncate = false,
            .permissions = .fromMode(if (self.package_only) 0o400 else 0o600),
        });
        defer file.close(self.io);
        const id = try identity(file.handle, false);
        if (self.owner_only) try handoff.requirePrivate(file.handle);
        if (id.mount != self.id.mount) return error.InvalidMember;
        try file.writeStreamingAll(self.io, bytes);
        try sync(file.handle);
        return id;
    }
    fn read(self: Root, a: Allocator, leaf: []const u8, bound: usize, expected: ?FileId) ![]const u8 {
        const file = try self.dir.openFile(self.io, leaf, .{ .follow_symlinks = false, .allow_directory = false });
        defer file.close(self.io);
        const id = try identity(file.handle, false);
        if (self.owner_only) try handoff.requirePrivate(file.handle);
        if (id.mount != self.id.mount) return error.InvalidMember;
        if (expected) |wanted| if (!std.meta.eql(id, wanted)) return error.DifferentMember;
        if (self.package_only and (try file.stat(self.io)).permissions.toMode() & 0o7777 != 0o400)
            return error.InvalidMember;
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
    fn confirmHead(self: Root, a: Allocator, tip: Tip, staged: FileId) !Boundary {
        try sync(self.dir.handle);
        if (!std.meta.eql(try self.selected(a, staged), tip)) return error.DifferentSelection;
        return .{ .root = self.id, .tip = tip };
    }
    fn selected(self: Root, a: Allocator, staged: ?FileId) !Tip {
        return Tip.decode(try self.read(a, head_name, 80, staged));
    }
};
const Tip = struct {
    database: Digest,
    ordinal: u64,
    sha: Digest,

    fn decode(raw: []const u8) !Tip {
        if (raw.len != 80 or !std.mem.eql(u8, raw[0..8], head_magic) or word(raw, 40) > max_rows)
            return error.UnsupportedVolume;
        return .{ .database = raw[8..40].*, .ordinal = word(raw, 40), .sha = raw[48..80].* };
    }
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

// Issued only by a successful sync under the owner's directory lock.
// A normal reopen alone cannot restore that proof. Only the separate
// owner archive can, and it says nothing about client delivery.
pub const Boundary = struct {
    const Origin = struct { directory: FileId, uid: linux.uid_t, tail: Digest };
    root: FileId,
    tip: Tip,
    // In-process only. A resumed writer must extend precisely the owner
    // archive it verified, not start a second chain in another private
    // directory. This binding does not authorize opening either directory.
    origin: ?Origin = null,
    pub fn database(self: Boundary) Digest {
        return self.tip.database;
    }
};

pub fn ForOrder(comptime P: type, comptime init: type) type {
    return Engine(P, init, false);
}

// Private specialization: a regular v1 opener cannot accept a fork seed.
// Both use exactly the same native append, index and publication checks.
fn Engine(comptime P: type, comptime init: type, comptime fork: bool) type {
    return struct {
        const Tx = @import("order_transaction.zig").ForOrder(P, header, detail);
        const capture = @import("order_image.zig").ForOrder(P, init, header, detail).capture;
        const empty: [3]db.RawColumnBytes = @splat(.{ .bytes = &.{} });

        const State = @import("order_state.zig").ForOrder(P);
        const Flow = @import("order_coordinator.zig").ForOrder(P);
        // The captured immutable bytes borrow this operation's arena. An
        // Opened never crosses a release of the root lock or survives as
        // writer state. Only the first full load in submit is reused.
        const Opened = struct {
            tx: Tx,
            capacity: u64,
            root: FileId,
            packets: []const []const u8,
            seed_sha: Digest,
            inherited: ?Inherited,
        };

        // An opt-in recovery root is a fork, never another incarnation of
        // its source. Its generation zero binds a fresh nonce, the authenticated
        // source cutoff, the exact original history and a seal fingerprint.
        // No raw owner record or transferable writer authority is copied.
        const Inherited = struct { tx: Tx, seal: Digest };
        const fork_magic = "SAORDR01";
        const origin_end = prefix + 144;
        const fork_bound = origin_end + (max_rows + 1) * (8 + max_packet);

        fn forkId(nonce: Digest, origin: []const u8) Digest {
            var h = std.crypto.hash.sha2.Sha256.init(.{});
            h.update("sa-db.order-fork.v1\x00");
            h.update(&nonce);
            h.update(origin);
            var result: Digest = undefined;
            h.final(&result);
            return result;
        }

        fn forkSeed(io: Io, a: Allocator, source: anytype) ![]const u8 {
            const origin = source.seal;
            const originals = source.chain.packets;
            if (originals.len != origin.tip.ordinal or originals.len > max_rows) return error.InvalidMember;
            var size: usize = origin_end + 8 + prefix;
            for (originals) |packet| {
                if (packet.len > max_packet) return error.InvalidMember;
                size += 8 + packet.len;
            }
            const raw = try a.alloc(u8, size);
            @memcpy(raw[prefix..][0..112], origin.raw[80..192]);
            @memcpy(raw[prefix + 112 .. origin_end], origin.raw[224..256]);
            var nonce: Digest = undefined;
            try io.randomSecure(&nonce);
            const dbid = forkId(nonce, raw[prefix..origin_end]);
            if (std.meta.eql(dbid, origin.tip.database)) return error.InvalidMember;
            @memcpy(raw[0..prefix], &try genesis(dbid, source.chain.capacity));
            @memcpy(raw[0..8], fork_magic);
            @memcpy(raw[40..72], &nonce);
            put(raw, origin_end, prefix);
            @memcpy(raw[origin_end + 8 ..][0..prefix], &try genesis(origin.tip.database, source.chain.capacity));
            var at: usize = origin_end + 8 + prefix;
            for (originals) |packet| {
                put(raw, at, packet.len);
                at += 8;
                @memcpy(raw[at..][0..packet.len], packet);
                at += packet.len;
            }
            return raw;
        }

        fn decodeOrigin(a: Allocator, raw: []const u8, canonical: *const [prefix]u8) !Inherited {
            if (raw.len < origin_end or !std.mem.eql(u8, raw[0..8], fork_magic) or
                !std.mem.eql(u8, raw[8..40], canonical[8..40]) or
                !std.mem.eql(u8, raw[72..prefix], canonical[72..prefix]) or
                !std.mem.eql(u8, raw[8..40], &forkId(raw[40..72].*, raw[prefix..origin_end])))
                return error.DifferentBackup;
            const tip = try Tip.decode(raw[prefix..][0..80]);
            if (std.mem.eql(u8, &tip.database, canonical[8..40])) return error.DifferentDatabase;
            const Original = ForOrder(P, init);
            const files = try a.alloc(Original.BackupFile, @intCast(tip.ordinal + 1));
            var at: usize = origin_end;
            for (files, 0..) |*file, g| {
                if (raw.len - at < 8) return error.IncompleteBackup;
                const n = word(raw, at);
                at += 8;
                if (n > max_packet or n > raw.len - at) return error.IncompleteBackup;
                var buf: [48]u8 = undefined;
                file.* = .{ .source = .book, .leaf = try a.dupe(u8, try member(&buf, g)), .bytes = raw[at..][0..@intCast(n)] };
                at += @intCast(n);
            }
            if (at != raw.len) return error.DifferentBackup;
            const origin = try Original.decodeChain(a, Original.PacketInput{ .files = files }, tip, null, null);
            if (origin.capacity != word(canonical, 240) or
                !std.mem.eql(u8, raw[prefix + 80 ..][0..32], &handoff.history(origin.tx.parent.records))) return error.DifferentHistory;
            return .{ .tx = origin.tx, .seal = raw[prefix + 112 ..][0..32].* };
        }

        fn encode(a: Allocator, step: State.Step, current: Opened, candidate: *const P.Candidate) ![]const u8 {
            if (step.orders.rows > current.capacity or step.details.rows > max_rows) return error.InvalidCapacity;
            const base = current.tx.parent.base;
            const bytes = try a.alloc(u8, @intCast(prefix + 32 * step.orders.rows + 48 * step.details.rows));
            const fields = try genesis(base.database_sha, current.capacity);
            @memcpy(bytes[0..prefix], &fields);
            @memcpy(bytes[40..72], &base.selected_sha);
            put(bytes, 136, step.generation);
            put(bytes, 144, step.details.rows);
            put(bytes, 152, step.request.number);
            put(bytes, 160, step.order);
            put(bytes, 168, step.details.rows - base.details.rows);
            @memcpy(bytes[176..208], &step.request.content_sha);
            @memcpy(bytes[208..240], &step.decision_sha);
            var at: usize = prefix;
            inline for (.{ candidate.view.orders, candidate.view.details }) |image| {
                for (image.columns) |column| {
                    if (column.bytes.len != image.rows * 8 or column.bytes.len > bytes.len - at) return error.InvalidMember;
                    @memcpy(bytes[at..][0..column.bytes.len], column.bytes);
                    at += column.bytes.len;
                }
                const keys = image.index.entries;
                if (keys.len > bytes.len - at) return error.InvalidMember;
                @memcpy(bytes[at..][0..keys.len], keys);
                at += keys.len;
            }
            if (at != bytes.len) return error.InvalidMember;
            return bytes;
        }

        fn decodeMember(a: Allocator, base: P.Base, bytes: []const u8, comptime pair: bool) !P.Capture {
            const width = if (pair) 3 else 2;
            const stride: usize = @intCast(8 * (if (pair) base.details.rows else base.orders.rows));
            if (bytes.len != 2 * width * stride) return error.InvalidMember;
            const columns = try a.alloc(db.RawColumnBytes, width);
            for (columns, 0..) |*col, i| col.* = .{ .bytes = bytes[i * stride ..][0..stride] };
            return capture(a, pair, base, columns, bytes[width * stride ..]);
        }

        // Read exactly the selected chain, in generation order. Each packet
        // stores one original receipt plus both COMPLETE native images. The
        // final digest commits to every prior receipt via the parent links.
        // No unknown prefix can be interpreted as a fresh request number.
        fn load(a: Allocator, root: Root, tip: Tip, expected: ?FileId) !Opened {
            return decode(a, root, tip, expected, null);
        }

        // Never use the selector or a packet hash as a cache hit. On a
        // second read under this same writer, re-open each original member
        // with the normal file checks and compare every byte with the full
        // verified input of this operation. Identical immutable packets
        // produce the identical images, native indexes and receipt prefix.
        // The new packet still gets a full independent decode both staged
        // and selected. All opens, observations and retries start cold.
        fn decode(a: Allocator, root: Root, tip: Tip, expected: ?FileId, prior: ?*const Opened) !Opened {
            if (prior) |old| if (!std.meta.eql(old.root, root.id)) return error.DifferentHistory;
            const chain = try decodeChain(a, root, tip, expected, prior);
            return .{ .tx = chain.tx, .capacity = chain.capacity, .root = root.id, .packets = chain.packets, .seed_sha = chain.seed_sha, .inherited = chain.inherited };
        }

        // No physical identity or writer authority is assigned to a
        // detached packet chain. Only decode() above can return Opened.
        const Chain = struct { tx: Tx, capacity: u64, packets: []const []const u8, seed_sha: Digest, inherited: ?Inherited };

        fn decodeChain(a: Allocator, source: anytype, tip: Tip, expected: ?FileId, prior: ?*const Opened) !Chain {
            if (comptime @TypeOf(source) != Root) {
                if (expected != null or prior != null) return error.InvalidMember;
            }
            if (tip.ordinal > max_rows) return error.InvalidCapacity;
            var buf: [48]u8 = undefined;
            const seed = try source.read(a, try member(&buf, 0), if (fork) fork_bound else prefix, if (tip.ordinal == 0) expected else null);
            if (seed.len < prefix) return error.InvalidMember;
            const capacity = word(seed, 240);
            const canonical = try genesis(tip.database, capacity);
            const inherited: ?Inherited = if (fork) try decodeOrigin(a, seed, &canonical) else null;
            if (!fork and !std.mem.eql(u8, &canonical, seed)) return error.InvalidMember;
            const past_orders = if (inherited) |old| old.tx.parent.base.orders.rows else 0;
            const past_lines = if (inherited) |old| old.tx.parent.base.details.rows else 0;
            if (past_orders + tip.ordinal > capacity) return error.InvalidMember;
            const base: P.Base = .{
                .database_sha = tip.database,
                .selected_sha = digest(seed),
                .generation = 0,
                .orders = .{ .epoch = 0, .rows = past_orders, .schema_sha = digest(header) },
                .details = .{ .epoch = 0, .rows = past_lines, .schema_sha = digest(detail) },
            };
            const records = try a.alloc(P.Receipt, @intCast(tip.ordinal));
            const packets = try a.alloc([]const u8, records.len);
            var start: usize = 0;
            var tx = if (prior) |old| reuse: {
                const n = old.packets.len;
                // Only the unchanged parent or its one new member is a
                // legal second read. Never skip expected-member identity.
                if (old.capacity != capacity or !std.meta.eql(old.seed_sha, base.selected_sha) or
                    !std.meta.eql(old.tx.parent.base.database_sha, tip.database) or
                    n != old.tx.parent.base.generation or n != old.tx.parent.records.len or
                    n + @as(usize, @intFromBool(expected != null)) != records.len)
                    return error.DifferentHistory;
                for (old.packets, 1..) |verified, i| {
                    const actual = try source.read(a, try member(&buf, i), max_packet, null);
                    if (!std.mem.eql(u8, verified, actual)) return error.DifferentMember;
                }
                @memcpy(packets[0..n], old.packets);
                @memcpy(records[0..n], old.tx.parent.records);
                start = n;
                break :reuse old.tx;
            } else try Tx.bind(.{ .base = base, .records = &.{} }, .{
                .base = base,
                .orders = if (inherited) |old| try capture(a, false, base, old.tx.orders.columns, old.tx.orders.index) else try capture(a, false, base, empty[0..2], &.{}),
                .details = if (inherited) |old| try capture(a, true, base, old.tx.details.columns, old.tx.details.index) else try capture(a, true, base, &empty, &.{}),
            });
            for (records[start..], start + 1..) |*entry, g| {
                const raw = try source.read(a, try member(&buf, g), max_packet, if (g == tip.ordinal) expected else null);
                packets[g - 1] = raw;
                if (raw.len < prefix or word(raw, 136) != g or word(raw, 144) > max_rows or
                    !std.mem.eql(u8, raw[0..40], canonical[0..40]) or
                    !std.mem.eql(u8, raw[72..136], canonical[72..136]) or
                    !std.mem.eql(u8, raw[240..256], canonical[240..256]) or
                    !std.mem.eql(u8, raw[40..72], &tx.parent.base.selected_sha)) return error.InvalidMember;
                const lines = word(raw, 144);
                const rows = past_orders + g;
                const split = prefix + 32 * rows;
                if (raw.len != split + 48 * lines) return error.InvalidMember;
                const next: P.Base = .{
                    .database_sha = tip.database,
                    .generation = g,
                    .selected_sha = digest(raw),
                    .orders = .{ .epoch = g, .rows = rows, .schema_sha = base.orders.schema_sha },
                    .details = .{ .epoch = g, .rows = lines, .schema_sha = base.details.schema_sha },
                };
                entry.* = .{
                    .database_sha = tip.database,
                    .generation = g,
                    .selected_sha = next.selected_sha,
                    .request = .{ .number = word(raw, 152), .content_sha = raw[176..208].* },
                    .order_id = word(raw, 160),
                    .headers = 1,
                    .lines = word(raw, 168),
                    .decision_sha = raw[208..240].*,
                };
                if (inherited) |old| {
                    if (old.tx.parent.lookup(entry.request.number).prior != .checked_absent) return error.DifferentHistory;
                }
                const pair: State.Snapshot = .{
                    .base = next,
                    .orders = try decodeMember(a, next, raw[prefix..split], false),
                    .details = try decodeMember(a, next, raw[split..], true),
                };
                var rebuilt = try State.reopen(a, tx.parent, tx.capture(), pair, raw[40..72].*, records[0..g]);
                rebuilt.deinit();
                tx = try Tx.bind(.{ .base = next, .records = records[0..g] }, pair);
            }
            if (!std.meta.eql(tx.parent.base.selected_sha, tip.sha)) return error.DifferentSelection;
            return .{ .tx = tx, .capacity = capacity, .packets = packets, .seed_sha = base.selected_sha, .inherited = inherited };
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
            _ = try load(a, root, tip, packet);
            const staged = try root.stageHead(a, tip);
            // Creation never replaces an existing head. A partial setup
            // must be set aside by its owner, never auto-repaired here.
            root.dir.renamePreserve(pending_name, root.dir, head_name, io) catch return error.CommitUncertain;
            const boundary = root.confirmHead(a, tip, staged) catch return error.CommitUncertain;
            _ = load(a, root, tip, packet) catch return error.CommitUncertain;
            return boundary;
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
            const current = try load(a, root, tip, null);
            return current.tx.read().retain(allocator);
        }

        // The caller may retain an earlier Boundary across normal directory
        // closes. A view cannot manufacture one. No earlier success is
        // inferred after loss of the trusted owner's in-process evidence.
        const Proof = struct {
            pub const Durable = struct { chosen: P.Chosen, boundary: Boundary };
            pub const Verified = union(enum) { unconfirmed, confirmed: Durable };

            fn verify(boundary: Boundary, root: Root, current: Tx, chosen: P.Chosen) Verified {
                const base = current.parent.base;
                // An older owner boundary covers a strict prefix only
                // when that exact packet belongs to this checked chain.
                // Never promote an older boundary to the current tip.
                if (!std.meta.eql(boundary.root, root.id) or
                    !std.meta.eql(boundary.tip.database, base.database_sha) or
                    boundary.tip.ordinal == 0 or boundary.tip.ordinal > base.generation or
                    chosen.record.generation > boundary.tip.ordinal or
                    current.parent.records.len != base.generation)
                    return .unconfirmed;
                const cursor = current.parent.records[@intCast(boundary.tip.ordinal - 1)];
                if (!std.meta.eql(cursor.selected_sha, boundary.tip.sha)) return .unconfirmed;
                const exact = current.read().chosen(chosen.record.request.number) orelse return .unconfirmed;
                if (!std.meta.eql(exact, chosen)) return .unconfirmed;
                return .{ .confirmed = .{ .chosen = exact, .boundary = boundary } };
            }
        };
        // An observation is never permission to write, repeat a request,
        // or claim a delivery. Return no Boundary: this read cannot issue one.
        pub const Observation = union(enum) {
            covered: P.Chosen, // an independently known sync covers the exact record
            selected: P.Chosen, // present; no such evidence supplied
            different_content, // exact request lookup only; no receipt
            absent_at_boundary, // at this tip only, not a retry instruction
            unknown,
        };

        // One shared lock pins the head, both images and the full request
        // prefix. Missing or older owner evidence never proves a later miss.
        pub fn inspect(io: Io, allocator: Allocator, directory: Dir, options: Options, database: Digest, previous: ?Boundary, id: u64) !Observation {
            return inspectRecord(io, allocator, directory, options, database, previous, id, null);
        }

        // Resolve a real request without routing an inquiry through submit.
        // Presence of an ID alone cannot prove its signed detail allocation.
        pub fn compareRequest(io: Io, allocator: Allocator, directory: Dir, options: Options, database: Digest, previous: ?Boundary, id: u64, parts: []const P.Part) !Observation {
            return inspectRecord(io, allocator, directory, options, database, previous, id, parts);
        }

        fn inspectRecord(io: Io, allocator: Allocator, directory: Dir, options: Options, database: Digest, previous: ?Boundary, id: u64, parts: ?[]const P.Part) !Observation {
            const root = try Root.acquire(io, directory, options, .shared);
            defer root.release();
            var arena = std.heap.ArenaAllocator.init(allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const tip = try root.selected(a, null);
            if (!std.meta.eql(tip.database, database)) return error.DifferentDatabase;
            if (previous) |prior| {
                if (!std.meta.eql(prior.root, root.id) or !std.meta.eql(prior.tip.database, database))
                    return error.DifferentDatabase;
            }
            const current = (try load(a, root, tip, null)).tx;
            return switch (current.parent.lookup(id).prior) {
                .chosen => |entry| blk: {
                    if (parts) |submitted| {
                        // Use the engine's canonical hash and the same pinned
                        // pair. A known ID resolves before any new candidate
                        // is built, including when the volume is full.
                        var match = current.prepare(allocator, id, submitted) catch |err| switch (err) {
                            error.RequestConflict => break :blk .different_content,
                            else => return err,
                        };
                        defer match.deinit();
                        if (match != .chosen or !std.meta.eql(match.chosen, entry)) return error.DifferentHistory;
                    }
                    if (previous) |boundary| {
                        const proof = Proof.verify(boundary, root, current, entry);
                        if (proof == .confirmed) break :blk .{ .covered = proof.confirmed.chosen };
                    }
                    break :blk .{ .selected = entry };
                },
                .checked_absent => if (previous != null and std.meta.eql(previous.?.tip, tip) and
                    try root.onlySelection(tip)) .absent_at_boundary else .unknown,
                else => .unknown,
            };
        }

        const Finish = Flow.WithEvidence(Proof);
        pub const Result = union(enum) {
            published: Proof.Durable,
            original: Finish.Original,
            conflict,
            full,
            unconfirmed,
            uncertain,
        };

        // A separate already-owned private directory, never the database
        // itself. Hold the volume before the archive, on both paths. No
        // search above either borrowed descriptor, no permissions changes.
        const Archive = struct {
            book: Root,
            owner: Root,
            const Entry = struct {
                tip: Tip,
                history: Digest,
                previous: Digest,
                checksum: Digest,
                // Borrow only through the archive operation's arena.
                raw: []const u8,
            };
            const List = struct {
                slots: [max_rows + 1]?Entry = @splat(null),
                latest: ?Tip = null,
                tail: Digest = @splat(0),

                fn verify(self: *const @This(), current: Opened) !void {
                    try self.verifyRecords(current.tx.parent, current.seed_sha, self.slots.len);
                }

                fn verifyRecords(self: *const @This(), head: State.Head, seed_sha: Digest, end: usize) !void {
                    for (self.slots[0..end], 0..) |slot, i| {
                        const e = slot orelse continue;
                        if (i > head.records.len or !std.meta.eql(e.tip.database, head.base.database_sha))
                            return error.DifferentHistory;
                        const selected = if (i == 0) seed_sha else head.records[i - 1].selected_sha;
                        if (!std.meta.eql(e.tip.sha, selected) or !std.meta.eql(e.history, handoff.history(head.records[0..i])))
                            return error.DifferentHistory;
                    }
                }
            };

            fn acquire(io: Io, dir: Dir, evidence: Dir, options: Options, comptime mode: std.Io.File.Lock) !Archive {
                var book = try Root.acquire(io, dir, options, .exclusive);
                errdefer book.release();
                try handoff.requirePrivate(book.dir.handle);
                if (std.meta.eql(book.id, try identity(evidence.handle, true))) return error.InvalidOwner;
                var owner = try Root.acquire(io, evidence, options, mode);
                errdefer owner.release();
                try handoff.requirePrivate(owner.dir.handle);
                book.owner_only = true;
                owner.owner_only = true;
                return .{ .book = book, .owner = owner };
            }
            fn release(self: Archive) void {
                self.owner.release();
                self.book.release();
            }
            // Read the owner records BEFORE looking up the volume's head.
            // An unexpected entry (including pending-close) or a partial
            // record makes the whole handoff unavailable. Never fall back
            // to an earlier seal. At most 129 fixed-size records including g0.
            fn scan(self: Archive, a: Allocator, dbid: Digest) !List {
                return scanOwner(self.owner, self.book.id, a, dbid);
            }

            // A live open always supplies the actual locked book identity.
            // The historical reader instead checks the book label from the
            // independent owner record. Never open a book by that label.
            fn scanOwner(owner: Root, book_id: FileId, a: Allocator, dbid: Digest) !List {
                var result: List = .{};
                var it = owner.dir.iterate();
                var buf: [48]u8 = undefined;
                const start = "sa-order-v1.";
                const end = ".closed";
                var count: usize = 0;
                while (try it.next(owner.io)) |entry| {
                    count += 1;
                    const leaf = entry.name;
                    if (count > max_rows + 1 or entry.kind != .file or leaf.len <= start.len + end.len or leaf.len > start.len + end.len + 3 or
                        !std.mem.startsWith(u8, leaf, start) or !std.mem.endsWith(u8, leaf, end)) return error.UnverifiedOwnerRecord;
                    const g = try std.fmt.parseInt(usize, leaf[start.len .. leaf.len - end.len], 10);
                    if (g > max_rows or result.slots[g] != null) return error.UnverifiedOwnerRecord;
                    const canonical = try handoff.name(&buf, g);
                    if (!std.mem.eql(u8, canonical, leaf)) return error.UnverifiedOwnerRecord;
                    const raw = try owner.read(a, canonical, handoff.size, null);
                    if (raw.len != handoff.size) return error.UnverifiedOwnerRecord;
                    const tip = try Tip.decode(raw[80..160]);
                    if (tip.ordinal != g or !std.meta.eql(tip.database, dbid)) return error.UnverifiedOwnerRecord;
                    const chain = raw[160..192].*;
                    const expected = handoff.encode(book_id, owner.id, tip.encode(), chain, raw[192..224].*);
                    if (!std.mem.eql(u8, raw, &expected)) return error.UnverifiedOwnerRecord;
                    result.slots[g] = .{ .tip = tip, .history = chain, .previous = raw[192..224].*, .checksum = raw[224..256].*, .raw = raw };
                }
                // Clean shutdown may follow several ordinary appends. Link
                // every actual handoff, not one mandatory seal per request.
                for (result.slots) |slot| {
                    const entry = slot orelse continue;
                    if (!std.meta.eql(entry.previous, result.tail)) return error.UnverifiedOwnerRecord;
                    result.tail = entry.checksum;
                    result.latest = entry.tip;
                }
                return result;
            }
            fn verified(self: Archive, a: Allocator, tip: Tip, list: *const List) !Opened {
                if (!std.meta.eql(try self.book.selected(a, null), tip)) return error.DifferentSelection;
                const current = try load(a, self.book, tip, null);
                if (!try self.book.onlySelection(tip)) return error.UnverifiedOwnerRecord;
                try list.verify(current);
                return current;
            }
            // Both forms of reopening begin here, under the same pair
            // of locks. The separately owned record chooses the expected
            // boundary BEFORE reading the head. Never combine a cursor
            // with a later observation or infer a close from packet files.
            const Closed = struct { opened: Opened, seal: Entry };

            fn checkedClose(self: Archive, a: Allocator, database: Digest, list: *List) !Closed {
                list.* = try self.scan(a, database);
                const latest = list.latest orelse return error.UnverifiedOwnerRecord;
                const seal = list.slots[@intCast(latest.ordinal)] orelse return error.UnverifiedOwnerRecord;
                const opened = try self.verified(a, latest, list);
                return .{ .opened = opened, .seal = seal };
            }

            fn save(self: Archive, a: Allocator, prior: Boundary) !void {
                if (!std.meta.eql(prior.root, self.book.id)) return error.DifferentDatabase;
                if (prior.origin) |origin| {
                    if (origin.uid != linux.geteuid() or !std.meta.eql(origin.directory, self.owner.id)) return error.DifferentOwnerArchive;
                }
                const tip = prior.tip;
                const list = try self.scan(a, tip.database);
                if (prior.origin) |origin| {
                    if (!std.meta.eql(origin.tail, list.tail)) return error.DifferentOwnerArchive;
                }
                const current = try self.verified(a, tip, &list);
                if (list.slots[@intCast(tip.ordinal)] != null) {
                    // No new order since a verified close: no second record.
                    try sync(self.owner.dir.handle);
                    return;
                }
                const bytes = handoff.encode(prior.root, self.owner.id, tip.encode(), handoff.history(current.tx.parent.records), list.tail);
                const staged = try self.owner.writeFresh(handoff.pending, &bytes);
                const pending = try self.owner.read(a, handoff.pending, handoff.size, staged);
                if (!std.mem.eql(u8, pending, &bytes)) return error.UnverifiedOwnerRecord;
                try sync(self.owner.dir.handle);
                var buf: [48]u8 = undefined;
                const leaf = try handoff.name(&buf, tip.ordinal);
                try self.owner.dir.renamePreserve(handoff.pending, self.owner.dir, leaf, self.owner.io);
                try sync(self.owner.dir.handle);
                const closed = try self.owner.read(a, leaf, handoff.size, staged);
                if (!std.mem.eql(u8, closed, &bytes)) return error.UnverifiedOwnerRecord;
            }
        };

        // Distinct roles bind each expected member to exactly one domain.
        // In particular, owner seals are compared separately. Their bytes
        // are NOT portable write authority for a destination.
        pub const BackupMember = struct {
            role: enum { head, packet, owner_close },
            generation: u64,
            length: usize,
            sha256: Digest,

            pub fn name(self: BackupMember, buf: *[48]u8) ![]const u8 {
                return switch (self.role) {
                    .head => head_name,
                    .packet => member(buf, self.generation),
                    .owner_close => handoff.name(buf, self.generation),
                };
            }

            // Pure byte comparison for this one member, not a new check
            // of freshness, possession of a root or a restore operation.
            pub fn matches(self: BackupMember, bytes: []const u8) bool {
                return self.length == bytes.len and std.meta.eql(self.sha256, digest(bytes));
            }
        };

        // The head and genesis encodings are canonical and fully checked
        // by decode. Capture the rest directly from the same verified pass:
        // no second listing, no directory handle retained, no inferred seals.
        fn inventory(a: Allocator, closed: Archive.Closed, list: *const Archive.List) ![]const BackupMember {
            const tip = closed.seal.tip;
            const n = closed.opened.packets.len;
            // A historical selection includes every actual handoff up
            // to its independently requested seal, never a later one.
            const seals = list.slots[0 .. n + 1];
            var count: usize = n + 2;
            for (seals) |slot| {
                if (slot != null) count += 1;
            }
            const files = try a.alloc(BackupMember, count);
            const head = tip.encode();
            files[0] = .{ .role = .head, .generation = tip.ordinal, .length = head.len, .sha256 = digest(&head) };
            const seed = try genesis(tip.database, closed.opened.capacity);
            files[1] = .{ .role = .packet, .generation = 0, .length = seed.len, .sha256 = digest(&seed) };
            for (closed.opened.packets, 1..) |raw, g| {
                files[g + 1] = .{ .role = .packet, .generation = g, .length = raw.len, .sha256 = digest(raw) };
            }
            var i = n + 2;
            for (seals) |slot| {
                const seal = slot orelse continue;
                // Hash the entire original seal including its checksum,
                // not merely its 224-byte checksummed prefix.
                files[i] = .{ .role = .owner_close, .generation = seal.tip.ordinal, .length = seal.raw.len, .sha256 = digest(seal.raw) };
                i += 1;
            }
            return files;
        }

        // Caller-owned bytes only. A label is an equality key; this
        // interface never opens it or interprets it as a path.
        pub const BackupFile = struct {
            source: enum { book, owner },
            leaf: []const u8,
            bytes: []const u8,
        };
        pub const Comparison = enum { matched, incomplete, different };

        // A detached point-in-time view of one verified normal close.
        // A later advance does not update this evidence. Never a Boundary,
        // writer lease, proof of client delivery, or proof of a copied DB.
        pub const Backup = struct {
            held: Tx.Held,
            capacity: u64,
            history_sha: Digest,
            seal_sha: Digest,
            members: []const BackupMember,

            pub fn read(self: *const Backup) Tx.View {
                return self.held.read();
            }

            // Each exact name and domain must occur once, in any order.
            // "matched" is equality at this cutoff, NOT a current-head,
            // client-ACK, authorization or restore-readiness judgment.
            pub fn checkFiles(self: *const Backup, files: []const BackupFile) Comparison {
                // One head; at most 129 packets and 129 actual seals.
                var seen: [1 + 2 * (max_rows + 1)]bool = @splat(false);
                if (self.members.len == 0 or self.members.len > seen.len or files.len > self.members.len) return .different;
                for (files) |file| {
                    var buf: [48]u8 = undefined;
                    if (file.leaf.len > buf.len) return .different;
                    for (self.members, 0..) |wanted, i| {
                        if ((file.source == .owner) != (wanted.role == .owner_close)) continue;
                        const expected = wanted.name(&buf) catch return .different;
                        if (!std.mem.eql(u8, file.leaf, expected)) continue;
                        if (seen[i] or !wanted.matches(file.bytes)) return .different;
                        seen[i] = true;
                        break;
                    } else return .different;
                }
                return if (files.len == self.members.len) .matched else .incomplete;
            }

            // Two independently sealed cuts. The old head itself is
            // mutable; every packet (including genesis), actual owner
            // seal and original receipt in the old cut must be retained.
            // The owner seals commit to UID and BOTH directory identities.
            fn retainedBy(self: *const Backup, fresh: *const Backup) bool {
                const old = self.read();
                const now = fresh.read();
                if (old.receipts.len != old.base.generation or now.receipts.len != now.base.generation or
                    old.receipts.len > now.receipts.len or self.capacity != fresh.capacity or
                    !std.meta.eql(old.base.database_sha, now.base.database_sha)) return false;

                const prefix_records = now.receipts[0..old.receipts.len];
                for (old.receipts, prefix_records) |left, right| {
                    if (!std.meta.eql(left, right)) return false;
                }
                if (!std.meta.eql(self.history_sha, handoff.history(prefix_records))) return false;
                const old_end = old.receipts.len + 2;
                const new_end = now.receipts.len + 2;
                if (self.members.len <= old_end or fresh.members.len <= new_end or
                    !std.meta.eql(old.base.selected_sha, self.members[old_end - 1].sha256)) return false;
                for (self.members[1..old_end], fresh.members[1..old_end]) |a, b| {
                    if (!std.meta.eql(a, b)) return false;
                }
                const earlier = self.members[old_end..];
                const later = fresh.members[new_end..];
                if (earlier.len > later.len or earlier[earlier.len - 1].generation != old.base.generation) return false;
                for (earlier, later[0..earlier.len]) |a, b| {
                    if (!std.meta.eql(a, b)) return false;
                }
                if (old.base.generation < now.base.generation) return earlier.len < later.len;
                return earlier.len == later.len and std.meta.eql(old.base, now.base) and
                    std.meta.eql(self.members[0], fresh.members[0]) and std.meta.eql(self.seal_sha, fresh.seal_sha);
            }

            pub fn deinit(self: *Backup) void {
                self.held.deinit();
                self.* = undefined;
            }
        };

        pub const BackupResult = union(enum) {
            unverified,
            confirmed: Backup,

            pub fn deinit(self: *BackupResult) void {
                if (self.* == .confirmed) self.confirmed.deinit();
                self.* = undefined;
            }
        };

        // Same trusted owner and orderly shutdown requirement as the
        // writer handoff. Take the complete selected pair, both indexes,
        // receipt prefix and the *matching* independent seal in ONE pass.
        // In particular, an older valid seal does not confirm newer rows.
        pub fn openForBackup(io: Io, allocator: Allocator, directory: Dir, evidence: ?Dir, options: Options, database: Digest) !BackupResult {
            if (options.mode != .linux_order_v1) return error.Disabled;
            return retainClosed(io, allocator, directory, evidence orelse return .unverified, options, database) catch |err| switch (err) {
                error.Busy, error.OutOfMemory, error.Canceled => return err,
                else => .unverified,
            };
        }

        fn retainClosed(io: Io, allocator: Allocator, directory: Dir, evidence: Dir, options: Options, database: Digest) !BackupResult {
            const archive = try Archive.acquire(io, directory, evidence, options, .shared);
            defer archive.release();
            var arena = std.heap.ArenaAllocator.init(allocator);
            defer arena.deinit();
            var list: Archive.List = undefined;
            const closed = try archive.checkedClose(arena.allocator(), database, &list);
            return .{ .confirmed = try detach(allocator, closed, &list) };
        }

        fn detach(allocator: Allocator, closed: Archive.Closed, list: *const Archive.List) !Backup {
            var held = try closed.opened.tx.read().retain(allocator);
            errdefer held.deinit();
            const files = try inventory(held.arena.allocator(), closed, list);
            return .{
                .held = held,
                .members = files,
                .capacity = closed.opened.capacity,
                .history_sha = closed.seal.history,
                .seal_sha = closed.seal.checksum,
            };
        }

        // Labels are matched in memory only, after authentication of
        // the ENTIRE supplied set. Never consult a volume for missing data.
        const PacketInput = struct {
            files: []const BackupFile,

            fn read(self: PacketInput, _: Allocator, key: []const u8, bound: usize, expected: ?FileId) ![]const u8 {
                if (expected != null) return error.InvalidMember;
                for (self.files) |file| {
                    if (file.source != .book or !std.mem.eql(u8, file.leaf, key)) continue;
                    if (file.bytes.len > bound) return error.InvalidMember;
                    return file.bytes;
                }
                return error.MissingMember;
            }
        };

        pub const Detached = struct {
            const Status = enum { current_at_pin, historical_at_pin };
            status: Status,
            view: Tx.Held,

            pub fn read(self: *const Detached) Tx.View {
                return self.view.read();
            }
            pub fn deinit(self: *Detached) void {
                self.view.deinit();
                self.* = undefined;
            }
        };

        // A same-owner, read-only anchor sourced exclusively from the
        // original volume and its independent close archive. Not a new
        // persistent token. The caller can close BOTH source directories
        // before supplying any backup bytes; those bytes never choose a
        // database, a generation or a verification key.
        pub const Cutoff = struct {
            // Negative binding only: a detached package cannot be either
            // original directory. No handle, lock, cursor or write proof.
            const Source = struct { uid: linux.uid_t, book: FileId, archive: FileId };
            source: Source,
            expected: Backup,
            later: []const P.Receipt,

            pub const Match = enum { incomplete, different, current_at_pin, historical_at_pin };

            pub fn authenticate(self: *const Cutoff, files: []const BackupFile) Match {
                return switch (self.expected.checkFiles(files)) {
                    .incomplete => .incomplete,
                    .different => .different,
                    .matched => if (self.later.len == 0) .current_at_pin else .historical_at_pin,
                };
            }

            // Borrow immutable bytes only until return. Decode exactly
            // those bytes, including every native index and receipt. The
            // retained source view is an oracle, never an input or fallback
            // to the decoder. The result outlives both it and the package.
            pub fn openFiles(self: *const Cutoff, allocator: Allocator, files: []const BackupFile) !Detached {
                const status: Detached.Status = switch (self.authenticate(files)) {
                    .incomplete => return error.IncompleteBackup,
                    .different => return error.DifferentBackup,
                    .current_at_pin => .current_at_pin,
                    .historical_at_pin => .historical_at_pin,
                };
                var arena = std.heap.ArenaAllocator.init(allocator);
                defer arena.deinit();
                const a = arena.allocator();
                const input = PacketInput{ .files = files };
                const tip = try Tip.decode(try input.read(a, head_name, 80, null));
                const chain = try decodeChain(a, input, tip, null, null);
                const expected = self.expected.read();
                const actual = chain.tx.read();
                if (chain.capacity != self.expected.capacity) return error.DifferentBackup;
                try expected.head().requireSame(actual.head());
                inline for (.{ "orders", "details" }) |name| {
                    const src = @field(expected, name);
                    const got = @field(actual, name);
                    if (src.columns.len != got.columns.len or !std.mem.eql(u8, src.index, got.index))
                        return error.DifferentBackup;
                    for (src.columns, got.columns) |left, right| {
                        if (!std.mem.eql(u8, left.bytes, right.bytes)) return error.DifferentBackup;
                    }
                }
                return .{ .status = status, .view = try actual.retain(allocator) };
            }

            fn packageRoot(source: Source, io: Io, directory: Dir, options: Options, comptime mode: std.Io.File.Lock) !Root {
                var root = try Root.acquire(io, directory, options, mode);
                errdefer root.release();
                try handoff.requirePrivate(root.dir.handle);
                if (linux.geteuid() != source.uid) return error.InvalidOwner;
                for ([_]FileId{ source.book, source.archive }) |original| {
                    if (root.id.device_major == original.device_major and root.id.device_minor == original.device_minor and
                        root.id.inode == original.inode) return error.InvalidOwner;
                }
                root.owner_only = true;
                root.package_only = true;
                return root;
            }

            fn checkCount(root: Root, expected: usize) !void {
                var it = root.dir.iterate();
                var n: usize = 0;
                while (try it.next(root.io)) |entry| {
                    n += 1;
                    if (entry.kind != .file or n > expected) return error.DifferentBackup;
                }
                if (n != expected) return error.IncompleteBackup;
            }

            // One owner-provisioned, empty, private directory per export.
            // Copy existing immutable bytes verbatim; even the original
            // owner records here are just data, never a handoff archive.
            // No user-supplied string is passed to the filesystem. Write
            // the head last, not an atomic install: an unsuccessful export
            // must be set aside, never completed, repaired or reused here.
            pub fn exportPackage(self: *const Cutoff, io: Io, allocator: Allocator, directory: Dir, options: Options, files: []const BackupFile) !void {
                if (options.mode != .linux_order_v1) return error.Disabled;
                switch (self.authenticate(files)) {
                    .incomplete => return error.IncompleteBackup,
                    .different => return error.DifferentBackup,
                    .current_at_pin, .historical_at_pin => {},
                }
                const root = try packageRoot(self.source, io, directory, options, .exclusive);
                defer root.release();
                try root.requireEmpty();
                const members = self.expected.members;
                for (0..members.len) |i| {
                    const wanted = members[if (i + 1 == members.len) 0 else i + 1];
                    var buf: [48]u8 = undefined;
                    const leaf = try wanted.name(&buf);
                    for (files) |file| {
                        if ((file.source == .owner) != (wanted.role == .owner_close) or !std.mem.eql(u8, file.leaf, leaf)) continue;
                        const id = try root.writeFresh(leaf, file.bytes);
                        var arena = std.heap.ArenaAllocator.init(allocator);
                        defer arena.deinit();
                        const readback = try root.read(arena.allocator(), leaf, wanted.length, id);
                        if (!wanted.matches(readback) or !std.mem.eql(u8, readback, file.bytes)) return error.DifferentBackup;
                        break;
                    } else return error.IncompleteBackup;
                }
                try checkCount(root, self.expected.members.len);
                try sync(root.dir.handle);
            }

            // The original anchor, NOT a record in this directory, chooses
            // every domain, name, byte bound and expected hash. No live
            // source is accessed. Return only a detached, read-only view.
            pub fn openPackage(self: *const Cutoff, io: Io, allocator: Allocator, directory: Dir, options: Options) !Detached {
                const root = try packageRoot(self.source, io, directory, options, .shared);
                defer root.release();
                try checkCount(root, self.expected.members.len);
                var arena = std.heap.ArenaAllocator.init(allocator);
                defer arena.deinit();
                const a = arena.allocator();
                const files = try a.alloc(BackupFile, self.expected.members.len);
                for (self.expected.members, files) |wanted, *out| {
                    var buf: [48]u8 = undefined;
                    const leaf = try a.dupe(u8, try wanted.name(&buf));
                    out.* = .{
                        .source = if (wanted.role == .owner_close) .owner else .book,
                        .leaf = leaf,
                        .bytes = try root.read(a, leaf, wanted.length, null),
                    };
                }
                return self.openFiles(allocator, files);
            }

            pub fn deinit(self: *Cutoff) void {
                self.expected.deinit();
                self.* = undefined;
            }
        };

        // With no source volume there is no notion of latest, authority to
        // append, or inference about delivery. Even the last known seal
        // can establish only the explicitly requested historical selection.
        pub const ArchivedRead = union(enum) {
            unverified,
            historical: Tx.Held,

            pub fn deinit(self: *ArchivedRead) void {
                if (self.* == .historical) self.historical.deinit();
                self.* = undefined;
            }
        };

        // Supply the original private owner directory and expected database
        // ID independently of the package. An archive inside the package, a
        // copied set of seals, or an unauthenticated head is not that trust.
        pub fn openHistoricalPackage(io: Io, allocator: Allocator, evidence: ?Dir, package: Dir, options: Options, database: Digest, generation: u64) !ArchivedRead {
            if (options.mode != .linux_order_v1) return error.Disabled;
            if (generation > max_rows) return .unverified;
            const held = historicalRead(io, allocator, evidence orelse return .unverified, package, options, database, @intCast(generation)) catch |err| switch (err) {
                error.Busy, error.OutOfMemory, error.Canceled => return err,
                else => return .unverified,
            };
            return .{ .historical = held };
        }

        fn historicalRead(io: Io, allocator: Allocator, evidence: Dir, package: Dir, options: Options, database: Digest, ordinal: usize) !Tx.Held {
            var arena = std.heap.ArenaAllocator.init(allocator);
            defer arena.deinit();
            const verified = try historicalInput(io, arena.allocator(), evidence, package, options, database, ordinal);
            return verified.chain.tx.read().retain(allocator);
        }

        const HistoricalInput = struct { chain: Chain, seal: Archive.Entry, source_book: FileId };
        fn historicalInput(io: Io, a: Allocator, evidence: Dir, package: Dir, options: Options, database: Digest, ordinal: usize) !HistoricalInput {
            var owner = try Root.acquire(io, evidence, options, .shared);
            defer owner.release();
            try handoff.requirePrivate(owner.dir.handle);
            owner.owner_only = true;
            var buf: [48]u8 = undefined;
            // This label is data from the *original* owner, not a borrowed
            // root or a substitute for a live volume. Check the full seal
            // chain against that one label and the actual archive handle.
            const raw = try owner.read(a, try handoff.name(&buf, ordinal), handoff.size, null);
            if (raw.len != handoff.size or word(raw, 16) > std.math.maxInt(u32) or word(raw, 24) > std.math.maxInt(u32))
                return error.UnverifiedOwnerRecord;
            const book: FileId = .{
                .device_major = @intCast(word(raw, 16)),
                .device_minor = @intCast(word(raw, 24)),
                .mount = word(raw, 32),
                .inode = word(raw, 40),
            };
            if (std.meta.eql(book, owner.id)) return error.UnverifiedOwnerRecord;
            const list = try Archive.scanOwner(owner, book, a, database);
            const seal = list.slots[ordinal] orelse return error.UnverifiedOwnerRecord;
            if (!std.mem.eql(u8, raw, seal.raw)) return error.UnverifiedOwnerRecord;
            const source = Cutoff.Source{ .uid = linux.geteuid(), .book = book, .archive = owner.id };
            const root = try Cutoff.packageRoot(source, io, package, options, .shared);
            defer root.release();
            const included = list.slots[0 .. ordinal + 1];
            var member_count: usize = ordinal + 2; // head and packets 0..ordinal
            for (included) |entry| {
                if (entry != null) member_count += 1;
            }
            try Cutoff.checkCount(root, member_count);
            const selected = try root.read(a, head_name, 80, null);
            if (!std.mem.eql(u8, selected, seal.raw[80..160])) return error.DifferentBackup;
            for (included, 0..) |slot, i| {
                const entry = slot orelse continue;
                const bytes = try root.read(a, try handoff.name(&buf, i), handoff.size, null);
                if (!std.mem.eql(u8, bytes, entry.raw)) return error.DifferentBackup;
            }

            // Authenticate each actual member before relying on its parent
            // link. Only then run the normal forward native decoder, using
            // those exact bytes and the independently selected tip. No
            // caller-provided lookup digest or physical source is involved.
            const packets = try a.alloc(BackupFile, ordinal + 1);
            var expected = seal.tip.sha;
            var n = packets.len;
            while (n != 0) {
                n -= 1;
                const leaf = try a.dupe(u8, try member(&buf, n));
                const bytes = try root.read(a, leaf, max_packet, null);
                if (bytes.len < prefix or !std.meta.eql(digest(bytes), expected)) return error.DifferentBackup;
                packets[n] = .{ .source = .book, .leaf = leaf, .bytes = bytes };
                expected = bytes[40..72].*;
            }
            const chain = try decodeChain(a, PacketInput{ .files = packets }, seal.tip, null, null);
            try list.verifyRecords(chain.tx.parent, chain.seed_sha, included.len);
            return .{ .chain = chain, .seal = seal, .source_book = book };
        }

        // A new process needs no earlier in-memory Backup. The owner must
        // name an ACTUAL closed generation of the specified original book.
        // No nearest-generation or last-readable fallback. Null means that
        // this owner could not prove that cutoff, not a missing order.
        pub fn pinCutoff(io: Io, allocator: Allocator, directory: Dir, evidence: ?Dir, options: Options, database: Digest, generation: u64) !?Cutoff {
            if (options.mode != .linux_order_v1) return error.Disabled;
            if (generation > max_rows) return null;
            return pinVerified(io, allocator, directory, evidence orelse return null, options, database, generation) catch |err| switch (err) {
                error.Busy, error.OutOfMemory, error.Canceled => return err,
                else => null,
            };
        }

        fn pinVerified(io: Io, allocator: Allocator, directory: Dir, evidence: Dir, options: Options, database: Digest, generation: u64) !Cutoff {
            const archive = try Archive.acquire(io, directory, evidence, options, .shared);
            defer archive.release();
            var arena = std.heap.ArenaAllocator.init(allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var list: Archive.List = undefined;
            const live = try archive.checkedClose(a, database, &list);
            const seal = list.slots[@intCast(generation)] orelse return error.UnverifiedOwnerRecord;
            const source = Cutoff.Source{ .uid = linux.geteuid(), .book = archive.book.id, .archive = archive.owner.id };
            if (generation == live.seal.tip.ordinal)
                return .{ .source = source, .expected = try detach(allocator, live, &list), .later = &.{} };

            // Only the original archive supplies the earlier head. Every
            // packet remains immutable, so we can verify that complete
            // selection again without guessing it from today's selector.
            const old = try load(a, archive.book, seal.tip, null);
            var expected = try detach(allocator, .{ .opened = old, .seal = seal }, &list);
            errdefer expected.deinit();
            var fresh = try detach(allocator, live, &list);
            defer fresh.deinit();
            if (!expected.retainedBy(&fresh)) return error.DifferentHistory;
            const suffix = fresh.read().receipts[expected.read().receipts.len..];
            const later = try expected.held.arena.allocator().dupe(P.Receipt, suffix);
            return .{ .source = source, .expected = expected, .later = later };
        }

        // Historical holds the independently reopened pair so both
        // indexed reads and the exact suffix always use that same cut.
        // No borrowed slices from the earlier backup survive this call.
        pub const Historical = struct {
            fresh: Backup,
            cutoff: usize,

            pub fn added(self: *const Historical) []const P.Receipt {
                return self.fresh.read().receipts[self.cutoff..];
            }
        };

        pub const BackupReview = union(enum) {
            incomplete, // supplied set lacks a member
            different, // not the pinned backup
            unverified, // no verified continuation of this cutoff
            current, // only as of the fresh, independently sealed read
            historical: Historical,

            pub fn deinit(self: *BackupReview) void {
                if (self.* == .historical) self.historical.fresh.deinit();
                self.* = undefined;
            }
        };

        // Only this owner can supply the two live, authorized directories.
        // A second held snapshot or a head on its own cannot establish
        // currency. This report never issues a cursor, ACK or replay plan.
        pub fn reviewBackup(io: Io, allocator: Allocator, directory: Dir, evidence: ?Dir, options: Options, prior: *const Backup, files: []const BackupFile) !BackupReview {
            if (options.mode != .linux_order_v1) return error.Disabled;
            switch (prior.checkFiles(files)) {
                .incomplete => return .incomplete,
                .different => return .different,
                .matched => {},
            }
            const old = prior.read();
            var latest = try openForBackup(io, allocator, directory, evidence, options, old.base.database_sha);
            if (latest == .unverified) return .unverified;
            if (!prior.retainedBy(&latest.confirmed)) {
                latest.deinit();
                return .unverified;
            }
            if (old.base.generation == latest.confirmed.read().base.generation) {
                latest.deinit();
                return .current;
            }
            return .{ .historical = .{ .fresh = latest.confirmed, .cutoff = old.receipts.len } };
        }

        pub const Resume = union(enum) { read_only, ready: WriterCursor };

        // Called only by the same authorized owner after a normal close
        // and normal process exit. The service manager waits for exit;
        // this is NOT a takeover, crash-recovery or delivery protocol.
        pub fn reopenForWrite(io: Io, allocator: Allocator, directory: Dir, evidence: ?Dir, options: Options, database: Digest) !Resume {
            if (options.mode != .linux_order_v1) return error.Disabled;
            return restoreCursor(io, allocator, directory, evidence orelse return .read_only, options, database) catch |err| switch (err) {
                error.Busy, error.OutOfMemory, error.Canceled => return err,
                else => .read_only,
            };
        }
        fn restoreCursor(io: Io, allocator: Allocator, directory: Dir, evidence: Dir, options: Options, database: Digest) !Resume {
            const archive = try Archive.acquire(io, directory, evidence, options, .shared);
            defer archive.release();
            var arena = std.heap.ArenaAllocator.init(allocator);
            defer arena.deinit();
            var list: Archive.List = undefined;
            const closed = try archive.checkedClose(arena.allocator(), database, &list);
            // Only the exact independently saved boundary, not the head,
            // becomes writable. The next submit locks and checks it again.
            return .{ .ready = WriterCursor.initFromSync(.{
                .root = archive.book.id,
                .tip = closed.seal.tip,
                .origin = .{ .directory = archive.owner.id, .uid = linux.geteuid(), .tail = closed.seal.checksum },
            }) };
        }

        // One cursor inside the existing trusted owner. Keep its address
        // stable while in use. It owns no directory, allocator or authority;
        // every operation still borrows and locks the actual original root.
        // Serialize the handoff of a newly synced boundary to the next
        // same-owner submitter. No resubmission if a handoff is uncertain.
        pub const WriterCursor = struct {
            mutex: Io.Mutex = .init,
            last: Boundary,
            stopped: bool = false,

            pub fn initFromSync(boundary: Boundary) WriterCursor {
                return .{ .last = boundary };
            }

            // Retire this same-owner cursor before saving its last proven
            // boundary. An unsuccessful close never re-enables this writer.
            pub fn closeForRestart(self: *WriterCursor, io: Io, allocator: Allocator, directory: Dir, evidence: Dir, options: Options) !void {
                if (options.mode != .linux_order_v1) return error.Disabled;
                try self.mutex.lock(io);
                defer self.mutex.unlock(io);
                if (self.stopped) return error.UnverifiedOwnerRecord;
                self.stopped = true;
                const archive = try Archive.acquire(io, directory, evidence, options, .exclusive);
                defer archive.release();
                var arena = std.heap.ArenaAllocator.init(allocator);
                defer arena.deinit();
                try archive.save(arena.allocator(), self.last);
            }

            // The previously synchronized prefix is still useful when
            // stopped; querying it cannot authorize a later advance.
            pub fn inspectRequest(self: *WriterCursor, io: Io, allocator: Allocator, directory: Dir, options: Options, id: u64) !Observation {
                try self.mutex.lock(io);
                defer self.mutex.unlock(io);
                return inspect(io, allocator, directory, options, self.last.database(), self.last, id);
            }

            pub fn compare(self: *WriterCursor, io: Io, allocator: Allocator, directory: Dir, options: Options, id: u64, parts: []const P.Part) !Observation {
                try self.mutex.lock(io);
                defer self.mutex.unlock(io);
                return compareRequest(io, allocator, directory, options, self.last.database(), self.last, id, parts);
            }

            pub fn advance(self: *WriterCursor, io: Io, allocator: Allocator, directory: Dir, options: Options, id: u64, parts: []const P.Part) !Result {
                if (options.mode != .linux_order_v1) return error.Disabled;
                try self.mutex.lock(io);
                defer self.mutex.unlock(io);
                if (self.stopped) return .unconfirmed;
                const answer = submit(io, allocator, directory, options, self.last, id, parts) catch |err| {
                    // The input/constraint checks and busy lock
                    // precede staging. Other errors stop this cursor.
                    switch (err) {
                        error.Busy, error.DifferentDatabase, error.ConstraintViolation, error.OutsidePlan => {},
                        else => self.stopped = true,
                    }
                    return err;
                };
                switch (answer) {
                    .published => |value| self.last = value.boundary,
                    .uncertain, .unconfirmed => self.stopped = true,
                    .original, .full, .conflict => {},
                }
                return answer;
            }
        };

        // There is no separate "finish" call for another owner to race.
        // An ambiguous handoff cannot possibly return a published result.
        fn confirm(a: Allocator, root: Root, prior: *const Opened, tip: Tip, head: FileId, packet: FileId, awaiting: *Flow.AwaitingSelection, origin: ?Boundary.Origin) !Result {
            var boundary = try root.confirmHead(a, tip, head);
            boundary.origin = origin;
            const current = (try decode(a, root, tip, packet, prior)).tx;
            const selected = try awaiting.readback(current.parent, current.capture());
            const evidence = Proof.verify(boundary, root, current, selected.picked);
            return .{ .published = try Finish.confirmed(selected, evidence) };
        }

        // Submit exactly one order and its lines from one trusted owner.
        // Only that owner's previous sync boundary authorizes an advance;
        // the volume itself is never a substitute for that evidence.
        pub fn submit(io: Io, allocator: Allocator, directory: Dir, options: Options, previous: ?Boundary, id: u64, parts: []const P.Part) !Result {
            if (options.mode != .linux_order_v1) return error.Disabled;
            const prior = previous orelse return .unconfirmed;
            var root = try Root.acquire(io, directory, options, .exclusive);
            defer root.release();
            if (!std.meta.eql(root.id, prior.root)) return error.DifferentDatabase;
            if (prior.origin) |origin| {
                if (origin.uid != linux.geteuid()) return error.InvalidOwner;
                try handoff.requirePrivate(root.dir.handle);
                root.owner_only = true;
            }
            var arena = std.heap.ArenaAllocator.init(allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const parent = try root.selected(a, null);
            if (!std.meta.eql(parent, prior.tip)) return .unconfirmed;
            const current = try load(a, root, parent, null);
            return submitLocked(allocator, a, root, prior, current, id, parts);
        }

        fn submitLocked(allocator: Allocator, a: Allocator, root: Root, prior: Boundary, current: Opened, id: u64, parts: []const P.Part) !Result {
            const tx = current.tx;
            const parent = prior.tip;
            if (tx.parent.lookup(id).prior == .checked_absent and
                (tx.parent.base.orders.rows == current.capacity or
                    (parts.len > 1 and parts.len <= P.max_lines + 1 and parts.len - 1 > max_rows - tx.parent.base.details.rows)))
                return .full;
            var draft = tx.prepare(allocator, id, parts) catch |err| switch (err) {
                error.RequestConflict => return .conflict,
                else => return err,
            };
            defer draft.deinit();
            if (draft == .chosen) {
                const proof = Proof.verify(prior, root, tx, draft.chosen);
                if (proof != .confirmed) return .unconfirmed;
                return .{ .original = try Finish.original(draft.chosen, proof.confirmed) };
            }
            if (!try root.onlySelection(parent)) return .unconfirmed;
            const candidate = &draft.pending.pair;
            var prepared = try Flow.Prepared.begin(tx.parent, tx.parent, candidate);
            const bytes = try encode(a, prepared.step, current, candidate);
            const tip: Tip = .{ .database = parent.database, .ordinal = prepared.step.generation, .sha = digest(bytes) };
            // Once staging starts, even a local error must not return an
            // ordinary validation refusal to a writer waiting on the cursor.
            return stageAndSelect(a, root, parent, &current, &prepared, tip, bytes, prior.origin) catch .uncertain;
        }

        fn stageAndSelect(a: Allocator, root: Root, parent: Tip, prior: *const Opened, prepared: *Flow.Prepared, tip: Tip, bytes: []const u8, origin: ?Boundary.Origin) !Result {
            const intent = prepared.step.bind(tip.sha);
            var buf: [48]u8 = undefined;
            const packet = try root.writeFresh(try member(&buf, tip.ordinal), bytes);
            const staged = (try decode(a, root, tip, packet, prior)).tx;
            try prepared.verifyStage(intent, staged.parent, staged.capture());
            const head = try root.stageHead(a, tip);
            const still = try root.selected(a, null);
            if (!std.meta.eql(still, parent)) return error.StaleParent;
            const before = try decode(a, root, still, null, prior);
            var awaiting = try prepared.beforeSwitch(before.tx.parent);
            try root.dir.rename(pending_name, root.dir, head_name, root.io);
            return confirm(a, root, prior, tip, head, packet, &awaiting, origin);
        }
    };
}

// A restore is a new, explicitly addressed book. Its immutable origin
// remains a separate history (including all used request numbers). The
// live order+line images include that history, but only decisions taken
// in this book populate its own receipt stream. No ordinary open, generic
// SDK or implicit migration path accepts the tagged recovery genesis.
pub fn ForRestored(comptime P: type, comptime init: type) type {
    return struct {
        const Original = ForOrder(P, init);
        const Fork = Engine(P, init, true);
        const Archive = Fork.Archive;
        const Tx = Fork.Tx;

        pub const Held = struct {
            historical: Tx.Held,
            current: Tx.Held,
            source_seal: Digest,
            status: enum { unconfirmed, confirmed },

            fn pin(allocator: Allocator, state: Fork.Opened, confirmed: bool) !Held {
                const old = state.inherited orelse return error.DifferentDatabase;
                var historical = try old.tx.read().retain(allocator);
                errdefer historical.deinit();
                return .{
                    .historical = historical,
                    .current = try state.tx.read().retain(allocator),
                    .source_seal = old.seal,
                    .status = if (confirmed) .confirmed else .unconfirmed,
                };
            }
            pub fn deinit(self: *Held) void {
                self.current.deinit();
                self.historical.deinit();
                self.* = undefined;
            }
        };

        pub const Start = union(enum) { unverified, uncertain, ready: Writer };
        pub const Outcome = union(enum) {
            historical: P.Receipt,
            wrong_database,
            original: P.Receipt,
            published: P.Receipt,
            conflict,
            full,
            unconfirmed,
            uncertain,
        };

        // The only source inputs are an independently trusted ORIGINAL
        // owner archive, the expected cutoff and a closed offline package.
        // Neither a source volume nor authority over one is requested.
        pub fn restore(io: Io, allocator: Allocator, source_owner: ?Dir, package: Dir, database: Digest, generation: u64, destination: Dir, witness: Dir, options: Options) !Start {
            if (options.mode != .linux_order_v1) return error.Disabled;
            const evidence = source_owner orelse return .unverified;
            if (generation > max_rows) return .unverified;
            var arena = std.heap.ArenaAllocator.init(allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const source = Original.historicalInput(io, a, evidence, package, options, database, @intCast(generation)) catch |err| switch (err) {
                error.Busy, error.Canceled, error.OutOfMemory => return err,
                else => return .unverified,
            };
            const pair = try Archive.acquire(io, destination, witness, options, .exclusive);
            var transfer = false;
            defer if (!transfer) pair.release();
            for ([_]FileId{ source.source_book, try identity(package.handle, true), try identity(evidence.handle, true) }) |original| {
                if (std.meta.eql(original, pair.book.id) or std.meta.eql(original, pair.owner.id)) return error.NewRootRequired;
            }
            try pair.book.requireEmpty();
            try pair.owner.requireEmpty();
            const bytes = try Fork.forkSeed(io, a, source);
            const boundary = install(a, pair, source, bytes) catch return .uncertain;
            transfer = true;
            return .{ .ready = .{ .pair = pair, .last = boundary } };
        }

        fn install(a: Allocator, pair: Archive, source: Original.HistoricalInput, bytes: []const u8) !Boundary {
            const book = pair.book;
            const tip = Tip{ .database = bytes[8..40].*, .ordinal = 0, .sha = digest(bytes) };
            var buf: [48]u8 = undefined;
            const packet = try book.writeFresh(try member(&buf, 0), bytes);
            const staged = try Fork.load(a, book, tip, packet);
            try source.chain.tx.parent.requireSame(staged.inherited.?.tx.parent);
            if (!std.meta.eql(source.seal.checksum, staged.inherited.?.seal)) return error.DifferentHistory;
            const head = try book.stageHead(a, tip);
            try book.dir.renamePreserve(pending_name, book.dir, head_name, book.io);
            var boundary = try book.confirmHead(a, tip, head);
            _ = try Fork.load(a, book, tip, packet);
            try pair.save(a, boundary);
            var list: Archive.List = undefined;
            const saved = try pair.checkedClose(a, tip.database, &list);
            if (!std.meta.eql(saved.seal.tip, tip)) return error.DifferentSelection;
            try source.chain.tx.parent.requireSame(saved.opened.inherited.?.tx.parent);
            boundary.origin = .{ .directory = pair.owner.id, .uid = linux.geteuid(), .tail = saved.seal.checksum };
            return boundary;
        }

        // The advisory read renders a complete visible pair even without
        // a matching private record. Visibility is not confirmation.
        pub fn observe(io: Io, allocator: Allocator, directory: Dir, evidence: ?Dir, options: Options, database: Digest) !Held {
            var book = try Root.acquire(io, directory, options, .shared);
            defer book.release();
            try handoff.requirePrivate(book.dir.handle);
            book.owner_only = true;
            var arena = std.heap.ArenaAllocator.init(allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const tip = try book.selected(a, null);
            if (!std.meta.eql(tip.database, database)) return error.DifferentDatabase;
            const current = try Fork.load(a, book, tip, null);
            const dir = evidence orelse return Held.pin(allocator, current, false);
            const verified = confirmRead(book, a, dir, options, current, tip) catch |err| switch (err) {
                error.Busy, error.OutOfMemory, error.Canceled => return err,
                else => false,
            };
            return Held.pin(allocator, current, verified);
        }

        fn confirmRead(book: Root, a: Allocator, dir: Dir, options: Options, current: Fork.Opened, tip: Tip) !bool {
            if (std.meta.eql(book.id, try identity(dir.handle, true))) return false;
            var owner = try Root.acquire(book.io, dir, options, .shared);
            defer owner.release();
            try handoff.requirePrivate(owner.dir.handle);
            owner.owner_only = true;
            const list = try Archive.scanOwner(owner, book.id, a, tip.database);
            if (list.slots[0] == null or !std.meta.eql(list.latest orelse return false, tip)) return false;
            try list.verify(current);
            return book.onlySelection(tip);
        }

        // prepare already checks the canonical request, including its
        // line set and order-independent signed contents. Also compare
        // each value directly against the authentic original native pair.
        fn historicalRetry(allocator: Allocator, tx: Tx, id: u64, parts: []const P.Part) !Outcome {
            var draft = tx.prepare(allocator, id, parts) catch |err| switch (err) {
                error.RequestConflict => return .conflict,
                else => return err,
            };
            defer draft.deinit();
            if (draft != .chosen) return .unconfirmed;
            const r = draft.chosen.record;
            const view = tx.read();
            if (r.lines != parts.len - 1) return .conflict;
            for (parts) |part| switch (part) {
                .order => |h| if (h.id != r.order_id or view.orderCents(h.id) != h.total) return .conflict,
                .line => |l| if (l.order != r.order_id or view.lineCents(l.order, l.number) != l.cents) return .conflict,
            };
            return .{ .historical = r };
        }

        // One owner retains BOTH open descriptions until close. This
        // handle is single-owner, not copyable or a public ABI. As with
        // the other native handles, deinit follows all calls on it.
        pub const Writer = struct {
            pair: Archive,
            last: Boundary,
            mutex: Io.Mutex = .init,
            stopped: bool = false,
            closed: bool = false,

            pub fn deinit(self: *Writer) void {
                if (!self.closed) self.pair.release();
                self.stopped = true;
                self.closed = true;
            }

            fn checked(self: *Writer, a: Allocator) !Fork.Opened {
                if (self.stopped) return error.UnverifiedOwnerRecord;
                const origin = self.last.origin orelse return error.UnverifiedOwnerRecord;
                if (origin.uid != linux.geteuid() or !std.meta.eql(self.pair.book.id, self.last.root) or !std.meta.eql(self.pair.owner.id, origin.directory)) return error.DifferentOwnerArchive;
                try handoff.requirePrivate(self.pair.book.dir.handle);
                try handoff.requirePrivate(self.pair.owner.dir.handle);
                const list = try self.pair.scan(a, self.last.database());
                if (list.slots[0] == null or !std.meta.eql(list.tail, origin.tail)) return error.UnverifiedOwnerRecord;
                return self.pair.verified(a, self.last.tip, &list);
            }

            pub fn read(self: *Writer, allocator: Allocator) !Held {
                const io = self.pair.book.io;
                try self.mutex.lock(io);
                defer self.mutex.unlock(io);
                var arena = std.heap.ArenaAllocator.init(allocator);
                defer arena.deinit();
                return Held.pin(allocator, try self.checked(arena.allocator()), true);
            }

            pub fn submit(self: *Writer, allocator: Allocator, target: Digest, id: u64, parts: []const P.Part) !Outcome {
                const io = self.pair.book.io;
                try self.mutex.lock(io);
                defer self.mutex.unlock(io);
                if (self.stopped) return .unconfirmed;
                var arena = std.heap.ArenaAllocator.init(allocator);
                defer arena.deinit();
                const a = arena.allocator();
                const current = self.checked(a) catch |err| {
                    self.stopped = true;
                    switch (err) {
                        error.Canceled, error.OutOfMemory => return err,
                        else => return .unconfirmed,
                    }
                };
                const old = current.inherited.?.tx;
                const here = std.meta.eql(target, self.last.database());
                if (!here and !std.meta.eql(target, old.parent.base.database_sha)) return .wrong_database;
                const prior = old.parent.lookup(id).prior;
                if (prior == .chosen) return historicalRetry(allocator, old, id, parts);
                if (!here) return .wrong_database;
                if (prior != .checked_absent) return .unconfirmed;

                const result = try Fork.submitLocked(allocator, a, self.pair.book, self.last, current, id, parts);
                switch (result) {
                    .published => |v| {
                        self.last = v.boundary;
                        return .{ .published = v.chosen.record };
                    },
                    .original => |v| return .{ .original = v.proof.chosen.record },
                    .conflict => return .conflict,
                    .full => return .full,
                    .uncertain, .unconfirmed => {
                        self.stopped = true;
                        return if (result == .uncertain) .uncertain else .unconfirmed;
                    },
                }
            }

            pub fn closeForRestart(self: *Writer, allocator: Allocator) !void {
                const io = self.pair.book.io;
                try self.mutex.lock(io);
                defer self.mutex.unlock(io);
                var arena = std.heap.ArenaAllocator.init(allocator);
                defer arena.deinit();
                defer self.deinit();
                _ = try self.checked(arena.allocator());
                self.stopped = true;
                try self.pair.save(arena.allocator(), self.last);
            }
        };
    };
}
