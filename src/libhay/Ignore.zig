const Ignore = @This();
const std = @import("std");
const Class = @import("ascii_class.zig").Class;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const mem = std.mem;

parent: ?*const Ignore,
base: usize,
rules: []const Rule,

pub const Rules = struct {
    ignore: ?*const Ignore = null,
    git: ?*const Ignore = null,

    pub const Files = struct { repository: bool, gitignore: bool, ignore: bool };

    pub fn enter(rules: Rules, arena: Allocator, io: Io, dir: Io.Dir, base: usize, global: []const Rule, files: Files) !Rules {
        var inner = rules;
        if (files.repository) {
            if (openRepository(io, dir)) |git| {
                defer git.close(io);
                inner.git = try scope(arena, global, base, inner.git);
                inner.git = try excludeFile(arena, io, git, base, inner.git);
            }
        }
        if (files.gitignore) inner.git = try scope(arena, try read(arena, io, dir, ".gitignore", false), base, inner.git);
        if (files.ignore) inner.ignore = try scope(arena, try read(arena, io, dir, ".ignore", true), base, inner.ignore);
        return inner;
    }

    pub fn excludes(rules: Rules, path: []const u8, name: []const u8, directory: bool) bool {
        for ([_]?*const Ignore{ rules.ignore, rules.git }) |chain| {
            const first = chain orelse continue;
            if (first.verdict(path, name, directory)) |excluded| return excluded;
        }
        return false;
    }
};

pub const Rule = struct {
    pattern: []const u8,
    negated: bool,
    directory: bool,
    anchored: bool,
    kind: enum { exact, suffix, glob },

    fn parse(raw: []const u8) ?Rule {
        var line = mem.trimEnd(u8, raw, "\r");
        while (line.len > 0 and line[line.len - 1] == ' ') {
            var start = line.len - 1;
            while (start > 0 and line[start - 1] == '\\') start -= 1;
            if ((line.len - 1 - start) % 2 != 0) break;
            line = line[0 .. line.len - 1];
        }
        if (line.len == 0 or line[0] == '#') return null;
        const negated = line[0] == '!';
        if (negated) line = line[1..];
        const directory = mem.endsWith(u8, line, "/");
        if (directory) line = line[0 .. line.len - 1];
        const anchored = mem.findScalar(u8, line, '/') != null;
        if (mem.startsWith(u8, line, "/")) line = line[1..];
        if (line.len == 0) return null;
        const wild = "*?[\\";
        return .{
            .pattern = line,
            .negated = negated,
            .directory = directory,
            .anchored = anchored,
            .kind = if (mem.findAny(u8, line, wild) == null)
                .exact
            else if (!anchored and line[0] == '*' and mem.findAny(u8, line[1..], wild) == null)
                .suffix
            else
                .glob,
        };
    }

    fn matches(rule: Rule, value: []const u8) bool {
        return switch (rule.kind) {
            .exact => mem.eql(u8, value, rule.pattern),
            .suffix => mem.endsWith(u8, value, rule.pattern[1..]),
            .glob => if (rule.anchored) pathMatch(rule.pattern, value) else componentMatch(rule.pattern, value),
        };
    }
};

fn linkedDirectory(io: Io, dir: Io.Dir, name: []const u8, comptime prefix: []const u8) ?Io.Dir {
    const stat = dir.statFile(io, name, .{ .follow_symlinks = false }) catch return null;
    var buf: [prefix.len + Io.Dir.max_path_bytes + "\r\n".len]u8 = undefined;
    if (stat.kind != .file or stat.size <= prefix.len or stat.size > buf.len) return null;
    const file = dir.openFile(io, name, .{ .follow_symlinks = false }) catch return null;
    defer file.close(io);
    const n = file.readPositionalAll(io, buf[0..stat.size], 0) catch return null;
    if (n != stat.size or !mem.startsWith(u8, buf[0..n], prefix)) return null;
    const path = mem.trimEnd(u8, buf[prefix.len..n], "\r\n");
    if (path.len == 0 or mem.findScalar(u8, path, 0) != null) return null;
    return dir.openDir(io, path, .{ .follow_symlinks = false }) catch null;
}

fn openRepository(io: Io, dir: Io.Dir) ?Io.Dir {
    return dir.openDir(io, ".git", .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.NotDir => linkedDirectory(io, dir, ".git", "gitdir: "),
        else => null,
    };
}

fn excludeFile(arena: Allocator, io: Io, git: Io.Dir, base: usize, parent: ?*const Ignore) !?*const Ignore {
    const common = linkedDirectory(io, git, "commondir", "");
    defer if (common) |d| d.close(io);
    const info = (common orelse git).openDir(io, "info", .{ .follow_symlinks = false }) catch return parent;
    defer info.close(io);
    return scope(arena, try read(arena, io, info, "exclude", false), base, parent);
}

pub fn read(arena: Allocator, io: Io, dir: Io.Dir, name: []const u8, follow_symlinks: bool) ![]const Rule {
    const stat = dir.statFile(io, name, .{ .follow_symlinks = follow_symlinks }) catch return &.{};
    if (stat.kind != .file or stat.size == 0) return &.{};
    const file = dir.openFile(io, name, .{ .follow_symlinks = follow_symlinks }) catch return &.{};
    defer file.close(io);
    var reader = file.reader(io, &.{});
    const bytes = reader.interface.allocRemaining(arena, .limited(16 << 20)) catch |err| switch (err) {
        error.ReadFailed => return reader.err.?,
        else => |e| return e,
    };
    var rules: std.ArrayList(Rule) = .empty;
    const start: usize = if (mem.startsWith(u8, bytes, "\xef\xbb\xbf")) 3 else 0;
    var lines = mem.splitScalar(u8, bytes[start..], '\n');
    while (lines.next()) |line| {
        if (Rule.parse(line)) |rule| try rules.append(arena, rule);
    }
    return rules.items;
}

