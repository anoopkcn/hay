const EditorSession = @This();
const std = @import("std");
const hay = @import("hay");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Discovery = hay.Discovery;
const Grep = hay.Grep;
const Store = hay.Store;
const Session = hay.Session;
const match = hay.match;
const Prompt = @import("Prompt.zig");

const Request = struct {
    id: u64,
    mode: ?[]const u8 = null,
    literal: ?bool = null,
    regex: ?bool = null,
    ignore_case: ?bool = null,
    grep_memory: ?u32 = null,
    max_file_size: ?u32 = null,
    query: []const u8 = "",
    refresh: bool = false,
    limit: usize = Session.page_size,
    offset: isize = 0,
};

const Command = struct {
    id: u64 = 0,
    generation: u64 = 0,
    text: [Prompt.max_len]u8 = undefined,
    len: usize = 0,
    limit: usize = Session.page_size,
    offset: usize = 0,
    refresh: bool = false,
    checked_contents: bool = false,
    matching: match.Options = .{},
    grep_options: Grep.Options = .{},
    message: ?[]const u8 = null,

    fn parse(s: *const EditorSession, line: []const u8) Command {
        const parsed = std.json.parseFromSlice(Request, s.gpa, line, .{}) catch
            return .{ .message = "Expected a JSON request with a numeric id" };
        defer parsed.deinit();
        const r = parsed.value;
        if (r.query.len > Prompt.max_len) return .{ .id = r.id, .message = "Query exceeds 1024 bytes" };
        if (r.limit == 0 or r.limit > Session.page_size) return .{ .id = r.id, .message = "Limit must be between 1 and 128" };
        if (r.offset < 0) return .{ .id = r.id, .message = "The offset cannot be negative" };
        if (std.mem.findAny(u8, r.query, "\r\n\x00") != null or !std.unicode.utf8ValidateSlice(r.query))
            return .{ .id = r.id, .message = "Expected a single line of UTF-8 text" };
        var cmd: Command = .{
            .id = r.id,
            .len = r.query.len,
            .limit = r.limit,
            .offset = @intCast(r.offset),
            .refresh = r.refresh,
            .matching = s.matching,
            .grep_options = s.grep_options,
        };
        if (r.mode) |name| {
            const mode = std.meta.stringToEnum(enum { files, grep }, name) orelse
                return .{ .id = r.id, .message = "Expected mode files or grep" };
            cmd.matching.content = mode == .grep;
        }
        if (!cmd.matching.content and s.root.dir == null) return .{ .id = r.id, .message = "File search requires a directory" };
        if (cmd.matching.content and cmd.matching.history) return .{ .id = r.id, .message = "Cannot grep with --history" };
        if (r.literal == true and r.regex == true)
            return .{ .id = r.id, .message = "Choose either literal or regex" };
        if (r.literal == true) {
            cmd.matching.kind = .literal;
        } else if (r.regex == true) {
            cmd.matching.kind = .regex;
        } else if ((r.literal == false and cmd.matching.kind == .literal) or
            (r.regex == false and cmd.matching.kind == .regex))
        {
            cmd.matching.kind = .fuzzy;
        }
        if (r.ignore_case) |fold| cmd.matching.ignore_case = fold;
        cmd.grep_options.setLimits(r.max_file_size, r.grep_memory);
        @memcpy(cmd.text[0..cmd.len], r.query);
        return cmd;
    }
};

const Event = union(enum) {
    request: Command,
    progress,
    paths_ready,
    contents_ready: bool,
    failed: anyerror,
    eof,
};

const Cached = struct {
    query: []const u8 = "",
    limit: usize = 0,
    offset: usize = 0,
    count: ?Count = null,
    body: []const u8 = "",

    fn free(page: *Cached, gpa: Allocator) void {
        gpa.free(page.query);
        gpa.free(page.body);
        page.* = .{};
    }
};

