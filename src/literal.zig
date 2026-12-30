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
    while (find(rest, text, options.ignore_case)) |at| {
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
        inline else => |fold| find(line, text, fold),
    };
}

pub const Choices = struct {
    pub const max_count = 8;
    pub const max_len = 16;

    texts: [max_count][max_len]u8 = undefined,
    count: usize = 0,
    len: usize,
    first_bytes: Bytes = .{},
    last_bytes: Bytes = .{},

    const Bytes = struct {
        values: [max_count]u8 = undefined,
        count: usize = 0,

        fn add(b: *Bytes, byte: u8) void {
            if (std.mem.findScalar(u8, b.values[0..b.count], byte) != null) return;
            @memset(b.values[b.count..], byte);
            b.count += 1;
        }
    };

    pub fn add(c: *Choices, text: []const u8, ignore_case: bool) void {
        const copy = &c.texts[c.count];
        for (copy[0..c.len], text) |*to, from| to.* = if (ignore_case) std.ascii.toLower(from) else from;
        for (c.texts[0..c.count]) |*other| if (std.mem.eql(u8, other[0..c.len], copy[0..c.len])) return;
        c.count += 1;
        c.first_bytes.add(copy[0]);
        c.last_bytes.add(copy[c.len - 1]);
    }

    pub fn comparisons(c: *const Choices) usize {
        return c.first_bytes.count + c.last_bytes.count;
    }

    pub fn find(c: *const Choices, bytes: []const u8, ignore_case: bool) ?usize {
        const text = c.texts[0][0..c.len];
        if (c.count == 1) return first(bytes, text, ignore_case);
        const others = c.texts[1..if (c.differOnlyAtEnd()) 1 else c.count];
        inline for (.{ 1, 2, 4, 8 }) |firsts| if (c.first_bytes.count <= firsts) {
            inline for (.{ 1, 2, 4, 8 }) |lasts| if (c.last_bytes.count <= lasts) {
                const needle: Needle(firsts, lasts) = .{
                    .text = text,
                    .others = others,
                    .first_bytes = c.first_bytes.values[0..firsts].*,
                    .last_bytes = c.last_bytes.values[0..lasts].*,
                };
                return switch (ignore_case) {
                    inline else => |fold| search(bytes, needle, fold),
                };
            };
        };
        unreachable;
    }

    fn differOnlyAtEnd(c: *const Choices) bool {
        if (c.len == 1) return true;
        for (c.texts[1..c.count]) |*other| {
            if (!std.mem.eql(u8, other[0 .. c.len - 1], c.texts[0][0 .. c.len - 1])) return false;
        }
        return true;
    }
};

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

fn Needle(comptime firsts: usize, comptime lasts: usize) type {
    return struct {
        text: []const u8,
        others: []const [Choices.max_len]u8 = &.{},
        first_bytes: [firsts]u8,
        last_bytes: [lasts]u8,
    };
}

inline fn matchesByte(block: Block, byte: u8, comptime ignore_case: bool) @Vector(width, bool) {
    const mask: u8 = if (ignore_case and std.ascii.isAlphabetic(byte)) 0x20 else 0;
    return (block | @as(Block, @splat(mask))) == @as(Block, @splat(byte | mask));
}

inline fn matchesAny(at: [*]const u8, bytes: anytype, comptime ignore_case: bool) @Vector(width, bool) {
    const block: Block = at[0..width].*;
    var hits: @Vector(width, bool) = @splat(false);
    inline for (bytes) |byte| hits |= matchesByte(block, byte, ignore_case);
    return hits;
}

inline fn equal(a: []const u8, b: []const u8, comptime ignore_case: bool) bool {
    return if (ignore_case) std.ascii.eqlIgnoreCase(a, b) else std.mem.eql(u8, a, b);
}

inline fn find(bytes: []const u8, text: []const u8, comptime ignore_case: bool) ?usize {
    if (!ignore_case and text.len == 1) return std.mem.findScalar(u8, bytes, text[0]);
    return search(bytes, Needle(1, 1){
        .text = text,
        .first_bytes = .{text[0]},
        .last_bytes = .{text[text.len - 1]},
    }, ignore_case);
}

inline fn candidates(at: [*]const u8, needle: anytype, comptime ignore_case: bool) @Vector(width, bool) {
    return matchesAny(at, needle.first_bytes, ignore_case) &
        matchesAny(at + needle.text.len - 1, needle.last_bytes, ignore_case);
}

