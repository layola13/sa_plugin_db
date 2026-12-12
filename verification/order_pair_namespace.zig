//! Standalone verification executable, deliberately separate from the product.
//! One serial writer; readers can each hold a complete view. Only the Python driver creates the
//! working directories. There is no DB SDK, input path, dynamic leaf, or fallback.
const std = @import("std");
const ns = "private-order-proof.v1";
const selected = "selected.pair-proof";
const pending = "candidate.pair-proof";
const Command = enum { seed_north, seed_south, stage_headers, stage_details, prepare, publish, cancel, read, hold };
const Book = enum { north, south };
const Role = enum { orders, details };
const Tag = enum { order_test_only_v1 };
const Header = struct { id: u64, cents: i64 };
const Line = struct { id: u64, number: u64, cents: i64 };
const Receipt = struct { request: u64, generation: u8, id: u64, headers: u8, lines: u8 };
const sale: Receipt = .{ .request = 8305, .generation = 1, .id = 305, .headers = 1, .lines = 2 };
const Part = struct { role: Role, epoch: u64, rows: usize, bytes: usize, sha256: []const u8 };
const Decision = struct {
    tag: Tag,
    book: Book,
    generation: u8,
    parent_sha256: ?[]const u8,
    orders: Part,
    details: Part,
    receipt: ?Receipt,
};
const View = struct { root: Decision, orders: []const Header, details: []const Line };

fn Image(comptime Row: type) type {
    return struct { tag: Tag, book: Book, generation: u8, role: Role, epoch: u64, rows: []const Row };
}
fn name(generation: u8, role: Role) ![]const u8 {
    return switch (generation) {
        0 => if (role == .orders) "zero.headers-proof" else "zero.lines-proof",
        1 => if (role == .orders) "one.headers-proof" else "one.lines-proof",
        else => error.UnknownGeneration,
    };
}
fn epoch(generation: u8, role: Role) u64 {
    const start: u64 = if (role == .orders) 3 else 4;
    return start + generation;
}

const Namespace = struct {
    dir: std.Io.Dir,
    io: std.Io,
    alloc: std.mem.Allocator,

    fn digest(self: Namespace, bytes: []const u8) ![]const u8 {
        var hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &hash, .{});
        return self.alloc.dupe(u8, &std.fmt.bytesToHex(hash, .lower));
    }
    fn read(self: Namespace, key: []const u8) ![]const u8 {
        return self.dir.readFileAlloc(self.io, key, self.alloc, .limited(8192));
    }
    fn decode(self: Namespace, comptime T: type, bytes: []const u8) !T {
        return std.json.parseFromSliceLeaky(T, self.alloc, bytes, .{});
    }
    fn create(self: Namespace, key: []const u8, value: anytype) !void {
        const bytes = try std.json.Stringify.valueAlloc(self.alloc, value, .{});
        try self.dir.writeFile(self.io, .{ .sub_path = key, .data = bytes, .flags = .{ .exclusive = true } });
    }
    fn stage(self: Namespace, comptime Row: type, book: Book, generation: u8, role: Role, rows: []const Row) !void {
        const image: Image(Row) = .{ .tag = .order_test_only_v1, .book = book, .generation = generation, .role = role, .epoch = epoch(generation, role), .rows = rows };
        try self.create(try name(generation, role), image);
    }
    fn part(self: Namespace, comptime Row: type, book: Book, generation: u8, role: Role, out: *Part) ![]const Row {
        const bytes = try self.read(try name(generation, role));
        const image = try self.decode(Image(Row), bytes);
        if (image.book != book or image.generation != generation or image.role != role or
            image.epoch != epoch(generation, role)) return error.WrongParticipant;
        out.* = .{ .role = role, .epoch = image.epoch, .rows = image.rows.len, .bytes = bytes.len, .sha256 = try self.digest(bytes) };
        return image.rows;
    }
    // Called only by the preparer and by a reader with a specific decision.
    fn pair(self: Namespace, book: Book, generation: u8, parent: ?[]const u8) !View {
        var orders: Part = undefined;
        var details: Part = undefined;
        const hs = try self.part(Header, book, generation, .orders, &orders);
        const ls = try self.part(Line, book, generation, .details, &details);
        try reconcile(hs, ls, generation);
        return .{ .root = .{ .tag = .order_test_only_v1, .book = book, .generation = generation, .parent_sha256 = parent, .orders = orders, .details = details, .receipt = if (generation == 1) sale else null }, .orders = hs, .details = ls };
    }
    fn verify(self: Namespace, bytes: []const u8) !View {
        const decision = try self.decode(Decision, bytes);
        const loaded = try self.pair(decision.book, decision.generation, decision.parent_sha256);
        if (!samePart(decision.orders, loaded.root.orders) or !samePart(decision.details, loaded.root.details) or
            !std.meta.eql(decision.receipt, loaded.root.receipt)) return error.NotConfirmed;
        return loaded;
    }
    fn open(self: Namespace) !View {
        // This is the entire normal reader. No directory scan or independent
        // choice of latest header and latest details.
        return self.verify(try self.read(selected));
    }
    fn respond(self: Namespace, value: anytype) !void {
        const data = try std.json.Stringify.valueAlloc(self.alloc, value, .{});
        const out = std.Io.File.stdout();
        try out.writeStreamingAll(self.io, data);
        try out.writeStreamingAll(self.io, "\n");
    }
    fn heldRead(self: Namespace) !void {
        // Pin a verified whole decision. The second request uses its bytes
        // to locate and validate the same images, not the current selector.
        const pin = try self.read(selected);
        const first = try self.verify(pin);
        try self.respond(.{ .generation = first.root.generation, .root_sha256 = try self.digest(pin), .orders = first.orders });
        var next: [1]u8 = undefined;
        if (try std.Io.File.stdin().readStreaming(self.io, &.{&next}) != 1 or next[0] != 'd')
            return error.ExpectedDetails;
        try self.respond(try self.verify(pin));
    }
    fn refused(self: Namespace, status: []const u8) !void {
        try self.respond(.{ .status = status, .receipt = @as(?Receipt, null) });
    }
    fn seed(self: Namespace, book: Book) !void {
        // The two valid books intentionally have identical counts and sum.
        const shift: i64 = if (book == .north) 0 else 100;
        try self.stage(Header, book, 0, .orders, &.{
            .{ .id = 301, .cents = 1200 - shift }, .{ .id = 302, .cents = 0 },
            .{ .id = 303, .cents = -120 },         .{ .id = 304, .cents = 705 + shift },
        });
        try self.stage(Line, book, 0, .details, &.{
            .{ .id = 301, .number = 1, .cents = 1500 - shift }, .{ .id = 301, .number = 2, .cents = -300 },
            .{ .id = 302, .number = 1, .cents = 0 },            .{ .id = 303, .number = 1, .cents = -120 },
            .{ .id = 304, .number = 2, .cents = 300 },          .{ .id = 304, .number = 1, .cents = 400 + shift },
            .{ .id = 304, .number = 3, .cents = 5 },
        });
        const initial = try self.pair(book, 0, null);
        try self.create(selected, initial.root);
    }
    fn transition(self: Namespace, cmd: Command) !void {
        const before = try self.read(selected);
        const base = try self.verify(before);
        if (base.root.generation != 0) return error.AlreadyComplete;
        const book = base.root.book;
        switch (cmd) {
            .stage_headers => {
                const rows = try self.alloc.alloc(Header, base.orders.len + 1);
                @memcpy(rows[0..base.orders.len], base.orders);
                rows[base.orders.len] = .{ .id = 305, .cents = 420 };
                try self.stage(Header, book, 1, .orders, rows);
            },
            .stage_details => {
                const rows = try self.alloc.alloc(Line, base.details.len + 2);
                @memcpy(rows[0..base.details.len], base.details);
                rows[base.details.len] = .{ .id = 305, .number = 1, .cents = 500 };
                rows[base.details.len + 1] = .{ .id = 305, .number = 2, .cents = -80 };
                try self.stage(Line, book, 1, .details, rows);
            },
            .prepare => {
                const next = try self.pair(book, 1, try self.digest(before));
                try self.create(pending, next.root);
            },
            .publish, .cancel => {
                const proposal = self.read(pending) catch |err| switch (err) {
                    error.FileNotFound => return error.NoProposal,
                    else => return err,
                };
                const proposed = try self.verify(proposal);
                if (proposed.root.book != book or proposed.root.generation != 1 or
                    !std.mem.eql(u8, proposed.root.parent_sha256 orelse return error.NoBase, try self.digest(before)))
                    return error.WrongBase;
                // The sole selector change. Cancel only moves the private
                // proposal aside; it does not rewrite either published table.
                const to = if (cmd == .publish) selected else "cancelled.pair-proof";
                try self.dir.rename(pending, self.dir, to, self.io);
            },
            else => unreachable,
        }
    }
};

