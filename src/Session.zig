const Session = @This();
const std = @import("std");
const Io = std.Io;
const match = @import("match.zig");
const Prompt = @import("Prompt.zig");
const Store = @import("Store.zig");
const Searcher = @import("Searcher.zig");

pub const page_size = 128;

searcher: Searcher,
prefixes: [4]Prefix = @splat(.{}),
current: usize = 0,
next: Searcher.MatchSet = .{},
limit: usize = 0,

const Prefix = struct {
    text: [Prompt.max_len]u8 = undefined,
    len: usize = 0,
    matches: Searcher.MatchSet = .{},

    fn applies(prefix: *const Prefix, text: []const u8) bool {
        return prefix.len != 0 and std.mem.startsWith(u8, text, prefix.text[0..prefix.len]);
    }
};

pub fn init(gpa: std.mem.Allocator, io: Io, store: *const Store) !Session {
    var searcher: Searcher = try .init(gpa, io, store, 0);
    searcher.cache = .{};
    return .{ .searcher = searcher };
}

pub fn deinit(s: *Session) void {
    for (&s.prefixes) |*prefix| prefix.matches.deinit(s.searcher.gpa);
    s.next.deinit(s.searcher.gpa);
    s.searcher.deinit();
}

pub fn reset(s: *Session) void {
    for (&s.prefixes) |*prefix| prefix.len = 0;
    if (s.searcher.cache) |*cache| cache.reset();
}

const Result = struct {
    hits: []const Searcher.Hit,
    count: u64,
    examined: u64,
};

fn bestPrefix(s: *Session, text: []const u8, regex: bool) ?usize {
    var best: ?usize = null;
    for (&s.prefixes, 0..) |*prefix, i| {
        if (regex and (i != s.current or prefix.len != text.len)) continue;
        if ((best == null or prefix.len > s.prefixes[best.?].len) and prefix.applies(text)) best = i;
    }
    return best;
}

pub fn search(s: *Session, text: []const u8, query: *const match.Query, limit: usize, canceled: *const std.atomic.Value(bool)) !?Result {
    const prefix = s.bestPrefix(text, query.regex != null);
    const exact = prefix != null and s.prefixes[prefix.?].len == text.len;
    const same = exact and prefix == s.current and (!query.isRanked() or s.limit == limit);
    const base = if (prefix) |i| &s.prefixes[i].matches else null;
    const current = &s.prefixes[s.current];
    const out = if (same) &current.matches else &s.next;
    const hits = try s.searcher.search(query, base, out, limit, same, canceled) orelse return null;
    if (!same) {
        if (exact) {
            s.current = prefix.?;
        } else if (query.regex == null and current.matches.bits.len <= 4096) {
            s.current = (s.current + 1) % s.prefixes.len;
        }
        const dest = &s.prefixes[s.current];
        std.mem.swap(Searcher.MatchSet, &s.next, &dest.matches);
        dest.len = text.len;
        @memcpy(dest.text[0..text.len], text);
    }
    s.limit = limit;
    const set = &s.prefixes[s.current].matches;
    return .{ .hits = hits, .count = set.count, .examined = set.examined };
}

const Recent = struct {
    const Page = struct {
        text: [Prompt.max_len]u8 = undefined,
        len: usize = 0,
        lines: [page_size]Store.LineIndex = undefined,
        count: usize = 0,
    };

    pages: [8]Page = @splat(.{}),
    next: usize = 0,

    fn getOrSearch(cache: *Recent, s: *Session, text: []const u8, query: *const match.Query) ![]const Store.LineIndex {
        for (&cache.pages) |*page| {
            if (std.mem.eql(u8, text, page.text[0..page.len])) return page.lines[0..page.count];
        }
        const canceled: std.atomic.Value(bool) = .init(false);
        const result = (try s.search(text, query, page_size, &canceled)).?;
        const page = &cache.pages[cache.next];
        cache.next = (cache.next + 1) % cache.pages.len;
        page.len = text.len;
        @memcpy(page.text[0..text.len], text);
        page.count = result.hits.len;
        for (result.hits, 0..) |hit, i| page.lines[i] = hit.line();
        return page.lines[0..page.count];
    }
};

pub fn serve(s: *Session, input: *Io.Reader, out: *Io.Writer, matching: match.Options) !void {
    var recent: Recent = .{};
    while (true) {
        if (input.takeDelimiter('\n')) |line| {
            try s.respond(line orelse return, out, matching, &recent);
        } else |err| switch (err) {
            error.ReadFailed => return err,
            error.StreamTooLong => {
                _ = input.discardDelimiterInclusive('\n') catch |e| switch (e) {
                    error.EndOfStream => 0,
                    error.ReadFailed => return e,
                };
                queryTooLong();
            },
        }
        try out.writeByte('\n');
        try out.flush();
    }
}

fn queryTooLong() void {
    std.debug.print("hay: a query can contain at most {d} bytes\n", .{Prompt.max_len});
}

fn respond(s: *Session, line: []const u8, out: *Io.Writer, matching: match.Options, recent: *Recent) !void {
    const text = std.mem.trimEnd(u8, line, "\r");
    if (text.len > Prompt.max_len) return queryTooLong();
    if (std.mem.findScalar(u8, text, 0) != null) {
        std.debug.print("hay: a query cannot contain a NUL byte\n", .{});
        return;
    }
    var program: match.Regex = undefined;
    const query = matching.parse(text, &program) catch |err| {
        std.debug.print("hay: {s}\n", .{match.Query.errorMessage(err)});
        return;
    };
    const store = s.searcher.store;
    if (query.isEmpty()) {
        s.reset();
        var next = store.nth(0);
        for (0..page_size) |_| {
            const index = next orelse break;
            try out.writeAll(store.line(index));
            try out.writeByte('\n');
            next = store.after(index);
        }
        return;
    }
    for (try recent.getOrSearch(s, text, &query)) |index| {
        try out.writeAll(store.line(index));
        try out.writeByte('\n');
    }
}

