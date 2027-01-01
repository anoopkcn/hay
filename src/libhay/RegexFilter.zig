const RegexFilter = @This();
const std = @import("std");
const literal = @import("literal.zig");
const Lanes = @import("RegexLanes.zig");
const Regex = @import("Regex.zig");

const ClassRun = @import("ClassRun.zig");
const max_probes = 4;
const Choices = literal.Choices;

probes: [2 * max_probes]Choices = undefined,
count: usize = 0,
class_run: ?ClassRun = null,
short_run: ?ClassRun = null,
spaced: ?literal.Spaced = null,

pub fn init(required: *const Required, fold: bool) RegexFilter {
    var f: RegexFilter = .{ .class_run = required.class_run, .short_run = required.short_run };
    for (required.sets[0..required.count]) |*set| {
        const len = set.shortest();
        var beginnings: Choices = .{ .len = len };
        var endings: Choices = .{ .len = len };
        var same = true;
        for (set.items[0..set.count]) |*text| {
            beginnings.add(text.slice()[0..len], fold);
            endings.add(text.slice()[text.len - len ..], fold);
            same = same and text.len == len;
        }
        const ends_first = endings.comparisons() < beginnings.comparisons();
        f.probes[f.count] = if (ends_first) endings else beginnings;
        f.count += 1;
        if (same) continue;
        f.probes[f.count] = if (ends_first) beginnings else endings;
        f.count += 1;
    }
    return f;
}

pub const Texts = struct {
    const Text = struct {
        bytes: [Choices.max_len]u8 = undefined,
        len: usize = 0,

        fn slice(t: *const Text) []const u8 {
            return t.bytes[0..t.len];
        }
    };

    pub const none: Texts = .{ .count = 0 };
    pub const nothing: Texts = .{};

    items: [Choices.max_count]Text = @splat(.{}),
    count: usize = 1,

    pub fn add(t: *Texts, text: []const u8) bool {
        for (t.items[0..t.count]) |*item| if (std.mem.eql(u8, item.slice(), text)) return true;
        if (t.count == t.items.len or text.len > Choices.max_len) return false;
        t.items[t.count].len = text.len;
        @memcpy(t.items[t.count].bytes[0..text.len], text);
        t.count += 1;
        return true;
    }

    pub fn addCharacter(t: *Texts, c: u21) bool {
        if (c == '\n' or c == std.unicode.replacement_character) return false;
        var bytes: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(c, &bytes) catch return false;
        return t.add(bytes[0..len]);
    }

    fn joined(left: *const Texts, right: *const Texts) ?Texts {
        var result: Texts = .none;
        for (left.items[0..left.count]) |*a| for (right.items[0..right.count]) |*b| {
            var bytes: [2 * Choices.max_len]u8 = undefined;
            @memcpy(bytes[0..a.len], a.slice());
            @memcpy(bytes[a.len..][0..b.len], b.slice());
            if (!result.add(bytes[0 .. a.len + b.len])) return null;
        };
        return result;
    }

    fn either(left: *const Texts, right: *const Texts) ?Texts {
        var result = left.*;
        for (right.items[0..right.count]) |*text| if (!result.add(text.slice())) return null;
        return result;
    }

    fn shortest(t: *const Texts) usize {
        var len: usize = Choices.max_len;
        for (t.items[0..t.count]) |*text| len = @min(len, text.len);
        return len;
    }
};

pub const Required = struct {
    class_run: ?ClassRun = null,
    short_run: ?ClassRun = null,
    sets: [max_probes]Texts = undefined,
    count: usize = 0,

    fn add(r: *Required, set: *const Texts) void {
        const len = set.shortest();
        if (len == 0) return;
        var i: usize = 0;
        while (i < r.count) : (i += 1) {
            const other = &r.sets[i];
            const other_len = other.shortest();
            if (other_len < len or (other_len == len and other.count > set.count)) break;
            if (other.count == 1 and set.count == 1 and
                std.mem.find(u8, other.items[0].slice(), set.items[0].slice()) != null) return;
        }
        if (i == max_probes) return;
        r.count = @min(r.count + 1, max_probes);
        @memmove(r.sets[i + 1 .. r.count], r.sets[i .. r.count - 1]);
        r.sets[i] = set.*;
    }
};

pub const Found = struct {
    atom: ClassRun.Atom = .unknown,
    texts: ?Texts = null,
    required: Required = .{},

    pub fn either(left: *const Found, right: *const Found) Found {
        var result: Found = .{};
        if (left.texts) |*a| if (right.texts) |*b| {
            result.texts = a.either(b);
        };
        if (result.texts) |*texts| {
            result.required.add(texts);
        } else if (left.required.count != 0 and right.required.count != 0) {
            if (left.required.sets[0].either(&right.required.sets[0])) |set| result.required.add(&set);
        }
        return result;
    }
};

