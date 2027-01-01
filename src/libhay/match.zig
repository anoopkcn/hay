//! The fuzzy matcher: query parsing, the reject scan and the scoring passes.
//!
//! Scoring follows fzf's model: a score per matched character, bonuses at
//! word starts and for consecutive characters, and affine gap penalties. The
//! scoring pass is a dynamic program computed one row per term character,
//! with the columns of a row computed in parallel, in the style of frizbee.

const std = @import("std");
const assert = std.debug.assert;
const literal = @import("literal.zig");
pub const Regex = @import("Regex.zig");

pub const pad = 64;
pub const max_term_len = 64;
pub const max_terms = 8;

/// Lines whose match window is wider than this, or needs more cells than
/// `max_cells`, are scored greedily instead of with the dynamic program.
pub const max_window = 2048;
pub const max_cells = 32768;

const score_match = 16;
const gap_start = 3;
const gap_extend = 1;
const bonus_boundary = 8;
const bonus_boundary_white = 10;
const bonus_boundary_delim = 9;
const bonus_camel = 7;
const bonus_non_word = 8;
const bonus_consecutive = 4;
const max_bonus = bonus_boundary_white;

/// Bytes the target compares with one instruction.
const native_len = std.simd.suggestVectorLength(u8) orelse 16;
/// Bytes the reject scan compares per step. Two registers per step measured
/// faster than one, by up to 22% with NEON and up to 8% with AVX2, because
/// the scan branches half as often. `pad` caps it, which leaves AVX-512 at
/// one register.
const scan_len = @min(2 * native_len, pad);

const Bytes = @Vector(native_len, u8);
const Scan = @Vector(scan_len, u8);
const ScanMask = @Int(.unsigned, scan_len);

comptime {
    assert(pad >= scan_len);
    // The scalar pass stores columns, and the wide rows store scores, in 16 bits.
    assert(max_window <= std.math.maxInt(u16));
    assert(maxTermScore(max_term_len, max_bonus) <= std.math.maxInt(u16));
}

const Class = enum(u3) {
    white,
    non_word,
    delim,
    lower,
    upper,
    /// A byte of a multi-byte UTF-8 character, which counts as part of a word.
    letter,
    digit,

    const count = std.enums.values(Class).len;

    const table: [256]Class = blk: {
        var t: [256]Class = undefined;
        for (&t, 0..) |*class, c| class.* = switch (c) {
            'a'...'z' => .lower,
            'A'...'Z' => .upper,
            '0'...'9' => .digit,
            ' ', '\t', '\n', 0x0b, 0x0c, '\r' => .white,
            '/', ',', ':', ';', '|' => .delim,
            0x80...0xff => .letter,
            else => .non_word,
        };
        break :blk t;
    };

    fn of(c: u8) Class {
        return table[c];
    }
};

/// The bonus for matching a character of class `cur` that follows one of
/// class `prev`.
fn bonusFor(prev: Class, cur: Class) u8 {
    if (cur != .white) switch (prev) {
        .white => return bonus_boundary_white,
        .delim => return bonus_boundary_delim,
        .non_word => return bonus_boundary,
        else => {},
    };
    const camel = prev == .lower and cur == .upper;
    const number = prev != .digit and cur == .digit;
    if (camel or number) return bonus_camel;
    return switch (cur) {
        .non_word, .delim => bonus_non_word,
        .white => bonus_boundary_white,
        else => 0,
    };
}

/// `bonusFor` for every pair of classes, indexed by the previous class,
/// then the current one.
const bonus_table: [Class.count][Class.count]u8 = blk: {
    var t: [Class.count][Class.count]u8 = undefined;
    for (std.enums.values(Class)) |prev| {
        for (std.enums.values(Class)) |cur| {
            t[@backingInt(prev)][@backingInt(cur)] = bonusFor(prev, cur);
        }
    }
    break :blk t;
};

/// The bonus for matching the character at `i`. The start of the line counts
/// as following whitespace.
fn bonusAt(hay: []const u8, i: usize) u8 {
    const prev: Class = if (i == 0) .white else .of(hay[i - 1]);
    return bonus_table[@backingInt(prev)][@backingInt(Class.of(hay[i]))];
}

/// The mask bit that all whitespace shares. `upperBound` relies on it.
const white_bit = 40;

/// Maps a byte to its bit in a line mask. Letters fold to one bit per letter,
/// so the mask serves both case-sensitive and case-insensitive terms.
const mask_bits: [256]u6 = blk: {
    var t: [256]u6 = undefined;
    for (&t, 0..) |*bit, c| bit.* = switch (c) {
        'a'...'z' => c - 'a',
        'A'...'Z' => c - 'A',
        '0'...'9' => 26 + (c - '0'),
        '/' => 36,
        '.' => 37,
        '_' => 38,
        '-' => 39,
        ' ', '\t', 0x0b, 0x0c, '\r' => white_bit,
        0x80...0xff => 41 + (c & 7),
        else => 49 + (c % 15),
    };
    break :blk t;
};

/// A 64-bit summary of which characters a line contains. A line can match a
/// query only if it has every bit of the query's mask.
pub fn lineMask(line: []const u8) u64 {
    var mask: u64 = 0;
    for (line) |c| mask |= @as(u64, 1) << mask_bits[c];
    return mask;
}

pub const Term = struct {
    len: u8 = 0,
    case_sensitive: bool = false,
    continuations: u64 = 0,
    /// The characters to match, lowercased unless the term is case sensitive.
    chars: [max_term_len]u8 = undefined,
    /// 0x20 where a line byte must be lowercased before the comparison.
    fold: [max_term_len]u8 = undefined,

    /// Matching is smart case: a term with an uppercase letter is case
    /// sensitive. Characters beyond `max_term_len` are ignored.
    pub fn init(text: []const u8) Term {
        var t: Term = .{};
        const kept = text[0..@min(text.len, max_term_len)];
        for (kept) |c| {
            assert(c != 0);
            if (std.ascii.isUpper(c)) t.case_sensitive = true;
        }
        for (kept, t.chars[0..kept.len], t.fold[0..kept.len]) |c, *char, *fold| {
            char.* = c;
            fold.* = if (!t.case_sensitive and std.ascii.isLower(c)) 0x20 else 0;
        }
        t.len = @intCast(kept.len);
        var i: usize = 0;
        while (i < kept.len) {
            const len = std.unicode.utf8ByteSequenceLength(kept[i]) catch 1;
            if (len > 1 and i + len <= kept.len and std.unicode.utf8ValidateSlice(kept[i..][0..len])) {
                for (i + 1..i + len) |j| t.continuations |= @as(u64, 1) << @intCast(j);
                i += len;
            } else i += 1;
        }
        return t;
    }

    fn continues(t: *const Term, i: usize) bool {
        return (t.continuations >> @intCast(i)) & 1 != 0;
    }

    fn nextCharacter(t: *const Term, start: usize) usize {
        const following = (t.continuations >> 1) >> @intCast(start);
        return start + 1 + @ctz(~following);
    }

    fn previousCharacter(t: *const Term, end: usize) usize {
        const preceding = t.continuations << @intCast(max_term_len - end);
        return end - 1 - @clz(~preceding);
    }

    pub fn slice(t: *const Term) []const u8 {
        return t.chars[0..t.len];
    }

    /// Whether the line byte `c` matches character `i` of the term.
    pub fn eql(t: *const Term, i: usize, c: u8) bool {
        return (c | t.fold[i]) == t.chars[i];
    }
};

pub const Kind = enum { fuzzy, literal, regex };

pub const Options = struct {
    kind: Kind = .fuzzy,
    ignore_case: bool = false,
    history: bool = false,
    content: bool = false,

    pub fn parse(options: Options, text: []const u8, program: *Regex) Query.Error!Query {
        if (options.kind == .regex and text.len != 0) {
            try program.compile(text, options.ignore_case);
            return .{ .regex = program, .content = options.content };
        }
        if (options.kind == .literal) return .{
            .literal_text = text,
            .ignore_case = options.ignore_case,
            .mask = lineMask(text),
            .content = options.content,
        };
        return Query.parseFuzzy(text, options, true);
    }
};

pub const Query = struct {
    literal_text: ?[]const u8 = null,
    regex: ?*const Regex = null,
    ignore_case: bool = false,
    terms: [max_terms]Term = undefined,
    len: usize = 0,
    /// The union of the mask bits of every term character.
    mask: u64 = 0,
    /// Ranks for shell history: no line gets the file name bonus, and a
    /// search breaks ties by input order alone, whatever the lengths.
    history: bool = false,
    content: bool = false,

    pub const Error = Regex.Error || error{ TooManyTerms, TermTooLong };

    pub fn errorMessage(err: Error) []const u8 {
        return switch (err) {
            error.TooManyTerms => std.fmt.comptimePrint("A query can contain at most {d} terms.", .{max_terms}),
            error.TermTooLong => std.fmt.comptimePrint("Each term can contain at most {d} bytes.", .{max_term_len}),
            else => |e| Regex.errorMessage(e),
        };
    }

    pub fn parseChecked(text: []const u8) Error!Query {
        return parseFuzzy(text, .{}, true);
    }

    /// Splits `text` on spaces into terms, longest first, so that the term
    /// most likely to reject a line is tried first. Terms beyond `max_terms`
    /// are ignored.
    pub fn parse(text: []const u8) Query {
        return parseFuzzy(text, .{}, false) catch unreachable;
    }

    fn parseFuzzy(text: []const u8, options: Options, comptime checked: bool) Error!Query {
        var q: Query = .{ .content = options.content, .history = options.history };
        var tokens = std.mem.tokenizeScalar(u8, text, ' ');
        while (tokens.next()) |token| {
            if (q.len == max_terms) {
                if (checked) return error.TooManyTerms;
                break;
            }
            if (checked and token.len > max_term_len) return error.TermTooLong;
            var buf: [max_term_len]u8 = undefined;
            q.terms[q.len] = .init(if (options.ignore_case) std.ascii.lowerString(&buf, token) else token);
            q.mask |= lineMask(q.terms[q.len].slice());
            q.len += 1;
        }
        std.mem.sort(Term, q.terms[0..q.len], {}, struct {
            fn longer(_: void, a: Term, b: Term) bool {
                return a.len > b.len;
            }
        }.longer);
        return q;
    }

    pub fn slice(q: *const Query) []const Term {
        return q.terms[0..q.len];
    }

    pub fn isEmpty(q: *const Query) bool {
        if (q.literal_text) |text| return text.len == 0;
        return q.regex == null and q.len == 0;
    }

    pub fn isRanked(q: *const Query) bool {
        return q.len != 0;
    }

    pub fn hasFuzzyMatch(q: *const Query, bytes: []const u8) bool {
        assert(q.isRanked());
        const longest = &q.terms[0];
        var rest = bytes;
        var span: Span = undefined;
        while (locateTerm(longest, rest, &span)) {
            const last = span.first[longest.len - 1];
            const start = literal.afterLastNewline(rest[0..last]);
            if (start > span.first[0]) {
                rest = rest[start..];
                continue;
            }
            if (q.len == 1) return true;
            const end = std.mem.findScalarPos(u8, rest, last, '\n') orelse rest.len;
            for (q.slice()[1..]) |*term| {
                if (!locateTerm(term, rest[start..end], &span)) break;
            } else return true;
            if (end == rest.len) break;
            rest = rest[end + 1 ..];
        }
        return false;
    }

    pub fn hasLiteralFilter(q: *const Query) bool {
        return if (q.regex) |re| re.literals != null or re.filter.count != 0 else q.literal_text != null and !q.isEmpty();
    }

    pub fn candidateLines(matcher: ?*Regex.Matcher, selector: *Regex.Filter.Selector, data: []const u8) Regex.Filter.Lines {
        return if (matcher) |m| Regex.candidateLines(m, selector, data) else .{ .data = data };
    }

    pub fn regexMatcher(q: *const Query, matcher: *Regex.Matcher) ?*Regex.Matcher {
        matcher.init(q.regex orelse return null);
        return matcher;
    }

    pub fn findRange(q: *const Query, line: []const u8) ?Regex.Match {
        if (q.regex) |re| return re.find(line);
        const text = q.literal_text orelse "";
        if (text.len == 0) return .{ .start = 0, .end = 0 };
        const at = literal.first(line, text, q.ignore_case) orelse return null;
        return .{ .start = at, .end = at + text.len };
    }
};

