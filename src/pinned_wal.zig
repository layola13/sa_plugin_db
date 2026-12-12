//! Linux explicit transaction WAL sink and table writer lock. The caller owns and keeps the
//! fsync-capable table-lock directory alive. This binds file I/O to that
//! object; it is not a substitute for authorizing who can acquire the root.
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const schema = @import("schema.zig");
const How = extern struct { flags: u64, mode: u64, resolve: u64 };
const beneath_no_links_or_mounts: u64 = 0x08 | 0x02 | 0x04 | 0x01;
pub const Error = error{ StorageUnavailable, CommitUncertain };
const OpenError = error{ Absent, Exists, Unavailable };

fn under(dir: i32, name: [*:0]const u8, flags: linux.O, mode: u32) OpenError!i32 {
    const how = How{ .flags = @as(u32, @bitCast(flags)), .mode = mode, .resolve = beneath_no_links_or_mounts };
    while (true) {
        const rc = linux.syscall4(.openat2, @bitCast(@as(isize, dir)), @intFromPtr(name), @intFromPtr(&how), @sizeOf(How));
        switch (linux.errno(rc)) {
            .SUCCESS => return @intCast(rc),
            .INTR => continue,
            .NOENT => return error.Absent,
            .EXIST => return error.Exists,
            else => return error.Unavailable,
        }
    }
}

const Identity = struct { ino: u64, mnt: u64, major: u32, minor: u32 };
fn regular(fd: i32) error{Unavailable}!Identity {
    var st: linux.Statx = undefined;
    while (true) {
        const rc = linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true, .NLINK = true, .INO = true, .MNT_ID = true }, &st);
        switch (linux.errno(rc)) {
            .SUCCESS => break,
            .INTR => continue,
            else => return error.Unavailable,
        }
    }
    if (!st.mask.TYPE or !st.mask.NLINK or !st.mask.INO or !st.mask.MNT_ID or !linux.S.ISREG(st.mode) or st.nlink != 1)
        return error.Unavailable;
    return .{ .ino = st.ino, .mnt = st.mnt_id, .major = st.dev_major, .minor = st.dev_minor };
}

const Target = struct { fd: i32, created: bool, id: Identity };
const Kind = enum { wal, writer_lock, epoch_signal };
fn openFlags(kind: Kind, creating: bool) linux.O {
    return .{ .ACCMODE = if (kind == .writer_lock) .RDWR else .WRONLY, .APPEND = kind == .wal, .CREAT = creating, .EXCL = creating, .NOFOLLOW = creating, .CLOEXEC = true, .NOCTTY = true, .NONBLOCK = !creating or kind == .writer_lock };
}
fn acquire(dir: i32, path: [*:0]const u8, kind: Kind) error{StorageUnavailable}!Target {
    // No existing device or named pipe is opened for writing in order to
    // inspect it. First pin and identify an existing object with O_PATH.
    for (0..2) |_| {
        const pinned = under(dir, path, .{ .PATH = true, .CLOEXEC = true }, 0) catch |err| switch (err) {
            error.Absent => {
                // Same ordinary create permission request as the previous
                // storage API. The caller's umask still applies; no chmod.
                const fd = under(dir, path, openFlags(kind, true), 0o666) catch |ce| switch (ce) {
                    error.Exists => continue,
                    else => return error.StorageUnavailable,
                };
                errdefer _ = linux.close(fd);
                return .{ .fd = fd, .created = true, .id = regular(fd) catch return error.StorageUnavailable };
            },
            else => return error.StorageUnavailable,
        };
        defer _ = linux.close(pinned);
        const id = regular(pinned) catch return error.StorageUnavailable;
        // Reopen only the kernel object we already own (not a user pathname).
        var buf: [48]u8 = undefined;
        const proc = std.fmt.bufPrintSentinel(&buf, "/proc/self/fd/{d}", .{pinned}, 0) catch return error.StorageUnavailable;
        const fd: i32 = while (true) {
            const rc = linux.openat(linux.AT.FDCWD, proc.ptr, openFlags(kind, false), 0);
            switch (linux.errno(rc)) {
                .SUCCESS => break @intCast(rc),
                .INTR => continue,
                else => return error.StorageUnavailable,
            }
        };
        errdefer _ = linux.close(fd);
        if (!std.meta.eql(id, regular(fd) catch return error.StorageUnavailable)) return error.StorageUnavailable;
        return .{ .fd = fd, .created = false, .id = id };
    }
    return error.StorageUnavailable;
}

