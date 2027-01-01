const Matches = @This();
const std = @import("std");
const Allocator = std.mem.Allocator;
const Grep = @import("Grep.zig");
const Page = @import("Page.zig");
const Stamp = @import("Discovery.zig").Stamp;
const match = @import("match.zig");

const window = 8192;

pub const File = struct {
    path: []const u8,
    cached: bool,
    stamp: Stamp,

    pub fn before(a: File, b: File) bool {
        if (a.cached != b.cached) return a.cached;
        return std.mem.lessThan(u8, a.path, b.path);
    }
};

pub const Range = struct {
    start: usize = 0,
    end: ?usize = null,
    line_offset: u64 = 0,
};

const Run = struct {
    file: File,
    count: u64,
    range: Range,

    fn before(_: void, a: Run, b: Run) bool {
        if (std.mem.eql(u8, a.file.path, b.file.path)) return a.range.start < b.range.start;
        return a.file.before(b.file);
    }
};

pub const Hit = struct {
    file: File,
    line: u64,
    start: usize,
    len: u32,
    score: u32,

    fn worstFirst(_: void, a: Hit, b: Hit) std.math.Order {
        if (before({}, a, b)) return .gt;
        return if (before({}, b, a)) .lt else .eq;
    }

    pub fn before(_: void, a: Hit, b: Hit) bool {
        if (a.score != b.score) return a.score > b.score;
        if (a.len != b.len) return a.len < b.len;
        if (std.mem.eql(u8, a.file.path, b.file.path)) return a.line < b.line;
        return a.file.before(b.file);
    }
};

runs: std.ArrayList(Run) = .empty,
hits: std.PriorityQueue(Hit, void, Hit.worstFirst) = .empty,
after: ?Hit = null,
base: u64 = 0,
total: u64 = 0,
query: []const u8 = "",
options: match.Options = .{},

pub fn deinit(m: *Matches, gpa: Allocator) void {
    m.runs.deinit(gpa);
    m.hits.deinit(gpa);
    gpa.free(m.query);
    m.* = .{};
}

pub fn reset(m: *Matches, gpa: Allocator) void {
    m.runs.clearRetainingCapacity();
    m.hits.items.len = 0;
    m.after = null;
    m.base = 0;
    m.total = 0;
    gpa.free(m.query);
    m.query = "";
}

pub fn canReuse(m: *const Matches, text: []const u8, options: match.Options, offset: usize) bool {
    return offset > 0 and offset >= m.base and std.meta.eql(m.options, options) and std.mem.eql(u8, m.query, text);
}

pub fn addRun(m: *Matches, gpa: Allocator, file: File, count: u64, range: Range) !void {
    try m.runs.append(gpa, .{ .file = file, .count = count, .range = range });
}

pub fn addHit(m: *Matches, gpa: Allocator, hit: Hit) !?Hit {
    if (m.hits.count() == window) {
        const worst = m.hits.peek().?;
        if (!Hit.before({}, hit, worst)) return worst;
        _ = m.hits.pop();
    }
    try m.hits.push(gpa, hit);
    return if (m.hits.count() == window) m.hits.peek() else null;
}

pub fn finish(m: *Matches, count: u64) void {
    m.total = count;
    std.mem.sortUnstable(Run, m.runs.items, {}, Run.before);
    std.mem.sortUnstable(Hit, m.hits.items, {}, Hit.before);
}

pub fn advance(m: *Matches, offset: usize, limit: usize) bool {
    const next = m.base + m.hits.items.len;
    if (offset >= m.total or next >= @min(offset + limit, m.total) or m.hits.count() < window) return false;
    const skip = @min(window, offset - m.base);
    m.base += skip;
    m.after = m.hits.items[skip - 1];
    m.hits.items.len = 0;
    return true;
}

pub fn read(m: *const Matches, grep: *Grep, page: *Page, offset: usize) !bool {
    if (offset >= m.total) return true;
    var buffer: std.ArrayList(u8) = .empty;
    defer buffer.deinit(grep.store.gpa);
    if (!page.query.isRanked()) {
        const state = try page.gpa.create(Page.State);
        defer page.gpa.destroy(state);
        state.* = .{};
        page.skip = offset;
        for (m.runs.items) |run| {
            if (page.skip >= run.count) {
                page.skip -= run.count;
                continue;
            }
            if (page.canceled.load(.monotonic)) return false;
            const data = try grep.readPageFile(run.file, run.range, &buffer) orelse return false;
            try page.scoreFileAt(state, run.file.path, data, run.range.line_offset);
            if (page.full()) break;
        }
        return page.len == @min(page.limit, m.total - offset);
    }
    const start = offset - m.base;
    const end = @min(start + page.limit, m.hits.items.len);
    if (start >= end) return false;
    const hits = m.hits.items[start..end];
    var last: []const u8 = "";
    var data: []const u8 = "";
    for (hits) |hit| {
        if (page.canceled.load(.monotonic)) return false;
        if (!std.mem.eql(u8, last, hit.file.path)) {
            data = try grep.readPageFile(hit.file, .{}, &buffer) orelse return false;
            last = hit.file.path;
        }
        if (hit.start + hit.len > data.len) return false;
        const line = try page.gpa.dupe(u8, data[hit.start..][0..hit.len]);
        page.items[page.len] = .{
            .loc = .{ .path = hit.file.path, .line = hit.line },
            .score = hit.score,
            .text = line,
            .owned = line,
        };
        page.len += 1;
    }
    return true;
}
