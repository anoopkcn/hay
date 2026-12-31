const std = @import("std");
const hay = @import("hay");

pub fn main(init: std.process.Init) !void {
    const engine = hay.Engine.init(init.gpa, init.io, .{ .threads = 4 });
    var paths = try engine.findFiles(.{ .root = "src", .query = "main", .mode = .fuzzy, .limit = 3 });
    defer paths.deinit();
    for (paths.items) |hit| std.debug.print("{s}\n", .{hit.path});

    var lines = try engine.grep(.{ .root = "src", .query = "^pub fn main", .mode = .regex });
    defer lines.deinit();
    for (lines.items) |hit| std.debug.print("{s}:{d}:{d}: {s}\n", .{ hit.path, hit.line, hit.column(), hit.text });

    const index = try engine.createIndex(.{});
    defer index.deinit();
    try index.add(21, "Open Settings");
    try index.add(34, "Open File");
    var session = try index.session();
    defer session.deinit();
    for ([_][]const u8{ "op", "opst" }) |query| {
        var results = try session.search(query, .{ .limit = 10 });
        defer results.deinit();
        for (results.items) |hit| std.debug.print("{s} -> {d} {s}\n", .{ query, hit.id.?, hit.text });
    }
}