const Index = struct {
    store: Store,
    session: Session,
    matching: match.Options = .{},
    recent: [8]Cached = @splat(.{}),
    next: usize = 0,

    fn init(index: *Index, gpa: Allocator, io: Io, thread_limit: ?usize) !void {
        index.* = .{ .store = try .init(gpa), .session = undefined };
        index.store.thread_limit = thread_limit;
        errdefer index.store.deinit();
        index.session = try .init(gpa, io, &index.store);
    }

    fn deinit(index: *Index) void {
        index.invalidate();
        index.session.deinit();
        index.store.deinit();
    }

    fn invalidate(index: *Index) void {
        index.session.reset();
        for (&index.recent) |*page| page.free(index.store.gpa);
    }
};

const Contents = struct {
    index: Index,
    grep: Grep,
    loader: ?Io.Future(void) = null,
    borrowed_paths: ?Store = null,
    stale: bool = false,
    initial: bool = true,
    next_chunk: usize = 0,
    stop_scoring: std.atomic.Value(bool) = .init(false),
    first_hits: ?[]Page.Item = null,
    first_count: u64 = 0,
    matches: Page.Matches = .{},

    fn discardHits(c: *Contents) void {
        const hits = c.first_hits orelse return;
        const gpa = c.index.store.gpa;
        for (hits) |item| gpa.free(item.owned.?);
        gpa.free(hits);
        c.first_hits = null;
    }

    fn finish(c: *Contents, io: Io) void {
        c.loader.?.await(io);
        c.loader = null;
        if (c.stop_scoring.load(.acquire)) c.discardHits();
        if (c.borrowed_paths) |*paths| paths.deinit();
        c.borrowed_paths = null;
        c.index.store.gram_size = if (c.grep.overflow.count() == 0) .full else .compact;
        c.initial = false;
        c.next_chunk = 0;
        c.grep.progress = null;
    }

    fn deinit(c: *Contents, io: Io) void {
        if (c.loader != null) c.finish(io);
        c.discardHits();
        c.matches.deinit(c.index.store.gpa);
        c.grep.deinit();
        c.index.deinit();
    }
};

gpa: Allocator,
io: Io,
root: Discovery,
matching: match.Options,
grep_options: Grep.Options,
files: Index = undefined,
contents: ?Contents = null,
out: *Io.Writer,
events: Io.Queue(Event),
generation: std.atomic.Value(u64) = .init(0),
canceled: std.atomic.Value(bool) = .init(false),
input_closed: std.atomic.Value(bool) = .init(false),
scanner: ?Io.Future(void) = null,
replacement: ?Store = null,
stamps: std.ArrayList(?Discovery.Stamp) = .empty,
stamp_generation: ?u64 = null,

pub fn serve(gpa: Allocator, io: Io, source: Discovery, grep_options: Grep.Options, matching: match.Options, out: *Io.Writer) !void {
    var buffer: [32]Event = undefined;
    var server: EditorSession = .{
        .gpa = gpa,
        .io = io,
        .root = source,
        .grep_options = grep_options,
        .matching = matching,
        .out = out,
        .events = .init(&buffer),
    };
    try server.files.init(gpa, io, source.options.thread_limit);
    defer server.files.deinit();
    defer if (server.contents) |*c| c.deinit(io);
    defer server.stamps.deinit(gpa);
    try server.startScan(source, &server.files.store);
    defer if (server.replacement) |*next| next.deinit();
    defer if (server.scanner) |*scanner| scanner.await(io);
    var reader = io.concurrent(read, .{&server}) catch |err| {
        server.events.close(io);
        return err;
    };
    defer reader.cancel(io);
    defer server.events.close(io);
    try server.loop();
}

fn post(s: *EditorSession, event: Event) void {
    s.events.putOneUncancelable(s.io, event) catch {};
}

fn progress(ctx: *anyopaque) void {
    const s: *EditorSession = @ptrCast(@alignCast(ctx));
    _ = s.events.putUncancelable(s.io, &.{.progress}, 0) catch {};
}

const Utf8Paths = hay.Utf8Paths;

fn startScan(s: *EditorSession, source: Discovery, target: *Store) !void {
    errdefer if (source.dir) |dir| dir.close(s.io);
    s.scanner = try s.io.concurrent(scan, .{ s, source, target });
}

