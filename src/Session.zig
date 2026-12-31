const Session = @This();
const std = @import("std");
const Io = std.Io;
const match = @import("match.zig");
const Prompt = @import("Prompt.zig");
const Store = @import("Store.zig");
const Searcher = @import("Searcher.zig");

pub const page_size = 128;

searcher: Searcher,
previous: Searcher.MatchSet = .{},
next: Searcher.MatchSet = .{},
text: [Prompt.max_len]u8 = undefined,
len: usize = 0,
limit: usize = 0,

pub fn init(gpa: std.mem.Allocator, io: Io, store: *const Store) !Session {
    var searcher: Searcher = try .init(gpa, io, store, 0);
    searcher.cache = .{};
    return .{ .searcher = searcher };
}

pub fn deinit(s: *Session) void {
    s.previous.deinit(s.searcher.gpa);
    s.next.deinit(s.searcher.gpa);
    s.searcher.deinit();
}

pub fn reset(s: *Session) void {
    s.len = 0;
}

const Result = struct {
    hits: []const Searcher.Hit,
    count: u64,
    examined: u64,
};

pub fn search(s: *Session, text: []const u8, query: *const match.Query, limit: usize, canceled: *const std.atomic.Value(bool)) !?Result {
    const prefix = s.len != 0 and std.mem.startsWith(u8, text, s.text[0..s.len]);
    const unchanged = prefix and s.len == text.len;
    const base = if (unchanged or (prefix and query.regex == null)) &s.previous else null;
    const same = unchanged and s.limit == limit;
    const hits = try s.searcher.search(query, base, &s.next, limit, same, canceled) orelse return null;
    std.mem.swap(Searcher.MatchSet, &s.next, &s.previous);
    s.limit = limit;
    s.len = text.len;
    @memcpy(s.text[0..s.len], text);
    return .{ .hits = hits, .count = s.previous.count, .examined = s.previous.examined };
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
