const std = @import("std");
const Xml = @import("xml.zig");
const Epub = @import("epub.zig");
const Paginate = @import("paginate.zig");
const trace = @import("trace.zig");

const eql = std.mem.eql;

// ── Memory model ────────────────────────────────────────────────────────────
// Every allocation is chosen by HOW LONG IT MUST LIVE:
//   • Scratch (within a fn)  → `gpa` + defer/errdefer  (chunks, opf bytes, paths)
//   • Book-lifetime          → `book_arena`  (OpfData, chapter content, segments,
//                              the cache tables/keys)
//   • Viewport-lifetime      → `packing_arena`  (pages only; reset() on resize)
// `Epub` keeps its own arena for the zip index. Slices (Run.body, page text) are
// VIEWS into book_arena-owned content — never freed individually; the arenas free
// the backing wholesale.
//
// Footgun: `ArenaAllocator.allocator()` captures `&arena`, and `Book` is returned
// by value (its arenas move). So never store a handle — derive
// `self.book_arena.allocator()` / `self.packing_arena.allocator()` fresh (`self` is
// stable). The caches are UNMANAGED so they don't store a soon-stale allocator.

const ManifestItem = struct { href: []const u8, media_type: []const u8 };
const OpfData = struct {
    title: ?[:0]const u8,
    author: ?[:0]const u8,
    manifest: std.StringHashMapUnmanaged(ManifestItem), // id -> item
    spine: std.ArrayList([]const u8), // ordered idrefs
};

const BookError = error{ ChapterNotFound, PageNotFound };
const Viewport = Paginate.Viewport;

/// A search match. `start`/`end` are byte offsets into the chapter's text — a
/// STABLE anchor (unlike page/line, which change on reflow). Resolving an offset
/// to {page, line} is a future `locate()` against the current pages.
pub const Hit = struct {
    chapter: []const u8, // chapter id — borrows from the book
    start: usize, // byte offset into the chapter text (inclusive)
    end: usize, // byte offset (exclusive) == start + query.len
    snippet: []const u8, // context window — borrows from the chapter text
};

epub: Epub,
gpa: std.mem.Allocator,
book_arena: std.heap.ArenaAllocator,
packing_arena: std.heap.ArenaAllocator,
opf_data: OpfData,
viewport: Viewport,
segmentation_cache: std.StringHashMapUnmanaged(std.ArrayList(Paginate.Segment)), // chapter -> segments
packing_cache: std.StringHashMapUnmanaged(std.ArrayList(Paginate.Page)), // chapter -> pages
text_cache: std.StringHashMapUnmanaged([]const u8), // chapter -> full text

const Self = @This();

const container_xml_path = "META-INF/container.xml";

pub fn init(gpa: std.mem.Allocator, io: std.Io, path: [:0]const u8, viewport: Viewport) !Self {
    const t_init = trace.begin(.book_init);

    const t_open = trace.begin(.epub_open);
    var epub = try Epub.init(gpa, io, path);
    trace.end(t_open);
    errdefer epub.deinit();

    var book_arena = std.heap.ArenaAllocator.init(gpa);
    errdefer book_arena.deinit();
    var packing_arena = std.heap.ArenaAllocator.init(gpa);
    errdefer packing_arena.deinit();

    const ba = book_arena.allocator();
    const pa = packing_arena.allocator();

    // ── OPF discovery (scratch on gpa) ──────────────────────────────────────
    const t_opf = trace.begin(.opf_parse);
    const rootfile_path = try getRootfilePath(gpa, &epub);
    defer gpa.free(rootfile_path);
    const opf_base_dir = std.fs.path.dirnamePosix(rootfile_path) orelse "";

    const opf_content = try epub.getEntryContent(gpa, rootfile_path);
    defer gpa.free(opf_content);

    var opf_xml = try Xml.parse(gpa, opf_content);
    defer Xml.deinitChunks(gpa, &opf_xml);

    const opf_data = try getOpfData(ba, opf_xml, opf_base_dir);
    trace.end(t_opf);

    // ── Indexing: segment + paginate every chapter, cache both ──────────────
    var segmentation_cache: std.StringHashMapUnmanaged(std.ArrayList(Paginate.Segment)) = .empty;
    var packing_cache: std.StringHashMapUnmanaged(std.ArrayList(Paginate.Page)) = .empty;
    var text_cache: std.StringHashMapUnmanaged([]const u8) = .empty;

    for (opf_data.spine.items) |chapter| {
        const item = opf_data.manifest.get(chapter) orelse return BookError.ChapterNotFound;

        // Content lives in book_arena: segments slice into it, so it must outlive
        // them. (NOT freed here — the arena reclaims it at deinit.)
        const t_extract = trace.begin(.chapter_extract);
        const content = try epub.getEntryContent(ba, item.href);
        trace.end(t_extract);

        const t_xml = trace.begin(.chapter_xml);
        var chunks = try Xml.parse(gpa, content); // scratch — chunks are structural
        trace.end(t_xml);
        defer Xml.deinitChunks(gpa, &chunks);

        const t_segment = trace.begin(.chapter_segment);
        const segments = try Paginate.segment(ba, chunks);
        trace.end(t_segment);
        try segmentation_cache.put(ba, chapter, segments);

        const t_text = trace.begin(.chapter_text);
        const text = try buildChapterText(ba, segments);
        trace.end(t_text);
        try text_cache.put(ba, chapter, text);

        const t_pack = trace.begin(.chapter_pack);
        const pages = try Paginate.pack(pa, segments, viewport);
        trace.end(t_pack);
        try packing_cache.put(ba, chapter, pages); // table in book_arena; pages in packing_arena
    }

    trace.end(t_init);
    return .{
        .epub = epub,
        .gpa = gpa,
        .book_arena = book_arena,
        .packing_arena = packing_arena,
        .opf_data = opf_data,
        .viewport = viewport,
        .segmentation_cache = segmentation_cache,
        .packing_cache = packing_cache,
        .text_cache = text_cache,
    };
}

