//! Two independent submitters and one independent pinned reader. Only the
//! opt-in pilot calls this. No storage I/O or alternate selection algorithm.
const std = @import("std");
const t = std.testing;
const Event = std.Io.Event;
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;
const Order = enum { left, right, together };

const Ticket = struct {
    at_allocation: Event = .unset,
    start: *Event,
    parked: bool = false,
};
threadlocal var selecting: ?*Ticket = null;

// The normal allocator is shared by this book and all its drafts. Stop each
// submitter once, after its first successful new allocation in select(). That
// is after loading and checking the real parent and before the one root CAS.
// Never hold an allocator lock while waiting. No failed or altered allocations.
const Tracker = struct {
    live: std.atomic.Value(usize) = .init(0),

    fn allocator(self: *Tracker) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = allocate, .resize = resize, .remap = remap, .free = free } };
    }
    fn allocate(context: *anyopaque, n: usize, alignment: Alignment, ra: usize) ?[*]u8 {
        const self: *Tracker = @ptrCast(@alignCast(context));
        const bytes = t.allocator.rawAlloc(n, alignment, ra) orelse return null;
        _ = self.live.fetchAdd(1, .monotonic);
        if (selecting) |ticket| {
            selecting = null;
            ticket.parked = true;
            ticket.at_allocation.set(t.io);
            ticket.start.waitUncancelable(t.io);
        }
        return bytes;
    }
    fn resize(_: *anyopaque, bytes: []u8, alignment: Alignment, n: usize, ra: usize) bool {
        return t.allocator.rawResize(bytes, alignment, n, ra);
    }
    fn remap(_: *anyopaque, bytes: []u8, alignment: Alignment, n: usize, ra: usize) ?[*]u8 {
        return t.allocator.rawRemap(bytes, alignment, n, ra);
    }
    fn free(context: *anyopaque, bytes: []u8, alignment: Alignment, ra: usize) void {
        const self: *Tracker = @ptrCast(@alignCast(context));
        t.allocator.rawFree(bytes, alignment, ra);
        _ = self.live.fetchSub(1, .monotonic);
    }
};

