const Lanes = @This();
const std = @import("std");
const literal = @import("literal.zig");
const Regex = @import("Regex.zig");
const States = @import("RegexStates.zig");

const count = 8;
const max_span = 4096;
const min_span = 256;
const width = 256;
const max_states = 125;
const sink = max_states * width;
const matched = sink + width;
const lost = matched + width;
const hit = lost + width;
const max_strikes = 12;
const first_pause = 1 << 20;
const longest_pause = 1 << 28;

table: [hit + width]u16,
ends: [count][max_span + 1]u16,
starts: [count + 1]usize,
found: [count]u16,
sunk: [count]bool,

pub const Line = struct { start: usize, end: usize };

pub const Progress = struct {
    mode: enum { measure, single, lanes } = .measure,
    block: enum { none, single, lanes } = .none,
    start: usize = 0,
    end: usize = 0,
    lane: usize = 0,
    at: usize = 0,
    left: usize = 0,
    pause: usize = first_pause,
    strikes: usize = 0,
    walked: usize = 0,
    matches: usize = 0,
    locating: bool = false,
    batch_matches: bool = false,
    version: usize = std.math.maxInt(usize),
    wide: bool = false,
};

pub fn begin(p: *Progress, len: usize) bool {
    p.block = .none;
    p.end = 0;
    if (p.mode != .single) return true;
    p.left -|= len;
    if (p.left == 0) p.mode = .measure;
    return false;
}

pub fn next(m: *Regex.Matcher, data: []const u8, from: usize) ?Line {
    const p = &m.progress;
    var pos = from;
    while (true) {
        switch (p.block) {
            .none => {},
            .single => while (pos < p.end) {
                const start = pos;
                const end = std.mem.findScalarPos(u8, data, start, '\n').?;
                pos = end + 1;
                if (!m.matches(data[start..end])) continue;
                p.matches += 1;
                return .{ .start = start, .end = end };
            },
            .lanes => if (m.lanes.nextFound(m, data, &pos)) |line| return line,
        }
        if (p.block != .none) finish(m, data[p.start..p.end]);
        if (pos == data.len or p.mode == .single) return null;
        if (m.dfa.re.canceled) |flag| if (flag.load(.monotonic)) return null;
        startBlock(m, data, pos);
        if (p.batch_matches and p.block == .lanes and m.lanes.allMatched(data)) {
            p.lane = count;
            return .{ .start = pos, .end = p.end - 1 };
        }
    }
}

fn allMatched(l: *const Lanes, data: []const u8) bool {
    for (l.found, l.sunk, 0..) |n, sunk, k| {
        if (sunk or n == 0 or l.ends[k][n - 1] + 1 != l.spanLen(k)) return false;
        if (n != std.mem.countScalar(u8, data[l.starts[k]..l.starts[k + 1]], '\n')) return false;
    }
    return true;
}

fn nextFound(l: *Lanes, m: *Regex.Matcher, data: []const u8, pos: *usize) ?Line {
    const p = &m.progress;
    while (p.lane < count) : (p.lane += 1) {
        const end = l.starts[p.lane + 1];
        if (l.sunk[p.lane]) {
            pos.* = @max(pos.*, l.starts[p.lane]);
            while (pos.* < end) {
                const start = pos.*;
                const newline = std.mem.findScalarPos(u8, data, start, '\n').?;
                pos.* = newline + 1;
                const line = data[start..newline];
                const learned = if (line.len <= max_span) m.dfa.learn(line) else null;
                if (learned orelse m.matches(line)) return .{ .start = start, .end = newline };
            }
        } else if (p.at < l.found[p.lane]) {
            const newline = l.starts[p.lane] + l.ends[p.lane][p.at];
            p.at += 1;
            return .{ .start = literal.afterLastNewline(data[0..newline]), .end = newline };
        }
        p.at = 0;
    }
    pos.* = p.end;
    return null;
}

