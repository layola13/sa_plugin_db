//! A read-only view of the epoch named by one published manifest. This never
//! claims to have read the WAL tip or verified segment/index contents.
const std = @import("std");
const plugin = @import("plugin_api");
const schema = @import("schema.zig");

const Manifest = struct {
    magic: []const u8,
    version: u32,
    table_name: []const u8,
    epoch: u64,
    meta_path: []const u8,
    meta_sha256: []const u8,
    meta_bytes: u64,
};
const File = struct { path: []const u8, bytes: u64, sha256: []const u8 };
const Segment = struct { id: u64, rows: u64, files: []const File };
const Column = struct {
    name: []const u8 = "", stride: u32, ty: []const u8, logical_type: u32 = 0, logical_scale: i64 = 0, nullable: bool = false,
};
const ReadIndex=struct{kind:[]const u8,column_index:u64,column_index2:?u64=null,store_name:?[]const u8=null,unique:bool};
const Metadata = struct {
    magic: []const u8,
    version: u32,
    table_name: []const u8,
    epoch: u64,
    row_count: u64,
    max_rows: u64,
    row_bytes: u64,
    columns: []const Column,
    locked: bool,
    segments: []const Segment,
    indexes: []const ReadIndex = &.{}, dicts: []const std.json.Value = &.{}, blobs: []const std.json.Value = &.{},
};

pub const View = struct { rows: u64, segments: usize, epoch: u64, locked: bool };

fn details(ctx: *const plugin.Context, alloc: std.mem.Allocator, table_name: []const u8) !std.json.Parsed(Metadata) {
    if (!schema.isTableIdentifier(table_name)) return error.InvalidPath;
    const manifest_leaf = try std.fmt.allocPrint(alloc, "{s}.manifest", .{table_name});
    defer alloc.free(manifest_leaf);
    const manifest_bytes = try plugin.projectLeafBytes(ctx, alloc, manifest_leaf);
    defer alloc.free(manifest_bytes);
    return detailsFromManifest(ctx,alloc,table_name,manifest_bytes);
}

