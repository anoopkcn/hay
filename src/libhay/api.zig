const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const hay = @import("root.zig");
const match = hay.match;
const Grep = hay.Grep;
const Store = hay.Store;

pub const CancelFlag = std.atomic.Value(bool);
const never_canceled: CancelFlag = .init(false);
pub const Ranking = enum { text, path, history };

pub const FileOptions = struct {
    root: []const u8 = ".",
    query: []const u8 = "",
    mode: hay.Mode = .literal,
    ignore_case: bool = false,
    hidden: bool = false,
    no_ignore: bool = false,
    max_file_size: ?usize = null,
    limit: ?usize = null,
    canceled: ?*const CancelFlag = null,
};

pub const SearchOptions = struct {
    mode: hay.Mode = .fuzzy,
    ignore_case: bool = false,
    ranking: ?Ranking = null,
    limit: ?usize = null,
    canceled: ?*const CancelFlag = null,
};

pub const Hit = struct {
    id: ?u64 = null,
    path: []const u8 = "",
    text: []const u8,
    line: u64 = 0,
    score: u32 = 0,
    highlights: match.Highlights = .{},

    pub fn column(hit: Hit) usize {
        return hit.highlights.first() + 1;
    }
};

pub const Visitor = struct {
    context: *anyopaque,
    visit: *const fn (*anyopaque, Hit) anyerror!bool,
};

pub const Results = struct {
    arena: std.heap.ArenaAllocator,
    items: []const Hit = &.{},
    total: ?u64 = null,

    pub fn deinit(r: *Results) void {
        r.arena.child_allocator.free(r.items);
        r.arena.deinit();
        r.* = undefined;
    }
};

const Collector = struct {
    arena: std.heap.ArenaAllocator,
    hits: std.ArrayList(Hit) = .empty,

    fn visitor(c: *Collector) Visitor {
        return .{ .context = c, .visit = save };
    }

    fn save(ctx: *anyopaque, hit: Hit) !bool {
        const c: *Collector = @ptrCast(@alignCast(ctx));
        const arena = c.arena.allocator();
        var copy = hit;
        copy.text = try arena.dupe(u8, hit.text);
        copy.path = if (hit.path.ptr == hit.text.ptr and hit.path.len == hit.text.len) copy.text else try arena.dupe(u8, hit.path);
        copy.highlights.positions = try arena.dupe(u32, hit.highlights.positions);
        try c.hits.append(c.arena.child_allocator, copy);
        return true;
    }

    fn finish(c: *Collector, total: ?u64) !Results {
        const items = try c.hits.toOwnedSlice(c.arena.child_allocator);
        return .{ .arena = c.arena, .items = items, .total = total };
    }
};

const Stream = struct {
    visitor: Visitor,
    canceled: *const CancelFlag,
    limit: usize,
    count: usize = 0,
    stopped: bool = false,
    failure: ?anyerror = null,

    fn init(visitor: Visitor, options: anytype) !Stream {
        const flag = options.canceled orelse &never_canceled;
        if (flag.load(.monotonic)) return error.Canceled;
        if (options.limit == 0) return error.InvalidLimit;
        return .{ .visitor = visitor, .canceled = flag, .limit = options.limit orelse std.math.maxInt(usize) };
    }

    fn send(s: *Stream, hit: Hit) error{ Canceled, StopSearch }!void {
        if (s.stopped) return error.StopSearch;
        if (s.canceled.load(.monotonic)) return error.Canceled;
        const more = s.visitor.visit(s.visitor.context, hit) catch |err| {
            s.failure = err;
            s.stopped = true;
            return error.StopSearch;
        };
        s.count += 1;
        if (!more or s.count == s.limit) {
            s.stopped = true;
            return error.StopSearch;
        }
    }

    fn finish(s: *const Stream) !usize {
        if (s.failure) |err| return err;
        if (s.canceled.load(.monotonic)) return error.Canceled;
        return s.count;
    }
};

const Query = struct {
    parsed: match.Query,
    program: ?*match.Regex,

    fn init(gpa: Allocator, text: []const u8, options: match.Options) !Query {
        if (text.len > hay.max_query_len) return error.QueryTooLong;
        try validate(text);
        const program = if (options.kind == .regex) try gpa.create(match.Regex) else null;
        errdefer if (program) |p| gpa.destroy(p);
        const parsed = try options.parse(text, program orelse undefined);
        return .{ .parsed = parsed, .program = program };
    }

    fn deinit(q: Query, gpa: Allocator) void {
        if (q.program) |p| gpa.destroy(p);
    }
};