/// Where a term can match in a line: `first[i]` is the earliest position of
/// term character `i` in any match, `last[i]` is the latest, and `end` is one
/// past the last position the final character can take. The reject scan fills
/// `first`. The rest is found only for the lines that get bounded or scored.
const Span = struct {
    first: [max_term_len]u32 = undefined,
    last: [max_term_len]u32 = undefined,
    end: u32 = 0,

    fn unique(self: *const Span, t: *const Term) bool {
        return t.continuations != 0 and std.mem.eql(u32, self.first[0..t.len], self.last[0..t.len]);
    }
};

fn loadBytes(comptime len: usize, bytes: []const u8) @Vector(len, u8) {
    if (bytes.len >= len) return bytes[0..len].*;
    var tail: [len]u8 = @splat(0);
    @memcpy(tail[0..bytes.len], bytes);
    return tail;
}

const ScanBlock = struct {
    bytes: Scan,
    start: usize,
    live: ScanMask,

    fn matching(block: ScanBlock, char: u8, fold: u8) ScanMask {
        const bytes = block.bytes | @as(Scan, @splat(fold));
        const eq = bytes == @as(Scan, @splat(char));
        const matched: ScanMask = if (scan_len == 32) literal.mask32(eq) else @bitCast(eq);
        return matched & block.live;
    }

    fn eqMask(block: ScanBlock, t: *const Term, i: usize) ScanMask {
        return block.matching(t.chars[i], t.fold[i]);
    }
};

fn loadScan(hay: []const u8, at: usize) ScanBlock {
    const start = @min(at, hay.len -| scan_len);
    return .{
        .bytes = loadBytes(scan_len, hay[start..]),
        .start = start,
        .live = ~@as(ScanMask, 0) << @intCast(at - start),
    };
}

/// The reject scan. Finds the term's characters in order, one vector of the
/// line at a time, and returns false when the line cannot match.
fn locateTerm(t: *const Term, hay: []const u8, span: *Span) bool {
    if (t.continuations != 0) return locateCharacters(t, hay, false, &span.first);
    var i: usize = 0;
    var at: usize = 0;
    scan: while (at < hay.len) : (at += scan_len) {
        var v = loadScan(hay, at);
        while (true) {
            const hits = v.eqMask(t, i);
            if (hits == 0) break;
            const lane = @ctz(hits);
            span.first[i] = @intCast(v.start + lane);
            i += 1;
            if (i == t.len) break :scan;
            // Later characters must come after this one.
            v.live = ~@as(ScanMask, 1) << @intCast(lane);
        }
    }
    return i == t.len;
}

fn lastCharacter(hay: []const u8, needle: []const u8, fold: u8) ?usize {
    if (hay.len < needle.len) return null;
    const tail = needle.len - 1;
    if (std.mem.eql(u8, hay[hay.len - needle.len ..], needle)) return hay.len - needle.len;
    if (tail == 0) {
        const end = lastMatchEnd(hay, needle[0], fold);
        return if (end > 0) end - 1 else null;
    }
    var at = hay.len - tail;
    while (at != 0) {
        at -|= scan_len;
        const first = loadBytes(scan_len, hay[at..]);
        const last = loadBytes(scan_len, hay[at + tail ..]);
        var hits: ScanMask = @bitCast((first == @as(Scan, @splat(needle[0]))) &
            (last == @as(Scan, @splat(needle[tail]))));
        while (hits != 0) {
            const lane = scan_len - 1 - @as(usize, @clz(hits));
            const pos = at + lane;
            if (tail == 1 or std.mem.eql(u8, hay[pos..][1..tail], needle[1..tail])) return pos;
            hits &= (@as(ScanMask, 1) << @intCast(lane)) - 1;
        }
    }
    return null;
}

fn locateCharacters(t: *const Term, hay: []const u8, comptime reverse: bool, positions: []u32) bool {
    var at: usize = if (reverse) hay.len else 0;
    var i: usize = if (reverse) t.len else 0;
    while (if (reverse) i > 0 else i < t.len) {
        const start = if (reverse) t.previousCharacter(i) else i;
        const end = if (reverse) i else t.nextCharacter(i);
        const n = end - start;
        const needle = t.chars[start..end];
        const pos = if (!reverse) found: {
            if (hay.len - at < n) return false;
            if (t.eql(start, hay[at]) and std.mem.eql(u8, hay[at..][1..n], needle[1..])) break :found at;
            const skip = literal.first(hay[at + 1 ..], needle, t.fold[start] != 0) orelse return false;
            break :found at + 1 + skip;
        } else lastCharacter(hay[0..at], needle, t.fold[start]) orelse return false;
        for (0..n) |offset| positions[start + offset] = @intCast(pos + offset);
        i = if (reverse) start else end;
        at = if (reverse) pos else pos + n;
    }
    return true;
}

/// Sets `span.end` from the last occurrence of the term's last character.
/// Assumes the line passed `locateTerm`.
fn findEnd(t: *const Term, hay: []const u8, span: *Span) void {
    if (t.continuations != 0) return locateLast(t, hay, span);
    const last = t.len - 1;
    span.end = @intCast(lastMatchEnd(hay, t.chars[last], t.fold[last]));
}

fn lastMatchEnd(hay: []const u8, char: u8, fold: u8) usize {
    var at = hay.len;
    while (at > 0) {
        at -|= scan_len;
        const hits = loadScan(hay, at).matching(char, fold);
        if (hits != 0) return at + scan_len - @clz(hits);
    }
    return 0;
}

/// The reject scan run from the end of the line: sets `span.last` and
/// `span.end`. Assumes the line passed `locateTerm`.
fn locateLast(t: *const Term, hay: []const u8, span: *Span) void {
    if (t.continuations != 0) {
        if (!locateCharacters(t, hay, true, &span.last)) unreachable;
        span.end = span.last[t.len - 1] + 1;
        return;
    }
    var i: usize = t.len;
    var at: usize = (hay.len - 1) / scan_len * scan_len;
    while (true) : (at -= scan_len) {
        var v = loadScan(hay, at);
        while (true) {
            const hits = v.eqMask(t, i - 1);
            if (hits == 0) break;
            const lane = scan_len - 1 - @as(usize, @clz(hits));
            span.last[i - 1] = @intCast(v.start + lane);
            i -= 1;
            if (i == 0) {
                span.end = span.last[t.len - 1] + 1;
                return;
            }
            // Earlier characters must come before this one.
            v.live &= (@as(ScanMask, 1) << @intCast(lane)) - 1;
        }
    }
}

/// The score of the best alignment of a term, and whether that alignment
/// ends in the line's file name. Of several alignments that are as good, the
/// one that ends first counts.
const Scored = struct {
    score: u32,
    in_name: bool,
};

fn startsOptionName(hay: []const u8, at: usize) bool {
    if (at == 0 or hay[at - 1] != '-') return false;
    const start = if (at >= 2 and hay[at - 2] == '-') at - 2 else at - 1;
    return start == 0 or std.ascii.isWhitespace(hay[start - 1]);
}

const Run = struct { score: u32, at: usize };

fn singleOrHistoryRun(t: *const Term, hay: []const u8, first: usize, history: bool) ?Run {
    if (t.len == 1) return bestSingle(t, hay, first, history);
    if (!history) return null;

    var at = first;
    while (literal.first(hay[at..], t.slice(), !t.case_sensitive)) |offset| {
        at += offset;
        if (at == 0 or std.ascii.isWhitespace(hay[at - 1]) or startsOptionName(hay, at)) {
            return .{ .score = maxTermScore(t.len, max_bonus), .at = at };
        }
        at = (std.mem.findAnyPos(u8, hay, at, &std.ascii.whitespace) orelse return null) + 1;
    }
    return null;
}

fn bestSingle(t: *const Term, hay: []const u8, first: usize, history: bool) Run {
    var best: u8 = 0;
    var best_at = first;
    var at = first;
    scan: while (at < hay.len) : (at += scan_len) {
        const v = loadScan(hay, at);
        var hits = v.eqMask(t, 0);
        while (hits != 0) : (hits &= hits - 1) {
            const position = v.start + @ctz(hits);
            const bonus = if (history and startsOptionName(hay, position)) max_bonus else bonusAt(hay, position);
            if (bonus > best) {
                best = bonus;
                best_at = position;
            }
            if (best == max_bonus) break :scan;
        }
    }
    return .{ .score = score_match + 2 * @as(u32, best), .at = best_at };
}

/// Rows are indexed by window column plus `guard`, because a row reads the
/// one above it at up to two columns to the left.
const guard = 2;
const row_len = guard + max_window + pad;
const window_len = max_window + pad;

/// One row of the scoring pass. For each column it holds the score of the
/// best alignment that ends with a match there, the bonus that alignment's
/// run of matches carries, and the best score at or before the column less
/// one per column since.
fn Row(comptime T: type) type {
    return struct {
        score: [row_len]T,
        run: [row_len]T,
        decayed: [row_len]T,

        const zero: @This() = .{ .score = @splat(0), .run = @splat(0), .decayed = @splat(0) };
    };
}

const Cell = struct {
    score: u16 = 0,
    run: u8 = 0,
    len: u8 = 0,
};

const Scratch = struct {
    scoring_passes: usize = 0,
    /// The window's bytes, lowercased for a case-insensitive term.
    folded: [window_len]u8 = undefined,
    bonus: [window_len]u8 = undefined,
    // The rows start zeroed, because the scoring pass reads a few cells past
    // what it wrote.
    narrow: [2]Row(u8) = @splat(.zero),
    wide: [2]Row(u16) = @splat(.zero),
    /// For each cell of the scalar pass, how it was reached.
    cells: [max_cells]Cell = undefined,
    gap_from: [max_cells]u16 = undefined,
};

fn splat(c: u8) Bytes {
    return @splat(c);
}

fn inRange(v: Bytes, first: u8, count: u8) @Vector(native_len, bool) {
    return (v -% splat(first)) < splat(count);
}

fn isWhite(v: Bytes) @Vector(native_len, bool) {
    return (v == splat(' ')) | inRange(v, '\t', 5);
}

const flag_white: u8 = 0x01;
const flag_delim: u8 = 0x02;
const flag_word: u8 = 0x04;
const flag_lower: u8 = 0x08;
const flag_digit: u8 = 0x10;

const byte_flags: [256]u8 = blk: {
    var t: [256]u8 = undefined;
    for (&t, 0..) |*f, c| f.* = switch (Class.table[c]) {
        .white => flag_white,
        .delim => flag_delim,
        .lower => flag_word | flag_lower,
        .upper, .letter => flag_word,
        .digit => flag_word | flag_digit,
        .non_word => 0,
    };
    break :blk t;
};

const neon_tbl = @import("builtin").cpu.arch == .aarch64 and native_len == 16;

const class_lo_table: [64]u8 = blk: {
    var t: [64]u8 = undefined;
    for (&t, 0..) |*dst, i| dst.* = @intFromEnum(Class.table[i]);
    break :blk t;
};

const class_hi_table: [64]u8 = blk: {
    var t: [64]u8 = undefined;
    for (&t, 0..) |*dst, i| dst.* = @intFromEnum(Class.table[i + 64]);
    break :blk t;
};

const bonus_lut_64: [64]u8 = blk: {
    var t: [64]u8 = @splat(0);
    for (0..Class.count) |prev| {
        for (0..Class.count) |cur| {
            t[prev * 8 + cur] = bonus_table[prev][cur];
        }
    }
    break :blk t;
};

inline fn tbl4(comptime bank: u2, t0: Bytes, t1: Bytes, t2: Bytes, t3: Bytes, idx: Bytes) Bytes {
    return switch (bank) {
        0 => asm ("tbl %[out].16b, { v16.16b, v17.16b, v18.16b, v19.16b }, %[idx].16b"
            : [out] "=w" (-> Bytes),
            : [t0] "{v16}" (t0),
              [t1] "{v17}" (t1),
              [t2] "{v18}" (t2),
              [t3] "{v19}" (t3),
              [idx] "w" (idx),
        ),
        1 => asm ("tbl %[out].16b, { v20.16b, v21.16b, v22.16b, v23.16b }, %[idx].16b"
            : [out] "=w" (-> Bytes),
            : [t0] "{v20}" (t0),
              [t1] "{v21}" (t1),
              [t2] "{v22}" (t2),
              [t3] "{v23}" (t3),
              [idx] "w" (idx),
        ),
        else => asm ("tbl %[out].16b, { v24.16b, v25.16b, v26.16b, v27.16b }, %[idx].16b"
            : [out] "=w" (-> Bytes),
            : [t0] "{v24}" (t0),
              [t1] "{v25}" (t1),
              [t2] "{v26}" (t2),
              [t3] "{v27}" (t3),
              [idx] "w" (idx),
        ),
    };
}

