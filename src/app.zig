//! The reader loop: navigation state, drawing, resize handling.
//! Knows nothing about termios — terminal mechanics live in tui.zig.

const std = @import("std");
const reader = @import("reader");
const tui = @import("tui.zig");

const Book = reader.Book;
const trace = reader.trace;

pub const Pos = struct { chapter: usize, page: usize };

const min_cols = 10;
const min_rows = 2; // one body row + the status row

pub fn run(gpa: std.mem.Allocator, io: std.Io, book: *Book, t: *tui.Tui, first_frame: trace.Token) !void {
    // Writer + buffer stay locals of this frame: File.Writer captures the
    // buffer slice, so neither may move (see the arena footgun in book.zig).
    var out_buf: [8192]u8 = undefined;
    var fw = std.Io.File.stdout().writer(io, &out_buf);
    const out = &fw.interface;

    const counts = try gpa.alloc(usize, book.chapterCount());
    defer gpa.free(counts);
    try fillPageCounts(book, counts);

    var size = try tui.querySize();
    var pos: Pos = .{ .chapter = nextNonEmpty(counts, 0) orelse 0, .page = 0 };

    try draw(gpa, out, book, pos, size, counts);
    trace.end(first_frame); // time to first page: process entry → first frame flushed

    while (true) {
        const key = try t.readInput() orelse {
            try checkResize(gpa, out, book, &pos, &size, counts);
            continue;
        };
        switch (key) {
            .quit => break,
            .none => {},
            else => {
                const prev = pos;
                pos = navigate(pos, key, counts);
                if (!std.meta.eql(pos, prev)) {
                    const span = trace.begin(if (pos.chapter != prev.chapter) .chapter_jump else .page_turn);
                    try draw(gpa, out, book, pos, size, counts);
                    trace.end(span);
                }
            },
        }
        try checkResize(gpa, out, book, &pos, &size, counts);
    }
}

fn checkResize(
    gpa: std.mem.Allocator,
    out: *std.Io.Writer,
    book: *Book,
    pos: *Pos,
    size: *tui.Size,
    counts: []usize,
) !void {
    const new = try tui.querySize();
    if (new.cols == size.cols and new.rows == size.rows) return;

    const span = trace.begin(.resize);
    size.* = new;
    if (new.cols >= min_cols and new.rows >= min_rows) {
        try book.setViewport(.{ .cols = new.cols, .rows = new.rows - 1 });
        try fillPageCounts(book, counts);
        pos.chapter = @min(pos.chapter, counts.len -| 1);
        pos.page = @min(pos.page, counts[pos.chapter] -| 1);
    }
    try out.writeAll("\x1b[2J"); // full clear: stale cells may lie outside the new frame
    try draw(gpa, out, book, pos.*, new, counts);
    trace.end(span);
}

fn fillPageCounts(book: *Book, counts: []usize) !void {
    for (counts, 0..) |*c, i| c.* = try book.pageCount(i);
}

fn draw(
    gpa: std.mem.Allocator,
    out: *std.Io.Writer,
    book: *Book,
    pos: Pos,
    size: tui.Size,
    counts: []const usize,
) !void {
    if (size.cols < min_cols or size.rows < min_rows) {
        try out.writeAll("\x1b[H\x1b[2Jterminal too small");
        return out.flush();
    }

    // Empty chapters (cover pages that segment to nothing) render as a blank page.
    const text: [:0]u8 = book.renderPage(gpa, pos.chapter, pos.page) catch |err| switch (err) {
        error.PageNotFound, error.ChapterNotFound => try gpa.dupeSentinel(u8, "", 0),
        else => return err,
    };
    defer gpa.free(text);

    try out.writeAll("\x1b[H");
    const body_rows = size.rows - 1;
    var rows_written: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (rows_written == body_rows) break;
        // OPOST is off: '\n' doesn't imply '\r', write both. \x1b[K clears the
        // rest of the row so shorter lines don't leave stale text behind.
        try out.print("{s}\x1b[K\r\n", .{line[0..@min(line.len, size.cols)]});
        rows_written += 1;
    }
    while (rows_written < body_rows) : (rows_written += 1) {
        try out.writeAll("\x1b[K\r\n");
    }

    var status_buf: [256]u8 = undefined;
    const status = formatStatus(&status_buf, book.title(), pos, counts.len, counts[pos.chapter], size.cols);
    try out.print("\x1b[7m{s}", .{status}); // inverse video, no trailing newline
    try out.splatByteAll(' ', size.cols - displayWidth(status));
    try out.writeAll("\x1b[27m");
    try out.flush();
}

/// `title · chapter x/y · page m/n`, truncated to `cols` display columns.
pub fn formatStatus(buf: []u8, title: ?[]const u8, pos: Pos, n_chapters: usize, n_pages: usize, cols: usize) []const u8 {
    const full = std.fmt.bufPrint(buf, "{s} · chapter {d}/{d} · page {d}/{d}", .{
        title orelse "(untitled)", pos.chapter + 1, n_chapters, pos.page + 1, n_pages,
    }) catch return buf[0..0]; // pathological title (>256 bytes): drop the status
    if (displayWidth(full) <= cols) return full;

    // Byte-truncate, then drop any trailing partial UTF-8 sequence ('·' is 2 bytes).
    var end = @min(full.len, cols);
    while (end > 0 and full[end - 1] & 0xC0 == 0x80) end -= 1;
    if (end > 0 and full[end - 1] & 0xC0 == 0xC0) end -= 1;
    return full[0..end];
}

