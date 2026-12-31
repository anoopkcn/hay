const std = @import("std");
const Io = std.Io;
const hay = @import("hay");
const Session = hay.Session;
const Store = hay.Store;
const match = hay.match;
const page_size = Session.page_size;

const Recent = struct {
    const Page = struct {
        text: [hay.max_query_len]u8 = undefined,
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
            try respond(s, line orelse return, out, matching, &recent);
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
    std.debug.print("hay: a query can contain at most {d} bytes\n", .{hay.max_query_len});
}

fn respond(s: *Session, line: []const u8, out: *Io.Writer, matching: match.Options, recent: *Recent) !void {
    const text = std.mem.trimEnd(u8, line, "\r");
    if (text.len > hay.max_query_len) return queryTooLong();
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