/// Prepares the scoring pass's inputs for the window `hay[start..end]`: the
/// bonus of each position, and the bytes to compare with the term.
fn fillWindow(t: *const Term, hay: []const u8, start: usize, end: usize, s: *Scratch) void {
    const w = end - start;
    if (comptime neon_tbl) {
        const lo0: Bytes = class_lo_table[0..16].*;
        const lo1: Bytes = class_lo_table[16..32].*;
        const lo2: Bytes = class_lo_table[32..48].*;
        const lo3: Bytes = class_lo_table[48..64].*;
        const hi0: Bytes = class_hi_table[0..16].*;
        const hi1: Bytes = class_hi_table[16..32].*;
        const hi2: Bytes = class_hi_table[32..48].*;
        const hi3: Bytes = class_hi_table[48..64].*;
        const b0: Bytes = bonus_lut_64[0..16].*;
        const b1: Bytes = bonus_lut_64[16..32].*;
        const b2: Bytes = bonus_lut_64[32..48].*;
        const b3: Bytes = bonus_lut_64[48..64].*;
        var carry_class: u8 = @intFromEnum(if (start == 0) Class.white else Class.of(hay[start - 1]));
        var j: usize = 0;
        while (j < w) : (j += native_len) {
            const v = loadBytes(native_len, hay[start + j ..]);
            const c_lo = tbl4(0, lo0, lo1, lo2, lo3, v);
            const c_hi = tbl4(1, hi0, hi1, hi2, hi3, v -% splat(64));
            const cur_class = @select(u8, v >= splat(0x80), splat(@intFromEnum(Class.letter)), c_lo | c_hi);
            const prev_class = std.simd.shiftElementsRight(cur_class, 1, carry_class);
            carry_class = cur_class[native_len - 1];
            const idx = (prev_class << @splat(3)) | cur_class;
            s.bonus[j..][0..native_len].* = tbl4(2, b0, b1, b2, b3, idx);
            const fold = if (t.case_sensitive) splat(0) else @select(u8, cur_class == splat(@intFromEnum(Class.upper)), splat(0x20), splat(0));
            s.folded[j..][0..native_len].* = v | fold;
        }
        s.folded[w..][0..native_len].* = splat(0);
        s.bonus[w..][0..native_len].* = splat(0);
        return;
    }
    var carry_flag: u8 = byte_flags[if (start == 0) ' ' else hay[start - 1]];
    var j: usize = 0;
    while (j < w) : (j += native_len) {
        const at = start + j;
        const v = loadBytes(native_len, hay[at..]);
        const cur_lower = inRange(v, 'a', 26);
        const cur_upper = inRange(v, 'A', 26);
        const cur_digit = inRange(v, '0', 10);
        const cur_white = isWhite(v);
        const cur_delim = (v == splat('/')) | (v == splat(',')) | inRange(v, ':', 2) | (v == splat('|'));
        const cur_word = cur_lower | cur_upper | cur_digit | (v >= splat(0x80));

        const cur_flags = @select(u8, cur_white, splat(flag_white), splat(0)) |
            @select(u8, cur_delim, splat(flag_delim), splat(0)) |
            @select(u8, cur_word, splat(flag_word), splat(0)) |
            @select(u8, cur_lower, splat(flag_lower), splat(0)) |
            @select(u8, cur_digit, splat(flag_digit), splat(0));
        const prev_flags = std.simd.shiftElementsRight(cur_flags, 1, carry_flag);
        carry_flag = cur_flags[native_len - 1];

        const prev_white = (prev_flags & splat(flag_white)) != splat(0);
        const prev_delim = (prev_flags & splat(flag_delim)) != splat(0);
        const prev_word = (prev_flags & splat(flag_word)) != splat(0);
        const prev_lower = (prev_flags & splat(flag_lower)) != splat(0);
        const prev_digit = (prev_flags & splat(flag_digit)) != splat(0);

        const camel = prev_lower & cur_upper;
        const number = ~prev_digit & cur_digit;
        const after_break = @select(
            u8,
            prev_white,
            splat(bonus_boundary_white),
            @select(u8, prev_delim, splat(bonus_boundary_delim), splat(bonus_boundary)),
        );
        const on_its_own = @select(
            u8,
            cur_white,
            splat(bonus_boundary_white),
            @select(u8, cur_word, splat(0), splat(bonus_non_word)),
        );
        const inside_word = @select(u8, camel | number, splat(bonus_camel), on_its_own);
        s.bonus[j..][0..native_len].* = @select(u8, ~cur_white & ~prev_word, after_break, inside_word);
        const fold = if (t.case_sensitive) splat(0) else @select(u8, cur_upper, splat(0x20), splat(0));
        s.folded[j..][0..native_len].* = v | fold;
    }
    s.folded[w..][0..native_len].* = splat(0);
    s.bonus[w..][0..native_len].* = splat(0);
}

/// Running maximum with a decay of one per element: element `i` becomes the
/// largest of `x[k] - (i - k)` for `k <= i`, and of `carry - (i + 1)`.
fn decayScan(
    comptime T: type,
    comptime lanes: comptime_int,
    x: @Vector(lanes, T),
    carry: T,
) @Vector(lanes, T) {
    const V = @Vector(lanes, T);
    var max = x;
    comptime var shift = 1;
    inline while (shift < lanes) : (shift *= 2) {
        max = @max(max, std.simd.shiftElementsRight(max, shift, 0) -| @as(V, @splat(shift)));
    }
    const ramp = std.simd.iota(T, lanes) + @as(V, @splat(1));
    return @max(max, @as(V, @splat(carry)) -| ramp);
}

pub const PrefixScores = struct {
    const Endpoint = packed struct(u16) {
        score: u12,
        run: u4,
    };
    const capacity = 5;
    const invalid = capacity + 1;

    comptime {
        assert(maxTermScore(max_term_len, max_bonus) <= std.math.maxInt(u12));
        assert(max_bonus <= std.math.maxInt(u4));
        assert(gap_extend == 1);
    }

    points: [capacity]Endpoint = undefined,
    positions: [capacity]u8 = undefined,
    len: u8 = 0,

    pub fn usable(row: *const PrefixScores) bool {
        return row.len != 0 and row.len <= capacity;
    }

    fn push(row: *PrefixScores, pos: usize, score: u32, run: u8) void {
        if (row.len >= capacity or pos > std.math.maxInt(u8)) {
            row.len = invalid;
            return;
        }
        row.positions[row.len] = @intCast(pos);
        row.points[row.len] = .{ .score = @intCast(score), .run = @intCast(run) };
        row.len += 1;
    }

    fn extend(row: *const PrefixScores, dest: *PrefixScores, t: *const Term, hay: []const u8, span: *const Span, name_start: usize) Scored {
        assert(row.usable() and t.len >= 3);
        const last = t.len - 1;
        const origin = span.first[0];
        var best: Scored = .{ .score = 0, .in_name = false };
        var k: usize = 0;
        var gap_source: u32 = 0;
        var at: usize = span.first[last];
        while (at < span.end) : (at += scan_len) {
            const v = loadScan(hay, at);
            var bits = v.eqMask(t, last);
            while (bits != 0) : (bits &= bits - 1) {
                const pos = v.start + @ctz(bits);
                const j: u32 = @intCast(pos - origin);
                const bonus = bonusAt(hay, pos);
                while (k < row.len and row.positions[k] < j - 1) : (k += 1) {
                    gap_source = @max(gap_source, @as(u32, row.points[k].score) + row.positions[k]);
                }
                var score: u32 = (gap_source -| (j - 2 + gap_start)) + score_match + bonus;
                var run: u8 = bonus;
                if (k < row.len and row.positions[k] == j - 1) {
                    const prev = row.points[k];
                    const fresh = bonus >= bonus_boundary and bonus > prev.run;
                    const carried = if (fresh) bonus else @as(u8, prev.run);
                    const consecutive = @as(u32, prev.score) + score_match + @max(bonus, prev.run, bonus_consecutive);
                    if (consecutive >= score) {
                        if (carried < bonus) dest.len = invalid;
                        run = carried;
                        score = consecutive;
                    } else if (carried > bonus) dest.len = invalid;
                }
                dest.push(j, score, run);
                if (score > best.score) best = .{ .score = score, .in_name = pos >= name_start };
            }
        }
        return best;
    }
};

/// The scoring pass. Row `i` holds, for each column, the best score of an
/// alignment of the first `i + 1` term characters that ends with a match in
/// that column, or 0 when there is none. A cell extends either the match
/// diagonally above it, or the best earlier match in the row above, which the
/// decay scan keeps with the gap penalty already applied.
///
/// Asserts that the term has at least two characters.
fn vectorScore(t: *const Term, span: *const Span, name_start: usize, s: *Scratch, dest: ?*PrefixScores) ?Scored {
    if (unrolls_rows and dest == null and t.continuations == 0) switch (t.len) {
        inline 2...max_unrolled => |len| return scoreUnrolled(len, t, span, name_start, s),
        else => {},
    };
    return if (maxTermScore(t.len, max_bonus) <= std.math.maxInt(u8))
        scoreDp(u8, t, span, name_start, s, dest)
    else
        scoreDp(u16, t, span, name_start, s, dest);
}

fn scoreDp(
    comptime T: type,
    t: *const Term,
    span: *const Span,
    name_start: usize,
    s: *Scratch,
    dest: ?*PrefixScores,
) ?Scored {
    assert(t.len >= 2);
    const rows = if (T == u8) &s.narrow else &s.wide;
    const start = span.first[0];
    const w = span.end - start;
    const last = t.len - 1;
    _ = scoreRow(T, .first, t.chars[0], false, 0, w, 0, &rows[0], &rows[1], &s.folded, &s.bonus, null);
    for (1..last) |i| {
        const from = span.first[i] - start;
        const cur, const prev = .{ &rows[i & 1], &rows[~i & 1] };
        _ = scoreRow(T, .middle, t.chars[i], t.continues(i), from, w, 0, cur, prev, &s.folded, &s.bonus, null) orelse return null;
    }
    const from = span.first[last] - start;
    const split = name_start -| start;
    const cur, const prev = .{ &rows[last & 1], &rows[~last & 1] };
    if (dest) |d| return scoreRow(T, .save_last, t.chars[last], t.continues(last), from, w, split, cur, prev, &s.folded, &s.bonus, d);
    return scoreRow(T, .last, t.chars[last], t.continues(last), from, w, split, cur, prev, &s.folded, &s.bonus, null);
}

const unrolls_rows = neon_tbl or native_len >= 32;

const max_unrolled = blk: {
    var len = 2;
    while (maxTermScore(len + 1, max_bonus) <= std.math.maxInt(u8)) len += 1;
    break :blk len;
};

const RowVectors = struct {
    score: Bytes,
    run: Bytes,
    decayed: Bytes,

    const zero: RowVectors = .{ .score = splat(0), .run = splat(0), .decayed = splat(0) };
};

inline fn shiftIn(before: Bytes, v: Bytes, comptime amount: comptime_int) Bytes {
    return std.simd.mergeShift(before, v, native_len - amount);
}

