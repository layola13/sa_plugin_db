//! Standalone Linux verification target. Its parent is a trusted synthetic
//! test owner, not the plugin, a public client, or the deployed SCI broker.
//! The only possible write is a new, fixed readiness leaf. No DB entry point.
const std = @import("std");
const t = std.testing;
const linux = std.os.linux;
const grants = @import("entry_grants");
const marker = "private-order-pilot.identity";
const ready = "private-order-pilot.ready";

const Identity = struct {
    major: u32,
    minor: u32,
    ino: u64,

    fn matches(self: Identity, fd: i32, comptime directory: bool) !bool {
        var st: linux.Statx = undefined;
        while (true) {
            const rc = linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true, .NLINK = true, .INO = true }, &st);
            switch (linux.errno(rc)) {
                .INTR => continue,
                .SUCCESS => break,
                else => return error.Unavailable,
            }
        }
        if (!st.mask.TYPE or !st.mask.NLINK or !st.mask.INO) return error.Unavailable;
        if (directory) {
            if (!linux.S.ISDIR(st.mode)) return false;
        } else if (!linux.S.ISREG(st.mode) or st.nlink != 1) return false;
        return self.major == st.dev_major and self.minor == st.dev_minor and self.ino == st.ino;
    }
};

const Root = struct {
    fd: i32,
    identity: Identity,
    read_marker: ?Identity,
    owner: [32]u8,
    write_ready: bool,
};

// Read and write authority are part of the private owner's fixture. Exact
// entry creation uses the same Set as the pinned SCI companion, not a bare
// write grant. No grant comes from the application data or environment.
const Owner = struct {
    kind: enum { private_pilot, legacy, default_store },
    root: ?Root,
    entries: *const grants.Set,
};

const Result = enum { not_enabled, unsupported_store, no_root, no_read, no_write, no_create, unconfirmed, created };

fn admit(owner: Owner) !Result {
    if (owner.kind != .private_pilot) return .unsupported_store;
    const scope = owner.root orelse return .no_root;
    const expected = scope.read_marker orelse return .no_read;
    if (!scope.write_ready) return .no_write;
    if (!owner.entries.permits(.create, ready)) return .no_create;
    if (scope.fd < 3 or !try scope.identity.matches(scope.fd, true)) return .unconfirmed;

    // Borrow one inherited directory object. No fallback to CWD and no
    // caller-supplied paths. Compare the marker identity before reading it.
    const root: std.Io.Dir = .{ .handle = scope.fd };
    const file = root.openFile(t.io, marker, .{
        .allow_directory = false,
        .follow_symlinks = false,
        .resolve_beneath = true,
    }) catch return .unconfirmed;
    defer file.close(t.io);
    if (!try expected.matches(file.handle, false)) return .unconfirmed;
    const token = std.fmt.bytesToHex(scope.owner, .lower);
    const tag = "private-order-pilot.v1\n".* ++ token ++ "\n".*;
    var bytes: [tag.len + 1]u8 = undefined;
    const count = try file.readPositionalAll(t.io, &bytes, 0);
    if (!std.mem.eql(u8, &tag, bytes[0..count])) return .unconfirmed;
    const output = try root.createFile(t.io, ready, .{
        .exclusive = true,
        .truncate = false,
        .resolve_beneath = true,
    });
    defer output.close(t.io);
    try output.writeStreamingAll(t.io, &("ready.v1\n".* ++ token ++ "\n".*));
    return .created;
}

fn run() !Result {
    const mode = t.environ.getPosix("SA_DB_PILOT_TEST") orelse return .not_enabled;
    if (!std.mem.eql(u8, mode, "owned-root-v1")) return .not_enabled;
    // Dedicated harness setup over stdin. The owner either provided a
    // descriptor and its exact permissions, or deliberately omitted them.
    var buffer: [2048]u8 = undefined;
    var n: usize = 0;
    while (n < buffer.len) {
        const count = std.Io.File.stdin().readStreaming(t.io, &.{buffer[n..]}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        n += count;
    }
    if (n == buffer.len) return error.OutsideFixture;
    const Setup = struct {
        kind: @FieldType(Owner, "kind"),
        root: ?Root,
        create: enum { none, summary, readiness },
    };
    const parsed = try std.json.parseFromSlice(Setup, t.allocator, buffer[0..n], .{});
    defer parsed.deinit();
    var entries: grants.Set = .{};
    defer entries.deinit(t.allocator);
    switch (parsed.value.create) {
        .none => {},
        .summary => try entries.add(t.allocator, .create, "private-order-pilot.summary"),
        .readiness => try entries.add(t.allocator, .create, ready),
    }
    try t.expect(!entries.permits(.delete, ready));
    return admit(.{ .kind = parsed.value.kind, .root = parsed.value.root, .entries = &entries });
}

test "owned order pilot: isolated ready leaf only" {
    if (comptime @import("builtin").os.tag != .linux) return error.SkipZigTest;
    const answer = try run();
    try std.Io.File.stdout().writeStreamingAll(t.io, @tagName(answer));
}
