// A separate test process: intentionally fills the fixed cache with ordinary
// account names. Never takes cache slots away from the module's other suites.
const std = @import("std");
const table = @import("table");

test "normal registered WAL frontiers survive map growth and clean reset" {
    const count = table.GROUP_FRONTIER_SLOT_COUNT + 9;
    var owners: [count]table.GroupWalOwner = undefined;
    var name_buf: [48]u8 = undefined;
    for (&owners, 0..) |*owner, i| {
        const name = try std.fmt.bufPrint(&name_buf, "orders_{d}", .{i});
        owner.* = try table.groupWalRegister("ordinary-workspace", name);
        owner.publish(.{ .active = true, .projected_extra = 3, .frontier_len = i * 16, .frontier_epoch = i + 1 });
    }
    for (owners, 0..) |owner, i| {
        const name = try std.fmt.bufPrint(&name_buf, "orders_{d}", .{i});
        const view = table.groupWalState("ordinary-workspace", name);
        try std.testing.expect(view.active and view.projected_extra == 3 and view.frontier_len == i * 16 and view.frontier_epoch == i + 1);
        const again = try table.groupWalRegister("ordinary-workspace", name);
        try std.testing.expect(again.key.ptr == owner.key.ptr);
        owner.publish(.{});
        try std.testing.expectEqual(table.GroupWalState{}, table.groupWalState("ordinary-workspace", name));
    }
    // A normal deep project-directory label takes the nonallocating map scan.
    const unit = "business/archive/";
    var path: [17 * unit.len]u8 = undefined;
    for (0..17) |i| @memcpy(path[i * unit.len ..][0..unit.len], unit);
    const root = &path;
    const long = try table.groupWalRegister(root, "orders");
    long.publish(.{ .active = true, .frontier_len = 64, .frontier_epoch = 9 });
    try std.testing.expectEqual(@as(u64, 9), table.groupWalState(root, "orders").frontier_epoch);
    try std.testing.expect(!table.groupWalState(root, "receipts").active);
    long.publish(.{});
    try std.testing.expect(!table.groupWalState(root, "orders").active);
}