noinline fn scoreUnrolled(comptime len: comptime_int, t: *const Term, span: *const Span, name_start: usize, s: *const Scratch) ?Scored {
    const columns = std.simd.iota(u8, native_len);
    const start = span.first[0];
    const w = span.end - start;
    const split = name_start -| start;
    var rows: [len - 1]RowVectors = @splat(.zero);
    var conflicts: @Vector(native_len, bool) = @splat(false);
    var before = splat(0);
    var after = splat(0);
    var j: usize = 0;
    while (j < w) : (j += native_len) {
        const folded: Bytes = s.folded[j..][0..native_len].*;
        const bonus: Bytes = s.bonus[j..][0..native_len].*;
        var above: RowVectors = undefined;
        var above_left: RowVectors = undefined;
        row: inline for (0..len) |i| {
            const from = span.first[i] - start -| j;
            if (from >= native_len) break :row;
            const eq = (folded == splat(t.chars[i])) & (columns >= splat(@intCast(from)));
            var score = splat(0);
            var run = splat(0);
            const any = @reduce(.Or, eq);
            if (any) {
                if (i == 0) {
                    score = @select(u8, eq, splat(score_match) + bonus + bonus, splat(0));
                    run = bonus;
                } else {
                    const up = shiftIn(above_left.score, above.score, 1);
                    const up_run = shiftIn(above_left.run, above.run, 1);
                    const gap_source = shiftIn(above_left.decayed, above.decayed, 2);
                    const extends = up != splat(0);
                    const fresh = (bonus > up_run) & (bonus >= splat(bonus_boundary));
                    const carried = @select(u8, fresh, bonus, up_run);
                    const run_bonus = @select(u8, fresh, bonus, @max(bonus, up_run, splat(bonus_consecutive)));
                    const consecutive = @select(u8, extends, up +% splat(score_match) +% run_bonus, splat(0));
                    const gapped = (gap_source -| splat(gap_start)) +% splat(score_match) +% bonus;
                    const continues = consecutive >= gapped;
                    score = @select(u8, eq, @max(consecutive, gapped), splat(0));
                    run = @select(u8, continues, carried, bonus);
                    if (i < len - 1) {
                        conflicts |= eq & extends & ((continues & (carried < bonus)) | (~continues & (carried > bonus)));
                    }
                }
            }
            if (i == len - 1) {
                const in_name = columns >= splat(@intCast(@min(split -| j, std.math.maxInt(u8))));
                after = @max(after, @select(u8, in_name, score, splat(0)));
                before = @max(before, @select(u8, in_name, splat(0), score));
            } else {
                above_left = rows[i];
                const carry = above_left.decayed[native_len - 1];
                above = .{
                    .score = score,
                    .run = run,
                    .decayed = if (any)
                        decayScan(u8, native_len, score, carry)
                    else
                        splat(carry) -| (columns + splat(1)),
                };
                rows[i] = above;
            }
        }
    }
    if (@reduce(.Or, conflicts)) return null;
    const best_before = @reduce(.Max, before);
    const best_after = @reduce(.Max, after);
    return .{ .score = @max(best_before, best_after), .in_name = best_after > best_before };
}

const RowKind = enum { first, middle, last, save_last };

/// Computes one row of the scoring pass from column `from` to `w`, reading
/// the row above from `prev`. The row's kind is known at compile time, so
/// each kind gets a loop without the work it does not need.
///
/// The last row returns the term's score. It keeps the best score before
/// column `split` apart from the best at or after it, because the file name
/// starts at `split`: the best alignment ends in the name when the second is
/// greater. Other rows ignore `split` and return nothing of use.
fn scoreRow(
    comptime T: type,
    comptime kind: RowKind,
    char: u8,
    continuation: bool,
    from: usize,
    w: usize,
    split: usize,
    noalias cur: *Row(T),
    noalias prev: *const Row(T),
    noalias folded: *const [window_len]u8,
    noalias bonuses: *const [window_len]u8,
    dest: ?*PrefixScores,
) ?Scored {
    const lanes = comptime (std.simd.suggestVectorLength(T) orelse 16 / @sizeOf(T));
    const V = @Vector(lanes, T);
    const Chars = @Vector(lanes, u8);
    const zero: V = @splat(0);
    const matched: V = @splat(score_match);
    const ramp = std.simd.iota(T, lanes) + @as(V, @splat(1));
    const want: Chars = @splat(char);
    const is_last = kind == .last or kind == .save_last;

    var before: V = zero;
    var after: V = zero;
    var carry: T = 0;
    // The next row reads `decayed` one column before this row's first.
    if (!is_last) cur.decayed[guard + from - 1] = 0;
    var j = from;
    while (j < w) : (j += lanes) {
        const eq = @as(Chars, folded[j..][0..lanes].*) == want;
        if (!@reduce(.Or, eq)) {
            // No match in this vector: the row is empty here, and the gap
            // scores only decay.
            if (!is_last) {
                cur.score[guard + j ..][0..lanes].* = zero;
                cur.decayed[guard + j ..][0..lanes].* = @as(V, @splat(carry)) -| ramp;
                carry -|= lanes;
            }
            continue;
        }
        const bonus: V = @as(Chars, bonuses[j..][0..lanes].*);
        var score: V = undefined;
        var run: V = undefined;
        if (kind == .first) {
            score = @select(T, eq, matched + bonus + bonus, zero);
            run = bonus;
        } else {
            const up: V = prev.score[guard + j - 1 ..][0..lanes].*;
            const up_run: V = prev.run[guard + j - 1 ..][0..lanes].*;
            const gap_source: V = prev.decayed[guard + j - 2 ..][0..lanes].*;
            // A boundary inside a run of matches starts a new run, which
            // then passes its bonus on to the characters after it.
            const fresh = (bonus > up_run) & (bonus >= @as(V, @splat(bonus_boundary)));
            const inherited = @max(bonus, up_run, @as(V, @splat(bonus_consecutive)));
            const run_bonus = @select(T, fresh, bonus, inherited);
            // Lanes past the window hold stale values, so the sums wrap.
            const consec = @select(T, up != zero, up +% matched +% run_bonus, zero);
            const gapped = if (continuation) zero else (gap_source -| @as(V, @splat(gap_start))) +% matched +% bonus;
            score = @select(T, eq, @max(consec, gapped), zero);
            const carried = @select(T, fresh, bonus, up_run);
            if (!continuation and (kind == .middle or kind == .save_last)) {
                const competing = ((consec >= gapped) & (carried < bonus)) | ((consec < gapped) & (carried > bonus));
                if (@reduce(.Or, eq & (up != zero) & competing)) {
                    if (kind == .middle) return null;
                    dest.?.len = PrefixScores.invalid;
                }
            }
            run = @select(T, consec >= gapped, carried, bonus);
            if (kind == .save_last) {
                const d = dest.?;
                var bits: @Int(.unsigned, lanes) = @bitCast(eq);
                while (bits != 0 and d.len != PrefixScores.invalid) : (bits &= bits - 1) {
                    const lane = @ctz(bits);
                    d.push(j + lane, @as([lanes]T, score)[lane], @intCast(@as([lanes]T, run)[lane]));
                }
            }
        }
        if (is_last) {
            if (j >= split) {
                after = @max(after, score);
            } else if (j + lanes <= split) {
                before = @max(before, score);
            } else {
                // The file name starts inside this vector.
                const in_name = std.simd.iota(T, lanes) >= @as(V, @splat(@intCast(split - j)));
                after = @max(after, @select(T, in_name, score, zero));
                before = @max(before, @select(T, in_name, zero, score));
            }
        } else {
            cur.score[guard + j ..][0..lanes].* = score;
            cur.run[guard + j ..][0..lanes].* = run;
            const decayed = decayScan(T, lanes, score, carry);
            carry = decayed[lanes - 1];
            cur.decayed[guard + j ..][0..lanes].* = decayed;
        }
    }
    const best_before: u32 = @reduce(.Max, before);
    const best_after: u32 = @reduce(.Max, after);
    return .{ .score = @max(best_before, best_after), .in_name = best_after > best_before };
}

/// Scores a fixed alignment by the same rules as the scoring pass.
fn scorePositions(hay: []const u8, positions: []const u32) u32 {
    return scoreFrom(hay, positions[0], positions[1..]);
}

fn scoreFrom(hay: []const u8, first: u32, rest: []const u32) u32 {
    var prev = first;
    var run: u32 = bonusAt(hay, first);
    var score = score_match + 2 * run;
    for (rest) |p| {
        const bonus: u32 = bonusAt(hay, p);
        if (p == prev + 1) {
            if (bonus >= bonus_boundary and bonus > run) run = bonus;
            score += score_match + @max(bonus, run, bonus_consecutive);
        } else {
            const penalty = gap_start + gap_extend * (p - prev - 2);
            score = (score -| penalty) + score_match + bonus;
            run = bonus;
        }
        prev = p;
    }
    return score;
}

/// The fallback for windows too large for the scoring pass. It takes the
/// first occurrence of the term, then walks back from its end to shorten it,
/// as fzf's v1 algorithm does.
fn greedyPositions(t: *const Term, hay: []const u8, span: *const Span, positions: []u32) void {
    var i: usize = t.len;
    var p: usize = span.first[t.len - 1] + 1;
    if (t.continuations != 0) {
        if (!locateCharacters(t, hay[0..p], true, positions)) unreachable;
        return;
    }
    while (i > 0) {
        p -= 1;
        if (t.eql(i - 1, hay[p])) {
            i -= 1;
            positions[i] = @intCast(p);
        }
    }
}

fn fitsScoringPass(t: *const Term, span: *const Span) bool {
    const w = span.end - span.first[0];
    return w <= max_window and w * @as(usize, t.len) <= max_cells;
}

/// The highest score a term of length `len` can reach when no bonus exceeds
/// `bonus`: a single run whose first character counts its bonus twice.
fn maxTermScore(len: u32, bonus: u32) u32 {
    return len * score_match + (len + 1) * bonus;
}

/// A bound that no alignment of the term scores above when no bonus exceeds
/// `bonus`, found from `span` alone. Characters `i` and `j` are no closer than
/// `first[j]` is to `last[i]`, so when that is further than `j - i`, every
/// alignment has a gap between them at least that much longer. The bound is
/// the score of a perfect run less the most that such gaps must cost.
fn boundTerm(t: *const Term, span: *const Span, bonus: u32) u32 {
    // Being `gap` further apart costs at least one gap of that length, which
    // is `gap_start + gap_extend * (gap - 1)`. The sums below take
    // `gap_extend` as 1.
    comptime assert(gap_extend == 1);
    const n: usize = t.len;
    // `first[j] - j` plus the least cost of the gaps after `j`, at its
    // largest among the characters from `j` on. Less `last[i] - i`, that is
    // the length of a gap after `i` plus the cost of the gaps that follow.
    var far: [max_term_len + 1]u32 = undefined;
    far[n] = 0;
    // The characters from this index on cannot be in one run with character
    // `i`, because their `first[j] - j` exceeds `last[i] - i`. Both grow
    // with the index, so this only moves left as `i` does.
    var apart = n;
    // The least that the gaps after character `i` cost.
    var least: u32 = 0;
    var bound: u32 = 0;
    var i = n;
    while (i > 0) {
        i -= 1;
        const near = span.last[i] - @as(u32, @intCast(i));
        while (apart > i + 1 and span.first[apart - 1] - @as(u32, @intCast(apart - 1)) > near) {
            apart -= 1;
        }
        if (apart < n) least = @max(least, far[apart] - near + (gap_start - gap_extend));
        far[i] = @max(far[i + 1], span.first[i] - @as(u32, @intCast(i)) + least);
        // A gap that costs more than the score so far leaves a score of 0, so
        // the best alignment may count only the characters from `i` on.
        const run: u32 = @intCast((n - i) * (score_match + bonus));
        bound = @max(bound, (run + if (i == 0) bonus else 0) -| least);
    }
    return bound;
}

fn perfectRun(t: *const Term, hay: []const u8, span: *const Span) bool {
    return span.first[t.len - 1] - span.first[0] == t.len - 1 and bonusAt(hay, span.first[0]) == max_bonus;
}

fn winningRunStart(t: *const Term, hay: []const u8, span: *const Span) ?u32 {
    const start = span.end - t.len;
    if (span.first[0] == start) return start;
    if (span.first[1] != start + 1 or !t.eql(0, hay[start])) return null;
    const best_after_gap = maxTermScore(1, max_bonus) - gap_start;
    if (maxTermScore(1, bonusAt(hay, start)) < best_after_gap) return null;
    return start;
}

