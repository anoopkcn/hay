//! Keys: what the interface reacts to, and how terminal bytes become keys.

const std = @import("std");
const assert = std.debug.assert;

pub const Key = union(enum) {
    /// One character to insert, as its UTF-8 bytes.
    text: Text,
    enter,
    /// The Escape key on its own.
    escape,
    /// Ctrl-C.
    cancel,
    backspace,
    delete,
    left,
    right,
    home,
    end,
    up,
    down,
    page_up,
    page_down,
    /// Ctrl-U: delete from the start of the prompt to the cursor.
    kill_line,
    /// Ctrl-W: delete the word before the cursor.
    kill_word,
    /// Ctrl-L: draw the whole interface again.
    redraw,
    tab,
    back_tab,

    pub const Text = struct {
        bytes: [4]u8,
        len: u3,

        pub fn slice(text: *const Text) []const u8 {
            return text.bytes[0..text.len];
        }
    };
};

pub const Parsed = union(enum) {
    /// A key, and the number of bytes it took.
    key: struct { Key, usize },
    /// This many bytes mean nothing to hay.
    ignored: usize,
    /// The bytes are the start of a longer sequence. A lone escape byte is
    /// one too: only the time that passes tells the Escape key from the
    /// start of an arrow key.
    incomplete,
};

/// Bytes after which an unfinished escape sequence is given up on.
const max_sequence = 32;

/// Reads one key from the start of `bytes`. Asserts that there is a byte.
pub fn parse(bytes: []const u8) Parsed {
    assert(bytes.len > 0);
    const c = bytes[0];
    const key: Key = switch (c) {
        0x1b => return parseEscape(bytes),
        '\r', '\n' => .enter,
        0x03 => .cancel,
        0x7f, 0x08 => .backspace,
        '\t' => .tab,
        'A' - 0x40 => .home,
        'B' - 0x40 => .left,
        'D' - 0x40 => .delete,
        'E' - 0x40 => .end,
        'F' - 0x40 => .right,
        'L' - 0x40 => .redraw,
        'N' - 0x40 => .down,
        'P' - 0x40 => .up,
        'U' - 0x40 => .kill_line,
        'W' - 0x40 => .kill_word,
        0x20...0x7e => return character(bytes[0..1]),
        0x80...0xff => {
            const len = std.unicode.utf8ByteSequenceLength(c) catch return .{ .ignored = 1 };
            if (bytes.len < len) return .incomplete;
            if (!std.unicode.utf8ValidateSlice(bytes[0..len])) return .{ .ignored = 1 };
            return character(bytes[0..len]);
        },
        else => return .{ .ignored = 1 },
    };
    return .{ .key = .{ key, 1 } };
}

fn character(bytes: []const u8) Parsed {
    var t: Key.Text = .{ .bytes = undefined, .len = @intCast(bytes.len) };
    @memcpy(t.bytes[0..bytes.len], bytes);
    return .{ .key = .{ .{ .text = t }, bytes.len } };
}

fn parseEscape(bytes: []const u8) Parsed {
    if (bytes.len == 1) return .incomplete;
    switch (bytes[1]) {
        // A control sequence: parameters, then one final byte.
        '[' => {
            const end = for (bytes[2..], 2..) |c, i| {
                if (c >= 0x40 and c <= 0x7e) break i;
            } else return if (bytes.len < max_sequence) .incomplete else .{ .ignored = bytes.len };
            const first = std.mem.sliceTo(bytes[2..end], ';');
            const first_parameter = std.fmt.parseInt(u8, first, 10) catch 0;
            const key: Key = switch (bytes[end]) {
                '~' => switch (first_parameter) {
                    1, 7 => .home,
                    3 => .delete,
                    4, 8 => .end,
                    5 => .page_up,
                    6 => .page_down,
                    else => return .{ .ignored = end + 1 },
                },
                'Z' => .back_tab,
                else => |final| arrow(final) orelse return .{ .ignored = end + 1 },
            };
            return .{ .key = .{ key, end + 1 } };
        },
        // What the arrow keys send in application mode.
        'O' => {
            if (bytes.len < 3) return .incomplete;
            const key = arrow(bytes[2]) orelse return .{ .ignored = 3 };
            return .{ .key = .{ key, 3 } };
        },
        0x1b => return .{ .key = .{ .escape, 1 } },
        // Alt with another key, which hay does not use.
        else => return .{ .ignored = 2 },
    }
}

fn arrow(final: u8) ?Key {
    return switch (final) {
        'A' => .up,
        'B' => .down,
        'C' => .right,
        'D' => .left,
        'H' => .home,
        'F' => .end,
        else => null,
    };
}

const testing = std.testing;

fn expectKey(expected: Key, len: usize, bytes: []const u8) !void {
    const key, const taken = parse(bytes).key;
    try testing.expectEqual(std.meta.activeTag(expected), std.meta.activeTag(key));
    try testing.expectEqual(len, taken);
}

test "plain keys" {
    try expectKey(.enter, 1, "\r");
    try expectKey(.cancel, 1, "\x03");
    try expectKey(.backspace, 1, "\x7f");
    try expectKey(.up, 1, "\x10rest");
    try expectKey(.kill_word, 1, "\x17");
    try expectKey(.redraw, 1, "\x0c");
    try testing.expectEqual(Parsed{ .ignored = 1 }, parse("\x00"));
}

test "text is one character at a time" {
    const key, const len = parse("ab").key;
    try testing.expectEqualStrings("a", key.text.slice());
    try testing.expectEqual(1, len);

    const wide, const wide_len = parse("\xc3\xa9x").key;
    try testing.expectEqualStrings("\xc3\xa9", wide.text.slice());
    try testing.expectEqual(2, wide_len);

    try testing.expectEqual(Parsed.incomplete, parse("\xe2\x82"));
    try testing.expectEqual(Parsed{ .ignored = 1 }, parse("\xff"));
    try testing.expectEqual(Parsed{ .ignored = 1 }, parse("\xc3x"));
}

test "escape sequences" {
    try expectKey(.up, 3, "\x1b[A");
    try expectKey(.down, 3, "\x1bOB");
    try expectKey(.page_down, 4, "\x1b[6~x");
    try expectKey(.delete, 4, "\x1b[3~");
    try expectKey(.back_tab, 3, "\x1b[Z");
    // An arrow key with a modifier.
    try expectKey(.right, 6, "\x1b[1;5C");
    try testing.expectEqual(Parsed.incomplete, parse("\x1b"));
    try testing.expectEqual(Parsed.incomplete, parse("\x1b["));
    try testing.expectEqual(Parsed.incomplete, parse("\x1b[1;"));
    try testing.expectEqual(Parsed{ .ignored = 5 }, parse("\x1b[15~"));
    try testing.expectEqual(Parsed{ .ignored = 2 }, parse("\x1bb"));
    try expectKey(.escape, 1, "\x1b\x1b[A");
}
