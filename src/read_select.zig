//! A deliberately small prepared SELECT. Query text contains identifiers and one
//! positional placeholder only. Binding is a separate typed value, never text
//! substitution. No storage access or ambient authority lives in this module.
const std = @import("std");
pub const max_columns = 8;
pub const Binding = union(enum) { integer: i64, sql_null };
pub const Plan = struct {
    columns: [max_columns][]const u8 = undefined,
    len: usize = 0,
    from: []const u8,
    predicate: []const u8,
};
const ParseError = error{UnsupportedSelect};
const Tokens = struct {
    text: []const u8,
    pos: usize = 0,

    fn space(s: *Tokens) void {
        while (s.pos < s.text.len and std.mem.indexOfScalar(u8, " \t\n\r", s.text[s.pos]) != null) s.pos += 1;
    }
    fn id(s: *Tokens) ParseError![]const u8 {
        s.space();
        const first = s.pos;
        if (first == s.text.len or !(std.ascii.isAlphabetic(s.text[first]) or s.text[first] == '_')) return error.UnsupportedSelect;
        s.pos += 1;
        while (s.pos < s.text.len and (std.ascii.isAlphanumeric(s.text[s.pos]) or s.text[s.pos] == '_')) s.pos += 1;
        if (s.pos - first > 128) return error.UnsupportedSelect;
        return s.text[first..s.pos];
    }
    // A conservative, fixed subset: where SQL would need contextual keyword
    // handling or quoting, refuse rather than interpret it as a physical name.
    // This table of language keywords is data; the runtime never loads SQLite.
    fn identifier(s: *Tokens) ParseError![]const u8 {
        const name = try s.id();
        const words = "ABORT ACTION ADD AFTER ALL ALTER ALWAYS ANALYZE AND AS ASC ATTACH AUTOINCREMENT BEFORE BEGIN BETWEEN BY CASCADE CASE CAST CHECK COLLATE COLUMN COMMIT CONFLICT CONSTRAINT CREATE CROSS CURRENT CURRENT_DATE CURRENT_TIME CURRENT_TIMESTAMP DATABASE DEFAULT DEFERRABLE DEFERRED DELETE DESC DETACH DISTINCT DO DROP EACH ELSE END ESCAPE EXCEPT EXCLUDE EXCLUSIVE EXISTS EXPLAIN FAIL FALSE FILTER FIRST FOLLOWING FOR FOREIGN FROM FULL GENERATED GLOB GROUP GROUPS HAVING IF IGNORE IMMEDIATE IN INDEX INDEXED INITIALLY INNER INSERT INSTEAD INTERSECT INTO IS ISNULL JOIN KEY LAST LEFT LIKE LIMIT MATCH MATERIALIZED NATURAL NO NOT NOTHING NOTNULL NULL NULLS OF OFFSET ON OR ORDER OTHERS OUTER OVER PARTITION PLAN PRAGMA PRECEDING PRIMARY QUERY RAISE RANGE RECURSIVE REFERENCES REGEXP REINDEX RELEASE RENAME REPLACE RESTRICT RETURNING RIGHT ROLLBACK ROW ROWS SAVEPOINT SELECT SET TABLE TEMP TEMPORARY THEN TIES TO TRANSACTION TRIGGER TRUE UNBOUNDED UNION UNIQUE UPDATE USING VACUUM VALUES VIEW VIRTUAL WHEN WHERE WINDOW WITH WITHOUT";
        var it = std.mem.tokenizeScalar(u8, words, ' ');
        while (it.next()) |keyword_name| if (std.ascii.eqlIgnoreCase(name, keyword_name)) return error.UnsupportedSelect;
        return name;
    }
    fn keyword(s: *Tokens, expect: []const u8) ParseError!void {
        if (!std.ascii.eqlIgnoreCase(try s.id(), expect)) return error.UnsupportedSelect;
    }
    fn punct(s: *Tokens, byte: u8) bool {
        s.space();
        if (s.pos == s.text.len or s.text[s.pos] != byte) return false;
        s.pos += 1;
        return true;
    }
};

/// Returned slices borrow immutable SQL text for this plan's lifetime.
pub fn prepare(sql: []const u8) ParseError!Plan {
    if (sql.len == 0 or sql.len > 4096) return error.UnsupportedSelect;
    var tokens = Tokens{ .text = sql };
    var plan = Plan{ .from = undefined, .predicate = undefined };
    try tokens.keyword("select");
    while (true) {
        if (plan.len == max_columns) return error.UnsupportedSelect;
        plan.columns[plan.len] = try tokens.identifier();
        plan.len += 1;
        if (!tokens.punct(',')) break;
    }
    try tokens.keyword("from");
    plan.from = try tokens.identifier();
    try tokens.keyword("where");
    plan.predicate = try tokens.identifier();
    if (!tokens.punct('=') or !tokens.punct('?')) return error.UnsupportedSelect;
    // "?1" is the same single binding. No whitespace is accepted inside it.
    if (tokens.pos < sql.len and sql[tokens.pos] == '1') tokens.pos += 1;
    _ = tokens.punct(';');
    tokens.space();
    if (tokens.pos != sql.len) return error.UnsupportedSelect;
    return plan;
}