fn Exercise(comptime P: type, comptime Book: type, comptime Call: type, comptime stage: anytype) type {
    return struct {
        const Outcome = union(enum) { accepted: P.Receipt, original: P.Receipt, conflict, reprepare };
        const Submitter = struct {
            book: *Book,
            call: Call,
            ticket: Ticket,
            finished: Event = .unset,
            answer: anyerror!Outcome = error.NotStarted,
            resume_writer: Event = .unset,
            resumed: Event = .unset,
            requested: bool = false,
            second: anyerror!Outcome = error.NotStarted,

            fn run(self: *@This()) void {
                self.answer = self.submit(true);
                self.ticket.at_allocation.set(t.io);
                self.finished.set(t.io);
                self.resume_writer.waitUncancelable(t.io);
                if (self.requested) self.second = self.submit(false);
                self.resumed.set(t.io);
            }

            fn submit(self: *@This(), coordinate: bool) !Outcome {
                var work = try stage(self.book, self.call);
                defer work.deinit();
                try t.expect(work == .pending);
                if (coordinate) selecting = &self.ticket;
                defer selecting = null;
                const answer = self.book.select(&work.pending) catch |err| switch (err) {
                    error.RequestConflict => {
                        try t.expect(work.pending.image != null);
                        return .conflict;
                    },
                    else => return err,
                };
                // Only the selected image transferred its arena to the book.
                try t.expectEqual(answer == .accepted, work.pending.image == null);
                return switch (answer) {
                    .accepted => |r| .{ .accepted = r },
                    .original => |r| .{ .original = r },
                    .reprepare => .reprepare,
                    .full => error.UnexpectedCapacity,
                };
            }
        };

        const Seen = struct {
            base: P.Base,
            orders: @FieldType(Book.View, "orders"),
            details: @FieldType(Book.View, "details"),
            receipts: []const P.Receipt,
            hits: [2]struct { header: ?i64, lines: [4]?i64, receipt: ?P.Receipt },
            absent_header: ?i64,
            absent_line: ?i64,
        };
        const Reader = struct {
            book: *const Book,
            calls: []const Call,
            missing: u64,
            pinned: Event = .unset,
            first: Event = .unset,
            pinned_first: Event = .unset,
            last: Event = .unset,
            held_empty: Seen = undefined,
            held_first: Seen = undefined,
            current: Seen = undefined,

            fn observe(self: *@This(), view: Book.View) Seen {
                var seen = Seen{
                    .base = view.base,
                    .orders = view.orders,
                    .details = view.details,
                    .receipts = view.receipts,
                    .hits = undefined,
                    .absent_header = view.orderCents(self.missing),
                    .absent_line = view.lineCents(self.missing, 1),
                };
                for (&seen.hits, self.calls) |*hit, c| {
                    hit.header = view.orderCents(c.order);
                    hit.receipt = view.receipt(c.request);
                    for (&hit.lines, 1..) |*line, n| line.* = view.lineCents(c.order, n);
                }
                return seen;
            }
            fn run(self: *@This()) void {
                const empty = self.book.read();
                self.pinned.set(t.io);
                self.first.waitUncancelable(t.io);
                const middle = self.book.read();
                self.pinned_first.set(t.io);
                self.last.waitUncancelable(t.io);
                // Query both held views *after* the last publication.
                self.held_empty = self.observe(empty);
                self.held_first = self.observe(middle);
                self.current = self.observe(self.book.read());
            }
        };

        fn run(a: Allocator, input: anytype, order: Order, tracker: *Tracker) ![]const u8 {
            const book = try Book.create(tracker.allocator(), input.tag, input.owner);
            defer book.destroy();
            var reader = Reader{ .book = book, .calls = input.calls, .missing = input.missing_order };
            const reading = try std.Thread.spawn(.{}, Reader.run, .{&reader});
            var joined = false;
            defer if (!joined) {
                reader.first.set(t.io);
                reader.last.set(t.io);
                reading.join();
            };
            reader.pinned.waitUncancelable(t.io);

            var starts: [2]Event = .{ .unset, .unset };
            var workers: [2]Submitter = undefined;
            var threads: [2]std.Thread = undefined;
            var spawned: usize = 0;
            defer {
                for (&starts) |*e| e.set(t.io);
                for (workers[0..spawned]) |*w| w.resume_writer.set(t.io);
                for (threads[0..spawned]) |thread| thread.join();
            }
            for (&workers, input.calls, 0..) |*w, c, i| {
                w.* = .{ .book = book, .call = c, .ticket = .{ .start = &starts[if (order == .together) 0 else i] } };
                threads[i] = try std.Thread.spawn(.{}, Submitter.run, .{w});
                spawned += 1;
            }
            for (&workers) |*w| {
                w.ticket.at_allocation.waitUncancelable(t.io);
                try t.expect(w.ticket.parked);
            }
            try t.expectEqual(@as(u64, 0), book.read().base.generation);
            if (order == .together) {
                starts[0].set(t.io);
            } else {
                const first: usize = if (order == .left) 0 else 1;
                starts[first].set(t.io);
                workers[first].finished.waitUncancelable(t.io);
                try t.expect((try workers[first].answer) == .accepted);
                starts[1 - first].set(t.io);
            }
            for (&workers) |*w| w.finished.waitUncancelable(t.io);
            const replies = [2]Outcome{ try workers[0].answer, try workers[1].answer };
            try t.expect((replies[0] == .accepted) != (replies[1] == .accepted));
            const winner: usize = if (replies[0] == .accepted) 0 else 1;
            try t.expectEqual(@as(u64, 1), book.read().base.generation);
            reader.first.set(t.io);
            reader.pinned_first.waitUncancelable(t.io);
            // Only an explicit client decision permits a fresh preparation.
            var again: ?P.Receipt = null;
            if (replies[1 - winner] == .reprepare) {
                const late = &workers[1 - winner];
                late.requested = true;
                late.resume_writer.set(t.io);
                late.resumed.waitUncancelable(t.io);
                again = (try late.second).accepted;
            }
            const latest = book.read();
            var replay = try stage(book, input.calls[winner]);
            defer replay.deinit();
            try t.expectEqualDeep(replies[winner].accepted, replay.original);
            try t.expectEqualDeep(latest.base, book.read().base);
            reader.last.set(t.io);
            reading.join();
            joined = true;
            return std.json.Stringify.valueAlloc(a, .{
                .replies = replies,
                .reprepared = again,
                .replay = replay.original,
                .held_empty = reader.held_empty,
                .held_first = reader.held_first,
                .current = reader.current,
            }, .{ .emit_strings_as_arrays = true });
        }
    };
}

pub fn run(comptime P: type, comptime Book: type, comptime Call: type, comptime stage: anytype, a: Allocator, input: anytype, release: []const u8) !void {
    const order = std.meta.stringToEnum(Order, release) orelse return error.InvalidSchedule;
    if (input.calls.len != 2) return error.OutsidePlan;
    for (input.calls) |c| if (c.action != .submit or c.lines.len > 3) return error.OutsidePlan;
    var tracker: Tracker = .{};
    const encoded = try Exercise(P, Book, Call, stage).run(a, input, order, &tracker);
    try t.expectEqual(@as(usize, 0), tracker.live.load(.acquire));
    try std.Io.File.stdout().writeStreamingAll(t.io, encoded);
}
