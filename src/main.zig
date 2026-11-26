const std = @import("std");
const Io = std.Io;

const reader = @import("reader");
const tui = @import("tui.zig");
const app = @import("app.zig");
const Book = reader.Book;

// A panic inside the TUI must restore the terminal first, or the trace prints
// invisibly into the alternate screen with echo off.
pub const panic = std.debug.FullPanic(panicHandler);

fn panicHandler(msg: []const u8, first_trace_addr: ?usize) noreturn {
    tui.emergencyRestore();
    std.debug.defaultPanic(msg, first_trace_addr);
}

// External kill (SIGTERM/SIGHUP). Ctrl-C never gets here — ISIG is off in raw
// mode, so it arrives as input byte 0x03 and quits through normal cleanup.
fn onSignal(_: std.posix.SIG) callconv(.c) void {
    tui.emergencyRestore();
    std.process.exit(1);
}

const ReaderEror = error{MissingPath};

const Options = struct { path: [:0]u8, timing: bool };

fn parseArgs(alloc: std.mem.Allocator, args: std.process.Args) !Options {
    const slice = try args.toSlice(alloc);
    defer alloc.free(slice);

    var path: ?[]const u8 = null;
    var timing = false;
    for (slice[1..]) |arg| {
        if (std.mem.eql(u8, arg, "--timing")) {
            timing = true;
        } else if (path == null) {
            path = arg;
        }
    }

    const p = path orelse return ReaderEror.MissingPath;
    return .{ .path = try alloc.dupeSentinel(u8, p, 0), .timing = timing };
}

pub fn main(init: std.process.Init) !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const alloc = gpa.allocator();

    const opts = parseArgs(alloc, init.minimal.args) catch |err| switch (err) {
        error.MissingPath => {
            std.log.err("usage: reader <book.epub> [--timing]", .{});
            return;
        },
        else => return err,
    };
    defer alloc.free(opts.path);

    reader.trace.init(init.io, opts.timing);
    const first_frame = reader.trace.begin(.first_frame);

    const is_tty = std.c.isatty(std.posix.STDIN_FILENO) != 0 and
        std.c.isatty(std.posix.STDOUT_FILENO) != 0;

    if (!is_tty) {
        // Piped/redirected: keep the plain listing so scripts still work.
        var book = try Book.init(alloc, init.io, opts.path, .{ .cols = 80, .rows = 24 });
        defer book.deinit();
        for (book.chapters().items, 0..) |chapter, i| {
            std.log.info("{s}", .{chapter});
            std.log.info("pages count: {any}", .{book.pageCount(i)});
        }
        if (opts.timing) try reportTiming(init.io, &book);
        return;
    }

    // Open the book BEFORE entering the alternate screen: a slow open shows a
    // normal cursor and errors print readably.
    const size = try tui.querySize();
    var book = try Book.init(alloc, init.io, opts.path, .{
        .cols = size.cols,
        .rows = @max(size.rows, 2) - 1, // status row reserved
    });
    defer book.deinit();

    var sa: std.posix.Sigaction = .{
        .handler = .{ .handler = onSignal },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.TERM, &sa, null);
    std.posix.sigaction(.HUP, &sa, null);

    var t = try tui.Tui.init();
    defer t.deinit(); // safety net — idempotent

    try app.run(alloc, init.io, &book, &t, first_frame);

    // Leave the alternate screen before reporting, so the table lands in
    // normal scrollback (or wherever stderr is redirected).
    t.deinit();
    if (opts.timing) try reportTiming(init.io, &book);
}

fn reportTiming(io: std.Io, book: *Book) !void {
    var buf: [4096]u8 = undefined;
    var fw = std.Io.File.stderr().writer(io, &buf);
    const w = &fw.interface;
    try reader.trace.report(w);
    const mem = book.memoryStats();
    try w.print("book_arena: {Bi:.1} · packing_arena: {Bi:.1}\n", .{ mem.book_arena, mem.packing_arena });
    try w.flush();
}

test {
    _ = Book;
    _ = tui;
    _ = app;
}
