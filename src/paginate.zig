const std = @import("std");
const Xml = @import("xml.zig");

const eql = std.mem.eql;

pub const Run = struct {
    body: []const u8, // view into chapter text, no surrounding whitespace
    width: usize, // column count; includes the hyphen column for a hyphenated continuation
};

pub const Segment = union(enum) {
    run: Run,
    paragraph_break,
};

pub const Line = union(enum) {
    text: Text,
    blank,

    pub const Text = struct {
        runs: std.ArrayList(Run),
        hyphenated: bool = false, // line ends with a continuation hyphen
    };
};

pub const Page = struct { lines: []const Line };

pub const Viewport = struct {
    cols: usize,
    rows: usize,
};

const HTMLElementType = enum { inline_, block_ };
// anything not here defaults to inline
const tag_to_element_type = std.StaticStringMap(HTMLElementType).initComptime(.{
    .{ "p", .block_ },       .{ "div", .block_ },
    .{ "h1", .block_ },      .{ "h2", .block_ },
    .{ "h3", .block_ },      .{ "h4", .block_ },
    .{ "h5", .block_ },      .{ "h6", .block_ },
    .{ "ul", .block_ },      .{ "ol", .block_ },
    .{ "li", .block_ },      .{ "blockquote", .block_ },
    .{ "pre", .block_ },     .{ "hr", .block_ },
    .{ "section", .block_ }, .{ "article", .block_ },
    .{ "header", .block_ },  .{ "footer", .block_ },
    .{ "aside", .block_ },   .{ "nav", .block_ },
    .{ "figure", .block_ },  .{ "figcaption", .block_ },
    .{ "table", .block_ },   .{ "tr", .block_ },
    .{ "dl", .block_ },      .{ "dt", .block_ },
    .{ "dd", .block_ },      .{ "main", .block_ },
    .{ "address", .block_ },
});

pub fn calculateWordWidth(word: []const u8) usize {
    // assume it's ascii for now, later: count codepoints
    return word.len;
}

pub fn segment(alloc: std.mem.Allocator, chunks: std.ArrayList(Xml.Chunk)) !std.ArrayList(Segment) {
    var segments: std.ArrayList(Segment) = .empty;
    errdefer segments.deinit(alloc);

    var idx: usize = 0;
    while (idx < chunks.items.len) : (idx += 1) {
        switch (chunks.items[idx]) {
            .open_tag => |tag| {
                if (eql(u8, tag.name, "head")) {
                    var depth: usize = 1;
                    while (depth > 0) {
                        idx += 1;
                        if (idx >= chunks.items.len) break;
                        switch (chunks.items[idx]) {
                            .open_tag => depth += 1,
                            .close_tag => depth -= 1,
                            else => {},
                        }
                    }
                    // idx now sits on </head>; the outer (idx += 1) steps past it
                    continue;
                }
                const kind = tag_to_element_type.get(tag.name) orelse .inline_;
                if (kind == .block_) try segments.append(alloc, .paragraph_break);
            },
            .close_tag => |tag| {
                const kind = tag_to_element_type.get(tag) orelse .inline_;
                if (kind == .block_) try segments.append(alloc, .paragraph_break);
            },
            .self_closing_tag => |tag| {
                // simplification - <br/> is really a line break than a paragraph break
                if (eql(u8, tag.name, "br")) try segments.append(alloc, .paragraph_break);
            },
            .text => |txt| {
                var it = std.mem.tokenizeAny(u8, txt, " \t\n\r");
                while (it.next()) |w| {
                    try segments.append(alloc, .{ .run = .{ .body = w, .width = calculateWordWidth(w) } });
                }
            },
            else => {},
        }
    }

    return segments;
}

