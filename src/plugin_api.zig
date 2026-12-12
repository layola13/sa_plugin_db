const std = @import("std");

pub const api = @This();

pub const SkillSection = struct {
    name: []const u8,
    summary: []const u8,
    items: []const []const u8,
};

pub const Context = struct {
    allocator: std.mem.Allocator,
    host_version: ?[]const u8 = host_version,
    log: ?*const fn (ctx: *const anyopaque, level: LogLevel, message_ptr: [*]const u8, message_len: usize) callconv(.c) void = null,
    log_ctx: ?*anyopaque = null,
    json_mode: bool = false,
    broker_abi_version: u32 = 0,
    broker_call: ?BrokerCallFn = null,
    broker_ctx: ?*anyopaque = null,
};

pub const LogLevel = enum(u8) {
    debug,
    info,
    warn,
    err,
};

pub const abi_version: u32 = 1;
pub const host_version: []const u8 = "sci-0.2";
pub const descriptor_symbol_name: [:0]const u8 = "saasm_plugin_descriptor_v1";
pub const descriptor_fn_symbol_name: [:0]const u8 = "saasm_plugin_descriptor_v1_fn";
pub const broker_abi_version: u32 = 1;

pub const AbiStatus = enum(u32) {
    ok = 0,
    unknown_command = 1,
    failed = 2,
    version_mismatch = 3,
    invalid_descriptor = 4,
};

pub const BrokerCallFn = *const fn (ctx: ?*anyopaque, op: u32, req: ?*const anyopaque, resp: ?*anyopaque) callconv(.c) u32;

pub const BrokerOp = enum(u32) {
    env_get = 1,
    fs_read = 2,
    http_request = 3,
    process_spawn = 4,
    // Optional v1 SCI host operation. Never substitute the old ambient fs_read.
    project_read_leaf = 7,
    project_publish_interface = 8,
    project_create_table = 9,
    project_append_row = 10,
    project_table_snapshot = 11,
    project_unique_row = 12,
    project_create_unique_table = 13,
    project_unique_batch = 14,
    project_publish_interface_scoped = 15,
    // Never retry on an earlier host where write implied creation.
    project_create_table_scoped = 16,
    project_create_unique_table_scoped = 17,
    project_append_row_scoped = 18,
    project_unique_row_scoped = 19,
    project_unique_batch_scoped = 20,
};

pub const BrokerStatus = enum(u32) {
    ok = 0,
    denied = 1,
    unsupported = 2,
    invalid_request = 3,
    not_found = 4,
    insufficient_buffer = 5,
    failed = 6,
};

pub const BrokerFsReadRequest = extern struct {
    path_ptr: [*]const u8,
    path_len: usize,
    value_ptr: ?[*]u8,
    value_cap: usize,
};
pub const BrokerFsReadResponse = extern struct { value_len: usize };

/// Read exactly the regular file in the host-pinned project directory. No
/// callback, unrecognized operation, or absent grant is not permission to open
/// the CLI process's CWD. The host returns a complete file or no contents.
pub const projectSchemaBytes = projectLeafBytes;

pub fn projectLeafBytes(ctx: *const Context, a: std.mem.Allocator, leaf: []const u8) ![]u8 {
    return projectLeafBytesLimited(ctx, a, leaf, 16 * 1024 * 1024) catch |err| switch (err) {
        error.BrokerLeafTooLarge => error.InvalidFormat, // preserve existing callers
        else => |other| other,
    };
}

/// The operation-specific cap is enforced before retry allocation.
pub fn projectLeafBytesLimited(ctx: *const Context, a: std.mem.Allocator, leaf: []const u8, cap: usize) ![]u8 {
    if (cap == 0 or cap > 16 * 1024 * 1024) return error.InvalidFormat;
    if (ctx.broker_abi_version < broker_abi_version or ctx.broker_ctx == null) return error.AccessDenied;
    const call = ctx.broker_call orelse return error.AccessDenied;
    var capacity: usize = @min(4096, cap);
    for (0..2) |_| {
        const bytes = try a.alloc(u8, capacity);
        var keep = false;
        defer if (!keep) a.free(bytes);
        const req = BrokerFsReadRequest{ .path_ptr = leaf.ptr, .path_len = leaf.len, .value_ptr = bytes.ptr, .value_cap = bytes.len };
        var resp = BrokerFsReadResponse{ .value_len = 0 };
        const status = call(ctx.broker_ctx, @intFromEnum(BrokerOp.project_read_leaf), &req, &resp);
        if (status == @intFromEnum(BrokerStatus.ok)) {
            if (resp.value_len > capacity) return error.InvalidFormat;
            const owned = try a.realloc(bytes, resp.value_len);
            keep = true;
            return owned;
        }
        if (status == @intFromEnum(BrokerStatus.not_found)) return error.FileNotFound;
        if (status == @intFromEnum(BrokerStatus.insufficient_buffer)) {
            if (resp.value_len <= capacity) return error.InvalidFormat;
            if (resp.value_len > cap) return error.BrokerLeafTooLarge;
            capacity = resp.value_len;
            continue;
        }
        if (status == @intFromEnum(BrokerStatus.invalid_request)) return error.InvalidPath;
        if (status == @intFromEnum(BrokerStatus.failed)) return error.BrokerIoFailed;
        return error.AccessDenied;
    }
    return error.InvalidFormat;
}

