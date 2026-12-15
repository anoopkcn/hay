//! The terminal hay draws on. It is the controlling terminal, /dev/tty,
//! because stdin and stdout are pipes. While open it is in raw mode, and hay
//! has either the alternate screen or a few rows below where the cursor was.

const Terminal = @This();

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const posix = std.posix;

tty: Io.File,
/// Signal handlers write a byte to a pipe, and this is its read end. Polling
/// it together with the keyboard turns signals into ordinary events.
wake: posix.fd_t,
/// Whether hay draws on the alternate screen, or else on rows of the normal
/// screen that it reserved below the cursor.
full_screen: bool,

pub const Size = struct {
    rows: u16,
    cols: u16,
};

/// How many rows of the window hay draws on, the prompt's row included.
pub const Height = union(enum) {
    rows: u16,
    /// A share of the window's rows, from 1 to 100.
    percent: u8,

    pub const default: Height = .{ .percent = 40 };
    /// A share of the window is at least this many rows, if it has them.
    const min_share = 10;

    /// Reads "15" as rows and "40%" as a share of the window. Returns null
    /// for anything else, and for fewer than 2 rows.
    pub fn parse(text: []const u8) ?Height {
        if (std.mem.endsWith(u8, text, "%")) {
            const percent = std.fmt.parseInt(u8, text[0 .. text.len - 1], 10) catch return null;
            return if (percent >= 1 and percent <= 100) .{ .percent = percent } else null;
        }
        const rows = std.fmt.parseInt(u16, text, 10) catch return null;
        return if (rows >= 2) .{ .rows = rows } else null;
    }

    /// The rows to draw on in a window of `window_rows`.
    pub fn resolve(height: Height, window_rows: u16) u16 {
        const wanted: u32 = switch (height) {
            .rows => |rows| rows,
            .percent => |percent| if (percent == 100)
                window_rows
            else
                @max(min_share, @as(u32, window_rows) * percent / 100),
        };
        return @intCast(@min(wanted, window_rows));
    }
};

/// The byte a window-size change writes to the wake pipe. Any other byte
/// means a signal that asks hay to end.
pub const resized = 'w';
const signals = [_]posix.SIG{ .WINCH, .INT, .TERM, .HUP };

/// What the signal and panic handlers need, since they take no arguments.
var global: struct {
    tty: posix.fd_t = -1,
    wake: posix.fd_t = -1,
    original: posix.termios = undefined,
    previous: [signals.len]posix.Sigaction = undefined,
    raw: std.atomic.Value(bool) = .init(false),
    /// What `restore` writes to give the screen back.
    leave: []const u8 = "",
} = .{};

/// Lines are not wrapped while hay is open. A line that turns out wider than
/// hay measured is then cut by the terminal, and cannot push rows down.
const no_wrap = "\x1b[?7l";
const enter_screen = "\x1b[?1049h\x1b[H";
/// Both ways of leaving end a frame in progress, reset the style, show the
/// cursor again and turn wrapping back on. Leaving the reserved rows also
/// clears them, from the first one, where the cursor rests between frames.
const leave_screen = "\x1b[?2026l\x1b[0m\x1b[?25h\x1b[?7h\x1b[?1049l";
const leave_rows = "\x1b[?2026l\x1b[0m\r\x1b[J\x1b[?25h\x1b[?7h";

/// Puts the terminal in raw mode and takes the alternate screen when
/// `height` asks for the whole window. Returns `error.NoTerminal` when the
/// process has no controlling terminal.
pub fn open(io: Io, height: Height) !Terminal {
    const tty = Io.Dir.openFileAbsolute(io, "/dev/tty", .{ .mode = .read_write }) catch
        return error.NoTerminal;
    errdefer tty.close(io);
    const original = posix.tcgetattr(tty.handle) catch return error.NoTerminal;
    var pipe: [2]posix.fd_t = undefined;
    if (posix.errno(posix.system.pipe(&pipe)) != .SUCCESS) return error.SystemResources;
    if (builtin.os.tag.isDarwin() and (tty.handle >= 1024 or pipe[0] >= 1024)) {
        return error.SystemResources;
    }
    const nonblock: usize = @as(u32, @bitCast(posix.O{ .NONBLOCK = true }));
    _ = posix.system.fcntl(pipe[1], posix.F.SETFL, nonblock);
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
    const action: posix.Sigaction = .{
        .handler = .{ .handler = onSignal },
        .mask = posix.sigemptyset(),
        .flags = posix.SA.RESTART,
    };
    for (signals, &global.previous) |signal, *old| posix.sigaction(signal, &action, old);
    posix.tcsetattr(tty.handle, .NOW, raw) catch |err| {
        restoreSignals();
        return err;
    };
    global.raw.store(true, .release);
    errdefer restore();

    var t: Terminal = .{ .tty = tty, .wake = pipe[0], .full_screen = false };
    const window = t.size();
    const rows = height.resolve(window.rows);
    t.full_screen = rows == window.rows;
    global.leave = if (t.full_screen) leave_screen else leave_rows;
    try tty.writeStreamingAll(io, if (t.full_screen) enter_screen ++ no_wrap else no_wrap);
    return t;
}

/// Makes sure that `rows` rows exist from the cursor's row down, which
/// scrolls the window when the cursor is near its bottom, and leaves the
/// cursor on the first of them. Does nothing on the alternate screen.
pub fn reserve(t: Terminal, w: *Io.Writer, rows: u16) Io.Writer.Error!void {
    if (t.full_screen or rows < 2) return;
    try w.splatByteAll('\n', rows - 1);
    try w.print("\x1b[{d}A", .{rows - 1});
}

/// Puts the terminal back as `open` found it. It does nothing when the
/// terminal is not open, and it is safe in a signal handler and in a panic.
pub fn restore() void {
    if (!global.raw.swap(false, .acq_rel)) return;
    const byte: u8 = 'q';
    _ = posix.system.write(global.wake, @ptrCast(&byte), 1);
    _ = posix.system.write(global.tty, global.leave.ptr, global.leave.len);
    posix.tcsetattr(global.tty, .FLUSH, global.original) catch {};
    restoreSignals();
}

fn restoreSignals() void {
    for (signals, &global.previous) |signal, *old| posix.sigaction(signal, old, null);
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

const testing = std.testing;

test "a height is rows or a share of the window" {
    try testing.expectEqual(Height{ .rows = 15 }, Height.parse("15").?);
    try testing.expectEqual(Height{ .percent = 40 }, Height.parse("40%").?);
    try testing.expectEqual(Height{ .percent = 100 }, Height.parse("100%").?);
    for ([_][]const u8{ "", "%", "0%", "101%", "1", "x", "-3", "4 0%" }) |bad| {
        try testing.expectEqual(null, Height.parse(bad));
    }
}

test "a height never exceeds the window" {
    const share: Height = .{ .percent = 40 };
    try testing.expectEqual(20, share.resolve(50));
    // A share has a floor, which a small window caps.
    try testing.expectEqual(10, share.resolve(24));
    try testing.expectEqual(8, share.resolve(8));
    try testing.expectEqual(50, (Height{ .percent = 100 }).resolve(50));
    try testing.expectEqual(5, (Height{ .percent = 100 }).resolve(5));
    try testing.expectEqual(15, (Height{ .rows = 15 }).resolve(50));
    try testing.expectEqual(12, (Height{ .rows = 15 }).resolve(12));
    try testing.expectEqual(10, Height.default.resolve(10));
}
