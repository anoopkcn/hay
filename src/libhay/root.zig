const std = @import("std");
const api = @import("api.zig");
pub const Engine = api.Engine;
pub const Index = api.Index;
pub const IndexSession = api.IndexSession;
pub const SearchOptions = api.SearchOptions;
pub const FileOptions = api.FileOptions;
pub const Hit = api.Hit;
pub const Results = api.Results;
pub const Visitor = api.Visitor;
pub const Ranking = api.Ranking;
pub const Mode = match.Kind;
pub const CancelFlag = api.CancelFlag;
pub const max_query_len = @import("limits.zig").max_query_len;
pub const match = @import("match.zig");
pub const literal = @import("literal.zig");
pub const Store = @import("Store.zig");
pub const Searcher = @import("Searcher.zig");
pub const Discovery = @import("Discovery.zig");
pub const Page = @import("Page.zig");
pub const Grep = @import("Grep.zig");
pub const Session = @import("Session.zig");
pub const threads = @import("threads.zig");

test {
    _ = api;
    _ = match;
    _ = literal;
    _ = Store;
    _ = Searcher;
    _ = Discovery;
    _ = Grep;
    _ = Session;
    _ = threads;
    _ = match.Regex;
}

pub const Utf8Paths = struct {
    store: *Store,
    stamps: ?*std.ArrayList(?Discovery.Stamp) = null,

    pub fn appendStamped(p: *Utf8Paths, paths: []const u8, stamps: []const ?Discovery.Stamp) !void {
        const before = p.store.lineCount();
        try p.append(paths);
        const added = p.store.lineCount() - before;
        if (added == stamps.len) return p.stamps.?.appendSlice(p.store.gpa, stamps);
        try p.stamps.?.appendNTimes(p.store.gpa, null, @intCast(added));
    }

    pub fn append(p: *Utf8Paths, paths: []const u8) !void {
        if (std.unicode.utf8ValidateSlice(paths)) return p.store.append(paths);
        var rest = paths;
        while (std.mem.findScalar(u8, rest, '\n')) |end| {
            const line = rest[0 .. end + 1];
            if (std.unicode.utf8ValidateSlice(line)) try p.store.append(line);
            rest = rest[line.len..];
        }
        if (rest.len > 0 and std.unicode.utf8ValidateSlice(rest)) try p.store.append(rest);
    }
};

test "a path with invalid UTF-8 does not hide its neighbors in a path search" {
    var store: Store = try .init(std.testing.allocator);
    defer store.deinit();
    var paths: Utf8Paths = .{ .store = &store };
    try paths.append("before\nbad\xffname\nafter\n");
    try std.testing.expectEqual(2, store.lineCount());
    try std.testing.expectEqualStrings("before", store.line(store.nth(0).?));
    try std.testing.expectEqualStrings("after", store.line(store.nth(1).?));
}

test "directory metadata stays in path order when invalid names are dropped" {
    const testing = std.testing;
    var store: Store = try .init(testing.allocator);
    defer store.deinit();
    var stamps: std.ArrayList(?Discovery.Stamp) = .empty;
    defer stamps.deinit(testing.allocator);
    var paths: Utf8Paths = .{ .store = &store, .stamps = &stamps };
    const first: Discovery.Stamp = .{ .size = 1, .inode = 1, .modified = 0, .changed = 0 };
    const last: Discovery.Stamp = .{ .size = 2, .inode = 2, .modified = 0, .changed = 0 };
    try paths.appendStamped("first\n", &.{first});
    try paths.appendStamped("a\nbad\xffname\nb\n", &.{ first, null, last });
    try paths.appendStamped("last\n", &.{last});
    try testing.expectEqual(store.lineCount(), stamps.items.len);
    try testing.expectEqualSlices(?Discovery.Stamp, &.{ first, null, null, last }, stamps.items);
}

test "macOS directory metadata matches stat after filtering and splitting batches" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    const testing = std.testing;
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = ".ignore", .data = "*.skip\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "empty", .data = "" });
    try tmp.dir.createDir(io, "sub", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/child", .data = "child" });
    for (0..640) |i| {
        var buf: [128]u8 = undefined;
        const name = try std.fmt.bufPrint(&buf, "{d:0>64}{s}", .{ i, if (i % 5 == 0) ".skip" else ".txt" });
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = name[0 .. 1 + i % 64] });
    }
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(io, &buf)];
    var store: Store = try .init(gpa);
    defer store.deinit();
    var stamps: std.ArrayList(?Discovery.Stamp) = .empty;
    defer stamps.deinit(gpa);
    var paths: Utf8Paths = .{ .store = &store, .stamps = &stamps };
    const tree = try Discovery.open(io, root, .{});
    try tree.walk(gpa, io, &paths);
    try store.finish();
    try testing.expectEqual(514, store.lineCount());
    try testing.expectEqual(store.lineCount(), stamps.items.len);
    for (stamps.items, 0..) |stamp, i| {
        const path = store.line(store.nth(i).?);
        const stat = try std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false });
        try testing.expectEqual(Discovery.Stamp.from(stat), stamp.?);
    }
}
