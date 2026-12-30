const Regex = @This();
const std = @import("std");
const literal = @import("literal.zig");
pub const Filter = @import("RegexFilter.zig");

const max_len = @import("Prompt.zig").max_len;
const max_nodes = 3 * max_len + 2;
const max_depth = 64;

pub const Error = error{
    PatternTooLong,
    TooDeep,
    InvalidPattern,
    InvalidGroup,
    InvalidClass,
    InvalidRange,
    InvalidEscape,
    InvalidRepeat,
    UnsupportedRepeat,
};

pub fn errorMessage(err: Error) []const u8 {
    return switch (err) {
        error.PatternTooLong => std.fmt.comptimePrint("A regex can contain at most {d} bytes.", .{max_len}),
        error.TooDeep => std.fmt.comptimePrint("Regex groups can nest up to {d} levels.", .{max_depth}),
        error.InvalidPattern => "Expected a UTF-8 regex.",
        error.InvalidGroup => "Unmatched parenthesis in regex.",
        error.InvalidClass => "Empty or unclosed regex character class.",
        error.InvalidRange => "Invalid range in regex character class.",
        error.InvalidEscape => "Invalid or incomplete regex escape.",
        error.InvalidRepeat => "Unexpected repetition operator in regex.",
        error.UnsupportedRepeat => "Counted repeats are unsupported. Escape literal braces.",
    };
}

pub const Match = struct { start: usize, end: usize };

const Op = enum { char, any, class, negated_class, beginning, end, boundary, nonboundary, split, jump, accept };
const Node = struct {
    op: Op,
    next: u16 = undefined,
    arg: u21 = 0,

    fn consumes(node: Node, re: *const Regex, c: u21, other: u21) bool {
        return switch (node.op) {
            .char => c == node.arg or other == node.arg,
            .any => true,
            .class, .negated_class => re.inClass(node.arg, c, other) != (node.op == .negated_class),
            else => unreachable,
        };
    }
};
const Range = struct {
    low: u21,
    high: u21,
    shortcut: u8 = 0,
    last: bool = true,

    fn contains(r: Range, c: u21) bool {
        if (r.shortcut == 0) return c >= r.low and c <= r.high;
        const matches = switch (std.ascii.toLower(r.shortcut)) {
            'd' => c >= '0' and c <= '9',
            'w' => c < 128 and isWord(@intCast(c)),
            's' => c < 128 and std.ascii.isWhitespace(@intCast(c)),
            else => unreachable,
        };
        return matches != std.ascii.isUpper(r.shortcut);
    }
};

nodes: [max_nodes]Node = undefined,
ranges: [max_len]Range = undefined,
len: u16 = 0,
range_count: u16 = 0,
start: u16 = undefined,
fold: bool = false,
prefix: [max_len]u8 = undefined,
prefix_len: u16 = 0,
anchored: bool = false,
ascii_only: bool = true,
fixed: enum { no, substring, suffix } = .no,
filter: Filter = .{},
canceled: ?*const std.atomic.Value(bool) = null,

pub fn compile(re: *Regex, pattern: []const u8, ignore_case: bool) Error!void {
    if (pattern.len > max_len) return error.PatternTooLong;
    if (!std.unicode.utf8ValidateSlice(pattern)) return error.InvalidPattern;
    re.* = .{ .fold = ignore_case };
    var parser: Parser = .{ .re = re, .rest = pattern };
    const expr = try parser.expression(0);
    if (parser.rest.len != 0) return error.InvalidGroup;
    re.start = expr.start;
    re.filter = expr.filter;
    re.nodes[expr.exit].next = parser.emit(.accept, 0);

    var node = re.nodes[re.start];
    re.anchored = node.op == .beginning;
    if (re.anchored) node = re.nodes[node.next];
    while (node.op == .char and node.arg < 128) {
        re.prefix[re.prefix_len] = @intCast(node.arg);
        re.prefix_len += 1;
        node = re.nodes[node.next];
    }
    re.fixed = switch (node.op) {
        .accept => .substring,
        .end => if (re.nodes[node.next].op == .accept) .suffix else .no,
        else => .no,
    };
}