fn shouldCollectStamps(s: *const EditorSession, cmd: *const Command) bool {
    if (@import("builtin").os.tag != .macos or s.root.dir == null or !cmd.matching.content) return false;
    const c = if (s.contents) |*c| c else return false;
    return c.loader == null and cmd.grep_options.memory != 0 and std.meta.eql(c.grep.options, cmd.grep_options);
}

fn scan(s: *EditorSession, source: Discovery, target: *Store) void {
    var paths: Utf8Paths = .{ .store = target, .stamps = if (s.stamp_generation != null) &s.stamps else null };
    source.walk(s.gpa, s.io, &paths) catch |err| return s.post(.{ .failed = err });
    target.finish() catch |err| return s.post(.{ .failed = err });
    s.post(.paths_ready);
}

fn finishScan(s: *EditorSession) void {
    s.scanner.?.await(s.io);
    s.scanner = null;
    const next = s.replacement orelse return;
    if (s.stamp_generation != s.generation.load(.acquire)) s.stamps.clearAndFree(s.gpa);
    s.files.invalidate();
    var previous = s.files.store;
    s.files.store = next;
    s.replacement = null;
    if (s.contents) |*c| {
        c.stale = true;
        if (c.loader != null and c.borrowed_paths == null) {
            c.borrowed_paths = previous;
            return;
        }
    }
    previous.deinit();
}

fn loadInitial(s: *EditorSession, c: *Contents, source: Grep.Source, cmd: *const Command) !void {
    var program: match.Regex = undefined;
    const query = try cmd.matching.parse(cmd.text[0..cmd.len], &program);
    if (query.isEmpty() or cmd.offset != 0 or c.grep.options.summaries_only) return c.grep.load(source);
    if (query.regex != null) program.canceled = &c.stop_scoring;
    var page: Page = .{
        .gpa = s.gpa,
        .io = s.io,
        .query = &query,
        .limit = cmd.limit,
        .canceled = &c.stop_scoring,
        .cache = &c.grep,
        .matches = &c.matches,
    };
    errdefer page.deinit();
    try Grep.scan(s.gpa, s.io, source, c.grep.options, &page, null);
    c.first_hits = try s.gpa.dupe(Page.Item, page.items[0..page.len]);
    c.first_count = page.count().?;
}

fn loadContents(s: *EditorSession, c: *Contents, source: Grep.Source, cmd: Command, stamps: []const ?Discovery.Stamp) void {
    defer s.gpa.free(stamps);
    if (c.initial) {
        s.loadInitial(c, source, &cmd) catch |err| return s.post(.{ .failed = err });
        s.post(.{ .contents_ready = false });
    } else {
        const changed = c.grep.refreshWithStamps(source, stamps) catch |err| return s.post(.{ .failed = err });
        s.post(.{ .contents_ready = changed });
    }
}

fn prepare(s: *EditorSession, cmd: *Command) !?*Index {
    if (!cmd.matching.content) {
        if (s.scanner != null and s.replacement == null) return null;
        return &s.files;
    }
    if (s.scanner != null) return null;
    if (s.contents) |*c| {
        if (c.loader != null and !c.initial) return null;
        const reuse = std.meta.eql(c.grep.options, cmd.grep_options);
        if (reuse and !c.stale) return &c.index;
        if (c.loader != null) return null;
        if (!reuse) {
            c.deinit(s.io);
            s.contents = null;
        }
    }
    if (s.contents == null) {
        s.contents = .{ .index = undefined, .grep = undefined };
        const c = &s.contents.?;
        errdefer s.contents = null;
        try c.index.init(s.gpa, s.io, s.root.options.thread_limit);
        c.grep = .{
            .store = &c.index.store,
            .io = s.io,
            .options = cmd.grep_options,
            .progress = .{ .ctx = s, .notify = progress },
        };
    }
    const c = &s.contents.?;
    c.matches.reset(s.gpa);
    c.stale = false;
    if (cmd.grep_options.memory == 0) return &c.index;
    cmd.checked_contents = !c.initial;
    const stamps = if (s.stamp_generation == cmd.generation) try s.stamps.toOwnedSlice(s.gpa) else &.{};
    errdefer s.gpa.free(stamps);
    c.loader = try s.io.concurrent(loadContents, .{ s, c, s.contentSource(), cmd.*, stamps });
    return null;
}

