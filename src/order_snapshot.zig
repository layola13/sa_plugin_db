//! Read-only native order projection. The owner must already have checked
//! one complete root; this module neither opens a directory nor selects it.
//! A View borrows through the source's lifetime. retain() copies that *same*
//! selection into a private arena with one owner and one deinit; no shared
//! refcount, mutable candidate, writer, claim of delivery or durable receipt.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub fn ForOrder(comptime P: type) type {
    return struct {
        const Head = @import("order_state.zig").ForOrder(P).Head;
        const Columns = @FieldType(P.Capture, "columns");
        const Column = @typeInfo(Columns).pointer.child;

        const Member = struct {
            columns: Columns,
            index: []const u8,

            fn copy(self: Member, a: Allocator) !Member {
                const columns = try a.alloc(Column, self.columns.len);
                for (columns, self.columns) |*out, column| out.* = .{ .bytes = try a.dupe(u8, column.bytes) };
                return .{ .columns = columns, .index = try a.dupe(u8, self.index) };
            }
        };

        pub const View = struct {
            base: P.Base,
            orders: Member,
            details: Member,
            receipts: []const P.Receipt,

            pub fn head(self: View) Head {
                return .{ .base = self.base, .records = self.receipts };
            }
            pub fn receipt(self: View, number: u64) ?P.Receipt {
                return (self.chosen(number) orelse return null).record;
            }
            pub fn chosen(self: View, number: u64) ?P.Chosen {
                return switch (self.head().lookup(number).prior) {
                    .chosen => |r| r,
                    else => null,
                };
            }
            pub fn orderCents(self: View, id: u64) ?i64 {
                return P.indexedTotal(self.orders.index, self.orders.columns[1].bytes, id);
            }
            pub fn lineCents(self: View, id: u64, line: u64) ?i64 {
                return P.indexedAmount(self.details.index, self.details.columns[2].bytes, id, line);
            }

            // Never reload a live root between copies. The caller must keep
            // the borrowed view alive only until this function returns.
            pub fn retain(self: View, allocator: Allocator) !Held {
                if (self.receipts.len != self.base.generation) return error.MissingHistory;
                var arena = std.heap.ArenaAllocator.init(allocator);
                errdefer arena.deinit();
                const a = arena.allocator();
                const frozen = View{
                    .base = self.base,
                    .orders = try self.orders.copy(a),
                    .details = try self.details.copy(a),
                    .receipts = try a.dupe(P.Receipt, self.receipts),
                };
                return .{ .arena = arena, .frozen = frozen };
            }
        };

        // read() lends only immutable selected data through deinit(). The
        // allocator is the caller's existing native store allocator.
        pub const Held = struct {
            arena: std.heap.ArenaAllocator,
            frozen: View,

            pub fn read(self: *const Held) View {
                return self.frozen;
            }
            pub fn deinit(self: *Held) void {
                self.arena.deinit();
                self.* = undefined;
            }
        };

        pub fn borrowed(checked: Head, orders: P.Capture, details: P.Capture) View {
            return .{
                .base = checked.base,
                .orders = .{ .columns = orders.columns, .index = orders.index },
                .details = .{ .columns = details.columns, .index = details.index },
                .receipts = checked.records,
            };
        }
    };
}