fn detailsFromManifest(ctx:*const plugin.Context,alloc:std.mem.Allocator,table_name:[]const u8,manifest_bytes:[]const u8)!std.json.Parsed(Metadata) {
    if (manifest_bytes.len > 1024 * 1024) return error.InvalidFormat;
    const manifest = std.json.parseFromSlice(Manifest, alloc, manifest_bytes, .{}) catch |err|
        return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidFormat;
    defer manifest.deinit();
    const m = manifest.value;
    if (!std.mem.eql(u8, m.magic, "sa-db-table-manifest") or m.version != 1 or
        !std.mem.eql(u8, m.table_name, table_name) or m.meta_sha256.len != 64 or
        m.meta_bytes == 0 or m.meta_bytes > 16 * 1024 * 1024) return error.VerifyFailed;
    // A manifest is data, not authorization. Construct the only permitted
    // versioned filename from the validated logical name and the typed epoch.
    const meta_leaf = try std.fmt.allocPrint(alloc, "{s}.meta.{d}", .{ table_name, m.epoch });
    defer alloc.free(meta_leaf);
    if (!std.mem.eql(u8, m.meta_path, meta_leaf)) return error.VerifyFailed;
    const meta_bytes = try plugin.projectLeafBytes(ctx, alloc, meta_leaf);
    defer alloc.free(meta_bytes);
    if (meta_bytes.len != m.meta_bytes) return error.VerifyFailed;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(meta_bytes, &digest, .{});
    const text = std.fmt.bytesToHex(digest, .lower);
    if (!std.mem.eql(u8, &text, m.meta_sha256)) return error.VerifyFailed;

    const meta = std.json.parseFromSlice(Metadata, alloc, meta_bytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err|
        return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidFormat;
    errdefer meta.deinit();
    const v = meta.value;
    if (!std.mem.eql(u8, v.magic, "sa-db-table-meta") or v.version != 1 or
        !std.mem.eql(u8, v.table_name, table_name) or v.epoch != m.epoch or v.row_count > v.max_rows) return error.VerifyFailed;
    var total: u64 = 0;
    for (v.segments) |seg| total = std.math.add(u64, total, seg.rows) catch return error.VerifyFailed;
    if (total != v.row_count) return error.VerifyFailed;
    return meta;
}

pub fn load(ctx: *const plugin.Context, alloc: std.mem.Allocator, table_name: []const u8) !View {
    const m = try details(ctx, alloc, table_name);
    defer m.deinit();
    return .{ .rows = m.value.row_count, .segments = m.value.segments.len, .epoch = m.value.epoch, .locked = m.value.locked };
}

pub const Row = struct { epoch: u64, bytes: []u8 };

fn supportedInteger(c: Column) bool {
    if (c.nullable or c.logical_type != 0 or c.logical_scale != 0) return false;
    const types = [_][]const u8{ "u8", "i8", "u16", "i16", "u32", "i32", "u64", "i64" };
    const widths = [_]u32{ 1, 1, 2, 2, 4, 4, 8, 8 };
    for (types, widths) |t, w| if (std.mem.eql(u8, c.ty, t)) return c.stride == w;
    return false;
}

/// Only the engine's generated column name for this exact table, segment and
/// column, optionally its canonical earlier rewrite epoch. A metadata string
/// is not a grant and cannot name a different column even in the same table.
fn columnName(allocator: std.mem.Allocator, table_name: []const u8, seg: u64, col: usize, epoch: u64, stored: []const u8) ![]u8 {
    const base = try std.fmt.allocPrint(allocator, "{s}.col{d}.{d}.dat", .{ table_name, col, seg });
    if (std.mem.eql(u8, base, stored)) return base;
    defer allocator.free(base);
    if (!std.mem.startsWith(u8, stored, base)) return error.VerifyFailed;
    const suffix = stored[base.len..];
    if (suffix.len < 3 or !std.mem.eql(u8, suffix[0..2], ".e")) return error.VerifyFailed;
    const n = std.fmt.parseUnsigned(u64, suffix[2..], 10) catch return error.VerifyFailed;
    if (n > epoch) return error.VerifyFailed;
    const version = try std.fmt.allocPrint(allocator, "{s}.e{d}", .{ base, n });
    errdefer allocator.free(version);
    if (!std.mem.eql(u8, version, stored)) return error.VerifyFailed;
    return version;
}

/// Return a fixed-width integer row from the selected published generation.
/// Each selected segment column requires its own host-granted pinned object.
pub fn readRow(ctx: *const plugin.Context, alloc: std.mem.Allocator, table_name: []const u8, row: u64) !Row {
    const meta = try details(ctx, alloc, table_name);
    defer meta.deinit();
    const m = meta.value;
    if (row >= m.row_count) return error.RowNotCheckpointed;
    if (m.columns.len == 0 or m.columns.len > 64 or m.row_bytes == 0 or m.row_bytes > 512)
        return error.UnsupportedPublishedRow;
    var prior: u64 = 0;
    const segment = for (m.segments) |segment| {
        if (row - prior < segment.rows) break segment;
        prior += segment.rows; // details() verified the complete sum without overflow.
    } else return error.VerifyFailed;
    if (segment.files.len != m.columns.len) return error.VerifyFailed;
    const names = try alloc.alloc([]u8, m.columns.len);
    var count: usize = 0;
    defer {
        for (names[0..count]) |name| alloc.free(name);
        alloc.free(names);
    }
    var width: u64 = 0;
    var aggregate: u64 = 0;
    for (m.columns, segment.files, 0..) |col, file, i| {
        if (!supportedInteger(col)) return error.UnsupportedPublishedRow;
        width += col.stride;
        const expected = std.math.mul(u64, segment.rows, col.stride) catch return error.VerifyFailed;
        if (file.bytes != expected or file.sha256.len != 64) return error.VerifyFailed;
        if (file.bytes > 16 * 1024 * 1024) return error.UnsupportedPublishedRow;
        aggregate += file.bytes;
        if (aggregate > 64 * 1024 * 1024) return error.UnsupportedPublishedRow;
        names[i] = try columnName(alloc, table_name, segment.id, i, m.epoch, file.path);
        count += 1;
    }
    if (width != m.row_bytes) return error.VerifyFailed;
    const out = try alloc.alloc(u8, @intCast(width));
    errdefer alloc.free(out);
    var dest: usize = 0;
    for (m.columns, segment.files, names) |col, file, name| {
        const data = try plugin.projectLeafBytes(ctx, alloc, name);
        defer alloc.free(data);
        if (data.len != file.bytes) return error.VerifyFailed;
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
        const hex = std.fmt.bytesToHex(digest, .lower);
        if (!std.mem.eql(u8, &hex, file.sha256)) return error.VerifyFailed;
        const off: usize = @intCast((row - prior) * col.stride);
        @memcpy(out[dest..][0..col.stride], data[off..][0..col.stride]);
        dest += col.stride;
    }
    return .{ .epoch = m.epoch, .bytes = out };
}

const sql = @import("read_select.zig");

fn resolveColumn(m: Metadata, name: []const u8) !usize {
    var found: ?usize = null;
    for (m.columns, 0..) |c, i| {
        if (std.ascii.eqlIgnoreCase(name, c.name)) {
            if (found != null or !supportedInteger(c)) return error.UnsupportedSelect;
            found = i;
        }
    }
    return found orelse error.UnsupportedSelect;
}

fn selectColumn(ctx: *const plugin.Context, a: std.mem.Allocator, m: Metadata, seg: Segment, i: usize, total: *u64) ![]u8 {
    const f = seg.files[i];
    const expected = std.math.mul(u64, seg.rows, m.columns[i].stride) catch return error.VerifyFailed;
    if (expected != f.bytes or f.sha256.len != 64) return error.VerifyFailed;
    if (f.bytes > 16 * 1024 * 1024 or f.bytes > 64 * 1024 * 1024 - total.*) return error.SelectLimit;
    total.* += f.bytes;
    const leaf = try columnName(a, m.table_name, seg.id, i, m.epoch, f.path);
    defer a.free(leaf);
    const bytes = try plugin.projectLeafBytes(ctx, a, leaf);
    errdefer a.free(bytes);
    if (bytes.len != expected) return error.VerifyFailed;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    if (!std.mem.eql(u8, &hex, f.sha256)) return error.VerifyFailed;
    return bytes;
}

const prepared = @import("prepared_select.zig");

/// Ephemeral adapter: callers may keep the owned statement, never this
/// adapter or its capability context beyond the current host invocation.
pub const StatementReader = struct {
    ctx: *const plugin.Context,
    table_name: []const u8,
    current: bool,

    pub fn load(reader: *const StatementReader, a: std.mem.Allocator, plan: sql.Plan, binding: sql.Binding) !prepared.Snapshot {
        return if (reader.current)
            selectCurrent(reader.ctx, a, reader.table_name, plan, binding)
        else
            select(reader.ctx, a, reader.table_name, plan, binding);
    }
};

/// Execute solely against a single verified manifest generation. No WAL opens,
/// implicit checkpoint, SQL strings as paths, or partial output on later denial.
fn select(ctx: *const plugin.Context, a: std.mem.Allocator, table_name: []const u8, plan: sql.Plan, binding: sql.Binding) !prepared.Snapshot {
    if (!std.ascii.eqlIgnoreCase(plan.from, table_name)) return error.UnsupportedSelect;
    const document = try details(ctx, a, table_name);
    defer document.deinit();
    return selectView(ctx,a,document.value,plan,binding,null);
}

/// Present state at a successful shared-lock capture during this invocation.
/// Immutable checkpoint bytes read afterwards must verify against this exact
/// generation; missing grants or unverified log shapes cannot yield a miss.
fn selectCurrent(ctx:*const plugin.Context,a:std.mem.Allocator,name:[]const u8,plan:sql.Plan,binding:sql.Binding)!prepared.Snapshot {
    if(!schema.isTableIdentifier(name) or !std.ascii.eqlIgnoreCase(plan.from,name))return error.UnsupportedSelect;
    const leaf=try std.fmt.allocPrint(a,"{s}.manifest",.{name});defer a.free(leaf);
    const bytes=try plugin.projectLeafBytes(ctx,a,leaf);defer a.free(bytes);
    if(bytes.len>32768)return error.CurrentSnapshotUnavailable;
    const doc=try detailsFromManifest(ctx,a,name,bytes);defer doc.deinit();
    const m=doc.value;
    if(m.locked or m.columns.len==0 or m.columns.len>8 or m.row_bytes==0 or m.row_bytes>64 or
        m.indexes.len>1 or m.dicts.len!=0 or m.blobs.len!=0) return error.CurrentSnapshotUnavailable;
    if(m.indexes.len==1){
        const ix=m.indexes[0];
        if(!ix.unique or !std.mem.eql(u8,ix.kind,"u64") or ix.column_index>=m.columns.len or ix.column_index2!=null or ix.store_name!=null or
            !std.mem.eql(u8,m.columns[@intCast(ix.column_index)].ty,"u64"))return error.CurrentSnapshotUnavailable;
    }
    // A SELECT is a verified row scan; it neither opens an ungranted index
    // object nor assumes that a read alone enforced a business constraint.
    var width:u64=0;
    for(m.columns)|c|{
        if(!supportedInteger(c))return error.CurrentSnapshotUnavailable;
        width+=c.stride;
    }
    if(width!=m.row_bytes)return error.VerifyFailed;
    var sha:[32]u8=undefined;std.crypto.hash.sha2.Sha256.hash(bytes,&sha,.{});
    const wal=try plugin.projectCurrentWal(ctx,a,name,m.epoch,sha);defer a.free(wal);
    const view=@import("managed_wal_lineage.zig").captureForRead(a,m.row_count,m.epoch,m.max_rows,m.row_bytes,wal) catch |err|
        return if(err==error.OutOfMemory)error.OutOfMemory else error.CurrentSnapshotUnavailable;
    defer view.deinit(a);
    if(view.live.tip_rows>1024*1024)return error.SelectLimit;
    return selectView(ctx,a,m,plan,binding,view);
}

fn selectView(ctx:*const plugin.Context,a:std.mem.Allocator,m:Metadata,plan:sql.Plan,binding:sql.Binding,current:?@import("managed_wal_lineage.zig").Captured)!prepared.Snapshot {
    if (m.columns.len == 0 or m.columns.len > 64 or m.row_count > 1024 * 1024 or m.segments.len > 4096) return error.SelectLimit;
    const pred = try resolveColumn(m, plan.predicate);
    var project: [sql.max_columns]usize = undefined;
    var needed: [64]bool = @splat(false);
    needed[pred] = true;
    for (plan.columns[0..plan.len], 0..) |name, n| {
        project[n] = try resolveColumn(m,name);
        needed[project[n]] = true;
    }
    var out: prepared.Snapshot = .{ .allocator = a, .current = current != null,
        .epoch = if (current) |v| v.live.tip_epoch else m.epoch };
    errdefer out.deinit();
    for (project[0..plan.len]) |index| try out.addColumn(m.columns[index].name);
    var cell_values: [sql.max_columns]i64 = undefined;
    var total_bytes: u64 = 0;
    const history = if (current) |v| v.history else null;
    var seen_segments = std.AutoHashMap(u64, void).init(a);
    defer seen_segments.deinit();
    var segment_end: u64 = 0;
    var witnessed: usize = 0;
    for (m.segments) |seg| {
        if (seg.files.len != m.columns.len) return error.VerifyFailed;
        const segment_first = segment_end;
        segment_end = std.math.add(u64, segment_first, seg.rows) catch return error.VerifyFailed;
        const lo = if (history) |h| @max(segment_first, h.first) else 0;
        const hi = if (history) |h| @min(segment_end, h.view.tip_rows) else 0;
        if (history != null and (try seen_segments.getOrPut(seg.id)).found_existing) return error.VerifyFailed;
        var data: [64]?[]u8 = @splat(null);
        defer for (&data) |*buf| { if (buf.*) |bytes| a.free(bytes); };
        var col_offset: usize = 0;
        for (needed[0..m.columns.len],0..) |need,i| {
            // A grant to one projected column is NOT a grant to corroborate
            // the whole historical row. Each required source is requested
            // through the existing object gate; fail before returning ANY rows.
            if (need or lo < hi) data[i] = try selectColumn(ctx,a,m,seg,i,&total_bytes);
            const stride = m.columns[i].stride;
            if (lo < hi) {
                const h = history.?;
                for (@intCast(lo)..@intCast(hi)) |absolute| {
                    const source = (@as(usize, absolute) - @as(usize, @intCast(segment_first))) * stride;
                    const original = h.view.rows[absolute - @as(usize, @intCast(h.first))];
                    if (!std.mem.eql(u8, original[col_offset..][0..stride], data[i].?[source..][0..stride]))
                        return error.CurrentSnapshotUnavailable;
                }
            }
            if (lo < hi) col_offset += stride;
        }
        if (lo < hi) witnessed += @intCast(hi - lo);
        // SQL "=" never matches NULL; still authorize/verify every required
        // input object for the declared plan, regardless of its parameter.
        const value = switch (binding) { .integer => |v| v, .sql_null => continue };
        for (0..@intCast(seg.rows)) |r| {
            const c = m.columns[pred];
            if (try sql.cell(data[pred].?,r,c.stride,c.ty[0]=='i') != value) continue;
            for (project[0..plan.len],0..) |index,n| {
                const col = m.columns[index];
                const number = try sql.cell(data[index].?,r,col.stride,col.ty[0]=='i');
                cell_values[n] = std.math.cast(i64,number) orelse return error.SelectLimit;
            }
            try out.appendRow(cell_values[0..plan.len]);
        }
    }
    if (history) |h| if (witnessed != h.view.rows.len) return error.CurrentSnapshotUnavailable;
    if(current)|v|{
        var offsets:[8]usize=undefined;
        var start:usize=0;
        for(m.columns,0..)|c,i|{offsets[i]=start;start+=c.stride;}
        if(binding==.integer) for(v.live.rows)|row|{
            const c=m.columns[pred];
            if(try sql.cell(row[offsets[pred]..],0,c.stride,c.ty[0]=='i')!=binding.integer)continue;
            for(project[0..plan.len],0..)|index,n|{
                const col=m.columns[index];
                const value=try sql.cell(row[offsets[index]..],0,col.stride,col.ty[0]=='i');
                cell_values[n] = std.math.cast(i64,value) orelse return error.SelectLimit;
            }
            try out.appendRow(cell_values[0..plan.len]);
        };
    }
    return out;
}

/// Fetch only canonical source objects to prepare a single managed append.
pub fn insert(ctx:*const plugin.Context,a:std.mem.Allocator,table_name:[]const u8,plan:sql.Insert,values:[]const i64,key:?[]const u8,count:u32)!plugin.BoundAppendResponse {
    if(!schema.isTableIdentifier(table_name) or !std.ascii.eqlIgnoreCase(table_name,plan.into))return error.BoundAppendUnsupported;
    const manifest_leaf=try std.fmt.allocPrint(a,"{s}.manifest",.{table_name});defer a.free(manifest_leaf);
    const manifest=try plugin.projectLeafBytes(ctx,a,manifest_leaf);defer a.free(manifest);
    if(manifest.len>32768)return error.BoundAppendUnsupported;
    const parsed=std.json.parseFromSlice(Manifest,a,manifest,.{}) catch |err|return if(err==error.OutOfMemory)error.OutOfMemory else error.InvalidFormat;
    defer parsed.deinit();
    if(!std.mem.eql(u8,parsed.value.table_name,table_name) or !std.mem.eql(u8,parsed.value.magic,"sa-db-table-manifest") or parsed.value.version!=1)return error.VerifyFailed;
    const meta_leaf=try std.fmt.allocPrint(a,"{s}.meta.{d}",.{table_name,parsed.value.epoch});defer a.free(meta_leaf);
    if(!std.mem.eql(u8,meta_leaf,parsed.value.meta_path))return error.VerifyFailed;
    const meta=try plugin.projectLeafBytes(ctx,a,meta_leaf);defer a.free(meta);
    const wal_leaf=try std.fmt.allocPrint(a,"{s}.wal",.{table_name});defer a.free(wal_leaf);
    const wal:?[]u8=plugin.projectLeafBytes(ctx,a,wal_leaf) catch |err|switch(err){error.FileNotFound=>null,else=>return err};
    defer if(wal)|raw|a.free(raw);
    const engine=@import("table.zig");
    const full = wal orelse "";
    if (full.len > 1024*1024 or meta.len > 1024*1024) return error.BoundAppendUnsupported;
    var offset: usize = 0;
    const lineage = @import("managed_wal_lineage.zig");
    if (key != null and lineage.startsEarlier(full, parsed.value.epoch)) {
        // This only constructs a proposal. It cannot give permission, witness
        // any real row, omit bytes from the compare-and-append, or publish.
        const SchemaTip = struct { row_count:u64, epoch:u64, max_rows:u64, row_bytes:u64 };
        const tip = std.json.parseFromSlice(SchemaTip, a, meta, .{.ignore_unknown_fields=true}) catch |err|
            return if(err==error.OutOfMemory)error.OutOfMemory else error.BoundAppendUnsupported;
        defer tip.deinit();
        const s = tip.value;
        if(s.epoch != parsed.value.epoch or s.row_count > 65536) return error.BoundAppendUnsupported;
        const view = try lineage.capture(a,s.row_count,s.epoch,s.max_rows,s.row_bytes,full);
        defer view.deinit(a);
        if(view.history == null or view.active_offset == 0)return error.BoundAppendUnsupported;
        offset = view.active_offset;
    }
    const p=if(count==1)try engine.prepareNamedBoundAppend(a,table_name,manifest,meta,full[offset..],plan.columns[0..plan.len],values,key)
    else try engine.prepareNamedBoundBatch(a,table_name,manifest,meta,full[offset..],plan.columns[0..plan.len],values,key orelse return error.InvalidParams,count);
    defer a.free(p.frame);
    var entire_sha=p.wal_sha;
    if(offset != 0)std.crypto.hash.sha2.Sha256.hash(full,&entire_sha,.{});
    const req=plugin.BoundAppendRequest{.table_ptr=table_name.ptr,.table_len=table_name.len,.disk_epoch=p.disk_epoch,
        .before_rows=p.before_rows,.before_epoch=p.before_epoch,.wal_len=full.len,.wal_present=@intFromBool(wal!=null),
        .manifest_sha=p.manifest_sha,.meta_sha=p.meta_sha,.wal_sha=entire_sha,.frame_ptr=p.frame.ptr,.frame_len=p.frame.len};
    return plugin.postBoundAppend(ctx,&req,key,count);
}
