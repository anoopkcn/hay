const std = @import("std");
const Highlight = @import("Highlight.zig");
const Io = std.Io;
const width = std.simd.suggestVectorLength(u8) orelse 16;
const Block = @Vector(width, u8);

pub fn filter(gpa: std.mem.Allocator, io: Io, text: []const u8, out: *Io.Writer, comptime color: bool) !bool {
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
        if (try printMatches(input.items[0..end], text, out, color)) {
            printed = true;
            try out.flush();
        }
        input.replaceRangeAssumeCapacity(0, end, &.{});
    }
    if (input.items.len == 0) return printed;
    input.appendAssumeCapacity('\n');
    return try printMatches(input.items, text, out, color) or printed;
}

pub fn printMatches(lines: []const u8, text: []const u8, out: *Io.Writer, comptime color: bool) !bool {
    var rest = lines;
    while (find(rest, text)) |at| {
        const start = afterLastNewline(rest[0..at]);
        const end = std.mem.findScalarPos(u8, rest, at + text.len, '\n').? + 1;
        const line = rest[start..end];
        if (color) {
            var highlight: Highlight = .{ .out = out, .line = line };
            var pos = at - start;
            while (true) {
                try highlight.add(pos, text.len);
                pos += 1;
                pos += find(line[pos..], text) orelse break;
            }
            try highlight.finish();
        } else {
            try out.writeAll(line);
        }
        rest = rest[end..];
    }
    return rest.len != lines.len;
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

inline fn find(bytes: []const u8, text: []const u8) ?usize {
    if (text.len == 1) return std.mem.findScalar(u8, bytes, text[0]);
    if (text.len > bytes.len) return null;
    const last = text.len - 1;
    var pos: usize = 0;
    while (pos + width <= bytes.len - last) : (pos += width) {
        const first_bytes: Block = bytes[pos..][0..width].*;
        const last_bytes: Block = bytes[pos + last ..][0..width].*;
        const starts = first_bytes == @as(Block, @splat(text[0]));
        const ends = last_bytes == @as(Block, @splat(text[last]));
        const candidates = starts & ends;
        if (!@reduce(.Or, candidates)) continue;
        var mask: @Int(.unsigned, width) = @bitCast(candidates);
        while (mask != 0) : (mask &= mask - 1) {
            const at = pos + @ctz(mask);
            if (std.mem.eql(u8, bytes[at..][0..text.len], text)) return at;
        }
    }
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
        var output: Io.Writer = .fixed(&actual);
        const printed = try printMatches(&input, text, &output, false);
        try std.testing.expectEqual(reference.end != 0, printed);
        try std.testing.expectEqualSlices(u8, reference.buffered(), output.buffered());
    }
}
