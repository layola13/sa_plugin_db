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
    fn confirmHead(self: Root, a: Allocator, tip: Tip, staged: FileId) !Boundary {
        try sync(self.dir.handle);
        if (!std.meta.eql(try self.selected(a, staged), tip)) return error.DifferentSelection;
        return .{ .root = self.id, .tip = tip };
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

        const State = @import("order_state.zig").ForOrder(P);
        const Flow = @import("order_coordinator.zig").ForOrder(P);
        const Opened = struct { tx: Tx, capacity: u64 };

        fn encode(a: Allocator, step: State.Step, current: Opened, candidate: *const P.Candidate) ![]const u8 {
            if (step.generation > current.capacity or step.details.rows > max_rows) return error.InvalidCapacity;
            const base = current.tx.parent.base;
            const bytes = try a.alloc(u8, @intCast(prefix + 32 * step.generation + 48 * step.details.rows));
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
            if (tip.ordinal > max_rows) return error.InvalidCapacity;
            var buf: [48]u8 = undefined;
            const seed = try root.read(a, try member(&buf, 0), prefix, if (tip.ordinal == 0) expected else null);
            if (seed.len != prefix) return error.InvalidMember;
            const capacity = word(seed, 240);
            const canonical = try genesis(tip.database, capacity);
            if (tip.ordinal > capacity or !std.mem.eql(u8, &canonical, seed)) return error.InvalidMember;
            const base: P.Base = .{
                .database_sha = tip.database,
                .selected_sha = digest(seed),
                .generation = 0,
                .orders = .{ .epoch = 0, .rows = 0, .schema_sha = digest(header) },
                .details = .{ .epoch = 0, .rows = 0, .schema_sha = digest(detail) },
            };
            var tx = try Tx.bind(.{ .base = base, .records = &.{} }, .{
                .base = base,
                .orders = try capture(a, false, base, empty[0..2], &.{}),
                .details = try capture(a, true, base, &empty, &.{}),
            });
            const records = try a.alloc(P.Receipt, @intCast(tip.ordinal));
            for (records, 1..) |*entry, g| {
                const raw = try root.read(a, try member(&buf, g), max_packet, if (g == tip.ordinal) expected else null);
                if (raw.len < prefix or word(raw, 136) != g or word(raw, 144) > max_rows or
                    !std.mem.eql(u8, raw[0..40], canonical[0..40]) or
                    !std.mem.eql(u8, raw[72..136], canonical[72..136]) or
                    !std.mem.eql(u8, raw[240..256], canonical[240..256]) or
                    !std.mem.eql(u8, raw[40..72], &tx.parent.base.selected_sha)) return error.InvalidMember;
                const lines = word(raw, 144);
                const split = prefix + 32 * g;
                if (raw.len != split + 48 * lines) return error.InvalidMember;
                const next: P.Base = .{
                    .database_sha = tip.database,
                    .generation = g,
                    .selected_sha = digest(raw),
                    .orders = .{ .epoch = g, .rows = g, .schema_sha = base.orders.schema_sha },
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
            return .{ .tx = tx, .capacity = capacity };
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
        fn confirm(a: Allocator, root: Root, tip: Tip, head: FileId, packet: FileId, awaiting: *Flow.AwaitingSelection) !Result {
            const boundary = try root.confirmHead(a, tip, head);
            const current = (try load(a, root, tip, packet)).tx;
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
            const root = try Root.acquire(io, directory, options, .exclusive);
            defer root.release();
            if (!std.meta.eql(root.id, prior.root)) return error.DifferentDatabase;
            var arena = std.heap.ArenaAllocator.init(allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const parent = try root.selected(a, null);
            if (!std.meta.eql(parent, prior.tip)) return .unconfirmed;
            const current = try load(a, root, parent, null);
            const tx = current.tx;
            if (tx.parent.lookup(id).prior == .checked_absent and
                (parent.ordinal == current.capacity or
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
            return stageAndSelect(a, root, parent, &prepared, tip, bytes) catch .uncertain;
        }

        fn stageAndSelect(a: Allocator, root: Root, parent: Tip, prepared: *Flow.Prepared, tip: Tip, bytes: []const u8) !Result {
            const intent = prepared.step.bind(tip.sha);
            var buf: [48]u8 = undefined;
            const packet = try root.writeFresh(try member(&buf, tip.ordinal), bytes);
            const staged = (try load(a, root, tip, packet)).tx;
            try prepared.verifyStage(intent, staged.parent, staged.capture());
            const head = try root.stageHead(a, tip);
            const still = try root.selected(a, null);
            if (!std.meta.eql(still, parent)) return error.StaleParent;
            const before = try load(a, root, still, null);
            var awaiting = try prepared.beforeSwitch(before.tx.parent);
            try root.dir.rename(pending_name, root.dir, head_name, root.io);
            return confirm(a, root, tip, head, packet, &awaiting);
        }
    };
}
