const GrepSession = @This();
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
    message: ?[]const u8 = null,

    fn parse(gpa: Allocator, line: []const u8) Command {
        const parsed = std.json.parseFromSlice(Request, gpa, line, .{}) catch
            return .{ .message = "Expected a JSON request with a numeric id" };
        defer parsed.deinit();
        const r = parsed.value;
        if (r.query.len > Prompt.max_len) return .{ .id = r.id, .message = "Query exceeds 1024 bytes" };
        if (r.limit == 0 or r.limit > Session.page_size) return .{ .id = r.id, .message = "Limit must be between 1 and 128" };
        if (std.mem.findAny(u8, r.query, "\r\n\x00") != null or !std.unicode.utf8ValidateSlice(r.query))
            return .{ .id = r.id, .message = "Expected a single line of UTF-8 text" };
        var cmd: Command = .{ .id = r.id, .len = r.query.len, .limit = r.limit, .refresh = r.refresh };
        @memcpy(cmd.text[0..cmd.len], r.query);
        return cmd;
    }
};

const Event = union(enum) {
    request: Command,
    progress,
    ready,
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

gpa: Allocator,
io: Io,
grep: *Grep,
session: *Session,
out: *Io.Writer,
events: Io.Queue(Event),
generation: std.atomic.Value(u64) = .init(0),
canceled: std.atomic.Value(bool) = .init(false),
recent: [8]Cached = @splat(.{}),
next: usize = 0,
loading: bool = true,

pub fn serve(gpa: Allocator, io: Io, source: Discovery, options: Grep.Options, out: *Io.Writer) !void {
    var store: Store = try .init(gpa);
    defer store.deinit();
    var grep: Grep = .{ .store = &store, .io = io, .options = options };
    defer grep.deinit();
    var session: Session = try .init(gpa, io, &store);
    defer session.deinit();
    var buffer: [32]Event = undefined;
    var server: GrepSession = .{
        .gpa = gpa,
        .io = io,
        .grep = &grep,
        .session = &session,
        .out = out,
        .events = .init(&buffer),
    };
    defer server.invalidate();
    grep.progress = .{ .ctx = &server, .notify = progress };
    var loader = try io.concurrent(load, .{ &server, source });
    defer loader.await(io);
    var reader = io.concurrent(read, .{&server}) catch |err| {
        server.events.close(io);
        return err;
    };
    defer reader.cancel(io);
    defer server.events.close(io);
    try server.loop(source.prefix, source.options);
}

fn invalidate(s: *GrepSession) void {
    s.session.reset();
    for (&s.recent) |*page| page.free(s.gpa);
}

fn post(s: *GrepSession, event: Event) void {
    s.events.putOneUncancelable(s.io, event) catch {};
}

fn progress(ctx: *anyopaque) void {
    const s: *GrepSession = @ptrCast(@alignCast(ctx));
    _ = s.events.putUncancelable(s.io, &.{.progress}, 0) catch {};
}

fn load(s: *GrepSession, source: Discovery) void {
    s.grep.load(source) catch |err| return s.post(.{ .failed = err });
    s.post(.ready);
}

fn read(s: *GrepSession) void {
    var buffer: [8192]u8 = undefined;
    var stdin = Io.File.stdin().readerStreaming(s.io, &buffer);
    const input = &stdin.interface;
    while (true) {
        var cmd: Command = if (input.takeDelimiter('\n')) |line|
            Command.parse(s.gpa, line orelse return s.post(.eof))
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

fn loop(s: *GrepSession, root: []const u8, options: Discovery.Options) !void {
    var current: ?Command = null;
    var refresh = false;
    var eof = false;
    while (!eof or current != null) {
        switch (try s.events.getOne(s.io)) {
            .eof => {
                eof = true;
                continue;
            },
            .failed => |err| return err,
            .ready => {
                s.loading = false;
                s.grep.progress = null;
            },
            .progress => if (!s.loading) continue,
            .request => |cmd| {
                current = cmd;
                refresh = refresh or cmd.refresh;
            },
        }
        const cmd = current orelse continue;
        if (refresh and !s.loading) {
            const source = try Discovery.open(s.io, if (root.len == 0) "." else root, options);
            if (try s.grep.refresh(source)) s.invalidate();
            refresh = false;
        }
        s.canceled.store(false, .release);
        if (cmd.generation != s.generation.load(.acquire)) continue;
        if (cmd.message) |message| {
            try s.report(cmd.id, message);
            current = null;
            continue;
        }
        const text = cmd.text[0..cmd.len];
        var query = match.Query.parseChecked(text) catch |err| {
            try s.report(cmd.id, match.Query.errorMessage(err));
            current = null;
            continue;
        };
        query.content = true;
        if (query.isEmpty()) {
            s.session.reset();
            if (!s.loading) {
                try s.reply(cmd.id, true, "[]");
                current = null;
            }
            continue;
        }
        try s.respond(cmd, &query);
        if (!s.loading) current = null;
    }
}

fn report(s: *GrepSession, id: u64, message: []const u8) !void {
    try std.json.Stringify.value(.{ .id = id, .done = true, .@"error" = message, .results = [0]usize{} }, .{}, s.out);
    try s.out.writeByte('\n');
    try s.out.flush();
}

fn reply(s: *GrepSession, id: u64, done: bool, body: []const u8) !void {
    try s.out.print("{{\"id\":{d},\"done\":{},\"results\":", .{ id, done });
    try s.out.writeAll(body);
    try s.out.writeAll("}\n");
    try s.out.flush();
}

fn respond(s: *GrepSession, cmd: Command, query: *const match.Query) !void {
    const text = cmd.text[0..cmd.len];
    if (!s.loading) {
        for (s.recent) |page| {
            if (cmd.limit == page.limit and std.mem.eql(u8, text, page.query)) return s.reply(cmd.id, true, page.body);
        }
    }
    const result = try s.session.search(text, query, cmd.limit, &s.canceled) orelse return;
    if (s.loading and result.hits.len == 0) return;
    var page: Page = .{ .gpa = s.gpa, .io = s.io, .query = query, .limit = cmd.limit, .canceled = &s.canceled };
    defer page.deinit();
    for (result.hits) |hit| {
        page.items[page.len] = .{
            .loc = s.grep.location(hit.line()),
            .text = s.grep.store.line(hit.line()),
            .score = hit.score,
        };
        page.len += 1;
    }
    const matcher = &s.session.searcher.workers[0].matcher;
    if (!s.loading and s.grep.overflow.count() != 0) {
        if (page.len > 0) {
            var partial: Io.Writer.Allocating = .init(s.gpa);
            defer partial.deinit();
            try page.write(matcher, &partial.writer);
            try s.reply(cmd.id, false, partial.writer.buffered());
        }
        try Grep.scan(s.gpa, s.io, .{ .paths = s.grep.overflow.keys() }, s.grep.options.max_file_size, &page, &s.canceled);
    }
    if (s.canceled.load(.acquire)) return;
    var buffer: Io.Writer.Allocating = .init(s.gpa);
    defer buffer.deinit();
    try page.write(matcher, &buffer.writer);
    if (s.canceled.load(.acquire)) return;
    try s.reply(cmd.id, !s.loading, buffer.writer.buffered());
    if (!s.loading and buffer.writer.end <= 1 << 20) {
        const slot = &s.recent[s.next];
        slot.free(s.gpa);
        slot.query = try s.gpa.dupe(u8, text);
        slot.body = try buffer.toOwnedSlice();
        slot.limit = cmd.limit;
        s.next = (s.next + 1) % s.recent.len;
    }
}

const Page = struct {
    const Item = struct {
        loc: Grep.Location,
        score: u32,
        text: []const u8,
        owned: ?[]const u8 = null,

        fn better(a: Item, b: Item) bool {
            if (a.score != b.score) return a.score > b.score;
            return a.text.len < b.text.len;
        }
    };

    gpa: Allocator,
    io: Io,
    canceled: *const std.atomic.Value(bool),
    query: *const match.Query,
    limit: usize,
    items: [Session.page_size]Item = undefined,
    len: usize = 0,
    mutex: Io.Mutex = .init,
    floor: std.atomic.Value(u32) = .init(0),

    fn deinit(p: *Page) void {
        for (p.items[0..p.len]) |item| if (item.owned) |data| p.gpa.free(data);
    }

    pub fn scoreFile(p: *Page, matcher: *match.Matcher, path: []const u8, data: []const u8) !void {
        var lines = std.mem.splitScalar(u8, data[0 .. data.len - 1], '\n');
        var n: u64 = 0;
        while (lines.next()) |line| {
            if (p.canceled.load(.monotonic)) return;
            n += 1;
            const score = matcher.score(p.query, line) orelse continue;
            if (score < p.floor.load(.monotonic)) continue;
            var hit: Item = .{ .loc = .{ .path = path, .line = n }, .text = line, .score = score };
            p.mutex.lockUncancelable(p.io);
            defer p.mutex.unlock(p.io);
            var pos = p.len;
            while (pos != 0 and hit.better(p.items[pos - 1])) pos -= 1;
            if (pos == p.limit) continue;
            const owned = try std.mem.concat(p.gpa, u8, &.{ path, line });
            hit.owned = owned;
            hit.loc.path = owned[0..path.len];
            hit.text = owned[path.len..];
            if (p.len == p.limit) {
                if (p.items[p.len - 1].owned) |old| p.gpa.free(old);
            } else p.len += 1;
            @memmove(p.items[pos + 1 .. p.len], p.items[pos .. p.len - 1]);
            p.items[pos] = hit;
            if (p.len == p.limit) p.floor.store(p.items[p.len - 1].score, .monotonic);
        }
    }

    fn write(p: *Page, matcher: *match.Matcher, out: *Io.Writer) !void {
        var buffer: [match.max_terms * match.max_term_len]u32 = undefined;
        try out.writeByte('[');
        for (p.items[0..p.len], 0..) |item, i| {
            if (i != 0) try out.writeByte(',');
            const positions = matcher.sortedPositions(p.query, item.text, &buffer);
            const first = positions[0];
            var start: usize = if (item.text.len > 4096) first -| 256 else 0;
            while (start != 0 and item.text[start] & 0xc0 == 0x80) start -= 1;
            var end = @min(start + 4096, item.text.len);
            while (end < item.text.len and item.text[end] & 0xc0 == 0x80) end -= 1;
            try std.json.Stringify.value(.{
                .path = item.loc.path,
                .line = item.loc.line,
                .column = first + 1,
                .text = item.text[start..end],
                .offset = if (start == 0) @as(?usize, null) else start,
                .matches = positions,
            }, .{ .emit_null_optional_fields = false }, out);
        }
        try out.writeByte(']');
    }
};
