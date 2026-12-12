//! Parser surface only. This does not load a plugin or exercise grants.
const std = @import("std");
const managed = @import("managed");

test "ordinary release order command routes and separate native maintenance" {
    const t = std.testing;
    const Case = struct { managed.Route, []const []const u8 };
    const schema = "Orders_2026.sadb-schema";
    const table = "Orders_2026";
    const read = "SELECT CENTS FROM Orders_2026 WHERE ID=?1";
    const write = "INSERT INTO Orders_2026 (ID,CENTS) VALUES (?1,?2)";
    const positive = [_]Case{
        .{ .init_schema, &.{ "sa", "db", "init", schema, "--stdout" } },
        .{ .create_table, &.{ "sa", "db", "create", schema, "--unique-u64=ID" } },
        .{ .ingest_csv, &.{ "sa", "db", "ingest", table, "orders.csv", "--managed-csv", "--require-unique-u64=ID" } },
        .{ .insert_one, &.{ "sa", "db", "insert", table, write, "--bind-i64=301", "--bind-i64=-495" } },
        .{ .insert_batch, &.{ "sa", "db", "insert-batch", table, write, "--rows=2", "--bind-i64=301", "--bind-i64=-495", "--bind-i64=302", "--bind-i64=0", "--require-unique-u64=ID" } },
        .{ .select_current, &.{ "sa", "db", "select", table, "--current", read, "--bind-i64=301" } },
        .{ .select_checkpointed, &.{ "sa", "db", "select", table, "--checkpointed", read, "--bind-i64=301" } },
        .{ .row_checkpointed, &.{ "sa", "db", "row", table, "0", "--checkpointed" } },
        .{ .status_checkpointed, &.{ "sa", "db", "status", table, "--checkpointed" } },
    };
    const n = @typeInfo(managed.Route).@"enum".field_names.len;
    var seen: [n]bool = @splat(false);
    seen[@backingInt(managed.Route.not_db)] = true;
    for (positive) |item| {
        const route = try managed.classify(item[1]);
        try t.expectEqual(item[0], route);
        try t.expect(!seen[@backingInt(route)]);
        seen[@backingInt(route)] = true;
    }
    for (seen) |checked| try t.expect(checked);
    for ([_][]const u8{ "verify", "snapshot", "restore" }) |operation| {
        try t.expectError(error.ManagedCommandUnavailable, managed.classify(&.{ "sa", "db", operation, table }));
    }
}