fn validate(text: []const u8) !void {
    if (std.mem.findAny(u8, text, "\n\x00") != null) return error.InvalidLine;
    if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
}

const Paths = struct {
    stream: *Stream,
    query: *const match.Query,
    locator: ?*match.Regex.Locator = null,

    pub fn append(p: *Paths, data: []const u8) !void {
        var lines = std.mem.tokenizeScalar(u8, data, '\n');
        while (lines.next()) |path| {
            if (p.stream.canceled.load(.monotonic)) return error.Canceled;
            if (!std.unicode.utf8ValidateSlice(path)) continue;
            const span = if (p.locator) |re| re.find(path) else p.query.findRange(path);
            try p.stream.send(.{ .path = path, .text = path, .highlights = .{ .range = span orelse continue } });
        }
    }
};

const Lines = struct {
    stream: *Stream,

    pub fn emit(l: Lines, path: []const u8, number: usize, line: []const u8, span: match.Regex.Match) !void {
        try l.stream.send(.{ .path = path, .line = number, .text = line, .highlights = .{ .range = span } });
    }
};

pub const Engine = struct {
    allocator: Allocator,
    io: Io,
    threads: ?usize,

    pub const Options = struct {
        threads: ?usize = null,
    };

    pub fn init(allocator: Allocator, io: Io, options: Options) Engine {
        return .{ .allocator = allocator, .io = io, .threads = options.threads };
    }

    pub fn createStore(e: Engine) !Store {
        var store = try Store.init(e.allocator);
        store.thread_limit = e.threads;
        return store;
    }

    pub fn createIndex(e: Engine, options: Index.Options) !*Index {
        const index = try e.allocator.create(Index);
        errdefer e.allocator.destroy(index);
        index.* = .{ .engine = e, .store = try e.createStore(), .ranking = options.ranking };
        return index;
    }

    pub fn findFiles(e: Engine, options: FileOptions) !Results {
        return e.collect(options, false);
    }

    pub fn grep(e: Engine, options: FileOptions) !Results {
        return e.collect(options, true);
    }

    fn collect(e: Engine, options: FileOptions, content: bool) !Results {
        var c: Collector = .{ .arena = .init(e.allocator) };
        defer c.hits.deinit(e.allocator);
        errdefer c.arena.deinit();
        _ = try e.visit(options, c.visitor(), content);
        return c.finish(null);
    }

    pub fn visitFiles(e: Engine, options: FileOptions, visitor: Visitor) !usize {
        return e.visit(options, visitor, false);
    }

    pub fn visitGrep(e: Engine, options: FileOptions, visitor: Visitor) !usize {
        return e.visit(options, visitor, true);
    }

    fn visit(e: Engine, options: FileOptions, visitor: Visitor, content: bool) !usize {
        var stream = try Stream.init(visitor, options);
        try validate(options.root);
        if (options.root.len == 0) return error.InvalidPath;
        const q = try Query.init(e.allocator, options.query, .{ .kind = options.mode, .ignore_case = options.ignore_case, .content = content });
        defer q.deinit(e.allocator);
        e.scan(options, &q.parsed, &stream) catch |err| switch (err) {
            error.StopSearch => {},
            else => return err,
        };
        return stream.finish();
    }

    fn scan(e: Engine, o: FileOptions, query: *const match.Query, stream: *Stream) !void {
        const gpa = e.allocator;
        const discovery: hay.Discovery.Options = .{ .thread_limit = e.threads, .hidden = o.hidden, .no_ignore = o.no_ignore, .canceled = o.canceled };
        if (!query.content and !query.isRanked()) {
            var paths: Paths = .{ .stream = stream, .query = query };
            if (query.regex) |re| {
                paths.locator = try gpa.create(match.Regex.Locator);
                paths.locator.?.init(re);
            }
            defer if (paths.locator) |l| gpa.destroy(l);
            const tree = try hay.Discovery.open(e.io, o.root, discovery);
            return tree.walk(gpa, e.io, &paths);
        }
        var config: Grep.Options = .{ .thread_limit = e.threads, .memory = std.math.maxInt(usize) };
        if (o.max_file_size) |size| config.max_file_size = size;
        if (!query.isRanked()) {
            var sink: Grep.Filter(Lines) = .{ .io = e.io, .output = .{ .stream = stream }, .query = query, .full_span = true };
            const tree = try hay.Discovery.open(e.io, o.root, discovery);
            if (o.max_file_size == null) config.max_file_size = std.math.maxInt(usize);
            return Grep.scan(gpa, e.io, .{ .tree = tree }, config, &sink, o.canceled);
        }
        const matcher = try gpa.create(match.Matcher);
        defer gpa.destroy(matcher);
        matcher.* = .{};
        var offsets: Offsets = undefined;
        if (query.content and stream.limit <= hay.Session.page_size) {
            var page: hay.Page = .{ .gpa = gpa, .io = e.io, .query = query, .limit = stream.limit, .canceled = stream.canceled };
            defer page.deinit();
            const tree = try hay.Discovery.open(e.io, o.root, discovery);
            try Grep.scan(gpa, e.io, .{ .tree = tree }, config, &page, o.canceled);
            for (page.items[0..page.len]) |item| {
                try stream.send(.{ .path = item.loc.path, .line = item.loc.line, .text = item.text, .score = item.score, .highlights = matcher.highlights(query, item.text, &offsets) });
            }
            return;
        }
        var store = try e.createStore();
        defer store.deinit();
        var corpus: Grep = .{ .store = &store, .io = e.io, .options = config, .print_query = query };
        defer corpus.deinit();
        const tree = try hay.Discovery.open(e.io, o.root, discovery);
        if (query.content) {
            try Grep.scan(gpa, e.io, .{ .tree = tree }, config, &corpus, o.canceled);
        } else {
            var paths: hay.Utf8Paths = .{ .store = &store };
            try tree.walk(gpa, e.io, &paths);
            try store.finish();
        }
        if (store.lineCount() == 0) return;
        const workers = hay.threads.count(e.threads, store.chunkSlice().len);
        var searcher = try hay.Searcher.init(gpa, e.io, &store, workers);
        defer searcher.deinit();
        searcher.use_masks = false;
        var set: hay.Searcher.MatchSet = .{};
        defer set.deinit(gpa);
        const hits = try searcher.search(query, null, &set, stream.limit, false, stream.canceled) orelse return error.Canceled;
        for (hits) |hit| {
            const text = store.line(hit.line());
            const loc: Grep.Location = if (query.content) corpus.loadedLocation(hit.line()) else .{ .path = text, .line = 0 };
            try stream.send(.{ .path = loc.path, .line = loc.line, .text = text, .score = hit.score, .highlights = matcher.highlights(query, text, &offsets) });
        }
    }
};

