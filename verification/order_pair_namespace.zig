//! Standalone verification executable, deliberately separate from the product.
//! One serial writer; readers can each hold a complete view. Only the Python driver creates the
//! working directories. There is no DB SDK, input path, dynamic leaf, or fallback.
const std = @import("std");
const ns = "private-order-proof.v1";
const selected = "selected.pair-proof";
const pending = "candidate.pair-proof";
const previous = "first.pair-proof";
const Command = enum { seed_north, seed_south, stage_headers, stage_details, prepare, publish, cancel, read, hold, lookup, confirm, prepare_next };
const Book = enum { north, south };
const Role = enum { orders, details };
const Tag = enum { order_test_only_v1 };
const Header = struct { id: u64, cents: i64 };
const Line = struct { id: u64, number: u64, cents: i64 };
const Receipt = struct { request: u64, generation: u8, id: u64, headers: u8, lines: u8 };
const Request = struct {
    number: u64,
    order: u64,
    total: i64,
    first: i64,
    second: ?i64,

    // This fixture never edits an accepted sale. The selected images
    // therefore retain the complete immutable request, not just its sum.
    fn matches(self: Request, view: View) bool {
        const r = view.root.receipt orelse return false;
        if (r.request != self.number or r.id != self.order or r.headers != 1 or
            r.lines != @as(u8, if (self.second == null) 1 else 2)) return false;
        var found = false;
        for (view.orders) |h| {
            if (h.id == self.order) found = h.cents == self.total;
        }
        if (!found) return false;
        var count: u8 = 0;
        for (view.details) |l| {
            if (l.id != self.order) continue;
            const amount = switch (l.number) {
                1 => self.first,
                2 => self.second orelse return false,
                else => return false,
            };
            if (amount != l.cents) return false;
            count += 1;
        }
        return count == r.lines;
    }
};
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

// The second selector binds the exact first selector by digest. No
// history scan: generation 1 needs no predecessor for a sale, generation 2
// retains the matching generation 1 decision and both of its images.
const Selection = struct {
    latest: View,
    earlier: ?View = null,

    fn find(self: Selection, number: u64) ?View {
        if (self.latest.root.receipt) |r| {
            if (r.request == number) return self.latest;
        }
        if (self.earlier) |first| {
            if (first.root.receipt.?.request == number) return first;
        }
        return null;
    }
};

