const EditorSession = @This();
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Discovery = @import("Discovery.zig");
const Grep = @import("Grep.zig");
const Store = @import("Store.zig");
const Session = @import("Session.zig");
const match = @import("match.zig");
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
};

const Command = struct {
    id: u64 = 0,
    generation: u64 = 0,
    text: [Prompt.max_len]u8 = undefined,
    len: usize = 0,
    limit: usize = Session.page_size,
    refresh: bool = false,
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
        if (std.mem.findAny(u8, r.query, "\r\n\x00") != null or !std.unicode.utf8ValidateSlice(r.query))
            return .{ .id = r.id, .message = "Expected a single line of UTF-8 text" };
        var cmd: Command = .{
            .id = r.id,
            .len = r.query.len,
            .limit = r.limit,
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
    next_mask: usize = 0,
    stop_scoring: std.atomic.Value(bool) = .init(false),
    first_hits: ?[]Page.Item = null,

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
        c.initial = false;
        c.next_mask = 0;
        c.grep.progress = null;
    }

    fn deinit(c: *Contents, io: Io) void {
        if (c.loader != null) c.finish(io);
        c.discardHits();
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

const Utf8Paths = struct {
    store: *Store,

    pub fn append(p: *Utf8Paths, paths: []const u8) !void {
        if (std.unicode.utf8ValidateSlice(paths)) return p.store.append(paths);
        var rest = paths;
        while (std.mem.findScalar(u8, rest, '\n')) |end| {
            const line = rest[0 .. end + 1];
            if (std.unicode.utf8ValidateSlice(line)) try p.store.append(line);
            rest = rest[line.len..];
        }
    }
};

test "a path with invalid UTF-8 does not hide its neighbors in a JSON reply" {
    var store: Store = try .init(std.testing.allocator);
    defer store.deinit();
    var paths: Utf8Paths = .{ .store = &store };
    try paths.append("before\nbad\xffname\nafter\n");
    try std.testing.expectEqual(2, store.lineCount());
    try std.testing.expectEqualStrings("before", store.line(store.nth(0).?));
    try std.testing.expectEqualStrings("after", store.line(store.nth(1).?));
}

fn startScan(s: *EditorSession, source: Discovery, target: *Store) !void {
    errdefer if (source.dir) |dir| dir.close(s.io);
    s.scanner = try s.io.concurrent(scan, .{ s, source, target });
}

fn scan(s: *EditorSession, source: Discovery, target: *Store) void {
    var paths: Utf8Paths = .{ .store = target };
    source.walk(s.gpa, s.io, &paths) catch |err| return s.post(.{ .failed = err });
    target.finish() catch |err| return s.post(.{ .failed = err });
    s.post(.paths_ready);
}

fn finishScan(s: *EditorSession) void {
    s.scanner.?.await(s.io);
    s.scanner = null;
    const next = s.replacement orelse return;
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
    if (query.isEmpty()) return c.grep.load(source);
    if (query.regex != null) program.canceled = &c.stop_scoring;
    var page: Page = .{
        .gpa = s.gpa,
        .io = s.io,
        .query = &query,
        .limit = cmd.limit,
        .canceled = &c.stop_scoring,
        .cache = &c.grep,
    };
    errdefer page.deinit();
    try Grep.scan(s.gpa, s.io, source, c.grep.options, &page, null);
    c.first_hits = try s.gpa.dupe(Page.Item, page.items[0..page.len]);
}

fn loadContents(s: *EditorSession, c: *Contents, source: Grep.Source, cmd: Command) void {
    if (c.initial) {
        s.loadInitial(c, source, &cmd) catch |err| return s.post(.{ .failed = err });
        s.post(.{ .contents_ready = false });
    } else {
        const changed = c.grep.refresh(source) catch |err| return s.post(.{ .failed = err });
        s.post(.{ .contents_ready = changed });
    }
}

fn prepare(s: *EditorSession, cmd: *const Command) !?*Index {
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
    c.stale = false;
    if (cmd.grep_options.memory == 0) return &c.index;
    c.loader = try s.io.concurrent(loadContents, .{ s, c, s.contentSource(), cmd.* });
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
        if (query.content and query.isEmpty()) {
            index.session.reset();
            if (done) try s.reply(cmd.id, true, "[]");
        } else {
            try s.respond(index, cmd, query, done);
        }
        if (done) {
            if (query.content and query.literal_text != null and !query.isEmpty()) s.warmMasks();
            current = null;
        }
    }
}

fn warmMasks(s: *EditorSession) void {
    const contents = &s.contents.?;
    const chunks = contents.index.store.chunkSlice();
    while (contents.next_mask < chunks.len) : (contents.next_mask += 1) {
        const chunk = chunks[contents.next_mask];
        const n = chunk.count.load(.acquire);
        while (chunk.masked < n) {
            if (s.canceled.load(.acquire) or s.input_closed.load(.acquire)) return;
            const end = @min(n, chunk.masked + 64);
            if (chunk.offsets[end] - chunk.offsets[chunk.masked] > 65536) break;
            chunk.ensureMasks(end);
        }
    }
}

fn report(s: *EditorSession, id: u64, message: []const u8) !void {
    try std.json.Stringify.value(.{ .id = id, .done = true, .@"error" = message, .results = [0]usize{} }, .{}, s.out);
    try s.out.writeByte('\n');
    try s.out.flush();
}

fn reply(s: *EditorSession, id: u64, done: bool, body: []const u8) !void {
    try s.out.print("{{\"id\":{d},\"done\":{},\"results\":", .{ id, done });
    try s.out.writeAll(body);
    try s.out.writeAll("}\n");
    try s.out.flush();
}

fn respond(s: *EditorSession, index: *Index, cmd: *const Command, query: *const match.Query, done: bool) !void {
    const text = cmd.text[0..cmd.len];
    for (index.recent) |page| {
        if (cmd.limit == page.limit and std.mem.eql(u8, text, page.query)) return s.reply(cmd.id, done, page.body);
    }
    var buffer: Io.Writer.Allocating = .init(s.gpa);
    defer buffer.deinit();
    const cacheable = if (query.content)
        try s.writeGrep(&s.contents.?, cmd, query, &buffer.writer)
    else paths: {
        try s.writePaths(cmd, query, &buffer.writer);
        break :paths true;
    };
    if (buffer.writer.end == 0 or s.canceled.load(.acquire)) return;
    try s.reply(cmd.id, done, buffer.writer.buffered());
    if (done and cacheable and buffer.writer.end <= 1 << 20) {
        const slot = &index.recent[index.next];
        slot.free(s.gpa);
        slot.query = try s.gpa.dupe(u8, text);
        slot.body = try buffer.toOwnedSlice();
        slot.limit = cmd.limit;
        index.next = (index.next + 1) % index.recent.len;
    }
}

fn writePaths(s: *EditorSession, cmd: *const Command, query: *const match.Query, out: *Io.Writer) !void {
    var paths: [Session.page_size][]const u8 = undefined;
    var count: usize = 0;
    if (query.isEmpty()) {
        s.files.session.reset();
        var next = s.files.store.nth(0);
        while (count < cmd.limit) : (count += 1) {
            const index = next orelse break;
            paths[count] = s.files.store.line(index);
            next = s.files.store.after(index);
        }
    } else {
        const result = try s.files.session.search(cmd.text[0..cmd.len], query, cmd.limit, &s.canceled) orelse return;
        for (result.hits, 0..) |hit, i| paths[i] = s.files.store.line(hit.line());
        count = result.hits.len;
    }
    try std.json.Stringify.value(paths[0..count], .{}, out);
}

fn writeGrep(s: *EditorSession, contents: *Contents, cmd: *const Command, query: *const match.Query, out: *Io.Writer) !bool {
    const grep = &contents.grep;
    defer if (contents.loader == null) contents.discardHits();
    var page: Page = .{ .gpa = s.gpa, .io = s.io, .query = query, .limit = cmd.limit, .canceled = &s.canceled };
    defer page.deinit();
    const matcher = &contents.index.session.searcher.workers[0].matcher;
    if (grep.options.memory == 0) {
        try Grep.scan(s.gpa, s.io, s.contentSource(), grep.options, &page, &s.canceled);
        if (!s.canceled.load(.acquire)) try page.write(matcher, out);
        return false;
    }
    const text = cmd.text[0..cmd.len];
    const result = try contents.index.session.search(text, query, cmd.limit, &s.canceled) orelse return false;
    if (contents.loader != null and result.hits.len == 0) return false;
    for (result.hits) |hit| {
        page.items[page.len] = .{
            .loc = grep.location(hit.line()),
            .text = contents.index.store.line(hit.line()),
            .score = hit.score,
        };
        page.len += 1;
    }
    page.updateFloor();
    if (contents.loader != null and page.full()) contents.stop_scoring.store(true, .release);
    const needs_overflow = contents.loader == null and !page.full() and grep.overflow.count() != 0;
    if (needs_overflow and contents.first_hits != null) {
        for (contents.first_hits.?) |hit| {
            const pos = page.position(hit) orelse break;
            var borrowed = hit;
            borrowed.owned = null;
            page.insert(pos, borrowed);
        }
    } else if (needs_overflow) {
        if (page.len > 0) {
            var partial: Io.Writer.Allocating = .init(s.gpa);
            defer partial.deinit();
            try page.write(matcher, &partial.writer);
            try s.reply(cmd.id, false, partial.writer.buffered());
        }
        const source: Grep.Source = if (s.root.dir == null) .{ .tree = s.root } else .{ .paths = grep.overflow.keys() };
        try Grep.scan(s.gpa, s.io, source, grep.options, &page, &s.canceled);
    }
    if (s.canceled.load(.acquire)) return false;
    try page.write(matcher, out);
    return !needs_overflow;
}

const Page = struct {
    const Item = struct {
        loc: Grep.Location,
        score: u32,
        text: []const u8,
        owned: ?[]const u8 = null,
        span: ?match.Regex.Match = null,

        fn rank(item: Item) u64 {
            return (@as(u64, item.score) << 32) | ~@as(u32, @intCast(item.text.len));
        }
    };

    gpa: Allocator,
    io: Io,
    canceled: *const std.atomic.Value(bool),
    cache: ?*Grep = null,
    query: *const match.Query,
    limit: usize,
    items: [Session.page_size]Item = undefined,
    len: usize = 0,
    mutex: Io.Mutex = .init,
    floor: std.atomic.Value(u64) = .init(0),

    fn deinit(p: *Page) void {
        for (p.items[0..p.len]) |item| if (item.owned) |data| p.gpa.free(data);
    }

    pub const State = struct {
        matcher: match.Matcher = .{},
        selector: match.Regex.Filter.Selector = .{},
        regex: match.Regex.Matcher = undefined,
        ready: bool = false,
    };

    pub fn full(p: *const Page) bool {
        return !p.query.isRanked() and p.floor.load(.monotonic) != 0;
    }

    fn updateFloor(p: *Page) void {
        if (p.len == p.limit) p.floor.store(if (p.query.isRanked()) p.items[p.len - 1].rank() else 1, .monotonic);
    }

    fn position(p: *const Page, hit: Item) ?usize {
        var pos = p.len;
        if (p.query.isRanked()) {
            while (pos != 0 and hit.rank() > p.items[pos - 1].rank()) pos -= 1;
        }
        return if (pos == p.limit) null else pos;
    }

    fn insert(p: *Page, pos: usize, hit: Item) void {
        if (p.len == p.limit) {
            if (p.items[p.len - 1].owned) |old| p.gpa.free(old);
        } else p.len += 1;
        @memmove(p.items[pos + 1 .. p.len], p.items[pos .. p.len - 1]);
        p.items[pos] = hit;
        p.updateFloor();
    }

    pub fn scoreFile(p: *Page, state: *State, path: []const u8, data: []const u8) !void {
        if (!state.ready) {
            _ = p.query.regexMatcher(&state.regex);
            state.ready = true;
        }
        const regex = if (p.query.regex != null) &state.regex else null;
        var lines: match.Regex.Filter.Lines = if (p.query.literal_text) |text|
            .{ .data = data, .fixed = state.selector.fixed.lines(data, text, p.query.ignore_case) }
        else
            match.Query.candidateLines(regex, &state.selector, data);
        while (lines.nextNumbered()) |line| {
            if (p.canceled.load(.monotonic) or p.full()) return;
            const score = if (p.query.isRanked()) state.matcher.score(p.query, line) orelse continue else unranked: {
                if (!lines.confirmed() and !regex.?.matches(line)) continue;
                break :unranked @as(u32, 0);
            };
            var hit: Item = .{
                .loc = .{ .path = path, .line = lines.number },
                .text = line,
                .score = score,
                .span = lines.exactSpan(),
            };
            if (p.query.isRanked() and hit.rank() <= p.floor.load(.monotonic)) continue;
            p.mutex.lockUncancelable(p.io);
            defer p.mutex.unlock(p.io);
            const pos = p.position(hit) orelse continue;
            const owned = try std.mem.concat(p.gpa, u8, &.{ path, line });
            hit.owned = owned;
            hit.loc.path = owned[0..path.len];
            hit.text = owned[path.len..];
            p.insert(pos, hit);
            if (p.full()) return;
        }
    }

    fn write(p: *Page, matcher: *match.Matcher, out: *Io.Writer) !void {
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
};

test "idle masks pause for a request and resume without changing matches" {
    const gpa = std.testing.allocator;
    var server: EditorSession = undefined;
    server.contents = .{ .index = undefined, .grep = undefined };
    server.canceled = .init(true);
    server.input_closed = .init(false);
    const store = &server.contents.?.index.store;
    store.* = try .init(gpa);
    defer store.deinit();
    for (0..256) |_| try store.append("hay needle\n");
    server.warmMasks();
    try std.testing.expectEqual(0, store.chunks[0].masked);
    server.canceled.store(false, .release);
    server.warmMasks();
    try std.testing.expectEqual(256, store.chunks[0].masked);
    var session = try Session.init(gpa, std.testing.io, store);
    defer session.deinit();
    var program: match.Regex = undefined;
    const options: match.Options = .{ .content = true, .kind = .literal };
    for ([_][]const u8{ "needle", "unrelated" }, [_]u64{ 256, 0 }) |text, expected| {
        const query = try options.parse(text, &program);
        const found = (try session.search(text, &query, 32, &server.canceled)).?;
        try std.testing.expectEqual(expected, found.count);
    }
}
