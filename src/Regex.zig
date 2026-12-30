const Regex = @This();
const std = @import("std");
const literal = @import("literal.zig");
const Syntax = @import("RegexSyntax.zig");
const isWord = @import("ascii_class.zig").isWord;
const decode = Syntax.decode;
const Range = Syntax.Range;
pub const Filter = @import("RegexFilter.zig");

const max_len = @import("Prompt.zig").max_len;
const max_nodes = 3 * max_len + 2;
const max_depth = 64;

pub const Error = Syntax.Error || error{
    PatternTooLong,
    TooDeep,
    InvalidPattern,
    InvalidGroup,
};

pub fn errorMessage(err: Error) []const u8 {
    return switch (err) {
        error.PatternTooLong => std.fmt.comptimePrint("A regex can contain at most {d} bytes.", .{max_len}),
        error.TooDeep => std.fmt.comptimePrint("Regex groups can nest up to {d} levels.", .{max_depth}),
        error.InvalidPattern => "Expected a UTF-8 regex.",
        error.InvalidGroup => "Unmatched parenthesis in regex.",
        error.InvalidFlags => "Invalid or unsupported regex group flags.",
        error.InvalidClass => "Invalid or unclosed regex character class.",
        error.InvalidRange => "Invalid range in regex character class.",
        error.InvalidEscape => "Invalid or incomplete regex escape.",
        error.InvalidRepeat => "Unexpected repetition operator in regex.",
        error.ProgramTooLarge => "Regex is too large after expanding repetitions.",
    };
}

pub const Match = struct { start: usize, end: usize };