fn scope(arena: Allocator, rules: []const Rule, base: usize, parent: ?*const Ignore) !?*const Ignore {
    if (rules.len == 0) return parent;
    const inner = try arena.create(Ignore);
    inner.* = .{ .parent = parent, .base = base, .rules = rules };
    return inner;
}

fn verdict(self: *const Ignore, path: []const u8, name: []const u8, directory: bool) ?bool {
    var next: ?*const Ignore = self;
    while (next) |current| : (next = current.parent) {
        var i = current.rules.len;
        while (i != 0) {
            i -= 1;
            const rule = current.rules[i];
            if (rule.directory and !directory) continue;
            if (rule.matches(if (rule.anchored) path[current.base..] else name)) return !rule.negated;
        }
    }
    return null;
}

fn pathMatch(pattern: []const u8, path: []const u8) bool {
    var rest = path;
    var pat = pattern;
    var retry: ?struct { pattern: []const u8, path: []const u8 } = null;
    while (true) {
        const p = mem.findScalar(u8, pat, '/') orelse pat.len;
        const n = mem.findScalar(u8, rest, '/') orelse rest.len;
        if (mem.eql(u8, pat[0..p], "**")) {
            if (p == pat.len) return true;
            pat = pat[p + 1 ..];
            retry = .{ .pattern = pat, .path = rest };
            continue;
        }
        if (componentMatch(pat[0..p], rest[0..n])) {
            if (n == rest.len and p == pat.len) return true;
            if (n != rest.len and p != pat.len) {
                rest = rest[n + 1 ..];
                pat = pat[p + 1 ..];
                continue;
            }
        }
        const previous = retry orelse return false;
        const slash = mem.findScalar(u8, previous.path, '/') orelse return false;
        rest = previous.path[slash + 1 ..];
        pat = previous.pattern;
        retry.?.path = rest;
    }
}

pub fn componentMatch(pattern: []const u8, name: []const u8) bool {
    var p: usize = 0;
    var n: usize = 0;
    var star: ?usize = null;
    var next: usize = 0;
    while (n < name.len) {
        if (p < pattern.len) {
            const c = pattern[p];
            p += 1;
            if (c == '*') {
                star = p;
                next = n;
                continue;
            }
            const ok = switch (c) {
                '?' => true,
                '\\' => escaped: {
                    if (p == pattern.len) return false;
                    p += 1;
                    break :escaped pattern[p - 1] == name[n];
                },
                '[' => matchClass(pattern, &p, name[n]),
                else => c == name[n],
            };
            if (ok) {
                n += 1;
                continue;
            }
        }
        p = star orelse return false;
        next += 1;
        n = next;
    }
    return mem.trimStart(u8, pattern[p..], "*").len == 0;
}

fn matchClass(pattern: []const u8, offset: *usize, byte: u8) bool {
    var i = offset.*;
    const invert = i < pattern.len and (pattern[i] == '!' or pattern[i] == '^');
    if (invert) i += 1;
    const first = i;
    var hit = false;
    while (i < pattern.len) {
        if (pattern[i] == ']' and i > first) {
            offset.* = i + 1;
            return hit != invert;
        }
        if (mem.startsWith(u8, pattern[i..], "[:")) {
            const end = mem.findPos(u8, pattern, i + 2, ":]") orelse return false;
            const class = std.meta.stringToEnum(Class, pattern[i + 2 .. end]) orelse return false;
            if (class == .word or class == .ascii) return false;
            if (class.matches(byte)) hit = true;
            i = end + 2;
            continue;
        }
        if (pattern[i] == '\\' and i + 1 < pattern.len) i += 1;
        const low = pattern[i];
        i += 1;
        if (i + 1 < pattern.len and pattern[i] == '-' and pattern[i + 1] != ']') {
            i += 1;
            if (pattern[i] == '\\' and i + 1 < pattern.len) i += 1;
            if (low <= byte and byte <= pattern[i]) hit = true;
            i += 1;
        } else if (low == byte) hit = true;
    }
    return false;
}

test "patterns match directory components and whole paths" {
    const expect = std.testing.expect;
    try expect(pathMatch("**/a/**/b", "a/b"));
    try expect(pathMatch("**/a/**/b", "x/y/a/z/b"));
    try expect(pathMatch("a/**/c", "a/c/c"));
    try expect(!pathMatch("a/**", "a"));
    try expect(pathMatch("a/**", "a/b/c"));
    try expect(!pathMatch("a/*", "a/b/c"));
    try expect(pathMatch("a/?[0-9][!a-z]", "a/b2Z"));
    try expect(!pathMatch("a/?[0-9][!a-z]", "a/b2z"));
    try expect(componentMatch("[[:digit:]a-z]*[[:upper:]]", "3ftA"));
    try expect(!componentMatch("[![:digit:]]", "3"));
    try expect(componentMatch("a*b*c", "abxbzc"));
    try expect(!componentMatch("*.zig", "main.zig.bak"));
    try expect(Rule.parse("\\!a\\*\\  \r").?.matches("!a* "));
    try expect(Rule.parse("# comment") == null);
}