fn search(bytes: []const u8, needle: anytype, comptime ignore_case: bool) ?usize {
    const text = needle.text;
    if (text.len > bytes.len) return null;
    const starts = bytes.len - text.len + 1;
    var pos: usize = 0;
    while (pos + 4 * width <= starts) : (pos += 4 * width) {
        const at = bytes.ptr + pos;
        const a = candidates(at, needle, ignore_case);
        const b = candidates(at + width, needle, ignore_case);
        const c = candidates(at + 2 * width, needle, ignore_case);
        const d = candidates(at + 3 * width, needle, ignore_case);
        if (!@reduce(.Or, (a | b) | (c | d))) continue;
        const join = std.simd.join;
        if (verify(bytes, pos, join(join(a, b), join(c, d)), needle, ignore_case)) |found| return found;
    }
    while (pos + width <= starts) : (pos += width) {
        const hits = candidates(bytes.ptr + pos, needle, ignore_case);
        if (!@reduce(.Or, hits)) continue;
        if (verify(bytes, pos, hits, needle, ignore_case)) |at| return at;
    }
    if (pos == starts) return null;
    if (starts >= width) {
        pos = starts - width;
        const hits = candidates(bytes.ptr + pos, needle, ignore_case);
        if (!@reduce(.Or, hits)) return null;
        return verify(bytes, pos, hits, needle, ignore_case);
    }
    while (pos < starts) : (pos += 1) {
        const last = bytes[pos + text.len - 1];
        for (needle.last_bytes) |byte| {
            if (equal(&.{last}, &.{byte}, ignore_case)) break;
        } else continue;
        for (needle.first_bytes) |byte| {
            if (equal(&.{bytes[pos]}, &.{byte}, ignore_case)) break;
        } else continue;
        if (confirms(bytes[pos..], needle, ignore_case)) return pos;
    }
    return null;
}

inline fn verify(bytes: []const u8, pos: usize, hits: anytype, needle: anytype, comptime ignore_case: bool) ?usize {
    var mask: @Int(.unsigned, @typeInfo(@TypeOf(hits)).vector.len) = @bitCast(hits);
    while (mask != 0) : (mask &= mask - 1) {
        const at = pos + @ctz(mask);
        if (confirms(bytes[at..], needle, ignore_case)) return at;
    }
    return null;
}

inline fn confirms(bytes: []const u8, needle: anytype, comptime ignore_case: bool) bool {
    const text = needle.text;
    if (needle.others.len == 0) {
        return text.len < 3 or equal(bytes[1 .. text.len - 1], text[1 .. text.len - 1], ignore_case);
    }
    if (equal(bytes[0..text.len], text, ignore_case)) return true;
    for (needle.others) |*other| if (equal(bytes[0..text.len], other[0..text.len], ignore_case)) return true;
    return false;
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

test "searching for several texts agrees with checking every position" {
    var prng: std.Random.DefaultPrng = .init(7);
    const random = prng.random();
    var data: [width * 9 + 7]u8 = undefined;
    for (0..12000) |iteration| {
        const alphabet = if (iteration % 3 == 0) "abAB." else "abcdefghijABCDEFGHIJ.";
        for (&data) |*byte| byte.* = alphabet[random.uintLessThan(usize, alphabet.len)];
        const bytes = data[0..random.uintAtMost(usize, data.len)];
        const count = 1 + iteration % Choices.max_count;
        const len = 1 + random.uintLessThan(usize, 5);
        for ([_]bool{ false, true }) |ignore_case| {
            var texts: [Choices.max_count][5]u8 = undefined;
            var choices: Choices = .{ .len = len };
            for (texts[0..count], 0..) |*text, i| {
                for (text) |*byte| byte.* = alphabet[random.uintLessThan(usize, alphabet.len - 1)];
                if (iteration % 2 == 0 and i != 0) @memcpy(text[0 .. len - 1], texts[0][0 .. len - 1]);
                choices.add(text[0..len], ignore_case);
            }
            const expected = for (0..bytes.len -| (len - 1)) |pos| {
                const here = bytes[pos..][0..len];
                for (texts[0..count]) |*text| {
                    if (if (ignore_case) std.ascii.eqlIgnoreCase(here, text[0..len]) else std.mem.eql(u8, here, text[0..len])) break;
                } else continue;
                break pos;
            } else null;
            try std.testing.expectEqual(expected, choices.find(bytes, ignore_case));
        }
    }
}

test "several texts are found at every vector offset" {
    var choices: Choices = .{ .len = 5 };
    for ([_][]const u8{ "error", "debug", "trace" }) |text| choices.add(text, true);
    var data: [width * 6 + 5]u8 = undefined;
    for (0..data.len - 4) |start| {
        @memset(&data, '.');
        @memcpy(data[start..][0..5], "DeBuG");
        try std.testing.expectEqual(start, choices.find(&data, true));
        try std.testing.expectEqual(null, choices.find(&data, false));
        data[start + 2] = 'x';
        try std.testing.expectEqual(null, choices.find(&data, true));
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