fn stillNamed(dir: i32, path: [*:0]const u8, expected: Identity) bool {
    const current = under(dir, path, .{ .PATH = true, .CLOEXEC = true }, 0) catch return false;
    defer _ = linux.close(current);
    return std.meta.eql(expected, regular(current) catch return false);
}

/// Called while this table's pinned exclusive lock is held. Schema files may
/// legitimately be staged before first creation. These generated engine-owned
/// names instead indicate a published or recoverable table; never reset it.
pub fn requireNewTable(dir: i32, table_name: []const u8) error{ StorageUnavailable, TableAlreadyExists }!void {
    if (comptime builtin.os.tag != .linux) return error.StorageUnavailable;
    if (!schema.isTableIdentifier(table_name)) return error.StorageUnavailable;
    for ([_][]const u8{ ".manifest", ".meta", ".meta.0", ".wal" }) |suffix| {
        var name: [256]u8 = undefined;
        const leaf = std.fmt.bufPrintSentinel(&name, "{s}{s}", .{ table_name, suffix }, 0) catch return error.StorageUnavailable;
        const fd = under(dir, leaf.ptr, .{ .PATH = true, .CLOEXEC = true }, 0) catch |err| switch (err) {
            error.Absent => continue,
            else => return error.StorageUnavailable,
        };
        _ = linux.close(fd);
        return error.TableAlreadyExists;
    }
}

pub const Wait = enum { blocking, nonblocking };
/// The owner keeps dir alive until the resulting lock is released. No caller
/// pathname/suffix is accepted. No unvalidated existing object is locked.
pub fn lock(io: std.Io, dir: i32, table_name: []const u8, wait: Wait) error{ StorageUnavailable, Locked }!std.Io.File {
    if (comptime builtin.os.tag != .linux) return error.StorageUnavailable;
    if (!schema.isTableIdentifier(table_name)) return error.StorageUnavailable;
    var name: [256]u8 = undefined;
    const leaf = std.fmt.bufPrintSentinel(&name, "{s}.write.lock", .{table_name}, 0) catch return error.StorageUnavailable;
    const target = try acquire(dir, leaf.ptr, .writer_lock);
    const file: std.Io.File = .{ .handle = target.fd, .flags = .{ .nonblocking = true } };
    errdefer file.close(io);
    switch (wait) {
        .blocking => file.lock(io, .exclusive) catch return error.StorageUnavailable,
        .nonblocking => if (!(file.tryLock(io, .exclusive) catch return error.StorageUnavailable)) return error.Locked,
    }
    errdefer file.unlock(io);
    // Acquiring a blocking lock may take time. Verify the identified name
    // still belongs to this same open object after waiting, not just before.
    if (!stillNamed(dir, leaf.ptr, target.id)) return error.StorageUnavailable;
    return file;
}

/// Advance the cache invalidation mtime in THIS writer-lock directory before
/// publication. If the namespace or timestamp cannot be confirmed, the caller
/// must not start publishing: an unchanged signal must never imply fresh data.
pub fn advanceEpoch(io: std.Io, dir: i32, table_name: []const u8) error{StorageUnavailable}!void {
    if (comptime builtin.os.tag != .linux) return error.StorageUnavailable;
    if (!schema.isTableIdentifier(table_name)) return error.StorageUnavailable;
    var buf: [256]u8 = undefined;
    const leaf = std.fmt.bufPrintSentinel(&buf, "{s}.epoch", .{table_name}, 0) catch return error.StorageUnavailable;
    const target = try acquire(dir, leaf.ptr, .epoch_signal);
    const file: std.Io.File = .{ .handle = target.fd, .flags = .{ .nonblocking = !target.created } };
    defer file.close(io);
    const before = file.stat(io) catch return error.StorageUnavailable;
    if (before.size != 0) return error.StorageUnavailable;
    const successor = std.math.add(i96, before.mtime.nanoseconds, 1) catch return error.StorageUnavailable;
    const next = @max(successor, std.Io.Clock.real.now(io).nanoseconds);
    file.setTimestamps(io, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = next } } }) catch return error.StorageUnavailable;
    // mtime is the data contract here; fsync the metadata, not just file bytes.
    try epochSync(target.fd);
    if (target.created) try epochSync(dir);
    const after = file.stat(io) catch return error.StorageUnavailable;
    if (after.size != 0 or after.mtime.nanoseconds <= before.mtime.nanoseconds or !stillNamed(dir, leaf.ptr, target.id))
        return error.StorageUnavailable;
}

