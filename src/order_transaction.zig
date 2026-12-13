//! Native order transaction against one previously verified selection.
//! The storage owner pins the two captures and complete, replay-checked
//! history through the transaction and any draft. No selector, slot limit,
//! directory, lock, transport, sync or ACK authority lives in this layer.
const std = @import("std");
const Allocator = std.mem.Allocator;

fn hash(bytes: []const u8) [32]u8 {
    var result: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &result, .{});
    return result;
}

pub fn ForOrder(comptime P: type, comptime header: []const u8, comptime detail: []const u8) type {
    return struct {
        const Self = @This();
        const State = @import("order_state.zig").ForOrder(P);
        const Snapshot = @import("order_snapshot.zig").ForOrder(P);
        pub const View = Snapshot.View;
        pub const Held = Snapshot.Held;

        parent: State.Head,
        orders: P.Capture,
        details: P.Capture,

        // This binds the owner's already verified history to BOTH native
        // members. A current-only read is not evidence of a missing request.
        pub fn bind(parent: State.Head, pair: State.Snapshot) !Self {
            if (!std.meta.eql(parent.base, pair.base)) return error.DifferentBase;
            if (parent.records.len != parent.base.generation) return error.MissingHistory;
            if (!std.meta.eql(pair.base.orders.schema_sha, hash(header)) or
                !std.meta.eql(pair.base.details.schema_sha, hash(detail))) return error.UnsupportedShape;
            for (parent.records, 1..) |record, i| {
                if (record.generation != i or !std.meta.eql(record.database_sha, parent.base.database_sha) or
                    (i == parent.records.len and !std.meta.eql(record.selected_sha, parent.base.selected_sha)))
                    return error.UnverifiedReceipt;
            }
            try P.validatePair(pair.base, pair.orders, pair.details);
            return .{ .parent = parent, .orders = pair.orders, .details = pair.details };
        }

        pub fn capture(self: Self) State.Snapshot {
            return .{ .base = self.parent.base, .orders = self.orders, .details = self.details };
        }

        pub fn read(self: Self) View {
            return Snapshot.borrowed(self.parent, self.orders, self.details);
        }

        const Proposal = struct {
            parent: State.Head,
            pair: P.Candidate,

            // The writer supplies a fresh pinned selection under its own
            // lock. A stale retry may already have been chosen. Only a
            // still-current candidate needs an identical complete prefix.
            pub fn recheck(self: *const Proposal, current: Self) !P.Retry {
                const id = self.pair.view.pending.request.number;
                const decision = try self.pair.reconcile(current.parent.lookup(id));
                if (decision == .candidate_current) try self.parent.requireSame(current.parent);
                return decision;
            }
        };

        pub const Draft = union(enum) {
            chosen: P.Chosen,
            pending: Proposal,

            pub fn deinit(self: *Draft) void {
                if (self.* == .pending) self.pending.pair.deinit();
                self.* = undefined;
            }
        };

        // Prepare directly from the pinned TableMeta, columns and indexes.
        // Do not synthesize new metadata or rebuild the previous append.
        pub fn prepare(self: Self, allocator: Allocator, id: u64, parts: []const P.Part) !Draft {
            const check = self.parent.lookup(id);
            const image = P.materialize(allocator, check, self.orders, self.details, parts) catch |err| switch (err) {
                error.MatchingRequest => return if (check.prior == .chosen)
                    .{ .chosen = check.prior.chosen }
                else
                    error.IncompleteReceipt,
                else => return err,
            };
            return .{ .pending = .{ .parent = self.parent, .pair = image } };
        }
    };
}
