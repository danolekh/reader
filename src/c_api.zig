//! C ABI for the reader engine (libreader).
//!
//! Everything here is an `export fn` with the C calling convention, so a C/Swift
//! host can call it. No Zig types cross the boundary — handles are opaque
//! pointers, strings are NUL-terminated `[*:0]`.
//!
//! Build incrementally: this file starts with a single smoke function to prove
//! the build → .a pipeline, then grows to wrap `Book`.

const std = @import("std");
const Book = @import("book.zig");
const trace = @import("trace.zig");

const gpa = std.heap.c_allocator;

const Handle = struct { threaded: std.Io.Threaded, book: Book };

export fn reader_open(path: [*:0]const u8, cols: u32, rows: u32) ?*Handle {
    const h = gpa.create(Handle) catch return null;

    h.threaded = std.Io.Threaded.init(gpa, .{});
    const io = h.threaded.io(); // userdata points to h.threaded - stable on the heap

    // Opt-in perf tracing for the whole open; a host sets READER_TIMING and can
    // later fetch the span table via reader_timing_report.
    trace.init(io, std.c.getenv("READER_TIMING") != null);

    h.book = Book.init(gpa, io, std.mem.span(path), .{ .cols = cols, .rows = rows }) catch {
        h.threaded.deinit();
        gpa.destroy(h);
        return null; // can't use errdefer - this fn returns ?*Handle, not an error union
    };

    return h;
}

export fn reader_close(handle: ?*Handle) void {
    const h = handle orelse return;
    h.book.deinit();
    h.threaded.deinit();
    gpa.destroy(h);
}

export fn reader_title(handle: ?*Handle) ?[*:0]const u8 {
    const h = handle orelse return null;
    return if (h.book.title()) |a| a.ptr else null;
}

export fn reader_author(handle: ?*Handle) ?[*:0]const u8 {
    const h = handle orelse return null;
    return if (h.book.author()) |a| a.ptr else null;
}

// owned: caller must reader_free_string the result. Note: these are spine
// idrefs, not human-readable titles — NCX/nav-doc titles are future work.
export fn reader_chapter_name(handle: ?*Handle, chapter: usize) ?[*:0]u8 {
    const h = handle orelse return null;
    const name = h.book.getChapterNameByIndex(chapter) catch return null;
    const dup = gpa.dupeSentinel(u8, name, 0) catch return null;
    return dup.ptr;
}

export fn reader_chapter_count(handle: ?*Handle) usize {
    const h = handle orelse return 0;
    return h.book.chapterCount();
}

export fn reader_page_count(handle: ?*Handle, chapter: usize) usize {
    const h = handle orelse return 0;
    return h.book.pageCount(chapter) catch 0;
}

// owned: caller must reader_free_string the result
export fn reader_render_page(handle: ?*Handle, chapter: usize, page: usize) ?[*:0]u8 {
    const h = handle orelse return null;
    const text = h.book.renderPage(gpa, chapter, page) catch return null;
    return text.ptr;
}

export fn reader_free_string(s: ?[*:0]u8) void {
    const p = s orelse return;
    gpa.free(std.mem.span(p));
}

// owned: caller must reader_free_string the result. Null when tracing was not
// enabled (READER_TIMING unset at reader_open) or on allocation failure.
export fn reader_timing_report(handle: ?*Handle) ?[*:0]u8 {
    _ = handle orelse return null;
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    trace.report(&aw.writer) catch return null;
    if (aw.written().len == 0) return null; // tracing disabled → empty report
    const owned = aw.toOwnedSliceSentinel(0) catch return null;
    return owned.ptr;
}

export fn reader_set_viewport(handle: ?*Handle, cols: u32, rows: u32) void {
    const h = handle orelse return;
    h.book.setViewport(.{ .cols = cols, .rows = rows }) catch {};
}