fn epochSync(fd: i32) error{StorageUnavailable}!void {
    while (true) switch (linux.errno(linux.fsync(fd))) {
        .SUCCESS => return,
        .INTR => continue,
        else => return error.StorageUnavailable,
    };
}

pub fn append(dir: i32, table_name: []const u8, bytes: []const u8) Error!void {
    if (comptime builtin.os.tag != .linux) return error.StorageUnavailable;
    if (!schema.isTableIdentifier(table_name)) return error.StorageUnavailable;
    if (bytes.len == 0) return;
    var name: [256]u8 = undefined;
    const leaf = std.fmt.bufPrintSentinel(&name, "{s}.wal", .{table_name}, 0) catch return error.StorageUnavailable;
    const target = try acquire(dir, leaf.ptr, .wal);
    defer _ = linux.close(target.fd);
    var sent: usize = 0;
    while (sent < bytes.len) {
        const len = @min(bytes.len - sent, 1024 * 1024);
        const rc = linux.write(target.fd, bytes[sent..].ptr, len);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0 or rc > len) return error.CommitUncertain;
                sent += rc;
            },
            .INTR => continue,
            else => return error.CommitUncertain,
        }
    }
    while (true) switch (linux.errno(linux.fdatasync(target.fd))) {
        .SUCCESS => break,
        .INTR => continue,
        else => return error.CommitUncertain,
    };
    if (target.created) {
        while (true) switch (linux.errno(linux.fsync(dir))) {
            .SUCCESS => break,
            .INTR => continue,
            else => return error.CommitUncertain,
        };
    }
    // Fail uncertain rather than call a replaced/detached publication
    // confirmed. Cooperating writers still require the existing exclusive lock.
    if (!stillNamed(dir, leaf.ptr, target.id)) return error.CommitUncertain;
}

test "normal WAL append remains with its opened directory after an owner renames it" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "orders", .default_dir);
    var dir = try tmp.dir.openDir(io, "orders", .{ .iterate = true });
    defer dir.close(io);
    try append(dir.handle, "Orders_2026", "one\n");
    try tmp.dir.rename("orders", tmp.dir, "orders-archived", io);
    try append(dir.handle, "Orders_2026", "two\n");
    const result = try tmp.dir.readFileAlloc(io, "orders-archived/Orders_2026.wal", std.testing.allocator, .limited(128));
    defer std.testing.allocator.free(result);
    try std.testing.expectEqualStrings("one\ntwo\n", result);
}

test "normal writer elections share the held lock and independent tables do not contend" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "current", .default_dir);
    var original = try tmp.dir.openDir(io, "current", .{ .iterate = true });
    defer original.close(io);
    {
        const first = try lock(io, original.handle, "Orders", .blocking);
        defer {
            first.unlock(io);
            first.close(io);
        }
        try std.testing.expectError(error.Locked, lock(io, original.handle, "Orders", .nonblocking));
        const independent = try lock(io, original.handle, "Invoices", .nonblocking);
        defer {
            independent.unlock(io);
            independent.close(io);
        }
        try tmp.dir.rename("current", tmp.dir, "archive", io);
        var archive = try tmp.dir.openDir(io, "archive", .{ .iterate = true });
        defer archive.close(io);
        try std.testing.expectError(error.Locked, lock(io, archive.handle, "Orders", .nonblocking));
    }
    const next = try lock(io, original.handle, "Orders", .nonblocking);
    defer {
        next.unlock(io);
        next.close(io);
    }
}

test "an existing ordinary change listener sees a later epoch in the archived directory" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "orders", .default_dir);
    var object = try tmp.dir.openDir(io, "orders", .{ .iterate = true });
    defer object.close(io);
    try advanceEpoch(io, object.handle, "Orders_2026");
    const watcher = try object.openFile(io, "Orders_2026.epoch", .{});
    defer watcher.close(io);
    const first = try watcher.stat(io);
    try tmp.dir.rename("orders", tmp.dir, "archive", io);
    try advanceEpoch(io, object.handle, "Orders_2026");
    const second = try watcher.stat(io);
    try std.testing.expect(second.mtime.nanoseconds > first.mtime.nanoseconds);
    try std.testing.expectEqual(@as(u64, 0), second.size);
}