const Parser = struct {
    re: *Regex,
    rest: []const u8,

    const Fragment = struct { start: u16, exit: u16, filter: Filter = .{} };

    fn emit(p: *Parser, op: Op, arg: u21) u16 {
        const id = p.re.len;
        p.re.nodes[id] = .{ .op = op, .arg = arg };
        p.re.len += 1;
        return id;
    }

    fn single(p: *Parser, op: Op, arg: u21) Fragment {
        const id = p.emit(op, arg);
        return .{ .start = id, .exit = id };
    }

    fn take(p: *Parser, c: u8) bool {
        if (p.rest.len == 0 or p.rest[0] != c) return false;
        p.rest = p.rest[1..];
        return true;
    }

    fn expression(p: *Parser, depth: usize) Error!Fragment {
        if (depth > max_depth) return error.TooDeep;
        var left = try p.sequence(depth);
        while (p.take('|')) {
            const right = try p.sequence(depth);
            const join = p.emit(.jump, 0);
            p.re.nodes[left.exit].next = join;
            p.re.nodes[right.exit].next = join;
            const split = p.emit(.split, left.start);
            p.re.nodes[split].next = right.start;
            const filter = Filter.alternation(&left.filter, &right.filter);
            left = .{ .start = split, .exit = join, .filter = filter };
        }
        return left;
    }

    fn sequence(p: *Parser, depth: usize) Error!Fragment {
        var result: ?Fragment = null;
        var filter: Filter = .{};
        var probe: Filter.Probe = .{};
        while (p.rest.len != 0 and p.rest[0] != '|' and p.rest[0] != ')') {
            const grouped = p.rest[0] == '(';
            var part = try p.atom(depth);
            const repeat = if (p.rest.len == 0) 0 else p.rest[0];
            const optional = repeat == '*' or repeat == '?';
            const contiguous = !optional and part.start == part.exit and p.extendProbe(&probe, part.start);
            if (!contiguous or repeat == '+' or probe.other != null) {
                filter.add(probe);
                probe = .{};
                if (!optional) for (part.filter.probes[0..part.filter.count]) |inner| filter.add(inner);
            }
            if (optional or repeat == '+') {
                if (!grouped) switch (p.re.nodes[part.start].op) {
                    .beginning, .end, .boundary, .nonboundary => return error.InvalidRepeat,
                    else => {},
                };
                p.rest = p.rest[1..];
                if (repeat != '?') {
                    const loop = p.emit(.split, part.start);
                    p.re.nodes[part.exit].next = loop;
                    part.exit = loop;
                }
                if (repeat != '+') {
                    const skip = p.emit(.split, part.start);
                    const join = p.emit(.jump, 0);
                    p.re.nodes[skip].next = join;
                    p.re.nodes[part.exit].next = join;
                    part = .{ .start = skip, .exit = join };
                }
            }
            if (result) |*prev| {
                p.re.nodes[prev.exit].next = part.start;
                prev.exit = part.exit;
            } else result = part;
        }
        filter.add(probe);
        var seq = result orelse p.single(.jump, 0);
        seq.filter = filter;
        return seq;
    }

    fn extendProbe(p: *Parser, probe: *Filter.Probe, id: u16) bool {
        const node = p.re.nodes[id];
        if (node.op == .char and node.arg < 128 and node.arg != '\n') {
            probe.append(@intCast(node.arg));
            return true;
        }
        if (node.op != .class or probe.len == 0 or probe.len == probe.bytes.len) return false;
        const first = p.re.ranges[node.arg];
        if (first.shortcut != 0 or first.high >= 128 or first.high - first.low > 1) return false;
        var last = first.high;
        if (!first.last) {
            const second = p.re.ranges[node.arg + 1];
            if (first.low != first.high or !second.last or second.shortcut != 0 or
                second.high >= 128 or second.low != second.high) return false;
            last = second.high;
        }
        if (first.low == '\n' or last == '\n') return false;
        probe.append(@intCast(first.low));
        if (last != first.low) {
            probe.other = probe.bytes;
            probe.other.?[probe.len - 1] = @intCast(last);
        }
        return true;
    }

    fn atom(p: *Parser, depth: usize) Error!Fragment {
        switch (p.rest[0]) {
            '*', '+', '?' => return error.InvalidRepeat,
            '{', '}' => return error.UnsupportedRepeat,
            '(' => {
                p.rest = p.rest[1..];
                const group = try p.expression(depth + 1);
                if (!p.take(')')) return error.InvalidGroup;
                return group;
            },
            '[' => return p.class(),
            '.', '^', '$' => |c| {
                p.rest = p.rest[1..];
                return p.single(switch (c) {
                    '.' => .any,
                    '^' => .beginning,
                    else => .end,
                }, 0);
            },
            '\\' => if (p.rest.len > 1 and (p.rest[1] == 'b' or p.rest[1] == 'B')) {
                const positive = p.rest[1] == 'b';
                p.rest = p.rest[2..];
                return p.single(if (positive) .boundary else .nonboundary, 0);
            },
            else => {},
        }
        const value = try p.readValue();
        if (value.shortcut == 0) return p.single(.char, value.low);
        const first = p.re.range_count;
        p.re.ranges[first] = value;
        p.re.range_count += 1;
        return p.single(.class, first);
    }

    fn readValue(p: *Parser) Error!Range {
        const escaped = p.take('\\');
        if (p.rest.len == 0) return error.InvalidEscape;
        const ch = decode(p.rest);
        if (ch.code >= 128) p.re.ascii_only = false;
        p.rest = p.rest[ch.len..];
        const c: u21 = if (!escaped) ch.code else switch (ch.code) {
            'd', 'D', 'w', 'W', 's', 'S' => return .{ .low = 0, .high = 0, .shortcut = @intCast(ch.code) },
            't' => '\t',
            'n' => '\n',
            'r' => '\r',
            else => if (ch.code < 128 and std.ascii.isAlphanumeric(@intCast(ch.code))) return error.InvalidEscape else ch.code,
        };
        return .{ .low = c, .high = c };
    }

    fn class(p: *Parser) Error!Fragment {
        p.rest = p.rest[1..];
        const negate = p.take('^');
        const first = p.re.range_count;
        while (p.rest.len != 0 and p.rest[0] != ']') {
            var range = try p.readValue();
            if (p.rest.len >= 2 and p.rest[0] == '-' and p.rest[1] != ']') {
                p.rest = p.rest[1..];
                const right = try p.readValue();
                if (range.shortcut != 0 or right.shortcut != 0 or right.low < range.low) return error.InvalidRange;
                range.high = right.low;
            }
            range.last = false;
            p.re.ranges[p.re.range_count] = range;
            p.re.range_count += 1;
        }
        if (!p.take(']') or p.re.range_count == first) return error.InvalidClass;
        p.re.ranges[p.re.range_count - 1].last = true;
        return p.single(if (negate) .negated_class else .class, first);
    }
};