fn contentSource(s: *EditorSession) Grep.Source {
    return if (s.root.dir == null) .{ .tree = s.root } else .{ .snapshot = s.files.store.chunkSlice() };
}

fn read(s: *EditorSession) void {
    defer s.input_closed.store(true, .release);
    var buffer: [8192]u8 = undefined;
    var stdin = Io.File.stdin().readerStreaming(s.io, &buffer);
    const input = &stdin.interface;
    while (true) {
        var cmd: Command = if (input.takeDelimiter('\n')) |line|
            Command.parse(s, line orelse return s.post(.eof))
        else |err| switch (err) {
            error.ReadFailed => return s.post(.{ .failed = stdin.err.? }),
            error.StreamTooLong => long: {
                _ = input.discardDelimiterInclusive('\n') catch |e| switch (e) {
                    error.EndOfStream => 0,
                    error.ReadFailed => return s.post(.{ .failed = stdin.err.? }),
                };
                break :long .{ .message = "Request exceeds the input buffer" };
            },
        };
        cmd.generation = s.generation.fetchAdd(1, .release) + 1;
        s.canceled.store(true, .release);
        s.events.putOne(s.io, .{ .request = cmd }) catch return;
    }
}

fn loop(s: *EditorSession) !void {
    var current: ?Command = null;
    var program: match.Regex = undefined;
    var parsed: ?match.Query = null;
    var refresh = false;
    var eof = false;
    while (!eof or current != null) {
        switch (try s.events.getOne(s.io)) {
            .eof => {
                eof = true;
                continue;
            },
            .failed => |err| return err,
            .paths_ready => s.finishScan(),
            .contents_ready => |changed| {
                const c = &s.contents.?;
                c.finish(s.io);
                if (changed) c.index.invalidate();
                if (current == null or !current.?.matching.content) continue;
            },
            .progress => if (current == null or !current.?.matching.content) continue,
            .request => |cmd| {
                if (s.contents) |*c| {
                    if (c.loader == null) c.discardHits() else c.stop_scoring.store(true, .release);
                }
                current = cmd;
                parsed = null;
                refresh = refresh or cmd.refresh;
            },
        }
        const cmd = if (current) |*c| c else continue;
        if (refresh and s.scanner == null) {
            s.replacement = try .init(s.gpa);
            s.replacement.?.thread_limit = s.root.options.thread_limit;
            s.stamps.clearRetainingCapacity();
            s.stamp_generation = if (s.shouldCollectStamps(cmd)) cmd.generation else null;
            try s.startScan(try s.root.reopen(s.io), &s.replacement.?);
            refresh = false;
        }
        s.canceled.store(false, .release);
        if (cmd.generation != s.generation.load(.acquire)) continue;
        if (cmd.message) |message| {
            try s.report(cmd.id, message);
            current = null;
            continue;
        }
        if (parsed == null) {
            parsed = cmd.matching.parse(cmd.text[0..cmd.len], &program) catch |err| {
                try s.report(cmd.id, match.Query.errorMessage(err));
                current = null;
                continue;
            };
            if (parsed.?.regex != null) program.canceled = &s.canceled;
        }
        const query = &parsed.?;
        const index = try s.prepare(cmd) orelse continue;
        const done = if (query.content) s.contents.?.loader == null else s.scanner == null;
        if (!std.meta.eql(index.matching, cmd.matching)) {
            index.invalidate();
            index.matching = cmd.matching;
        }
        try s.respond(index, cmd, query, done);
        if (done) {
            if (query.content and Store.Grams.useful(query)) s.warmIndex();
            current = null;
        }
    }
}