/// Break a run wider than `cols` into pieces each <= `cols` columns. Every piece
/// except the last is a continuation that carries a hyphen (which costs one
/// column), so a continued piece holds `cols - 1` characters plus the '-'. Whether
/// a piece is hyphenated is the caller's concern (it's a Line property) — here we
/// just account for the hyphen's column in `width`.
fn splitWord(alloc: std.mem.Allocator, run: Run, cols: usize) !std.ArrayList(Run) {
    var out: std.ArrayList(Run) = .empty;
    errdefer out.deinit(alloc);

    // ASCII: width == byte length, so we cut on byte boundaries.
    // TODO(utf8): byte-chunking can split a multi-byte codepoint mid-sequence;
    // the UTF-8 version must walk codepoints, accumulate width, and cut on a
    // codepoint boundary.
    var i: usize = 0;
    while (i < run.body.len) {
        const remaining = run.body.len - i;
        if (remaining <= cols) {
            // last piece — fits without a continuation hyphen
            const chunk = run.body[i..];
            try out.append(alloc, .{ .body = chunk, .width = chunk.len });
            break;
        }
        // continued piece — reserve a column for '-' (when cols has room for it;
        // cols == 1 can't fit char + hyphen, so fall back to plain 1-char pieces)
        const hyph = cols >= 2;
        const take = if (hyph) cols - 1 else cols;
        const chunk = run.body[i .. i + take];
        try out.append(alloc, .{
            .body = chunk,
            .width = chunk.len + @intFromBool(hyph), // include the hyphen column
        });
        i += take;
    }
    return out;
}

/// Frees each line's owned run-list (no-op for blank lines).
fn deinitLineRuns(alloc: std.mem.Allocator, lines: []const Line) void {
    for (lines) |line| switch (line) {
        .text => |t| {
            var runs = t.runs;
            runs.deinit(alloc);
        },
        .blank => {},
    };
}

/// Frees a `pack` result: every page's lines, each line's run-list, and the
/// outer list. The `Run.body` slices are views into the chapter text and are
/// NOT freed here. Mirrors `Xml.deinitChunks`.
pub fn freePages(alloc: std.mem.Allocator, pages: *std.ArrayList(Page)) void {
    for (pages.items) |page| {
        deinitLineRuns(alloc, page.lines);
        alloc.free(page.lines);
    }
    pages.deinit(alloc);
}

const Packer = struct {
    alloc: std.mem.Allocator,
    viewport: Viewport,
    pages: std.ArrayList(Page) = .empty,
    current_page: std.ArrayList(Line) = .empty,
    current_line: std.ArrayList(Run) = .empty,
    taken_width: usize = 0,
    // Set when the current line ends with a continuation hyphen (a hyphenated
    // split piece fills the line, so it's always the last run on it).
    current_line_hyphenated: bool = false,
    // A paragraph gap is recorded as "pending" and only materialized when the
    // next run arrives — so leading/trailing/consecutive breaks add no blank.
    pending_break: bool = false,

    /// Cleanup for the error path (partially-built state).
    fn deinit(self: *Packer) void {
        self.current_line.deinit(self.alloc);
        deinitLineRuns(self.alloc, self.current_page.items);
        self.current_page.deinit(self.alloc);
        freePages(self.alloc, &self.pages);
    }

    /// Record that a paragraph gap should follow (materialized lazily).
    fn paragraphBreak(self: *Packer) !void {
        try self.flushLine();
        self.pending_break = true;
    }

    /// Place a run that is known to fit in `cols` on its own: append it to the
    /// current line if it fits, otherwise wrap to a fresh line. `continued` is true
    /// when this run is a hyphenated split piece (it terminates its line with '-').
    fn placeRun(self: *Packer, run: Run, continued: bool) !void {
        // A pending paragraph break becomes a blank line now that real content
        // follows — but never at the top of a page.
        if (self.pending_break) {
            self.pending_break = false;
            if (self.current_page.items.len > 0) {
                try self.current_page.append(self.alloc, .blank);
                if (self.current_page.items.len >= self.viewport.rows) try self.flushPage();
            }
        }

        const gap: usize = if (self.current_line.items.len > 0) 1 else 0;
        if (self.taken_width + gap + run.width <= self.viewport.cols) {
            try self.current_line.append(self.alloc, run);
            self.taken_width += gap + run.width;
        } else {
            try self.flushLine();
            try self.current_line.append(self.alloc, run);
            self.taken_width = run.width;
        }
        self.current_line_hyphenated = continued;
    }

    /// Commit the current line of runs to the page (no-op if empty).
    fn flushLine(self: *Packer) !void {
        if (self.current_line.items.len == 0) return;
        try self.current_page.append(self.alloc, .{ .text = .{
            .runs = self.current_line,
            .hyphenated = self.current_line_hyphenated,
        } });
        self.current_line = .empty;
        self.current_line_hyphenated = false;
        self.taken_width = 0;
        if (self.current_page.items.len >= self.viewport.rows) try self.flushPage();
    }

    /// Commit the current page (no-op if empty).
    fn flushPage(self: *Packer) !void {
        if (self.current_page.items.len == 0) return;
        try self.pages.append(self.alloc, .{ .lines = try self.current_page.toOwnedSlice(self.alloc) });
        self.current_page = .empty;
    }
};

