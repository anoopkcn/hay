const Page = @This();
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Grep = @import("Grep.zig");
const match = @import("match.zig");
const Session = @import("Session.zig");
pub const Matches = @import("GrepMatches.zig");

pub const Item = struct {
    loc: Grep.Location,
    score: u32,
    text: []const u8,
    owned: ?[]const u8 = null,
    span: ?match.Regex.Match = null,
    cached: bool = false,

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
matches: ?*Matches = null,
skip: u64 = 0,
preview: ?struct {
    ctx: *anyopaque,
    send: *const fn (*anyopaque, *Page) anyerror!void,
} = null,

pub fn deinit(p: *Page) void {
    for (p.items[0..p.len]) |item| if (item.owned) |data| p.gpa.free(data);
}

pub fn clear(p: *Page) void {
    p.deinit();
    p.len = 0;
    p.skip = 0;
    p.floor.raw = 0;
    p.matched.raw = 0;
}

pub const State = struct {
    matcher: match.Matcher = .{},
    selector: match.Regex.Filter.Selector = .{},
    regex: match.Regex.Matcher = undefined,
    ready: bool = false,
    missed_literal: bool = false,
    stamp: @import("Discovery.zig").Stamp = undefined,
    cached: bool = false,
    cutoff: ?Matches.Hit = null,
    range: Matches.Range = .{},
};

pub fn full(p: *const Page) bool {
    return p.matches == null and !p.query.isRanked() and p.floor.load(.monotonic) != 0;
}

pub fn count(p: *const Page) ?u64 {
    return if (p.matches != null or p.query.isRanked()) p.matched.load(.monotonic) else null;
}

pub fn updateFloor(p: *Page) void {
    if (p.len == p.limit) p.floor.store(if (p.query.isRanked()) p.items[p.len - 1].rank() else 1, .monotonic);
}

pub fn position(p: *const Page, hit: Item) ?usize {
    var pos = p.len;
    while (pos != 0) : (pos -= 1) {
        const prev = p.items[pos - 1];
        if (p.query.isRanked() and hit.rank() != prev.rank()) {
            if (hit.rank() < prev.rank()) break;
            continue;
        }
        if (p.matches == null) break;
        if (hit.cached != prev.cached) {
            if (!hit.cached) break;
        } else if (!std.mem.lessThan(u8, hit.loc.path, prev.loc.path)) break;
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
    const file: Matches.File = .{ .path = path, .cached = state.cached, .stamp = state.stamp };
    var keep = true;
    while (lines.nextNumbered()) |line| {
        state.missed_literal = false;
        if (p.canceled.load(.monotonic) or p.full()) return;
        const score = if (p.query.isRanked()) state.matcher.score(p.query, line) orelse continue else unranked: {
            if (!lines.confirmed() and !regex.?.matches(line)) continue;
            break :unranked @as(u32, 0);
        };
        matched += 1;
        if (p.skip != 0) {
            p.skip -= 1;
            continue;
        }
        if (!keep) continue;
        const hit: Item = .{
            .loc = .{ .path = path, .line = line_offset + lines.number },
            .text = line,
            .score = score,
            .span = lines.exactSpan(),
            .cached = state.cached,
        };
        if (p.matches) |results| {
            if (p.query.isRanked()) {
                const key: Matches.Hit = .{
                    .file = file,
                    .line = hit.loc.line,
                    .start = lines.start,
                    .len = @intCast(line.len),
                    .score = score,
                };
                if (results.after) |after| if (!Matches.Hit.before({}, after, key)) continue;
                if (state.cutoff) |cutoff| if (!Matches.Hit.before({}, key, cutoff)) continue;
                p.mutex.lockUncancelable(p.io);
                defer p.mutex.unlock(p.io);
                state.cutoff = try results.addHit(p.gpa, key);
                if (results.base != 0 or hit.rank() < p.floor.raw) continue;
                _ = try p.saveHit(hit);
                continue;
            }
            if (matched >= p.limit) keep = false;
        }
        if (p.query.isRanked() and hit.rank() <= p.floor.load(.monotonic)) continue;
        p.mutex.lockUncancelable(p.io);
        defer p.mutex.unlock(p.io);
        if (!try p.saveHit(hit) and !p.query.isRanked()) keep = false;
        if (p.full()) return;
    }
    if (p.matches) |results| {
        if (matched > 0 and !p.query.isRanked()) {
            p.mutex.lockUncancelable(p.io);
            defer p.mutex.unlock(p.io);
            try results.addRun(p.gpa, file, matched, state.range);
        }
    }
}

pub fn saveHit(p: *Page, hit: Item) !bool {
    const pos = p.position(hit) orelse return false;
    const path = hit.loc.path;
    const owned = try std.mem.concat(p.gpa, u8, &.{ path, hit.text });
    var copy = hit;
    copy.owned = owned;
    copy.loc.path = owned[0..path.len];
    copy.text = owned[path.len..];
    p.insert(pos, copy);
    if (p.len == p.limit) {
        if (p.preview) |preview| {
            p.preview = null;
            try preview.send(preview.ctx, p);
        }
    }
    return true;
}