fn finish(m: *Regex.Matcher, block: []const u8) void {
    const p = &m.progress;
    if (p.block == .lanes) {
        for (m.lanes.found) |found| p.matches += found;
    }
    const crowded = p.locating and 2 * p.matches > std.mem.countScalar(u8, block, '\n');
    if (crowded) pause(p) else switch (p.mode) {
        .measure => {
            const thorough = 4 * (m.dfa.walked - p.walked) >= block.len;
            const fits = m.dfa.prepare() and m.dfa.states.count <= max_states;
            if (thorough and fits) p.mode = .lanes else pause(p);
        },
        .single => {},
        .lanes => if (p.block == .lanes) {
            var sunk: usize = 0;
            for (m.lanes.sunk) |s| sunk += @intFromBool(s);
            if (sunk <= count / 4) {
                p.strikes = 0;
                p.pause = first_pause;
            } else if (!p.wide and m.dfa.re.ascii_only and !isAscii(block)) {
                p.wide = true;
                p.version = std.math.maxInt(usize);
            } else {
                p.strikes += if (p.version == m.dfa.version) max_strikes / 2 else 1;
                if (p.strikes >= max_strikes or !m.dfa.prepare()) pause(p);
            }
        },
    }
    p.block = .none;
}

fn pause(p: *Progress) void {
    p.mode = .single;
    p.left = p.pause;
    p.pause = @min(2 * p.pause, longest_pause);
    p.strikes = 0;
}

fn isAscii(bytes: []const u8) bool {
    for (bytes) |c| if (c >= 128) return false;
    return true;
}

fn startBlock(m: *Regex.Matcher, data: []const u8, pos: usize) void {
    const p = &m.progress;
    p.start = pos;
    p.matches = 0;
    if (p.mode == .lanes and data.len - pos >= count * min_span and m.dfa.prepare()) {
        p.end = m.lanes.split(data, pos);
        if (!p.wide or std.unicode.utf8ValidateSlice(data[pos..p.end])) {
            if (p.version != m.dfa.version) m.lanes.rebuild(m);
            m.lanes.run(data);
            p.block = .lanes;
            p.lane = 0;
            p.at = 0;
            return;
        }
    }
    p.block = .single;
    p.walked = m.dfa.walked;
    const nominal = @min(data.len, pos + 4 * max_span) - 1;
    p.end = std.mem.findScalarPos(u8, data, nominal, '\n').? + 1;
}

fn rebuild(l: *Lanes, m: *Regex.Matcher) void {
    const re = m.dfa.re;
    const used = @min(m.dfa.states.count, max_states);
    for (0..used) |i| {
        const row = l.table[i * width ..][0..width];
        for (row[0..128], re.classes[0..128]) |*entry, class| entry.* = target(m, i, class);
        @memset(row[128..], if (m.progress.wide) target(m, i, re.wideColumn()) else sink);
        if (m.progress.wide) @memset(row[0x80..0xc0], @intCast(i * width));
        row['\n'] = if (m.dfa.endsMatched(i)) hit else 0;
    }
    @memset(l.table[sink..][0..width], sink);
    @memset(l.table[matched..][0..width], matched);
    @memset(l.table[lost..][0..width], lost);
    l.table[matched + '\n'] = hit;
    l.table[lost + '\n'] = 0;
    @memcpy(l.table[hit..][0..width], l.table[0..width]);
    m.progress.version = m.dfa.version;
}

fn target(m: *const Regex.Matcher, row: usize, column: usize) u16 {
    const s = &m.dfa.states;
    const entry = s.table[(row << s.shift) + column];
    return switch (entry) {
        States.unknown => sink,
        States.matched => matched,
        States.dead => lost,
        States.restart => 0,
        else => {
            const i = s.index(entry & ~@as(u16, States.flag));
            return if (i < max_states) @intCast(i * width) else sink;
        },
    };
}

fn split(l: *Lanes, data: []const u8, pos: usize) usize {
    var cursor = pos;
    l.starts[0] = pos;
    for (l.starts[1..], 0..) |*start, i| {
        if (cursor < data.len) {
            const span = std.math.clamp((data.len - cursor) / (count - i), 1, max_span);
            cursor = std.mem.findScalarPos(u8, data, cursor + span - 1, '\n').? + 1;
        }
        start.* = cursor;
    }
    return cursor;
}

fn spanLen(l: *const Lanes, k: usize) usize {
    return l.starts[k + 1] - l.starts[k];
}

fn run(l: *Lanes, data: []const u8) void {
    var shortest: usize = std.math.maxInt(u16);
    for (0..count) |k| shortest = @min(shortest, l.spanLen(k));
    l.found = @splat(0);
    var state: [count]usize = @splat(0);
    const all: [count]usize = std.simd.iota(usize, count);
    l.runGroup(data, &state, all, 0, shortest);
    l.finishTails(data, state, shortest);
}