pub fn pack(alloc: std.mem.Allocator, segments: std.ArrayList(Segment), viewport: Viewport) !std.ArrayList(Page) {
    var p: Packer = .{ .alloc = alloc, .viewport = viewport };
    errdefer p.deinit();

    for (segments.items) |seg| {
        switch (seg) {
            .run => |run| {
                if (run.width <= viewport.cols) {
                    try p.placeRun(run, false);
                } else {
                    // Over-long run: split into <=cols pieces and route each through
                    // placeRun. Every piece but the last is a hyphenated continuation
                    // (when cols has room for the hyphen), which ends its line with '-'.
                    var splits = try splitWord(alloc, run, viewport.cols);
                    defer splits.deinit(alloc); // pieces are copied into line lists
                    for (splits.items, 0..) |piece, i| {
                        const continued = (i + 1 < splits.items.len) and (viewport.cols >= 2);
                        try p.placeRun(piece, continued);
                    }
                }
            },
            .paragraph_break => try p.paragraphBreak(),
        }
    }

    // Flush whatever is left.
    try p.flushLine();
    try p.flushPage();

    return p.pages;
}

fn segRun(body: []const u8) Segment {
    return .{ .run = .{ .body = body, .width = body.len } };
}

/// Rendered width of a line: run widths + one column per inter-run gap. (A
/// hyphenated continuation's hyphen is already inside its run width.)
fn lineWidth(line: Line) usize {
    return switch (line) {
        .blank => 0,
        .text => |t| blk: {
            var total: usize = 0;
            for (t.runs.items, 0..) |run, i| {
                if (i > 0) total += 1; // space between runs
                total += run.width;
            }
            break :blk total;
        },
    };
}

fn countLines(pages: std.ArrayList(Page)) usize {
    var n: usize = 0;
    for (pages.items) |page| n += page.lines.len;
    return n;
}

const testing = std.testing;

test "pack: wraps at cols and no line exceeds cols" {
    const alloc = testing.allocator;
    var segs: std.ArrayList(Segment) = .empty;
    defer segs.deinit(alloc);
    inline for (.{ "aaa", "bbb", "ccc", "ddd" }) |b| try segs.append(alloc, segRun(b));

    var pages = try pack(alloc, segs, .{ .cols = 7, .rows = 100 });
    defer freePages(alloc, &pages);

    try testing.expectEqual(@as(usize, 1), pages.items.len);
    const lines = pages.items[0].lines;
    try testing.expectEqual(@as(usize, 2), lines.len); // "aaa bbb" / "ccc ddd"
    for (lines) |line| try testing.expect(lineWidth(line) <= 7);
}

test "pack: over-long word is hard-split with continuation hyphens" {
    const alloc = testing.allocator;
    var segs: std.ArrayList(Segment) = .empty;
    defer segs.deinit(alloc);
    try segs.append(alloc, segRun("abcdefghijklmn")); // 14 chars

    var pages = try pack(alloc, segs, .{ .cols = 5, .rows = 100 });
    defer freePages(alloc, &pages);

    const lines = pages.items[0].lines;
    // cols=5 → "abcd-" "efgh-" "ijkl-" "mn"  (4 chars + hyphen, last has no hyphen)
    try testing.expectEqual(@as(usize, 4), lines.len);
    for (lines) |line| try testing.expect(lineWidth(line) <= 5);
    // every line but the last ends with a continuation hyphen (now a Line property)
    try testing.expect(lines[0].text.hyphenated);
    try testing.expect(lines[1].text.hyphenated);
    try testing.expect(lines[2].text.hyphenated);
    try testing.expect(!lines[3].text.hyphenated);
    try testing.expectEqualStrings("abcd", lines[0].text.runs.items[0].body);
    try testing.expectEqualStrings("mn", lines[3].text.runs.items[0].body);
}