pub const Run = struct {
    classes: ClassRun.Builder = .{},
    required: Required = .{},
    texts: Texts = .nothing,
    whole: bool = true,

    pub fn extend(r: *Run, part: *const Found, min: u16, max: ?u16) void {
        r.classes.extend(part.atom, .{ part.required.short_run, part.required.class_run }, min, max);
        const texts = if (part.texts) |*t| t else {
            r.end();
            if (min != 0) for (part.required.sets[0..part.required.count]) |*set| r.required.add(set);
            return;
        };
        if (min == 0) {
            if (max != 1) return r.end();
            const optional = Texts.nothing.either(texts) orelse return r.end();
            r.texts = r.texts.joined(&optional) orelse return r.end();
            return;
        }
        for (0..@min(min, Choices.max_len)) |_| r.texts = r.texts.joined(texts) orelse next: {
            r.end();
            break :next texts.*;
        };
        if (min == max and min <= Choices.max_len) return;
        r.end();
        r.texts = texts.*;
    }

    fn end(r: *Run) void {
        r.required.add(&r.texts);
        r.texts = .nothing;
        r.whole = false;
    }

    pub fn finish(r: *Run) Found {
        r.required.add(&r.texts);
        r.required.class_run = r.classes.best;
        r.required.short_run = r.classes.short;
        return .{ .texts = if (r.whole) r.texts else null, .required = r.required };
    }
};

pub const Structure = union(enum) {
    spaced: literal.Spaced,
    class_run: ClassRun,

    fn find(shape: Structure, data: []const u8) ?usize {
        return switch (shape) {
            inline else => |value| value.find(data),
        };
    }
};

pub fn structures(f: *const RegexFilter) [3]?Structure {
    return .{
        if (f.spaced) |pair| .{ .spaced = pair } else null,
        if (f.short_run) |run| .{ .class_run = run } else null,
        if (f.class_run) |run| .{ .class_run = run } else null,
    };
}

pub const Probe = union(enum) {
    choices: Choices,
    structure: Structure,

    pub fn single(p: *const Probe) ?[]const u8 {
        if (p.* != .choices or p.choices.count != 1) return null;
        return p.choices.texts[0][0..p.choices.len];
    }

    pub fn find(p: *const Probe, data: []const u8, fold: bool) ?usize {
        return switch (p.*) {
            .choices => |*choices| choices.find(data, fold),
            .structure => |shape| shape.find(data),
        };
    }
};

pub const Selector = struct {
    pub const sample_size = 1024;
    const samples = 8;
    const sample_interval = 1024 * 1024;

    const rejected_interval = 32 << 10;
    selected: Probe = undefined,
    enabled: bool = false,
    rejected: bool = false,
    remaining: usize = 0,
    reject_interval: usize = rejected_interval,
    fixed: literal.Plan = .{},
    adaptive: bool = false,

    pub fn find(s: *Selector, probe: *const Probe, data: []const u8, fold: bool) ?usize {
        if (s.adaptive and probe == &s.selected) return s.fixed.scan(data, probe.single().?, fold);
        return probe.find(data, fold);
    }

    pub fn choose(s: *Selector, f: *const RegexFilter, data: []const u8, fold: bool) ?*const Probe {
        if (f.count == 0 and f.class_run == null and f.short_run == null and f.spaced == null) return null;
        if (s.remaining == 0 or (!s.enabled and data.len >= s.reject_interval)) {
            const sample = data[0..@min(data.len, sample_interval)];
            if (rarest(f, sample, fold)) |chosen| {
                s.selected = chosen;
                if (chosen == .choices and chosen.choices.count != 1) s.selected.choices.selectBytes(sample, fold);
                s.enabled = true;
                s.rejected = false;
                s.remaining = sample_interval;
                s.reject_interval = rejected_interval;
            } else {
                if (s.rejected) s.reject_interval = @min(s.reject_interval * 2, sample_interval);
                s.enabled = false;
                s.rejected = true;
                s.remaining = s.reject_interval;
            }
        }
        s.remaining -|= data.len;
        if (!s.enabled) return null;
        const p = &s.selected;
        s.adaptive = if (p.single()) |text| s.fixed.begin(data, text) != null else false;
        return p;
    }

    fn rarest(f: *const RegexFilter, data: []const u8, fold: bool) ?Probe {
        const total = sampledLines(data, null, fold, std.math.maxInt(usize));
        var fewest = total - total / 4 + 1;
        var selected: ?Probe = null;
        for (f.probes[0..f.count]) |*texts| {
            const probe: Probe = .{ .choices = texts.* };
            const lines = sampledLines(data, &probe, fold, fewest);
            if (lines >= fewest) continue;
            if (lines == 0) return probe;
            selected = probe;
            fewest = lines;
        }
        for (f.structures()) |option| {
            const shape = option orelse continue;
            const probe: Probe = .{ .structure = shape };
            const limit = @min(fewest, 1 + switch (shape) {
                .spaced => total / 4,
                .class_run => total / 32,
            });
            const lines = sampledLines(data, &probe, fold, limit);
            if (lines >= limit) continue;
            if (lines == 0) return probe;
            selected = probe;
            fewest = lines;
        }
        return selected;
    }

    fn sampledLines(data: []const u8, probe: ?*const Probe, fold: bool, limit: usize) usize {
        const stride = @max(sample_size, data.len / samples);
        var lines: usize = 0;
        var start: usize = 0;
        while (start < data.len) : (start += stride) {
            var rest = data[start..@min(start + sample_size, data.len)];
            const p = probe orelse {
                lines += std.mem.countScalar(u8, rest, '\n') + @as(usize, @intFromBool(rest[rest.len - 1] != '\n'));
                continue;
            };
            while (rest.len != 0) {
                const at = p.find(rest, fold) orelse break;
                if (lines + 1 >= limit) return limit;
                lines += 1;
                const end = std.mem.findScalarPos(u8, rest, at, '\n') orelse break;
                rest = rest[end + 1 ..];
            }
        }
        return lines;
    }
};