pub const Insert = struct {
    into: []const u8,
    columns: [max_columns][]const u8 = undefined,
    len: usize = 0,
};

/// A positional INSERT plan. Only explicit complete columns and independently
/// supplied single-row integer bindings are supported; SQL is never expanded.
pub fn prepareInsert(text: []const u8) ParseError!Insert {
    if (text.len == 0 or text.len > 4096) return error.UnsupportedSelect;
    var t = Tokens{ .text = text };
    try t.keyword("insert");
    try t.keyword("into");
    var plan = Insert{ .into = try t.identifier() };
    if (!t.punct('(')) return error.UnsupportedSelect;
    while (true) {
        if (plan.len == max_columns) return error.UnsupportedSelect;
        const name = try t.identifier();
        for (plan.columns[0..plan.len]) |earlier| if (std.ascii.eqlIgnoreCase(name, earlier)) return error.UnsupportedSelect;
        plan.columns[plan.len] = name;
        plan.len += 1;
        if (!t.punct(',')) break;
    }
    if (!t.punct(')')) return error.UnsupportedSelect;
    try t.keyword("values");
    if (!t.punct('(')) return error.UnsupportedSelect;
    for (0..plan.len) |i| {
        if (i != 0 and !t.punct(',')) return error.UnsupportedSelect;
        if (!t.punct('?')) return error.UnsupportedSelect;
        if (t.pos < text.len and std.ascii.isDigit(text[t.pos])) {
            if (text[t.pos] != '1' + @as(u8, @intCast(i))) return error.UnsupportedSelect;
            t.pos += 1;
        }
    }
    if (!t.punct(')')) return error.UnsupportedSelect;
    _ = t.punct(';');
    t.space();
    if (t.pos != text.len) return error.UnsupportedSelect;
    return plan;
}

test "separately bound single row INSERT names and positions" {
    const p = try prepareInsert("INSERT INTO Orders_2026 (CENTS, id) VALUES (?1, ?2);");
    try std.testing.expectEqualStrings("Orders_2026", p.into);
    try std.testing.expectEqual(@as(usize, 2), p.len);
    try std.testing.expectEqualStrings("CENTS", p.columns[0]);
    for ([_][]const u8{ "INSERT INTO Orders_2026 (ID, id) VALUES (?,?)", "INSERT INTO Orders_2026 (ID) VALUES (1)", "INSERT INTO Orders_2026 (ID) VALUES (?2)" }) |q| try std.testing.expectError(error.UnsupportedSelect, prepareInsert(q));
}

/// Read a plain little-endian integer column; widening before comparison keeps
/// unsigned and signed semantics distinct, including the full u64 range.
pub fn cell(data: []const u8, row: usize, width: usize, signed: bool) error{VerifyFailed}!i128 {
    const off = std.math.mul(usize, row, width) catch return error.VerifyFailed;
    if (off > data.len or width > data.len - off) return error.VerifyFailed;
    const part = data[off..][0..width];
    return switch (width) {
        1 => if (signed) @as(i8, @bitCast(part[0])) else @as(i128, part[0]),
        2 => if (signed) std.mem.readInt(i16, part[0..2], .little) else @as(i128, std.mem.readInt(u16, part[0..2], .little)),
        4 => if (signed) std.mem.readInt(i32, part[0..4], .little) else @as(i128, std.mem.readInt(u32, part[0..4], .little)),
        8 => if (signed) std.mem.readInt(i64, part[0..8], .little) else @as(i128, std.mem.readInt(u64, part[0..8], .little)),
        else => error.VerifyFailed,
    };
}

test "prepare typed order query and reject ordinary unsupported SQL shapes" {
    const q = try prepare(" Select Cents , id FROM Orders_2026 WHERE ID = ?1; ");
    try std.testing.expectEqual(@as(usize, 2), q.len);
    try std.testing.expectEqualStrings("Cents", q.columns[0]);
    try std.testing.expectEqualStrings("Orders_2026", q.from);
    try std.testing.expectEqualStrings("ID", q.predicate);
    for ([_][]const u8{ "SELECT * FROM Orders_2026", "SELECT ID FROM Orders_2026 WHERE ID=2", "SELECT ID FROM Orders_2026 WHERE ID=? ORDER BY ID", "SELECT ID FROM Orders_2026 WHERE ID=?2", "SELECT DISTINCT FROM Orders_2026 WHERE ID=?" }) |sql| {
        try std.testing.expectError(error.UnsupportedSelect, prepare(sql));
    }
    const ff: [8]u8 = @splat(0xff);
    for ([_]usize{ 1, 2, 4, 8 }) |w| {
        try std.testing.expectEqual(@as(i128, -1), try cell(&ff, 0, w, true));
        try std.testing.expectEqual((@as(i128, 1) << @as(u7, @intCast(w * 8))) - 1, try cell(&ff, 0, w, false));
    }
}