const Offsets = [match.max_terms * match.max_term_len]u32;
pub const Index = struct {
    engine: Engine,
    store: Store,
    ranking: Ranking,
    ids: std.ArrayList(u64) = .empty,
    active: bool = false,

    pub const Options = struct {
        ranking: Ranking = .text,
    };

    pub fn deinit(index: *Index) void {
        std.debug.assert(!index.active);
        const gpa = index.engine.allocator;
        index.ids.deinit(gpa);
        index.store.deinit();
        gpa.destroy(index);
    }

    pub fn add(index: *Index, id: u64, text: []const u8) !void {
        try validate(text);
        try index.ids.ensureUnusedCapacity(index.engine.allocator, 1);
        try index.store.appendLine(text);
        index.ids.appendAssumeCapacity(id);
    }

    pub fn session(index: *Index) !IndexSession {
        return index.start(true);
    }

    fn start(index: *Index, incremental: bool) !IndexSession {
        if (index.active) return error.SessionActive;
        const engine = index.engine;
        var core = try hay.Session.init(engine.allocator, engine.io, &index.store);
        core.searcher.use_masks = incremental;
        if (!incremental) core.searcher.cache = null;
        index.active = true;
        return .{ .index = index, .core = core };
    }

    pub fn search(index: *Index, text: []const u8, options: SearchOptions) !Results {
        var s = try index.start(false);
        defer s.deinit();
        return s.search(text, options);
    }

    pub fn visit(index: *Index, text: []const u8, options: SearchOptions, visitor: Visitor) !u64 {
        var s = try index.start(false);
        defer s.deinit();
        return s.visit(text, options, visitor);
    }
};