/// Recognize host options on mutation commands, never derive authorization
/// from their text. Only the trusted host can authorize creation of an entry.
pub fn isWriterOption(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "--allow-read") or std.mem.startsWith(u8, arg, "--allow-read=") or
        std.mem.eql(u8, arg, "--allow-write") or std.mem.startsWith(u8, arg, "--allow-write=") or
        std.mem.startsWith(u8, arg, "--allow-create=");
}

pub const BrokerProjectPublishRequest = extern struct {
    name_ptr: [*]const u8,
    name_len: usize,
    data_ptr: [*]const u8,
    data_len: usize,
};
pub const BrokerProjectPublishResponse = extern struct { publication: u32 };

pub fn publishInterface(ctx: *const Context, name: []const u8, data: []const u8) !void {
    if (ctx.broker_abi_version < broker_abi_version or ctx.broker_ctx == null) return error.AccessDenied;
    const call = ctx.broker_call orelse return error.AccessDenied;
    const req = BrokerProjectPublishRequest{ .name_ptr = name.ptr, .name_len = name.len, .data_ptr = data.ptr, .data_len = data.len };
    var resp = BrokerProjectPublishResponse{ .publication = 0 };
    // Operation 15 requires independent caller create/delete grants. Never retry 8.
    const status = call(ctx.broker_ctx, @intFromEnum(BrokerOp.project_publish_interface_scoped), &req, &resp);
    if (status == @intFromEnum(BrokerStatus.unsupported)) return error.InterfaceScopedHostUnavailable;
    if (resp.publication == 2) return error.InterfacePublicationUnconfirmed;
    if (status == @intFromEnum(BrokerStatus.ok) and resp.publication == 1) return;
    if (status == @intFromEnum(BrokerStatus.invalid_request)) return error.InvalidPath;
    if (status == @intFromEnum(BrokerStatus.failed)) return error.BrokerIoFailed;
    return error.AccessDenied;
}

/// Optional host operation. Only a confirmed receipt represents creation;
/// older hosts or partial object publication never fall back to the raw FFI.
pub const TableCreateRequest = extern struct {
    table_ptr: [*]const u8, table_len: usize, schema_sha: [32]u8,
    iface_ptr: [*]const u8, iface_len: usize, meta_ptr: [*]const u8, meta_len: usize,
    manifest_ptr: [*]const u8, manifest_len: usize,
};
pub fn publishInitialTable(ctx: *const Context, table_name: []const u8, schema_sha: [32]u8, iface: []const u8, meta: []const u8, manifest: []const u8) !void {
    if (ctx.broker_abi_version < broker_abi_version or ctx.broker_ctx == null) return error.AccessDenied;
    const call = ctx.broker_call orelse return error.AccessDenied;
    const req = TableCreateRequest{ .table_ptr = table_name.ptr, .table_len = table_name.len, .schema_sha = schema_sha,
        .iface_ptr = iface.ptr, .iface_len = iface.len, .meta_ptr = meta.ptr, .meta_len = meta.len,
        .manifest_ptr = manifest.ptr, .manifest_len = manifest.len };
    var out = BrokerProjectPublishResponse{ .publication = 0 };
    const status = call(ctx.broker_ctx, @intFromEnum(BrokerOp.project_create_table_scoped), &req, &out);
    if (out.publication == 2) return error.CatalogPublicationUnconfirmed;
    if (out.publication == 3) return error.TableAlreadyExists;
    if (status == @intFromEnum(BrokerStatus.ok) and out.publication == 1) return;
    if (status == @intFromEnum(BrokerStatus.unsupported)) return error.ScopeUnsupported;
    if (status == @intFromEnum(BrokerStatus.invalid_request)) return error.InvalidFormat;
    if (status == @intFromEnum(BrokerStatus.not_found)) return error.FileNotFound;
    if (status == @intFromEnum(BrokerStatus.failed)) return error.BrokerIoFailed;
    return error.AccessDenied;
}