fn Image(comptime Row: type) type {
    return struct { tag: Tag, book: Book, generation: u8, role: Role, epoch: u64, rows: []const Row };
}
fn name(generation: u8, role: Role) ![]const u8 {
    return switch (generation) {
        0 => if (role == .orders) "zero.headers-proof" else "zero.lines-proof",
        1 => if (role == .orders) "one.headers-proof" else "one.lines-proof",
        2 => if (role == .orders) "two.headers-proof" else "two.lines-proof",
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
        const image: Image(Row) = .{
            .tag = .order_test_only_v1,
            .book = book,
            .generation = generation,
            .role = role,
            .epoch = epoch(generation, role),
            .rows = rows,
        };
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
    fn pair(self: Namespace, book: Book, generation: u8, parent: ?[]const u8, request_id: u64) !View {
        var orders: Part = undefined;
        var details: Part = undefined;
        const hs = try self.part(Header, book, generation, .orders, &orders);
        const ls = try self.part(Line, book, generation, .details, &details);
        try reconcile(hs, ls, generation);
        const receipt: ?Receipt = if (generation != 0) .{
            .request = request_id,
            .generation = generation,
            .id = hs[hs.len - 1].id,
            .headers = 1,
            .lines = if (generation == 1) 2 else 1,
        } else null;
        const root: Decision = .{
            .tag = .order_test_only_v1,
            .book = book,
            .generation = generation,
            .parent_sha256 = parent,
            .orders = orders,
            .details = details,
            .receipt = receipt,
        };
        return .{ .root = root, .orders = hs, .details = ls };
    }
    fn verifyOne(self: Namespace, bytes: []const u8) !View {
        const decision = try self.decode(Decision, bytes);
        const number = if (decision.receipt) |r| r.request else 0;
        const loaded = try self.pair(decision.book, decision.generation, decision.parent_sha256, number);
        if (!samePart(decision.orders, loaded.root.orders) or !samePart(decision.details, loaded.root.details) or
            !std.meta.eql(decision.receipt, loaded.root.receipt)) return error.NotConfirmed;
        return loaded;
    }
    fn resolve(self: Namespace, bytes: []const u8) !Selection {
        const current = try self.verifyOne(bytes);
        if (current.root.generation != 2) return .{ .latest = current };

        const prior = try self.read(previous);
        const parent_hash = current.root.parent_sha256 orelse return error.NoBase;
        if (!std.mem.eql(u8, parent_hash, try self.digest(prior))) return error.WrongBase;
        const first = try self.verifyOne(prior);
        if (first.root.generation != 1 or first.root.book != current.root.book or
            first.root.receipt.?.request == current.root.receipt.?.request) return error.WrongBase;
        // An append must preserve every earlier row, including signed detail
        // amounts; matching totals and the cardinalities alone don't suffice.
        for (first.orders, 0..) |h, i| {
            if (!std.meta.eql(h, current.orders[i])) return error.WrongBase;
        }
        for (first.details, 0..) |l, i| {
            if (!std.meta.eql(l, current.details[i])) return error.WrongBase;
        }
        return .{ .latest = current, .earlier = first };
    }
    fn open(self: Namespace) !Selection {
        // No directory scan or independent choice of latest tables.
        return self.resolve(try self.read(selected));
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
        const first = (try self.resolve(pin)).latest;
        try self.respond(.{ .generation = first.root.generation, .root_sha256 = try self.digest(pin), .orders = first.orders });
        var next: [1]u8 = undefined;
        if (try std.Io.File.stdin().readStreaming(self.io, &.{&next}) != 1 or next[0] != 'd')
            return error.ExpectedDetails;
        try self.respond((try self.resolve(pin)).latest);
    }
    fn refused(self: Namespace, status: []const u8) !void {
        try self.respond(.{ .status = status, .receipt = @as(?Receipt, null) });
    }
    // Only selected receipts count. Absence is relative to this view,
    // not permission to retry or proof of a rollback.
    fn lookup(self: Namespace, number: u64) !void {
        const selection = try self.open();
        if (selection.find(number)) |matched|
            return self.respond(.{ .status = "confirmed", .receipt = matched.root.receipt.? });
        try self.refused("no-selected-receipt");
    }
    fn confirm(self: Namespace, request: Request) !void {
        const current = try self.open();
        if (current.find(request.number)) |matched| {
            if (!request.matches(matched)) return self.refused("request-conflict");
            // Confirm the original result, even after another publication.
            return self.respond(.{ .status = "confirmed", .receipt = matched.root.receipt.? });
        }
        if (current.latest.root.generation == 2) return self.refused("capacity-reached");
        self.transition(.publish, request.number, request) catch |err| return switch (err) {
            error.NoProposal => self.refused("not-prepared"),
            error.AlreadyComplete => self.refused("capacity-reached"),
            error.ProposalMismatch => self.refused("different-proposal"),
            else => err,
        };
        const result = (try self.open()).latest;
        if (!request.matches(result)) return error.NotConfirmed;
        try self.respond(.{ .status = "confirmed", .receipt = result.root.receipt.? });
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
        const initial = try self.pair(book, 0, null, 0);
        try self.create(selected, initial.root);
    }
    fn prepareNext(self: Namespace, base: View, before: []const u8, request_id: u64) !void {
        // Explicit second slot for the ordinary zero-valued order. Never
        // allocate a new slot on lookup or repeated confirmation.
        if (base.root.generation != 1) return error.NoProposal;
        if (base.root.receipt.?.request == request_id) return error.RequestConflict;
        // The fixture retains all private objects, also after cancellation.
        if (self.read(previous)) |_| {
            return error.AlreadyPrepared;
        } else |err| if (err != error.FileNotFound) return err;
        const book = base.root.book;
        const parent_digest = try self.digest(before);
        try self.dir.writeFile(self.io, .{ .sub_path = previous, .data = before, .flags = .{ .exclusive = true } });
        const sales = try self.alloc.alloc(Header, base.orders.len + 1);
        @memcpy(sales[0..base.orders.len], base.orders);
        sales[base.orders.len] = .{ .id = 306, .cents = 0 };
        try self.stage(Header, book, 2, .orders, sales);
        const lines = try self.alloc.alloc(Line, base.details.len + 1);
        @memcpy(lines[0..base.details.len], base.details);
        lines[base.details.len] = .{ .id = 306, .number = 1, .cents = 0 };
        try self.stage(Line, book, 2, .details, lines);
        const next = try self.pair(book, 2, parent_digest, request_id);
        try self.create(pending, next.root);
    }
    fn transition(self: Namespace, cmd: Command, request_id: u64, requested: ?Request) !void {
        const before = try self.read(selected);
        const base = (try self.resolve(before)).latest;
        const generation = base.root.generation;
        if (generation == 2) return error.AlreadyComplete;
        if (cmd == .prepare_next) return self.prepareNext(base, before, request_id);
        if (generation == 1 and cmd != .cancel and requested == null) return error.AlreadyComplete;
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
                const next = try self.pair(book, 1, try self.digest(before), request_id);
                try self.create(pending, next.root);
            },
            .publish, .cancel => {
                const proposal = self.read(pending) catch |err| switch (err) {
                    error.FileNotFound => return if (generation == 1) error.AlreadyComplete else error.NoProposal,
                    else => return err,
                };
                const proposed = (try self.resolve(proposal)).latest;
                if (proposed.root.book != book or proposed.root.generation != generation + 1 or
                    !std.mem.eql(u8, proposed.root.parent_sha256 orelse return error.NoBase, try self.digest(before)))
                    return error.WrongBase;
                if (requested) |request| {
                    if (!request.matches(proposed)) return error.ProposalMismatch;
                }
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
    const count_lines: usize = switch (generation) {
        0 => 7,
        1 => 9,
        2 => 10,
        else => return error.UnknownGeneration,
    };
    if (hs.len != 4 + @as(usize, generation) or ls.len != count_lines) return error.WrongSize;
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
    if (args.len < 2) return error.ExpectedOneFixtureCommand;
    const cmd = std.meta.stringToEnum(Command, args[1]) orelse return error.UnknownFixtureCommand;
    const valid = switch (cmd) {
        .lookup, .prepare_next => args.len == 3,
        .confirm => args.len == 6 or args.len == 7,
        .prepare => args.len == 2 or args.len == 3,
        else => args.len == 2,
    };
    if (!valid) return error.ExpectedFixtureArguments;
    const number = if (args.len > 2) try std.fmt.parseInt(u64, args[2], 10) else 8305;
    const cwd = std.Io.Dir.cwd();
    const creating = cmd == .seed_north or cmd == .seed_south;
    if (creating) try cwd.createDir(io, ns, .default_dir);
    const dir = try cwd.openDir(io, ns, .{});
    defer dir.close(io);
    const owner: Namespace = .{ .dir = dir, .alloc = a, .io = io };
    if (cmd == .lookup) return owner.lookup(number);
    if (cmd == .confirm) {
        const request: Request = .{
            .number = number,
            .order = try std.fmt.parseInt(u64, args[3], 10),
            .total = try std.fmt.parseInt(i64, args[4], 10),
            .first = try std.fmt.parseInt(i64, args[5], 10),
            .second = if (args.len == 7) try std.fmt.parseInt(i64, args[6], 10) else null,
        };
        if (@as(i128, request.first) + (request.second orelse 0) != request.total) return error.Mismatch;
        return owner.confirm(request);
    }
    if (cmd == .hold) return owner.heldRead();
    if (creating) {
        try owner.seed(if (cmd == .seed_north) .north else .south);
    } else if (cmd != .read) {
        owner.transition(cmd, number, null) catch |err| return switch (err) {
            error.NoProposal => owner.refused("not-prepared"),
            error.AlreadyComplete => owner.refused("already-selected"),
            error.RequestConflict => owner.refused("request-conflict"),
            error.AlreadyPrepared => owner.refused("slot-used"),
            else => err,
        };
    }
    try owner.respond((try owner.open()).latest);
}
