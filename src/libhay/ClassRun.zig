const ClassRun = @This();
const std = @import("std");
const literal = @import("literal.zig");
const Range = @import("RegexSyntax.zig").Range;
const Bytes = @Vector(64, u8);

const Kind = enum { digit, word };
pub const Atom = union(enum) {
    run: Kind,
    separator: u8,
    unknown,

    pub fn fromRange(r: Range) Atom {
        if (!r.last or r.negated) return .unknown;
        if (r.class) |c| return switch (c) {
            .digit => .{ .run = .digit },
            .word, .alnum, .alpha, .lower, .upper, .xdigit => .{ .run = .word },
            .space, .blank => .{ .separator = ' ' },
            else => .unknown,
        };
        if (r.low >= '0' and r.high <= '9') return .{ .run = .digit };
        if ((r.low >= 'a' and r.high <= 'z') or (r.low >= 'A' and r.high <= 'Z')) return .{ .run = .word };
        return .unknown;
    }
};

kind: Kind,
len: u8,
before: ?u8 = null,
after: ?u8 = null,
count: usize = 1,

fn score(r: ClassRun) u8 {
    var weight = r.len;
    if (r.kind == .digit) weight += 4;
    if (r.before != null) weight += 6;
    if (r.after != null) weight += 6;
    return weight;
}

pub const Builder = struct {
    best: ?ClassRun = null,
    previous: ?ClassRun = null,
    separator: ?u8 = null,

    fn consider(b: *Builder, r: ClassRun) void {
        if (b.best) |*best| {
            if (r.kind == best.kind and r.len == best.len and r.before == best.before and r.after == best.after) {
                best.count += r.count;
                return;
            }
            if (r.score() <= best.score()) return;
        }
        b.best = r;
    }

    pub fn extend(b: *Builder, atom: Atom, inner: ?ClassRun, min: u16, max: ?u16) void {
        const previous = b.previous;
        const before = b.separator;
        b.previous = null;
        b.separator = null;
        if (min == 0) return;
        if (inner) |r| b.consider(r);
        switch (atom) {
            .unknown => {},
            .separator => |sep| {
                b.separator = sep;
                if (previous) |prev| {
                    var r = prev;
                    r.after = sep;
                    b.consider(r);
                }
            },
            .run => |kind| {
                if (min < 3) return;
                const r: ClassRun = .{ .kind = kind, .len = @intCast(@min(min, 16)), .before = before };
                b.consider(r);
                if (min == max and min == r.len) b.previous = r;
            },
        }
    }
};

inline fn separators(bytes: Bytes, sep: u8) u64 {
    if (sep != ' ') return literal.mask64(bytes == @as(Bytes, @splat(sep)));
    const space = bytes == @as(Bytes, @splat(' '));
    const tab = bytes == @as(Bytes, @splat('\t'));
    const vertical = (bytes -% @as(Bytes, @splat(11))) < @as(Bytes, @splat(3));
    return literal.mask64(space | tab | vertical);
}

fn starts(r: ClassRun, bytes: Bytes) u64 {
    const digits = (bytes -% @as(Bytes, @splat('0'))) < @as(Bytes, @splat(10));
    const lower = bytes | @as(Bytes, @splat(32));
    const letters = (lower -% @as(Bytes, @splat('a'))) < @as(Bytes, @splat(26));
    const members = switch (r.kind) {
        .word => literal.mask64(digits | letters | (bytes == @as(Bytes, @splat('_')))),
        .digit => literal.mask64(digits),
    };
    const offset: u6 = @intFromBool(r.before != null);
    var hits = members >> offset;
    var n: u6 = 1;
    while (n < r.len) {
        const step: u6 = @intCast(@min(n, r.len - n));
        hits &= hits >> step;
        n += step;
    }
    const left = if (r.before) |sep| separators(bytes, sep) else ~@as(u64, 0);
    hits &= left;
    if (r.after) |sep| {
        const right = if (r.before == sep) left else separators(bytes, sep);
        hits &= right >> @intCast(r.len + offset);
    }
    return hits;
}

fn first(r: ClassRun, data: []const u8) ?usize {
    const span = r.len + @as(u8, @intFromBool(r.before != null)) + @as(u8, @intFromBool(r.after != null));
    var at: usize = 0;
    while (data.len - at >= 64) : (at += 65 - span) {
        const hits = r.starts(data[at..][0..64].*);
        if (hits != 0) return at + @ctz(hits);
    }
    if (data.len - at < span) return null;
    var tail: [64]u8 = @splat(0xff);
    @memcpy(tail[0 .. data.len - at], data[at..]);
    const hits = r.starts(tail);
    return if (hits == 0) null else at + @ctz(hits);
}

pub fn find(r: ClassRun, data: []const u8) ?usize {
    if (r.count == 1) return r.first(data);
    var at: usize = 0;
    while (r.first(data[at..])) |offset| {
        const start = at + offset;
        const end = std.mem.findScalarPos(u8, data, start, '\n') orelse data.len;
        var pos = start;
        for (1..r.count) |_| {
            pos += r.len;
            pos += r.first(data[pos..end]) orelse break;
        } else return start;
        if (end == data.len) return null;
        at = end + 1;
    }
    return null;
}
