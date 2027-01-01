const std = @import("std");
const match = @import("match.zig");
const literal = @import("literal.zig");

pub const piece_size = 256 << 10;
pub const large_piece_size = 2 * piece_size;
const max_workers = 12;
const min_path_size = 3 << 20;
pub const buffer_per_worker = 4 * piece_size;
pub const max_slots = max_workers * (buffer_per_worker / piece_size);

pub const FilePlan = struct {
    workers: usize = 0,
    piece_bytes: usize = piece_size,
    collect: bool = false,
};

pub fn planFile(limit: ?usize, io: std.Io, file: std.Io.File, size: usize, query: *const match.Query, comptime input: enum { stdin, path }) FilePlan {
    if (size < (if (input == .path) min_path_size else 8 << 20)) return .{};
    if (input == .path) {
        var sample: [1024]u8 = undefined;
        const n = if (query.hasLiteralFilter()) file.readPositionalAll(io, &sample, 0) catch 0 else 0;
        return planPathFromSample(limit, size, query, sample[0..n]);
    }
    const reserve: usize = @intFromBool(limit != null);
    const total = count(limit, max_workers + reserve);
    if (total < 2) return .{};
    var plan: FilePlan = .{ .workers = @min(total - reserve, size / large_piece_size) };
    const batches = size / buffer_per_worker;
    var sample: [32 << 10]u8 = undefined;
    const n = file.readPositionalAll(io, &sample, 0) catch return plan;
    if (n != sample.len) return plan;
    if (batches < plan.workers and query.hasLiteralFilter() and skipsSample(query, sample[0..1024])) plan.workers = batches;
    if (std.mem.countScalar(u8, &sample, '\n') < 2) plan.piece_bytes = large_piece_size;
    return plan;
}

pub fn planPathFromSample(limit: ?usize, size: usize, query: *const match.Query, sample: []const u8) FilePlan {
    if (size < min_path_size) return .{};
    var plan: FilePlan = .{ .workers = @min(count(limit, max_workers), size / large_piece_size) };
    if (sample.len < 1024 or !query.hasLiteralFilter()) return plan;
    if (skipsSample(query, sample[0..512]) or skipsSample(query, sample[512..1024])) {
        if (size < 5 << 20) return .{};
        plan.collect = true;
        plan.workers = @min(plan.workers, size / buffer_per_worker);
    }
    return plan;
}

fn skipsSample(query: *const match.Query, sample: []const u8) bool {
    if (query.regex) |re| {
        if (re.literals) |*set| return set.find(sample) == null;
        for (re.filter.probes[0..re.filter.count]) |*probe| {
            if (probe.find(sample, re.fold) == null) return true;
        }
        return false;
    }
    return literal.first(sample, query.literal_text orelse return false, query.ignore_case) == null;
}

pub fn count(limit: ?usize, max: usize) usize {
    const cores = std.Thread.getCpuCount() catch 1;
    return @min(max, cores, @max(1, limit orelse cores));
}

test "a thread limit lowers the count and never raises it" {
    var limit: ?usize = null;
    const default = count(limit, 4);
    limit = 1;
    try std.testing.expectEqual(1, count(limit, 4));
    limit = 1000;
    try std.testing.expectEqual(default, count(limit, 4));
}

test "only reduce the worker count if the sample can be skipped" {
    var limit: ?usize = null;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const file = try tmp.dir.createFile(io, "log", .{ .read = true });
    defer file.close(io);
    const data: [256][4]u8 = @splat("err\n".*);
    try file.writeStreamingAll(io, std.mem.asBytes(&data));
    const rare: match.Query = .{ .literal_text = "absent" };
    const common: match.Query = .{ .literal_text = "ERR", .ignore_case = true };
    var re: match.Regex = undefined;
    const regex: match.Options = .{ .kind = .regex };
    try std.testing.expect(rare.hasLiteralFilter());
    try std.testing.expect(!(match.Query{ .literal_text = "" }).hasLiteralFilter());
    try std.testing.expect(!match.Query.parse("fuzzy").hasLiteralFilter());
    try std.testing.expect((try regex.parse("err.*", &re)).hasLiteralFilter());
    try std.testing.expect(!(try regex.parse("[a-z]+", &re)).hasLiteralFilter());
    try std.testing.expect(skipsSample(&try regex.parse("ms=(899|898|897)", &re), std.mem.asBytes(&data)));
    try std.testing.expect(!skipsSample(&try regex.parse("err.*", &re), std.mem.asBytes(&data)));
    try std.testing.expect(!skipsSample(&try regex.parse("[a-z]+", &re), std.mem.asBytes(&data)));
    try std.testing.expectEqual(0, planFile(limit, io, file, (3 << 20) - 1, &common, .path).workers);
    try std.testing.expectEqual(count(limit, 6), planFile(limit, io, file, 3 << 20, &common, .path).workers);
    try std.testing.expectEqual(0, planFile(limit, io, file, (5 << 20) - 1, &rare, .path).workers);
    try std.testing.expect(planFile(limit, io, file, 5 << 20, &rare, .path).collect);
    try std.testing.expect(!planFile(limit, io, file, 8 << 20, &common, .path).collect);
    try std.testing.expectEqual(0, planFile(limit, io, file, (8 << 20) - 1, &rare, .stdin).workers);
    try std.testing.expectEqual(count(limit, 8), planFile(limit, io, file, 8 << 20, &rare, .path).workers);
    try std.testing.expectEqual(count(limit, 12), planFile(limit, io, file, 8 << 20, &common, .path).workers);
    try std.testing.expectEqual(count(limit, 12), planFile(limit, io, file, 50 << 20, &rare, .path).workers);
    limit = 1;
    try std.testing.expectEqual(1, planFile(limit, io, file, 8 << 20, &rare, .path).workers);
    try std.testing.expectEqual(0, planFile(limit, io, file, 8 << 20, &rare, .stdin).workers);
    limit = 3;
    try std.testing.expectEqual(count(limit, 3) - 1, planFile(limit, io, file, 50 << 20, &rare, .stdin).workers);
}

test "only redirected files with long lines use larger pieces" {
    const limit: ?usize = null;
    if (count(limit, 2) == 1) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const file = try tmp.dir.createFile(io, "log", .{ .read = true });
    defer file.close(io);
    const query: match.Query = .{ .literal_text = "x" };
    var sample: [32 << 10]u8 = @splat('x');
    sample[4] = '\n';
    try file.writeStreamingAll(io, &sample);
    try std.testing.expectEqual(large_piece_size, planFile(limit, io, file, 8 << 20, &query, .stdin).piece_bytes);
    try std.testing.expectEqual(piece_size, planFile(limit, io, file, 8 << 20, &query, .path).piece_bytes);
    try file.writePositionalAll(io, "\n", sample.len - 1);
    try std.testing.expectEqual(piece_size, planFile(limit, io, file, 8 << 20, &query, .stdin).piece_bytes);
}
