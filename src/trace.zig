//! Lightweight span tracing for performance measurement.
//!
//! Process-global by design: instrumentation is cross-cutting, and threading a
//! handle through `Book`'s API would change signatures the C ABI mirrors. The
//! future os_signpost mapping (macOS phase) is process-global too, so `begin`/
//! `end` stay the single hook point.
//!
//! Disabled cost is one branch per event — no clock syscall. If that ever shows
//! in a profile, the escape hatch is wrapping the bodies in a comptime build
//! option; not worth the build-matrix until then.
//!
//! Usage: `const t = trace.begin(.chapter_pack); defer trace.end(t);`

const std = @import("std");

pub const Span = enum {
    // cold open (per-chapter spans aggregate across the spine)
    epub_open, // file open + zip central-directory index
    opf_parse, // container.xml + OPF fetch/parse/model
    chapter_extract, // zip read + inflate
    chapter_xml, // Xml.parse
    chapter_segment, // Paginate.segment
    chapter_text, // buildChapterText
    chapter_pack, // Paginate.pack
    book_init, // whole Book.init
    first_frame, // process entry → first frame flushed (time to first page)
    // interaction latency
    render_page,
    set_viewport, // resize repack
    search,
    page_turn, // key handled → frame flushed
    chapter_jump,
    resize, // change detected → frame flushed
};

pub const Stat = struct {
    count: u64 = 0,
    total_ns: u64 = 0,
    min_ns: u64 = std.math.maxInt(u64),
    max_ns: u64 = 0,

    pub fn add(s: *Stat, ns: u64) void {
        s.count += 1;
        s.total_ns += ns;
        s.min_ns = @min(s.min_ns, ns);
        s.max_ns = @max(s.max_ns, ns);
    }
};

pub const Token = struct { span: Span, start: std.Io.Timestamp };

var enabled: bool = false;
var trace_io: std.Io = undefined; // only read when enabled
var stats: std.EnumArray(Span, Stat) = .initFill(.{});

pub fn init(io: std.Io, enable: bool) void {
    trace_io = io;
    enabled = enable;
}

pub fn begin(span: Span) Token {
    if (!enabled) return .{ .span = span, .start = .zero };
    return .{ .span = span, .start = std.Io.Clock.now(.awake, trace_io) };
}

pub fn end(token: Token) void {
    if (!enabled) return;
    const now = std.Io.Clock.now(.awake, trace_io);
    const ns = token.start.durationTo(now).toNanoseconds();
    stats.getPtr(token.span).add(@intCast(@max(ns, 0)));
}

/// Table of all spans with at least one hit: name, count, total, min, mean, max.
pub fn report(w: *std.Io.Writer) std.Io.Writer.Error!void {
    if (!enabled) return;
    try w.print("{s:<16} {s:>6} {s:>10} {s:>10} {s:>10} {s:>10}\n", .{
        "span", "count", "total", "min", "mean", "max",
    });
    for (std.enums.values(Span)) |span| {
        const s = stats.get(span);
        if (s.count == 0) continue;
        var bufs: [4][32]u8 = undefined;
        try w.print("{s:<16} {d:>6} {s:>10} {s:>10} {s:>10} {s:>10}\n", .{
            @tagName(span),
            s.count,
            fmtDur(&bufs[0], s.total_ns),
            fmtDur(&bufs[1], s.min_ns),
            fmtDur(&bufs[2], s.total_ns / s.count),
            fmtDur(&bufs[3], s.max_ns),
        });
    }
}

// Duration.format has no width support, so render to a scratch buf and pad as {s}.
fn fmtDur(buf: []u8, ns: u64) []const u8 {
    const d: std.Io.Duration = .fromNanoseconds(@intCast(ns));
    return std.fmt.bufPrint(buf, "{f}", .{d}) catch "?";
}

const testing = std.testing;

test "Stat.add aggregates count/total/min/max" {
    var s: Stat = .{};
    s.add(300);
    s.add(100);
    s.add(200);
    try testing.expectEqual(@as(u64, 3), s.count);
    try testing.expectEqual(@as(u64, 600), s.total_ns);
    try testing.expectEqual(@as(u64, 100), s.min_ns);
    try testing.expectEqual(@as(u64, 300), s.max_ns);
}

test "disabled begin/end is a no-op and records nothing" {
    enabled = false;
    const before = stats.get(.render_page).count;
    const t = begin(.render_page);
    try testing.expectEqual(std.Io.Timestamp.zero, t.start);
    end(t);
    try testing.expectEqual(before, stats.get(.render_page).count);
}