pub fn chapterCount(self: *Self) usize {
    return self.chapters().items.len;
}

pub fn getChapterNameByIndex(self: *Self, index: usize) ![]const u8 {
    const names = self.chapters().items;
    if (index > names.len - 1) return BookError.ChapterNotFound;
    return names[index];
}

pub fn pageCount(self: *Self, chapter_index: usize) !usize {
    const chapter_name = try self.getChapterNameByIndex(chapter_index);
    const pages = self.packing_cache.get(chapter_name) orelse return 0;
    return pages.items.len;
}

pub fn title(self: *Self) ?[:0]const u8 {
    return self.opf_data.title;
}

pub fn author(self: *Self) ?[:0]const u8 {
    return self.opf_data.author;
}

/// Render one page (0-based) to caller-owned text: lines joined by '\n'; a blank
/// line is empty; a text line is its runs joined by ' ', plus a trailing '-' when
/// the line is a hyphenated continuation. Caller frees the returned slice.
pub fn renderPage(self: *Self, alloc: std.mem.Allocator, chapter_index: usize, page: usize) ![:0]u8 {
    const t = trace.begin(.render_page);
    defer trace.end(t);
    const chapter_name = try self.getChapterNameByIndex(chapter_index);
    const pages = self.packing_cache.get(chapter_name) orelse return BookError.ChapterNotFound;
    if (page >= pages.items.len) return BookError.PageNotFound;
    const page_data = pages.items[page];

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    for (page_data.lines, 0..) |line, i| {
        if (i > 0) try out.append(alloc, '\n'); // separate lines (blank → empty)
        switch (line) {
            .blank => {},
            .text => |txt| {
                for (txt.runs.items, 0..) |run, j| {
                    if (j > 0) try out.append(alloc, ' '); // space between runs
                    try out.appendSlice(alloc, run.body);
                }
                if (txt.hyphenated) try out.append(alloc, '-');
            },
        }
    }

    return out.toOwnedSliceSentinel(alloc, 0);
}

pub fn deinit(self: *Self) void {
    // One wholesale free per lifetime. Pages first (they view into content).
    self.packing_arena.deinit(); // all pages
    self.book_arena.deinit(); // OpfData, content, segments, cache tables
    self.epub.deinit(); // zip index + epub arena + closes the file
}

/// Re-paginate every chapter for a new viewport. The expensive segmentation is
/// reused; only the pages are rebuilt. All old pages are dropped at once.
pub fn setViewport(self: *Self, vp: Viewport) !void {
    const t = trace.begin(.set_viewport);
    defer trace.end(t);
    _ = self.packing_arena.reset(.retain_capacity); // drop all pages wholesale
    const pa = self.packing_arena.allocator();
    var it = self.segmentation_cache.iterator();
    while (it.next()) |e| {
        const pages = try Paginate.pack(pa, e.value_ptr.*, vp);
        self.packing_cache.getPtr(e.key_ptr.*).?.* = pages; // table persists; replace value
    }
    self.viewport = vp;
}

