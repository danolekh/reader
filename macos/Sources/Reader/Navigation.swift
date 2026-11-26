import Foundation

/// Position in the book. Mirrors `Pos` in src/app.zig.
struct Pos: Equatable {
    var chapter: Int
    var page: Int
}

enum NavKey {
    case nextPage, prevPage, nextChapter, prevChapter, first, last
}

/// Pure navigation over per-chapter page counts — a Swift port of the
/// unit-tested `navigate` in src/app.zig. Zero-page chapters (cover pages that
/// segment to nothing) are skipped; the position stays put at the book's ends.
enum Navigation {
    static func navigate(_ pos: Pos, _ key: NavKey, _ counts: [Int]) -> Pos {
        switch key {
        case .nextPage:
            if pos.page + 1 < counts[pos.chapter] { return Pos(chapter: pos.chapter, page: pos.page + 1) }
            if let c = nextNonEmpty(counts, from: pos.chapter + 1) { return Pos(chapter: c, page: 0) }
            return pos
        case .prevPage:
            if pos.page > 0 { return Pos(chapter: pos.chapter, page: pos.page - 1) }
            if let c = prevNonEmpty(counts, before: pos.chapter) { return Pos(chapter: c, page: counts[c] - 1) }
            return pos
        case .nextChapter:
            if let c = nextNonEmpty(counts, from: pos.chapter + 1) { return Pos(chapter: c, page: 0) }
            return pos
        case .prevChapter:
            if let c = prevNonEmpty(counts, before: pos.chapter) { return Pos(chapter: c, page: 0) }
            return pos
        case .first:
            return Pos(chapter: nextNonEmpty(counts, from: 0) ?? 0, page: 0)
        case .last:
            guard let c = prevNonEmpty(counts, before: counts.count) else { return Pos(chapter: 0, page: 0) }
            return Pos(chapter: c, page: counts[c] - 1)
        }
    }

    /// First chapter at index ≥ `from` with at least one page.
    static func nextNonEmpty(_ counts: [Int], from: Int) -> Int? {
        var i = max(from, 0)
        while i < counts.count { if counts[i] > 0 { return i }; i += 1 }
        return nil
    }

    /// Last chapter at index < `before` with at least one page.
    static func prevNonEmpty(_ counts: [Int], before: Int) -> Int? {
        var i = min(before, counts.count)
        while i > 0 { i -= 1; if counts[i] > 0 { return i } }
        return nil
    }
}
