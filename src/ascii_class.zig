const std = @import("std");

pub fn isWord(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

pub const Class = enum {
    alnum,
    alpha,
    ascii,
    blank,
    cntrl,
    digit,
    graph,
    lower,
    print,
    punct,
    space,
    upper,
    word,
    xdigit,

    pub fn matches(class: Class, byte: u8) bool {
        return switch (class) {
            .alnum => std.ascii.isAlphanumeric(byte),
            .alpha => std.ascii.isAlphabetic(byte),
            .ascii => std.ascii.isAscii(byte),
            .blank => byte == ' ' or byte == '\t',
            .cntrl => std.ascii.isControl(byte),
            .digit => std.ascii.isDigit(byte),
            .graph => std.ascii.isGraphical(byte),
            .lower => std.ascii.isLower(byte),
            .print => std.ascii.isPrint(byte),
            .punct => std.ascii.isPunctuation(byte),
            .space => std.ascii.isWhitespace(byte),
            .upper => std.ascii.isUpper(byte),
            .word => isWord(byte),
            .xdigit => std.ascii.isHex(byte),
        };
    }
};