pub fn chapters(self: *Self) std.ArrayList([]const u8) {
    return self.opf_data.spine;
}

pub const MemoryStats = struct { book_arena: usize, packing_arena: usize };

/// Capacity high-water marks of the two arenas (bytes obtained from the OS).
pub fn memoryStats(self: *Self) MemoryStats {
    return .{
        .book_arena = self.book_arena.queryCapacity(),
        .packing_arena = self.packing_arena.queryCapacity(),
    };
}

/// Case-insensitive substring search across all chapters in reading order.
/// The returned slice is gpa-owned — free it with `gpa.free`. Each Hit's
/// `chapter` and `snippet` are VIEWS into the book; they are valid only while the
/// book lives (do not use them after `deinit`).
pub fn search(self: *Self, gpa: std.mem.Allocator, query: []const u8) ![]Hit {
    const t = trace.begin(.search);
    defer trace.end(t);
    var hits: std.ArrayList(Hit) = .empty;
    errdefer hits.deinit(gpa);
    if (query.len == 0) return hits.toOwnedSlice(gpa);

    for (self.opf_data.spine.items) |chapter| {
        const text = self.text_cache.get(chapter) orelse continue;
        try collectMatches(gpa, &hits, chapter, text, query);
    }
    return hits.toOwnedSlice(gpa);
}

fn collectMatches(
    gpa: std.mem.Allocator,
    hits: *std.ArrayList(Hit),
    chapter: []const u8,
    text: []const u8,
    query: []const u8,
) !void {
    var start: usize = 0;
    while (std.ascii.findIgnoreCasePos(text, start, query)) |pos| {
        const end = pos + query.len;
        try hits.append(gpa, .{ .chapter = chapter, .start = pos, .end = end, .snippet = snippet(text, pos, end) });
        start = end; // non-overlapping
    }
}

/// A small context window around [start, end), clamped to the text. View into `text`.
fn snippet(text: []const u8, start: usize, end: usize) []const u8 {
    const ctx = 30;
    return text[start -| ctx..@min(text.len, end + ctx)];
}

/// Builds a chapter's contiguous searchable text from its segments: runs joined by
/// single spaces, paragraphs separated by a blank line. Leading/trailing/repeated
/// breaks are dropped (lazy `pending_break`, like the packer). Lives in `alloc`
/// (the book arena); search offsets index into this buffer.
fn buildChapterText(alloc: std.mem.Allocator, segments: std.ArrayList(Paginate.Segment)) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    var pending_break = false;
    var first = true;
    for (segments.items) |seg| switch (seg) {
        .run => |run| {
            if (pending_break) {
                try out.appendSlice(alloc, "\n\n");
                pending_break = false;
            } else if (!first) {
                try out.append(alloc, ' ');
            }
            try out.appendSlice(alloc, run.body);
            first = false;
        },
        .paragraph_break => if (!first) {
            pending_break = true;
        },
    };

    return out.toOwnedSlice(alloc);
}

fn textAfter(xml: []const Xml.Chunk, idx: usize) ?[]const u8 {
    if (idx + 1 >= xml.len) return null;
    return switch (xml[idx + 1]) {
        .text => |txt| txt,
        else => null,
    };
}

/// Parses the OPF into book-model data. `alloc` is the book arena — everything
/// returned lives for the book's lifetime.
fn getOpfData(alloc: std.mem.Allocator, xml: std.ArrayList(Xml.Chunk), opf_base_dir: []const u8) !OpfData {
    var title_val: ?[:0]const u8 = null;
    var author_val: ?[:0]const u8 = null;

    var manifest: std.StringHashMapUnmanaged(ManifestItem) = .empty;
    var spine: std.ArrayList([]const u8) = .empty;

    for (xml.items, 0..) |chunk, idx| {
        switch (chunk) {
            .open_tag, .self_closing_tag => |t| {
                if (eql(u8, t.name, "dc:title")) {
                    if (textAfter(xml.items, idx)) |s| title_val = try alloc.dupeSentinel(u8, s, 0);
                } else if (eql(u8, t.name, "dc:creator")) {
                    if (textAfter(xml.items, idx)) |s| author_val = try alloc.dupeSentinel(u8, s, 0);
                } else if (eql(u8, t.name, "item")) {
                    const id = t.getAttr("id") orelse continue;
                    const href = t.getAttr("href") orelse continue;
                    const resolved = try resolveHref(alloc, opf_base_dir, href);
                    try manifest.put(alloc, try alloc.dupe(u8, id), .{
                        .href = resolved,
                        .media_type = try alloc.dupe(u8, t.getAttr("media-type") orelse ""),
                    });
                } else if (eql(u8, t.name, "itemref")) {
                    const idref = t.getAttr("idref") orelse continue;
                    try spine.append(alloc, try alloc.dupe(u8, idref));
                }
            },
            else => {},
        }
    }

    return .{ .title = title_val, .author = author_val, .manifest = manifest, .spine = spine };
}