const Op = enum { char, any, any_except_cr, class, negated_class, beginning, end, cr_beginning, cr_end, boundary, nonboundary, split, jump, accept };
const Node = struct {
    op: Op,
    next: u16 = undefined,
    arg: u21 = 0,
    lazy: bool = false,
    fold: bool = false,

    fn consumes(node: Node, re: *const Regex, c: u21) bool {
        const other = if (node.fold and c < 128 and std.ascii.isAlphabetic(@intCast(c))) c ^ 32 else c;
        return switch (node.op) {
            .char => c == node.arg or other == node.arg,
            .any => true,
            .any_except_cr => c != '\r',
            .class, .negated_class => re.inClass(node.arg, c, other) != (node.op == .negated_class),
            else => unreachable,
        };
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
looks_behind: bool = false,
looks_ahead: bool = false,
fixed: enum { no, substring, suffix } = .no,
filter: Filter = .{},
canceled: ?*const std.atomic.Value(bool) = null,

pub fn compile(re: *Regex, pattern: []const u8, ignore_case: bool) Error!void {
    if (pattern.len > max_len) return error.PatternTooLong;
    if (!std.unicode.utf8ValidateSlice(pattern)) return error.InvalidPattern;
    re.* = .{};
    var parser: Parser = .{ .re = re, .syntax = .{ .rest = pattern } };
    parser.syntax.flags.setPresent(.i, ignore_case);
    const expr = try parser.expression(0);
    if (parser.syntax.rest.len != 0) return error.InvalidGroup;
    re.start = expr.start;
    re.filter = expr.filter;
    re.nodes[expr.exit].next = try parser.emit(.accept, 0);

    var node = re.nodes[re.start];
    re.anchored = node.op == .beginning;
    if (re.anchored) node = re.nodes[node.next];
    while (node.op == .char and node.arg < 128 and node.fold == re.fold and re.prefix_len < re.prefix.len) {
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
    syntax: Syntax,

    const Fragment = struct { start: u16, exit: u16, nullable: bool, filter: Filter = .{} };

    fn emit(p: *Parser, op: Op, arg: u21) Error!u16 {
        const id = p.re.len;
        if (id == max_nodes) return error.ProgramTooLarge;
        const fold = p.syntax.flags.contains(.i);
        if (fold and (op == .char or op == .class or op == .negated_class)) p.re.fold = true;
        switch (op) {
            .cr_beginning => p.re.looks_behind = true,
            .cr_end => p.re.looks_ahead = true,
            .boundary, .nonboundary => {
                p.re.looks_behind = true;
                p.re.looks_ahead = true;
            },
            else => {},
        }
        p.re.nodes[id] = .{ .op = op, .arg = arg, .fold = fold };
        p.re.len += 1;
        return id;
    }

    fn single(p: *Parser, op: Op, arg: u21) Error!Fragment {
        const id = try p.emit(op, arg);
        const nullable = switch (op) {
            .char, .any, .any_except_cr, .class, .negated_class => false,
            else => true,
        };
        return .{ .start = id, .exit = id, .nullable = nullable };
    }

    fn expression(p: *Parser, depth: usize) Error!Fragment {
        if (depth > max_depth) return error.TooDeep;
        var left = try p.sequence(depth);
        while (p.syntax.take('|')) {
            const right = try p.sequence(depth);
            const join = try p.emit(.jump, 0);
            p.re.nodes[left.exit].next = join;
            p.re.nodes[right.exit].next = join;
            const split = try p.emit(.split, left.start);
            p.re.nodes[split].next = right.start;
            const filter = Filter.alternation(&left.filter, &right.filter);
            left = .{ .start = split, .exit = join, .nullable = left.nullable or right.nullable, .filter = filter };
        }
        return left;
    }

    fn sequence(p: *Parser, depth: usize) Error!Fragment {
        var result: ?Fragment = null;
        var filter: Filter = .{};
        var probe: Filter.Probe = .{};
        while (p.syntax.peek()) |c| {
            if (c == '|' or c == ')') break;
            const first = p.re.len;
            const grouped = p.syntax.take('(');
            var part = if (grouped) group: {
                const flags = p.syntax.flags;
                if (try p.syntax.groupHeader() == .flags_only) continue;
                const inner = try p.expression(depth + 1);
                if (!p.syntax.take(')')) return error.InvalidGroup;
                p.syntax.flags = flags;
                break :group inner;
            } else try p.atom(c);
            const repeat = try p.syntax.repetition();
            const required = repeat == null or repeat.?.min > 0;
            const contiguous = required and part.start == part.exit and p.extendProbe(&probe, part.start);
            if (!contiguous or repeat != null or probe.other != null) {
                filter.add(probe);
                probe = .{};
                if (required) for (part.filter.probes[0..part.filter.count]) |inner| filter.add(inner);
            }
            if (repeat) |r| {
                if (!grouped and part.nullable) return error.InvalidRepeat;
                part = try p.repeatFragment(first, part, r);
            }
            if (result) |*prev| {
                p.re.nodes[prev.exit].next = part.start;
                prev.exit = part.exit;
                prev.nullable = prev.nullable and part.nullable;
            } else result = part;
        }
        filter.add(probe);
        var seq = result orelse try p.single(.jump, 0);
        seq.filter = filter;
        return seq;
    }

    fn repeatSplit(p: *Parser, start: u16, lazy: bool) Error!u16 {
        const id = try p.emit(.split, start);
        p.re.nodes[id].lazy = lazy;
        return id;
    }

    fn repeatFragment(p: *Parser, first: u16, part: Fragment, r: Syntax.Repeat) Error!Fragment {
        if (r.min == 0 and r.max == null and !part.nullable) {
            const loop = try p.repeatSplit(part.start, r.lazy);
            p.re.nodes[part.exit].next = loop;
            return .{ .start = loop, .exit = loop, .nullable = true };
        }
        const copies = r.max orelse @max(1, r.min);
        if (copies == 0) {
            p.re.len = first;
            return p.single(.jump, 0);
        }
        const width = p.re.len - first;
        if (copies > (max_nodes - first) / width) return error.ProgramTooLarge;
        const template = p.re.nodes[first..p.re.len];
        for (1..copies) |_| {
            const delta = p.re.len - first;
            for (template, first..) |node, id| {
                var copy = node;
                if (id != part.exit) copy.next += delta;
                if (node.op == .split) copy.arg += delta;
                p.re.nodes[p.re.len] = copy;
                p.re.len += 1;
            }
        }

        var result: Fragment = .{ .start = part.start, .exit = part.exit, .nullable = r.min == 0 or part.nullable };
        const join = if (copies > r.min) try p.emit(.jump, 0) else null;
        for (0..copies) |i| {
            const delta: u16 = @intCast(i * width);
            const start = part.start + delta;
            var entry = start;
            if (i >= r.min) {
                entry = try p.repeatSplit(start, r.lazy);
                p.re.nodes[entry].next = join.?;
            }
            if (i == 0) result.start = entry else p.re.nodes[result.exit].next = entry;
            result.exit = part.exit + delta;
            if (r.max == null and i + 1 == copies) {
                const loop = try p.repeatSplit(start, r.lazy);
                p.re.nodes[result.exit].next = loop;
                result.exit = loop;
            }
        }
        if (join) |exit| {
            p.re.nodes[result.exit].next = exit;
            result.exit = exit;
        }
        return result;
    }

    fn extendProbe(p: *Parser, probe: *Filter.Probe, id: u16) bool {
        const node = p.re.nodes[id];
        if (node.op == .char and node.arg < 128 and node.arg != '\n') {
            probe.append(@intCast(node.arg));
            return true;
        }
        if (node.op != .class or probe.len == 0 or probe.len == probe.bytes.len) return false;
        const first = p.re.ranges[node.arg];
        if (first.class != null or first.high >= 128 or first.high - first.low > 1) return false;
        var last = first.high;
        if (!first.last) {
            const second = p.re.ranges[node.arg + 1];
            if (first.low != first.high or !second.last or second.class != null or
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

    fn atom(p: *Parser, c: u8) Error!Fragment {
        const s = &p.syntax;
        switch (c) {
            '*', '+', '?', '{', '}' => return error.InvalidRepeat,
            '[' => return p.class(),
            '.', '^', '$' => {
                s.rest = s.rest[1..];
                const crlf = s.flags.contains(.R);
                return p.single(switch (c) {
                    '.' => if (crlf and !s.flags.contains(.s)) .any_except_cr else .any,
                    '^' => if (crlf and s.flags.contains(.m)) .cr_beginning else .beginning,
                    else => if (crlf and s.flags.contains(.m)) .cr_end else .end,
                }, 0);
            },
            '\\' => if (s.rest.len > 1 and (s.rest[1] == 'b' or s.rest[1] == 'B')) {
                const positive = s.rest[1] == 'b';
                s.rest = s.rest[2..];
                return p.single(if (positive) .boundary else .nonboundary, 0);
            },
            else => {},
        }
        const value = try s.value();
        if (value.high >= 128) p.re.ascii_only = false;
        if (value.class == null) return p.single(.char, value.low);
        const first = p.re.range_count;
        p.re.ranges[first] = value;
        p.re.range_count += 1;
        return p.single(.class, first);
    }

    fn class(p: *Parser) Error!Fragment {
        const s = &p.syntax;
        s.rest = s.rest[1..];
        const negate = s.take('^');
        const first = p.re.range_count;
        while (s.peek()) |c| {
            if (c == ']') break;
            var range = try s.range();
            if (range.high >= 128) p.re.ascii_only = false;
            range.last = false;
            p.re.ranges[p.re.range_count] = range;
            p.re.range_count += 1;
        }
        if (!s.take(']') or p.re.range_count == first) return error.InvalidClass;
        p.re.ranges[p.re.range_count - 1].last = true;
        return p.single(if (negate) .negated_class else .class, first);
    }
};

fn inClass(re: *const Regex, first: u21, c: u21, other: u21) bool {
    for (re.ranges[first..re.range_count]) |range| {
        if (range.contains(c, other)) return true;
        if (range.last) break;
    }
    return false;
}

const Thread = struct { node: u16, start: usize };
const List = struct {
    items: [max_nodes]Thread = undefined,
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

fn openingBytes(re: *const Regex) ?[256]bool {
    var bytes: [256]bool = @splat(false);
    var pending = Dfa.bit(re.start);
    var seen: u64 = 0;
    while (pending != 0) {
        const id = @ctz(pending);
        seen |= Dfa.bit(id);
        const node = re.nodes[id];
        switch (node.op) {
            .accept => return null,
            .split => pending |= Dfa.bit(node.arg) | Dfa.bit(node.next),
            .jump, .beginning, .end, .cr_beginning, .cr_end, .boundary, .nonboundary => pending |= Dfa.bit(node.next),
            .char, .any, .any_except_cr, .class, .negated_class => {
                for (bytes[0..Dfa.non_ascii], 0..) |*possible, c| {
                    if (node.consumes(re, @intCast(c))) possible.* = true;
                }
                if (!re.ascii_only or node.consumes(re, Dfa.non_ascii)) @memset(bytes[Dfa.non_ascii..], true);
            },
        }
        pending &= ~seen;
    }
    return bytes;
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

pub const Locator = struct {
    const backward_run = 32;
    const try_cost = 4;
    const Search = union(enum) { found: usize, none, unsure };

    matcher: Matcher,
    starts: Dfa = .{ .floating = false },
    backward: Backward = .{},
    backward_left: u8 = 0,
    opening: ?[256]bool = null,

    pub fn init(re: *const Regex) Locator {
        var l: Locator = .{ .matcher = .{ .re = re } };
        if (re.len <= 64 and re.prefix_len == 0) {
            if (Backward.endsEarly(re)) l.backward_left = backward_run;
            l.opening = re.openingBytes();
        }
        return l;
    }

    pub fn find(l: *Locator, line: []const u8) ?Match {
        const re = l.matcher.re;
        const pos = l.start(line) orelse return null;
        if (re.fixed != .no) return .{ .start = pos, .end = pos + re.prefix_len };
        return re.run(line, pos);
    }

    pub fn start(l: *Locator, line: []const u8) ?usize {
        const re = l.matcher.re;
        if (re.fixed != .no or re.anchored) return if (l.matcher.matches(line)) re.prefixPosition(line) else null;
        if (re.len <= 64) {
            if (l.backward_left == 0) switch (l.search(line, line.len)) {
                .found => |pos| return pos,
                .none => return null,
                .unsure => l.backward_left = backward_run,
            };
            if (l.backward.leftmost(re, line)) |found| {
                if (!l.backward.ends_early) l.backward_left -= 1;
                return found;
            }
            l.backward_left = 0;
            switch (l.search(line, 8 * line.len + 64)) {
                .found => |pos| return pos,
                .none => return null,
                .unsure => {},
            }
        }
        const match = re.run(line, re.prefixPosition(line) orelse return null) orelse return null;
        return match.start;
    }

    fn search(l: *Locator, line: []const u8, limit: usize) Search {
        const re = l.matcher.re;
        var budget = limit;
        var pos: usize = 0;
        while (!l.starts.full) {
            pos += l.nextStart(line[pos..]) orelse return .none;
            if (l.starts.searchFrom(re, line, pos) orelse return .unsure) return .{ .found = pos };
            if (pos == line.len) return .none;
            budget -|= line.len - pos - l.starts.unread + try_cost;
            if (budget == 0) return .unsure;
            pos += decode(line[pos..]).len;
        }
        return .unsure;
    }

    fn nextStart(l: *const Locator, rest: []const u8) ?usize {
        const re = l.matcher.re;
        if (re.prefix_len != 0) return literal.first(rest, re.prefix[0..re.prefix_len], re.fold);
        const opening = if (l.opening) |*bytes| bytes else return 0;
        for (rest, 0..) |c, i| if (opening[c]) return i;
        return null;
    }
};

const Dfa = struct {
    const limit = 124;
    const unknown = limit;
    const matched = limit + 1;
    const dead = limit + 2;
    const restart = limit + 3;
    const skip = 128;
    const non_ascii = 128;
    const eof = 129;
    const Before = enum { beginning, word, cr, other };
    const Loop = union(enum) {
        unknown,
        no,
        stops: struct { bytes: [3]u8, non_ascii: bool },
    };
    const State = struct {
        nodes: u64,
        before: Before,
        end: u8 = unknown,
        non_ascii_next: u8 = unknown,
        loop: Loop = .unknown,
    };
    const Next = union(enum) { matched, dead, restart, state: State };

    states: [limit]State = undefined,
    transitions: [limit][non_ascii]u8 = undefined,
    count: u8 = 0,
    after_prefix: u8 = 0,
    full: bool = false,
    floating: bool = true,
    unread: usize = 0,

    fn bit(id: u21) u64 {
        return @as(u64, 1) << @intCast(id);
    }

    fn intern(d: *Dfa, wanted: State) u8 {
        for (d.states[0..d.count], 0..) |s, i| {
            if (s.nodes == wanted.nodes and s.before == wanted.before) return @intCast(i);
        }
        if (d.count == limit) {
            d.full = true;
            return unknown;
        }
        const id = d.count;
        d.count += 1;
        d.states[id] = wanted;
        @memset(&d.transitions[id], unknown);
        return id;
    }

    fn step(d: *Dfa, re: *const Regex, state: u8, c: u8) u8 {
        return switch (d.follow(re, state, c)) {
            .matched => matched,
            .dead => dead,
            .restart => restart,
            .state => |next| d.intern(next),
        };
    }

    fn follow(d: *const Dfa, re: *const Regex, state: u8, c: u8) Next {
        const prev = d.states[state];
        const word = isWord(c);
        const boundary = (prev.before == .word) != word;
        var pending = prev.nodes;
        var seen: u64 = 0;
        const floating = d.floating and !re.anchored;
        var next: u64 = if (floating) bit(re.start) else 0;
        while (pending != 0) {
            const id = @ctz(pending);
            pending &= pending - 1;
            seen |= bit(id);
            const node = re.nodes[id];
            switch (node.op) {
                .accept => return .matched,
                .jump => {},
                .split => pending |= bit(node.arg),
                .beginning => if (prev.before != .beginning) continue,
                .end => if (c != eof) continue,
                .cr_beginning => if (prev.before != .beginning and prev.before != .cr) continue,
                .cr_end => if (c != eof and c != '\r') continue,
                .boundary, .nonboundary => if (boundary != (node.op == .boundary)) continue,
                .char, .any, .any_except_cr, .class, .negated_class => {
                    if (c != eof and node.consumes(re, c)) next |= bit(node.next);
                    continue;
                },
            }
            pending |= bit(node.next);
            pending &= ~seen;
        }
        if (c == eof or next == 0) return .dead;
        if (c < non_ascii and floating and re.prefix_len != 0 and next == bit(re.start)) return .restart;
        return .{ .state = .{ .nodes = next, .before = after(re, c) } };
    }

    fn after(re: *const Regex, c: u8) Before {
        if (!re.looks_behind) return .other;
        return if (isWord(c)) .word else if (c == '\r') .cr else .other;
    }

    fn stays(d: *const Dfa, re: *const Regex, state: u8, c: u8) bool {
        const s = d.states[state];
        return switch (d.follow(re, state, c)) {
            .state => |next| next.nodes == s.nodes and next.before == s.before,
            else => false,
        };
    }

    fn findLoop(d: *Dfa, re: *const Regex, state: u8) void {
        d.states[state].loop = .no;
        var stops: [3]u8 = undefined;
        var count: usize = 0;
        for (0..non_ascii) |c| {
            if (d.stays(re, state, @intCast(c))) continue;
            if (count == stops.len) return;
            stops[count] = @intCast(c);
            count += 1;
        }
        if (count == 0) return;
        @memset(stops[count..], stops[0]);
        d.states[state].loop = .{ .stops = .{
            .bytes = stops,
            .non_ascii = !re.ascii_only or !d.stays(re, state, non_ascii),
        } };
        for (d.transitions[0..d.count], 0..) |*row, from| {
            if (from == state) continue;
            for (row) |*next| if (next.* == state) {
                next.* |= skip;
            };
        }
    }

    fn skipLoop(d: *const Dfa, state: u8, bytes: []const u8) []const u8 {
        return switch (d.states[state].loop) {
            .stops => |stops| bytes[literal.skipUntil(bytes, stops.bytes, stops.non_ascii)..],
            else => bytes,
        };
    }

    fn search(d: *Dfa, re: *const Regex, bytes: []const u8) ?bool {
        if (d.count == 0) {
            _ = d.intern(.{ .nodes = bit(re.start), .before = .beginning });
            for (re.prefix[0..re.prefix_len]) |c| {
                d.after_prefix = d.step(re, d.after_prefix, c);
                if (d.full) return null;
            }
        }
        return d.advance(re, d.after_prefix, bytes[re.prefix_len..]);
    }

    fn searchFrom(d: *Dfa, re: *const Regex, line: []const u8, pos: usize) ?bool {
        if (re.prefix_len != 0) return d.search(re, line[pos..]);
        const before: Before = if (pos == 0) .beginning else after(re, line[pos - 1]);
        const state = d.intern(.{ .nodes = bit(re.start), .before = before });
        return if (d.full) null else d.advance(re, state, line[pos..]);
    }

    fn advance(d: *Dfa, re: *const Regex, from: u8, bytes: []const u8) ?bool {
        var state = from;
        var rest = d.skipLoop(state, bytes);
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
                    if (state >= limit) {
                        d.unread = rest.len - i;
                        return state == matched;
                    }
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
                    if (next == state) {
                        if (d.states[state].loop == .unknown) d.findLoop(re, state);
                    } else if (next < limit and d.states[next].loop == .stops) next |= skip;
                    d.transitions[state][c] = next;
                }
                if (next >= skip) {
                    const source = state;
                    state = next - skip;
                    const tail = rest[i + 1 ..];
                    rest = d.skipLoop(state, tail);
                    if (tail.len - rest.len < 8 and tail.len >= literal.width) d.transitions[source][c] = state;
                    break;
                }
                if (next == restart) {
                    const tail = rest[i + 1 ..];
                    const pos = literal.first(tail, re.prefix[0..re.prefix_len], re.fold) orelse return false;
                    if (pos < 16) d.transitions[state][c] = 0;
                    state = d.after_prefix;
                    rest = d.skipLoop(state, tail[pos + re.prefix_len ..]);
                    break;
                }
                if (next >= limit) {
                    d.unread = rest.len - i;
                    return next == matched;
                }
                state = next;
            } else rest = rest[block.len..];
        }
        d.unread = 0;
        const end = &d.states[state].end;
        if (end.* == unknown) end.* = d.step(re, state, eof);
        return end.* == matched;
    }
};

const Backward = struct {
    const bit = Dfa.bit;
    const limit = Dfa.limit;
    const unknown = limit;
    const done = limit + 1;
    const hit = 128;
    const non_ascii = Dfa.non_ascii;
    const beginning = 129;
    const After = enum { end, word, cr, other };
    const State = struct {
        nodes: u64,
        after: After,
        non_ascii_next: u8 = unknown,
        starts_line: ?bool = null,
    };

    states: [limit]State = undefined,
    transitions: [limit][non_ascii]u8 = undefined,
    count: u8 = 0,
    full: bool = false,
    ends_early: bool = false,

    fn endsEarly(re: *const Regex) bool {
        for ([_]After{ .word, .cr, .other }) |after| {
            for ([_]u8{ beginning, 'a', '\r', ' ' }) |c| {
                const live = reachable(re, .{ .nodes = 0, .after = after }, c);
                if (live & bit(re.start) != 0 or leadingTo(re, live) != 0) return false;
            }
        }
        return true;
    }

    fn leftmost(b: *Backward, re: *const Regex, line: []const u8) ??usize {
        if (b.count == 0) {
            _ = b.intern(.{ .nodes = 0, .after = .end });
            b.ends_early = endsEarly(re);
        }
        if (b.full) return null;
        var best: ?usize = null;
        var state: u8 = 0;
        var pos = line.len;
        while (pos != 0) {
            const end = pos;
            pos -= 1;
            const c = line[pos];
            var next: u8 = undefined;
            if (c < non_ascii) {
                next = b.transitions[state][c];
                if (next == unknown) {
                    next = b.step(re, state, c) orelse return null;
                    b.transitions[state][c] = next;
                }
            } else {
                if (!re.ascii_only) return null;
                while (pos != 0 and line[pos] & 0xc0 == 0x80) pos -= 1;
                if (decode(line[pos..]).len != end - pos) return null;
                next = b.states[state].non_ascii_next;
                if (next == unknown) {
                    next = b.step(re, state, non_ascii) orelse return null;
                    b.states[state].non_ascii_next = next;
                }
            }
            if (next & hit != 0) best = end;
            state = next & ~@as(u8, hit);
            if (state == done) return best;
        }
        const starts = &b.states[state].starts_line;
        if (starts.* == null) starts.* = reachable(re, b.states[state], beginning) & bit(re.start) != 0;
        return if (starts.*.?) 0 else best;
    }

    fn step(b: *Backward, re: *const Regex, state: u8, c: u8) ?u8 {
        const live = reachable(re, b.states[state], c);
        var pending = leadingTo(re, live);
        var nodes: u64 = 0;
        while (pending != 0) : (pending &= pending - 1) {
            const id = @ctz(pending);
            if (re.nodes[id].consumes(re, c)) nodes |= bit(id);
        }
        const after: After = if (!re.looks_ahead) .other else if (isWord(c)) .word else if (c == '\r') .cr else .other;
        var next = if (nodes == 0 and b.ends_early) done else b.intern(.{ .nodes = nodes, .after = after });
        if (b.full) return null;
        if (live & bit(re.start) != 0) next |= hit;
        return next;
    }

    fn leadingTo(re: *const Regex, live: u64) u64 {
        var nodes: u64 = 0;
        for (re.nodes[0..re.len], 0..) |node, id| switch (node.op) {
            .char, .any, .any_except_cr, .class, .negated_class => if (live & bit(node.next) != 0) {
                nodes |= bit(@intCast(id));
            },
            else => {},
        };
        return nodes;
    }

    fn reachable(re: *const Regex, from: State, c: u8) u64 {
        const accept = re.len - 1;
        const boundary = (from.after == .word) != isWord(c);
        var live = from.nodes | bit(accept);
        while (true) {
            const known = live;
            for (re.nodes[0..accept], 0..) |node, id| {
                const next = live & bit(node.next) != 0;
                const holds = switch (node.op) {
                    .split => next or live & bit(node.arg) != 0,
                    .jump => next,
                    .beginning => next and c == beginning,
                    .end => next and from.after == .end,
                    .cr_beginning => next and (c == beginning or c == '\r'),
                    .cr_end => next and (from.after == .end or from.after == .cr),
                    .boundary, .nonboundary => next and boundary == (node.op == .boundary),
                    .char, .any, .any_except_cr, .class, .negated_class, .accept => false,
                };
                if (holds) live |= bit(@intCast(id));
            }
            if (live == known) return live;
        }
    }

    fn intern(b: *Backward, wanted: State) u8 {
        for (b.states[0..b.count], 0..) |s, i| {
            if (s.nodes == wanted.nodes and s.after == wanted.after) return @intCast(i);
        }
        if (b.count == limit) {
            b.full = true;
            return unknown;
        }
        b.states[b.count] = wanted;
        @memset(&b.transitions[b.count], unknown);
        b.count += 1;
        return b.count - 1;
    }
};

fn run(re: *const Regex, line: []const u8, from: usize) ?Match {
    var lists: [2]List = .{ .{}, .{} };
    var current = &lists[0];
    var next = &lists[1];
    var seen: [max_nodes]usize = undefined;
    @memset(seen[0..re.len], std.math.maxInt(usize));
    var pending: [max_nodes]u16 = undefined;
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
        const ch = if (eof) Syntax.Character{ .code = 0, .len = 0 } else decode(line[pos..]);
        const c = ch.code;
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
                            const branch: u16 = @intCast(node.arg);
                            pending[count] = if (node.lazy) branch else node.next;
                            count += 1;
                            id = if (node.lazy) node.next else branch;
                            continue;
                        },
                        .jump => {},
                        .beginning => if (pos != 0) break,
                        .end => if (!eof) break,
                        .cr_beginning => if (pos != 0 and line[pos - 1] != '\r') break,
                        .cr_end => if (!eof and c != '\r') break,
                        .boundary, .nonboundary => {
                            const boundary = (pos > 0 and isWord(line[pos - 1])) != (!eof and isWord(line[pos]));
                            if (boundary != (node.op == .boundary)) break;
                        },
                        .char, .any, .any_except_cr, .class, .negated_class => {
                            if (!eof and node.consumes(re, c)) next.add(node.next, thread.start);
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

test "bounded and lazy repeats preserve branch priority and byte offsets" {
    var re: Regex = .{};
    for ([_]struct { []const u8, []const u8, []const u8 }{
        .{ "a{0}b", "ab", "b" },
        .{ "a{2,}", "baaaa", "aaaa" },
        .{ "a{2,}?", "baaaa", "aa" },
        .{ "a{ 1, 3 }", "aaaa", "aaa" },
        .{ "a{1,3}?a", "aaaa", "aa" },
        .{ "a??a", "aaa", "a" },
        .{ "a+?", "aaa", "a" },
        .{ "(?:ab|c){2,3}d", "xcabcd", "cabcd" },
        .{ "(?:a[bc]{1,2}){2}", "xabacb", "abacb" },
        .{ "(?:a{0}|b){2,}c", "xbbc", "bbc" },
        .{ "(.*?)*a", "baaa", "ba" },
        .{ "(?:[a9]*?){2,}a", "99aaa", "99a" },
        .{ "a.*?b", "xa1b2b", "a1b" },
        .{ "(?U)a.*b", "xa1b2b", "a1b" },
        .{ "(?U:a.*?b)", "xa1b2b", "a1b2b" },
        .{ "(?:猫|é){2}", "x猫é猫", "猫é" },
    }) |case| {
        try re.compile(case[0], false);
        const hit = re.find(case[1]).?;
        try std.testing.expectEqualStrings(case[2], case[1][hit.start..hit.end]);
        var matcher: Matcher = .{ .re = &re };
        try std.testing.expect(matcher.matches(case[1]));
    }
}

test "inline flags apply only within their group and respect case overrides" {
    var re: Regex = .{};
    for ([_]struct { []const u8, []const u8, []const u8, bool }{
        .{ "(?i)foo(?-i)Bar", "FOOBar", "FOOBAR", false },
        .{ "foo(?i:bar)baz", "fooBARbaz", "FOObarbaz", false },
        .{ "(?-i:Ab)[c-e]", "AbD", "abD", true },
        .{ "((?i)ab|cd)X", "CDX", "CDx", false },
        .{ "(?i)^(?-i:a(?i:b)c)d$", "aBcD", "aBCD", false },
        .{ "(?ix) ^ a [ b c ] {2} \\ \\# $ # label", "ABC #", "Ab  #", false },
        .{ "(?R)^foo$", "bar\rfoo\r", "foobar\r", false },
        .{ "(?R)^a.b$", "acb", "a\rb", false },
        .{ "(?sR)^a.b$", "a\rb", "ab", false },
    }) |case| {
        try re.compile(case[0], case[3]);
        var matcher: Matcher = .{ .re = &re };
        try std.testing.expect(matcher.matches(case[1]));
        try std.testing.expect(!matcher.matches(case[2]));
        try std.testing.expect(re.find(case[1]) != null);
        try std.testing.expect(re.find(case[2]) == null);
    }
}

test "hex escapes denote Unicode scalars inside and outside classes" {
    var re: Regex = .{};
    try re.compile("^\\x41[\\x30-\\x39]\\u00E9\\x{732b}\\U0001F680$", false);
    try std.testing.expect(re.find("A2é猫🚀") != null);
    try std.testing.expect(re.find("A+é猫🚀") == null);
    try re.compile("^[\\u{e9}-\\U{ef}]{2}$", false);
    var matcher: Matcher = .{ .re = &re };
    try std.testing.expect(matcher.matches("éë"));
    try std.testing.expect(!matcher.matches("é猫"));
    try re.compile("\\x00\\x2b\\x7b", false);
    try std.testing.expect(re.find("\x00+{") != null);
}

test "POSIX classes combine with ranges and negation" {
    var re: Regex = .{};
    try re.compile("^[[:alpha:]_][[:alnum:]_-]*[[:digit:]]{2}$", false);
    try std.testing.expect(re.find("a-12") != null);
    try std.testing.expect(re.find("é-12") == null);
    try re.compile("^[[:^upper:]]+$", true);
    try std.testing.expect(re.find("é_3") != null);
    try std.testing.expect(re.find("abc") == null);
    try re.compile("^[^[:space:]0-9]+$", false);
    try std.testing.expect(re.find("abc") != null);
    try std.testing.expect(re.find("a\tc") == null);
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
    for ([_][]const u8{ "(", ")", "a(", "(a))", "[", "[]", "[^]", "[z-a]", "[a-\\d]", "a\\", "\\1", "(?=x)", "a**", "*", "a{2,1}", "a+??", "^*" }) |bad| {
        if (re.compile(bad, false)) |_| return error.ExpectedFailure else |_| {}
    }
    try std.testing.expectError(error.TooDeep, re.compile(&@as([65]u8, @splat('(')), false));
    try std.testing.expectError(error.PatternTooLong, re.compile(&@as([max_len + 1]u8, @splat('x')), false));
    for ([_][]const u8{
        "a{",          "a{}",         "a{,2}",      "a{-1}",         "a{1,2,3}",      "a{2}*",   "a{1,2}??",
        "(?ii)",       "(?-)",        "(?i-:a)",    "(?i-i)",        "(?q)",          "(?i:ab",  "(?)",
        "\\x",         "\\xA",        "\\xgg",      "\\x{}",         "\\x{3a",        "\\uD800", "\\x{110000}",
        "\\UFFFFFFFF", "[[:bogus:]]", "[[:digit:]", "[[:digit:]-z]", "[a-[:alpha:]]",
    }) |bad| {
        if (re.compile(bad, false)) |_| return error.ExpectedFailure else |_| {}
    }
    try re.compile(&@as([max_len]u8, @splat('|')), false);
    try std.testing.expect(re.find("") != null);
    try re.compile("^(a|aa)*b$", false);
    try std.testing.expect(re.find(&@as([32768]u8, @splat('a'))) == null);
}

test "expanded patterns stay within the compiler and matcher buffers" {
    var re: Regex = .{};
    for ([_][]const u8{ "a{9999999999999}", "a{3074}", "(ab{100}){100}", "a{0,2000}" }) |pattern| {
        try std.testing.expectError(error.ProgramTooLarge, re.compile(pattern, false));
    }
    const long: [1400]u8 = @splat('a');
    try re.compile("^a{1400}$", false);
    try std.testing.expect(re.find(&long) != null);
    try std.testing.expect(re.find(long[1..]) == null);
    try re.compile("^a{0,1400}b$", false);
    try std.testing.expect(re.find("ab") != null);
}

test "the prefilter can change required strings as the input changes" {
    var re: Regex = .{};
    try re.compile("svc-(0[0-9]|1[0-5]).*ms=[89][0-9]{2}", false);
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
        "^$",              "a|ab",                          "a|",                          "a*ab",
        "(a|aa)*b",        "(a?)*",                         "(a*)+b$",                     "^(a|b)+$",
        "a(b|x)?y",        "(ab[89])*XY",                   "^ab.*XY[89]",                 "ab[8-9].*",
        "[a-z]+XY[89]?",   "ab[89]+a",                      "ab[8]9",                      "((a|b)x)+y",
        "[^X]+b",          "ab[a-z]",                       "ab|XY",                       "ab[89]|XY",
        "\\b(a|b)\\B",     "(^|\\b)X\\w*\\b",               "\\B$",                        "^\\D+\\s",
        "a.+b.+X.+8.+9",   "X.\\w",                         "ab|bcd|XY",                   "XY|ab[89]?",
        "ab\\n",           "XY[8\\n]",                      "\\.a",                        "a\\b|\\B_",
        "ab[aé]",
        "a{0}b",           "a{2,3}b",                       "(?:ab|XY){0,2}?[89]",         "ab(?:X{2}|Y){1,}?",
        "(?i:aB)(?-i:XY)", "(?i)ab(?-i:X)[[:digit:]]{1,2}", "(?i)[[:^upper:]]+[[:word:]]", "(?x) a \\x62 [8-9]{2}",
        "\\x{e9}\\x58",    "(?U:a.*b)+X",
        "éX",
        "X\u{fffd}b",
    }) |pattern| {
        for ([_]bool{ false, true }) |fold| {
            var re: Regex = .{};
            try re.compile(pattern, fold);
            var selector: Filter.Selector = .{};
            var filtered = re.candidateLines(&selector, &input);
            var matcher: Matcher = .{ .re = &re };
            var locator: Locator = .init(&re);
            var expected = std.mem.splitScalar(u8, input[0 .. input.len - 1], '\n');
            var number: usize = 0;
            var candidate = filtered.nextNumbered();
            while (expected.next()) |line| {
                number += 1;
                const span = re.find(line);
                const found = span != null;
                try std.testing.expectEqual(found, matcher.matches(line));
                try std.testing.expectEqual(if (span) |m| m.start else null, locator.start(line));
                try std.testing.expectEqual(span, locator.find(line));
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

test "skipping repeated characters agrees with the first match" {
    var prng: std.Random.DefaultPrng = .init(99);
    const random = prng.random();
    const pieces = [_][]const u8{ "ab", "x9", "X", "q", " ", "é", "\xff", "\r", "................", "~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~" };
    for ([_][]const u8{
        "ab.*x[0-9]",    "a.*b.*x",    "^.*x9$",      "ab[^x]*q",
        "ab[^x]*é",
        "ab.*\\bx",      "(?R)ab.*x$", "(?i)AB.*X9",  "[^q]*q[^x]*x9",
        "ab(.*x|.*q)9?", "ab.*x.*ab",  "x[^ ]+ .*q$", "(?R)a.*(?m)^x",
        "ab[^\\xe9]*x",  ".*",         "q.*",         "ab.*[^a-z]x",
        "\\Bx.*\\B9",
    }) |pattern| {
        var re: Regex = .{};
        try re.compile(pattern, false);
        var matcher: Matcher = .{ .re = &re };
        var locator: Locator = .init(&re);
        for (0..3000) |_| {
            var buffer: [512]u8 = undefined;
            var len: usize = 0;
            for (0..random.uintLessThan(usize, 12)) |_| {
                const piece = pieces[random.uintLessThan(usize, pieces.len)];
                @memcpy(buffer[len..][0..piece.len], piece);
                len += piece.len;
            }
            const line = buffer[0..len];
            const span = re.find(line);
            try std.testing.expectEqual(span != null, matcher.matches(line));
            try std.testing.expectEqual(if (span) |m| m.start else null, locator.start(line));
            try std.testing.expectEqual(span, locator.find(line));
        }
    }
}

test "locating a match agrees with the first match after many failed starts" {
    var re: Regex = .{};
    const run_of_a: [600]u8 = @splat('a');
    const dashes: [300]u8 = @splat('-');
    for ([_]struct { []const u8, []const u8 }{
        .{ "a+b", &run_of_a ++ "cab" },
        .{ "[a-z]+=[0-9]", &dashes ++ "level=x ms=9" },
        .{ "(a|b)*c$", &run_of_a ++ "é" ++ &run_of_a ++ "c" },
        .{ "\\bms=", &dashes ++ "ams= ms=" },
        .{ "[a-z]+$", &run_of_a ++ "1" ++ &run_of_a ++ "-é-abc" },
        .{ "a[^b]*$", &run_of_a ++ "b" ++ &run_of_a },
    }) |case| {
        try re.compile(case[0], false);
        var locator: Locator = .init(&re);
        for (0..2) |_| try std.testing.expectEqual(re.find(case[1]).?, locator.find(case[1]).?);
    }
}

test "reading a line backward finds where the first match starts" {
    var prng: std.Random.DefaultPrng = .init(7);
    const random = prng.random();
    const pieces = [_][]const u8{ "a", "b", "ab", "x9", "_", " ", "-", "é", "\r", "\xff", "aaaaaaaa" };
    for ([_][]const u8{
        "\\w+$",          "[a-z]+[0-9]",   "\\b\\w",       "\\w\\b.*-",   "\\B[a-z]\\B",
        "(^|-)a",         "(a|b)*-?$",     "",             "$",           "a?",
        "(a?)*b",         "(a|ab)(b|-)*$", "[^a]+$",       ".-|b",        "(?R).+$",
        "(?R)(?m)^[a-z]", "(?Rm)[a-z]+$",  "(?m)[a-z]+$",  "(?i)[A-Z]+9", "(\\b|-)[^ ]*$",
        "[a-z]{2,4}[^a]", "(^|\\B)(a|$)",
        "[aé]+$",
        ".*?b$",          "(-|)(a|b|)$",   "(a|b)[a-z]*-", "[ab]+9",      "(^|\\b)[ab_]\\w* ",
        "(?i)(a|x)\\w*-", "(a|b).*9$",
    }) |pattern| {
        var re: Regex = .{};
        try re.compile(pattern, false);
        var locator: Locator = .init(&re);
        var backward: Backward = .{};
        var located: usize = 0;
        for (0..2000) |_| {
            var buffer: [128]u8 = undefined;
            var len: usize = 0;
            for (0..random.uintLessThan(usize, 14)) |_| {
                const piece = pieces[random.uintLessThan(usize, pieces.len)];
                @memcpy(buffer[len..][0..piece.len], piece);
                len += piece.len;
            }
            const line = buffer[0..len];
            const span = re.find(line);
            try std.testing.expectEqual(span, locator.find(line));
            const start = backward.leftmost(&re, line) orelse continue;
            try std.testing.expectEqual(if (span) |m| m.start else null, start);
            located += 1;
        }
        try std.testing.expect(located > 50);
    }
}

test "a match can only begin with its opening bytes" {
    var re: Regex = .{};
    for ([_]struct { []const u8, []const u8, []const u8 }{
        .{ "(a|b)[a-z]*=", "ab", "c=A\xc3" }, .{ "[aeiou]{2}", "aeiou", "bA1\xc3" },
        .{ "(\\b|-)a", "-a", "b\xc3" },       .{ "(^|x)(y|z)$", "xyz", "aw\xc3" },
        .{ "[^a]x", "bx\xc3\xff", "a" },
        .{ "(a|é)x", "a\xc3", "bx" },
        .{ "(?i)(a|1)", "aA1", "b2\xc3" },    .{ "\\d+", "0123456789", "a.\xc3" },
    }) |case| {
        try re.compile(case[0], false);
        const opening = re.openingBytes().?;
        for (case[1]) |c| try std.testing.expect(opening[c]);
        for (case[2]) |c| try std.testing.expect(!opening[c]);
    }
    for ([_][]const u8{ "(a|b)?", "(\\b|$)", "[a-z]*" }) |pattern| {
        try re.compile(pattern, false);
        try std.testing.expectEqual(null, re.openingBytes());
    }
}

test "a backward scan ends early only when the match must reach the end of the line" {
    var re: Regex = .{};
    for ([_]struct { []const u8, bool }{
        .{ "\\w+$", true },   .{ "[a-z]+[0-9]?$", true }, .{ "(a|b)$", true },        .{ "\\b[a-z]+$", true },
        .{ "[a-z]+", false }, .{ "(a|b$)", false },       .{ "(?Rm)[a-z]+$", false }, .{ "[a-z]\\b", false },
        .{ "a*", false },     .{ "[a-z]*$", true },       .{ "\\B", false },          .{ "([a-z]|$)+", false },
    }) |case| {
        try re.compile(case[0], false);
        try std.testing.expectEqual(case[1], Backward.endsEarly(&re));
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
