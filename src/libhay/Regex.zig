const Regex = @This();
const std = @import("std");
const literal = @import("literal.zig");
const Syntax = @import("RegexSyntax.zig");
const isWord = @import("ascii_class.zig").isWord;
const decode = Syntax.decode;
const Range = Syntax.Range;
pub const Filter = @import("RegexFilter.zig");
const States = @import("RegexStates.zig");
const Lanes = @import("RegexLanes.zig");
const Set = States.Set;
const State = States.State;
const Context = States.Context;

const max_len = @import("limits.zig").max_query_len;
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
after_prefix: u16 = 0,
ordered: Ordered = .{},
anchored: bool = false,
ascii_only: bool = true,
looks_behind: bool = false,
looks_ahead: bool = false,
fixed: enum { no, substring, suffix } = .no,
classes: [256]u8 = undefined,
class_count: u8 = 0,
filter: Filter = .{},
alternatives: ?literal.Alternatives = null,
literals: ?@import("LiteralSet.zig") = null,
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
    re.filter = .init(&expr.found.required, re.fold);
    re.nodes[expr.exit].next = try parser.emit(.accept, 0);
    if (expr.found.texts) |*texts| re.alternatives = re.exactAlternatives(texts);
    if (re.alternatives == null and re.ascii_only) re.literals = .init(pattern, ignore_case, re.len <= States.max_nodes);

    const start = re.nodes[re.start];
    re.anchored = start.op == .beginning;
    re.after_prefix = if (re.anchored) start.next else re.start;
    re.prefix_len = re.appendLiteral(&re.after_prefix, 0);
    const node = re.nodes[re.after_prefix];
    re.fixed = switch (node.op) {
        .accept => .substring,
        .end => if (re.nodes[node.next].op == .accept) .suffix else .no,
        else => .no,
    };
    if (re.prefix_len != 0 and node.op == .split) re.ordered = Ordered.compile(re);
    if (re.prefix_len != 0 and node.op == .class and re.ascii_only) re.filter.spaced = re.spacedPair();
    if (re.len <= States.max_nodes) re.classify();
}

fn appendLiteral(re: *Regex, at: *u16, offset: u16) u16 {
    var end = offset;
    while (end < re.prefix.len) {
        const node = re.nodes[at.*];
        if (node.op != .char or node.arg >= 128 or node.fold != re.fold) break;
        re.prefix[end] = @intCast(node.arg);
        end += 1;
        at.* = node.next;
    }
    return end;
}

fn spacedPair(re: *const Regex) ?literal.Spaced {
    var node = re.nodes[re.after_prefix];
    var distance = re.prefix_len;
    while (node.op == .class) : (node = re.nodes[node.next]) {
        if (node.consumes(re, 128)) return null;
        distance += 1;
    }
    if (node.op != .char) return null;
    var last: u8 = undefined;
    while (node.op == .char) : (node = re.nodes[node.next]) {
        if (node.arg >= 128) return null;
        last = @intCast(node.arg);
        distance += 1;
    }
    if (distance > Filter.Selector.sample_size) return null;
    return .{ .first_bytes = .{re.prefix[0]}, .last_bytes = .{last}, .distance = distance - 1, .fold = re.fold };
}

const Ordered = struct {
    ends: [4]u16 = undefined,
    count: u8 = 0,

    fn compile(re: *Regex) Ordered {
        var ordered: Ordered = .{};
        var at = re.after_prefix;
        var end = re.prefix_len;
        while (re.nodes[at].op == .split and ordered.count < ordered.ends.len) {
            const split = re.nodes[at];
            const gap = re.nodes[split.arg];
            if (gap.op != .any or gap.next != at) return .{};
            at = split.next;
            const next = re.appendLiteral(&at, end);
            if (next == end) return .{};
            end = next;
            ordered.ends[ordered.count] = end;
            ordered.count += 1;
        }
        return if (re.nodes[at].op == .accept) ordered else .{};
    }

    fn matches(re: *const Regex, line: []const u8, pos: usize) bool {
        var from = re.prefix_len;
        var rest = line[pos + from ..];
        for (re.ordered.ends[0..re.ordered.count]) |end| {
            const text = re.prefix[from..end];
            const hit = literal.first(rest, text, re.fold) orelse return false;
            rest = rest[hit + text.len ..];
            from = end;
        }
        return true;
    }
};

fn exactAlternatives(re: *const Regex, texts: *const Filter.Texts) ?literal.Alternatives {
    if (re.fold or !re.ascii_only or texts.count < 2) return null;
    for (re.nodes[0..re.len]) |node| switch (node.op) {
        .char, .class, .jump, .split, .accept => {},
        else => return null,
    };
    var strings: [literal.Choices.max_count][]const u8 = undefined;
    for (texts.items[0..texts.count], 0..) |*text, i| strings[i] = text.bytes[0..text.len];
    return .init(strings[0..texts.count]);
}

fn classify(re: *Regex) void {
    re.classes = @splat(0);
    re.class_count = 1;
    var members: [128]bool = undefined;
    if (re.looks_behind or re.looks_ahead) {
        for (&members, 0..) |*in, c| in.* = isWord(@intCast(c));
        re.splitClasses(&members);
        for (&members, 0..) |*in, c| in.* = c == '\r';
        re.splitClasses(&members);
    }
    for (re.nodes[0..re.len]) |node| switch (node.op) {
        .char, .any_except_cr, .class, .negated_class => {
            for (&members, 0..) |*in, c| in.* = node.consumes(re, @intCast(c));
            re.splitClasses(&members);
        },
        else => {},
    };
    @memset(re.classes[128..], re.class_count + 2);
}

fn splitClasses(re: *Regex, members: *const [128]bool) void {
    var ids: [2][128]?u8 = @splat(@splat(null));
    re.class_count = 0;
    for (re.classes[0..128], members) |*class, in| {
        const id = &ids[@intFromBool(in)][class.*];
        if (id.* == null) {
            id.* = re.class_count;
            re.class_count += 1;
        }
        class.* = id.*.?;
    }
}

pub fn wideColumn(re: *const Regex) usize {
    return re.class_count;
}

fn eofColumn(re: *const Regex) usize {
    return @as(usize, re.class_count) + 1;
}

fn columns(re: *const Regex) usize {
    return @as(usize, re.class_count) + 3;
}

