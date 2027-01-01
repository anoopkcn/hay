const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const optimized = switch (builtin.mode) {
    .debug, .safe => false,
    .fast, .small => true,
};

pub const std_options: std.Options = .{
    .networking = false,
    .allow_stack_tracing = !optimized and !builtin.strip_debug_info,
};

pub const debug_io: Io = if (optimized) .{
    .userdata = Io.Threaded.global_single_threaded,
    .vtable = &functions,
} else Io.Threaded.global_single_threaded.io();

const functions: Io.VTable = table: {
    const all = Io.Threaded.global_single_threaded.io().vtable;
    var used = Io.failing.vtable.*;
    for ([_][]const u8{
        "crashHandler",
        "concurrent",
        "await",
        "cancel",
        "groupConcurrent",
        "groupAwait",
        "groupCancel",
        "recancel",
        "swapCancelProtection",
        "checkCancel",
        "futexWait",
        "futexWaitUncancelable",
        "futexWake",
        "operate",
        "dirOpenDir",
        "dirStatFile",
        "dirAccess",
        "dirOpenFile",
        "dirClose",
        "dirRead",
        "dirRealPath",
        "fileRealPath",
        "fileStat",
        "fileLength",
        "fileClose",
        "fileReadPositional",
        "fileSeekBy",
        "fileSeekTo",
        "fileIsTty",
        "now",
    }) |name| @field(used, name) = @field(all, name);
    used.lockStderr = lockStderr;
    used.unlockStderr = unlockStderr;
    break :table used;
};

threadlocal var stderr: Io.File.Writer = undefined;

fn lockStderr(_: ?*anyopaque, mode: ?Io.Terminal.Mode) Io.Cancelable!Io.LockedStderr {
    stderr = Io.File.stderr().writerStreaming(debug_io, &.{});
    return .{ .file_writer = &stderr, .terminal_mode = mode orelse .no_color };
}

fn unlockStderr(_: ?*anyopaque) void {
    stderr.interface.flush() catch {};
}

pub const Init = if (optimized) std.process.Init.Minimal else std.process.Init;

pub const Process = struct {
    gpa: Allocator,
    io: Io,
    args: std.process.Args,
    environ: std.process.Environ,

    pub fn init(start: Init, threaded: *Io.Threaded) Process {
        if (optimized) {
            const gpa = if (builtin.link_libc) std.heap.c_allocator else std.heap.smp_allocator;
            threaded.* = .init(gpa, .{ .argv0 = .init(start.args), .environ = start.environ });
            return .{
                .gpa = gpa,
                .io = .{ .userdata = threaded, .vtable = &functions },
                .args = start.args,
                .environ = start.environ,
            };
        } else {
            return .{
                .gpa = start.gpa,
                .io = .{ .userdata = start.io.userdata, .vtable = &functions },
                .args = start.minimal.args,
                .environ = start.minimal.environ,
            };
        }
    }

    pub fn limitThreads(process: Process, count: usize) void {
        const threaded: *Io.Threaded = @ptrCast(@alignCast(process.io.userdata));
        threaded.concurrent_limit = .limited(count - 1);
    }
};
