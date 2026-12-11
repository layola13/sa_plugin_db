// A bounded, opt-in application import. It never resolves/reopens the source
// path itself or submits a prefix of the CSV as a transaction.
const std = @import("std");
const api = @import("plugin_api");
const schema = @import("schema.zig");
const query = @import("read_select.zig");
const table = @import("table.zig");
const view = @import("published_status.zig");

const max_bytes: usize = 32 * 1024;
const max_rows: usize = table.max_managed_batch_rows;
const Batch = struct {
    plan: query.Insert,
    rows: u32 = 0,
    values: [max_rows * query.max_columns]i64 = undefined,
};

fn csvLeaf(name: []const u8) bool {
    if (name.len < 5 or name.len > 255 or !std.mem.endsWith(u8, name, ".csv")) return false;
    for (name[0 .. name.len - 4]) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') return false;
    return true;
}

// CSV cells in this operation are single-line identifiers or integer
// literals. Quoted representations of either are accepted. Text, NULL,
// escaping and quoted multiline fields are not expressed by this subset.
fn cell(raw: []const u8) ![]const u8 {
    var s = std.mem.trim(u8, raw, " \t\r");
    if (s.len >= 2 and s[0] == '"' and s[s.len - 1] == '"') s = s[1 .. s.len - 1];
    if (s.len == 0 or std.mem.indexOfScalar(u8, s, '"') != null) return error.ManagedCsvFields;
    return s;
}

fn number(raw: []const u8) !i64 {
    const s = try cell(raw);
    const d = if (s[0] == '-' or s[0] == '+') s[1..] else s;
    if (d.len == 0) return error.ManagedCsvFields;
    for (d) |c| if (!std.ascii.isDigit(c)) return error.ManagedCsvFields;
    return std.fmt.parseInt(i64, s, 10) catch error.ManagedCsvFields;
}

fn parse(name: []const u8, bytes: []const u8, batch: *Batch) !void {
    batch.* = .{ .plan = .{ .into = name } };
    if (bytes.len == 0) return error.ManagedCsvFields;
    if (bytes.len > max_bytes) return error.ManagedCsvLimit;
    var it = std.mem.splitScalar(u8, bytes, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        var fields = std.mem.splitScalar(u8, line, ',');
        if (batch.plan.len == 0) {
            while (fields.next()) |f| {
                const k = try cell(f);
                if (!schema.isTableIdentifier(k) or batch.plan.len == query.max_columns) return error.ManagedCsvFields;
                for (batch.plan.columns[0..batch.plan.len]) |p| if (std.ascii.eqlIgnoreCase(p, k)) return error.ManagedCsvFields;
                batch.plan.columns[batch.plan.len] = k;
                batch.plan.len += 1;
            }
            continue;
        }
        if (batch.rows == max_rows) return error.ManagedCsvLimit;
        for (0..batch.plan.len) |c| {
            const f = fields.next() orelse return error.ManagedCsvFields;
            batch.values[@as(usize, batch.rows) * batch.plan.len + c] = try number(f);
        }
        if (fields.next() != null) return error.ManagedCsvFields;
        batch.rows += 1;
    }
    if (batch.rows == 0) return error.ManagedCsvFields;
}

pub fn ingest(ctx: *const api.Context, a: std.mem.Allocator, argv: []const []const u8, stdout: *std.Io.Writer) !u8 {
    if (argv.len < 7 or !schema.isTableIdentifier(argv[3]) or !csvLeaf(argv[4])) return error.ManagedCsvFields;
    const key_prefix = "--require-unique-u64=";
    var key: ?[]const u8 = null;
    for (argv[6..]) |opt| {
        if (std.mem.startsWith(u8, opt, key_prefix)) {
            if (key != null or !schema.isTableIdentifier(opt[key_prefix.len..])) return error.ManagedCsvFields;
            key = opt[key_prefix.len..];
        } else if (!std.mem.eql(u8, opt, "--allow-read") and !std.mem.startsWith(u8, opt, "--allow-read=") and
            !std.mem.eql(u8, opt, "--allow-write") and !std.mem.startsWith(u8, opt, "--allow-write=")) return error.UnexpectedArgument;
    }
    const required_key = key orelse return error.ManagedCsvFields;
    const source = api.projectLeafBytesLimited(ctx, a, argv[4], max_bytes) catch |err| switch (err) {
        error.BrokerLeafTooLarge => return error.ManagedCsvLimit,
        else => |other| return other,
    };
    defer a.free(source);
    var batch: Batch = undefined;
    try parse(argv[3], source, &batch);
    const n = @as(usize, batch.rows) * batch.plan.len;
    const receipt = try view.insert(ctx, a, argv[3], batch.plan, batch.values[0..n], required_key, batch.rows);
    try stdout.print("publication: confirmed\ninserted: {d}\nrows: {d}\nepoch: {d}\n", .{ batch.rows, receipt.rows, receipt.epoch });
    return 0;
}
