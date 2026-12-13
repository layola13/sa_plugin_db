//! Native Linux v1 baseline, not a new product entry. From this DB checkout:
//! zig test -O ReleaseSafe --dep sio -Mroot=src/table.zig -Msio="$SCI/src/sa_io.zig" -lc --test-filter 'native order input:' --test-no-exec -femit-bin="$OUT/bench"
//! (cd "$OUT" && for n in 1 2 3; do SA_DB_TEST_INPUT_MODE=volume-bench ./bench > "$n.csv" || exit 1; done)
//! Each CSV uses new, disposable, owner-only volumes. One operation per row;
//! keep generation and line count when comparing runs. Times include normal
//! verification and sync, not setup, process startup, clock-independent client
//! checks or CSV output. Kernel write_bytes is accounting, NOT device traffic.
const std = @import("std");
const t = std.testing;
const volume = @import("order_volume.zig");
const Dir = std.Io.Dir;
const linux = std.os.linux;
const opt = volume.Options{ .mode = .linux_order_v1 };
const alloc = std.heap.c_allocator;
const limit = 128;
const cases = [_]struct { name: []const u8, width: usize, cut: usize }{
    .{ .name = "single", .width = 1, .cut = 128 },
    .{ .name = "restart", .width = 1, .cut = 64 },
    .{ .name = "eight", .width = 8, .cut = 8 },
    .{ .name = "sixtyfour", .width = 64, .cut = 1 },
};
const stages = [_][]const u8{ "volume-bench-write", "volume-bench-resume", "volume-bench-check" };
const marker = "owned-order-v1-native-bench";

fn clock(kind: linux.clockid_t) !u64 {
    var now: linux.timespec = undefined;
    if (linux.errno(linux.clock_gettime(kind, &now)) != .SUCCESS) return error.Clock;
    return @as(u64, @intCast(now.sec)) * std.time.ns_per_s + @as(u64, @intCast(now.nsec));
}

const Writes = struct {
    logical: u64,
    kernel: u64,

    fn read() !Writes {
        const file = try Dir.openFileAbsolute(t.io, "/proc/self/io", .{});
        defer file.close(t.io);
        var text: [1024]u8 = undefined;
        const size = linux.read(file.handle, &text, text.len);
        if (linux.errno(size) != .SUCCESS or size == text.len) return error.NoAccounting;
        var logical: ?u64 = null;
        var kernel: ?u64 = null;
        var lines = std.mem.tokenizeScalar(u8, text[0..size], '\n');
        while (lines.next()) |s| {
            if (std.mem.startsWith(u8, s, "wchar: ")) logical = try std.fmt.parseInt(u64, s[7..], 10);
            if (std.mem.startsWith(u8, s, "write_bytes: ")) kernel = try std.fmt.parseInt(u64, s[13..], 10);
        }
        return .{ .logical = logical orelse return error.NoAccounting, .kernel = kernel orelse return error.NoAccounting };
    }
};

const Meter = struct {
    writes: Writes,
    cpu: u64,
    wall: u64,

    fn start() !Meter {
        const before = try Writes.read();
        const cpu = try clock(.PROCESS_CPUTIME_ID);
        return .{ .writes = before, .cpu = cpu, .wall = try clock(.MONOTONIC) };
    }
    fn end(self: Meter, case: usize, phase: usize, op: []const u8, generation: usize, bytes: usize) !void {
        const wall = try clock(.MONOTONIC) - self.wall;
        const cpu = try clock(.PROCESS_CPUTIME_ID) - self.cpu;
        const after = try Writes.read();
        const actual = after.logical - self.writes.logical;
        try t.expectEqual(bytes, actual);
        var buf: [256]u8 = undefined;
        const csv = try std.fmt.bufPrint(&buf, "{s},{d},{s},{d},{d},{d},{d},{d},{d}\n", .{
            cases[case].name, phase, op, generation, cases[case].width, wall, cpu, actual, after.kernel - self.writes.kernel,
        });
        try std.Io.File.stdout().writeStreamingAll(t.io, csv);
    }
};

fn child(dir: Dir, name: []const u8) !Dir {
    return dir.openDir(t.io, name, .{ .iterate = true, .follow_symlinks = false });
}
fn save(dir: Dir, name: []const u8, data: []const u8) !void {
    const f = try dir.createFile(t.io, name, .{ .exclusive = true, .truncate = false, .permissions = .fromMode(0o600) });
    defer f.close(t.io);
    try f.writeStreamingAll(t.io, data);
}
fn order(n: usize) u64 {
    return 70000 - 7 * n;
}
fn request(n: usize) u64 {
    return 1300 + 31 * n;
}
fn amount(n: usize, line: usize) i64 {
    const cents: i64 = @intCast(17 * n + 43 * line);
    return if ((line + n) % 3 == 0) -cents else cents;
}

