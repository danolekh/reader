//! Drift guard: `include/reader.h` must stay in sync with the `export fn`s in
//! `c_api.zig`. This module is built with the translated header imported AND
//! `libreader.a` linked in (see build.zig). Referencing each header-declared
//! symbol forces the linker to resolve it against the lib, so a header entry
//! with no matching export — or a renamed export — fails `zig build test`.
//!
//! (Scope: catches missing/renamed symbols. C linkage is by name only, so a
//! changed parameter type won't trip this — the header stays hand-maintained.)

const std = @import("std");
const h = @import("reader_h"); // translate-c of include/reader.h

test "every reader.h symbol resolves against libreader" {
    std.mem.doNotOptimizeAway(&h.reader_open);
    std.mem.doNotOptimizeAway(&h.reader_close);
    std.mem.doNotOptimizeAway(&h.reader_title);
    std.mem.doNotOptimizeAway(&h.reader_author);
    std.mem.doNotOptimizeAway(&h.reader_chapter_name);
    std.mem.doNotOptimizeAway(&h.reader_chapter_count);
    std.mem.doNotOptimizeAway(&h.reader_page_count);
    std.mem.doNotOptimizeAway(&h.reader_render_page);
    std.mem.doNotOptimizeAway(&h.reader_free_string);
    std.mem.doNotOptimizeAway(&h.reader_set_viewport);
    std.mem.doNotOptimizeAway(&h.reader_timing_report);
}
