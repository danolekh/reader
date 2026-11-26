//! Terminal mechanics: raw mode, alternate screen, size query, key decoding.
//! Knows nothing about books — the reader loop lives in app.zig.

const std = @import("std");
const posix = std.posix;

pub const Size = struct { cols: u16, rows: u16 };

pub const Key = enum {
    next_page,
    prev_page,
    next_chapter,
    prev_chapter,
    first,
    last,
    quit,
    none,
};

const enter_seq = "\x1b[?1049h\x1b[?25l\x1b[2J\x1b[H"; // alt screen, hide cursor, clear, home
const leave_seq = "\x1b[?1049l\x1b[?25h"; // main screen, show cursor

// Restore state reachable without a *Tui, for the signal handler and panic
// hook. Everything emergencyRestore does must be async-signal-safe (tcsetattr
// and write both are, per POSIX).
var g_saved: ?struct { fd: posix.fd_t, orig: posix.termios } = null;

pub const Tui = struct {
    fd: posix.fd_t,
    orig: posix.termios,
    active: bool,

    pub fn init() !Tui {
        const fd = posix.STDIN_FILENO;
        const orig = try posix.tcgetattr(fd);

        var raw = orig;
        raw.lflag.ECHO = false;
        raw.lflag.ICANON = false;
        raw.lflag.ISIG = false; // Ctrl-C arrives as 0x03 input → quits through normal cleanup
        raw.lflag.IEXTEN = false;
        raw.iflag.IXON = false;
        raw.iflag.ICRNL = false;
        raw.iflag.BRKINT = false;
        raw.iflag.INPCK = false;
        raw.iflag.ISTRIP = false;
        raw.oflag.OPOST = false; // '\n' no longer implies '\r' — writers must emit "\r\n"
        // read() returns after ≥1 byte, or 0 after ≤100ms of silence. That tick
        // drives resize polling — SIGWINCH can't wake posix.read, it restarts
        // on EINTR internally.
        raw.cc[@intFromEnum(posix.V.MIN)] = 0;
        raw.cc[@intFromEnum(posix.V.TIME)] = 1;
        try posix.tcsetattr(fd, .FLUSH, raw);

        g_saved = .{ .fd = fd, .orig = orig };
        rawWrite(posix.STDOUT_FILENO, enter_seq);

        return .{ .fd = fd, .orig = orig, .active = true };
    }

    /// Idempotent — main calls it explicitly before printing the trace report
    /// and keeps a `defer` as a safety net.
    pub fn deinit(self: *Tui) void {
        if (!self.active) return;
        self.active = false;
        g_saved = null;
        rawWrite(posix.STDOUT_FILENO, leave_seq);
        posix.tcsetattr(self.fd, .FLUSH, self.orig) catch {};
    }

    /// One decoded key, or null on the ~100ms idle tick.
    pub fn readInput(self: *Tui) !?Key {
        var buf: [3]u8 = undefined;
        const n = try posix.read(self.fd, buf[0..1]);
        if (n == 0) return null;
        if (buf[0] != 0x1b) return decodeKey(buf[0..1]);
        // Escape sequence: the rest is already buffered, or lands within the
        // next VTIME window. A bare ESC press reads 0 here and decodes to .none.
        const m = try posix.read(self.fd, buf[1..3]);
        return decodeKey(buf[0 .. 1 + m]);
    }
};

/// Restore the terminal from a signal handler or panic. Async-signal-safe,
/// idempotent, no-op if the TUI never started.
pub fn emergencyRestore() void {
    const saved = g_saved orelse return;
    g_saved = null;
    rawWrite(posix.STDOUT_FILENO, leave_seq);
    posix.tcsetattr(saved.fd, .FLUSH, saved.orig) catch {};
}

/// Callable before init (main sizes the Book viewport before entering the TUI).
pub fn querySize() !Size {
    var ws: posix.winsize = undefined;
    if (std.c.ioctl(posix.STDOUT_FILENO, posix.T.IOCGWINSZ, &ws) != 0)
        return error.NotATerminal;
    if (ws.col == 0 or ws.row == 0) return .{ .cols = 80, .rows = 24 };
    return .{ .cols = ws.col, .rows = ws.row };
}

// std.posix.write doesn't exist in 0.16; std.c.write is fine on macOS
// (libSystem is always linked) and async-signal-safe.
fn rawWrite(fd: posix.fd_t, bytes: []const u8) void {
    _ = std.c.write(fd, bytes.ptr, bytes.len);
}

pub fn decodeKey(buf: []const u8) Key {
    if (buf.len == 1) return switch (buf[0]) {
        ' ', 'j' => .next_page,
        'b', 'k' => .prev_page,
        ']' => .next_chapter,
        '[' => .prev_chapter,
        'g' => .first,
        'G' => .last,
        'q', 0x03, 0x04 => .quit, // q, Ctrl-C, Ctrl-D
        else => .none,
    };
    // CSI ("\x1b[A") and SS3 ("\x1bOA") arrow variants
    if (buf.len == 3 and buf[0] == 0x1b and (buf[1] == '[' or buf[1] == 'O')) return switch (buf[2]) {
        'C', 'B' => .next_page, // Right, Down
        'D', 'A' => .prev_page, // Left, Up
        else => .none,
    };
    return .none; // bare ESC, truncated or unknown sequence
}

const testing = std.testing;

test "decodeKey: single-byte mappings" {
    try testing.expectEqual(Key.next_page, decodeKey(" "));
    try testing.expectEqual(Key.next_page, decodeKey("j"));
    try testing.expectEqual(Key.prev_page, decodeKey("b"));
    try testing.expectEqual(Key.prev_page, decodeKey("k"));
    try testing.expectEqual(Key.next_chapter, decodeKey("]"));
    try testing.expectEqual(Key.prev_chapter, decodeKey("["));
    try testing.expectEqual(Key.first, decodeKey("g"));
    try testing.expectEqual(Key.last, decodeKey("G"));
    try testing.expectEqual(Key.quit, decodeKey("q"));
    try testing.expectEqual(Key.quit, decodeKey(&.{0x03})); // Ctrl-C
    try testing.expectEqual(Key.quit, decodeKey(&.{0x04})); // Ctrl-D
    try testing.expectEqual(Key.none, decodeKey("x"));
}

test "decodeKey: arrow sequences" {
    try testing.expectEqual(Key.prev_page, decodeKey("\x1b[A")); // Up
    try testing.expectEqual(Key.next_page, decodeKey("\x1b[B")); // Down
    try testing.expectEqual(Key.next_page, decodeKey("\x1b[C")); // Right
    try testing.expectEqual(Key.prev_page, decodeKey("\x1b[D")); // Left
    try testing.expectEqual(Key.none, decodeKey("\x1b[Z")); // unknown CSI
    try testing.expectEqual(Key.prev_page, decodeKey("\x1bOA")); // SS3 Up
}

test "decodeKey: bare and truncated escapes" {
    try testing.expectEqual(Key.none, decodeKey("\x1b"));
    try testing.expectEqual(Key.none, decodeKey("\x1b["));
    try testing.expectEqual(Key.none, decodeKey("\x1bx["));
}