fn bench(comptime P: type, comptime Store: type, phase: usize, c: usize) !void {
    const spec = cases[c];
    const capacity = limit / spec.width;
    if (phase == 1 and capacity == spec.cut) return;
    const start = if (phase == 0) 0 else if (phase == 1) spec.cut else capacity;
    const stop = if (phase == 0) spec.cut else capacity;
    const folder = try child(Dir.cwd(), spec.name);
    defer folder.close(t.io);
    const data = try child(folder, "data");
    defer data.close(t.io);
    const proof = try child(folder, "proof");
    defer proof.close(t.io);

    // External comparison only. The owner's independent archive, not this
    // list, must authorize every reopen; only expected DB identity is passed.
    var originals: [limit]P.Receipt = undefined;
    if (start != 0) {
        const bytes = try folder.readFileAlloc(t.io, if (start == capacity) "final" else "prior", alloc, .limited(512 * 1024));
        defer alloc.free(bytes);
        const old = try std.json.parseFromSlice([]const P.Receipt, alloc, bytes, .{});
        defer old.deinit();
        try t.expectEqual(start, old.value.len);
        @memcpy(originals[0..start], old.value);
    }
    var writer: Store.WriterCursor = undefined;
    if (start == 0) {
        const m = try Meter.start();
        const created = try Store.create(t.io, alloc, data, opt, capacity);
        try m.end(c, phase, "create", 0, 256 + 80);
        writer = .initFromSync(created);
    } else {
        const m = try Meter.start();
        const resumed = try Store.reopenForWrite(t.io, alloc, data, proof, opt, originals[0].database_sha);
        try m.end(c, phase, "open", start, 0);
        try t.expect(resumed == .ready);
        writer = resumed.ready;
    }
    for (start..stop) |i| {
        const g = i + 1;
        var parts: [1 + P.max_lines]P.Part = undefined;
        var total: i64 = 0;
        for (1..spec.width + 1) |line| {
            total += amount(g, line);
            parts[line] = .{ .line = .{ .order = order(g), .number = line, .cents = amount(g, line) } };
        }
        parts[0] = .{ .order = .{ .id = order(g), .total = total } };
        const m = try Meter.start();
        const answer = try writer.advance(t.io, alloc, data, opt, request(g), parts[0 .. 1 + spec.width]);
        try m.end(c, phase, "commit", g, 256 + 32 * g + 48 * g * spec.width + 80);
        try t.expect(answer == .published);
        originals[i] = answer.published.chosen.record;
    }
    const m = try Meter.start();
    try writer.closeForRestart(t.io, alloc, data, proof, opt);
    try m.end(c, phase, if (start == stop) "reseal" else "seal", stop, if (start == stop) 0 else 256);
    try t.expect(writer.stopped);

    // Untimed: independent full decode of the closed book and seal, both
    // real indexes and every original receipt saved outside both directories.
    const before = try Writes.read();
    var closed = try Store.openForBackup(t.io, alloc, data, proof, opt, originals[0].database_sha);
    defer closed.deinit();
    try t.expectEqual(before.logical, (try Writes.read()).logical);
    try t.expect(closed == .confirmed);
    const view = closed.confirmed.read();
    try t.expectEqual(capacity, closed.confirmed.capacity);
    try t.expectEqual(@import("order_handoff.zig").history(originals[0..stop]), closed.confirmed.history_sha);
    try t.expectEqual(stop, view.base.generation);
    try t.expectEqual(stop, view.base.orders.rows);
    try t.expectEqual(stop * spec.width, view.base.details.rows);
    try t.expectEqualDeep(@as([]const P.Receipt, originals[0..stop]), view.receipts);
    for (originals[0..stop], 1..) |record, g| {
        try t.expect(record.generation == g and record.headers == 1 and record.lines == spec.width and record.order_id == order(g));
        try t.expectEqualDeep(record, view.receipt(request(g)).?);
        var total: i64 = 0;
        for (1..spec.width + 1) |line| {
            const cents = amount(g, line);
            try t.expectEqual(cents, view.lineCents(order(g), line).?);
            total += cents;
        }
        try t.expectEqual(total, view.orderCents(order(g)).?);
        try t.expect(view.lineCents(order(g), spec.width + 1) == null);
    }
    try t.expect(view.orderCents(order(stop + 1)) == null and view.receipt(request(stop + 1)) == null);
    if (start != stop) {
        const bytes = try std.json.Stringify.valueAlloc(alloc, originals[0..stop], .{});
        defer alloc.free(bytes);
        try save(folder, if (stop == capacity) "final" else "prior", bytes);
    }
}

pub fn run(comptime P: type, comptime init: type, mode: []const u8) !void {
    if (!std.mem.eql(u8, mode, "volume-bench")) {
        const phase = for (stages, 0..) |stage, i| {
            if (std.mem.eql(u8, mode, stage)) break i;
        } else return error.UnknownFixture;
        const token = try Dir.cwd().readFileAlloc(t.io, "bench-only", alloc, .limited(64));
        defer alloc.free(token);
        try t.expectEqualStrings(marker, token);
        for (0..cases.len) |c| try bench(P, volume.ForOrder(P, init), phase, c);
        return;
    }
    var scratch = t.tmpDir(.{ .iterate = true });
    defer scratch.cleanup();
    try save(scratch.dir, "bench-only", marker);
    for (cases) |spec| {
        try scratch.dir.createDir(t.io, spec.name, .fromMode(0o700));
        const folder = try child(scratch.dir, spec.name);
        defer folder.close(t.io);
        try folder.createDir(t.io, "data", .fromMode(0o700));
        try folder.createDir(t.io, "proof", .fromMode(0o700));
    }
    const exe = try std.process.executablePathAlloc(t.io, t.allocator);
    defer t.allocator.free(exe);
    try std.Io.File.stdout().writeStreamingAll(t.io, "case,phase,op,generation,lines_per_order,wall_ns,process_cpu_ns,wchar,write_bytes\n");
    for (stages) |stage| {
        var env = std.process.Environ.Map.init(t.allocator);
        defer env.deinit();
        try env.put("SA_DB_TEST_INPUT_MODE", stage);
        var process = try std.process.spawn(t.io, .{ .argv = &.{exe}, .environ_map = &env, .cwd = .{ .dir = scratch.dir }, .stdin = .ignore });
        const term = try process.wait(t.io);
        if (!term.success()) return error.BenchmarkFailed;
    }
}