const UniqueCreateRequest=extern struct {
    base:TableCreateRequest,key_ptr:[*]const u8,key_len:usize,column:u64,meta_ptr:[*]const u8,meta_len:usize,manifest_ptr:[*]const u8,manifest_len:usize,
};
pub fn publishFirstUnique(ctx:*const Context,base:TableCreateRequest,key:[]const u8,column:usize,meta:[]const u8,manifest:[]const u8)!void{
    if(ctx.broker_abi_version<broker_abi_version or ctx.broker_ctx==null)return error.AccessDenied;
    const call=ctx.broker_call orelse return error.AccessDenied;
    const req=UniqueCreateRequest{.base=base,.key_ptr=key.ptr,.key_len=key.len,.column=column,.meta_ptr=meta.ptr,
        .meta_len=meta.len,.manifest_ptr=manifest.ptr,.manifest_len=manifest.len};
    var out=BrokerProjectPublishResponse{.publication=0};
    const status=call(ctx.broker_ctx,@intFromEnum(BrokerOp.project_create_unique_table_scoped),&req,&out);
    if(out.publication==2)return error.CatalogPublicationUnconfirmed;
    if(out.publication==3)return error.TableAlreadyExists;
    if(status==@intFromEnum(BrokerStatus.ok) and out.publication==1)return;
    if(status==@intFromEnum(BrokerStatus.unsupported))return error.UniqueTableHostUnsupported;
    if(status==@intFromEnum(BrokerStatus.invalid_request))return error.InvalidFormat;
    if(status==@intFromEnum(BrokerStatus.not_found))return error.FileNotFound;
    if(status==@intFromEnum(BrokerStatus.failed))return error.BrokerIoFailed;
    return error.AccessDenied;
}

pub const BoundAppendRequest = extern struct {
    table_ptr: [*]const u8, table_len:usize, disk_epoch:u64, before_rows:u64, before_epoch:u64, wal_len:u64, wal_present:u32,
    manifest_sha:[32]u8, meta_sha:[32]u8, wal_sha:[32]u8, frame_ptr:[*]const u8,frame_len:usize,
};
pub const BoundAppendResponse = extern struct { state:u32,rows:u64,epoch:u64 };

const UniqueBoundRequest=extern struct {base:BoundAppendRequest,name_ptr:[*]const u8,name_len:usize};
const UniqueBatchRequest=extern struct {key:UniqueBoundRequest,count:u32};
pub fn postBoundAppend(ctx:*const Context,req:*const BoundAppendRequest,key:?[]const u8,count:u32)!BoundAppendResponse {
    if(count==0 or count>64 or (count>1 and key==null))return error.InvalidParams;
    if(ctx.broker_abi_version<broker_abi_version or ctx.broker_ctx==null)return error.AccessDenied;
    const call=ctx.broker_call orelse return error.AccessDenied;
    var out=BoundAppendResponse{.state=0,.rows=0,.epoch=0};
    const status=if(key)|name| blk:{
        const uq=UniqueBoundRequest{.base=req.*,.name_ptr=name.ptr,.name_len=name.len};
        if(count>1){
            const whole=UniqueBatchRequest{.key=uq,.count=count};
            break :blk call(ctx.broker_ctx,@intFromEnum(BrokerOp.project_unique_batch_scoped),&whole,&out);
        }
        break :blk call(ctx.broker_ctx,@intFromEnum(BrokerOp.project_unique_row_scoped),&uq,&out);
    }else call(ctx.broker_ctx,@intFromEnum(BrokerOp.project_append_row_scoped),req,&out);
    if(count>1 and status==@intFromEnum(BrokerStatus.unsupported))return error.BatchHostUnsupported;
    if(count>1 and out.state==6 and status==@intFromEnum(BrokerStatus.failed) and out.epoch==0 and out.rows==0)return error.BatchKeyConflict;
    if(key!=null and out.state==6 and status==@intFromEnum(BrokerStatus.failed) and out.rows==0 and out.epoch==0)return error.OrderKeyConflict;
    if(key!=null and status==@intFromEnum(BrokerStatus.unsupported))return error.UniqueAppendHostUnsupported;
    if(out.state==2)return error.CommitUncertain;
    if(out.state==3)return error.BoundAppendStale;
    if(out.state==4)return error.BoundAppendUnsupported;
    if(out.state==5)return error.BoundAppendBusy;
    if(status==@intFromEnum(BrokerStatus.ok)){
        const rows=std.math.add(u64,req.before_rows,count) catch return error.CommitUncertain;
        const epoch=std.math.add(u64,req.before_epoch,1) catch return error.CommitUncertain;
        if(out.state!=1 or out.rows!=rows or out.epoch!=epoch)return error.CommitUncertain;
        return out;
    }
    if(status==@intFromEnum(BrokerStatus.unsupported))return error.BoundAppendHostUnsupported;
    if(status==@intFromEnum(BrokerStatus.not_found))return error.FileNotFound;
    if(status==@intFromEnum(BrokerStatus.invalid_request))return error.InvalidFormat;
    if(status==@intFromEnum(BrokerStatus.failed))return error.BrokerIoFailed;
    return error.AccessDenied;
}

