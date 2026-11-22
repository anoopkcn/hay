//! The terminal hay draws on. It is the controlling terminal, /dev/tty,
//! because stdin and stdout are pipes. While open it is in raw mode and on
//! the alternate screen.

const Terminal = @This();

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const posix = std.posix;

tty: Io.File,
/// Signal handlers write a byte to a pipe, and this is its read end. Polling
/// it together with the keyboard turns signals into ordinary events.
wake: posix.fd_t,

pub const Size = struct {
    rows: u16,
    cols: u16,
};

/// The byte a window-size change writes to the wake pipe. Any other byte
/// means a signal that asks hay to end.
pub const resized = 'w';

/// What the signal and panic handlers need, since they take no arguments.
var global: struct {
    tty: posix.fd_t = -1,
    wake: posix.fd_t = -1,
    original: posix.termios = undefined,
    raw: bool = false,
} = .{};

const enter_screen = "\x1b[?1049h";
/// Ends a frame in progress, resets the style, and shows the cursor again.
const leave_screen = "\x1b[?2026l\x1b[0m\x1b[?25h\x1b[?1049l";

/// Returns `error.NoTerminal` when the process has no controlling terminal.
pub fn open(io: Io) !Terminal {
    const tty = Io.Dir.openFileAbsolute(io, "/dev/tty", .{ .mode = .read_write }) catch
        return error.NoTerminal;
    errdefer tty.close(io);
    const original = posix.tcgetattr(tty.handle) catch return error.NoTerminal;
    var pipe: [2]posix.fd_t = undefined;
    if (posix.errno(posix.system.pipe(&pipe)) != .SUCCESS) return error.SystemResources;
    global = .{ .tty = tty.handle, .wake = pipe[1], .original = original };

    var raw = original;
    raw.iflag.BRKINT = false;
    raw.iflag.ICRNL = false;
    raw.iflag.INPCK = false;
    raw.iflag.ISTRIP = false;
    raw.iflag.IXON = false;
    raw.oflag.OPOST = false;
    raw.cflag.CSIZE = .CS8;
    raw.lflag.ECHO = false;
    raw.lflag.ICANON = false;
    raw.lflag.IEXTEN = false;
    raw.lflag.ISIG = false;
    raw.cc[@backingInt(posix.V.MIN)] = 1;
    raw.cc[@backingInt(posix.V.TIME)] = 0;
    try posix.tcsetattr(tty.handle, .FLUSH, raw);
    global.raw = true;
    errdefer restore();

    const action: posix.Sigaction = .{
        .handler = .{ .handler = onSignal },
        .mask = posix.sigemptyset(),
        .flags = posix.SA.RESTART,
    };
    for ([_]posix.SIG{ .WINCH, .INT, .TERM, .HUP }) |signal| posix.sigaction(signal, &action, null);

    try tty.writeStreamingAll(io, enter_screen);
    return .{ .tty = tty, .wake = pipe[0] };
}

/// Puts the terminal back as `open` found it. It does nothing when the
/// terminal is not open, and it is safe in a signal handler and in a panic.
pub fn restore() void {
    if (!global.raw) return;
    global.raw = false;
    _ = posix.system.write(global.tty, leave_screen.ptr, leave_screen.len);
    posix.tcsetattr(global.tty, .FLUSH, global.original) catch {};
}

fn onSignal(signal: posix.SIG) callconv(.c) void {
    const byte: u8 = if (signal == .WINCH) resized else 'q';
    _ = posix.system.write(global.wake, @ptrCast(&byte), 1);
}

/// What `wait` found readable. Neither means that the time ran out.
pub const Ready = struct {
    keys: bool = false,
    wake: bool = false,
};

/// Waits until the keyboard or the wake pipe has something to read, for at
/// most `timeout_ms`, or without limit when that is null.
pub fn wait(t: Terminal, timeout_ms: ?u31) Ready {
    const keys = t.tty.handle;
    if (builtin.os.tag.isDarwin()) {
        // On macOS, poll does not work on /dev/tty, but select does.
        var set: darwin.FdSet = .{};
        set.add(keys);
        set.add(t.wake);
        var timeout: posix.timeval = undefined;
        if (timeout_ms) |ms| timeout = .{ .sec = ms / 1000, .usec = (ms % 1000) * 1000 };
        const nfds = @max(keys, t.wake) + 1;
        while (true) {
            var readable = set;
            const timeout_ptr = if (timeout_ms == null) null else &timeout;
            switch (posix.errno(darwin.select(nfds, &readable, null, null, timeout_ptr))) {
                .SUCCESS => return .{ .keys = readable.has(keys), .wake = readable.has(t.wake) },
                .INTR => continue,
                else => return .{},
            }
        }
    }
    var fds = [_]posix.pollfd{
        .{ .fd = keys, .events = posix.POLL.IN, .revents = 0 },
        .{ .fd = t.wake, .events = posix.POLL.IN, .revents = 0 },
    };
    _ = posix.poll(&fds, timeout_ms orelse -1) catch return .{};
    return .{ .keys = fds[0].revents != 0, .wake = fds[1].revents != 0 };
}

const darwin = struct {
    /// The C library's fd_set: one bit per file descriptor below 1024.
    const FdSet = extern struct {
        bits: [32]u32 = @splat(0),

        fn add(set: *FdSet, fd: posix.fd_t) void {
            const n: u32 = @intCast(fd);
            set.bits[n / 32] |= @as(u32, 1) << @intCast(n % 32);
        }

        fn has(set: *const FdSet, fd: posix.fd_t) bool {
            const n: u32 = @intCast(fd);
            return set.bits[n / 32] >> @intCast(n % 32) & 1 != 0;
        }
    };

    extern "c" fn select(
        nfds: c_int,
        read: ?*FdSet,
        write: ?*FdSet,
        failed: ?*FdSet,
        timeout: ?*posix.timeval,
    ) c_int;
};

/// The size of the terminal, or 24 rows of 80 columns when it does not say.
pub fn size(t: Terminal) Size {
    var window: posix.winsize = .{ .row = 0, .col = 0, .xpixel = 0, .ypixel = 0 };
    const result = posix.system.ioctl(t.tty.handle, posix.T.IOCGWINSZ, @intFromPtr(&window));
    if (posix.errno(result) != .SUCCESS or window.row == 0 or window.col == 0) {
        return .{ .rows = 24, .cols = 80 };
    }
    return .{ .rows = window.row, .cols = window.col };
}