const Warm = struct {
    server: *EditorSession,
    store: *Store,
    chunks: []const *Store.Chunk,
    next: std.atomic.Value(usize),
    retry: std.atomic.Value(usize) = .init(std.math.maxInt(usize)),

    fn stopped(w: *const Warm) bool {
        return w.server.canceled.load(.acquire) or w.server.input_closed.load(.acquire);
    }

    fn run(w: *Warm) void {
        while (!w.stopped()) {
            const i = w.next.fetchAdd(1, .monotonic);
            if (i >= w.chunks.len) break;
            const chunk = w.chunks[i];
            const n = chunk.count.load(.acquire);
            chunk.reserveBlockIndex(w.store.gpa, n, w.store.gram_size);
            if (chunk.ensureBlockIndex()) continue;
            chunk.allocateMasks(w.store.gpa) catch return;
            while (chunk.masked < n) {
                if (w.stopped()) {
                    _ = w.retry.fetchMin(i, .monotonic);
                    return;
                }
                const end = @min(n, chunk.masked + 64);
                if (chunk.offsets[end] - chunk.offsets[chunk.masked] > 65536) break;
                chunk.ensureMasks(end);
            }
        }
    }
};

fn warmIndex(s: *EditorSession) void {
    const contents = &s.contents.?;
    const store = &contents.index.store;
    const chunks = store.chunkSlice();
    if (contents.next_chunk >= chunks.len) return;
    var warm: Warm = .{ .server = s, .store = store, .chunks = chunks, .next = .init(contents.next_chunk) };
    if (warm.stopped()) return;
    var group: Io.Group = .init;
    const workers = hay.threads.count(store.thread_limit, @min(12, 1 + (chunks.len - contents.next_chunk) / 32));
    for (1..workers) |_| group.concurrent(s.io, Warm.run, .{&warm}) catch break;
    warm.run();
    group.await(s.io) catch return;
    contents.next_chunk = @min(chunks.len, warm.next.raw, warm.retry.raw);
}

fn report(s: *EditorSession, id: u64, message: []const u8) !void {
    try std.json.Stringify.value(.{ .id = id, .done = true, .@"error" = message, .results = [0]usize{} }, .{}, s.out);
    try s.out.writeByte('\n');
    try s.out.flush();
}

const Count = struct {
    lines: u64,
    include_count: bool = false,
};

fn reply(s: *EditorSession, id: u64, done: bool, count: ?Count, body: []const u8) !void {
    try s.out.print("{{\"id\":{d},\"done\":{},", .{ id, done });
    if (done) if (count) |n| {
        try s.out.print("\"total\":{d},", .{n.lines});
        if (n.include_count) try s.out.print("\"count\":{d},", .{n.lines});
    };
    try s.out.writeAll("\"results\":");
    try s.out.writeAll(body);
    try s.out.writeAll("}\n");
    try s.out.flush();
}

fn respond(s: *EditorSession, index: *Index, cmd: *const Command, query: *const match.Query, done: bool) !void {
    if (query.content) {
        if (cmd.offset != 0 and !done) return;
        if (query.isEmpty()) {
            index.session.reset();
            if (done) try s.reply(cmd.id, true, .{ .lines = 0 }, "[]");
            return;
        }
    }
    const text = cmd.text[0..cmd.len];
    for (index.recent) |page| {
        if (cmd.limit == page.limit and cmd.offset == page.offset and std.mem.eql(u8, text, page.query))
            return s.reply(cmd.id, done, page.count, page.body);
    }
    var buffer: Io.Writer.Allocating = .init(s.gpa);
    defer buffer.deinit();
    var count: ?Count = null;
    const cacheable = if (query.content)
        try s.writeGrep(&s.contents.?, cmd, query, &buffer.writer, &count)
    else paths: {
        try s.writePaths(cmd, query, &buffer.writer, &count);
        break :paths true;
    };
    if (buffer.writer.end == 0 or s.canceled.load(.acquire)) return;
    try s.reply(cmd.id, done, count, buffer.writer.buffered());
    if (done and cacheable and buffer.writer.end <= 1 << 20) {
        const slot = &index.recent[index.next];
        slot.free(s.gpa);
        slot.query = try s.gpa.dupe(u8, text);
        slot.body = try buffer.toOwnedSlice();
        slot.limit = cmd.limit;
        slot.offset = cmd.offset;
        slot.count = count;
        index.next = (index.next + 1) % index.recent.len;
    }
}

fn searchPage(s: *EditorSession, session: *Session, cmd: *const Command, query: *const match.Query) !?Session.Result {
    const text = cmd.text[0..cmd.len];
    var result = try session.search(text, query, cmd.offset + cmd.limit, &s.canceled) orelse return null;
    result.hits = result.hits[@min(cmd.offset, result.hits.len)..];
    return result;
}

