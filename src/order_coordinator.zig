//! Storage-neutral sequencing for a single paired order append. No files,
//! selector encoding, locks, device assumptions, or proof source here.
//! The caller holds one writer and lends the pinned inputs and candidate
//! until readback. Keep a single instance of each in-flight value; these
//! local consumption guards are not cross-process deduplication.
const std = @import("std");

pub fn ForOrder(comptime P: type) type {
    return struct {
        const State = @import("order_state.zig").ForOrder(P);
        const Head = State.Head;
        const Snapshot = State.Snapshot;
        const Placement = State.Placement;

        pub const Prepared = struct {
            original: Head,
            candidate: *const P.Candidate,
            step: State.Step,
            phase: union(enum) { initial, staged: Placement, consumed } = .initial,

            pub fn begin(original: Head, current: Head, candidate: *const P.Candidate) !Prepared {
                try original.requireSame(current);
                return .{ .original = original, .candidate = candidate, .step = try current.advance(candidate) };
            }

            // Physical verification supplies no result or receipt. Remember
            // only the checked placement, not the staging buffers.
            pub fn verifyStage(self: *Prepared, intent: Placement, staged: Head, pair: Snapshot) !void {
                if (self.phase != .initial) return error.StageConsumed;
                try intent.verifyPrepared(self.original, self.candidate, staged, pair);
                // Borrow the original pinned history only. The adapter
                // may release its independently decoded staging view now.
                var checked = intent;
                checked.parent = self.original;
                self.phase = .{ .staged = checked };
            }

            // Revalidate the parent after staging. This hands the adapter
            // an expectation, not a claim that the switch actually occurred.
            pub fn beforeSwitch(self: *Prepared, current: Head) !AwaitingSelection {
                const intent = switch (self.phase) {
                    .initial => return error.NotStaged,
                    .consumed => return error.StageConsumed,
                    .staged => |placement| placement,
                };
                self.phase = .consumed;
                try self.original.requireSame(current);
                const plan = self.candidate.view.pending;
                try plan.verify(current.lookup(plan.request.number), self.candidate);
                return .{ .original = self.original, .candidate = self.candidate, .intent = intent };
            }
        };

        pub const AwaitingSelection = struct {
            original: Head,
            candidate: ?*const P.Candidate,
            intent: Placement,

            // The adapter supplies the independent, validated selected root
            // after its switch. Never accept new candidate or intent arguments.
            pub fn readback(self: *AwaitingSelection, current: Head, pair: Snapshot) !Selected {
                const candidate = self.candidate orelse return error.ReadbackConsumed;
                self.candidate = null;
                return .{ .picked = try self.intent.readback(self.original, candidate, current, pair) };
            }
        };

        pub const Selected = struct { picked: P.Chosen };

        // The external verifier, not this coordinator, establishes authority
        // and supplies the evidence type. Return only its exact proof after
        // matching the entire record, never convert a flag into evidence.
        pub fn WithEvidence(comptime Source: type) type {
            return struct {
                pub const Original = struct { proof: Source.Durable };

                pub fn requireMatch(picked: P.Chosen, proof: Source.Durable) !void {
                    if (!std.meta.eql(picked.record, proof.chosen.record)) return error.DifferentReceiptEvidence;
                }

                pub fn original(picked: P.Chosen, proof: Source.Durable) !Original {
                    try requireMatch(picked, proof);
                    return .{ .proof = proof };
                }

                pub fn confirmed(selected: Selected, evidence: Source.Verified) !Source.Durable {
                    if (evidence != .confirmed) return error.UnverifiedReceipt;
                    try requireMatch(selected.picked, evidence.confirmed);
                    return evidence.confirmed;
                }
            };
        }
    };
}