/// Read only the bounded canonical u64 key column named by this held table
/// generation. A metadata name is checked, never used as an authority base.
pub fn countKeyColumn(a: std.mem.Allocator, dir: i32, table_name: []const u8, column: usize, segment: u64, epoch: u64, stored: []const u8, rows: u64, declared_bytes: u64, sha: []const u8, key: u64) !usize {
    if (comptime builtin.os.tag != .linux) return error.StorageUnavailable;
    if (!schema.isTableIdentifier(table_name) or column >= 8 or rows > 65536 or declared_bytes != rows * 8 or sha.len != 64)
        return error.VerifyFailed;
    var base_buf: [220]u8 = undefined;
    const base = std.fmt.bufPrint(&base_buf, "{s}.col{d}.{d}.dat", .{ table_name, column, segment }) catch return error.VerifyFailed;
    var path_buf: [256]u8 = undefined;
    const leaf = if (std.mem.eql(u8, stored, base))
        std.fmt.bufPrintSentinel(&path_buf, "{s}", .{base}, 0) catch return error.VerifyFailed
    else block: {
        if (!std.mem.startsWith(u8, stored, base)) return error.VerifyFailed;
        const suffix = stored[base.len..];
        if (!std.mem.startsWith(u8, suffix, ".e") or suffix.len <= 2) return error.VerifyFailed;
        const n = std.fmt.parseUnsigned(u64, suffix[2..], 10) catch return error.VerifyFailed;
        if (n > epoch) return error.VerifyFailed;
        const z = std.fmt.bufPrintSentinel(&path_buf, "{s}.e{d}", .{ base, n }, 0) catch return error.VerifyFailed;
        if (!std.mem.eql(u8, z, stored)) return error.VerifyFailed;
        break :block z;
    };
    const obj = under(dir, leaf.ptr, .{ .PATH = true, .CLOEXEC = true }, 0) catch return error.StorageUnavailable;
    defer _ = linux.close(obj);
    const id = regular(obj) catch return error.StorageUnavailable;
    var fd_buf: [48]u8 = undefined;
    const fdpath = std.fmt.bufPrintSentinel(&fd_buf, "/proc/self/fd/{d}", .{obj}, 0) catch return error.StorageUnavailable;
    const fd: i32 = while (true) {
        const rc = linux.openat(linux.AT.FDCWD, fdpath.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NONBLOCK = true, .NOCTTY = true }, 0);
        switch (linux.errno(rc)) {
            .SUCCESS => break @intCast(rc),
            .INTR => continue,
            else => return error.StorageUnavailable,
        }
    };
    defer _ = linux.close(fd);
    if (!std.meta.eql(id, regular(fd) catch return error.StorageUnavailable)) return error.StorageUnavailable;
    const bytes = try a.alloc(u8, @intCast(declared_bytes));
    defer a.free(bytes);
    var pos: usize = 0;
    while (pos < bytes.len) {
        const rc = linux.read(fd, bytes[pos..].ptr, bytes.len - pos);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .INTR => continue,
            else => return error.StorageUnavailable,
        }
        if (rc == 0) return error.VerifyFailed;
        pos += rc;
    }
    var extra: [1]u8 = undefined;
    while (true) {
        const rc = linux.read(fd, &extra, 1);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .INTR => continue,
            else => return error.StorageUnavailable,
        }
        if (rc != 0) return error.VerifyFailed;
        break;
    }
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    if (!std.mem.eql(u8, &std.fmt.bytesToHex(digest, .lower), sha) or !stillNamed(dir, leaf.ptr, id)) return error.VerifyFailed;
    var hits: usize = 0;
    for (0..@intCast(rows)) |i| if (std.mem.readInt(u64, bytes[i * 8 ..][0..8], .little) == key) {
        hits += 1;
    };
    return hits;
}