// Column count for status text: ASCII + the 2-byte '·' separator. Matches the
// engine's byte-width model (paginate.zig is ASCII-width too, TODO(utf8) there).
fn displayWidth(s: []const u8) usize {
    var w: usize = 0;
    for (s) |b| {
        if (b & 0xC0 != 0x80) w += 1; // don't count UTF-8 continuation bytes
    }
    return w;
}

/// Pure navigation over per-chapter page counts. Chapters with zero pages are
/// skipped; at the ends of the book the position stays put.
pub fn navigate(pos: Pos, key: tui.Key, counts: []const usize) Pos {
    switch (key) {
        .next_page => {
            if (pos.page + 1 < counts[pos.chapter]) return .{ .chapter = pos.chapter, .page = pos.page + 1 };
            if (nextNonEmpty(counts, pos.chapter + 1)) |c| return .{ .chapter = c, .page = 0 };
            return pos;
        },
        .prev_page => {
            if (pos.page > 0) return .{ .chapter = pos.chapter, .page = pos.page - 1 };
            if (prevNonEmpty(counts, pos.chapter)) |c| return .{ .chapter = c, .page = counts[c] - 1 };
            return pos;
        },
        .next_chapter => {
            if (nextNonEmpty(counts, pos.chapter + 1)) |c| return .{ .chapter = c, .page = 0 };
            return pos;
        },
        .prev_chapter => {
            if (prevNonEmpty(counts, pos.chapter)) |c| return .{ .chapter = c, .page = 0 };
            return pos;
        },
        .first => return .{ .chapter = nextNonEmpty(counts, 0) orelse 0, .page = 0 },
        .last => {
            const c = prevNonEmpty(counts, counts.len) orelse return .{ .chapter = 0, .page = 0 };
            return .{ .chapter = c, .page = counts[c] - 1 };
        },
        .quit, .none => return pos,
    }
}

/// First chapter at index ≥ `from` with at least one page.
fn nextNonEmpty(counts: []const usize, from: usize) ?usize {
    var i = from;
    while (i < counts.len) : (i += 1) {
        if (counts[i] > 0) return i;
    }
    return null;
}

/// Last chapter at index < `before` with at least one page.
fn prevNonEmpty(counts: []const usize, before: usize) ?usize {
    var i = @min(before, counts.len);
    while (i > 0) {
        i -= 1;
        if (counts[i] > 0) return i;
    }
    return null;
}

const testing = std.testing;

test "navigate: pages within a chapter" {
    const counts = &[_]usize{ 3, 2 };
    try testing.expectEqual(Pos{ .chapter = 0, .page = 1 }, navigate(.{ .chapter = 0, .page = 0 }, .next_page, counts));
    try testing.expectEqual(Pos{ .chapter = 0, .page = 0 }, navigate(.{ .chapter = 0, .page = 1 }, .prev_page, counts));
}

test "navigate: page wrap across chapter boundary, skipping empty chapters" {
    const counts = &[_]usize{ 3, 0, 2 };
    // last page of ch0 → first page of ch2 (ch1 is empty)
    try testing.expectEqual(Pos{ .chapter = 2, .page = 0 }, navigate(.{ .chapter = 0, .page = 2 }, .next_page, counts));
    // first page of ch2 → last page of ch0
    try testing.expectEqual(Pos{ .chapter = 0, .page = 2 }, navigate(.{ .chapter = 2, .page = 0 }, .prev_page, counts));
}

test "navigate: clamps at book ends" {
    const counts = &[_]usize{ 3, 2 };
    const last: Pos = .{ .chapter = 1, .page = 1 };
    try testing.expectEqual(last, navigate(last, .next_page, counts));
    const first: Pos = .{ .chapter = 0, .page = 0 };
    try testing.expectEqual(first, navigate(first, .prev_page, counts));
    try testing.expectEqual(last, navigate(last, .next_chapter, counts));
    try testing.expectEqual(Pos{ .chapter = 0, .page = 0 }, navigate(first, .prev_chapter, counts));
}

test "navigate: chapter jumps land on page 0 of non-empty chapters" {
    const counts = &[_]usize{ 3, 0, 2 };
    try testing.expectEqual(Pos{ .chapter = 2, .page = 0 }, navigate(.{ .chapter = 0, .page = 1 }, .next_chapter, counts));
    try testing.expectEqual(Pos{ .chapter = 0, .page = 0 }, navigate(.{ .chapter = 2, .page = 1 }, .prev_chapter, counts));
}

test "navigate: first and last" {
    const counts = &[_]usize{ 0, 3, 2 };
    try testing.expectEqual(Pos{ .chapter = 1, .page = 0 }, navigate(.{ .chapter = 2, .page = 1 }, .first, counts));
    try testing.expectEqual(Pos{ .chapter = 2, .page = 1 }, navigate(.{ .chapter = 1, .page = 0 }, .last, counts));
}

test "formatStatus: full and truncated" {
    var buf: [256]u8 = undefined;
    const s = formatStatus(&buf, "Moby Dick", .{ .chapter = 0, .page = 2 }, 12, 86, 80);
    try testing.expectEqualStrings("Moby Dick · chapter 1/12 · page 3/86", s);

    const t = formatStatus(&buf, "Moby Dick", .{ .chapter = 0, .page = 2 }, 12, 86, 12);
    try testing.expect(std.mem.startsWith(u8, s, t)); // a prefix of the full status
    try testing.expect(displayWidth(t) <= 12); // fits the columns
    try testing.expect(std.unicode.utf8ValidateSlice(t)); // never splits a '·'
}

test "formatStatus: null title" {
    var buf: [256]u8 = undefined;
    const s = formatStatus(&buf, null, .{ .chapter = 0, .page = 0 }, 1, 1, 80);
    try testing.expectEqualStrings("(untitled) · chapter 1/1 · page 1/1", s);
}