pub const IndexSession = struct {
    index: *Index,
    core: hay.Session,
    previous: ?match.Options = null,
    matcher: ?*match.Matcher = null,

    pub fn deinit(s: *IndexSession) void {
        if (s.matcher) |m| s.index.engine.allocator.destroy(m);
        s.core.deinit();
        s.index.active = false;
        s.* = undefined;
    }

    pub fn reset(s: *IndexSession) void {
        s.core.reset();
        s.previous = null;
    }

    pub fn search(s: *IndexSession, text: []const u8, options: SearchOptions) !Results {
        const gpa = s.index.engine.allocator;
        var c: Collector = .{ .arena = .init(gpa) };
        defer c.hits.deinit(gpa);
        errdefer c.arena.deinit();
        const total = try s.visit(text, options, c.visitor());
        return c.finish(total);
    }

    pub fn visit(s: *IndexSession, text: []const u8, options: SearchOptions, visitor: Visitor) !u64 {
        var stream = try Stream.init(visitor, options);
        const gpa = s.index.engine.allocator;
        const ranking = options.ranking orelse s.index.ranking;
        const matching: match.Options = .{
            .kind = options.mode,
            .ignore_case = options.ignore_case,
            .content = ranking == .text,
            .history = ranking == .history,
        };
        const q = try Query.init(gpa, text, matching);
        defer q.deinit(gpa);
        if (s.previous) |prev| if (!std.meta.eql(prev, matching)) s.reset();
        s.previous = matching;
        const store = &s.index.store;
        const results = if (q.parsed.isEmpty()) null else try s.core.search(text, &q.parsed, stream.limit, stream.canceled) orelse return error.Canceled;
        const total = if (results) |r| r.count else store.lineCount();
        const count = if (results) |r| r.hits.len else @min(total, stream.limit);
        if (q.parsed.isRanked() and count != 0 and s.matcher == null) {
            s.matcher = try gpa.create(match.Matcher);
            s.matcher.?.* = .{};
        }
        var offsets: Offsets = undefined;
        var next = if (results == null) store.nth(0) else null;
        for (0..count) |i| {
            const hit = if (results) |r| r.hits[i] else null;
            const key = if (hit) |h| h.line() else next.?;
            if (hit == null) next = store.after(key);
            const line = store.line(key);
            const ordinal = store.chunks[key.chunk].first_line + key.pos;
            const highlights: match.Highlights = if (q.parsed.isRanked())
                s.matcher.?.highlights(&q.parsed, line, &offsets)
            else if (hit == null) .{} else .{ .range = q.parsed.findRange(line) };
            stream.send(.{ .id = s.index.ids.items[ordinal], .text = line, .score = if (hit) |h| h.score else 0, .highlights = highlights }) catch |err| switch (err) {
                error.StopSearch => break,
                error.Canceled => return err,
            };
        }
        _ = try stream.finish();
        return total;
    }
};
const testing = std.testing;

test "owned index results survive new searches and preserve application IDs" {
    const engine = Engine.init(testing.allocator, testing.io, .{ .threads = 1 });
    var first: Results = undefined;
    {
        const index = try engine.createIndex(.{});
        defer index.deinit();
        try index.add(99, "Open Settings");
        try index.add(17, "Start server");
        try index.add(42, "open");
        try testing.expectError(error.InvalidLine, index.add(123, "a\nb"));
        try testing.expectError(error.InvalidUtf8, index.add(123, "\xff"));
        var session = try index.session();
        defer session.deinit();
        try testing.expectError(error.SessionActive, index.session());
        first = try session.search("opst", .{ .limit = 1 });
        errdefer first.deinit();
        try index.add(222, "Open");
        var folded = try session.search("Open", .{ .mode = .literal, .ignore_case = true });
        defer folded.deinit();
        try testing.expectEqual(3, folded.items.len);
        var exact = try session.search("Open", .{ .mode = .literal });
        defer exact.deinit();
        try testing.expectEqual(2, exact.items.len);
        try testing.expectEqual(222, exact.items[1].id.?);
        var regex = try session.search("^open$", .{ .mode = .regex });
        defer regex.deinit();
        try testing.expectEqual(42, regex.items[0].id.?);
        var all = try session.search("", .{ .limit = 2 });
        defer all.deinit();
        try testing.expectEqual(4, all.total.?);
        try testing.expectEqual(2, all.items.len);
    }
    defer first.deinit();
    try testing.expectEqual(99, first.items[0].id.?);
    try testing.expectEqualStrings("Open Settings", first.items[0].text);
    try testing.expectEqualSlices(u32, &.{ 0, 1, 5, 7 }, first.items[0].highlights.positions);
}

