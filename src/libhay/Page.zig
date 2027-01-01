const Page = @This();
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Grep = @import("Grep.zig");
const match = @import("match.zig");
const Session = @import("Session.zig");

pub const Item = struct {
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
checked_contents: bool = false,
query: *const match.Query,
limit: usize,
items: [Session.page_size]Item = undefined,
len: usize = 0,
mutex: Io.Mutex = .init,
floor: std.atomic.Value(u64) = .init(0),
matched: std.atomic.Value(u64) = .init(0),

pub fn deinit(p: *Page) void {
    for (p.items[0..p.len]) |item| if (item.owned) |data| p.gpa.free(data);
}

pub const State = struct {
    matcher: match.Matcher = .{},
    selector: match.Regex.Filter.Selector = .{},
    regex: match.Regex.Matcher = undefined,
    ready: bool = false,
    missed_literal: bool = false,
};

pub fn full(p: *const Page) bool {
    return !p.query.isRanked() and p.floor.load(.monotonic) != 0;
}

pub fn count(p: *const Page) ?u64 {
    return if (p.query.isRanked()) p.matched.load(.monotonic) else null;
}

pub fn updateFloor(p: *Page) void {
    if (p.len == p.limit) p.floor.store(if (p.query.isRanked()) p.items[p.len - 1].rank() else 1, .monotonic);
}

pub fn position(p: *const Page, hit: Item) ?usize {
    var pos = p.len;
    if (p.query.isRanked()) {
        while (pos != 0 and hit.rank() > p.items[pos - 1].rank()) pos -= 1;
    }
    return if (pos == p.limit) null else pos;
}

pub fn insert(p: *Page, pos: usize, hit: Item) void {
    if (p.len == p.limit) {
        if (p.items[p.len - 1].owned) |old| p.gpa.free(old);
    } else p.len += 1;
    @memmove(p.items[pos + 1 .. p.len], p.items[pos .. p.len - 1]);
    p.items[pos] = hit;
    p.updateFloor();
}

pub fn scoreFile(p: *Page, state: *State, path: []const u8, data: []const u8) !void {
    return p.scoreFileAt(state, path, data, 0);
}

pub fn scoreFileAt(p: *Page, state: *State, path: []const u8, data: []const u8, line_offset: u64) !void {
    if (!state.ready) {
        _ = p.query.regexMatcher(&state.regex);
        state.ready = true;
    }
    const regex = if (p.query.regex != null) &state.regex else null;
    var lines: match.Regex.Filter.Lines = if (p.query.literal_text) |text|
        .{ .data = data, .fixed = state.selector.fixed.lines(data, text, p.query.ignore_case) }
    else
        match.Query.candidateLines(regex, &state.selector, data);
    state.missed_literal = p.query.literal_text != null;
    var matched: u64 = 0;
    defer _ = p.matched.fetchAdd(matched, .monotonic);
    while (lines.nextNumbered()) |line| {
        state.missed_literal = false;
        if (p.canceled.load(.monotonic) or p.full()) return;
        const score = if (p.query.isRanked()) state.matcher.score(p.query, line) orelse continue else unranked: {
            if (!lines.confirmed() and !regex.?.matches(line)) continue;
            break :unranked @as(u32, 0);
        };
        matched += 1;
        var hit: Item = .{
            .loc = .{ .path = path, .line = line_offset + lines.number },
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