fn resolveHref(alloc: std.mem.Allocator, base: []const u8, href: []const u8) ![]const u8 {
    const abs = try std.fs.path.resolvePosix(alloc, &.{ "/", base, href });
    return abs[1..];
}

fn getRootfilePath(alloc: std.mem.Allocator, epub: *Epub) ![]const u8 {
    const xml = try epub.getEntryContent(alloc, container_xml_path);
    defer alloc.free(xml);

    var parsed = try Xml.parse(alloc, xml);
    defer Xml.deinitChunks(alloc, &parsed);

    for (parsed.items) |item| {
        switch (item) {
            .open_tag, .self_closing_tag => |t| {
                if (std.mem.eql(u8, "rootfile", t.name)) {
                    for (t.attributes.?.items) |attr| {
                        if (std.mem.eql(u8, attr.name, "full-path")) {
                            return try alloc.dupe(u8, attr.value);
                        }
                    }
                    break;
                }
            },
            else => {},
        }
    }
    return error.RootFilePathNotFound;
}

const testing = std.testing;

fn segRun(body: []const u8) Paginate.Segment {
    return .{ .run = .{ .body = body, .width = body.len } };
}

test "collectMatches: case-insensitive, span, multiple matches" {
    const gpa = testing.allocator;
    var hits: std.ArrayList(Hit) = .empty;
    defer hits.deinit(gpa);

    const text = "The whale and the WHALE and a Whale.";
    try collectMatches(gpa, &hits, "ch1", text, "whale");

    try testing.expectEqual(@as(usize, 3), hits.items.len);
    try testing.expectEqual(@as(usize, 4), hits.items[0].start); // "The whale"
    for (hits.items) |h| {
        try testing.expectEqualStrings("ch1", h.chapter);
        try testing.expectEqual(@as(usize, 5), h.end - h.start); // "whale".len
    }
}

test "collectMatches: non-overlapping" {
    const gpa = testing.allocator;
    var hits: std.ArrayList(Hit) = .empty;
    defer hits.deinit(gpa);

    try collectMatches(gpa, &hits, "ch1", "aaaa", "aa");
    try testing.expectEqual(@as(usize, 2), hits.items.len); // [0,2) and [2,4)
    try testing.expectEqual(@as(usize, 0), hits.items[0].start);
    try testing.expectEqual(@as(usize, 2), hits.items[1].start);
}

test "collectMatches: no match" {
    const gpa = testing.allocator;
    var hits: std.ArrayList(Hit) = .empty;
    defer hits.deinit(gpa);

    try collectMatches(gpa, &hits, "ch1", "nothing relevant here", "whale");
    try testing.expectEqual(@as(usize, 0), hits.items.len);
}

test "snippet: clamps at text bounds" {
    try testing.expectEqualStrings("abcdefghij", snippet("abcdefghij", 2, 4));
}

test "buildChapterText: joins runs, blank-lines paragraphs, trims edges" {
    const gpa = testing.allocator;
    var segs: std.ArrayList(Paginate.Segment) = .empty;
    defer segs.deinit(gpa);

    try segs.append(gpa, .paragraph_break); // leading: dropped
    try segs.append(gpa, segRun("Call"));
    try segs.append(gpa, segRun("me"));
    try segs.append(gpa, .paragraph_break);
    try segs.append(gpa, .paragraph_break); // consecutive: collapsed
    try segs.append(gpa, segRun("Ishmael."));
    try segs.append(gpa, .paragraph_break); // trailing: dropped

    const text = try buildChapterText(gpa, segs);
    defer gpa.free(text);
    try testing.expectEqualStrings("Call me\n\nIshmael.", text);
}