fn writePaths(s: *EditorSession, cmd: *const Command, query: *const match.Query, out: *Io.Writer, total: *?Count) !void {
    var paths: [Session.page_size][]const u8 = undefined;
    var count: usize = 0;
    if (query.isEmpty()) {
        s.files.session.reset();
        total.* = .{ .lines = s.files.store.lineCount() };
        var next = s.files.store.nth(cmd.offset);
        while (count < cmd.limit) : (count += 1) {
            const index = next orelse break;
            paths[count] = s.files.store.line(index);
            next = s.files.store.after(index);
        }
    } else {
        const result = try s.searchPage(&s.files.session, cmd, query) orelse return;
        for (result.hits, 0..) |hit, i| paths[i] = s.files.store.line(hit.line());
        count = result.hits.len;
        total.* = .{ .lines = result.count };
    }
    try std.json.Stringify.value(paths[0..count], .{}, out);
}

fn writeGrep(s: *EditorSession, contents: *Contents, cmd: *const Command, query: *const match.Query, out: *Io.Writer, count: *?Count) !bool {
    const grep = &contents.grep;
    defer if (contents.loader == null) contents.discardHits();
    var page: Page = .{ .gpa = s.gpa, .io = s.io, .query = query, .limit = cmd.limit, .canceled = &s.canceled };
    defer page.deinit();
    const matcher = &contents.index.session.searcher.workers[0].matcher;
    if (contents.loader == null and (grep.options.memory == 0 or grep.overflow.count() != 0)) {
        try s.writeUncached(contents, cmd, &page, matcher, out, count);
        return false;
    }
    const result = try s.searchPage(&contents.index.session, cmd, query) orelse return false;
    if (contents.loader != null and result.hits.len == 0) return false;
    if (contents.loader == null) count.* = .{ .lines = result.count };
    for (result.hits) |hit| {
        page.items[page.len] = .{
            .loc = grep.location(hit.line()),
            .text = contents.index.store.line(hit.line()),
            .score = hit.score,
        };
        page.len += 1;
    }
    try writePage(&page, matcher, out);
    return true;
}

const Preview = struct {
    server: *EditorSession,
    id: u64,
    matcher: *match.Matcher,

    fn send(ctx: *anyopaque, page: *Page) !void {
        const preview: *const Preview = @ptrCast(@alignCast(ctx));
        const s = preview.server;
        if (s.canceled.load(.acquire)) return;
        var partial: Io.Writer.Allocating = .init(s.gpa);
        defer partial.deinit();
        try writePage(page, preview.matcher, &partial.writer);
        try s.reply(preview.id, false, null, partial.writer.buffered());
    }
};

fn collectMatches(s: *EditorSession, c: *Contents, page: *Page) !bool {
    const grep = &c.grep;
    page.matches = &c.matches;
    defer page.matches = null;
    if (c.first_hits) |hits| {
        @memcpy(page.items[0..hits.len], hits);
        page.len = hits.len;
        page.matched.raw = c.first_count;
        page.updateFloor();
        s.gpa.free(hits);
        c.first_hits = null;
    } else {
        const source: Grep.Source = if (grep.options.memory == 0 or s.root.dir == null) s.contentSource() else .{ .uncached = grep };
        try Grep.scan(s.gpa, s.io, source, grep.options, page, &s.canceled);
    }
    try grep.scoreCached(page);
    if (s.canceled.load(.acquire)) {
        c.matches.reset(s.gpa);
        return false;
    }
    c.matches.finish(page.count().?);
    return true;
}

