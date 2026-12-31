const std = @import("std");
const hay = @import("hay");
const gpa = std.heap.c_allocator;

const Status = enum(c_int) {
    ok,
    invalid_argument,
    invalid_query,
    out_of_memory,
    canceled,
    io_error,
    busy,

    fn from(err: anyerror) Status {
        return switch (err) {
            error.OutOfMemory => .out_of_memory,
            error.Canceled => .canceled,
            error.SessionActive => .busy,
            error.InvalidPath, error.InvalidLimit, error.InvalidLine, error.InvalidUtf8, error.LineTooLong, error.TooManyLines => .invalid_argument,
            error.QueryTooLong => .invalid_query,
            else => if (std.meta.stringToEnum(QueryError, @errorName(err)) != null) .invalid_query else .io_error,
        };
    }
};

const QueryError = std.meta.FieldEnum(hay.match.Query.Error);

const Bytes = extern struct {
    ptr: ?[*]const u8,
    len: usize,

    fn from(text: []const u8) Bytes {
        return .{ .ptr = text.ptr, .len = text.len };
    }

    fn slice(b: Bytes) ?[]const u8 {
        if (b.len == 0) return "";
        return (b.ptr orelse return null)[0..b.len];
    }
};

const Options = extern struct {
    query: Bytes,
    limit: usize,
    max_file_size: usize,
    mode: c_int,
    ranking: c_int,
    ignore_case: c_int,
    hidden: c_int,
    no_ignore: c_int,

    fn search(o: Options, engine: *Engine) ?hay.SearchOptions {
        return .{
            .mode = switch (o.mode) {
                0 => .literal,
                1 => .regex,
                2 => .fuzzy,
                else => return null,
            },
            .ranking = switch (o.ranking) {
                0 => .text,
                1 => .path,
                2 => .history,
                else => return null,
            },
            .ignore_case = o.ignore_case != 0,
            .limit = if (o.limit == 0) null else o.limit,
            .canceled = &engine.canceled,
        };
    }
};

const Hit = extern struct {
    path: Bytes,
    text: Bytes,
    id: u64,
    line: u64,
    column: usize,
    score: u32,
    start: usize,
    end: usize,
    positions: ?[*]const u32,
    positions_len: usize,
};

const Visit = *const fn (?*anyopaque, *const Hit) callconv(.c) c_int;
const Callback = struct {
    visit: Visit,
    ctx: ?*anyopaque,

    fn visitor(c: *Callback) hay.Visitor {
        return .{ .context = c, .visit = emit };
    }

    fn emit(ctx: *anyopaque, hit: hay.Hit) !bool {
        const c: *Callback = @ptrCast(@alignCast(ctx));
        const offsets = hit.highlights.positions;
        const span = hit.highlights.range orelse hay.match.Regex.Match{ .start = 0, .end = 0 };
        return c.visit(c.ctx, &.{
            .path = .from(hit.path),
            .text = .from(hit.text),
            .id = hit.id orelse 0,
            .line = hit.line,
            .column = hit.column(),
            .score = hit.score,
            .start = span.start,
            .end = span.end,
            .positions = if (offsets.len == 0) null else offsets.ptr,
            .positions_len = offsets.len,
        }) != 0;
    }
};

const Engine = struct {
    runtime: std.Io.Threaded = .init_single_threaded,
    core: hay.Engine,
    canceled: hay.CancelFlag = .init(false),
    indexes: usize = 0,
};

const Index = struct {
    engine: *Engine,
    core: *hay.Index,
};

const Session = struct {
    engine: *Engine,
    core: hay.IndexSession,
};

export fn hay_engine_create(threads: usize, out: ?*?*Engine) Status {
    const result = out orelse return .invalid_argument;
    result.* = null;
    const engine = gpa.create(Engine) catch return .out_of_memory;
    engine.* = .{ .core = undefined };
    engine.runtime.allocator = gpa;
    engine.runtime.concurrent_limit = .unlimited;
    engine.core = .init(gpa, engine.runtime.io(), .{ .threads = if (threads == 0) null else threads });
    result.* = engine;
    return .ok;
}

export fn hay_engine_destroy(handle: ?*Engine) Status {
    const engine = handle orelse return .ok;
    if (engine.indexes != 0) return .busy;
    engine.runtime.deinit();
    gpa.destroy(engine);
    return .ok;
}

