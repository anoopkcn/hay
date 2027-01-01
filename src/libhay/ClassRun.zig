const ClassRun = @This();
const std = @import("std");
const literal = @import("literal.zig");
const isWord = @import("ascii_class.zig").isWord;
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
count: u16 = 1,
chain: enum { none, bounded, open } = .none,

fn score(r: ClassRun) u8 {
    var weight = r.len;
    if (r.kind == .digit) weight += 4;
    if (r.before != null) weight += 6;
    if (r.after != null) weight += 6;
    return weight;
}

pub const Builder = struct {
    best: ?ClassRun = null,
    short: ?ClassRun = null,
    previous: ?ClassRun = null,
    separator: ?u8 = null,
    adjacent: bool = false,

    fn consider(b: *Builder, r: ClassRun) bool {
        const slot = if (r.len < 3) &b.short else &b.best;
        if (slot.*) |*best| {
            if (r.kind == best.kind and r.len == best.len and r.before == best.before and r.after == best.after) {
                best.count +|= r.count;
                best.chain = .none;
                return false;
            }
            if (r.score() <= best.score()) return false;
        }
        slot.* = r;
        return true;
    }

    pub fn extend(b: *Builder, atom: Atom, inner: [2]?ClassRun, min: u16, max: ?u16) void {
        const previous = b.previous;
        const before = b.separator;
        const adjacent = b.adjacent;
        b.previous = null;
        b.separator = null;
        b.adjacent = false;
        if (min == 0) return;
        for (inner) |option| if (option) |r| {
            _ = b.consider(r);
        };
        switch (atom) {
            .unknown => {},
            .separator => |sep| {
                b.separator = sep;
                if (previous) |prev| {
                    if (adjacent and sep == ' ') {
                        const best = &b.best.?;
                        best.count +|= 1;
                        best.chain = .bounded;
                        b.adjacent = true;
                        return;
                    }
                    var r = prev;
                    r.after = sep;
                    b.adjacent = b.consider(r) and r.kind == .word and r.before == ' ' and sep == ' ';
                }
            },
            .run => |kind| {
                const short = kind == .digit and min == 2 and max == 2 and before != null;
                if (min < 3 and !short) return;
                const r: ClassRun = .{ .kind = kind, .len = @intCast(@min(min, 16)), .before = before };
                if (min == max and min == r.len) b.previous = r;
                if (short) return;
                if (adjacent and kind == .word and min >= b.best.?.len) {
                    b.best.?.chain = .open;
                    if (min == max and min == b.best.?.len) {
                        b.adjacent = true;
                        return;
                    }
                }
                _ = b.consider(r);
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
    mode: enum { single, paired, chain } = .single,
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
            const is_word = isWord(c);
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
        .byte => {
            const delimiters = literal.mask64(equal(bytes, r.before.?));
            if (shape.mode == .paired) return hits & delimiters & (delimiters >> @intCast(r.len + 1));
            hits &= delimiters;
        },
    }
    const end: u6 = @intCast(r.len + offset);
    switch (shape.after) {
        .none => {},
        .space => {
            const next = hits;
            hits &= spaces >> end;
            if (shape.mode == .chain) hits &= ((if (r.count > 1) hits else next) >> end) | (spaces >> (end + 1));
        },
        .byte => hits &= literal.mask64(equal(bytes, r.after.?)) >> end,
    }
    return hits;
}

fn first(r: ClassRun, data: []const u8) ?usize {
    if (r.kind == .digit and r.before != null and r.before != ' ' and r.before == r.after)
        return r.firstOf(.{ .kind = .digit, .before = .byte, .after = .byte, .mode = .paired }, data);
    return switch (r.kind) {
        inline else => |kind| switch (Separator.of(r.before)) {
            inline else => |before| switch (Separator.of(r.after)) {
                inline else => |after| r.firstOf(.{ .kind = kind, .before = before, .after = after }, data),
            },
        },
    };
}

fn firstOf(r: ClassRun, comptime shape: Shape, data: []const u8) ?usize {
    const span = if (shape.mode == .chain)
        2 * r.len + 2 + @as(u8, @intFromBool(r.count > 1))
    else
        r.len + @as(u8, @intFromBool(shape.before != .none)) + @as(u8, @intFromBool(shape.after != .none));
    var at: usize = 0;
    var checked: usize = 0;
    while (data.len - at >= 64) : (at += 65 - span) {
        const hits = r.starts(shape, data[at..][0..64].*);
        if (hits == 0) continue;
        if (shape.mode != .chain) return at + @ctz(hits);
        if (r.checkChain(data, at, hits, &checked)) |pos| return pos;
    }
    if (data.len - at < span) return null;
    var tail: [64]u8 = @splat(0xff);
    @memcpy(tail[0 .. data.len - at], data[at..]);
    const hits = r.starts(shape, tail);
    if (shape.mode == .chain) return r.checkChain(data, at, hits, &checked);
    return if (hits == 0) null else at + @ctz(hits);
}

fn checkChain(r: ClassRun, data: []const u8, at: usize, candidates: u64, checked: *usize) ?usize {
    var hits = candidates;
    next: while (hits != 0) : (hits &= hits - 1) {
        const start = at + @ctz(hits);
        if (start < checked.*) continue;
        var pos = start + r.len + 1;
        for (1..@as(usize, r.count) + @intFromBool(r.chain == .open)) |i| {
            checked.* = pos;
            while (pos < data.len and separates(' ', data[pos])) pos += 1;
            if (data.len - pos < r.len) continue :next;
            for (data[pos..][0..r.len]) |c| {
                if (!isWord(c)) continue :next;
            }
            pos += r.len;
            if (i < r.count and (pos == data.len or !separates(' ', data[pos]))) continue :next;
        }
        return start;
    }
    return null;
}

pub fn find(r: ClassRun, data: []const u8) ?usize {
    if (r.chain != .none) return r.firstOf(.{ .kind = .word, .before = .space, .after = .space, .mode = .chain }, data);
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

test "paired delimiters select short digit runs at every offset" {
    var re: @import("Regex.zig") = .{};
    var data: [256]u8 = undefined;
    for ([_]struct { []const u8, []const u8 }{
        .{ "\\d{4}-\\d{2}-\\d{2}", "-01-" },
        .{ "\\d{2}:\\d{2}:\\d{2}", ":59:" },
    }) |case| {
        try re.compile(case[0], false);
        const run = re.filter.short_run.?;
        try std.testing.expectEqual(2, run.len);
        try std.testing.expectEqual(null, run.find("2026-X1-12 00:9x:00"));
        for (0..160) |i| {
            @memset(&data, '.');
            @memcpy(data[i..][0..4], case[1]);
            try std.testing.expectEqual(i, run.find(&data));
            try std.testing.expectEqual(i, run.find(data[0 .. i + 4]));
        }
    }
    for ([_][]const u8{ "-\\d-", "-\\d{2}", "\\d{2}-", "-\\d{2,3}-", "-\\d{2}-?" }) |pattern| {
        try re.compile(pattern, false);
        try std.testing.expectEqual(null, re.filter.class_run);
        try std.testing.expectEqual(null, re.filter.short_run);
    }
}

test "chained words allow long gaps and do not cross lines" {
    var re: @import("Regex.zig") = .{};
    try re.compile("\\w{5}\\s+\\w{5}\\s+\\w{5}\\s+\\w{5}\\s+\\w{5}", false);
    const run = re.filter.class_run.?;
    try std.testing.expectEqual(.open, run.chain);
    try std.testing.expectEqual(null, run.find(" first world other \n final words \n"));
    try std.testing.expectEqual(null, run.find(" first world ! other final "));
    const text = "\tHello" ++ @as([4097]u8, @splat(' ')) ++ "a_b42  other\twords";
    var data: [text.len + 160]u8 = undefined;
    for (0..160) |i| {
        @memset(&data, '.');
        @memcpy(data[i..][0..text.len], text);
        try std.testing.expectEqual(i, run.find(&data));
        try std.testing.expectEqual(i, run.find(data[0 .. i + text.len]));
    }
    for ([_][]const u8{ "\\s\\w{5}\\s.*\\s\\w{5}\\s", "(\\s\\w{5}\\s)X(\\s\\w{5}\\s)", "\\s\\w{5}\\sX?\\s\\w{5}\\s" }) |pattern| {
        try re.compile(pattern, false);
        const separate = re.filter.class_run.?;
        try std.testing.expectEqual(0, separate.find(" first X other "));
    }
}

test "only immediate word runs join a chain" {
    var re: @import("Regex.zig") = .{};
    for ([_]struct { []const u8, []const u8 }{
        .{ "(\\s\\w{3}\\s\\w{3})X(\\s\\w{3}\\s\\w{3})", " abc defX ghi jkl" },
        .{ "\\s\\w{3}\\s+(\\w{3}\\s+){2}end", " abc def ghi end" },
        .{ "\\s\\w{3}\\s+\\w{3,5}\\s+\\w{3}\\s", " abc defgh ijk " },
        .{ "\\s\\w{3}\\s+\\w{3}\\s+\\w{12}\\s", " abc def abcdefghijkl " },
        .{ "\\s\\w{3}\\s+\\w{3}\\s*\\w{3}\\s", " abc defghi " },
        .{ "\\s\\w{3}\\s+\\w{3}\\s+\\w{3}?\\s", " abc def ghi " },
        .{ "\\s\\w{3}\\s+\\w{3}(?:\\s+\\w{3})?\\s", " abc def " },
        .{ "\\s[a-z]{3}\\s+[A-Z]{3}\\s+\\w{3}", " abc DEF 0_1" },
    }) |case| {
        try re.compile(case[0], false);
        try std.testing.expect(re.find(case[1]) != null);
        try std.testing.expect(re.filter.class_run.?.find(case[1]) != null);
    }
}

test "a long failed chain skips its interior starts and resumes after the gap" {
    var re: @import("Regex.zig") = .{};
    const parts: [100][8]u8 = @splat("\\w{3}\\s+".*);
    const pattern = std.mem.asBytes(&parts);
    try re.compile(pattern[0 .. pattern.len - 3], false);
    const run = re.filter.class_run.?;
    try std.testing.expectEqual(98, run.count);
    const words: [100][4]u8 = @splat(" abc".*);
    const full = std.mem.asBytes(&words);
    const short = full[0 .. 97 * 4];
    const later = short.len + (1 << 21) + 1;
    const data = try std.testing.allocator.alloc(u8, later + full.len);
    defer std.testing.allocator.free(data);
    @memcpy(data[0..short.len], short);
    @memset(data[short.len .. later - 1], ' ');
    data[later - 1] = '\n';
    @memcpy(data[later..], full);
    var checked: usize = 0;
    try std.testing.expectEqual(null, run.checkChain(data, 0, 1, &checked));
    try std.testing.expectEqual(short.len, checked);
    try std.testing.expectEqual(null, run.find(data[0..later]));
    try std.testing.expectEqual(later, run.find(data));
}

test "overlapping chains agree with the first match across vector boundaries" {
    var re: @import("Regex.zig") = .{};
    var prng: std.Random.DefaultPrng = .init(0x51930);
    const rand = prng.random();
    var data: [400]u8 = undefined;
    for ([_][]const u8{
        "\\s\\w{3}\\s+\\w{3}",
        "\\s\\w{3}\\s+\\w{3}\\s+\\w{3}\\s",
        "\\s\\w{3}\\s+\\w{3}\\s+\\w{3}\\s+\\w{3}",
    }) |pattern| {
        try re.compile(pattern, false);
        const run = re.filter.class_run.?;
        for (0..256) |_| {
            @memset(&data, '.');
            var pos = rand.uintLessThan(usize, 64);
            while (pos + 8 <= data.len) {
                const gap = rand.intRangeAtMost(usize, 1, 4);
                const size = if (rand.boolean()) 3 else rand.intRangeAtMost(usize, 2, 4);
                @memset(data[pos..][0..gap], " \t\r\x0b\x0c."[rand.uintLessThan(usize, 6)]);
                pos += gap;
                @memcpy(data[pos..][0..size], "aB_9"[0..size]);
                pos += size;
            }
            const line = data[0..rand.uintLessThan(usize, data.len)];
            const expected = if (re.find(line)) |m| m.start else null;
            try std.testing.expectEqual(expected, run.find(line));
        }
    }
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
