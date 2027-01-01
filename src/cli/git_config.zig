const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const mem = std.mem;

pub fn globalIgnorePath(arena: Allocator, io: Io, environ: std.process.Environ) !?[]const u8 {
    const home = environ.getPosix("HOME") orelse "";
    if (home.len == 0) return null;
    const xdg = environ.getPosix("XDG_CONFIG_HOME") orelse "";
    const folder = try std.fs.path.join(arena, if (xdg.len != 0) &.{ xdg, "git" } else &.{ home, ".config/git" });
    for ([_][]const u8{
        try std.fs.path.join(arena, &.{ home, ".gitconfig" }),
        try std.fs.path.join(arena, &.{ folder, "config" }),
    }) |path| {
        const text = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 20)) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => continue,
        };
        const value = try excludesFile(arena, text) orelse continue;
        if (value.len == 0) return null;
        if (!mem.startsWith(u8, value, "~/")) return value;
        return try std.fs.path.join(arena, &.{ home, value[2..] });
    }
    return try std.fs.path.join(arena, &.{ folder, "ignore" });
}

fn excludesFile(arena: Allocator, text: []const u8) !?[]const u8 {
    var found: ?[]const u8 = null;
    var core = false;
    var value: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) switch (text[i]) {
        ' ', '\t', '\r', '\n' => i += 1,
        '#', ';' => i = mem.findScalarPos(u8, text, i, '\n') orelse text.len,
        '[' => {
            const end = mem.findScalarPos(u8, text, i, ']') orelse return found;
            core = std.ascii.eqlIgnoreCase(text[i + 1 .. end], "core");
            i = end + 1;
        },
        else => {
            const end = mem.findAnyPos(u8, text, i, "=\n") orelse return found;
            const key = mem.trimEnd(u8, text[i..end], " \t\r");
            i = end + 1;
            if (text[end] == '\n') continue;
            i = try readValue(arena, text, i, &value);
            if (core and std.ascii.eqlIgnoreCase(key, "excludesfile")) found = try arena.dupe(u8, value.items);
        },
    };
    return found;
}

fn readValue(arena: Allocator, text: []const u8, start: usize, value: *std.ArrayList(u8)) !usize {
    value.clearRetainingCapacity();
    var i = start;
    var kept: usize = 0;
    var quoted = false;
    while (i < text.len and text[i] != '\n') : (i += 1) {
        var c = text[i];
        if (c == '"') {
            quoted = !quoted;
            continue;
        }
        if (!quoted and (c == '#' or c == ';')) {
            i = mem.findScalarPos(u8, text, i, '\n') orelse text.len;
            break;
        }
        const space = c == ' ' or c == '\t' or c == '\r';
        if (c == '\\' and i + 1 < text.len) {
            i += 1;
            if (text[i] == '\r' and i + 1 < text.len and text[i + 1] == '\n') i += 1;
            c = switch (text[i]) {
                '\n' => continue,
                'n' => '\n',
                't' => '\t',
                'b' => 8,
                else => |other| other,
            };
        }
        if (space and !quoted and value.items.len == 0) continue;
        try value.append(arena, c);
        if (!space or quoted) kept = value.items.len;
    }
    value.items.len = kept;
    return i;
}

test "read core.excludesFile from Git configuration text" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]struct { []const u8, ?[]const u8 }{
        .{ "", null },
        .{ "[core]excludesfile=~/a", "~/a" },
        .{ "[CORE]\r\n\tExcludesFile = ~/a b \r\n", "~/a b" },
        .{ "[core]\nexcludesfile = \"~/a # b \"c ; note\n", "~/a # b c" },
        .{ "[core]\nexcludesfile = a\nexcludesfile = b#c\n", "b" },
        .{ "[core]\nexcludesfile = a\\\nb\\\\c\n", "ab\\c" },
        .{ "[core]\nexcludesfile =\n", "" },
        .{ "[core]\nexcludesfile\n", null },
        .{ "[core \"x\"]\nexcludesfile = a\n[user]\nexcludesfile = b\n", null },
        .{ "# [core]\n[x]\ny = \"\\\"[core]\" \\\n[core]\nexcludesfile = a\n", null },
        .{ "[core]\npager = \"a]#\\\"b\"\n; c\n[user]\nx = 1\n[core] excludesfile = a\n", "a" },
    }) |case| {
        const actual = try excludesFile(arena.allocator(), case[0]);
        if (case[1]) |expected| try std.testing.expectEqualStrings(expected, actual.?) else try std.testing.expectEqual(null, actual);
    }
}
