const Output = @This();
const std = @import("std");
const Io = std.Io;
const hay = @import("hay");
const match = hay.match;
const literal = hay.literal;
const Highlight = @import("Highlight.zig");

out: *Io.Writer,
color: bool,

pub fn format(output: *const Output, out: *Io.Writer, query: *const match.Query, path: []const u8, number: usize, text: []const u8, span: match.Regex.Match) !void {
    try writeLocation(out, .{ .path = path, .line = number }, span.start + 1, output.color);
    try writeLine(query, text, span, out, output.color);
}

fn highlightLine(text_line: []const u8, text: []const u8, out: *Io.Writer, at: usize, ignore_case: bool) !void {
    var highlight: Highlight = .{ .out = out, .line = text_line };
    try literal.visitMatches(text_line, text, at, ignore_case, &highlight);
    try highlight.finish();
}

pub fn writeLocation(out: *Io.Writer, loc: hay.Grep.Location, column: usize, color: bool) !void {
    const fields = .{ loc.path, loc.line, column };
    if (color) {
        const line_number = "\x1b[36m{d}" ++ Highlight.unmatched;
        const column_number = "\x1b[33m{d}" ++ Highlight.unmatched;
        try out.print("{s}:" ++ line_number ++ ":" ++ column_number ++ ":", fields);
    } else {
        try out.print("{s}:{d}:{d}:", fields);
    }
}

pub fn writeLine(q: *const match.Query, line: []const u8, span: match.Regex.Match, out: *std.Io.Writer, color: bool) !void {
    if (!color or span.start == span.end) {
        try out.writeAll(line);
    } else if (q.literal_text) |text| {
        try highlightLine(line, text, out, span.start, q.ignore_case);
    } else {
        var highlight: Highlight = .{ .out = out, .line = line };
        try highlight.add(span.start, span.end - span.start);
        try highlight.finish();
    }
    try out.writeByte('\n');
}

pub const Options = struct {
    color: bool = false,
    ignore_case: bool = false,
};

pub fn printLines(p: *literal.Plan, data: []const u8, text: []const u8, out: *Io.Writer, options: Options) !bool {
    if (text.len == 0) {
        try out.writeAll(data);
        return data.len != 0;
    }
    var it = p.lines(data, text, options.ignore_case);
    var begin: usize = 0;
    var end: usize = 0;
    while (it.next()) |_| {
        if (options.color) {
            try highlightLine(data[it.start..it.end], text, out, it.column, options.ignore_case);
        } else if (it.start != end) {
            if (begin != end) try out.writeAll(data[begin..end]);
            begin = it.start;
        }
        end = it.end;
    }
    if (!options.color and begin != end) try out.writeAll(data[begin..end]);
    return end != 0;
}

fn printMatches(lines: []const u8, text: []const u8, out: *Io.Writer, options: Options) !bool {
    var plan: literal.Plan = .{};
    return printLines(&plan, lines, text, out, options);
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

test "long periodic colored matches merge overlapping spans" {
    const lower: [1000][2]u8 = @splat("ab".*);
    const upper: [50][2]u8 = @splat("AB".*);
    const data = "x" ++ std.mem.asBytes(&lower) ++ "y\n";
    const text = std.mem.asBytes(&upper);
    var buffer: [data.len + 16]u8 = undefined;
    var out: Io.Writer = .fixed(&buffer);
    try std.testing.expect(try printMatches(data, text, &out, .{ .color = true, .ignore_case = true }));
    try std.testing.expectEqualStrings("x" ++ Highlight.matched ++ std.mem.asBytes(&lower) ++ Highlight.unmatched ++ "y\n", out.buffered());
}