test "only fuzzy file searches have a default size limit" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const size = (Grep.Options{}).max_file_size;
    const data = try testing.allocator.alloc(u8, size + 1);
    defer testing.allocator.free(data);
    @memset(data, 'x');
    @memcpy(data[0..4], "hit\n");
    try tmp.dir.writeFile(io, .{ .sub_path = "large", .data = data });
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(io, &buffer)];
    const engine = Engine.init(testing.allocator, io, .{});
    for ([_]hay.Mode{ .literal, .regex, .fuzzy }, [_]usize{ 1, 1, 0 }) |mode, count| {
        for ([_]?usize{ null, size, size + 1 }, [_]usize{ count, 0, 1 }) |limit, expected| {
            var hits = try engine.grep(.{ .root = root, .query = "hit", .mode = mode, .max_file_size = limit, .no_ignore = true });
            defer hits.deinit();
            try testing.expectEqual(expected, hits.items.len);
        }
    }
}

test "library grep suppresses all hits when a large file ends with a NUL" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const data = try testing.allocator.alloc(u8, 6 << 20);
    defer testing.allocator.free(data);
    @memset(data, 'x');
    @memcpy(data[0..4], "hit\n");
    data[data.len - 1] = 0;
    try tmp.dir.writeFile(io, .{ .sub_path = "log", .data = data });
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const file = buffer[0..try tmp.dir.realPathFile(io, "log", &buffer)];
    for ([_]usize{ 1, 3 }) |threads| {
        const engine = Engine.init(testing.allocator, io, .{ .threads = threads });
        var hits = try engine.grep(.{ .root = file, .query = "hit" });
        defer hits.deinit();
        try testing.expectEqual(0, hits.items.len);
    }
}

test "file results keep paths, normalized lines, and byte offsets" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "app.zig", .data = "zero\r\né hit42\r\nhit3" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".secret", .data = "hit4" });
    try tmp.dir.writeFile(io, .{ .sub_path = "data", .data = "hit4\x00" });
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(io, &buffer)];
    const engine = Engine.init(testing.allocator, io, .{});
    var excluded = try engine.grep(.{ .root = root, .query = "hit", .max_file_size = 1, .no_ignore = true });
    defer excluded.deinit();
    try testing.expectEqual(0, excluded.items.len);
    var paths = try engine.findFiles(.{ .root = root, .query = "app.zig", .no_ignore = true });
    defer paths.deinit();
    try testing.expectEqual(1, paths.items.len);
    const file = paths.items[0].path;
    try testing.expect(std.mem.endsWith(u8, file, "/app.zig"));
    var files = try engine.findFiles(.{ .root = root, .query = "apzg", .mode = .fuzzy, .no_ignore = true });
    defer files.deinit();
    try testing.expectEqualStrings(file, files.items[0].path);
    var lines = try engine.grep(.{ .root = root, .query = "hit[0-9]+", .mode = .regex, .no_ignore = true });
    defer lines.deinit();
    try testing.expectEqual(2, lines.items.len);
    try testing.expectEqualStrings(file, lines.items[0].path);
    try testing.expectEqual(2, lines.items[0].line);
    try testing.expectEqual(4, lines.items[0].column());
    try testing.expectEqual(8, lines.items[0].highlights.range.?.end);
    try testing.expectEqualStrings("é hit42", lines.items[0].text);
    try testing.expectEqualStrings("hit3", lines.items[1].text);
    var single = try engine.grep(.{ .root = file, .query = "hit", .limit = 1 });
    defer single.deinit();
    try testing.expectEqual(1, single.items.len);
    for ([_]?usize{ 1, null }) |limit| {
        var ranked = try engine.grep(.{ .root = file, .query = "ht", .mode = .fuzzy, .limit = limit });
        defer ranked.deinit();
        try testing.expectEqual(limit orelse 2, ranked.items.len);
        try testing.expectEqualStrings("hit3", ranked.items[0].text);
    }
}
test "a canceled query leaves the previous history prefix usable" {
    const engine = Engine.init(testing.allocator, testing.io, .{ .threads = 2 });
    const index = try engine.createIndex(.{ .ranking = .history });
    defer index.deinit();
    try index.add(2, "zig build --release");
    try index.add(1, "lb show release-note");
    var s = try index.session();
    defer s.deinit();
    var initial = try s.search("rel", .{ .limit = 1 });
    defer initial.deinit();
    var flag: CancelFlag = .init(true);
    try testing.expectError(error.Canceled, s.search("rele", .{ .canceled = &flag }));
    try testing.expectError(error.Canceled, engine.findFiles(.{ .canceled = &flag }));
    flag.store(false, .release);
    var ranked = try s.search("release", .{ .canceled = &flag });
    defer ranked.deinit();
    try testing.expectEqual(2, ranked.total.?);
    try testing.expectEqual(2, ranked.items[0].id.?);
    try testing.expectError(error.QueryTooLong, s.search(&@as([hay.max_query_len + 1]u8, @splat('a')), .{}));
    try testing.expectError(error.InvalidLimit, s.search("a", .{ .limit = 0 }));
    try testing.expectError(error.InvalidLine, s.search("a\x00", .{}));
    try testing.expectError(error.InvalidGroup, s.search("(", .{ .mode = .regex }));
}

