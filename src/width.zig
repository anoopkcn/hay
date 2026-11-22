//! How many columns a character takes on a terminal.
//!
//! The ranges below are written by hand from the blocks of the Unicode
//! standard, not generated from its data files. They cover the East Asian
//! scripts, the emoji blocks, and the common combining marks, and they are
//! approximate: a wide symbol outside these blocks counts as one column, and
//! a combining mark of a script not listed counts as one too. The interface
//! turns off line wrapping, so a wrong width costs a column at the right
//! edge and nothing more.

const std = @import("std");

const Range = struct { first: u21, last: u21 };

/// Characters that take no column of their own: marks that combine with the
/// character before them, and invisible formatting characters.
const zero = [_]Range{
    .{ .first = 0x0300, .last = 0x036f }, // combining diacritical marks
    .{ .first = 0x0483, .last = 0x0489 }, // Cyrillic combining marks
    .{ .first = 0x0591, .last = 0x05bd }, // Hebrew points
    .{ .first = 0x0610, .last = 0x061a }, // Arabic marks
    .{ .first = 0x064b, .last = 0x065f }, // Arabic vowel marks
    .{ .first = 0x0e31, .last = 0x0e31 }, // Thai vowel marks and tone marks
    .{ .first = 0x0e34, .last = 0x0e3a },
    .{ .first = 0x0e47, .last = 0x0e4e },
    .{ .first = 0x1160, .last = 0x11ff }, // Hangul vowels and final consonants
    .{ .first = 0x1ab0, .last = 0x1aff }, // combining diacritical marks, extended
    .{ .first = 0x1dc0, .last = 0x1dff }, // combining diacritical marks, supplement
    .{ .first = 0x200b, .last = 0x200f }, // zero-width space, joiners, direction marks
    .{ .first = 0x202a, .last = 0x202e }, // direction embeddings and overrides
    .{ .first = 0x2060, .last = 0x2064 }, // word joiner and invisible operators
    .{ .first = 0x20d0, .last = 0x20ff }, // combining marks for symbols
    .{ .first = 0x3099, .last = 0x309a }, // combining kana voicing marks
    .{ .first = 0xfe00, .last = 0xfe0f }, // variation selectors
    .{ .first = 0xfe20, .last = 0xfe2f }, // combining half marks
    .{ .first = 0xfeff, .last = 0xfeff }, // byte order mark
    .{ .first = 0xe0000, .last = 0xe007f }, // tags
    .{ .first = 0xe0100, .last = 0xe01ef }, // variation selectors, supplement
};

/// Characters that take two columns.
const wide = [_]Range{
    .{ .first = 0x1100, .last = 0x115f }, // Hangul initial consonants
    .{ .first = 0x2e80, .last = 0x303e }, // CJK radicals, symbols and punctuation
    .{ .first = 0x3041, .last = 0x33ff }, // kana, bopomofo, enclosed and compatibility CJK
    .{ .first = 0x3400, .last = 0x4dbf }, // CJK ideographs, extension A
    .{ .first = 0x4e00, .last = 0x9fff }, // CJK ideographs
    .{ .first = 0xa000, .last = 0xa4cf }, // Yi
    .{ .first = 0xa960, .last = 0xa97f }, // Hangul initial consonants, extended
    .{ .first = 0xac00, .last = 0xd7a3 }, // Hangul syllables
    .{ .first = 0xf900, .last = 0xfaff }, // CJK compatibility ideographs
    .{ .first = 0xfe10, .last = 0xfe19 }, // vertical forms
    .{ .first = 0xfe30, .last = 0xfe6f }, // CJK compatibility forms and small forms
    .{ .first = 0xff01, .last = 0xff60 }, // full-width forms
    .{ .first = 0xffe0, .last = 0xffe6 }, // full-width signs
    .{ .first = 0x17000, .last = 0x18cff }, // Tangut and Khitan
    .{ .first = 0x1b000, .last = 0x1b2ff }, // kana supplement and extensions
    .{ .first = 0x1f1e6, .last = 0x1f1ff }, // regional indicators, which pair into flags
    .{ .first = 0x1f300, .last = 0x1f64f }, // pictographs and emoticons
    .{ .first = 0x1f680, .last = 0x1f6ff }, // transport and map symbols
    .{ .first = 0x1f900, .last = 0x1f9ff }, // supplemental symbols and pictographs
    .{ .first = 0x1fa70, .last = 0x1faff }, // symbols and pictographs, extended
    .{ .first = 0x20000, .last = 0x3fffd }, // CJK ideographs, extension B and later
};

comptime {
    // The search below needs each table sorted, with no overlaps.
    for ([_][]const Range{ &zero, &wide }) |ranges| {
        for (ranges, 0..) |range, i| {
            std.debug.assert(range.first <= range.last);
            if (i > 0) std.debug.assert(ranges[i - 1].last < range.first);
        }
    }
}

/// The columns a character takes: 0, 1 or 2. Control characters have no
/// width, and the caller shows them some other way.
pub fn of(character: u21) u2 {
    // Nothing below the first range is special, which covers ASCII and Latin.
    if (character < zero[0].first) return 1;
    if (contains(&zero, character)) return 0;
    if (contains(&wide, character)) return 2;
    return 1;
}

fn contains(ranges: []const Range, character: u21) bool {
    // Find the first range that ends at or after the character.
    var low: usize = 0;
    var high = ranges.len;
    while (low < high) {
        const middle = low + (high - low) / 2;
        if (ranges[middle].last < character) low = middle + 1 else high = middle;
    }
    return low < ranges.len and ranges[low].first <= character;
}

const testing = std.testing;

test "widths of characters" {
    try testing.expectEqual(1, of('a'));
    try testing.expectEqual(1, of(0xe9)); // e with acute accent
    try testing.expectEqual(1, of(0x2500)); // box drawing line
    try testing.expectEqual(2, of(0x4e00)); // CJK ideograph
    try testing.expectEqual(2, of(0x3042)); // hiragana a
    try testing.expectEqual(2, of(0xac00)); // Hangul syllable
    try testing.expectEqual(2, of(0xff21)); // full-width A
    try testing.expectEqual(2, of(0x1f600)); // grinning face
    try testing.expectEqual(2, of(0x20000)); // CJK extension B
    try testing.expectEqual(0, of(0x0301)); // combining acute accent
    try testing.expectEqual(0, of(0x200d)); // zero-width joiner
    try testing.expectEqual(0, of(0xfe0f)); // variation selector
    try testing.expectEqual(0, of(0x3099)); // combining kana mark, inside a wide block
}

test "the edges of the ranges" {
    try testing.expectEqual(1, of(0x02ff));
    try testing.expectEqual(0, of(0x0300));
    try testing.expectEqual(0, of(0x036f));
    try testing.expectEqual(1, of(0x0370));
    try testing.expectEqual(1, of(0x10ff));
    try testing.expectEqual(2, of(0x1100));
    try testing.expectEqual(2, of(0x115f));
    try testing.expectEqual(0, of(0x1160));
    try testing.expectEqual(2, of(0x303e));
    try testing.expectEqual(1, of(0x303f));
    try testing.expectEqual(2, of(0x3fffd));
    try testing.expectEqual(1, of(0x3fffe));
    try testing.expectEqual(1, of(0x10ffff));
}
