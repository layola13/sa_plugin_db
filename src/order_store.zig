//! One explicitly selected, bounded in-process order book. No directory,
//! filesystem or plugin entry. Views and drafts are borrowed from a single
//! open book; finish all readers and draft users before destroy. A draft
//! belongs to one submitter. Sharing the store needs a thread-safe allocator.
const std = @import("std");
const db = @import("table.zig");
const Allocator = std.mem.Allocator;
const Digest = [32]u8;
const Sha256 = std.crypto.hash.sha2.Sha256;
pub const Domain = enum { private_order_memory_v1 };
pub const Availability = enum { complete, unavailable, uncertain };

fn hash(bytes: []const u8) Digest {
    var sha: Digest = undefined;
    Sha256.hash(bytes, &sha, .{});
    return sha;
}
fn hex(a: Allocator, bytes: []const u8) ![]const u8 {
    return a.dupe(u8, &std.fmt.bytesToHex(hash(bytes), .lower));
}

pub fn ForOrder(comptime P: type, comptime init: type, comptime header: []const u8, comptime detail: []const u8) type {
    if (!@import("builtin").is_test) @compileError("isolated order storage is internal to the opt-in test target");
    return struct {
        const Self = @This();
        const Selection = std.atomic.Value(*const Root);
        const empty_columns: [3]db.RawColumnBytes = @splat(.{ .bytes = &.{} });
        const limit = 3;

        // Retain the complete ancestry until close. This bounds storage,
        // keeps borrowed readers stable and prevents selection pointer reuse.
        const Root = struct {
            arena: std.heap.ArenaAllocator,
            previous: ?*const Root,
            base: P.Base,
            orders: P.Capture,
            details: P.Capture,
            records: []const P.Receipt,
            image: ?P.Candidate,

            fn check(root: *const Root, number: u64) P.Check {
                const found = for (root.records) |r| {
                    if (r.request.number == number) break P.Prior{ .chosen = .{ .record = r } };
                } else P.Prior.checked_absent;
                return .{ .number = number, .parent = root.base, .prior = found };
            }
        };
        const Member = struct { columns: []const db.RawColumnBytes, index: []const u8 };
        pub const View = struct {
            base: P.Base,
            orders: Member,
            details: Member,
            receipts: []const P.Receipt,
            image: ?*const P.Candidate,

            pub fn receipt(view: View, number: u64) ?P.Receipt {
                for (view.receipts) |r| if (r.request.number == number) return r;
                return null;
            }
            pub fn chosen(view: View, number: u64) ?P.Chosen {
                return .{ .record = view.receipt(number) orelse return null };
            }
            pub fn orderCents(view: View, id: u64) ?i64 {
                return (view.image orelse return null).orderCents(id);
            }
            pub fn lineCents(view: View, id: u64, line: u64) ?i64 {
                return (view.image orelse return null).lineCents(id, line);
            }
        };
        // There is no independent order or line submission primitive.
        const Draft = struct {
            origin: *const Root,
            image: ?P.Candidate,

            fn deinit(draft: *Draft) void {
                if (draft.image) |*c| c.deinit();
            }
        };

        // The pure memory coordinator can return its own idempotent result.
        // A held disk projection has no such authority, even after reopen.
        pub const Stage = union(enum) {
            original: P.Receipt,
            pending: Draft,

            pub fn deinit(stage: *Stage) void {
                if (stage.* == .pending) stage.pending.deinit();
                stage.* = undefined;
            }
        };
        pub const HeldStage = union(enum) {
            chosen: P.Chosen,
            pending: Draft,

            pub fn deinit(stage: *HeldStage) void {
                if (stage.* == .pending) stage.pending.deinit();
                stage.* = undefined;
            }
        };
        pub const Result = union(enum) { accepted: P.Receipt, original: P.Receipt, reprepare, full };

        allocator: Allocator,
        origin: *const Root,
        selected: Selection,
        scope: enum { memory, held_selection },

        // The root owns a materialized candidate. Build fresh TableMeta for
        // the next preparation, borrowing its immutable columns and indexes.
        fn capture(a: Allocator, comptime pair: bool, base: P.Base, columns: []const db.RawColumnBytes, index: []const u8) !P.Capture {
            const name = if (pair) "OrderLines_2026" else "Orders_2026";
            const version = if (pair) base.details else base.orders;
            const meta = try a.create(db.TableMeta);
            meta.* = try init.compile(a, name, name ++ ".sadb-schema", if (pair) detail else header);
            meta.epoch = version.epoch;
            meta.row_count = version.rows;
            const files = try a.alloc(db.FileMeta, columns.len);
            for (files, columns) |*file, col| {
                file.* = .{ .path = "", .bytes = col.bytes.len, .sha256 = try hex(a, col.bytes) };
            }
            if (version.rows != 0) {
                meta.segments = try a.alloc(db.SegmentMeta, 1);
                meta.segments[0] = .{ .id = 0, .rows = version.rows, .files = files };
                meta.next_segment_id = 1;
            }
            meta.indexes = try a.alloc(db.IndexMeta, 1);
            meta.indexes[0] = try init.make_index(a, .{
                .kind = if (pair) .u64_pair else .u64,
                .column_index = 0,
                .column_index2 = if (pair) 1 else null,
                .unique = true,
            });
            meta.indexes[0].bytes = index.len;
            meta.indexes[0].sha256 = try hex(a, index);
            return .{ .database_sha = base.database_sha, .selected_sha = base.selected_sha, .meta = meta, .columns = columns, .index = index };
        }

        pub fn create(allocator: Allocator, domain: Domain, owner: Digest) !*Self {
            switch (domain) {
                .private_order_memory_v1 => {},
            }
            const base: P.Base = .{
                .database_sha = owner,
                .selected_sha = hash(&("private-order-memory.empty\x00".* ++ owner)),
                .generation = 0,
                .orders = .{ .rows = 0, .epoch = 3, .schema_sha = hash(header) },
                .details = .{ .rows = 0, .epoch = 4, .schema_sha = hash(detail) },
            };
            return initial(allocator, base, &.{}, null);
        }

        // The trusted private decoder has validated the entire chain and
        // the one selected pair. Never substitute a memory-only root digest.
        pub fn fromSelected(allocator: Allocator, selected: *const @import("order_read_test.zig").Captured(P)) !*Self {
            const records = selected.receipts orelse return error.ReceiptUnavailable;
            const base = selected.tip.base;
            if (records.len == 0 or records.len > limit or base.generation != records.len) return error.UnverifiedReceipt;
            if (!std.meta.eql(base.orders.schema_sha, hash(header)) or !std.meta.eql(base.details.schema_sha, hash(detail)))
                return error.UnsupportedShape;
            var image = try selected.ownTip(allocator);
            errdefer image.deinit();
            const receipt = records[records.len - 1];
            const proof = try image.reconcile(selected.lookup(receipt.request.number));
            if (proof != .chosen or !std.meta.eql(receipt, proof.chosen.record)) return error.UnverifiedReceipt;
            return initial(allocator, base, records, image);
        }

        fn initial(allocator: Allocator, base: P.Base, history: []const P.Receipt, image: ?P.Candidate) !*Self {
            var arena = std.heap.ArenaAllocator.init(allocator);
            errdefer arena.deinit();
            const a = arena.allocator();
            const root = try a.create(Root);
            const records = try a.dupe(P.Receipt, history);
            const orders = if (image) |c|
                try capture(a, false, base, &c.view.orders.columns, c.view.orders.index.entries)
            else
                try capture(a, false, base, empty_columns[0..2], &.{});
            const details = if (image) |c|
                try capture(a, true, base, &c.view.details.columns, c.view.details.index.entries)
            else
                try capture(a, true, base, &empty_columns, &.{});
            root.* = .{
                .arena = arena,
                .previous = null,
                .base = base,
                .orders = orders,
                .details = details,
                .records = records,
                .image = image,
            };
            const book = try allocator.create(Self);
            book.* = .{ .allocator = allocator, .origin = root, .selected = Selection.init(root), .scope = if (image == null) .memory else .held_selection };
            return book;
        }

        pub fn destroy(book: *Self) void {
            var current: ?*const Root = book.selected.load(.acquire);
            while (current) |root| {
                current = root.previous;
                if (root.image) |frozen| {
                    var image = frozen;
                    image.deinit();
                }
                const arena = root.arena;
                arena.deinit();
            }
            book.allocator.destroy(book);
        }

        pub fn read(book: *const Self) View {
            const root = book.selected.load(.acquire);
            return .{
                .base = root.base,
                .orders = .{ .columns = root.orders.columns, .index = root.orders.index },
                .details = .{ .columns = root.details.columns, .index = root.details.index },
                .receipts = root.records,
                .image = if (root.image) |*c| c else null,
            };
        }

        pub fn prepare(book: *const Self, number: u64, parts: []const P.Part, availability: Availability) !Stage {
            if (book.scope != .memory) return error.ExternalSelectionOnly;
            return switch (try book.stageCandidate(number, parts, availability)) {
                .chosen => |picked| .{ .original = picked.record },
                .pending => |draft| .{ .pending = draft },
            };
        }

        pub fn prepareHeld(book: *const Self, number: u64, parts: []const P.Part, availability: Availability) !HeldStage {
            if (book.scope != .held_selection) return error.NotSelectedDomain;
            return book.stageCandidate(number, parts, availability);
        }

        fn stageCandidate(book: *const Self, number: u64, parts: []const P.Part, availability: Availability) !HeldStage {
            const current = book.selected.load(.acquire);
            // External evidence may stop a submission, never override a
            // selected receipt or supply a claim of absence.
            switch (availability) {
                .complete => {},
                .unavailable => return error.ReceiptUnavailable,
                .uncertain => return error.ReceiptUncertain,
            }
            const check = current.check(number);
            const image = P.materialize(book.allocator, check, current.orders, current.details, parts) catch |err| switch (err) {
                error.MatchingRequest => return if (check.prior == .chosen)
                    .{ .chosen = check.prior.chosen }
                else
                    error.IncompleteReceipt,
                else => return err,
            };
            return .{ .pending = .{ .origin = book.origin, .image = image } };
        }

        // Invoked only after select() verifies this is a memory book.
        fn resolve(root: *const Root, image: *const P.Candidate) !?Result {
            return switch (try image.reconcile(root.check(image.view.pending.request.number))) {
                .chosen => |picked| .{ .original = picked.record },
                .reprepare => .reprepare,
                .candidate_current => null,
            };
        }

        // Borrow a whole candidate, never an individual member or a receipt.
        // The existing private publisher must re-read the selected parent
        // under its own writer lock; only that publisher can advance it.
        pub fn forPublisher(book: *const Self, draft: *const Draft) !*const P.Candidate {
            if (book.scope != .held_selection) return error.NotSelectedDomain;
            if (draft.origin != book.origin) return error.DifferentDatabase;
            const image = if (draft.image) |*c| c else return error.AlreadySelected;
            if (book.origin.records.len == limit) return error.HistoryFull;
            const plan = image.view.pending;
            try plan.verify(book.origin.check(plan.request.number), image);
            return image;
        }

        pub fn select(book: *Self, draft: *Draft) !Result {
            if (book.scope != .memory) return error.ExternalSelectionOnly;
            if (draft.origin != book.origin) return error.DifferentDatabase;
            const image = if (draft.image) |*c| c else return error.AlreadySelected;
            const parent = book.selected.load(.acquire);
            if (try resolve(parent, image)) |result| return result;
            if (parent.records.len == limit) return .full;

            const both = image.view;
            const decision = both.pending;
            var base = parent.base;
            base.generation = decision.next_generation;
            base.selected_sha = hash(&("private-order-memory.selected\x00".* ++ decision.decision_sha));
            base.orders.epoch += 1;
            base.orders.rows = both.orders.rows;
            base.details.epoch += 1;
            base.details.rows = both.details.rows;
            const id: usize = @intCast(parent.base.orders.rows * 8);
            const receipt: P.Receipt = .{
                .database_sha = base.database_sha,
                .generation = base.generation,
                .selected_sha = base.selected_sha,
                .decision_sha = decision.decision_sha,
                .request = decision.request,
                .order_id = std.mem.readInt(u64, both.orders.columns[0].bytes[id..][0..8], .little),
                .headers = base.orders.rows - parent.base.orders.rows,
                .lines = base.details.rows - parent.base.details.rows,
            };
            var arena = std.heap.ArenaAllocator.init(book.allocator);
            var moved = false;
            defer if (!moved) arena.deinit();
            const a = arena.allocator();
            const next = try a.create(Root);
            const records = try a.alloc(P.Receipt, parent.records.len + 1);
            @memcpy(records[0..parent.records.len], parent.records);
            records[parent.records.len] = receipt;
            const orders = try capture(a, false, base, &both.orders.columns, both.orders.index.entries);
            const details = try capture(a, true, base, &both.details.columns, both.details.index.entries);
            next.* = .{
                .arena = arena,
                .previous = parent,
                .base = base,
                .orders = orders,
                .details = details,
                .records = records,
                .image = image.*,
            };
            // All fallible work is complete. The exact receipt and both
            // full images become visible through this single pointer.
            if (book.selected.cmpxchgStrong(parent, next, .acq_rel, .acquire)) |newer| {
                return (try resolve(newer, image)) orelse error.StaleParent;
            }
            moved = true;
            draft.image = null;
            return .{ .accepted = receipt };
        }
    };
}