inline fn runGroup(l: *Lanes, data: []const u8, state: *[count]usize, lanes: anytype, start: usize, end: usize) void {
    var from: [lanes.len][*]const u8 = undefined;
    var active: [lanes.len]usize = undefined;
    inline for (lanes, 0..) |k, j| {
        from[j] = data.ptr + l.starts[k];
        active[j] = state[k];
    }
    for (start..end) |i| {
        var any: usize = 0;
        inline for (0..lanes.len) |j| {
            active[j] = l.table[active[j] + from[j][i]];
            any |= active[j];
        }
        if (any & hit != 0) {
            @branchHint(.unlikely);
            for (active, lanes) |s, k| if (s == hit) l.record(k, i);
        }
    }
    inline for (lanes, active) |k, s| state[k] = s;
}

noinline fn finishTails(l: *Lanes, data: []const u8, initial: [count]usize, shortest: usize) void {
    var state = initial;
    var scanned: [count]usize = @splat(shortest);
    if (l.starts[count] - l.starts[0] - shortest * count > min_span * count) {
        var order: [count]usize = undefined;
        var remaining: usize = 0;
        for (0..count) |k| {
            const len = l.spanLen(k);
            if (state[k] == sink or len < shortest + min_span or len > std.math.maxInt(u16)) continue;
            var at = remaining;
            while (at > 0 and l.spanLen(order[at - 1]) < len) : (at -= 1) order[at] = order[at - 1];
            order[at] = k;
            remaining += 1;
        }
        inline for (.{ 6, 4, 2 }) |n| {
            if (remaining >= n) {
                const end = l.spanLen(order[n - 1]);
                l.runGroup(data, &state, order[0..n].*, shortest, end);
                for (order[0..n]) |k| scanned[k] = end;
                break;
            }
        }
    }
    for (&state, 0..) |*s, k| {
        const len = l.spanLen(k);
        if (len > std.math.maxInt(u16) or s.* == sink) {
            l.sunk[k] = true;
            continue;
        }
        for (scanned[k]..len) |i| {
            s.* = l.table[s.* + data[l.starts[k] + i]];
            if (s.* == hit) l.record(k, i);
        }
        l.sunk[k] = s.* == sink;
    }
}

fn record(l: *Lanes, lane: usize, i: usize) void {
    l.ends[lane][l.found[lane]] = @intCast(i);
    l.found[lane] += 1;
}

test "each lane starts after the preceding long line" {
    const stride = 2 * max_span;
    var data: [count * stride]u8 = @splat('a');
    for (1..count + 1) |i| data[i * stride - 1] = '\n';
    var lanes: Lanes = undefined;
    try std.testing.expectEqual(data.len, lanes.split(&data, 0));
    for (lanes.starts, 0..) |start, i| try std.testing.expectEqual(i * stride, start);
}

test "lanes fall back when a line ending cannot fit in a match offset" {
    const stride = std.math.maxInt(u16) + 2;
    const data = try std.testing.allocator.alloc(u8, count * stride);
    defer std.testing.allocator.free(data);
    @memset(data, 'a');
    for (1..count + 1) |i| data[i * stride - 1] = '\n';
    var lanes: Lanes = undefined;
    @memset(&lanes.table, 0);
    lanes.table['\n'] = hit;
    try std.testing.expectEqual(data.len, lanes.split(data, 0));
    lanes.run(data);
    for (lanes.sunk) |sunk| try std.testing.expect(sunk);
}

test "shorter groups carry matches across the split and keep each lane's offsets" {
    var lanes: Lanes = undefined;
    @memset(&lanes.table, 0);
    lanes.table['x'] = width;
    lanes.table[width + '\n'] = hit;
    var data: [max_span * count]u8 = undefined;
    for (2..count) |remaining| {
        @memset(&data, '.');
        lanes.starts[0] = 0;
        for (0..count) |k| {
            const start = lanes.starts[k];
            const len = if (k < remaining) max_span / 2 + k * 100 else min_span;
            lanes.starts[k + 1] = start + len;
            if (k < remaining) @memcpy(data[start + min_span - 1 ..][0..2], "x\n");
            @memcpy(data[start + len - 2 ..][0..2], "x\n");
        }
        lanes.run(data[0..lanes.starts[count]]);
        for (0..count) |k| {
            try std.testing.expectEqual(@as(usize, if (k < remaining) 2 else 1), lanes.found[k]);
            if (k < remaining) try std.testing.expectEqual(min_span, lanes.ends[k][0]);
            try std.testing.expectEqual(lanes.spanLen(k) - 1, lanes.ends[k][lanes.found[k] - 1]);
        }
    }
}
