//! SCI's plugin descriptor is always a managed entry. A missing callback,
//! a familiar command name, --allow-* or dev mode cannot select native I/O.
const std = @import("std");

pub const Route = enum {
    not_db,
    init_schema,
    create_table,
    ingest_csv,
    insert_one,
    insert_batch,
    select_current,
    select_checkpointed,
    row_checkpointed,
    status_checkpointed,
};
fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
fn at(argv: []const []const u8, n: usize, s: []const u8) bool {
    return n < argv.len and eq(argv[n], s);
}

/// Positive allowlist. A new operation has no handler or filesystem authority
/// unless it gets an explicit route here AND in the exhaustive managed switch.
pub fn classify(argv: []const []const u8) error{ MissingSourcePath, UnexpectedArgument, ManagedCommandUnavailable }!Route {
    if (!at(argv, 1, "db")) return .not_db;
    if (argv.len < 3) return error.MissingSourcePath;
    const name = argv[2];
    if (eq(name, "init")) return .init_schema;
    if (eq(name, "create")) return .create_table;
    if (eq(name, "insert")) return .insert_one;
    if (eq(name, "insert-batch")) return .insert_batch;
    if (eq(name, "ingest")) return if (at(argv, 5, "--managed-csv")) .ingest_csv else error.ManagedCommandUnavailable;
    if (eq(name, "status")) return if (at(argv, 4, "--checkpointed")) .status_checkpointed else error.ManagedCommandUnavailable;
    if (eq(name, "row")) return if (at(argv, 5, "--checkpointed")) .row_checkpointed else error.UnexpectedArgument;
    if (eq(name, "select")) {
        if (at(argv, 4, "--current")) return .select_current;
        if (at(argv, 4, "--checkpointed")) return .select_checkpointed;
        return error.UnexpectedArgument;
    }
    for ([_][]const u8{ "register", "register-aot", "exec", "index-u64", "inspect", "snapshot", "restore", "recover", "verify", "compact", "lock", "unlock" }) |legacy|
        if (eq(name, legacy)) return error.ManagedCommandUnavailable;
    return error.UnexpectedArgument;
}

test "managed entry accepts only explicit object-operation shapes" {
    const t = std.testing;
    try t.expectEqual(Route.not_db, try classify(&.{ "sa", "other" }));
    try t.expectEqual(Route.select_current, try classify(&.{ "sa", "db", "select", "Orders", "--current" }));
    try t.expectEqual(Route.select_checkpointed, try classify(&.{ "sa", "db", "select", "Orders", "--checkpointed" }));
    try t.expectEqual(Route.row_checkpointed, try classify(&.{ "sa", "db", "row", "Orders", "0", "--checkpointed" }));
    try t.expectEqual(Route.status_checkpointed, try classify(&.{ "sa", "db", "status", "Orders", "--checkpointed" }));
    try t.expectEqual(Route.ingest_csv, try classify(&.{ "sa", "db", "ingest", "Orders", "daily.csv", "--managed-csv" }));
    try t.expectError(error.ManagedCommandUnavailable, classify(&.{ "sa", "db", "status", "Orders" }));
    try t.expectError(error.ManagedCommandUnavailable, classify(&.{ "sa", "db", "ingest", "Orders", "daily.csv" }));
    try t.expectError(error.ManagedCommandUnavailable, classify(&.{ "sa", "db", "verify", "Orders" }));
    try t.expectError(error.UnexpectedArgument, classify(&.{ "sa", "db", "future-action", "Orders" }));
}