const Parser = struct {
    re: *Regex,
    syntax: Syntax,

    const Fragment = struct { start: u16, exit: u16, nullable: bool, found: Filter.Found = .{} };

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
        var found = p.textsOf(p.re.nodes[id]);
        found.atom = switch (op) {
            .class => .fromRange(p.re.ranges[arg]),
            .char => if (arg < 128 and arg != '\n' and !std.ascii.isAlphabetic(@intCast(arg))) .{ .separator = @intCast(arg) } else .unknown,
            else => .unknown,
        };
        return .{ .start = id, .exit = id, .nullable = nullable, .found = found };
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
            const found = left.found.either(&right.found);
            left = .{ .start = split, .exit = join, .nullable = left.nullable or right.nullable, .found = found };
        }
        return left;
    }

    fn sequence(p: *Parser, depth: usize) Error!Fragment {
        var result: ?Fragment = null;
        var run_of_texts: Filter.Run = .{};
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
            run_of_texts.extend(&part.found, if (repeat) |r| r.min else 1, if (repeat) |r| r.max else 1);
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
        var seq = result orelse try p.single(.jump, 0);
        seq.found = run_of_texts.finish();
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

    fn textsOf(p: *const Parser, node: Node) Filter.Found {
        var texts: Filter.Texts = .none;
        switch (node.op) {
            .char => if (!texts.addCharacter(node.arg)) return .{},
            .class => for (p.re.ranges[node.arg..p.re.range_count]) |range| {
                if (range.class != null or range.high - range.low >= literal.Choices.max_count) return .{};
                for (range.low..range.high + 1) |c| if (!texts.addCharacter(@intCast(c))) return .{};
            },
            .any, .any_except_cr, .negated_class => return .{},
            else => texts = .nothing,
        }
        return .{ .texts = texts };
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
    var pending: Set = .empty;
    pending.set(re.start);
    var seen: Set = .empty;
    while (pending.toggleFirstSet()) |id| {
        seen.set(id);
        const node = re.nodes[id];
        switch (node.op) {
            .accept => return null,
            .split => if (!seen.isSet(node.arg)) pending.set(node.arg),
            .jump, .beginning, .end, .cr_beginning, .cr_end, .boundary, .nonboundary => {},
            .char, .any, .any_except_cr, .class, .negated_class => {
                for (bytes[0..128], 0..) |*possible, c| {
                    if (node.consumes(re, @intCast(c))) possible.* = true;
                }
                if (!re.ascii_only or node.consumes(re, Dfa.wide)) @memset(bytes[128..], true);
                continue;
            },
        }
        if (!seen.isSet(node.next)) pending.set(node.next);
    }
    return bytes;
}

pub const Matcher = struct {
    dfa: Dfa,
    lanes: Lanes,
    progress: Lanes.Progress,

    pub fn init(m: *Matcher, re: *const Regex) void {
        m.dfa.init(re, true);
        m.progress = .{};
    }

    pub fn matches(m: *Matcher, line: []const u8) bool {
        const re = m.dfa.re;
        const pos = re.prefixPosition(line) orelse return false;
        if (re.fixed != .no) return true;
        return m.matchesFrom(line, pos);
    }

    pub fn matchesFrom(m: *Matcher, line: []const u8, pos: usize) bool {
        const re = m.dfa.re;
        if (re.ordered.count != 0) return Ordered.matches(re, line, pos);
        if (m.dfa.prepare()) {
            if (m.dfa.search(line, pos)) |found| return found;
        }
        return re.run(line, pos) != null;
    }
};

pub fn fixedText(re: *const Regex) ?[]const u8 {
    if (re.fixed != .substring or re.anchored) return null;
    const text = re.prefix[0..re.prefix_len];
    return if (std.mem.findScalar(u8, text, '\n') == null) text else null;
}

pub fn candidateLines(matcher: *Matcher, selector: *Filter.Selector, data: []const u8) Filter.Lines {
    const re = matcher.dfa.re;
    if (re.fixedText()) |text| return .{ .data = data, .fixed = selector.fixed.lines(data, text, re.fold) };
    if (re.literals) |*set| return .{ .data = data, .literals = set };
    const probe = selector.choose(&re.filter, data, re.fold);
    var lines: Filter.Lines = .{ .data = data, .probe = probe, .selector = selector, .fold = re.fold };
    if (probe) |p| if (p.single()) |text| {
        lines.at_prefix = re.fixed == .no and !re.anchored and std.mem.eql(u8, text, re.prefix[0..re.prefix_len]);
    };
    if (probe == null) {
        if (Lanes.begin(&matcher.progress, data.len)) lines.matcher = matcher;
    } else if (re.alternatives) |*alternatives| {
        if (!alternatives.crowded(data)) lines.alternatives = alternatives;
    }
    return lines;
}

pub const Locator = struct {
    const backward_run = 32;
    const try_cost = 4;
    const Search = union(enum) { found: usize, none, unsure };

    matcher: Matcher,
    starts: Dfa,
    backward: Backward,
    backward_left: u8,
    opening: ?[256]bool,

    pub fn init(l: *Locator, re: *const Regex) void {
        l.matcher.init(re);
        l.matcher.progress.locating = true;
        l.starts.init(re, false);
        l.backward.init(re);
        l.backward_left = 0;
        l.opening = null;
    }

    fn prepare(l: *Locator) bool {
        const re = l.matcher.dfa.re;
        if (re.len > States.max_nodes) return false;
        if (!l.backward.ready and l.backward.prepare() and re.prefix_len == 0) {
            if (l.backward.ends_early) l.backward_left = backward_run;
            l.opening = re.openingBytes();
        }
        return true;
    }

    pub fn find(l: *Locator, line: []const u8) ?Match {
        const re = l.matcher.dfa.re;
        const pos = l.start(line) orelse return null;
        if (re.fixed != .no) return .{ .start = pos, .end = pos + re.prefix_len };
        return re.runFrom(line, pos, true);
    }

    pub fn start(l: *Locator, line: []const u8) ?usize {
        const re = l.matcher.dfa.re;
        if (re.fixed != .no) return re.prefixPosition(line);
        if (re.anchored) return if (l.matcher.matches(line)) 0 else null;
        if (re.ordered.count != 0) {
            const pos = re.prefixPosition(line) orelse return null;
            return if (Ordered.matches(re, line, pos)) pos else null;
        }
        if (l.prepare()) {
            if (l.backward_left == 0) switch (l.search(line, line.len)) {
                .found => |pos| return pos,
                .none => return null,
                .unsure => l.backward_left = backward_run,
            };
            if (l.backward.leftmost(line)) |found| {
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
        var budget = limit;
        var pos: usize = 0;
        while (l.starts.prepare()) {
            pos += l.nextStart(line[pos..]) orelse return .none;
            if (l.starts.search(line, pos) orelse return .unsure) return .{ .found = pos };
            if (pos == line.len) return .none;
            budget -|= line.len - pos - l.starts.unread + try_cost;
            if (budget == 0) return .unsure;
            pos += decode(line[pos..]).len;
        }
        return .unsure;
    }

    fn nextStart(l: *const Locator, rest: []const u8) ?usize {
        const re = l.matcher.dfa.re;
        if (re.prefix_len != 0) return literal.first(rest, re.prefix[0..re.prefix_len], re.fold);
        const opening = if (l.opening) |*bytes| bytes else return 0;
        for (rest, 0..) |c, i| if (opening[c]) return i;
        return null;
    }
};

pub const Dfa = struct {
    const wide = 128;
    const eof = 129;
    const max_stops = 3;
    const Loop = union(enum) {
        unknown,
        no,
        stops: struct { bytes: [max_stops]u8, non_ascii: bool },
    };
    const Next = union(enum) { matched, dead, restart, state: State };

    re: *const Regex,
    states: States,
    ready: bool,
    loops: [States.max_states]Loop,
    roots: std.enums.EnumArray(Context, u16),
    after_prefix: u16,
    gave_up: bool,
    floating: bool,
    unread: usize,
    walked: usize,
    version: usize,

    fn init(d: *Dfa, re: *const Regex, floating: bool) void {
        d.re = re;
        d.ready = false;
        d.after_prefix = 0;
        d.gave_up = false;
        d.floating = floating;
        d.unread = 0;
        d.walked = 0;
        d.version = 0;
    }

    pub fn prepare(d: *Dfa) bool {
        const re = d.re;
        if (re.len > States.max_nodes or d.gave_up) return false;
        if (!d.ready) {
            d.states.init(re.len, re.columns());
            d.addRoots();
            d.ready = true;
        }
        return true;
    }

    fn addRoots(d: *Dfa) void {
        const re = d.re;
        var root: State = .{};
        root.nodes.set(re.start);
        for (std.enums.values(Context)) |context| {
            root.context = context;
            d.roots.set(context, d.add(&root).?);
        }
        if (re.prefix_len == 0) return;
        root.context = .edge;
        for (re.prefix[0..re.prefix_len]) |c| root = d.follow(&root, c).state;
        d.after_prefix = d.add(&root).?;
    }

    fn add(d: *Dfa, state: *const State) ?u16 {
        const count = d.states.count;
        const id = d.states.add(state) orelse return null;
        if (d.states.count != count) d.loops[count] = .unknown;
        return id;
    }

    pub fn learn(d: *Dfa, line: []const u8) ?bool {
        if (!d.prepare()) return null;
        const re = d.re;
        const root = d.roots.get(.edge);
        var state = root;
        var pos: usize = 0;
        while (pos < line.len) {
            const ascii = line[pos] < wide;
            if (!ascii and !re.ascii_only) return null;
            const c = if (ascii) line[pos] else wide;
            const column = if (ascii) re.classes[c] else re.wideColumn();
            pos += if (ascii) 1 else decode(line[pos..]).len;
            var next = d.states.table[state + column];
            if (next == States.unknown) next = d.step(state, column, c) orelse return null;
            state = switch (next) {
                States.matched => return true,
                States.dead => return false,
                States.restart => root,
                else => next & ~@as(u16, States.flag),
            };
        }
        return d.endsMatched(d.states.index(state));
    }

    pub fn endsMatched(d: *Dfa, i: usize) bool {
        const state: u16 = @intCast(i << d.states.shift);
        const column = d.re.eofColumn();
        const next = d.states.table[state + column];
        return (if (next == States.unknown) d.step(state, column, eof).? else next) == States.matched;
    }

    fn step(d: *Dfa, from: u16, column: usize, c: u8) ?u16 {
        d.version += 1;
        d.states.steps += 1;
        const state = d.states.get(from);
        const next: u16 = switch (d.follow(&state, c)) {
            .matched => States.matched,
            .dead => States.dead,
            .restart => States.restart,
            .state => |wanted| d.add(&wanted) orelse {
                if (!d.states.worthKeeping()) {
                    d.gave_up = true;
                    return null;
                }
                d.states.clear();
                d.addRoots();
                return d.add(&wanted).?;
            },
        };
        const entry = &d.states.table[from + column];
        entry.* = next;
        if (next < States.unknown) {
            const loop = &d.loops[d.states.index(next)];
            if (next == from) {
                if (loop.* == .unknown) d.findLoop(next);
            } else if (loop.* == .stops) entry.* |= States.flag;
        }
        return next;
    }

    fn follow(d: *const Dfa, from: *const State, c: u8) Next {
        const re = d.re;
        const ends = c == eof;
        const boundary = (from.context == .word) != isWord(c);
        const floating = d.floating and !re.anchored;
        var pending = from.nodes;
        var seen: Set = .empty;
        var next: State = .{ .context = contextOf(re.looks_behind, c) };
        while (pending.toggleFirstSet()) |id| {
            seen.set(id);
            const node = re.nodes[id];
            switch (node.op) {
                .accept => return .matched,
                .jump => {},
                .split => if (!seen.isSet(node.arg)) pending.set(node.arg),
                .beginning => if (from.context != .edge) continue,
                .end => if (!ends) continue,
                .cr_beginning => if (from.context != .edge and from.context != .cr) continue,
                .cr_end => if (!ends and c != '\r') continue,
                .boundary, .nonboundary => if (boundary != (node.op == .boundary)) continue,
                .char, .any, .any_except_cr, .class, .negated_class => {
                    if (!ends and node.consumes(re, c)) next.nodes.set(node.next);
                    continue;
                },
            }
            if (!seen.isSet(node.next)) pending.set(node.next);
        }
        const restarts = floating and re.prefix_len != 0;
        const idle = next.nodes.findFirstSet() == null;
        if (ends or (idle and !floating)) return .dead;
        if (idle and restarts) return .restart;
        if (floating) next.nodes.set(re.start);
        return .{ .state = next };
    }

    fn findLoop(d: *Dfa, id: u16) void {
        const re = d.re;
        const loop = &d.loops[d.states.index(id)];
        loop.* = .no;
        const state = d.states.get(id);
        var stays: [wide + 1]?bool = @splat(null);
        var stops: [max_stops]u8 = undefined;
        var count: usize = 0;
        for (0..wide + 1) |i| {
            const c: u8 = @intCast(i);
            const same = &stays[if (c == wide) wide else re.classes[c]];
            if (same.* == null) same.* = switch (d.follow(&state, c)) {
                .state => |next| next.context == state.context and next.nodes.eql(state.nodes),
                else => false,
            };
            if (same.*.? or c == wide) continue;
            if (count == stops.len) return;
            stops[count] = c;
            count += 1;
        }
        if (count == 0) return;
        @memset(stops[count..], stops[0]);
        loop.* = .{ .stops = .{ .bytes = stops, .non_ascii = !re.ascii_only or !stays[wide].? } };
        const table = &d.states.table;
        for (table[0 .. @as(usize, d.states.count) << d.states.shift]) |*next| {
            if (next.* == id) next.* |= States.flag;
        }
        const row = table[id..][0 .. @as(usize, 1) << d.states.shift];
        for (row) |*next| if (next.* == id | States.flag) {
            next.* = id;
        };
    }

    fn skipLoop(d: *Dfa, state: u16, bytes: []const u8) []const u8 {
        const skipped = switch (d.loops[d.states.index(state)]) {
            .stops => |stops| literal.skipUntil(bytes, stops.bytes, stops.non_ascii),
            else => return bytes,
        };
        d.states.scanned += skipped;
        return bytes[skipped..];
    }

    fn search(d: *Dfa, line: []const u8, pos: usize) ?bool {
        const re = d.re;
        const table = &d.states.table;
        var state = if (re.prefix_len != 0)
            d.after_prefix
        else
            d.roots.get(if (pos == 0) .edge else contextOf(re.looks_behind, line[pos - 1]));
        var rest = d.skipLoop(state, line[pos + re.prefix_len ..]);
        while (rest.len != 0) {
            if (re.canceled) |flag| if (flag.load(.monotonic)) return false;
            const block = rest[0..@min(rest.len, 4096)];
            const at = for (block, 0..) |c, i| {
                const next = table[re.classes[c]..].ptr[state];
                if (next >= States.unknown) break i;
                state = next;
            } else {
                d.states.scanned += block.len;
                d.walked += block.len;
                rest = rest[block.len..];
                continue;
            };
            d.states.scanned += at + 1;
            d.walked += at + 1;
            d.unread = rest.len - at;
            const c = rest[at];
            const ascii = c < wide;
            if (!ascii and !re.ascii_only) return null;
            const column = if (ascii) re.classes[c] else re.wideColumn();
            const tail = rest[at + if (ascii) 1 else decode(rest[at..]).len ..];
            var next = table[state + column];
            if (next == States.unknown) next = d.step(state, column, if (ascii) c else wide) orelse return null;
            rest = tail;
            switch (next) {
                States.matched => return true,
                States.dead => return false,
                States.restart => {
                    const at_prefix = literal.first(tail, re.prefix[0..re.prefix_len], re.fold) orelse return false;
                    if (at_prefix < 16) table[state + column] = d.roots.get(.edge);
                    d.states.scanned += at_prefix;
                    state = d.after_prefix;
                    rest = d.skipLoop(state, tail[at_prefix + re.prefix_len ..]);
                },
                else => if (next & States.flag != 0) {
                    const target = next & ~@as(u16, States.flag);
                    rest = d.skipLoop(target, tail);
                    if (tail.len - rest.len < 8 and tail.len >= literal.width) table[state + column] = target;
                    state = target;
                } else {
                    state = next;
                },
            }
        }
        d.unread = 0;
        return d.endsMatched(d.states.index(state));
    }
};

fn contextOf(tracked: bool, c: u8) Context {
    if (!tracked) return .other;
    return if (isWord(c)) .word else if (c == '\r') .cr else .other;
}

const Backward = struct {
    const wide = Dfa.wide;
    const beginning = Dfa.eof;
    const no_edge = std.math.maxInt(u16);
    const Reach = struct { live: Set, leading: Set };

    re: *const Regex,
    states: States,
    ready: bool,
    entering: [States.max_nodes]u16,
    following: [2 * States.max_nodes]u16,
    gave_up: bool,
    ends_early: bool,

    fn init(b: *Backward, re: *const Regex) void {
        b.re = re;
        b.ready = false;
        b.gave_up = false;
        b.ends_early = false;
    }

    fn prepare(b: *Backward) bool {
        const re = b.re;
        if (re.len > States.max_nodes or b.gave_up) return false;
        if (b.ready) return true;
        @memset(b.entering[0..re.len], no_edge);
        for (re.nodes[0 .. re.len - 1], 0..) |node, id| {
            b.link(2 * id, node.next);
            if (node.op == .split) b.link(2 * id + 1, node.arg);
        }
        b.states.init(re.len, re.columns());
        _ = b.states.add(&.{ .context = .edge });
        b.ends_early = b.endsEarly();
        b.ready = true;
        return true;
    }

    fn link(b: *Backward, edge: usize, target: u21) void {
        b.following[edge] = b.entering[target];
        b.entering[target] = @intCast(edge);
    }

    fn endsEarly(b: *const Backward) bool {
        for ([_]Context{ .word, .cr, .other }) |after| {
            for ([_]u8{ beginning, 'a', '\r', ' ' }) |c| {
                const reach = b.reachable(&.{ .context = after }, c);
                if (reach.live.isSet(b.re.start) or reach.leading.findFirstSet() != null) return false;
            }
        }
        return true;
    }

    fn leftmost(b: *Backward, line: []const u8) ??usize {
        const re = b.re;
        if (!b.prepare()) return null;
        var best: ?usize = null;
        var state: u16 = 0;
        var pos = line.len;
        while (pos != 0) {
            const end = pos;
            pos -= 1;
            var c = line[pos];
            var column: usize = re.classes[c];
            if (c >= wide) {
                if (!re.ascii_only) return null;
                while (pos != 0 and line[pos] & 0xc0 == 0x80) pos -= 1;
                if (decode(line[pos..]).len != end - pos) return null;
                column = re.wideColumn();
                c = wide;
            }
            var next = b.states.table[state + column];
            if (next == States.unknown) next = b.step(state, column, c) orelse return null;
            if (next & States.flag != 0) best = end;
            state = next & ~@as(u16, States.flag);
            if (state == States.dead) return best;
        }
        b.states.scanned += line.len;
        const column = re.eofColumn();
        var next = b.states.table[state + column];
        if (next == States.unknown) next = b.step(state, column, beginning).?;
        return if (next & States.flag != 0) 0 else best;
    }

    fn step(b: *Backward, from: u16, column: usize, c: u8) ?u16 {
        const re = b.re;
        b.states.steps += 1;
        const state = b.states.get(from);
        var reach = b.reachable(&state, c);
        const starts: u16 = if (reach.live.isSet(re.start)) States.flag else 0;
        var next: State = .{ .context = contextOf(re.looks_ahead, c) };
        if (c != beginning) while (reach.leading.toggleFirstSet()) |id| {
            if (re.nodes[id].consumes(re, c)) next.nodes.set(id);
        };
        const ends = c == beginning or (b.ends_early and next.nodes.findFirstSet() == null);
        const id = if (ends) States.dead else b.states.add(&next) orelse {
            if (!b.states.worthKeeping()) {
                b.gave_up = true;
                return null;
            }
            b.states.clear();
            _ = b.states.add(&.{ .context = .edge });
            return b.states.add(&next).? | starts;
        };
        b.states.table[from + column] = id | starts;
        return id | starts;
    }

    fn reachable(b: *const Backward, from: *const State, c: u8) Reach {
        const re = b.re;
        const boundary = (from.context == .word) != isWord(c);
        var reach: Reach = .{ .live = from.nodes, .leading = .empty };
        reach.live.set(re.len - 1);
        var pending = reach.live;
        while (pending.toggleFirstSet()) |target| {
            var edge = b.entering[target];
            while (edge != no_edge) : (edge = b.following[edge]) {
                const id = edge / 2;
                const node = re.nodes[id];
                const holds = switch (node.op) {
                    .split, .jump => true,
                    .beginning => c == beginning,
                    .end => from.context == .edge,
                    .cr_beginning => c == beginning or c == '\r',
                    .cr_end => from.context == .edge or from.context == .cr,
                    .boundary, .nonboundary => boundary == (node.op == .boundary),
                    .char, .any, .any_except_cr, .class, .negated_class => {
                        reach.leading.set(id);
                        continue;
                    },
                    .accept => unreachable,
                };
                if (!holds or reach.live.isSet(id)) continue;
                reach.live.set(id);
                pending.set(id);
            }
        }
        return reach;
    }
};

fn run(re: *const Regex, line: []const u8, from: usize) ?Match {
    return re.runFrom(line, from, false);
}

fn runFrom(re: *const Regex, line: []const u8, from: usize, located: bool) ?Match {
    var lists: [2]List = .{ .{}, .{} };
    var current = &lists[0];
    var next = &lists[1];
    var seen: [max_nodes]usize = undefined;
    @memset(seen[0..re.len], std.math.maxInt(usize));
    var pending: [max_nodes]u16 = undefined;
    var best: ?Match = null;
    var pos = from;
    if (located) {
        current.add(re.after_prefix, from);
        pos += re.prefix_len;
    }
    var check_at = if (re.canceled == null) std.math.maxInt(usize) else from;
    while (true) {
        if (pos >= check_at) {
            if (re.canceled.?.load(.monotonic)) return null;
            check_at = pos +| 256;
        }
        if (!located and best == null and (!re.anchored or pos == 0)) current.add(re.start, pos);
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
        if (eof or (next.len == 0 and (best != null or re.anchored or located))) return best;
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
        var matcher: Matcher = undefined;
        matcher.init(&re);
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
        var matcher: Matcher = undefined;
        matcher.init(&re);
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
    var matcher: Matcher = undefined;
    matcher.init(&re);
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

test "spaced probes verify a mandatory ASCII class gap at every vector offset" {
    var re: Regex = .{};
    const wrong: [512][13]u8 = @splat("foo000000bar\n".*);
    for ([_]bool{ false, true }) |fold| {
        try re.compile("foo[0-9]{4}bar", fold);
        const pair = re.filter.spaced.?;
        try std.testing.expectEqual(9, pair.distance);
        var selector: Filter.Selector = .{};
        const probe = selector.choose(&re.filter, std.mem.asBytes(&wrong), fold).?;
        try std.testing.expect(probe.structure == .spaced);
        const wanted = if (fold) "Foo1234baR" else "foo1234bar";
        var data: [256]u8 = undefined;
        for (0..data.len - wanted.len + 1) |start| {
            @memset(&data, '.');
            @memcpy(data[start..][0..wanted.len], wanted);
            try std.testing.expectEqual(start, probe.find(&data, fold));
            try std.testing.expectEqual(start, probe.find(data[0 .. start + wanted.len], fold));
            try std.testing.expectEqual(null, probe.find(data[0 .. start + wanted.len - 1], fold));
        }
        var matcher: Matcher = undefined;
        matcher.init(&re);
        var lines = candidateLines(&matcher, &selector, "fooXXXXbar\nfoo000000bar\nfoo1234bar\n");
        const missed = lines.nextNumbered().?;
        try std.testing.expect(!lines.accepts(&matcher, missed));
        const hit = lines.nextNumbered().?;
        try std.testing.expect(lines.accepts(&matcher, hit));
        try std.testing.expectEqual(3, lines.number);
    }
}

test "spaced probes require fixed byte widths and mandatory literals" {
    var re: Regex = .{};
    for ([_][]const u8{
        "foo\\D{4}bar",
        "foo[\\W_]{2}bar",
        "foo\\d{1024}bar",
        "foo[^0-9]{4}bar",
        "foo.{4}bar",
        "foo[0-9]{3,4}bar",
        "foo[0-9]+bar",
        "foo[0-9]{4}(bar)?",
        "foo[é]{4}bar",
        "foo[0-9]{4}bar|baz",
    }) |pattern| {
        try re.compile(pattern, false);
        try std.testing.expectEqual(null, re.filter.spaced);
    }
    try re.compile("ERROR-[[:digit:]]{4}-timeout", false);
    try std.testing.expectEqual(17, re.filter.spaced.?.distance);
}

test "ordered literal searches preserve wildcard gaps and the first match span" {
    var re: Regex = .{};
    var matcher: Matcher = undefined;
    var locator: Locator = undefined;
    for ([_][]const u8{
        "ERROR.*connection.*timeout",
        "foo.*bar",
        "foo.*?bar",
        "foo.*bar.*?foo",
        "f.*o.*o.*b.*ar",
        "^foo.*bar",
        "aba.*aba",
        "foo.*foo.*foo",
        "(?i)FOO.*Bar",
    }) |pattern| {
        for ([_]bool{ false, true }) |fold| {
            try re.compile(pattern, fold);
            try std.testing.expect(re.ordered.count != 0);
            matcher.init(&re);
            locator.init(&re);
            for ([_][]const u8{
                "",
                "foobar",
                "fooabbar",
                "foofoofoo",
                "barfoo",
                "fooébar",
                "foo\xffbar",
                "FOOXXBAR",
                "ababa",
                "abaaba",
                "foo\rbar",
                "fooXbarYbar",
                "fooxfoobarybarfoo",
                "xxxfooXBARfoofoo",
                "timeout ERROR connection",
                "ERROR connection timeout timeout",
                "connection ERROR timeout",
                "error connection TIMEOUT",
            }) |line| {
                const expected = re.find(line);
                try std.testing.expectEqual(expected != null, matcher.matches(line));
                try std.testing.expectEqual(expected, locator.find(line));
            }
        }
    }
}

test "ordered literal searches leave non-wildcard gaps and optional texts to the matcher" {
    var re: Regex = .{};
    for ([_][]const u8{
        "x.*[z]",
        "foo.+bar",
        "foo.*bar$",
        "foo.*bar?",
        "(?:foo|bar).*baz",
        "(?R)foo.*bar",
        "(?i:foo).*bar",
        "foo.*(?:bar)?",
        "foo.*\\bbar",
        "foo.*bar.*baz.*qux.*quux.*fizz",
        "foo.*é",
        "foo.*",
    }) |pattern| {
        try re.compile(pattern, false);
        try std.testing.expectEqual(0, re.ordered.count);
    }
}

test "the prefilter can change required strings as the input changes" {
    var re: Regex = .{};
    try re.compile("svc-(0[0-9]|1[0-5]).*ms=[89][0-9]{2}", false);
    var selector: Filter.Selector = .{};
    const gap: [1024 * 1024]u8 = @splat('\n');
    const first = "svc-20 ms=100\nsvc-10 ms=900\n" ++ &gap;
    var matcher: Matcher = undefined;
    matcher.init(&re);
    var lines_a = candidateLines(&matcher, &selector, first);
    try std.testing.expectEqualStrings("svc-10 ms=900", lines_a.next().?);
    try std.testing.expect(lines_a.next() == null);
    const second = "ms=800\nms=900\nsvc-12 ms=833\n";
    var lines_b = candidateLines(&matcher, &selector, second);
    try std.testing.expectEqualStrings("svc-12 ms=833", lines_b.next().?);
    try std.testing.expect(lines_b.next() == null);
}

test "the prefilter switches back to the last byte when a shared prefix becomes common" {
    var re: Regex = .{};
    try re.compile("ms=(899|898|897)", false);
    var selector: Filter.Selector = .{};
    const common_end: [128 * 1024][8]u8 = @splat("ms=109 \n".*);
    const first = selector.choose(&re.filter, std.mem.asBytes(&common_end), false).?;
    try std.testing.expectEqual(2, first.choices.check_count);
    try std.testing.expectEqual(7, first.find("ms=109 ms=898", false));
    const common_start: [512][8]u8 = @splat("ms=890 \n".*);
    const second = selector.choose(&re.filter, std.mem.asBytes(&common_start), false).?;
    try std.testing.expectEqual(0, second.choices.check_count);
    try std.testing.expectEqual(7, second.find("ms=890 ms=897", false));
}

test "complete alternatives confirm lines until their byte pairs become common" {
    var re: Regex = .{};
    try re.compile("x=[89]|ms=[12]7", false);
    var matcher: Matcher = undefined;
    matcher.init(&re);
    var selector: Filter.Selector = .{};
    const data = "ms=31\ntrace=17\nms=37\nx=7\nms=27\ntrace=27 x=9\nskip\n";
    var lines = candidateLines(&matcher, &selector, data);
    try std.testing.expect(lines.confirmed());
    try std.testing.expectEqualStrings("ms=27", lines.nextNumbered().?);
    try std.testing.expectEqual(Match{ .start = 0, .end = 5 }, lines.exactSpan().?);
    try std.testing.expectEqual(5, lines.number);
    try std.testing.expectEqualStrings("trace=27 x=9", lines.nextNumbered().?);
    try std.testing.expectEqual(Match{ .start = 9, .end = 12 }, lines.exactSpan().?);
    try std.testing.expectEqual(6, lines.number);
    try std.testing.expect(lines.next() == null);

    const repeats: [200][6]u8 = @splat("m0007\n".*);
    const crowded = std.mem.asBytes(&repeats) ++ "trace=17\nms=17\n";
    var fallback = candidateLines(&matcher, &selector, crowded);
    try std.testing.expect(!fallback.confirmed());
    try std.testing.expectEqualStrings("trace=17", fallback.next().?);
    try std.testing.expectEqualStrings("ms=17", fallback.next().?);
    try std.testing.expect(fallback.next() == null);
    try std.testing.expect(candidateLines(&matcher, &selector, data).confirmed());
}

test "literal sets preserve regex branch priority, offsets and line numbers" {
    var re: Regex = .{};
    var prng: std.Random.DefaultPrng = .init(913419);
    const rng = prng.random();
    const alphabet = "abcAB_x[]@";
    const crowded: [1024]u8 = @splat('a');
    for ([_][]const u8{
        "abcd|abc|ab|aa|bc|ab",
        "aa|ab|abc|abcd|bc",
        "aabaaa|bbb|axx|xbb|aaaac|abba",
        "ab|abc|ba|bc|ca|cb|xx|aa|bb|cc|xa|xb|xc|ax|bx|cx|a_|b_|c_|x_|_a|_b|_c|_x|__|" ++ &@as([512]u8, @splat('z')),
        "abc|a@b|a_b|ba|aX|bca|ac|ab",
    }) |pattern| {
        for ([_]bool{ false, true }) |fold| {
            try re.compile(pattern, fold);
            const set = &re.literals.?;
            try std.testing.expectEqual(re.find(&crowded), set.find(&crowded));
            var matcher: Matcher = undefined;
            matcher.init(&re);
            var selector: Filter.Selector = .{};
            var data: [256]u8 = undefined;
            for (0..256) |n| {
                for (data[0..n]) |*byte| byte.* = alphabet[rng.uintLessThan(usize, alphabet.len)];
                data[n] = '\n';
                var lines = candidateLines(&matcher, &selector, data[0 .. n + 1]);
                const expected = re.find(data[0..n]);
                if (expected) |hit| {
                    try std.testing.expectEqualStrings(data[0..n], lines.nextNumbered().?);
                    try std.testing.expectEqual(hit, lines.exactSpan().?);
                    try std.testing.expectEqual(1, lines.number);
                }
                try std.testing.expect(lines.next() == null);
            }
        }
    }
    for ([_][]const u8{ "a|b$", "a\\|b", "|foo", "a||b", "foo|", "a|b.*", "a|[bc]", "a|(?i:b)", "a|猫" }) |pattern| {
        try re.compile(pattern, false);
        try std.testing.expect(re.literals == null);
    }
}

test "only complete case-sensitive alternatives can use two masked words" {
    var re: Regex = .{};
    for ([_][]const u8{
        "abc|xyz",       "abc|abcd",  "abc|wxyz|mnop", "abc|wxyz|wxab", "ab|wxyz",   "abc|wxyz12345",
        "abc|wxyz$",     "a^bc|wxyz", "abc|\\bwxyz",   "abc|wxy.z",     "ab+c|wxyz", "abc|wxyz|",
        "abc|(?i:wxyz)",
        "abc|wxyé",
    }) |pattern| {
        try re.compile(pattern, false);
        try std.testing.expect(re.alternatives == null);
    }
}

test "the prefilter joins text across groups, repeats and alternatives" {
    var re: Regex = .{};
    for ([_]struct { []const u8, []const []const u8 }{
        .{ "ms=(899|898|897)", &.{ "ms=899", "ms=898", "ms=897" } },
        .{ "req=0{5}", &.{"req=00000"} },
        .{ "\\bfoo\\b(bar)$", &.{"foobar"} },
        .{ "(foo.*|ba[rz].+|qux)x*", &.{ "foo", "bar", "baz", "qux" } },
        .{ "a+bcd", &.{"abcd"} },
        .{ "(ab){2,}c", &.{"abab"} },
        .{ "ssl-?3(\\.[0-9]+)?", &.{ "ssl3", "sl-3" } },
        .{ "a(?:bc|de)?f", &.{ "af", "ab", "ad" } },
        .{ "x[0-7]?yz", &.{"yz"} },
        .{ "a?b?", &.{} },
        .{ "a{20}bc", &.{"aaaaaaaaaaaaaaaa"} },
        .{ "level=(ERROR|WARN)", &.{ "level=ERRO", "level=WARN" } },
        .{ "(if|while|for|switch) \\(", &.{ "if (", "le (", "or (", "ch (" } },
        .{ "msg=é(mu|eta)", &.{ "msg=ému", "msg=éet" } },
        .{ "(?i)Error|WARN", &.{ "erro", "warn" } },
        .{ "a|", &.{} },
        .{ "a{0}", &.{} },
        .{ "x*|abc", &.{} },
        .{ "[^a]\\w", &.{} },
        .{ "[a-i]", &.{} },
        .{ "\\x{fffd}", &.{} },
        .{ "(a|b|c|d|e|f|g|h|i)", &.{} },
    }) |case| {
        try re.compile(case[0], false);
        try std.testing.expectEqual(case[1].len != 0, re.filter.count != 0);
        if (case[1].len == 0) continue;
        const probe = &re.filter.probes[0];
        try std.testing.expectEqual(case[1].len, probe.count);
        for (case[1], probe.texts[0..probe.count]) |text, *found| {
            try std.testing.expectEqualStrings(text, found[0..probe.len]);
        }
    }
}

test "the prefilter turns itself off when most lines have the required text" {
    var re: Regex = .{};
    try re.compile("ms=[0-9]+$", false);
    var data: [80 * 1024]u8 = undefined;
    for (0..data.len / 5) |i| @memcpy(data[5 * i ..][0..5], "ms=1\n");
    const crowded = data[0 .. data.len / 5 * 5];
    var selector: Filter.Selector = .{};
    var matcher: Matcher = undefined;
    matcher.init(&re);
    try std.testing.expectEqual(null, candidateLines(&matcher, &selector, crowded).probe);
    for (data.len / 25..data.len / 5) |i| @memcpy(data[5 * i ..][0..5], "xxxx\n");
    try std.testing.expect(candidateLines(&matcher, &selector, crowded).probe != null);
    try std.testing.expect(candidateLines(&matcher, &selector, "ms=1\nms=2\n").probe != null);
}

test "the prefilter picks whichever end of its texts is rarer" {
    for ([_]struct { []const u8, []const u8, []const u8 }{
        .{ "x=[89]|ms=[12]7", "host ms=551 trace\n", "host ms=172 trace\n" },
        .{ "[89]=x|[12]7=ms", "trace 551=ms host\n", "trace 217=ms host\n" },
    }) |case| {
        const pattern, const common, const wanted = case;
        var re: Regex = .{};
        try re.compile(pattern, false);
        var data: [200 * 18]u8 = undefined;
        for (0..200) |i| @memcpy(data[i * 18 ..][0..18], if (i == 150) wanted else common);
        var selector: Filter.Selector = .{};
        const probe = selector.choose(&re.filter, &data, re.fold) orelse return error.TestUnexpectedResult;
        const at = probe.find(&data, re.fold) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(150, at / 18);
    }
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
        "X\u{fffd}b",      "\\w{4}",                        "\\w{5}\\s+\\w{5}\\s+\\w{5}",  "\\d{3}\\s",
        " \\w{3,5} ",      "(?:\\w{3})?",                   "([a-z]{3})|X",                "\\w{3}.*\\d{4}",
    }) |pattern| {
        for ([_]bool{ false, true }) |fold| {
            var re: Regex = .{};
            try re.compile(pattern, fold);
            var selector: Filter.Selector = .{};
            var scanner: Matcher = undefined;
            scanner.init(&re);
            var filtered = candidateLines(&scanner, &selector, &input);
            var matcher: Matcher = undefined;
            matcher.init(&re);
            var locator: Locator = undefined;
            locator.init(&re);
            var expected = std.mem.splitScalar(u8, input[0 .. input.len - 1], '\n');
            var number: usize = 0;
            if (filtered.probe == null) {
                while (expected.next()) |line| {
                    number += 1;
                    if (re.find(line) == null) continue;
                    var found = filtered.nextNumbered().?;
                    while (!filtered.confirmed() and !matcher.matches(found)) found = filtered.nextNumbered().?;
                    try std.testing.expectEqual(number, filtered.number);
                    try std.testing.expectEqualSlices(u8, line, found);
                }
                while (filtered.nextNumbered()) |line| try std.testing.expect(!filtered.confirmed() and !matcher.matches(line));
                continue;
            }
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
        var matcher: Matcher = undefined;
        matcher.init(&re);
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
        var matcher: Matcher = undefined;
        matcher.init(&re);
        var locator: Locator = undefined;
        locator.init(&re);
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
        var locator: Locator = undefined;
        locator.init(&re);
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
        var locator: Locator = undefined;
        locator.init(&re);
        var backward: Backward = undefined;
        backward.init(&re);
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
            const start = backward.leftmost(line) orelse continue;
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
        var backward: Backward = undefined;
        backward.init(&re);
        try std.testing.expect(backward.prepare());
        try std.testing.expectEqual(case[1], backward.ends_early);
    }
}

test "ASCII regex transitions consume one code point across block boundaries" {
    var re: Regex = .{};
    const pad: [4095]u8 = @splat('a');
    try re.compile("^a+.b$", false);
    var matcher: Matcher = undefined;
    matcher.init(&re);
    try std.testing.expect(matcher.dfa.prepare());
    inline for (.{ "é", "猫", "🚀", "\xff" }) |char| {
        try std.testing.expect(matcher.dfa.search(&pad ++ char ++ "b", 0).?);
        try std.testing.expect(!matcher.dfa.search(&pad ++ char, 0).?);
    }
    try re.compile("^\\w\\b[^a-z]\\W\\D\\S$", true);
    matcher.init(&re);
    try std.testing.expect(matcher.dfa.prepare());
    try std.testing.expect(matcher.dfa.search("aé🚀猫\xff", 0).?);
    try std.testing.expect(!matcher.dfa.search("aA🚀猫\xff", 0).?);

    try re.compile("^[a-é]$", false);
    matcher.init(&re);
    try std.testing.expect(matcher.dfa.prepare());
    try std.testing.expect(matcher.dfa.search("猫", 0) == null);
    try std.testing.expect(!matcher.matches("猫"));
    try std.testing.expect(matcher.matches("é"));
}

test "boolean searches fall back on programs with too many steps" {
    var re: Regex = .{};
    try re.compile(".{600}b", false);
    var matcher: Matcher = undefined;
    matcher.init(&re);
    const dots: [600]u8 = @splat('.');
    try std.testing.expect(matcher.matches(&dots ++ "b"));
    try std.testing.expect(!matcher.matches("aaa"));
    try std.testing.expect(!matcher.dfa.ready);
}

test "patterns over 64 steps use the automaton" {
    var re: Regex = .{};
    const words = "(alpha|beta|gamma|delta|epsilon|zeta|eta|theta|iota|kappa|lambda|mu|nu|xi|omicron|sigma)";
    for ([_][]const u8{ words ++ "$", "^" ++ words, "\\b" ++ words ++ "\\b", words ++ "-[0-9]{20,30}x" }) |pattern| {
        try re.compile(pattern, false);
        try std.testing.expect(re.len > 64);
        var locator: Locator = undefined;
        locator.init(&re);
        for ([_][]const u8{
            "level=x msg=lambda", "beta=1", "alphabet eta", "omicron-0123456789012345678901234x", "xi-01234567890123456789", "nothing", "",
        }) |line| {
            const span = re.find(line);
            try std.testing.expectEqual(span != null, locator.matcher.matches(line));
            try std.testing.expectEqual(span, locator.find(line));
        }
        try std.testing.expect(locator.matcher.dfa.ready and !locator.matcher.dfa.gave_up);
    }
}

test "a full state table is reused until states cost more than they save" {
    var prng: std.Random.DefaultPrng = .init(5);
    const random = prng.random();
    var re: Regex = .{};
    try re.compile("a[ab]{14}[xy]", false);
    var renewed: Matcher = undefined;
    renewed.init(&re);
    var strict: Matcher = undefined;
    strict.init(&re);
    var renewals: usize = 0;
    try std.testing.expect(renewed.dfa.prepare());
    for (0..1000) |i| {
        var line: [64]u8 = undefined;
        for (&line) |*c| c.* = "ab"[random.uintLessThan(usize, 2)];
        if (i % 3 == 0) line[random.uintLessThan(usize, line.len)] = 'x';
        const expected = re.find(&line) != null;
        renewed.dfa.states.scanned += 1 << 20;
        const before = renewed.dfa.states.count;
        try std.testing.expectEqual(expected, renewed.matches(&line));
        try std.testing.expectEqual(expected, strict.matches(&line));
        renewals += @intFromBool(renewed.dfa.states.count < before);
    }
    try std.testing.expect(!renewed.dfa.gave_up and renewals != 0);
    try std.testing.expect(strict.dfa.gave_up);
}

test "reading several lines at once finds the same lines in the same order" {
    var prng: std.Random.DefaultPrng = .init(17);
    const random = prng.random();
    const data = try std.testing.allocator.alloc(u8, 400 * 1024);
    defer std.testing.allocator.free(data);
    const pieces = [_][]const u8{ "a", "b", "ab", "x9", "_", " ", "-", "foo", "12", "\n", "\n", "\r", "aaaaaaaaaaaaaaaaaaaaaaaaaa" };
    for ([_]struct { usize, []const []const u8 }{
        .{ 0, &.{} },
        .{ 300, &.{ "é", "猫", "🚀" } },
        .{ 3000, &.{ "é", "\xff", "\xe7\x8c", "\xa9" } },
        .{ 90_000, &.{"é"} },
    }) |case| {
        const rare, const others = case;
        var len: usize = 0;
        while (len < data.len) {
            const odd = rare != 0 and random.uintLessThan(usize, rare) == 0;
            const choices = if (odd) others else &pieces;
            const piece = choices[random.uintLessThan(usize, choices.len)];
            const n = @min(piece.len, data.len - len);
            @memcpy(data[len..][0..n], piece[0..n]);
            len += n;
            if (odd and rare > 10_000) {
                const long = @min(100_000, data.len - len);
                @memset(data[len..][0..long], 'a');
                len += long;
            }
        }
        data[data.len - 1] = '\n';
        for ([_][]const u8{
            "\\w+\\s\\w+\\d", "[ab]+$", "^[^x]*$", "(a|b|foo)(_|-)\\d", "\\b\\w{3}\\b", "^$", "[ab].{10}[_-]$", "[^a]\\d+[^b]", "(?R)\\w$", "[ax-z]\\d\\W",
            "[é_]\\d",
            "^\\s",
        }) |pattern| {
            var re: Regex = .{};
            try re.compile(pattern, false);
            var matcher: Matcher = undefined;
            matcher.init(&re);
            var checker: Matcher = undefined;
            checker.init(&re);
            matcher.progress.mode = .lanes;
            for ([_][]const u8{ data, data[data.len - 5000 ..], data[data.len - 1 ..] }) |part| {
                _ = Lanes.begin(&matcher.progress, 0);
                var lines: Filter.Lines = .{ .data = part, .matcher = &matcher };
                var expected = std.mem.splitScalar(u8, part[0 .. part.len - 1], '\n');
                var number: usize = 0;
                var found = lines.nextNumbered();
                while (expected.next()) |line| {
                    number += 1;
                    while (found != null and !lines.confirmed() and !checker.matches(found.?)) found = lines.nextNumbered();
                    if (!checker.matches(line)) continue;
                    try std.testing.expectEqual(number, lines.number);
                    try std.testing.expectEqual(line.ptr, found.?.ptr);
                    try std.testing.expectEqual(line.len, found.?.len);
                    found = lines.nextNumbered();
                }
                while (found != null and !lines.confirmed() and !checker.matches(found.?)) found = lines.nextNumbered();
                try std.testing.expectEqual(null, found);
            }
        }
    }
}

test "exact block offsets respect case, line boundaries and anchors" {
    const data = "\nfoo Foo foo\nfoofoo\nxfoo\nfoo\nFOO\n";
    var re: Regex = .{};
    for ([_][]const u8{ "foo", "^foo", "foo$", "^foo$", "foo\\n", "foo.*?o", "foo.*o", "foo|foobar", "$" }) |pattern| {
        try re.compile(pattern, true);
        var selector: Filter.Selector = .{};
        var locator: Locator = undefined;
        locator.init(&re);
        var lines = candidateLines(&locator.matcher, &selector, data);
        while (lines.nextNumbered()) |line| {
            const span = lines.exactSpan() orelse locator.find(line);
            try std.testing.expectEqual(re.find(line), span);
        }
    }
}

test "matching from a known prefix agrees with a full match" {
    var prng: std.Random.DefaultPrng = .init(0x9f1);
    const rand = prng.random();
    var data: [48 << 10]u8 = undefined;
    for (&data) |*b| b.* = "abcfox 7.\n"[rand.uintLessThan(usize, 10)];
    for ([_]usize{ 40, 400, 4000 }) |spacing| {
        for (0..data.len / spacing) |_| {
            const text = ([_][]const u8{ "struct a *b =", "struct  f", "structstruct a", "STRUCT x *c=" })[rand.uintLessThan(usize, 4)];
            @memcpy(data[rand.uintLessThan(usize, data.len - text.len)..][0..text.len], text);
        }
        data[data.len - 1] = '\n';
        for ([_][]const u8{ "struct\\s+\\w+\\s+\\*\\w+\\s*=", "struct\\s\\w+$", "^struct\\s", "struct.*struct \\w", "[a-c]+7\\.", "x?struct\\b" }) |pattern| {
            for ([_]bool{ false, true }) |fold| {
                var re: Regex = .{};
                try re.compile(pattern, fold);
                var selector: Filter.Selector = .{};
                var matcher: Matcher = undefined;
                matcher.init(&re);
                var lines = candidateLines(&matcher, &selector, &data);
                var expected = std.mem.splitScalar(u8, data[0 .. data.len - 1], '\n');
                while (lines.next()) |line| {
                    if (!lines.accepts(&matcher, line)) continue;
                    while (expected.next()) |candidate| {
                        if (re.find(candidate) == null) continue;
                        try std.testing.expectEqual(candidate.ptr, line.ptr);
                        try std.testing.expectEqual(candidate.len, line.len);
                        break;
                    } else return error.TestUnexpectedResult;
                }
                while (expected.next()) |candidate| try std.testing.expectEqual(null, re.find(candidate));
            }
        }
    }
}

test "dense probe decisions expire and a new dense block can stop probing" {
    var re: Regex = .{};
    try re.compile("ms=[0-9]+$", false);
    const dense: [64][5]u8 = @splat("ms=1\n".*);
    var selector: Filter.Selector = .{};
    var matcher: Matcher = undefined;
    matcher.init(&re);
    const sample = std.mem.asBytes(&dense);
    try std.testing.expect(candidateLines(&matcher, &selector, sample).probe == null);
    try std.testing.expect(candidateLines(&matcher, &selector, "skip\n").probe == null);
    const sparse: [4096][9]u8 = @splat("abcdefgh\n".*);
    try std.testing.expect(candidateLines(&matcher, &selector, std.mem.asBytes(&sparse)).probe != null);
    var lines = candidateLines(&matcher, &selector, sample);
    var count: usize = 0;
    while (lines.nextNumbered()) |line| {
        try std.testing.expect(matcher.matches(line));
        count += 1;
    }
    try std.testing.expectEqual(dense.len, count);
    try std.testing.expect(lines.probe == null);
    try std.testing.expectEqual(0, selector.remaining);
}

test "class probes count required runs on the same line at every vector offset" {
    var re: Regex = .{};
    try re.compile("\\w{5}\\s+\\w{5}\\s+\\w{5}\\s+\\w{5}\\s+\\w{5}", false);
    const words = re.filter.class_run.?;
    try std.testing.expectEqual(3, words.count);
    try std.testing.expectEqual(null, words.find(" first world \n hello world \n"));
    const text = "first\tHello  A_1xB\x0bThird\x0cfinal";
    var data: [256]u8 = undefined;
    for (0..data.len - text.len + 1) |i| {
        @memset(&data, '.');
        @memcpy(data[i..][0..text.len], text);
        try std.testing.expectEqual(i + 5, words.find(&data));
        try std.testing.expectEqual(i + 5, words.find(data[0 .. i + text.len]));
    }
    try re.compile("\\d{4}-\\d{2}", false);
    const digits = re.filter.class_run.?;
    try std.testing.expectEqual(null, digits.find("1234\n-567\n"));
    for (0..data.len - 6) |i| {
        @memset(&data, '.');
        @memcpy(data[i..][0..7], "2026-03");
        try std.testing.expectEqual(i, digits.find(&data));
        try std.testing.expectEqual(i, digits.find(data[0 .. i + 5]));
    }
}

test "class probes respect branches, optional groups, variable lengths and dense samples" {
    var re: Regex = .{};
    for ([_][]const u8{ "(?:\\d{4})?x", "(?:\\w{3})*y", "x|\\w{5}", "[^a-z]{3}", "[a-zé]{3}", "\\D{3}" }) |pattern| {
        try re.compile(pattern, false);
        try std.testing.expectEqual(null, re.filter.class_run);
    }
    try re.compile(":\\d{3,5}-", false);
    try std.testing.expectEqual(1, re.filter.class_run.?.find("x:12345-"));
    try re.compile("(?:\\w{3})", false);
    var selector: Filter.Selector = .{};
    const common: [512][4]u8 = @splat("abc\n".*);
    try std.testing.expectEqual(null, selector.choose(&re.filter, std.mem.asBytes(&common), false));
    const rare: [65536]u8 = @splat('\n');
    const chosen = selector.choose(&re.filter, &rare, false).?;
    try std.testing.expect(chosen.structure == .class_run);
    try std.testing.expectEqual(2, chosen.find("..ABC", false));
}

test "sampling picks the rarer of a short digit run and a longer run" {
    var re: Regex = .{};
    const stamps: [512][16]u8 = @splat("12:34:56 id=789\n".*);
    const numbers: [512][16]u8 = @splat("at: 1234567 ms:\n".*);
    for ([_][]const u8{
        "\\d{2}:\\d{2}:\\d{2}.*\\s\\d{6}",
        "(?:\\d{2}:\\d{2}:\\d{2}).*(\\s\\d{6})",
    }) |pattern| {
        try re.compile(pattern, false);
        for ([_]struct { []const u8, u8 }{
            .{ std.mem.asBytes(&stamps), 6 },
            .{ std.mem.asBytes(&numbers), 2 },
        }) |case| {
            var selector: Filter.Selector = .{};
            const probe = selector.choose(&re.filter, case[0], false) orelse return error.TestUnexpectedResult;
            try std.testing.expectEqual(case[1], probe.structure.class_run.len);
        }
    }
}

test "learned bytes in a required literal still need full regex verification" {
    var re: Regex = .{};
    try re.compile("abcde[0-9]", true);
    const near: [2048][7]u8 = @splat("aXcde1\n".*);
    const data = std.mem.asBytes(&near) ++ "abcdeX\nAbCdE5\n";
    var matcher: Matcher = undefined;
    matcher.init(&re);
    var selector: Filter.Selector = .{};
    var lines = candidateLines(&matcher, &selector, data);
    try std.testing.expect(selector.adaptive);
    const first = lines.next().?;
    try std.testing.expect(selector.fixed.count != 0);
    try std.testing.expect(!lines.confirmed());
    try std.testing.expectEqualStrings("abcdeX", first);
    try std.testing.expectEqual(null, re.find(first));
    const second = lines.next().?;
    try std.testing.expectEqualStrings("AbCdE5", second);
    try std.testing.expect(re.find(second) != null);
    try std.testing.expect(lines.next() == null);

    const next: [1024][8]u8 = @splat(".....X.\n".*);
    const buffer = std.mem.asBytes(&next) ++ "aBcDe2\n";
    const probe = selector.choose(&re.filter, buffer, re.fold).?;
    try std.testing.expectEqual(0, selector.fixed.count);
    try std.testing.expectEqual(buffer.len - 7, selector.find(probe, buffer, re.fold));
    try std.testing.expectEqual(buffer.len - 7, probe.find(buffer, re.fold));
}
