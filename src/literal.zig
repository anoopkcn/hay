const std = @import("std");
const Highlight = @import("Highlight.zig");
const Io = std.Io;
pub const width = std.simd.suggestVectorLength(u8) orelse 16;
const Block = @Vector(width, u8);

pub const Options = struct {
    color: bool = false,
    ignore_case: bool = false,
};

pub fn printMatches(lines: []const u8, text: []const u8, out: *Io.Writer, options: Options) !bool {
    return switch (options.ignore_case) {
        inline else => |ignore_case| switch (options.color) {
            inline else => |color| printLines(lines, text, out, .{ .color = color, .ignore_case = ignore_case }),
        },
    };
}

fn printLines(lines: []const u8, text: []const u8, out: *Io.Writer, comptime options: Options) !bool {
    var rest = lines;
    while (find(rest, text, options.ignore_case, null)) |at| {
        const start = afterLastNewline(rest[0..at]);
        const end = std.mem.findScalarPos(u8, rest, at + text.len, '\n').? + 1;
        const line = rest[start..end];
        if (options.color) {
            try highlightLine(line, text, out, at - start, options.ignore_case);
        } else {
            try out.writeAll(line);
        }
        rest = rest[end..];
    }
    return rest.len != lines.len;
}

pub fn first(line: []const u8, text: []const u8, ignore_case: bool) ?usize {
    return switch (ignore_case) {
        inline else => |fold| find(line, text, fold, null),
    };
}

pub fn firstEither(line: []const u8, text: []const u8, other: []const u8, ignore_case: bool) ?usize {
    std.debug.assert(text.len == other.len);
    return switch (ignore_case) {
        inline else => |fold| find(line, text, fold, other),
    };
}

pub fn highlightLine(line: []const u8, text: []const u8, out: *Io.Writer, at: usize, ignore_case: bool) !void {
    var highlight: Highlight = .{ .out = out, .line = line };
    var pos = at;
    while (true) {
        try highlight.add(pos, text.len);
        pos += 1;
        pos += first(line[pos..], text, ignore_case) orelse break;
    }
    try highlight.finish();
}

pub fn afterLastNewline(bytes: []const u8) usize {
    var end = bytes.len;
    while (end >= width) {
        end -= width;
        const block: Block = bytes[end..][0..width].*;
        const newlines = block == @as(Block, @splat('\n'));
        if (std.simd.lastTrue(newlines)) |i| return end + i + 1;
    }
    return if (std.mem.findScalarLast(u8, bytes[0..end], '\n')) |i| i + 1 else 0;
}

inline fn matchesByte(block: Block, byte: u8, comptime ignore_case: bool) @Vector(width, bool) {
    const mask: u8 = if (ignore_case and std.ascii.isAlphabetic(byte)) 0x20 else 0;
    return (block | @as(Block, @splat(mask))) == @as(Block, @splat(byte | mask));
}

inline fn equalsEither(candidate: []const u8, a: []const u8, b: []const u8, comptime fold: bool) bool {
    if (fold) return std.ascii.eqlIgnoreCase(candidate, a) or std.ascii.eqlIgnoreCase(candidate, b);
    return std.mem.eql(u8, candidate, a) or std.mem.eql(u8, candidate, b);
}

inline fn find(bytes: []const u8, text: []const u8, comptime ignore_case: bool, other: ?[]const u8) ?usize {
    const alt = other orelse {
        if (!ignore_case and text.len == 1) return std.mem.findScalar(u8, bytes, text[0]);
        return search(bytes, text, text, ignore_case, .one);
    };
    const last = text.len - 1;
    if (last != 0 and std.mem.eql(u8, text[0..last], alt[0..last])) return search(bytes, text, alt, ignore_case, .last_differs);
    return search(bytes, text, alt, ignore_case, .either);
}

const Alternatives = enum { one, last_differs, either };

inline fn candidates(
    at: [*]const u8,
    text: []const u8,
    alt: []const u8,
    comptime ignore_case: bool,
    comptime kind: Alternatives,
) @Vector(width, bool) {
    const last = text.len - 1;
    const first_bytes: Block = at[0..width].*;
    const last_bytes: Block = at[last..][0..width].*;
    const starts = matchesByte(first_bytes, text[0], ignore_case);
    const ends = matchesByte(last_bytes, text[last], ignore_case);
    return switch (kind) {
        .one => starts & ends,
        .last_differs => starts & (ends | matchesByte(last_bytes, alt[last], ignore_case)),
        .either => (starts & ends) |
            (matchesByte(first_bytes, alt[0], ignore_case) & matchesByte(last_bytes, alt[last], ignore_case)),
    };
}