fn samePart(a: Part, b: Part) bool {
    return a.role == b.role and a.epoch == b.epoch and a.rows == b.rows and
        a.bytes == b.bytes and std.mem.eql(u8, a.sha256, b.sha256);
}
fn reconcile(hs: []const Header, ls: []const Line, generation: u8) !void {
    if (hs.len != 4 + @as(usize, generation) or ls.len != 7 + 2 * @as(usize, generation))
        return error.WrongSize;
    var matched: usize = 0;
    for (hs, 0..) |h, pos| {
        if (h.id != 301 + pos) return error.WrongOrder;
        var subtotal: i128 = 0;
        var seen: [3]bool = @splat(false);
        var count: usize = 0;
        for (ls) |l| {
            if (l.id != h.id) continue;
            if (l.number == 0 or l.number > seen.len or seen[l.number - 1]) return error.WrongItem;
            seen[l.number - 1] = true;
            subtotal += l.cents;
            count += 1;
        }
        if (count == 0 or subtotal != h.cents or std.mem.indexOfScalar(bool, seen[0..count], false) != null)
            return error.Unbalanced;
        matched += count;
    }
    if (matched != ls.len) return error.Unmatched;
}

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(a);
    if (args.len != 2) return error.ExpectedOneFixtureCommand;
    const cmd = std.meta.stringToEnum(Command, args[1]) orelse return error.UnknownFixtureCommand;
    const cwd = std.Io.Dir.cwd();
    const creating = cmd == .seed_north or cmd == .seed_south;
    if (creating) try cwd.createDir(io, ns, .default_dir);
    const dir = try cwd.openDir(io, ns, .{});
    defer dir.close(io);
    const owner: Namespace = .{ .dir = dir, .alloc = a, .io = io };
    if (cmd == .hold) return owner.heldRead();
    if (creating) {
        try owner.seed(if (cmd == .seed_north) .north else .south);
    } else if (cmd != .read) {
        owner.transition(cmd) catch |err| return switch (err) {
            error.NoProposal => owner.refused("not-prepared"),
            error.AlreadyComplete => owner.refused("already-selected"),
            else => err,
        };
    }
    try owner.respond(try owner.open());
}