test "a canceled query does not replace the base for new lines or larger pages" {
    const testing = std.testing;
    var store: Store = try .init(testing.allocator);
    defer store.deinit();
    try store.append("main.zig\nmail.txt\n");
    var session: Session = try .init(testing.allocator, testing.io, &store);
    defer session.deinit();
    var canceled: std.atomic.Value(bool) = .init(false);
    const query: match.Query = .parse("ma");
    const initial = (try session.search("ma", &query, 1, &canceled)).?;
    try testing.expectEqual(2, initial.count);
    try testing.expectEqual(1, initial.hits.len);
    canceled.store(true, .monotonic);
    try testing.expect(try session.search("main", &.parse("main"), 1, &canceled) == null);
    canceled.store(false, .monotonic);
    try store.append("ma\nelsewhere\n");
    const updated = (try session.search("ma", &query, 1, &canceled)).?;
    try testing.expectEqualStrings("ma", store.line(updated.hits[0].line()));
    try testing.expectEqual(3, updated.count);
    try testing.expectEqual(4, updated.examined);
    const expanded = (try session.search("ma", &query, 8, &canceled)).?;
    try testing.expectEqual(3, expanded.hits.len);
    const narrowed = (try session.search("mail", &.parse("mail"), 8, &canceled)).?;
    try testing.expectEqual(1, narrowed.count);
    try testing.expectEqualStrings("mail.txt", store.line(narrowed.hits[0].line()));
}

test "a sibling query reuses its longest prefix and includes new lines" {
    const testing = std.testing;
    var store: Store = try .init(testing.allocator);
    defer store.deinit();
    try store.append("main.zig\nmail.txt\nmarker.txt\n");
    var session: Session = try .init(testing.allocator, testing.io, &store);
    defer session.deinit();
    const canceled: std.atomic.Value(bool) = .init(false);
    for ([_][]const u8{ "m", "ma", "mai", "main" }) |text| {
        _ = (try session.search(text, &.parse(text), 5, &canceled)).?;
    }
    const prefix = &session.prefixes[session.bestPrefix("mail", false).?];
    try testing.expectEqualStrings("mai", prefix.text[0..prefix.len]);
    try testing.expectEqual(2, prefix.matches.count);
    try testing.expect(session.bestPrefix("mail", true) == null);
    try store.append("mailbox\n");
    const result = (try session.search("mail", &.parse("mail"), 5, &canceled)).?;
    try testing.expectEqual(2, result.count);
    try testing.expectEqual(4, result.examined);
    session.reset();
    try testing.expect(session.bestPrefix("mail", false) == null);
}

test "unranked pages resize and grow across chunks without losing an earlier result on cancellation" {
    const testing = std.testing;
    var store: Store = try .init(testing.allocator);
    defer store.deinit();
    var session: Session = try .init(testing.allocator, testing.io, &store);
    defer session.deinit();
    const options: match.Options = .{ .content = true, .kind = .literal };
    var re: match.Regex = undefined;
    const query = try options.parse("abc", &re);
    var canceled: std.atomic.Value(bool) = .init(false);
    for (0..Store.Chunk.max_lines + 129) |n| try store.append(if (n % 1000 == 0) "abc\n" else "x\n");
    const first = (try session.search("abc", &query, 2, &canceled)).?;
    try testing.expectEqual(5, first.count);
    try testing.expectEqual(2, first.hits.len);
    const set = &session.prefixes[session.current].matches;
    const bits = set.bits.ptr;
    const expanded = (try session.search("abc", &query, 10, &canceled)).?;
    try testing.expectEqual(5, expanded.hits.len);
    try testing.expectEqual(bits, set.bits.ptr);
    try testing.expectEqual(0, store.chunks[0].masked);
    try testing.expect(store.chunks[0].index == null);
    try store.append("abc e\nabc f\n");
    canceled.store(true, .monotonic);
    try testing.expect(try session.search("abc", &query, 10, &canceled) == null);
    try testing.expectEqual(129, set.covered[1]);
    try testing.expectEqual(5, set.count);
    canceled.store(false, .monotonic);
    const grown = (try session.search("abc", &query, 10, &canceled)).?;
    try testing.expectEqual(7, grown.count);
    try testing.expectEqual(7, grown.hits.len);
    try testing.expectEqualStrings("abc e", store.line(grown.hits[5].line()));
    try testing.expectEqualStrings("abc f", store.line(grown.hits[6].line()));
    for (0..Store.Chunk.max_lines) |_| try store.append("abc\n");
    const shrunk = (try session.search("abc", &query, 1, &canceled)).?;
    try testing.expectEqual(7 + Store.Chunk.max_lines, shrunk.count);
    try testing.expectEqual(1, shrunk.hits.len);
    try testing.expectEqual(store.nth(0).?, shrunk.hits[0].line());
    store.retire(0, Store.Chunk.max_lines);
    session.reset();
    const refreshed = (try session.search("abc", &query, 1, &canceled)).?;
    try testing.expectEqual(2 + Store.Chunk.max_lines, refreshed.count);
    try testing.expectEqualStrings("abc e", store.line(refreshed.hits[0].line()));
}
