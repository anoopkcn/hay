const Syntax = @This();
const std = @import("std");
const Class = @import("ascii_class.zig").Class;
const Flag = enum { i, m, s, R, U, x };
const Flags = std.enums.EnumSet(Flag);

rest: []const u8,
flags: Flags = Flags.initOne(.m),

pub const Error = error{ InvalidFlags, InvalidClass, InvalidRange, InvalidEscape, InvalidRepeat, ProgramTooLarge };

pub fn peek(s: *Syntax) ?u8 {
    if (s.flags.contains(.x)) {
        s.rest = std.mem.trimStart(u8, s.rest, &std.ascii.whitespace);
        if (s.rest.len != 0 and s.rest[0] == '#') s.rest = "";
    }
    return if (s.rest.len != 0) s.rest[0] else null;
}

pub fn take(s: *Syntax, c: u8) bool {
    if (s.peek() != c) return false;
    s.rest = s.rest[1..];
    return true;
}

pub fn groupHeader(s: *Syntax) Error!enum { group, flags_only } {
    if (!s.take('?') or s.take(':')) return .group;
    var seen: Flags = .empty;
    var enable = true;
    var need_flag = true;
    while (s.rest.len != 0) {
        const c = s.rest[0];
        s.rest = s.rest[1..];
        switch (c) {
            ':', ')' => {
                if (need_flag) return error.InvalidFlags;
                return if (c == ':') .group else .flags_only;
            },
            '-' => {
                if (!enable) return error.InvalidFlags;
                enable = false;
                need_flag = true;
            },
            else => {
                const flag = std.meta.stringToEnum(Flag, &.{c}) orelse return error.InvalidFlags;
                if (seen.contains(flag)) return error.InvalidFlags;
                seen.insert(flag);
                s.flags.setPresent(flag, enable);
                need_flag = false;
            },
        }
    }
    return error.InvalidFlags;
}

pub const Repeat = struct { min: u16, max: ?u16, lazy: bool = false };

fn count(s: *Syntax) Error!u16 {
    s.rest = std.mem.trimStart(u8, s.rest, &std.ascii.whitespace);
    var digits: usize = 0;
    while (digits < s.rest.len and std.ascii.isDigit(s.rest[digits])) digits += 1;
    if (digits == 0) return error.InvalidRepeat;
    const n = std.fmt.parseInt(u16, s.rest[0..digits], 10) catch return error.ProgramTooLarge;
    s.rest = std.mem.trimStart(u8, s.rest[digits..], &std.ascii.whitespace);
    return n;
}

pub fn repetition(s: *Syntax) Error!?Repeat {
    const op = s.peek() orelse return null;
    switch (op) {
        '*', '+', '?', '{' => s.rest = s.rest[1..],
        else => return null,
    }
    var r: Repeat = switch (op) {
        '*' => .{ .min = 0, .max = null },
        '+' => .{ .min = 1, .max = null },
        '?' => .{ .min = 0, .max = 1 },
        '{' => counted: {
            const min = try s.count();
            var max: ?u16 = min;
            if (s.take(',')) {
                s.rest = std.mem.trimStart(u8, s.rest, &std.ascii.whitespace);
                max = if (s.peek() == '}') null else try s.count();
            }
            if (!s.take('}') or (max != null and max.? < min)) return error.InvalidRepeat;
            break :counted .{ .min = min, .max = max };
        },
        else => unreachable,
    };
    r.lazy = s.take('?') != s.flags.contains(.U);
    return r;
}

pub const Range = struct {
    low: u21 = 0,
    high: u21 = 0,
    class: ?Class = null,
    negated: bool = false,
    last: bool = true,

    pub fn contains(r: Range, c: u21, other: u21) bool {
        if (r.class) |class| {
            const hit = c < 128 and (class.matches(@intCast(c)) or (c != other and class.matches(@intCast(other))));
            return hit != r.negated;
        }
        return (c >= r.low and c <= r.high) or (other >= r.low and other <= r.high);
    }
};

fn hex(s: *Syntax, digits: usize) Error!u21 {
    const braced = s.take('{');
    var n: usize = 0;
    var code: u21 = 0;
    while (braced or n < digits) : (n += 1) {
        const c = s.peek() orelse return error.InvalidEscape;
        s.rest = s.rest[1..];
        if (braced and c == '}') break;
        const digit = std.fmt.charToDigit(c, 16) catch return error.InvalidEscape;
        if (code > 0x10ffff >> 4) return error.InvalidEscape;
        code = (code << 4) | digit;
    }
    if (n == 0 or !std.unicode.utf8ValidCodepoint(code)) return error.InvalidEscape;
    return code;
}

pub fn value(s: *Syntax) Error!Range {
    const escaped = s.take('\\');
    if (s.rest.len == 0) return error.InvalidEscape;
    const ch = decode(s.rest);
    s.rest = s.rest[ch.len..];
    const c: u21 = if (!escaped) ch.code else switch (ch.code) {
        'd', 'D' => return .{ .class = .digit, .negated = ch.code == 'D' },
        's', 'S' => return .{ .class = .space, .negated = ch.code == 'S' },
        'w', 'W' => return .{ .class = .word, .negated = ch.code == 'W' },
        'x' => try s.hex(2),
        'u' => try s.hex(4),
        'U' => try s.hex(8),
        'a' => 7,
        'f' => 12,
        'v' => 11,
        't' => '\t',
        'n' => '\n',
        'r' => '\r',
        else => if (ch.code < 128 and std.ascii.isAlphanumeric(@intCast(ch.code))) return error.InvalidEscape else ch.code,
    };
    return .{ .low = c, .high = c };
}

fn member(s: *Syntax) Error!Range {
    if (!std.mem.startsWith(u8, s.rest, "[:")) return s.value();
    s.rest = s.rest[2..];
    const negated = s.take('^');
    const end = std.mem.find(u8, s.rest, ":]") orelse return error.InvalidClass;
    const class = std.meta.stringToEnum(Class, s.rest[0..end]) orelse return error.InvalidClass;
    s.rest = s.rest[end + 2 ..];
    return .{ .class = class, .negated = negated };
}

pub fn range(s: *Syntax) Error!Range {
    var left = try s.member();
    if (s.peek() == '-') {
        const rest = s.rest;
        s.rest = rest[1..];
        if (s.peek() == ']') {
            s.rest = rest;
            return left;
        }
        const right = try s.member();
        if (left.class != null or right.class != null or right.low < left.low) return error.InvalidRange;
        left.high = right.low;
    }
    return left;
}

pub const Character = struct { code: u21, len: u3 };

pub fn decode(bytes: []const u8) Character {
    if (bytes[0] < 128) return .{ .code = bytes[0], .len = 1 };
    const invalid: Character = .{ .code = 0xfffd, .len = 1 };
    const len = std.unicode.utf8ByteSequenceLength(bytes[0]) catch return invalid;
    if (bytes.len < len) return invalid;
    return .{ .code = std.unicode.utf8Decode(bytes[0..len]) catch return invalid, .len = len };
}