fn search(
    bytes: []const u8,
    text: []const u8,
    alt: []const u8,
    comptime ignore_case: bool,
    comptime kind: Alternatives,
) ?usize {
    if (text.len > bytes.len) return null;
    const last = text.len - 1;
    const starts = bytes.len - last;
    var pos: usize = 0;
    while (pos + 4 * width <= starts) : (pos += 4 * width) {
        const at = bytes.ptr + pos;
        const a = candidates(at, text, alt, ignore_case, kind);
        const b = candidates(at + width, text, alt, ignore_case, kind);
        const c = candidates(at + 2 * width, text, alt, ignore_case, kind);
        const d = candidates(at + 3 * width, text, alt, ignore_case, kind);
        if (!@reduce(.Or, (a | b) | (c | d))) continue;
        const join = std.simd.join;
        if (verify(bytes, pos, join(join(a, b), join(c, d)), text, alt, ignore_case, kind)) |found| return found;
    }
    while (pos + width <= starts) : (pos += width) {
        const hits = candidates(bytes.ptr + pos, text, alt, ignore_case, kind);
        if (!@reduce(.Or, hits)) continue;
        if (verify(bytes, pos, hits, text, alt, ignore_case, kind)) |at| return at;
    }
    if (pos == starts) return null;
    if (starts >= width) {
        pos = starts - width;
        const hits = candidates(bytes.ptr + pos, text, alt, ignore_case, kind);
        if (!@reduce(.Or, hits)) return null;
        return verify(bytes, pos, hits, text, alt, ignore_case, kind);
    }
    while (pos < starts) : (pos += 1) {
        if (equalsEither(bytes[pos..][0..text.len], text, alt, ignore_case)) return pos;
    }
    return null;
}

inline fn verify(
    bytes: []const u8,
    pos: usize,
    hits: anytype,
    text: []const u8,
    alt: []const u8,
    comptime ignore_case: bool,
    comptime kind: Alternatives,
) ?usize {
    const last = text.len - 1;
    var mask: @Int(.unsigned, @typeInfo(@TypeOf(hits)).vector.len) = @bitCast(hits);
    while (mask != 0) : (mask &= mask - 1) {
        const at = pos + @ctz(mask);
        if (last < 2) return at;
        const inner = bytes[at + 1 ..][0 .. last - 1];
        if (kind == .either) {
            if (equalsEither(bytes[at..][0..text.len], text, alt, ignore_case)) return at;
        } else if (ignore_case) {
            if (std.ascii.eqlIgnoreCase(inner, text[1..last])) return at;
        } else if (std.mem.eql(u8, inner, text[1..last])) return at;
    }
    return null;
}

pub fn skipUntil(bytes: []const u8, stops: [3]u8, stop_non_ascii: bool) usize {
    const high_bit: Block = @splat(if (stop_non_ascii) 0x80 else 0);
    var pos: usize = 0;
    while (pos + width <= bytes.len) : (pos += width) {
        const block: Block = bytes[pos..][0..width].*;
        var hits = (block & high_bit) != @as(Block, @splat(0));
        inline for (stops) |stop| hits |= block == @as(Block, @splat(stop));
        if (std.simd.firstTrue(hits)) |i| return pos + i;
    }
    return pos;
}