pub const Lines = struct {
    data: []const u8,
    probe: ?*const Probe = null,
    selector: ?*Selector = null,
    consecutive: u8 = 0,
    column: usize = 0,
    at_prefix: bool = false,
    fixed: ?literal.Lines = null,
    alternatives: ?*const literal.Alternatives = null,
    literals: ?*const @import("LiteralSet.zig") = null,
    match_len: usize = 0,
    matcher: ?*Regex.Matcher = null,
    fold: bool = false,
    start: usize = 0,
    end: usize = 0,
    number: usize = 0,

    pub fn next(it: *Lines) ?[]const u8 {
        if (it.end == it.data.len) return null;
        if (it.fixed) |*fixed| {
            const line = fixed.next() orelse return null;
            it.start = fixed.start;
            it.end = fixed.end;
            return line;
        }
        if (it.matcher) |m| {
            if (Lanes.next(m, it.data, it.end)) |line| {
                it.start = line.start;
                it.end = line.end + 1;
                return it.data[line.start..line.end];
            }
            it.end = m.progress.end;
            it.matcher = null;
            if (it.end == it.data.len) return null;
        }
        const rest = it.data[it.end..];
        const at = if (it.literals) |set| found: {
            const hit = set.find(rest) orelse return null;
            it.match_len = hit.end - hit.start;
            break :found hit.start;
        } else if (it.alternatives) |a|
            a.findFirst(rest) orelse return null
        else if (it.probe) |p|
            (if (it.selector) |s| s.find(p, rest, it.fold) else p.find(rest, it.fold)) orelse return null
        else
            0;
        it.start = it.end + literal.afterLastNewline(rest[0..at]);
        it.column = it.end + at - it.start;
        if (it.alternatives == null and it.literals == null and it.probe != null) {
            it.consecutive = if (it.start == it.end) it.consecutive + 1 else 0;
            if (it.consecutive == 32) {
                it.probe = null;
                if (it.selector) |s| s.remaining = 0;
            }
        }
        it.end += std.mem.findScalarPos(u8, rest, at, '\n').? + 1;
        return it.data[it.start .. it.end - 1];
    }

    pub fn exactSpan(it: *const Lines) ?Regex.Match {
        if (it.literals != null) return .{ .start = it.column, .end = it.column + it.match_len };
        if (it.fixed) |*fixed| return .{ .start = fixed.column, .end = fixed.column + fixed.text.len };
        if (it.alternatives) |alts| {
            const len = alts.matchLength(it.data[it.start + it.column]);
            return .{ .start = it.column, .end = it.column + len };
        }
        return null;
    }

    pub fn accepts(it: *const Lines, matcher: *Regex.Matcher, line: []const u8) bool {
        if (it.confirmed()) return true;
        if (it.at_prefix and it.probe != null) return matcher.matchesFrom(line, it.column);
        return matcher.matches(line);
    }

    pub fn confirmed(it: *const Lines) bool {
        return it.matcher != null or it.alternatives != null or it.literals != null or it.fixed != null;
    }

    pub fn nextNumbered(it: *Lines) ?[]const u8 {
        if (it.fixed) |*fixed| {
            fixed.number = it.number;
            const line = fixed.nextNumbered() orelse return null;
            it.start = fixed.start;
            it.end = fixed.end;
            it.number = fixed.number;
            return line;
        }
        const previous = it.end;
        const line = it.next() orelse return null;
        if (it.start != previous) it.number += std.mem.countScalar(u8, it.data[previous..it.start], '\n');
        it.number += 1;
        return line;
    }
};