/// Scores one term against a line whose file name starts at `name_start`.
/// Assumes the line passed `locateTerm` into `span`. `end_known` says that
/// `span.end` is set already.
fn scoreTerm(
    t: *const Term,
    hay: []const u8,
    span: *Span,
    end_known: bool,
    name_start: usize,
    history: bool,
    s: *Scratch,
    prefix: ?*PrefixScores,
    comptime count_passes: bool,
) Scored {
    const previous = if (prefix) |row| row.* else PrefixScores{};
    if (prefix) |row| row.len = 0;
    if (singleOrHistoryRun(t, hay, span.first[0], history)) |run| {
        return .{ .score = run.score, .in_name = run.at + t.len > name_start };
    }
    if (perfectRun(t, hay, span)) {
        return .{ .score = maxTermScore(t.len, max_bonus), .in_name = span.first[t.len - 1] >= name_start };
    }
    if (!end_known) findEnd(t, hay, span);
    if (span.unique(t)) {
        return .{ .score = scorePositions(hay, span.first[0..t.len]), .in_name = span.end > name_start };
    }
    if (winningRunStart(t, hay, span)) |start| {
        return .{
            .score = scoreFrom(hay, start, span.first[1..t.len]),
            .in_name = span.end > name_start,
        };
    }
    if (!fitsScoringPass(t, span)) {
        @branchHint(.unlikely);
        var positions: [max_term_len]u32 = undefined;
        greedyPositions(t, hay, span, positions[0..t.len]);
        return .{
            .score = scorePositions(hay, positions[0..t.len]),
            .in_name = positions[t.len - 1] >= name_start,
        };
    }
    if (count_passes) s.scoring_passes += 1;
    if (previous.usable()) return previous.extend(prefix.?, t, hay, span, name_start);
    fillWindow(t, hay, span.first[0], span.end, s);
    if (vectorScore(t, span, name_start, s, prefix)) |result| return result;
    return scoreRuns(t, span, name_start, s, null);
}

/// The line without the "/" that ends it. fd writes one after a directory,
/// and without this the directory would have an empty file name.
fn pathOf(hay: []const u8) []const u8 {
    const ends_in_slash = hay.len > 1 and hay[hay.len - 1] == '/';
    return hay[0 .. hay.len - @intFromBool(ends_in_slash)];
}

/// Where the file name starts in a path: after its last "/", or at 0.
fn nameStart(path: []const u8) usize {
    return lastMatchEnd(path, '/', 0);
}

/// `nameStart`, or 0 for a query that gives no file name bonus, which
/// spares the scan for "/".
fn nameStartFor(q: *const Query, path: []const u8) usize {
    return if (q.history or q.content) 0 else nameStart(path);
}

pub const Highlights = struct {
    range: ?Regex.Match = null,
    positions: []const u32 = &.{},

    pub fn first(h: Highlights) usize {
        if (h.range) |r| return r.start;
        return if (h.positions.len != 0) h.positions[0] else 0;
    }

    pub fn offsets(h: Highlights, buffer: []u32) []const u32 {
        const r = h.range orelse return h.positions;
        const result = buffer[0..@min(buffer.len, r.end - r.start)];
        for (result, 0..) |*pos, i| pos.* = @intCast(r.start + i);
        return result;
    }
};

/// Scores lines against queries. Each thread needs its own.
pub const Matcher = struct {
    scratch: Scratch = .{},
    spans: [max_terms]Span = undefined,

    pub fn takeScoringPassCount(self: *Matcher) usize {
        const passes = self.scratch.scoring_passes;
        self.scratch.scoring_passes = 0;
        return passes;
    }

    /// The reject scan: whether every term of the query matches the line.
    /// The caller checks the query's mask against the line's first, since
    /// that is cheaper than calling this.
    pub fn locate(self: *Matcher, q: *const Query, hay: []const u8) bool {
        for (q.slice(), self.spans[0..q.len]) |*t, *span| {
            if (!locateTerm(t, hay, span)) return false;
        }
        return true;
    }

    /// A bound that the score of a line does not exceed. It is tighter than
    /// `upperBound`, because it knows where the characters can be, and it
    /// costs a second reject scan, which is far less than scoring the line.
    /// `mask` is the line's mask. Assumes that `locate` just returned true
    /// for the same query and line. `scoreLocated` may still follow.
    pub noinline fn boundLocated(self: *Matcher, q: *const Query, hay: []const u8, mask: u64) u32 {
        // Not inlined: in the search loop this code slowed the reject scan,
        // which runs for far more lines, by a tenth.
        const path = pathOf(hay);
        const name_start = nameStartFor(q, path);
        var base: u32 = 0;
        var in_name: u32 = 0;
        for (q.slice(), self.spans[0..q.len]) |*t, *span| {
            locateLast(t, hay, span);
            const bound = boundTerm(t, span, bestBonus(t, hay, mask, q.history));
            base += bound;
            // A term counts toward the file name bonus only when its last
            // character is in the name.
            if (span.end > name_start) in_name += bound;
        }
        if (q.history or q.content) return base;
        const exact = q.len == 1 and mayEqualName(&q.terms[0], path);
        return base + if (exact) nameBonus(base, true) else nameBonus(in_name, false);
    }

    pub fn scoreCached(self: *Matcher, q: *const Query, hay: []const u8, bounded: bool, row: ?*PrefixScores, reuse: bool) u32 {
        assert(q.len == 1 and q.terms[0].len >= 2 and q.terms[0].continuations == 0);
        const path = pathOf(hay);
        const name_start = nameStartFor(q, path);
        if (!reuse and row != null) row.?.len = 0;
        const value = scoreTerm(&q.terms[0], hay, &self.spans[0], bounded, name_start, q.history, &self.scratch, row, true);
        if (q.history or q.content) return value.score;
        return value.score + fileNameBonus(q, path, name_start, &.{value}, value.score);
    }

    /// Scores a line. Assumes that `locate` just returned true for the same
    /// query and line. `bounded` says that `boundLocated` ran in between,
    /// which spares this the part of the work that it did.
    pub fn scoreLocated(self: *Matcher, q: *const Query, hay: []const u8, bounded: bool) u32 {
        const path = pathOf(hay);
        const name_start = nameStartFor(q, path);
        var scored: [max_terms]Scored = undefined;
        var base: u32 = 0;
        for (q.slice(), self.spans[0..q.len], scored[0..q.len]) |*t, *span, *term_scored| {
            term_scored.* = scoreTerm(t, hay, span, bounded, name_start, q.history, &self.scratch, null, false);
            base += term_scored.score;
        }
        if (q.history or q.content) return base;
        return base + fileNameBonus(q, path, name_start, scored[0..q.len], base);
    }

    /// Scores a line against every term of the query, or returns null when
    /// the line does not match.
    pub fn score(self: *Matcher, q: *const Query, hay: []const u8) ?u32 {
        if (!q.isRanked()) return if (q.findRange(hay) != null) 0 else null;
        if (!self.locate(q, hay)) return null;
        return self.scoreLocated(q, hay, false);
    }

    /// The scalar scoring pass, with which tests and the benchmark compare
    /// `score`.
    pub fn scoreReference(self: *Matcher, q: *const Query, hay: []const u8) ?u32 {
        const path = pathOf(hay);
        const name_start = nameStartFor(q, path);
        var found: [max_term_len]u32 = undefined;
        var scored: [max_terms]Scored = undefined;
        var base: u32 = 0;
        for (q.slice(), scored[0..q.len]) |*t, *term_scored| {
            const points = termPositions(t, hay, q.history, &self.scratch, found[0..t.len], .reference) orelse
                return null;
            term_scored.* = .{ .score = points, .in_name = found[t.len - 1] >= name_start };
            base += points;
        }
        if (q.history or q.content) return base;
        return base + fileNameBonus(q, path, name_start, scored[0..q.len], base);
    }

    /// Writes the matched byte positions of every term to `out`, in no
    /// particular order, and returns how many it wrote. That is 0 when the
    /// line does not match. Terms that do not fit in `out` are left out.
    pub fn positions(self: *Matcher, q: *const Query, hay: []const u8, out: []u32) usize {
        var n: usize = 0;
        for (q.slice()) |*t| {
            if (out.len - n < t.len) break;
            _ = termPositions(t, hay, q.history, &self.scratch, out[n..][0..t.len], .full) orelse return 0;
            n += t.len;
        }
        return n;
    }

    pub fn scoreAndColumn(self: *Matcher, q: *const Query, hay: []const u8, column: *u32) u32 {
        assert(q.isRanked() and q.content and !q.history);
        var found: [max_term_len]u32 = undefined;
        var first: u32 = std.math.maxInt(u32);
        var total: u32 = 0;
        for (q.slice(), self.spans[0..q.len]) |*t, *span| {
            total += locatedPositions(t, hay, false, &self.scratch, span, found[0..t.len], .first);
            first = @min(first, found[0]);
        }
        column.* = first;
        return total;
    }

    pub fn firstPosition(self: *Matcher, q: *const Query, hay: []const u8) u32 {
        assert(q.isRanked());
        var found: [max_term_len]u32 = undefined;
        var first: u32 = std.math.maxInt(u32);
        for (q.slice()) |*t| {
            _ = termPositions(t, hay, q.history, &self.scratch, found[0..t.len], .first) orelse unreachable;
            first = @min(first, found[0]);
            if (first == 0) break;
        }
        return first;
    }

    pub fn highlights(self: *Matcher, q: *const Query, hay: []const u8, out: []u32) Highlights {
        if (!q.isRanked()) return .{ .range = q.findRange(hay) };
        const found = out[0..self.positions(q, hay, out)];
        if (q.len > 1) std.mem.sortUnstable(u32, found, {}, std.sort.asc(u32));
        return .{ .positions = found };
    }

    pub fn sortedPositions(self: *Matcher, q: *const Query, hay: []const u8, out: []u32) []const u32 {
        return self.highlights(q, hay, out).offsets(out);
    }
};

/// The file name bonus for a base score. `exact` is whether the query equals
/// the file name. The bonus never decreases as the base grows, which
/// `upperBound` relies on.
fn nameBonus(base: u32, exact: bool) u32 {
    return if (exact) base / 5 * 2 else @min(base / 6, 30);
}

/// An extension is what follows the last dot of a file name, unless the name
/// starts with that dot, as ".gitignore" does. One longer than this is taken
/// as part of the name. The limit lets `upperBound` find the extension by
/// looking at the end of the line.
const max_extension = 15;

/// Whether the term could be the text that starts at `start`, if a file
/// name started there: the byte before is right, and so are the first and
/// last characters.
fn couldBeNameAt(t: *const Term, hay: []const u8, start: usize) bool {
    if (start != 0 and hay[start - 1] != '/') return false;
    return t.eql(0, hay[start]) and t.eql(t.len - 1, hay[start + t.len - 1]);
}

/// Whether the term could equal the line's file name, or that name without
/// its extension, judging by a few bytes. It is true whenever `equalsName`
/// is, and false for nearly every line where that is not.
fn mayEqualName(t: *const Term, hay: []const u8) bool {
    if (hay.len < t.len) return false;
    if (couldBeNameAt(t, hay, hay.len - t.len)) return true;
    // The extension's dot, if there is one, is among the last bytes. This
    // runs for every matching line, so one comparison looks at all of them.
    const tail_len = max_extension + 1;
    const stem_end = if (hay.len >= tail_len) dot: {
        const tail: @Vector(tail_len, u8) = hay[hay.len - tail_len ..][0..tail_len].*;
        const dots: u16 = @bitCast(tail == @as(@Vector(tail_len, u8), @splat('.')));
        if (dots == 0) return false;
        break :dot hay.len - 1 - @clz(dots);
    } else std.mem.findScalarLast(u8, hay, '.') orelse return false;
    return stem_end >= t.len and couldBeNameAt(t, hay, stem_end - t.len);
}

/// The highest bonus a character of the term can earn in a line with this
/// mask.
fn bestBonus(t: *const Term, hay: []const u8, mask: u64, history: bool) u32 {
    if (history and hay[0] == '-') return max_bonus;
    const has_white = mask >> white_bit & 1 != 0;
    return if (has_white or t.eql(0, hay[0])) bonus_boundary_white else bonus_boundary_delim;
}

/// A bound that no score of a matching line exceeds, computed from the line's
/// mask and a few of its bytes. A search that keeps only its best hits uses it
/// to skip scoring lines that cannot be among them.
///
/// Asserts that the line is not empty.
pub fn upperBound(q: *const Query, hay: []const u8, mask: u64) u32 {
    assert(hay.len > 0);
    var base: u32 = 0;
    for (q.slice()) |*t| base += maxTermScore(t.len, bestBonus(t, hay, mask, q.history));
    if (q.history or q.content) return base;
    return base + nameBonus(base, q.len == 1 and mayEqualName(&q.terms[0], pathOf(hay)));
}

