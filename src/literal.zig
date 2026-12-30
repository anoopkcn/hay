const std = @import("std");
const Highlight = @import("Highlight.zig");
const Io = std.Io;
const width = std.simd.suggestVectorLength(u8) orelse 16;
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
    if (other == null and !ignore_case and text.len == 1) return std.mem.findScalar(u8, bytes, text[0]);
    if (text.len > bytes.len) return null;
    const last = text.len - 1;
    var pos: usize = 0;
    while (pos + width <= bytes.len - last) : (pos += width) {
        const first_bytes: Block = bytes[pos..][0..width].*;
        const last_bytes: Block = bytes[pos + last ..][0..width].*;
        const starts = matchesByte(first_bytes, text[0], ignore_case);
        const ends = matchesByte(last_bytes, text[last], ignore_case);
        var candidates = starts & ends;
        if (other) |alt| candidates |= matchesByte(first_bytes, alt[0], ignore_case) & matchesByte(last_bytes, alt[last], ignore_case);
        if (!@reduce(.Or, candidates)) continue;
        var mask: @Int(.unsigned, width) = @bitCast(candidates);
        while (mask != 0) : (mask &= mask - 1) {
            const at = pos + @ctz(mask);
            if (other) |alt| {
                if (last < 2 or equalsEither(bytes[at..][0..text.len], text, alt, ignore_case)) return at;
            } else if (ignore_case) {
                if (last < 2 or std.ascii.eqlIgnoreCase(bytes[at..][1..last], text[1..last])) return at;
            } else if (std.mem.eql(u8, bytes[at..][0..text.len], text)) return at;
        }
    }
    if (other) |alt| {
        while (pos + last < bytes.len) : (pos += 1) {
            if (equalsEither(bytes[pos..][0..text.len], text, alt, ignore_case)) return pos;
        }
        return null;
    }
    if (ignore_case) return std.ascii.findIgnoreCasePosLinear(bytes, pos, text);
    return std.mem.findPosLinear(u8, bytes, pos, text);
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