fn writeUncached(s: *EditorSession, c: *Contents, cmd: *const Command, page: *Page, matcher: *match.Matcher, out: *Io.Writer, count: *?Count) !void {
    const matches = &c.matches;
    const text = cmd.text[0..cmd.len];
    const ranked = page.query.isRanked();
    var preview: Preview = .{ .server = s, .id = cmd.id, .matcher = matcher };
    if (cmd.offset == 0 and c.first_hits == null) page.preview = .{ .ctx = &preview, .send = Preview.send };
    for (0..2) |attempt| {
        page.checked_contents = cmd.checked_contents and attempt == 0;
        if (attempt != 0 or !matches.canReuse(text, cmd.matching, cmd.offset)) {
            if (c.first_hits == null) matches.reset(s.gpa);
            matches.options = cmd.matching;
            matches.query = try s.gpa.dupe(u8, text);
            if (!try s.collectMatches(c, page)) return;
        }
        if (cmd.offset != 0) {
            page.clear();
            while (ranked and matches.advance(cmd.offset, cmd.limit)) {
                if (!try s.collectMatches(c, page)) return;
                page.clear();
            }
            if (!try matches.read(&c.grep, page, cmd.offset)) {
                if (s.canceled.load(.acquire)) return;
                page.clear();
                continue;
            }
        }
        count.* = .{ .lines = matches.total, .include_count = ranked };
        return writePage(page, matcher, out);
    }
    matches.reset(s.gpa);
    try s.report(cmd.id, "Files changed while paging. Refresh the search");
}

const Page = hay.Page;

fn writePage(p: *Page, matcher: *match.Matcher, out: *Io.Writer) !void {
    var buffer: [4096]u32 = undefined;
    try out.writeByte('[');
    for (p.items[0..p.len], 0..) |item, i| {
        if (i != 0) try out.writeByte(',');
        const highlights: match.Highlights = if (item.span) |span|
            .{ .range = span }
        else
            matcher.highlights(p.query, item.text, &buffer);
        const first = highlights.first();
        var start: usize = if (item.text.len > buffer.len) first -| 256 else 0;
        while (start != 0 and item.text[start] & 0xc0 == 0x80) start -= 1;
        var end = @min(start + buffer.len, item.text.len);
        while (end < item.text.len and item.text[end] & 0xc0 == 0x80) end -= 1;
        var matches = highlights.offsets(buffer[0 .. end - first]);
        while (matches.len != 0 and matches[matches.len - 1] >= end) matches = matches[0 .. matches.len - 1];
        try std.json.Stringify.value(.{
            .path = item.loc.path,
            .line = item.loc.line,
            .column = first + 1,
            .text = item.text[start..end],
            .offset = if (start == 0) @as(?usize, null) else start,
            .matches = matches,
        }, .{ .emit_null_optional_fields = false }, out);
    }
    try out.writeByte(']');
}

test "idle indexes pause for a request and resume without changing matches" {
    const gpa = std.testing.allocator;
    var server: EditorSession = undefined;
    server.io = std.testing.io;
    server.contents = .{ .index = undefined, .grep = undefined };
    server.canceled = .init(true);
    server.input_closed = .init(false);
    const store = &server.contents.?.index.store;
    store.* = try .init(gpa);
    defer store.deinit();
    const full = 32;
    store.thread_limit = 2;
    const lines: [Store.Chunk.max_lines][14]u8 = @splat("ordinary line\n".*);
    for (0..full) |_| try store.append(std.mem.asBytes(&lines));
    for (0..256) |_| try store.append("hay needle\n");
    server.warmIndex();
    try std.testing.expectEqual(0, server.contents.?.next_chunk);
    try std.testing.expect(store.chunks[0].gram_index == null);
    server.canceled.store(false, .release);
    server.warmIndex();
    for (store.chunks[0..full]) |chunk| {
        try std.testing.expect(chunk.grams_ready);
        try std.testing.expect(chunk.index == null);
    }
    try std.testing.expectEqual(256, store.chunks[full].masked);
    var session = try Session.init(gpa, std.testing.io, store);
    defer session.deinit();
    var program: match.Regex = undefined;
    const options: match.Options = .{ .content = true, .kind = .literal };
    store.retire(0, 64);
    try store.append("new needle\n");
    for ([_][]const u8{ "needle", "unrelated", "ordinary" }, [_]u64{ 257, 0, full * Store.Chunk.max_lines - 64 }) |text, expected| {
        const query = try options.parse(text, &program);
        const found = (try session.search(text, &query, 32, &server.canceled)).?;
        try std.testing.expectEqual(expected, found.count);
    }
}
