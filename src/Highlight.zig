const Highlight = @This();
const std = @import("std");
const Writer = std.Io.Writer;

pub const matched = "\x1b[32m";
pub const unmatched = "\x1b[39m";

out: *Writer,
line: []const u8,
start: usize = 0,
end: usize = 0,

pub fn add(h: *Highlight, start: usize, len: usize) Writer.Error!void {
    if (start > h.end) {
        try h.writeMatch();
        try h.out.writeAll(h.line[h.end..start]);
        h.start = start;
    }
    h.end = @max(h.end, start + len);
}

fn writeMatch(h: *const Highlight) Writer.Error!void {
    if (h.start == h.end) return;
    try h.out.writeAll(matched);
    try h.out.writeAll(h.line[h.start..h.end]);
    try h.out.writeAll(unmatched);
}

pub fn finish(h: *const Highlight) Writer.Error!void {
    try h.writeMatch();
    try h.out.writeAll(h.line[h.end..]);
}