/// Private reader for WAL classification and small-transaction overlay. The
/// caller holds the table's actual disk writer lock throughout. Nothing here
/// creates, truncates, acknowledges, or recovers a file.
pub const HeldOverlayWal = struct {
    fd: i32,
    id: Identity,
    size: u64,

    pub fn close(self: HeldOverlayWal) void {
        _ = linux.close(self.fd);
    }

    pub fn isCurrent(self: HeldOverlayWal, dir: i32, table_name: []const u8) bool {
        var buf: [192]u8 = undefined;
        const leaf = std.fmt.bufPrintSentinel(&buf, "{s}.wal", .{table_name}, 0) catch return false;
        return self.currentLeaf(dir, leaf.ptr);
    }

    fn currentLeaf(self: HeldOverlayWal, dir: i32, leaf: [*:0]const u8) bool {
        return stillNamed(dir, leaf, self.id) and (heldSize(self.fd) catch return false) == self.size;
    }

    pub fn smallBytes(self: HeldOverlayWal, a: std.mem.Allocator, dir: i32, table_name: []const u8, limit: u64) ![]u8 {
        if (self.size >= limit or limit > 4 * 1024 * 1024) return error.StorageUnavailable;
        var name: [192]u8 = undefined;
        const leaf = std.fmt.bufPrintSentinel(&name, "{s}.wal", .{table_name}, 0) catch return error.StorageUnavailable;
        return self.bytesAtLeaf(a, dir, leaf.ptr);
    }

    fn bytesAtLeaf(self: HeldOverlayWal, a: std.mem.Allocator, dir: i32, leaf: [*:0]const u8) ![]u8 {
        const bytes = try a.alloc(u8, @intCast(self.size));
        errdefer a.free(bytes);
        var pos: usize = 0;
        while (pos < bytes.len) {
            const rc = linux.pread(self.fd, bytes[pos..].ptr, bytes.len - pos, @intCast(pos));
            switch (linux.errno(rc)) {
                .SUCCESS => {},
                .INTR => continue,
                else => return error.StorageUnavailable,
            }
            if (rc == 0 or rc > bytes.len - pos) return error.StorageUnavailable;
            pos += rc;
        }
        if (!self.currentLeaf(dir, leaf)) return error.StorageUnavailable;
        return bytes;
    }
};

fn heldSize(fd: i32) error{StorageUnavailable}!u64 {
    var st: linux.Statx = undefined;
    while (true) {
        const rc = linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .SIZE = true }, &st);
        switch (linux.errno(rc)) {
            .SUCCESS => break,
            .INTR => continue,
            else => return error.StorageUnavailable,
        }
    }
    if (!st.mask.SIZE) return error.StorageUnavailable;
    return st.size;
}

pub fn openOverlayWal(dir: i32, table_name: []const u8) error{StorageUnavailable}!?HeldOverlayWal {
    if (comptime builtin.os.tag != .linux) return error.StorageUnavailable;
    if (!schema.isTableIdentifier(table_name)) return error.StorageUnavailable;
    var buffer: [192]u8 = undefined;
    const leaf = std.fmt.bufPrintSentinel(&buffer, "{s}.wal", .{table_name}, 0) catch return error.StorageUnavailable;
    return openReadLeaf(dir, leaf.ptr);
}

