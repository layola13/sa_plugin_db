//! Static tests only: bind the supplied parent capability and read one
//! bounded case description. No CLI defaults or plugin workspaces are used.
const std = @import("std");
const t = std.testing;
const linux = std.os.linux;

pub fn directory(fd: i32) !linux.Statx {
    if (fd < 3) return error.NoOwnedRoot;
    var s: linux.Statx = undefined;
    while (true) {
        const rc = linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true, .INO = true, .MNT_ID = true }, &s);
        switch (linux.errno(rc)) {
            .INTR => continue,
            .SUCCESS => break,
            else => return error.NoOwnedRoot,
        }
    }
    if (!s.mask.TYPE or !s.mask.INO or !s.mask.MNT_ID or !linux.S.ISDIR(s.mode)) return error.NoOwnedRoot;
    return s;
}

pub fn run(comptime name: []const u8, comptime Case: type, comptime handle: anytype) !void {
    if (comptime @import("builtin").os.tag != .linux) return error.SkipZigTest;
    const opt = t.environ.getPosix("SA_DB_READ_CONTRACT") orelse return error.NotEnabled;
    try t.expectEqualStrings(name, opt);
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var line: [4096]u8 = undefined;
    var len: usize = 0;
    while (len < line.len) {
        len += std.Io.File.stdin().readStreaming(t.io, &.{line[len..]}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
    }
    if (len == line.len) return error.OutsideFixture;
    try handle(a, try std.json.parseFromSliceLeaky(Case, a, line[0..len], .{}));
}
