//! Read-only interpretation of a normal native publish over an older managed
//! append log. No file access here: all borrowed historical bytes must still
//! be witnessed in the caller's authorized physical snapshot before use.
const std = @import("std");
const table = @import("table.zig");

pub const Historical = struct {
    first: u64,
    view: table.PlainView,
};
pub const Captured = struct {
    live: table.PlainView,
    active_offset: usize = 0,
    history: ?Historical = null,
    pub fn deinit(self: Captured, a: std.mem.Allocator) void {
        a.free(self.live.rows);
        if (self.history) |past| a.free(past.view.rows);
    }
};

const Frame = struct { payload: []const u8, next: usize };
// A boundary hint, NOT validation. The existing full CRC/operation/transaction
// parser subsequently consumes both slices in their entirety, with no gap.
fn peek(data: []const u8, at: usize) ?Frame {
    if (at > data.len or data.len - at < 13) return null;
    const n: usize = std.mem.readInt(u32, data[at..][0..4], .little);
    if (n == 0 or n > data.len - at - 12) return null;
    return .{ .payload = data[at + 4 ..][0..n], .next = at + n + 12 };
}
fn startEpoch(p: []const u8) ?u64 {
    if (p.len != 17 or p[0] != 1) return null;
    return std.mem.readInt(u64, p[9..17], .little);
}

/// An untrusted format hint; callers must still verify both pieces fully.
pub fn startsEarlier(wal: []const u8, epoch: u64) bool {
    const h = peek(wal, 0) orelse return false;
    return (startEpoch(h.payload) orelse return false) < epoch;
}

/// Only a current SELECT may interpret pending-row edits. If the captured
/// stream also contains history, keep both parts on the stricter original
/// path, including its byte-for-byte corroboration against authorized columns.
pub fn captureForRead(a: std.mem.Allocator, count: u64, epoch: u64, max: u64, width: u64, wal: []const u8) !Captured {
    if (startsEarlier(wal, epoch)) return capture(a, count, epoch, max, width, wal);
    return .{ .live = try table.currentReadRows(a, count, epoch, max, width, wal) };
}

pub fn capture(a: std.mem.Allocator, count: u64, epoch: u64, max: u64, width: u64, wal: []const u8) !Captured {
    if (wal.len > 1024 * 1024 or count > max) return error.BoundAppendUnsupported;
    const head = peek(wal, 0);
    const e: ?u64 = if (head) |h| startEpoch(h.payload) else null;
    if (e == null or e.? >= epoch) return .{ .live = try table.currentPlainRows(a, count, epoch, max, width, wal) };
    const row = peek(wal, head.?.next) orelse return error.BoundAppendUnsupported;
    if (row.payload.len < 10 or row.payload[0] != 2 or row.payload[1] != 1) return error.BoundAppendUnsupported;
    const first = std.mem.readInt(u64, row.payload[2..10], .little);
    var split = row.next;
    while (split < wal.len) {
        const frame = peek(wal, split) orelse return error.BoundAppendUnsupported;
        if (startEpoch(frame.payload)) |base| if (base >= epoch) break;
        split = frame.next;
    }
    const past = try table.currentPlainRows(a, first, e.?, count, width, wal[0..split]);
    errdefer a.free(past.rows);
    if (past.rows.len == 0 or past.tip_epoch > epoch or past.tip_rows > count) return error.BoundAppendUnsupported;
    const live = try table.currentPlainRows(a, count, epoch, max, width, wal[split..]);
    return .{ .live = live, .active_offset = split, .history = .{ .first = first, .view = past } };
}
