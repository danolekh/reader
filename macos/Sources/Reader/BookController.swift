import Foundation
import CReader
import os

/// Owns the opaque `reader_book` handle and the reading state. Mirrors the
/// handle-wrapper pattern from Ghostty's `Ghostty.Surface` (open → hold pointer
/// → free in deinit). All the pagination work happens in the Zig engine across
/// the C boundary; this class just drives it and holds SwiftUI-observable state.
@MainActor
final class BookController: ObservableObject {
    private var handle: OpaquePointer?
    private var counts: [Int] = []
    private var viewport: (cols: Int, rows: Int) = (0, 0)

    @Published private(set) var pos = Pos(chapter: 0, page: 0)
    @Published private(set) var pageText: String = ""
    @Published private(set) var title: String = ""
    @Published private(set) var isOpen = false

    private let log = Logger(subsystem: "com.reader", category: "perf")

    deinit {
        if let handle { reader_close(handle) }
    }

    /// Opens a book at an initial grid size. Replaces any currently open book.
    func open(path: String, cols: Int, rows: Int) {
        close()
        guard let h = path.withCString({ reader_open($0, UInt32(cols), UInt32(rows)) }) else {
            title = "Failed to open \(path)"
            return
        }
        handle = h
        viewport = (cols, rows)
        title = borrowedString(reader_title(h))
        reloadCounts()
        pos = Pos(chapter: Navigation.nextNonEmpty(counts, from: 0) ?? 0, page: 0)
        isOpen = true
        logTimingReport()
        render()
    }

    func close() {
        if let handle { reader_close(handle); self.handle = nil }
        isOpen = false
        counts = []
        pageText = ""
    }

    /// Re-paginate for a new grid size (window resize), then clamp + redraw.
    func setViewport(cols: Int, rows: Int) {
        guard let handle, cols > 0, rows > 0 else { return }
        if (cols, rows) == viewport { return }
        viewport = (cols, rows)
        reader_set_viewport(handle, UInt32(cols), UInt32(rows))
        reloadCounts()
        pos.chapter = min(pos.chapter, max(counts.count - 1, 0))
        if !counts.isEmpty { pos.page = min(pos.page, max(counts[pos.chapter] - 1, 0)) }
        render()
    }

    /// Navigate and redraw only if the position actually changed. Page-turn /
    /// chapter-jump latency is timed here (the engine work + text hand-off).
    func handle(_ key: NavKey) {
        guard isOpen, !counts.isEmpty else { return }
        let next = Navigation.navigate(pos, key, counts)
        guard next != pos else { return }
        let jumped = next.chapter != pos.chapter
        let start = ContinuousClock.now
        pos = next
        render()
        let elapsed = ContinuousClock.now - start
        log.info("\(jumped ? "chapter_jump" : "page_turn", privacy: .public): \(elapsed.formatted(), privacy: .public)")
    }

    var statusLine: String {
        guard isOpen, !counts.isEmpty else { return title }
        let n = counts.isEmpty ? 0 : counts[pos.chapter]
        return "\(title) · chapter \(pos.chapter + 1)/\(counts.count) · page \(pos.page + 1)/\(n)"
    }

    // ── internals ────────────────────────────────────────────────────────────

    private func reloadCounts() {
        guard let handle else { counts = []; return }
        let n = reader_chapter_count(handle)
        counts = (0..<n).map { Int(reader_page_count(handle, $0)) }
    }

    private func render() {
        guard let handle, !counts.isEmpty else { pageText = ""; return }
        // Empty chapter → blank page (renderPage would return null).
        pageText = ownedString(reader_render_page(handle, pos.chapter, pos.page))
    }

    private func logTimingReport() {
        guard let handle, let ptr = reader_timing_report(handle) else { return }
        defer { reader_free_string(ptr) }
        log.info("cold-open timing:\n\(String(cString: ptr), privacy: .public)")
    }

    /// Owned string: the lib allocated the buffer and it must be freed with
    /// `reader_free_string` (the AllocatedString dance from Ghostty's
    /// GhosttyPackage.swift). The function-scoped `defer` runs *after* the return
    /// expression copies the bytes into a Swift String — never a use-after-free.
    private func ownedString(_ ptr: UnsafeMutablePointer<CChar>?) -> String {
        guard let ptr else { return "" }
        defer { reader_free_string(ptr) }
        return String(cString: ptr)
    }

    /// Borrowed string: a view into the book (e.g. reader_title), valid while the
    /// book lives. Copy, don't free.
    private func borrowedString(_ ptr: UnsafePointer<CChar>?) -> String {
        guard let ptr else { return "" }
        return String(cString: ptr)
    }
}
