//! Test-only receipt gate for the pre-existing, trusted fixture owner.
//! Only the parent has sync-capable directory handles. The writer keeps
//! its existing path-only descriptors and sends identities, never paths.
const std = @import("std");
const t = std.testing;
const linux = std.os.linux;
const Dir = std.Io.Dir;
const Digest = [32]u8;
const Id = struct { major: u32, minor: u32, inode: u64 };

fn identity(dir: Dir) !Id {
    const flags = linux.fcntl(dir.handle, linux.F.GETFL, 0);
    if (linux.errno(flags) != .SUCCESS or flags & (@as(usize, 1) << @bitOffsetOf(linux.O, "PATH")) == 0)
        return error.ExpectedPathOnlyDirectory;
    var st: linux.Statx = undefined;
    const rc = linux.statx(dir.handle, "", linux.AT.EMPTY_PATH, .{ .TYPE = true, .INO = true }, &st);
    if (linux.errno(rc) != .SUCCESS or !st.mask.TYPE or !st.mask.INO or !linux.S.ISDIR(st.mode))
        return error.DirectoryIdentityUnavailable;
    return .{ .major = st.dev_major, .minor = st.dev_minor, .inode = st.ino };
}

// This is the fixture owner's private, synchronous test channel, not a
// broker or production authentication scheme. No fallback to files only.
fn ask(value: anytype) !u8 {
    const data = try std.json.Stringify.valueAlloc(t.allocator, value, .{});
    defer t.allocator.free(data);
    try std.Io.File.stdout().writeStreamingAll(t.io, data);
    try std.Io.File.stdout().writeStreamingAll(t.io, "\n");
    var ack: [1]u8 = undefined;
    if (try std.Io.File.stdin().readStreaming(t.io, &.{&ack}) != 1)
        return error.DirectoryConfirmationUnavailable;
    return ack[0];
}

fn exchange(value: anytype, expected: u8) !void {
    if (try ask(value) != expected) return error.DirectoryConfirmationUnavailable;
}

pub const Owner = struct {
    root: Id,

    pub fn attach(root: Dir) !Owner {
        const id = try identity(root);
        try exchange(.{ .phase = "attached", .root = id }, 'a');
        return .{ .root = id };
    }

    pub const State = enum { historical, unconfirmed, confirmed };

    // A selected record establishes identity and contents, not whether the
    // independent owner confirmed this publication. Only ask about an exact
    // locally reconstructed record. No receipt can be supplied by the owner.
    pub fn lookup(self: Owner, root: Dir, number: u64, generation: u64, receipt: Digest) !State {
        if (!std.meta.eql(self.root, try identity(root))) return error.DifferentDirectory;
        return switch (try ask(.{
            .phase = "receipt",
            .root = self.root,
            .request = number,
            .generation = generation,
            .receipt = std.fmt.bytesToHex(receipt, .lower),
        })) {
            'h' => .historical,
            'u' => .unconfirmed,
            'c' => .confirmed,
            else => error.DirectoryConfirmationUnavailable,
        };
    }

    pub fn staged(self: Owner, root: Dir, slot: Dir, space: Dir, seed: Dir, first: Dir, second: ?Dir, files: usize, selector: Digest) !void {
        if (!std.meta.eql(self.root, try identity(root))) return error.DifferentDirectory;
        try exchange(.{
            .phase = "staged",
            .root = self.root,
            .slot = try identity(slot),
            .space = try identity(space),
            .seed = try identity(seed),
            .first = try identity(first),
            .second = if (second) |dir| try identity(dir) else null,
            .files = files,
            .selector = std.fmt.bytesToHex(selector, .lower),
        }, 's');
    }

    pub fn selected(self: Owner, root: Dir, selector: Digest) !void {
        if (!std.meta.eql(self.root, try identity(root))) return error.DifferentDirectory;
        try exchange(.{ .phase = "selected", .root = self.root, .selector = std.fmt.bytesToHex(selector, .lower) }, 'd');
    }

    // The owner, not a selector or a caller-supplied counter, decides which
    // of the two closed evidence sets is available for this exact book.
    pub fn cutoff(self: Owner, root: Dir, database: Digest, generation: u64, selection: Digest) !?u64 {
        if (!std.meta.eql(self.root, try identity(root))) return error.DifferentDirectory;
        return switch (try ask(.{
            .phase = "coverage",
            .root = self.root,
            .database = std.fmt.bytesToHex(database, .lower),
            .generation = generation,
            .selection = std.fmt.bytesToHex(selection, .lower),
        })) {
            '2' => 2,
            '3' => 3,
            'u' => null,
            else => error.DirectoryConfirmationUnavailable,
        };
    }
};
