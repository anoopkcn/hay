//! The query being typed: its text and the cursor in it.

const Prompt = @This();

const std = @import("std");

buffer: [max_len]u8 = undefined,
len: usize = 0,
/// A byte offset into the text, always at the start of a character.
cursor: usize = 0,

pub const max_len = 1024;

/// Starts with `initial` as the text and the cursor at its end. Control
/// characters and bytes that are not UTF-8 are dropped, and so is what does
/// not fit.
pub fn init(initial: []const u8) Prompt {
    var p: Prompt = .{};
    var i: usize = 0;
    while (i < initial.len) {
        const len = std.unicode.utf8ByteSequenceLength(initial[i]) catch 1;
        const character = initial[i..@min(i + len, initial.len)];
        if (!std.unicode.utf8ValidateSlice(character)) {
            // The byte starts no character, so it is dropped on its own.
            i += 1;
            continue;
        }
        i += character.len;
        if (std.ascii.isControl(character[0])) continue;
        if (!p.insert(character)) break;
    }
    return p;
}

pub fn text(p: *const Prompt) []const u8 {
    return p.buffer[0..p.len];
}

/// The text before the cursor.
pub fn beforeCursor(p: *const Prompt) []const u8 {
    return p.buffer[0..p.cursor];
}

/// Inserts one character at the cursor. Returns whether the text changed,
/// which it does not when the character does not fit.
pub fn insert(p: *Prompt, character: []const u8) bool {
    if (p.len + character.len > max_len) return false;
    const tail = p.buffer[p.cursor..p.len];
    @memmove(p.buffer[p.cursor + character.len ..][0..tail.len], tail);
    @memcpy(p.buffer[p.cursor..][0..character.len], character);
    p.len += character.len;
    p.cursor += character.len;
    return true;
}

/// Deletes the character before the cursor. Returns whether the text changed.
pub fn backspace(p: *Prompt) bool {
    return p.deleteBack(p.previous(p.cursor));
}

/// Deletes the character at the cursor. Returns whether the text changed.
pub fn delete(p: *Prompt) bool {
    if (p.cursor == p.len) return false;
    p.cursor = p.next(p.cursor);
    return p.backspace();
}

/// Deletes from the start of the text to the cursor. Returns whether the
/// text changed.
pub fn killLine(p: *Prompt) bool {
    return p.deleteBack(0);
}

/// Deletes the word before the cursor, with the spaces after it. Returns
/// whether the text changed.
pub fn killWord(p: *Prompt) bool {
    var start = p.cursor;
    while (start > 0 and p.buffer[start - 1] == ' ') start -= 1;
    while (start > 0 and p.buffer[start - 1] != ' ') start -= 1;
    return p.deleteBack(start);
}

pub fn left(p: *Prompt) void {
    p.cursor = p.previous(p.cursor);
}

pub fn right(p: *Prompt) void {
    p.cursor = p.next(p.cursor);
}

pub fn home(p: *Prompt) void {
    p.cursor = 0;
}

pub fn end(p: *Prompt) void {
    p.cursor = p.len;
}

/// Deletes the text between `start` and the cursor.
fn deleteBack(p: *Prompt, start: usize) bool {
    if (start == p.cursor) return false;
    const tail = p.buffer[p.cursor..p.len];
    @memmove(p.buffer[start..][0..tail.len], tail);
    p.len -= p.cursor - start;
    p.cursor = start;
    return true;
}

fn isContinuation(c: u8) bool {
    return c & 0xc0 == 0x80;
}

/// The start of the character before `at`, or 0.
fn previous(p: *const Prompt, at: usize) usize {
    var i = at;
    while (i > 0) {
        i -= 1;
        if (!isContinuation(p.buffer[i])) break;
    }
    return i;
}

/// The start of the character after the one at `at`, or the end of the text.
fn next(p: *const Prompt, at: usize) usize {
    var i = at;
    while (i < p.len) {
        i += 1;
        if (i == p.len or !isContinuation(p.buffer[i])) break;
    }
    return i;
}

const testing = std.testing;

test "typing and deleting" {
    var p: Prompt = .{};
    for ("main") |c| try testing.expect(p.insert(&.{c}));
    try testing.expectEqualStrings("main", p.text());
    try testing.expect(p.backspace());
    try testing.expectEqualStrings("mai", p.text());
    p.home();
    try testing.expect(!p.backspace());
    try testing.expect(p.delete());
    try testing.expectEqualStrings("ai", p.text());
    p.right();
    try testing.expect(p.insert("x"));
    try testing.expectEqualStrings("axi", p.text());
    try testing.expectEqualStrings("ax", p.beforeCursor());
    p.end();
    try testing.expect(!p.delete());
}

test "the cursor moves by whole characters" {
    var p: Prompt = .init("a\xc3\xa9\xe2\x82\xacb");
    try testing.expectEqual(7, p.cursor);
    p.left();
    p.left();
    try testing.expectEqual(3, p.cursor);
    try testing.expect(p.backspace());
    try testing.expectEqualStrings("a\xe2\x82\xacb", p.text());
    p.right();
    try testing.expectEqual(4, p.cursor);
    p.right();
    p.right();
    try testing.expectEqual(5, p.cursor);
}

test "killing words and lines" {
    var p: Prompt = .init("zig std  mem");
    try testing.expect(p.killWord());
    try testing.expectEqualStrings("zig std  ", p.text());
    try testing.expect(p.killWord());
    try testing.expectEqualStrings("zig ", p.text());
    p.left();
    try testing.expect(p.killLine());
    try testing.expectEqualStrings(" ", p.text());
    try testing.expect(!p.killLine());
}

test "the initial text drops control characters and what does not fit" {
    const p: Prompt = .init("a\x1b[2Jb\tc");
    try testing.expectEqualStrings("a[2Jbc", p.text());
    // Bytes that are not UTF-8: a stray one, and a character cut short.
    const bad: Prompt = .init("a\xffb\xe2\x82\xacc\xe2\x82");
    try testing.expectEqualStrings("ab\xe2\x82\xacc", bad.text());
    const long: [max_len + 10]u8 = @splat('x');
    try testing.expectEqual(max_len, Prompt.init(&long).len);
}