test "pack: paragraph break -> one blank line, collapsed, edges trimmed" {
    const alloc = testing.allocator;
    var segs: std.ArrayList(Segment) = .empty;
    defer segs.deinit(alloc);
    try segs.append(alloc, .paragraph_break); // leading: dropped
    try segs.append(alloc, segRun("hello"));
    try segs.append(alloc, .paragraph_break);
    try segs.append(alloc, .paragraph_break); // consecutive: collapsed
    try segs.append(alloc, segRun("world"));
    try segs.append(alloc, .paragraph_break); // trailing: dropped

    var pages = try pack(alloc, segs, .{ .cols = 20, .rows = 100 });
    defer freePages(alloc, &pages);

    const lines = pages.items[0].lines;
    try testing.expectEqual(@as(usize, 3), lines.len); // hello / <blank> / world
    try testing.expect(lines[0] == .text);
    try testing.expect(lines[1] == .blank);
    try testing.expect(lines[2] == .text);
}

test "pack: fills rows then starts a new page" {
    const alloc = testing.allocator;
    var segs: std.ArrayList(Segment) = .empty;
    defer segs.deinit(alloc);
    // each word's width == cols, so each occupies its own line
    inline for (.{ "aa", "bb", "cc", "dd", "ee" }) |b| try segs.append(alloc, segRun(b));

    var pages = try pack(alloc, segs, .{ .cols = 2, .rows = 2 });
    defer freePages(alloc, &pages);

    try testing.expectEqual(@as(usize, 3), pages.items.len); // (aa,bb)(cc,dd)(ee)
    try testing.expectEqual(@as(usize, 2), pages.items[0].lines.len);
    try testing.expectEqual(@as(usize, 2), pages.items[1].lines.len);
    try testing.expectEqual(@as(usize, 1), pages.items[2].lines.len);
    for (pages.items) |page| try testing.expect(page.lines.len <= 2);
}

test "pack: deterministic for the same input" {
    const alloc = testing.allocator;
    var segs: std.ArrayList(Segment) = .empty;
    defer segs.deinit(alloc);
    inline for (.{ "alpha", "beta", "gamma", "delta", "epsilon" }) |b| try segs.append(alloc, segRun(b));

    var a = try pack(alloc, segs, .{ .cols = 12, .rows = 3 });
    defer freePages(alloc, &a);
    var b = try pack(alloc, segs, .{ .cols = 12, .rows = 3 });
    defer freePages(alloc, &b);

    try testing.expectEqual(a.items.len, b.items.len);
    for (a.items, b.items) |pa, pb| {
        try testing.expectEqual(pa.lines.len, pb.lines.len);
        for (pa.lines, pb.lines) |la, lb| {
            try testing.expect(std.meta.activeTag(la) == std.meta.activeTag(lb));
            if (la == .text) {
                try testing.expectEqual(la.text.runs.items.len, lb.text.runs.items.len);
                for (la.text.runs.items, lb.text.runs.items) |ra, rb|
                    try testing.expectEqualStrings(ra.body, rb.body);
            }
        }
    }
}

test "pack: reflow at a narrower viewport yields more lines" {
    const alloc = testing.allocator;
    var segs: std.ArrayList(Segment) = .empty;
    defer segs.deinit(alloc);
    inline for (.{ "aaa", "bbb", "ccc", "ddd", "eee" }) |b| try segs.append(alloc, segRun(b));

    var wide = try pack(alloc, segs, .{ .cols = 20, .rows = 100 });
    const wide_lines = countLines(wide);
    freePages(alloc, &wide); // free before re-packing — must not leak

    var narrow = try pack(alloc, segs, .{ .cols = 7, .rows = 100 });
    defer freePages(alloc, &narrow);
    const narrow_lines = countLines(narrow);

    try testing.expect(narrow_lines > wide_lines);
}