test "searching blocks agrees with searching each line separately" {
    var prng: std.Random.DefaultPrng = .init(42);
    const rand = prng.random();
    var input: [4096]u8 = undefined;
    var expected: [input.len]u8 = undefined;
    var actual: [input.len]u8 = undefined;
    for (0..100) |iteration| {
        for (&input) |*byte| byte.* = if (rand.uintLessThan(u8, 32) == 0) '\n' else rand.intRangeAtMost(u8, 'a', 'c');
        input[input.len - 1] = '\n';
        var pattern: [40]u8 = undefined;
        const text = pattern[0 .. 1 + iteration % pattern.len];
        for (text) |*byte| byte.* = rand.intRangeAtMost(u8, 'a', 'c');
        if (iteration < pattern.len) {
            const at = rand.uintLessThan(usize, input.len - text.len);
            @memcpy(input[at..][0..text.len], text);
        }

        var reference: Io.Writer = .fixed(&expected);
        var lines = std.mem.splitScalar(u8, &input, '\n');
        while (lines.next()) |line| {
            if (std.mem.findPosLinear(u8, line, 0, text) == null) continue;
            try reference.writeAll(line);
            try reference.writeByte('\n');
        }
        var uppercase: [pattern.len]u8 = undefined;
        for ([_]bool{ false, true }) |ignore_case| {
            const query = if (ignore_case) std.ascii.upperString(&uppercase, text) else text;
            var output: Io.Writer = .fixed(&actual);
            const printed = try printMatches(&input, query, &output, .{ .ignore_case = ignore_case });
            try std.testing.expectEqual(reference.end != 0, printed);
            try std.testing.expectEqualSlices(u8, reference.buffered(), output.buffered());
        }
    }
}

test "ignoring case only folds ASCII letters" {
    for (0..256) |i| {
        const byte: u8 = @intCast(i);
        const other = byte ^ 0x20;
        const block: Block = @splat(other);
        try std.testing.expectEqual(std.ascii.isAlphabetic(byte), @reduce(.And, matchesByte(block, byte, true)));
    }
}

test "searching for two alternatives finds the earlier one at every vector offset" {
    var data: [width * 3 + 5]u8 = undefined;
    for (0..data.len - 4) |start| {
        @memset(&data, '.');
        @memcpy(data[start..][0..5], "DeBuG");
        try std.testing.expectEqual(start, firstEither(&data, "ERROR", "debug", true).?);
        try std.testing.expect(firstEither(&data, "ERROR", "debug", false) == null);
        if (start >= 5) {
            @memcpy(data[start - 5 ..][0..5], "ERROR");
            try std.testing.expectEqual(start - 5, firstEither(&data, "ERROR", "debug", true).?);
        }
        data[start + 2] = 'x';
        try std.testing.expect(firstEither(data[start..], "DEBUG", "DeBuG", true) == null);
    }
}

test "searching for alternatives agrees with checking every position" {
    var prng: std.Random.DefaultPrng = .init(7);
    const random = prng.random();
    var data: [width * 9 + 7]u8 = undefined;
    for (0..4000) |iteration| {
        for (&data) |*byte| byte.* = "abAB."[random.uintLessThan(usize, 5)];
        const bytes = data[0..random.uintAtMost(usize, data.len)];
        var texts: [2][5]u8 = undefined;
        const len = 1 + iteration % texts[0].len;
        for (&texts) |*text| {
            for (text) |*byte| byte.* = "abAB"[random.uintLessThan(usize, 4)];
        }
        if (iteration % 2 == 0) @memcpy(texts[1][0 .. len - 1], texts[0][0 .. len - 1]);
        const text = texts[0][0..len];
        const alt = texts[1][0..len];
        inline for (.{ false, true }) |ignore_case| {
            var one: ?usize = null;
            var either: ?usize = null;
            var pos = bytes.len;
            while (pos > 0) {
                pos -= 1;
                if (pos + len > bytes.len) continue;
                if (equalsEither(bytes[pos..][0..len], text, text, ignore_case)) one = pos;
                if (equalsEither(bytes[pos..][0..len], text, alt, ignore_case)) either = pos;
            }
            try std.testing.expectEqual(one, first(bytes, text, ignore_case));
            try std.testing.expectEqual(either, firstEither(bytes, text, alt, ignore_case));
        }
    }
}

test "skipping stops at the first wanted or non-ASCII byte" {
    var data: [width * 3 + 5]u8 = @splat('.');
    for (0..data.len) |at| {
        for ("xyz\xc3") |stop| {
            data[at] = stop;
            defer data[at] = '.';
            const pos = skipUntil(&data, "xyz".*, true);
            try std.testing.expectEqual(@min(at, width * 3), pos);
        }
        data[at] = 0xc3;
        try std.testing.expectEqual(width * 3, skipUntil(&data, "xyz".*, false));
        data[at] = '.';
    }
}