fn isWord(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

const Character = struct { code: u21, len: u3 };

fn decode(bytes: []const u8) Character {
    if (bytes[0] < 128) return .{ .code = bytes[0], .len = 1 };
    const invalid: Character = .{ .code = 0xfffd, .len = 1 };
    const len = std.unicode.utf8ByteSequenceLength(bytes[0]) catch return invalid;
    if (bytes.len < len) return invalid;
    return .{ .code = std.unicode.utf8Decode(bytes[0..len]) catch return invalid, .len = len };
}

fn inClass(re: *const Regex, first: u21, c: u21, other: u21) bool {
    for (re.ranges[first..re.range_count]) |range| {
        if (range.contains(c) or (other != c and range.contains(other))) return true;
        if (range.last) break;
    }
    return false;
}

const Thread = struct { node: u16, start: usize };
const List = struct {
    items: [max_len + 1]Thread = undefined,
    len: usize = 0,

    fn add(list: *List, node: u16, start: usize) void {
        list.items[list.len] = .{ .node = node, .start = start };
        list.len += 1;
    }
};

fn prefixPosition(re: *const Regex, line: []const u8) ?usize {
    const prefix = re.prefix[0..re.prefix_len];
    if (line.len < prefix.len) return null;
    var pos: usize = 0;
    if (re.anchored or re.fixed == .suffix) {
        if (re.fixed == .suffix) pos = line.len - prefix.len;
        if (re.anchored and pos != 0) return null;
        const candidate = line[pos..][0..prefix.len];
        const equal = if (re.fold) std.ascii.eqlIgnoreCase(candidate, prefix) else std.mem.eql(u8, candidate, prefix);
        if (!equal) return null;
    } else if (prefix.len != 0) {
        pos = literal.first(line, prefix, re.fold) orelse return null;
    }
    return pos;
}

pub fn find(re: *const Regex, line: []const u8) ?Match {
    const pos = re.prefixPosition(line) orelse return null;
    if (re.fixed != .no) return .{ .start = pos, .end = pos + re.prefix_len };
    return re.run(line, pos);
}

pub fn candidateLines(re: *const Regex, selector: *Filter.Selector, data: []const u8) Filter.Lines {
    return .{ .data = data, .probe = selector.choose(&re.filter, data, re.fold), .fold = re.fold };
}

pub const Matcher = struct {
    re: *const Regex,
    dfa: Dfa = .{},

    pub fn matches(m: *Matcher, line: []const u8) bool {
        const re = m.re;
        const pos = re.prefixPosition(line) orelse return false;
        if (re.fixed != .no) return true;
        if (re.len <= 64 and !m.dfa.full) {
            if (m.dfa.search(re, line[pos..])) |found| return found;
        }
        return re.run(line, pos) != null;
    }
};

const Dfa = struct {
    const limit = 128;
    const unknown = limit;
    const matched = limit + 1;
    const dead = limit + 2;
    const restart = limit + 3;
    const non_ascii = 128;
    const eof = 129;
    const Before = enum { beginning, word, other };
    const State = struct { nodes: u64, before: Before, end: u8 = unknown, non_ascii_next: u8 = unknown };

    states: [limit]State = undefined,
    transitions: [limit][non_ascii]u8 = undefined,
    count: u8 = 0,
    full: bool = false,

    fn bit(id: u21) u64 {
        return @as(u64, 1) << @intCast(id);
    }

    fn intern(d: *Dfa, nodes: u64, before: Before) u8 {
        for (d.states[0..d.count], 0..) |s, i| {
            if (s.nodes == nodes and s.before == before) return @intCast(i);
        }
        if (d.count == limit) {
            d.full = true;
            return unknown;
        }
        const id = d.count;
        d.count += 1;
        d.states[id] = .{ .nodes = nodes, .before = before };
        @memset(&d.transitions[id], unknown);
        return id;
    }

    fn step(d: *Dfa, re: *const Regex, state: u8, c: u8) u8 {
        const prev = d.states[state];
        const word = isWord(c);
        const boundary = (prev.before == .word) != word;
        const other = if (re.fold and std.ascii.isAlphabetic(c)) c ^ 32 else c;
        var pending = prev.nodes;
        var seen: u64 = 0;
        var next: u64 = if (re.anchored) 0 else bit(re.start);
        while (pending != 0) {
            const id = @ctz(pending);
            pending &= pending - 1;
            seen |= bit(id);
            const node = re.nodes[id];
            switch (node.op) {
                .accept => return matched,
                .jump => {},
                .split => pending |= bit(node.arg),
                .beginning => if (prev.before != .beginning) continue,
                .end => if (c != eof) continue,
                .boundary, .nonboundary => if (boundary != (node.op == .boundary)) continue,
                .char, .any, .class, .negated_class => {
                    if (c != eof and node.consumes(re, c, other)) next |= bit(node.next);
                    continue;
                },
            }
            pending |= bit(node.next);
            pending &= ~seen;
        }
        if (c == eof or next == 0) return dead;
        if (c < non_ascii and !re.anchored and re.prefix_len != 0 and next == bit(re.start)) return restart;
        return d.intern(next, if (word) .word else .other);
    }

    fn search(d: *Dfa, re: *const Regex, bytes: []const u8) ?bool {
        if (d.count == 0) _ = d.intern(bit(re.start), .beginning);
        var state: u8 = 0;
        var rest = bytes;
        while (rest.len != 0) {
            if (re.canceled) |flag| if (flag.load(.monotonic)) return false;
            const block = rest[0..@min(rest.len, 4096)];
            for (block, 0..) |c, i| {
                if (c >= non_ascii) {
                    if (!re.ascii_only) return null;
                    const dest = &d.states[state].non_ascii_next;
                    if (dest.* == unknown) dest.* = d.step(re, state, non_ascii);
                    if (d.full) return null;
                    state = dest.*;
                    if (state >= limit) return state == matched;
                    rest = rest[i + decode(rest[i..]).len ..];
                    break;
                }
                var next = d.transitions[state][c];
                if (next < limit) {
                    state = next;
                    continue;
                }
                if (next == unknown) {
                    next = d.step(re, state, c);
                    if (d.full) return null;
                    d.transitions[state][c] = next;
                }
                if (next == restart) {
                    const tail = rest[i + 1 ..];
                    const pos = literal.first(tail, re.prefix[0..re.prefix_len], re.fold) orelse return false;
                    if (pos < 16) d.transitions[state][c] = 0;
                    rest = tail[pos..];
                    state = 0;
                    break;
                }
                if (next >= limit) return next == matched;
                state = next;
            } else rest = rest[block.len..];
        }
        const end = &d.states[state].end;
        if (end.* == unknown) end.* = d.step(re, state, eof);
        return end.* == matched;
    }
};

fn run(re: *const Regex, line: []const u8, from: usize) ?Match {
    var lists: [2]List = .{ .{}, .{} };
    var current = &lists[0];
    var next = &lists[1];
    var seen: [max_nodes]usize = undefined;
    @memset(seen[0..re.len], std.math.maxInt(usize));
    var pending: [max_len]u16 = undefined;
    var best: ?Match = null;
    var pos = from;
    var check_at = if (re.canceled == null) std.math.maxInt(usize) else from;
    while (true) {
        if (pos >= check_at) {
            if (re.canceled.?.load(.monotonic)) return null;
            check_at = pos +| 256;
        }
        if (best == null and (!re.anchored or pos == 0)) current.add(re.start, pos);
        next.len = 0;
        const eof = pos == line.len;
        const ch = if (eof) Character{ .code = 0, .len = 0 } else decode(line[pos..]);
        const c = ch.code;
        const other = if (re.fold and c < 128 and std.ascii.isAlphabetic(@intCast(c))) c ^ 32 else c;
        threads: for (current.items[0..current.len]) |thread| {
            var id = thread.node;
            var count: usize = 0;
            while (true) {
                while (seen[id] != pos) {
                    seen[id] = pos;
                    const node = re.nodes[id];
                    switch (node.op) {
                        .accept => {
                            best = .{ .start = thread.start, .end = pos };
                            break :threads;
                        },
                        .split => {
                            pending[count] = node.next;
                            count += 1;
                            id = @intCast(node.arg);
                            continue;
                        },
                        .jump => {},
                        .beginning => if (pos != 0) break,
                        .end => if (!eof) break,
                        .boundary, .nonboundary => {
                            const boundary = (pos > 0 and isWord(line[pos - 1])) != (!eof and isWord(line[pos]));
                            if (boundary != (node.op == .boundary)) break;
                        },
                        .char, .any, .class, .negated_class => {
                            if (!eof and node.consumes(re, c, other)) next.add(node.next, thread.start);
                            break;
                        },
                    }
                    id = node.next;
                }
                if (count == 0) break;
                count -= 1;
                id = pending[count];
            }
        }
        if (eof or (next.len == 0 and (best != null or re.anchored))) return best;
        pos += ch.len;
        std.mem.swap(*List, &current, &next);
    }
}

test "regex uses the earliest start, branch order and greedy repeats" {
    var re: Regex = .{};
    for ([_]struct { []const u8, []const u8, usize, usize }{
        .{ "a|ab", "xab", 1, 2 },
        .{ "main\\.zig$", "src/main.zig", 4, 12 },
        .{ "ab|a", "xab", 1, 3 },
        .{ "ab*c|b", "abbbc", 0, 5 },
        .{ "ab*c|b", "abbb", 1, 2 },
        .{ "(\\b|a)*a", "aa", 0, 1 },
        .{ "(^foo)+", "foo", 0, 3 },
        .{ "(ab|a)+b", "xxabab", 2, 6 },
        .{ "foo.*bar", " foo bar bar!", 1, 12 },
        .{ "^a?b+$", "bbb", 0, 3 },
        .{ "(a*)*b", "aaab", 0, 4 },
        .{ "a*", "bbb", 0, 0 },
        .{ "^$", "", 0, 0 },
        .{ "$", "é", 2, 2 },
        .{ "^[犬-猫].é+$", "猫🚀éé", 0, 11 },
        .{ "\\b[\\w-]+\\d\\b", "  a-b1!", 2, 6 },
        .{ "[^a-z\\s]+", "a 77", 2, 4 },
        .{ "\\[x\\]\\+\\.", "[x]+.", 0, 5 },
    }) |case| {
        try re.compile(case[0], false);
        try std.testing.expectEqual(Match{ .start = case[2], .end = case[3] }, re.find(case[1]).?);
    }
}

test "regex ignores ASCII case in ranges and negated classes" {
    var re: Regex = .{};
    try re.compile("^abc$", true);
    try std.testing.expect(re.find("ABC") != null);
    try std.testing.expect(re.find("xABC") == null);
    try std.testing.expect(re.find("ABCx") == null);
    try re.compile("^[a-f]+[^X]É$", true);
    try std.testing.expect(re.find("ABcZÉ") != null);
    try std.testing.expect(re.find("ABcxÉ") == null);
    try std.testing.expect(re.find("abcZé") == null);
}

test "regex rejects unsupported syntax and bounds nested groups" {
    var re: Regex = .{};
    for ([_][]const u8{ "(", ")", "a(", "(a))", "[", "[]", "[^]", "[z-a]", "[a-\\d]", "a\\", "\\1", "(?=x)", "a**", "*", "a{2}", "a+?", "^*" }) |bad| {
        if (re.compile(bad, false)) |_| return error.ExpectedFailure else |_| {}
    }
    try std.testing.expectError(error.TooDeep, re.compile(&@as([65]u8, @splat('(')), false));
    try std.testing.expectError(error.PatternTooLong, re.compile(&@as([max_len + 1]u8, @splat('x')), false));
    try re.compile(&@as([max_len]u8, @splat('|')), false);
    try std.testing.expect(re.find("") != null);
    try re.compile("^(a|aa)*b$", false);
    try std.testing.expect(re.find(&@as([32768]u8, @splat('a'))) == null);
}

test "the prefilter can change required strings as the input changes" {
    var re: Regex = .{};
    try re.compile("svc-(0[0-9]|1[0-5]).*ms=[89][0-9][0-9]", false);
    var selector: Filter.Selector = .{};
    const gap: [256 * 1024]u8 = @splat('\n');
    const first = "svc-20 ms=100\nsvc-10 ms=900\n" ++ &gap;
    var lines_a = re.candidateLines(&selector, first);
    try std.testing.expectEqualStrings("svc-10 ms=900", lines_a.next().?);
    try std.testing.expect(lines_a.next() == null);
    const second = "ms=800\nms=900\nsvc-12 ms=833\n";
    var lines_b = re.candidateLines(&selector, second);
    try std.testing.expectEqualStrings("svc-12 ms=833", lines_b.next().?);
    try std.testing.expect(lines_b.next() == null);
}

test "filtered lines and boolean searches agree with the first match" {
    var prng: std.Random.DefaultPrng = .init(321);
    const random = prng.random();
    var input: [8192]u8 = undefined;
    const alphabet = "abXYab89_ .\n\n";
    for (&input) |*c| c.* = alphabet[random.uintLessThan(usize, alphabet.len)];
    const tail = "\n\néXa9a\nX\xffb.\nX\x00a\nabc89\nxyAB8\n9xy\nx9\nabXY9\n";
    @memcpy(input[input.len - tail.len ..], tail);
    for ([_][]const u8{
        "^$",            "a|ab",            "a|",          "a*ab",
        "(a|aa)*b",      "(a?)*",           "(a*)+b$",     "^(a|b)+$",
        "a(b|x)?y",      "(ab[89])*XY",     "^ab.*XY[89]", "ab[8-9].*",
        "[a-z]+XY[89]?", "ab[89]+a",        "ab[8]9",      "((a|b)x)+y",
        "[^X]+b",        "ab[a-z]",         "ab|XY",       "ab[89]|XY",
        "\\b(a|b)\\B",   "(^|\\b)X\\w*\\b", "\\B$",        "^\\D+\\s",
        "a.+b.+X.+8.+9", "X.\\w",           "ab|bcd|XY",   "XY|ab[89]?",
        "ab\\n",         "XY[8\\n]",        "\\.a",        "a\\b|\\B_",
        "ab[aé]",
        "éX",
        "X\u{fffd}b",
    }) |pattern| {
        for ([_]bool{ false, true }) |fold| {
            var re: Regex = .{};
            try re.compile(pattern, fold);
            var selector: Filter.Selector = .{};
            var filtered = re.candidateLines(&selector, &input);
            var matcher: Matcher = .{ .re = &re };
            var expected = std.mem.splitScalar(u8, input[0 .. input.len - 1], '\n');
            var number: usize = 0;
            var candidate = filtered.nextNumbered();
            while (expected.next()) |line| {
                number += 1;
                const found = re.find(line) != null;
                try std.testing.expectEqual(found, matcher.matches(line));
                if (found) try std.testing.expect(candidate != null and filtered.number == number);
                if (candidate != null and filtered.number == number) {
                    try std.testing.expectEqualSlices(u8, line, candidate.?);
                    candidate = filtered.nextNumbered();
                }
            }
            try std.testing.expect(candidate == null);
        }
    }
}

test "restarting a regex keeps overlapping prefixes and later matches" {
    var re: Regex = .{};
    for ([_][]const u8{ "aba[0-9]$", "a+bc", "abc\\b", "abc.*abc", "ab[0-9]+d" }) |pattern| {
        try re.compile(pattern, true);
        var matcher: Matcher = .{ .re = &re };
        for ([_][]const u8{
            "abaX.....................aba1",
            "ababa1",
            "abaXabaxABA0",
            "abéaba9",
            "abxaba",
            "ab12ab13d",
            "abcabc",
            "aaabbAaabc",
            "ABCx....................abc!",
        }) |line| {
            try std.testing.expectEqual(re.find(line) != null, matcher.matches(line));
        }
    }
}

test "ASCII regex transitions consume one code point across block boundaries" {
    var re: Regex = .{};
    const pad: [4095]u8 = @splat('a');
    try re.compile("^a+.b$", false);
    var matcher: Matcher = .{ .re = &re };
    inline for (.{ "é", "猫", "🚀", "\xff" }) |char| {
        try std.testing.expect(matcher.dfa.search(&re, &pad ++ char ++ "b").?);
        try std.testing.expect(!matcher.dfa.search(&re, &pad ++ char).?);
    }
    try re.compile("^\\w\\b[^a-z]\\W\\D\\S$", true);
    matcher = .{ .re = &re };
    try std.testing.expect(matcher.dfa.search(&re, "aé🚀猫\xff").?);
    try std.testing.expect(!matcher.dfa.search(&re, "aA🚀猫\xff").?);

    try re.compile("^[a-é]$", false);
    matcher = .{ .re = &re };
    try std.testing.expect(matcher.dfa.search(&re, "猫") == null);
    try std.testing.expect(!matcher.matches("猫"));
    try std.testing.expect(matcher.matches("é"));
}

test "boolean searches fall back on large programs and a full DFA cache" {
    var re: Regex = .{};
    const dots: [64]u8 = @splat('.');
    try re.compile(&dots ++ "b", false);
    var large: Matcher = .{ .re = &re };
    try std.testing.expect(large.matches(&dots ++ "b"));
    try std.testing.expect(!large.matches("aaa"));
    try std.testing.expectEqual(0, large.dfa.count);

    try re.compile("a[ab][ab][ab][ab][ab][ab][ab][ab]$", false);
    var matcher: Matcher = .{ .re = &re };
    var input: [10]u8 = undefined;
    for (0..1024) |n| {
        for (&input, 0..) |*c, i| c.* = if ((n >> @intCast(i)) & 1 == 0) 'a' else 'b';
        try std.testing.expectEqual(re.find(&input) != null, matcher.matches(&input));
    }
    try std.testing.expect(matcher.dfa.full);
}
