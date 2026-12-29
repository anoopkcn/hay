const std = @import("std");
const Highlight = @import("Highlight.zig");
const Io = std.Io;
const width = std.simd.suggestVectorLength(u8) orelse 16;
const Block = @Vector(width, u8);

pub const Options = struct {
    color: bool = false,
    ignore_case: bool = false,
};

pub fn filter(gpa: std.mem.Allocator, io: Io, text: []const u8, out: *Io.Writer, options: Options) !bool {
    std.debug.assert(text.len > 0);
    const read_size = 64 * 1024;
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(gpa);
    var printed = false;
    while (true) {
        try input.ensureUnusedCapacity(gpa, read_size);
        const buffer = input.unusedCapacitySlice()[0..read_size];
        const n = Io.File.stdin().readStreaming(io, &.{buffer}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => |e| return e,
        };
        const carried = input.items.len;
        input.items.len += n;
        const complete = afterLastNewline(buffer[0..n]);
        if (complete == 0) continue;
        const end = carried + complete;
        if (try printMatches(input.items[0..end], text, out, options)) {
            printed = true;
            try out.flush();
        }
        input.replaceRangeAssumeCapacity(0, end, &.{});
    }
    if (input.items.len == 0) return printed;
    input.appendAssumeCapacity('\n');
    return try printMatches(input.items, text, out, options) or printed;
}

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

fn afterLastNewline(bytes: []const u8) usize {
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

inline fn find(bytes: []const u8, text: []const u8, comptime ignore_case: bool) ?usize {
    if (!ignore_case and text.len == 1) return std.mem.findScalar(u8, bytes, text[0]);
    if (text.len > bytes.len) return null;
    const last = text.len - 1;
    var pos: usize = 0;
    while (pos + width <= bytes.len - last) : (pos += width) {
        const first_bytes: Block = bytes[pos..][0..width].*;
        const last_bytes: Block = bytes[pos + last ..][0..width].*;
        const starts = matchesByte(first_bytes, text[0], ignore_case);
        const ends = matchesByte(last_bytes, text[last], ignore_case);
        const candidates = starts & ends;
        if (!@reduce(.Or, candidates)) continue;
        var mask: @Int(.unsigned, width) = @bitCast(candidates);
        while (mask != 0) : (mask &= mask - 1) {
            const at = pos + @ctz(mask);
            if (ignore_case) {
                if (last < 2 or std.ascii.eqlIgnoreCase(bytes[at..][1..last], text[1..last])) return at;
            } else if (std.mem.eql(u8, bytes[at..][0..text.len], text)) return at;
        }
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