export fn hay_engine_cancel(handle: ?*Engine) void {
    if (handle) |engine| engine.canceled.store(true, .release);
}

export fn hay_engine_reset(handle: ?*Engine) void {
    if (handle) |engine| engine.canceled.store(false, .release);
}

fn files(handle: ?*Engine, root: Bytes, options: ?*const Options, visit: ?Visit, ctx: ?*anyopaque, content: bool) Status {
    const engine = handle orelse return .invalid_argument;
    const o = options orelse return .invalid_argument;
    const q = o.search(engine) orelse return .invalid_argument;
    const spec: hay.FileOptions = .{
        .root = root.slice() orelse return .invalid_argument,
        .query = o.query.slice() orelse return .invalid_argument,
        .mode = q.mode,
        .limit = q.limit,
        .ignore_case = q.ignore_case,
        .canceled = q.canceled,
        .max_file_size = if (o.max_file_size == 0) null else o.max_file_size,
        .hidden = o.hidden != 0,
        .no_ignore = o.no_ignore != 0,
    };
    var callback: Callback = .{ .visit = visit orelse return .invalid_argument, .ctx = ctx };
    const result = if (content) engine.core.visitGrep(spec, callback.visitor()) else engine.core.visitFiles(spec, callback.visitor());
    _ = result catch |err| return .from(err);
    return .ok;
}

export fn hay_find_files(engine: ?*Engine, root: Bytes, options: ?*const Options, visit: ?Visit, ctx: ?*anyopaque) Status {
    return files(engine, root, options, visit, ctx, false);
}

export fn hay_grep(engine: ?*Engine, root: Bytes, options: ?*const Options, visit: ?Visit, ctx: ?*anyopaque) Status {
    return files(engine, root, options, visit, ctx, true);
}

export fn hay_index_create(handle: ?*Engine, out: ?*?*Index) Status {
    const result = out orelse return .invalid_argument;
    result.* = null;
    const engine = handle orelse return .invalid_argument;
    const index = gpa.create(Index) catch return .out_of_memory;
    const core = engine.core.createIndex(.{}) catch |err| {
        gpa.destroy(index);
        return .from(err);
    };
    index.* = .{ .engine = engine, .core = core };
    engine.indexes += 1;
    result.* = index;
    return .ok;
}

export fn hay_index_destroy(handle: ?*Index) Status {
    const index = handle orelse return .ok;
    if (index.core.active) return .busy;
    index.engine.indexes -= 1;
    index.core.deinit();
    gpa.destroy(index);
    return .ok;
}

export fn hay_index_add(handle: ?*Index, id: u64, text: Bytes) Status {
    const index = handle orelse return .invalid_argument;
    index.core.add(id, text.slice() orelse return .invalid_argument) catch |err| return .from(err);
    return .ok;
}

export fn hay_session_create(handle: ?*Index, out: ?*?*Session) Status {
    const result = out orelse return .invalid_argument;
    result.* = null;
    const index = handle orelse return .invalid_argument;
    const session = gpa.create(Session) catch return .out_of_memory;
    const core = index.core.session() catch |err| {
        gpa.destroy(session);
        return .from(err);
    };
    session.* = .{ .engine = index.engine, .core = core };
    result.* = session;
    return .ok;
}

export fn hay_session_destroy(handle: ?*Session) void {
    const session = handle orelse return;
    session.core.deinit();
    gpa.destroy(session);
}

fn search(handle: anytype, options: ?*const Options, visit: ?Visit, ctx: ?*anyopaque) Status {
    const target = handle orelse return .invalid_argument;
    const o = options orelse return .invalid_argument;
    const spec = o.search(target.engine) orelse return .invalid_argument;
    var callback: Callback = .{ .visit = visit orelse return .invalid_argument, .ctx = ctx };
    _ = target.core.visit(o.query.slice() orelse return .invalid_argument, spec, callback.visitor()) catch |err| return .from(err);
    return .ok;
}

export fn hay_session_search(handle: ?*Session, options: ?*const Options, visit: ?Visit, ctx: ?*anyopaque) Status {
    return search(handle, options, visit, ctx);
}

export fn hay_index_search(handle: ?*Index, options: ?*const Options, visit: ?Visit, ctx: ?*anyopaque) Status {
    return search(handle, options, visit, ctx);
}