test "parallel grep honors early stop and propagates visitor failures" {
    const Context = struct {
        calls: usize = 0,
        fail: bool = false,
        fn visit(ptr: *anyopaque, hit: Hit) !bool {
            const c: *@This() = @ptrCast(@alignCast(ptr));
            c.calls += 1;
            if (c.fail) return error.ClientError;
            try testing.expectEqualStrings("hit", hit.text);
            return false;
        }
    };
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "a", "b", "c" }) |name| try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "hit\nhit\n" });
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(io, &buffer)];
    const engine = Engine.init(testing.allocator, io, .{ .threads = 3 });
    var context: Context = .{};
    const visitor: Visitor = .{ .context = &context, .visit = Context.visit };
    const opts: FileOptions = .{ .root = root, .query = "hit", .no_ignore = true };
    try testing.expectEqual(1, try engine.visitGrep(opts, visitor));
    try testing.expectEqual(1, context.calls);
    context.fail = true;
    try testing.expectError(error.ClientError, engine.visitGrep(opts, visitor));
    try testing.expectEqual(2, context.calls);
}

test "independent engines can search concurrently with different limits" {
    const Job = struct {
        engine: Engine,
        fn run(job: @This()) !void {
            const index = try job.engine.createIndex(.{ .ranking = .path });
            defer index.deinit();
            for (0..5000) |i| try index.add(i, "foo/bar.zig");
            var s = try index.session();
            defer s.deinit();
            try testing.expectEqual(hay.threads.count(job.engine.threads, 10), s.core.searcher.workers.len);
            var results = try s.search("bar", .{ .limit = 5 });
            defer results.deinit();
            try testing.expectEqual(5000, results.total.?);
            try testing.expectEqual(5, results.items.len);
            try index.add(5000, "bar");
            var updated = try s.search("bar", .{ .limit = 5 });
            defer updated.deinit();
            try testing.expectEqual(5001, updated.total.?);
            try testing.expectEqual(5000, updated.items[0].id.?);
        }
    };
    const a: Job = .{ .engine = .init(testing.allocator, testing.io, .{ .threads = 1 }) };
    const b: Job = .{ .engine = .init(testing.allocator, testing.io, .{ .threads = 2 }) };
    var task = try testing.io.concurrent(Job.run, .{a});
    defer task.cancel(testing.io) catch {};
    try b.run();
    try task.await(testing.io);
}
fn exerciseIndex(gpa: Allocator) !void {
    const engine = Engine.init(gpa, testing.io, .{ .threads = 1 });
    const index = try engine.createIndex(.{});
    defer index.deinit();
    try index.add(21, "Open Settings");
    var results = try index.search("opst", .{});
    defer results.deinit();
    try testing.expectEqual(21, results.items[0].id.?);
}

test "index and result allocation failures release their storage" {
    try testing.checkAllAllocationFailures(testing.allocator, exerciseIndex, .{});
}