/// Whether the query is one term that equals the file name, or the name
/// without its extension. A term as long as a text that it matches equals it.
fn equalsName(q: *const Query, name: []const u8) bool {
    if (q.len != 1) return false;
    const t = &q.terms[0];
    // The term can only equal the name without its extension when the dot
    // comes right after as many characters as the term has. Most names fail
    // that test, which costs one comparison.
    if (name.len != t.len) {
        if (name.len < t.len or name[t.len] != '.') return false;
        const extension = name[t.len + 1 ..];
        if (extension.len > max_extension) return false;
        if (std.mem.findScalar(u8, extension, '.') != null) return false;
    }
    for (name[0..t.len], 0..) |c, i| {
        if (!t.eql(i, c)) return false;
    }
    return true;
}

/// A line that contains "/" is treated as a path, and its last component as
/// a file name. A term counts toward the bonus when its best match ends in
/// the file name, as that of "srcmain" does in "src/main.zig", or when it
/// can match inside the file name. The bonus is a share of what those terms
/// scored, so it cannot lift a weak match over a strong one, and a query
/// that is all in the file name earns more than one that only touches it.
/// `hay` is the line as `pathOf` gives it, the file name starts at
/// `name_start`, `scored` holds the result of each term, and `base` is the
/// sum of their scores.
///
/// A line with neither "/" nor a space is treated as a bare file name, so
/// that a file in the top directory does not rank below the same name in a
/// subdirectory.
fn fileNameBonus(
    q: *const Query,
    hay: []const u8,
    name_start: usize,
    scored: []const Scored,
    base: u32,
) u32 {
    const name = hay[name_start..];
    var in_name = base;
    if (name_start > 0) {
        in_name = 0;
        var span: Span = .{};
        for (q.slice(), scored) |*t, term_scored| {
            if (term_scored.in_name or locateTerm(t, name, &span)) in_name += term_scored.score;
        }
        if (in_name == 0) return 0;
    } else if (std.mem.findScalar(u8, hay, ' ') != null) return 0;
    return if (equalsName(q, name)) nameBonus(base, true) else nameBonus(in_name, false);
}

const PositionMode = enum { reference, full, first };

/// The scalar form of the scoring pass, which also recovers the alignment.
fn termPositions(
    t: *const Term,
    hay: []const u8,
    history: bool,
    s: *Scratch,
    positions: []u32,
    comptime mode: PositionMode,
) ?u32 {
    var span: Span = .{};
    if (!locateTerm(t, hay, &span)) return null;
    return locatedPositions(t, hay, history, s, &span, positions, mode);
}

fn locatedPositions(
    t: *const Term,
    hay: []const u8,
    history: bool,
    s: *Scratch,
    span: *Span,
    positions: []u32,
    comptime mode: PositionMode,
) u32 {
    const out = if (mode == .first) positions[0..1] else positions;
    if (singleOrHistoryRun(t, hay, span.first[0], history)) |run| {
        for (out, 0..) |*pos, i| pos.* = @intCast(run.at + i);
        return run.score;
    }
    if (mode != .reference and perfectRun(t, hay, span)) {
        @memcpy(out, span.first[0..out.len]);
        return maxTermScore(t.len, max_bonus);
    }
    findEnd(t, hay, span);
    if (mode != .reference) {
        if (span.unique(t)) {
            @memcpy(out, span.first[0..out.len]);
            return scorePositions(hay, span.first[0..t.len]);
        }
        if (winningRunStart(t, hay, span)) |start| {
            for (out, 0..) |*pos, i| pos.* = @intCast(start + i);
            return scoreFrom(hay, start, span.first[1..t.len]);
        }
    }
    if (!fitsScoringPass(t, span)) {
        greedyPositions(t, hay, span, positions);
        return scorePositions(hay, positions);
    }
    fillWindow(t, hay, span.first[0], span.end, s);
    if (mode == .first and t.continuations != 0 and span.first[0] == span.last[0]) {
        if (vectorScore(t, span, 0, s, null)) |value| {
            out[0] = span.first[0];
            return value.score;
        }
    }
    return scoreRuns(t, span, 0, s, out).score;
}

fn scoreRuns(t: *const Term, span: *const Span, name_start: usize, s: *Scratch, positions: ?[]u32) Scored {
    const start = span.first[0];
    const w: usize = span.end - start;
    const cells = s.cells[0 .. w * t.len];
    @memset(cells, .{});
    for (t.slice(), 0..) |char, i| {
        if (t.continues(i)) continue;
        var from: usize = span.first[i] - start;
        if (i > 0) from = @max(from, span.first[i - 1] - start + 2);
        if (from >= w) continue;
        var source: usize = if (i == 0) 0 else span.first[i - 1] - start;
        var decayed: u16 = 0;
        var prev_col: usize = source;
        for (from..w) |j| {
            if (i != 0) {
                while (prev_col <= j - 2) : (prev_col += 1) {
                    const prev = cells[(i - 1) * w + prev_col].score;
                    decayed -|= 1;
                    if (prev != 0 and prev >= decayed) {
                        decayed = prev;
                        source = prev_col;
                    }
                }
            }
            if (s.folded[j] != char) continue;
            var run = s.bonus[j];
            var score: u16 = if (i == 0)
                score_match + 2 * @as(u16, run)
            else
                (decayed -| gap_start) + score_match + run;
            if (positions != null) s.gap_from[i * w + j] = @intCast(source);
            var k: usize = 0;
            while (true) {
                const cell = &cells[(i + k) * w + j + k];
                if (cell.score >= score and cell.run >= run) break;
                if (score > cell.score or (score == cell.score and run > cell.run)) {
                    cell.* = .{ .score = score, .run = run, .len = @intCast(k + 1) };
                }
                k += 1;
                if (i + k == t.len or j + k == w or t.chars[i + k] != s.folded[j + k]) break;
                const bonus = s.bonus[j + k];
                if (bonus >= bonus_boundary) run = @max(run, bonus);
                score += score_match + @max(bonus, run, bonus_consecutive);
            }
        }
    }

    var i: usize = t.len - 1;
    var j: usize = span.first[i] - start;
    const last = cells[i * w ..];
    for (j..w) |col| {
        if (last[col].score > last[j].score) j = col;
    }
    const result = Scored{ .score = last[j].score, .in_name = start + j >= name_start };
    if (positions) |out| {
        while (true) {
            const n = cells[i * w + j].len;
            assert(n != 0);
            if (out.len == 1) {
                if (n == i + 1) out[0] = @intCast(start + j - i);
            } else {
                for (0..n) |offset| out[i - offset] = @intCast(start + j - offset);
            }
            if (n == i + 1) break;
            const first = (i + 1 - n) * w + j + 1 - n;
            j = s.gap_from[first];
            i -= n;
        }
    }
    return result;
}

// Tests

const testing = std.testing;

const Padded = struct {
    buf: [4096 + pad]u8 = @splat(0xaa),
    len: usize = 0,

    fn of(text: []const u8) Padded {
        var p: Padded = .{};
        @memcpy(p.buf[0..text.len], text);
        p.len = text.len;
        return p;
    }

    fn line(p: *const Padded) []const u8 {
        return p.buf[0..p.len];
    }
};

fn testScore(query: []const u8, text: []const u8) ?u32 {
    const S = struct {
        var matcher: Matcher = .{};
    };
    const q = Query.parse(query);
    const p = Padded.of(text);
    if (q.mask & lineMask(text) != q.mask) return null;
    return S.matcher.score(&q, p.line());
}

test "a term matches its characters in order" {
    try testing.expect(testScore("abc", "a_b_c") != null);
    try testing.expect(testScore("abc", "a_c_b") == null);
    try testing.expect(testScore("abc", "ab") == null);
    try testing.expect(testScore("abc", "") == null);
    try testing.expect(testScore("a", "bbb") == null);
    try testing.expect(testScore("zz", "z") == null);
    try testing.expect(testScore("zz", "zaz") != null);
}

test "the fuzzy file check agrees with searching each line" {
    var prng: std.Random.DefaultPrng = .init(47);
    const rand = prng.random();
    const alphabet = "abcABC \n\n";
    var matcher: Matcher = .{};
    var bytes: [5 * scan_len]u8 = undefined;
    for ([_][]const u8{ "abc", "aaB", "abc cb", "abc b c", "zz" }) |text| {
        const query = Query.parse(text);
        for (0..1000) |_| {
            const data = bytes[0..rand.intRangeAtMost(usize, 0, bytes.len)];
            for (data) |*c| c.* = alphabet[rand.uintLessThan(usize, alphabet.len)];
            var lines = std.mem.splitScalar(u8, data, '\n');
            const expected = while (lines.next()) |line| {
                if (matcher.locate(&query, line)) break true;
            } else false;
            try testing.expectEqual(expected, query.hasFuzzyMatch(data));
        }
    }
}

test "matching is smart case" {
    try testing.expect(testScore("readme", "README.md") != null);
    try testing.expect(testScore("Readme", "README.md") == null);
    try testing.expect(testScore("README", "README.md") != null);
    try testing.expect(testScore("README", "readme.md") == null);
    try testing.expect(testScore("r", "R") != null);
    try testing.expect(testScore("R", "r") == null);
}

test "ignore case applies to every fuzzy term" {
    var matcher: Matcher = .{};
    const options: Options = .{ .ignore_case = true };
    var program: Regex = undefined;
    const query = try options.parse("RdMe ZG", &program);
    const path = Padded.of("src/readme.zig");
    try testing.expect(matcher.score(&query, path.line()) != null);
    try testing.expect(matcher.score(&query, Padded.of("src/readme.txt").line()) == null);
}

test "literal matches keep spaces and report the first byte range" {
    var matcher: Matcher = .{};
    const options: Options = .{ .kind = .literal, .ignore_case = true };
    var program: Regex = undefined;
    const query = try options.parse("A b", &program);
    try testing.expectEqual(0, matcher.score(&query, "éa B a b").?);
    try testing.expect(matcher.score(&query, "a  b") == null);
    var positions: [16]u32 = undefined;
    try testing.expectEqualSlices(u32, &.{ 2, 3, 4 }, matcher.sortedPositions(&query, "éa B a b", &positions));
    const spaces = try options.parse("  ", &program);
    try testing.expect(!spaces.isEmpty());
    const empty = try options.parse("", &program);
    try testing.expect(empty.isEmpty());
    try testing.expectEqual(0, matcher.sortedPositions(&empty, "", &positions).len);
}

test "the file name starts after the last slash" {
    try testing.expectEqual(0, nameStart(Padded.of("").line()));
    try testing.expectEqual(0, nameStart(Padded.of("main.zig").line()));
    try testing.expectEqual(1, nameStart(Padded.of("/").line()));
    try testing.expectEqual(4, nameStart(Padded.of("src/main.zig").line()));
    var p: Padded = .{};
    @memset(p.buf[0..300], 'x');
    p.len = 300;
    try testing.expectEqual(0, nameStart(p.line()));
    for ([_]usize{ 0, 31, 32, 63, 64, 200, 299 }) |slash| {
        p.buf[slash] = '/';
        try testing.expectEqual(slash + 1, nameStart(p.line()));
    }
}

test "every term must match, in any order" {
    try testing.expect(testScore("foo bar", "bar/foo") != null);
    try testing.expect(testScore("foo bar", "foo/baz") == null);
    try testing.expect(testScore("  foo   bar ", "bar foo") != null);
}

test "scores follow the bonus rules" {
    // 16 + 2 * 10 for the first character at the line start, then two
    // characters that inherit its bonus: 2 * (16 + 10).
    try testing.expectEqual(88, testScore("foo", "foo bar").?);
    // After a delimiter the bonus is 9: (16 + 18) + 2 * (16 + 9) = 84. The
    // query equals the file name, which adds 84 / 5 * 2.
    try testing.expectEqual(84 + 32, testScore("foo", "x/foo").?);
    // A gap of one costs 3: (16 + 20) - 3 + (16 + 8) for "b" after "_".
    try testing.expectEqual(57, testScore("ab", "a_b c").?);
    // A longer gap costs 1 more per character: 36 - 5 + 16.
    try testing.expectEqual(47, testScore("ab", "axxxb c").?);
    try testing.expectEqual(36, testScore("a", "a b").?);
    try testing.expectEqual(16, testScore("a", "ba c").?);
    // camelCase boundary.
    try testing.expectEqual(16 + 2 * 7, testScore("B", "fooBar baz").?);
    // A line without "/" or a space is a file name: 88 + 88 / 5 * 2.
    try testing.expectEqual(88 + 34, testScore("foo", "foo").?);
    // The name without its extension counts as the name.
    try testing.expectEqual(88 + 34, testScore("foo", "foo.c").?);
    try testing.expectEqual(88 + 14, testScore("foo", "foo.c.d").?);
    try testing.expectEqual(88 + 14, testScore("foo", "foob.c").?);
}