const ViewRequest = extern struct {
    table_ptr:[*]const u8, table_len:usize, disk_epoch:u64, manifest_sha:[32]u8, wal_ptr:?[*]u8, wal_cap:usize,
};
const ViewResponse = extern struct { wal_len:usize };

/// Capture a fresh, bounded WAL against one known manifest. No unlocked file
/// read or checkpoint-only fallback. A resizing call takes a new snapshot.
pub fn projectCurrentWal(ctx:*const Context,a:std.mem.Allocator,table:[]const u8,epoch:u64,sha:[32]u8)![]u8 {
    if (ctx.broker_abi_version<broker_abi_version or ctx.broker_ctx==null) return error.CurrentSnapshotUnavailable;
    const call=ctx.broker_call orelse return error.CurrentSnapshotUnavailable;
    var cap:usize=4096;
    for (0..2) |_| {
        const data=try a.alloc(u8,cap);
        var keep=false;defer if(!keep)a.free(data);
        const req=ViewRequest{.table_ptr=table.ptr,.table_len=table.len,.disk_epoch=epoch,.manifest_sha=sha,.wal_ptr=data.ptr,.wal_cap=cap};
        var out=ViewResponse{.wal_len=0};
        const status=call(ctx.broker_ctx,@intFromEnum(BrokerOp.project_table_snapshot),&req,&out);
        if(status==@intFromEnum(BrokerStatus.denied))return error.AccessDenied;
        if(status==@intFromEnum(BrokerStatus.ok)){
            if(out.wal_len>cap)return error.CurrentSnapshotUnavailable;
            const owned=try a.realloc(data,out.wal_len);keep=true;return owned;
        }
        if(status!=@intFromEnum(BrokerStatus.insufficient_buffer) or out.wal_len<=cap or out.wal_len>1024*1024)return error.CurrentSnapshotUnavailable;
        // Bound live memory while avoiding repeated generation races.
        cap=1024*1024;
    }
    return error.CurrentSnapshotUnavailable;
}

pub const PluginDescriptor = extern struct {
    abi_version: u32,
    descriptor_size: u32,
    name: [*:0]const u8,
    init: ?*const fn (ctx: *const Context) callconv(.c) u32,
    prebuild: ?*const fn (ctx: *const Context, compile_options: ?*anyopaque) callconv(.c) u32,
    postbuild: ?*const fn (ctx: *const Context) callconv(.c) u32,
    handle_command: ?*const fn (ctx: *const Context, argv: [*]const [*:0]const u8, argv_len: usize, stdout: HostStream, stderr: HostStream, out_code: *u8) callconv(.c) u32,
    skills_ptr: [*]const SkillSection,
    skills_len: usize,
};

pub const DescriptorFn = *const fn (out: *PluginDescriptor) callconv(.c) void;
pub const DescriptorPtr = *const PluginDescriptor;

pub const StreamWriteAllFn = *const fn (ctx: ?*anyopaque, bytes: [*]const u8, len: usize) callconv(.c) u32;

pub const HostStream = extern struct {
    ctx: ?*anyopaque,
    write_all: ?StreamWriteAllFn,
};

pub const Plugin = struct {
    name: []const u8,
    init: ?*const fn (ctx: *const Context) anyerror!void = null,
    prebuild: ?*const fn (ctx: *const Context, compile_options: *anyopaque) anyerror!void = null,
    postbuild: ?*const fn (ctx: *const Context) anyerror!void = null,
    handleCommand: ?*const fn (ctx: *const Context, argv: []const []const u8, stdout: *std.Io.Writer, stderr: *std.Io.Writer) anyerror!?u8 = null,
    skills: ?[]const SkillSection = null,
};

pub fn emitLog(ctx: *const Context, level: LogLevel, message: []const u8) void {
    if (ctx.log) |log_fn| {
        const log_ctx = ctx.log_ctx orelse return;
        log_fn(log_ctx, level, message.ptr, message.len);
    }
}