// File names are constructed by this module. No caller-provided relative
// path is accepted by the catalog entrypoint.
pub const CatalogKind = union(enum) { manifest, meta_epoch: u64, schema_source, tx_pending: u64, tx_commit: u64 };
pub const HeldCatalog = struct {
    object: HeldOverlayWal,
    leaf: [192]u8,
    len: usize,
    maximum: u64,

    pub fn close(self: *const HeldCatalog) void {
        self.object.close();
    }
    pub fn isCurrent(self: *const HeldCatalog, dir: i32) bool {
        return self.object.currentLeaf(dir, self.leaf[0..self.len :0].ptr);
    }
    pub fn read(self: *const HeldCatalog, a: std.mem.Allocator, dir: i32) error{ StorageUnavailable, OutOfMemory }![]u8 {
        if (self.object.size > self.maximum) return error.StorageUnavailable;
        return self.object.bytesAtLeaf(a, dir, self.leaf[0..self.len :0].ptr);
    }
};
pub fn openCatalog(dir: i32, table_name: []const u8, kind: CatalogKind) error{StorageUnavailable}!?HeldCatalog {
    if (comptime builtin.os.tag != .linux) return error.StorageUnavailable;
    if (!schema.isTableIdentifier(table_name)) return error.StorageUnavailable;
    var name: [192]u8 = @splat(0);
    const leaf = switch (kind) {
        .manifest => std.fmt.bufPrintSentinel(&name, "{s}.manifest", .{table_name}, 0),
        .meta_epoch => |epoch| std.fmt.bufPrintSentinel(&name, "{s}.meta.{d}", .{ table_name, epoch }, 0),
        .schema_source => std.fmt.bufPrintSentinel(&name, "{s}.sadb-schema", .{table_name}, 0),
        .tx_pending => |epoch| std.fmt.bufPrintSentinel(&name, "{s}.tx.{d}.pending", .{ table_name, epoch }, 0),
        .tx_commit => |epoch| std.fmt.bufPrintSentinel(&name, "{s}.tx.{d}.commit", .{ table_name, epoch }, 0),
    } catch return error.StorageUnavailable;
    const held = try openReadLeaf(dir, leaf.ptr) orelse return null;
    return .{ .object = held, .leaf = name, .len = leaf.len, .maximum = if (kind == .manifest) 1024 * 1024 else 16 * 1024 * 1024 };
}
// After a manifest is absent and the supported compatibility search could
// not recover a version, never synthesize a virgin table over an existing
// canonical publication or receipt. Schema, generated interfaces and a
// freshly acquired write lock are not evidence of a previously published row.
fn decimalEpoch(s: []const u8) bool {
    if (s.len == 0 or s.len > 20) return false;
    for (s) |c| if (!std.ascii.isDigit(c)) return false;
    _ = std.fmt.parseInt(u64, s, 10) catch return false;
    return true;
}
fn catalogEvidence(table_name: []const u8, leaf: []const u8) bool {
    if (!std.mem.startsWith(u8, leaf, table_name)) return false;
    const suffix = leaf[table_name.len..];
    if (std.mem.eql(u8, suffix, ".manifest") or std.mem.eql(u8, suffix, ".meta")) return true;
    if (std.mem.startsWith(u8, suffix, ".meta.")) return decimalEpoch(suffix[".meta.".len..]);
    if (!std.mem.startsWith(u8, suffix, ".tx.")) return false;
    const body = suffix[".tx.".len..];
    const stop = std.mem.indexOfScalar(u8, body, '.') orelse return false;
    return decimalEpoch(body[0..stop]) and (std.mem.eql(u8, body[stop..], ".commit") or std.mem.eql(u8, body[stop..], ".pending"));
}
pub fn hasCatalogHistory(io: std.Io, dir: i32, name: []const u8) error{StorageUnavailable}!bool {
    if (comptime builtin.os.tag != .linux) return error.StorageUnavailable;
    if (!schema.isTableIdentifier(name)) return error.StorageUnavailable;
    // Reopen only this actual directory so listing has its own cursor.
    const fd = under(dir, ".", .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0) catch return error.StorageUnavailable;
    const listing = std.Io.Dir{ .handle = fd };
    defer listing.close(io);
    var it = listing.iterate();
    while (it.next(io) catch return error.StorageUnavailable) |entry| {
        if (catalogEvidence(name, entry.name)) return true;
    }
    return false;
}
fn openReadLeaf(dir: i32, leaf: [*:0]const u8) error{StorageUnavailable}!?HeldOverlayWal {
    const obj = under(dir, leaf, .{ .PATH = true, .CLOEXEC = true }, 0) catch |err| switch (err) {
        error.Absent => return null,
        else => return error.StorageUnavailable,
    };
    defer _ = linux.close(obj);
    const id = regular(obj) catch return error.StorageUnavailable;
    var holder: [48]u8 = undefined;
    const handle = std.fmt.bufPrintSentinel(&holder, "/proc/self/fd/{d}", .{obj}, 0) catch return error.StorageUnavailable;
    const fd: i32 = while (true) {
        const rc = linux.openat(linux.AT.FDCWD, handle.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NONBLOCK = true, .NOCTTY = true }, 0);
        switch (linux.errno(rc)) {
            .SUCCESS => break @intCast(rc),
            .INTR => continue,
            else => return error.StorageUnavailable,
        }
    };
    errdefer _ = linux.close(fd);
    if (!std.meta.eql(id, regular(fd) catch return error.StorageUnavailable) or !stillNamed(dir, leaf, id)) return error.StorageUnavailable;
    return .{ .fd = fd, .id = id, .size = try heldSize(fd) };
}