test "ranking prefers word starts, runs and short gaps" {
    const better = struct {
        fn f(q: []const u8, a: []const u8, b: []const u8) !void {
            const sa = testScore(q, a).?;
            const sb = testScore(q, b).?;
            if (sa <= sb) {
                const format = "query '{s}': '{s}' scored {d}, '{s}' scored {d}\n";
                std.debug.print(format, .{ q, a, sa, b, sb });
                return error.TestUnexpectedResult;
            }
        }
    }.f;
    try better("ff", "fuzzy-finder", "fuzzyfinder");
    try better("br", "fo-bar", "foob-r");
    try better("ff", "fuzzyfinder", "fuzzy-blurry-and-more-finder");
    try better("foob", "foobar", "foo-bar");
    try better("oob", "out-of-bound", "foobar");
    try better("main", "src/main.zig", "src/domain.zig");
    try better("main", "src/main.zig", "src/main/other.zig");
    try better("main", "main", "src/main.zig");
    try better("main", "main.zig", "src/main.zig");
    // A match that ends in the file name earns the bonus, even when it
    // starts in a directory.
    try better("srcmain", "a/src/main.zig", "a/%src%main.zig");
    try better("srcmain", "a/src/main.zig", "a/src/main/other.zig");
    // The name without its extension is as good as the whole name.
    try better("readme", "README.md", "vendor/zlib/README");
    try better("readme", "vendor/zlib/README", "vendor/zlib/README.md.orig");
    try better("main", "src/main/main.zig", "src/main/other.zig");
    // A directory is named by its last component, with or without the "/"
    // that ends the line.
    try better("src", "src/", "lib/src.zig");
    try better("src", "lib/src/", "lib/src/main.zig");
    try testing.expectEqual(testScore("foo", "x/foo").?, testScore("foo", "x/foo/").?);
    try testing.expectEqual(testScore("foo", "foo").?, testScore("foo", "foo/").?);
}

test "the bonus grows with the share of the query in the file name" {
    // Both terms are in the first file name, only "json" is in the second,
    // and neither is in the third.
    const both = testScore("conf json", "man/man3/Config::Any::JSON.3pm").?;
    const one = testScore("conf json", "lib/Config/Any/JSON.pm").?;
    const none = testScore("conf json", "lib/Config/JSON/x.pm").?;
    try testing.expect(both > one);
    try testing.expect(one > none);
    // A term that only reaches the extension does not outweigh a file name
    // that holds the whole query.
    const whole = testScore("build zig", "init/build.zig").?;
    try testing.expect(whole > testScore("build zig", "build-web/fuzz.zig").?);
}

test "history ranking gives no file name bonus" {
    // A command that holds a path does not outrank the same command
    // without one.
    try testing.expect(testScore("hay ver", "./zig-out/bin/hay version").? >
        testScore("hay ver", "hay version").?);
    var q = Query.parse("hay ver");
    q.history = true;
    var m: Matcher = .{};
    const path = Padded.of(" 3102  ./zig-out/bin/hay version");
    const bare = Padded.of(" 3110  hay version");
    const path_score = m.score(&q, path.line()).?;
    const bare_score = m.score(&q, bare.line()).?;
    try testing.expect(bare_score >= path_score);
    try testing.expectEqual(path_score, m.scoreReference(&q, path.line()).?);
    try testing.expect(upperBound(&q, path.line(), ~@as(u64, 0)) >= path_score);
    try testing.expect(m.locate(&q, path.line()));
    try testing.expect(m.boundLocated(&q, path.line(), ~@as(u64, 0)) >= path_score);
}

test "history scores and highlights option names at word starts" {
    var q = Query.parse("release");
    var m: Matcher = .{};
    const word = "lb show release-note";
    const flag = "zig build --release";
    try testing.expect(m.score(&q, word).? > m.score(&q, flag).?);
    q.history = true;
    const expected = m.score(&q, word).?;
    for ([_][]const u8{ flag, "run -release", "--release", "rg pre-release\t--RELEASE=safe" }) |line| {
        try testing.expectEqual(expected, m.score(&q, line).?);
        try testing.expectEqual(expected, m.scoreReference(&q, line).?);
        const mask = lineMask(line);
        try testing.expect(upperBound(&q, line, mask) >= expected);
        try testing.expect(m.locate(&q, line));
        try testing.expect(m.boundLocated(&q, line, mask) >= expected);
        var row: PrefixScores = .{};
        try testing.expectEqual(expected, m.scoreCached(&q, line, true, &row, false));
    }
    try testing.expect(m.score(&q, "git pre-release").? < expected);
    var pos: [7]u32 = undefined;
    try testing.expectEqual(7, m.positions(&q, "rg pre-release --release", &pos));
    try testing.expectEqualSlices(u32, &.{ 17, 18, 19, 20, 21, 22, 23 }, &pos);
    q = Query.parse("r");
    q.history = true;
    try testing.expectEqual(m.score(&q, word).?, m.score(&q, flag).?);
    try testing.expectEqual(1, m.positions(&q, "grep -r release", &pos));
    try testing.expectEqual(6, pos[0]);
}

test "the best alignment is found, not the first" {
    // The first "abc" subsequence is spread out. The run at the end is better.
    const spread = testScore("abc", "xaxbxc").?;
    const both = testScore("abc", "xaxbxc_abc").?;
    try testing.expect(both > spread);
}

test "a perfect run or a winning fixed suffix skips the scoring pass" {
    var matcher: Matcher = .{};
    const q = Query.parse("main");
    const lines = [_][]const u8{ "m/Main.zig", "m main", "mmain", "m/xain", "main/main", "m/ma-in" };
    for (lines, [_]usize{ 0, 0, 1, 1, 0, 1 }) |line, passes| {
        const expected = matcher.scoreReference(&q, line).?;
        try testing.expectEqual(expected, matcher.score(&q, line).?);
        try testing.expect(matcher.locate(&q, line));
        _ = matcher.boundLocated(&q, line, lineMask(line));
        var row: PrefixScores = .{};
        try testing.expectEqual(expected, matcher.scoreCached(&q, line, true, &row, false));
        try testing.expectEqual(passes, matcher.takeScoringPassCount());
    }
}

test "positions give the alignment that was scored" {
    var matcher: Matcher = .{};
    var out: [16]u32 = undefined;
    const q = Query.parse("fb");
    const p = Padded.of("foo_bar/foo-bar");
    const n = matcher.positions(&q, p.line(), &out);
    try testing.expectEqual(2, n);
    // Both "foo_bar" and "foo-bar" score the same; the leftmost wins.
    try testing.expectEqualSlices(u32, &.{ 0, 4 }, out[0..n]);

    const q2 = Query.parse("zig main");
    const p2 = Padded.of("src/main.zig");
    const n2 = matcher.positions(&q2, p2.line(), &out);
    try testing.expectEqual(7, n2);
    try testing.expectEqualSlices(u32, &.{ 4, 5, 6, 7, 9, 10, 11 }, out[0..n2]);
}

test "long lines fall back to the greedy pass" {
    var p: Padded = .{};
    @memset(p.buf[0..4000], 'x');
    p.buf[10] = 'a';
    p.buf[3000] = 'b';
    // The space keeps the line from counting as a file name.
    p.buf[3999] = ' ';
    p.len = 4000;
    var matcher: Matcher = .{};
    const q = Query.parse("ab");
    // The gap is long enough to cancel the score of "a", leaving that of "b".
    try testing.expectEqual(16, matcher.score(&q, p.line()).?);
    var out: [2]u32 = undefined;
    try testing.expectEqual(2, matcher.positions(&q, p.line(), &out));
    try testing.expectEqualSlices(u32, &.{ 10, 3000 }, &out);
}

test "the SIMD pass agrees with the scalar pass on random input" {
    var prng: std.Random.DefaultPrng = .init(0x5eed);
    const rand = prng.random();
    const alphabet = "abcABC/_-. 12";
    var matcher: Matcher = .{};
    var p: Padded = .{};
    var hits: usize = 0;
    for (0..20000) |round| {
        const max_len: usize = if (round % 50 == 0) 2500 else 90;
        const len = rand.intRangeAtMost(usize, 1, max_len);
        for (p.buf[0..len]) |*c| c.* = alphabet[rand.uintLessThan(usize, alphabet.len)];
        // Paths have no whitespace, and the bounds allow such lines less.
        if (round % 3 == 0) std.mem.replaceScalar(u8, p.buf[0..len], ' ', '/');
        p.len = len;
        var text: [20]u8 = undefined;
        const qlen = rand.intRangeAtMost(usize, 1, if (round % 7 == 0) 20 else 5);
        for (text[0..qlen]) |*c| c.* = alphabet[rand.uintLessThan(usize, alphabet.len - 1)];
        const q = Query.parse(text[0..qlen]);
        if (q.len == 0) continue;
        const t = &q.terms[0];

        var pos: [max_term_len]u32 = undefined;
        const want = termPositions(t, p.line(), false, &matcher.scratch, pos[0..t.len], .reference);
        var span: Span = .{};
        const split = rand.uintLessThan(usize, len + 1);
        const got: ?Scored = if (locateTerm(t, p.line(), &span))
            scoreTerm(t, p.line(), &span, false, split, false, &matcher.scratch, null, false)
        else
            null;
        try testing.expectEqual(want, if (got) |scored| scored.score else null);
        // The search bounds a line between locating and scoring it.
        const located = matcher.locate(&q, p.line());
        const tight = if (located) matcher.boundLocated(&q, p.line(), lineMask(p.line())) else 0;
        const whole: ?u32 = if (located) matcher.scoreLocated(&q, p.line(), true) else null;
        try testing.expectEqual(matcher.scoreReference(&q, p.line()), whole);
        const bound = upperBound(&q, p.line(), lineMask(p.line()));
        if (whole) |total| {
            try testing.expect(total <= bound);
            try testing.expect(total <= tight);
        }
        if (want) |score| {
            hits += 1;
            // The alignment is valid and scores what the pass reported.
            for (pos[0..t.len], 0..) |at, i| {
                try testing.expect(at < len);
                try testing.expectEqual(t.chars[i], p.buf[at] | t.fold[i]);
                if (i > 0) try testing.expect(at > pos[i - 1]);
            }
            try testing.expectEqual(score, scorePositions(p.line(), pos[0..t.len]));
            // Both passes agree on whether the best alignment ends at or
            // after a given column.
            try testing.expectEqual(pos[t.len - 1] >= split, got.?.in_name);
        }
    }
    try testing.expect(hits > 2000);
}

test "the vector bonus agrees with the table" {
    var prng: std.Random.DefaultPrng = .init(11);
    const rand = prng.random();
    const alphabet = "abzAZ09 \t/,:;|._-\x80\xff@[`{";
    var s: Scratch = .{};
    var p: Padded = .{};
    for (0..500) |_| {
        const len = rand.intRangeAtMost(usize, 1, 200);
        for (p.buf[0..len]) |*c| c.* = alphabet[rand.uintLessThan(usize, alphabet.len)];
        p.len = len;
        const start = rand.uintLessThan(usize, len);
        fillWindow(&Term.init("x"), p.line(), start, len, &s);
        for (start..len) |i| try testing.expectEqual(bonusAt(p.line(), i), s.bonus[i - start]);
    }
}

test "a line mask never rejects a matching line" {
    var prng: std.Random.DefaultPrng = .init(7);
    const rand = prng.random();
    var p: Padded = .{};
    for (0..2000) |_| {
        const len = rand.intRangeAtMost(usize, 1, 60);
        rand.bytes(p.buf[0..len]);
        p.len = len;
        // Take a subsequence of the line as the query, avoiding spaces.
        var text: [8]u8 = undefined;
        var n: usize = 0;
        var next: usize = 0;
        for (p.buf[0..len], 0..) |c, index| {
            if (n != 0 and index != next and c & 0xc0 == 0x80) continue;
            if (n < text.len and c != ' ' and c != 0 and rand.boolean()) {
                text[n] = c;
                n += 1;
                next = index + 1;
            }
        }
        if (n == 0) continue;
        const q = Query.parse(text[0..n]);
        try testing.expect(q.mask & lineMask(p.line()) == q.mask);
        var matcher: Matcher = .{};
        try testing.expect(matcher.score(&q, p.line()) != null);
    }
}

