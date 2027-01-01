const ClassRun = @This();
const std = @import("std");
const literal = @import("literal.zig");
const LiteralSet = @import("LiteralSet.zig");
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

const Separator = enum {
    none,
    space,
    byte,

    fn of(sep: ?u8) Separator {
        return if (sep) |c| if (c == ' ') .space else .byte else .none;
    }
};

const Shape = struct {
    kind: Kind,
    before: Separator,
    after: Separator,
};

const Tables = struct {
    const word = 0x0f;
    const space = 0x30;
    const groups = [_]struct { high: []const u8, low: []const [2]u8 }{
        .{ .high = &.{3}, .low = &.{.{ 0, 9 }} },
        .{ .high = &.{ 4, 6 }, .low = &.{.{ 1, 15 }} },
        .{ .high = &.{5}, .low = &.{ .{ 0, 10 }, .{ 15, 15 } } },
        .{ .high = &.{7}, .low = &.{.{ 0, 10 }} },
        .{ .high = &.{0}, .low = &.{ .{ 9, 9 }, .{ 11, 13 } } },
        .{ .high = &.{2}, .low = &.{.{ 0, 0 }} },
    };

    low: [16]u8 = @splat(0),
    high: [16]u8 = @splat(0),

    const classes: Tables = blk: {
        @setEvalBranchQuota(10_000);
        var t: Tables = .{};
        for (groups, 0..) |group, i| {
            for (group.high) |high| t.high[high] |= 1 << i;
            for (group.low) |range| for (range[0]..range[1] + 1) |low| {
                t.low[low] |= 1 << i;
            };
        }
        for (0..256) |c| {
            const found = t.low[c & 0x0f] & t.high[c >> 4];
            const is_word = std.ascii.isAlphanumeric(c) or c == '_';
            const is_space = std.ascii.isWhitespace(c) and c != '\n';
            std.debug.assert((found & word != 0) == is_word);
            std.debug.assert((found & space != 0) == is_space);
        }
        break :blk t;
    };

    inline fn lookup(bytes: Bytes) Bytes {
        const Block = @Vector(literal.width, u8);
        const source: [64]u8 = bytes;
        var found: [64]u8 = undefined;
        inline for (0..64 / literal.width) |i| {
            const v: Block = source[i * literal.width ..][0..literal.width].*;
            found[i * literal.width ..][0..literal.width].* =
                LiteralSet.shuffle16(classes.low, v & @as(Block, @splat(0x0f))) &
                LiteralSet.shuffle16(classes.high, v >> @splat(4));
        }
        return found;
    }

    inline fn mask(found: Bytes, bits: u8) u64 {
        return literal.mask64((found & @as(Bytes, @splat(bits))) != @as(Bytes, @splat(0)));
    }
};

inline fn within(bytes: Bytes, low: u8, count: u8) @Vector(64, bool) {
    return (bytes -% @as(Bytes, @splat(low))) < @as(Bytes, @splat(count));
}

inline fn equal(bytes: Bytes, c: u8) @Vector(64, bool) {
    return bytes == @as(Bytes, @splat(c));
}

inline fn starts(r: ClassRun, comptime shape: Shape, bytes: Bytes) u64 {
    const spaced = shape.before == .space or shape.after == .space;
    var members: u64 = undefined;
    var spaces: u64 = undefined;
    if (comptime shape.kind == .word and LiteralSet.shuffle != .none) {
        const found = Tables.lookup(bytes);
        members = Tables.mask(found, Tables.word);
        if (spaced) spaces = Tables.mask(found, Tables.space);
    } else {
        const digits = within(bytes, '0', 10);
        members = literal.mask64(switch (shape.kind) {
            .word => digits | within(bytes | @as(Bytes, @splat(32)), 'a', 26) | equal(bytes, '_'),
            .digit => digits,
        });
        if (spaced) spaces = literal.mask64(equal(bytes, ' ') | equal(bytes, '\t') | within(bytes, 11, 3));
    }
    const offset: u6 = @intFromBool(shape.before != .none);
    var hits = members >> offset;
    var n: u6 = 1;
    while (n < r.len) {
        const step: u6 = @intCast(@min(n, r.len - n));
        hits &= hits >> step;
        n += step;
    }
    switch (shape.before) {
        .none => {},
        .space => hits &= spaces,
        .byte => hits &= literal.mask64(equal(bytes, r.before.?)),
    }
    const end: u6 = @intCast(r.len + offset);
    switch (shape.after) {
        .none => {},
        .space => hits &= spaces >> end,
        .byte => hits &= literal.mask64(equal(bytes, r.after.?)) >> end,
    }
    return hits;
}

fn first(r: ClassRun, data: []const u8) ?usize {
    return switch (r.kind) {
        inline else => |kind| switch (Separator.of(r.before)) {
            inline else => |before| switch (Separator.of(r.after)) {
                inline else => |after| r.firstOf(.{ .kind = kind, .before = before, .after = after }, data),
            },
        },
    };
}

fn firstOf(r: ClassRun, comptime shape: Shape, data: []const u8) ?usize {
    const span = r.len + @as(u8, @intFromBool(shape.before != .none)) + @as(u8, @intFromBool(shape.after != .none));
    var at: usize = 0;
    while (data.len - at >= 64) : (at += 65 - span) {
        const hits = r.starts(shape, data[at..][0..64].*);
        if (hits != 0) return at + @ctz(hits);
    }
    if (data.len - at < span) return null;
    var tail: [64]u8 = @splat(0xff);
    @memcpy(tail[0 .. data.len - at], data[at..]);
    const hits = r.starts(shape, tail);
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

test "every shape of a class run finds the first place a plain scan finds" {
    var prng: std.Random.DefaultPrng = .init(0xc1a5);
    const rand = prng.random();
    const alphabet = "aZ_09 \t\x0b\n-:\xe9";
    var data: [300]u8 = undefined;
    for (0..4000) |_| {
        const r: ClassRun = .{
            .kind = rand.enumValue(Kind),
            .len = rand.intRangeAtMost(u8, 3, 16),
            .before = ([_]?u8{ null, ' ', ':' })[rand.uintLessThan(usize, 3)],
            .after = ([_]?u8{ null, ' ', '-' })[rand.uintLessThan(usize, 3)],
        };
        const bytes = data[0..rand.uintLessThan(usize, data.len)];
        for (bytes) |*b| b.* = if (rand.uintLessThan(u8, 8) != 0) "a7"[@intFromBool(r.kind == .digit)] else alphabet[rand.uintLessThan(usize, alphabet.len)];
        try std.testing.expectEqual(plainFirst(r, bytes), r.first(bytes));
    }
}

fn plainFirst(r: ClassRun, bytes: []const u8) ?usize {
    const offset = @intFromBool(r.before != null);
    const span = r.len + @as(usize, offset) + @intFromBool(r.after != null);
    if (bytes.len < span) return null;
    return for (0..bytes.len - span + 1) |i| {
        if (r.before) |sep| if (!separates(sep, bytes[i])) continue;
        if (r.after) |sep| if (!separates(sep, bytes[i + offset + r.len])) continue;
        const run = bytes[i + offset ..][0..r.len];
        if (for (run) |c| {
            if (!std.ascii.isDigit(c) and (r.kind == .digit or !(std.ascii.isAlphabetic(c) or c == '_'))) break false;
        } else true) break i;
    } else null;
}

fn separates(sep: u8, c: u8) bool {
    return if (sep == ' ') c != '\n' and std.ascii.isWhitespace(c) else c == sep;
}
