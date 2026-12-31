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