test "checked queries reject excess terms and bytes" {
    const eight = try Query.parseChecked("one two 3 4   5 6 7 8 ");
    try testing.expectEqual(8, eight.len);
    try testing.expectError(error.TooManyTerms, Query.parseChecked("one two 3 4 5 6 7 8 nine"));
    const x: [64]u8 = @splat('x');
    const full = try Query.parseChecked(&x);
    try testing.expectEqual(64, full.terms[0].len);
    try testing.expectError(error.TermTooLong, Query.parseChecked(&x ++ "A"));
    try testing.expectError(error.TermTooLong, Query.parseChecked(x[0..63] ++ "é"));
}

test "UTF-8 characters match only as complete sequences" {
    var m: Matcher = .{};
    var pos: [max_term_len]u32 = undefined;
    try testing.expectEqual(null, testScore("é", "àΩ"));
    try testing.expectEqual(null, testScore("界", "畑二"));
    try testing.expectEqual(null, testScore("é", "\xc3-\xa9"));
    try testing.expect(testScore("é", "àΩé") != null);
    try testing.expect(testScore("aé", "A--é") != null);
    try testing.expectEqual(null, testScore("Aé", "a--é"));
    const mixed = Query.parse("字a🧪");
    const padding: [2 * scan_len]u8 = @splat('x');
    for (0..scan_len) |start| {
        const data = (&padding ++ "字" ++ &padding ++ "A" ++ &padding ++ "🧪")[start..];
        try testing.expect(!mixed.hasFuzzyMatch(data[0 .. data.len - 1]));
        try testing.expect(mixed.hasFuzzyMatch(data));
        try testing.expect(m.locate(&mixed, data));
        try testing.expectEqual(data.len - 1, m.spans[0].first[7]);
    }
    const q = Query.parse("éa⭐");
    const gap: [3000]u8 = @splat('x');
    for ([_][]const u8{ "àΩé--a⭐", "àΩé" ++ &gap ++ "a⭐" }) |line| {
        try testing.expect(m.locate(&q, line));
        const bound = m.boundLocated(&q, line, lineMask(line));
        const score = m.scoreLocated(&q, line, true);
        try testing.expect(score <= bound);
        try testing.expectEqual(m.scoreReference(&q, line).?, score);
        try testing.expectEqual(6, m.positions(&q, line, &pos));
        try testing.expectEqualSlices(u32, &.{ 4, 5 }, pos[0..2]);
        try testing.expectEqual(line.len - 3, pos[3]);
        try testing.expectEqual(pos[3] + 1, pos[4]);
        try testing.expectEqual(pos[3] + 2, pos[5]);
    }
}

fn bestAlignment(t: *const Term, line: []const u8, pos: []u32, i: usize, from: usize) u32 {
    if (i == t.len) return scorePositions(line, pos);
    var best: u32 = 0;
    for (from..line.len) |at| {
        if (!t.eql(i, line[at])) continue;
        pos[i] = @intCast(at);
        best = @max(best, bestAlignment(t, line, pos, i + 1, at + 1));
    }
    return best;
}

test "both scoring paths agree with exhaustive alignments" {
    var m: Matcher = .{};
    var pos: [max_term_len]u32 = undefined;
    var q = Query.parse("aaab");
    q.history = true;
    try testing.expectEqual(82, m.score(&q, "baaAab").?);
    try testing.expectEqual(4, m.positions(&q, "baaAab", &pos));
    try testing.expectEqualSlices(u32, &.{ 1, 3, 4, 5 }, pos[0..4]);
    var prng: std.Random.DefaultPrng = .init(549621);
    const rand = prng.random();
    const letters = "aabbbAB__a/";
    for (0..10000) |_| {
        var line: [14]u8 = undefined;
        var needle: [10]u8 = undefined;
        var n: usize = 0;
        for (&line) |*c| {
            c.* = letters[rand.uintLessThan(usize, letters.len)];
            if (n < needle.len and rand.boolean()) {
                needle[n] = std.ascii.toLower(c.*);
                n += 1;
            }
        }
        if (n == 0) continue;
        q = Query.parse(needle[0..n]);
        q.history = true;
        const best = bestAlignment(&q.terms[0], &line, pos[0..n], 0, 0);
        try testing.expectEqual(best, m.score(&q, &line).?);
        try testing.expectEqual(best, m.scoreReference(&q, &line).?);
        try testing.expectEqual(n, m.positions(&q, &line, &pos));
        try testing.expectEqual(best, scorePositions(&line, pos[0..n]));
        var reference: [max_term_len]u32 = undefined;
        _ = termPositions(&q.terms[0], &line, false, &m.scratch, reference[0..n], .reference).?;
        q.history = false;
        try testing.expectEqual(n, m.positions(&q, &line, &pos));
        try testing.expectEqualSlices(u32, reference[0..n], pos[0..n]);
        try testing.expectEqual(reference[0], m.firstPosition(&q, &line));
    }
}

test "Unicode scores and columns agree with scalar alignment" {
    var prng: std.Random.DefaultPrng = .init(47231);
    const rng = prng.random();
    const pieces = [_][]const u8{ "é", "ê", "a", "A", "界", "畑", "😀", "😁", "_", "1", "/" };
    var matcher: Matcher = .{};
    var positions: [max_term_len]u32 = undefined;
    for (0..2000) |_| {
        var buffer: [384]u8 = undefined;
        var text: [max_term_len]u8 = undefined;
        var len: usize = 0;
        var n: usize = 0;
        for (0..rng.intRangeAtMost(usize, 8, 96)) |i| {
            const piece = pieces[rng.uintLessThan(usize, pieces.len)];
            @memcpy(buffer[len..][0..piece.len], piece);
            len += piece.len;
            if ((i == 1 or rng.uintLessThan(u8, 6) == 0) and n + piece.len <= text.len) {
                @memcpy(text[n..][0..piece.len], piece);
                n += piece.len;
            }
        }
        const line = buffer[0..len];
        var q = Query.parse(text[0..n]);
        const expected = matcher.scoreReference(&q, line).?;
        try testing.expectEqual(expected, matcher.score(&q, line).?);
        _ = matcher.boundLocated(&q, line, lineMask(line));
        try testing.expectEqual(expected, matcher.scoreLocated(&q, line, true));
        q.content = true;
        const base = termPositions(&q.terms[0], line, false, &matcher.scratch, positions[0..n], .reference).?;
        var column: u32 = undefined;
        try testing.expect(matcher.locate(&q, line));
        try testing.expectEqual(base, matcher.scoreAndColumn(&q, line, &column));
        try testing.expectEqual(positions[0], column);
    }
}

test "the first column uses the earliest winning position across terms" {
    var m: Matcher = .{};
    var pos: [max_terms * max_term_len]u32 = undefined;
    const gap: [2500]u8 = @splat('x');
    const cases = [_][2][]const u8{
        .{ "ab", "xxab ab" },
        .{ "ab", "ab ab" },
        .{ "éa", "xéa éa" },
        .{ "foo bar", "xfoo bar --foo" },
        .{ "level err", "xerr ERROR level" },
        .{ "aaab", "baaAab" },
        .{ "aba", "a" ++ &gap ++ "aba" },
    };
    for (cases) |case| {
        var q = Query.parse(case[0]);
        for ([_]bool{ false, true }) |history| {
            q.history = history;
            var count: usize = 0;
            for (q.slice()) |*t| {
                _ = termPositions(t, case[1], history, &m.scratch, pos[count..][0..t.len], .reference).?;
                count += t.len;
            }
            std.mem.sortUnstable(u32, pos[0..count], {}, std.sort.asc(u32));
            try testing.expectEqual(pos[0], m.firstPosition(&q, case[1]));
            var actual: [max_terms * max_term_len]u32 = undefined;
            try testing.expectEqualSlices(u32, pos[0..count], m.sortedPositions(&q, case[1], &actual));
            if (!history) {
                q.content = true;
                const expected = m.score(&q, case[1]).?;
                var column: u32 = undefined;
                try testing.expectEqual(expected, m.scoreAndColumn(&q, case[1], &column));
                try testing.expectEqual(pos[0], column);
                q.content = false;
            }
        }
    }
}

test "vector tails stop at every line boundary" {
    var buf: [3 * scan_len]u8 = @splat('z');
    var matcher: Matcher = .{};
    const query = Query.parse("az");
    const miss = Query.parse("zz");
    for (2..buf.len) |len| {
        const line = buf[0..len];
        @memset(line, 'a');
        line[len - 1] = 'z';
        try testing.expect(matcher.locate(&query, line));
        try testing.expectEqual(len - 1, matcher.spans[0].first[1]);
        try testing.expect(!matcher.locate(&miss, line));
        try testing.expectEqual(matcher.scoreReference(&query, line), matcher.score(&query, line));
        line[len - 1] = 'a';
        line[len / 2] = 'z';
        try testing.expect(!matcher.locate(&miss, line));
        try testing.expect(matcher.locate(&query, line));
        _ = matcher.boundLocated(&query, line, lineMask(line));
        try testing.expectEqual(len / 2, matcher.spans[0].last[1]);
        try testing.expectEqual(len / 2 - 1, matcher.spans[0].last[0]);
    }
}

test "only cache sampling and saving count scoring passes" {
    var matcher: Matcher = .{};
    const q = Query.parse("mn");
    const line = "main.zig";
    const expected = matcher.score(&q, line).?;
    try testing.expectEqual(0, matcher.takeScoringPassCount());
    try testing.expect(matcher.locate(&q, line));
    try testing.expectEqual(expected, matcher.scoreCached(&q, line, false, null, false));
    try testing.expectEqual(1, matcher.takeScoringPassCount());
    var row: PrefixScores = .{};
    try testing.expectEqual(expected, matcher.scoreCached(&q, line, false, &row, false));
    try testing.expectEqual(1, matcher.takeScoringPassCount());
    try testing.expect(row.usable());
}

test "ambiguous or incomplete rows cannot be reused" {
    var matcher: Matcher = .{};
    var row: PrefixScores = .{};
    const gap: [255]u8 = @splat('x');
    const lines = [_][]const u8{ "baaAab", "a_bbbbbb", "a" ++ &gap ++ "b" };
    for (lines, [_][]const u8{ "aa", "ab", "ab" }) |line, text| {
        const query = Query.parse(text);
        try testing.expect(matcher.locate(&query, line));
        const score = matcher.scoreCached(&query, line, false, &row, false);
        try testing.expectEqual(matcher.scoreReference(&query, line).?, score);
        try testing.expect(!row.usable());
    }
}

test "stored endpoints agree with the reference scorer on growing queries" {
    var prng: std.Random.DefaultPrng = .init(472291);
    const rng = prng.random();
    const chars = "abcABC/x-_.12z";
    var reused: usize = 0;
    var m: Matcher = .{};
    var line: [2600]u8 = undefined;
    var query: [64]u8 = undefined;
    for (0..4000) |i| {
        const len = if (i % 200 == 0) line.len else rng.intRangeAtMost(usize, 5, 160);
        const hay = line[0..len];
        for (hay) |*c| c.* = chars[rng.uintLessThan(usize, chars.len)];
        const n = rng.intRangeAtMost(usize, 3, @min(query.len, len, if (i % 100 == 0) @as(usize, 64) else 18));
        var at: usize = 0;
        for (0..n) |j| {
            const next = rng.intRangeAtMost(usize, at, @min(at + 8, len - (n - j)));
            query[j] = if (i % 2 == 0) std.ascii.toLower(hay[next]) else hay[next];
            at = next + 1;
        }
        var state: PrefixScores = .{};
        var sensitive = false;
        for (2..n + 1) |z| {
            var q = Query.parse(query[0..z]);
            q.history = (i % 3 == 0);
            const ref = m.scoreReference(&q, hay) orelse return error.Missing;
            try testing.expect(m.locate(&q, hay));
            const bounded = rng.boolean();
            if (bounded) _ = m.boundLocated(&q, hay, lineMask(hay));
            const use = state.usable() and sensitive == q.terms[0].case_sensitive;
            if (use) reused += 1;
            const score = m.scoreCached(&q, hay, bounded, &state, use);
            if (score != ref) std.debug.print("line={s}, query={s}, reused={}\n", .{ hay, q.terms[0].slice(), use });
            try testing.expectEqual(ref, score);
            sensitive = q.terms[0].case_sensitive;
        }
    }
    try testing.expect(reused > 0);
}
