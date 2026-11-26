import CReader
import Foundation

// Headless proof that the C boundary works from Swift: open a book, read the
// borrowed title/author, render an owned page and free it, fetch the optional
// timing report. Mirrors smoke.c on the Swift side. No AppKit, no window.

let args = CommandLine.arguments
guard args.count >= 2 else {
    FileHandle.standardError.write(Data("usage: reader-smoke <book.epub>\n".utf8))
    exit(1)
}

guard let book = args[1].withCString({ reader_open($0, 80, 24) }) else {
    print("open failed")
    exit(1)
}
defer { reader_close(book) }

// Borrowed strings (views into the book) — copy, don't free.
if let t = reader_title(book) { print("title:", String(cString: t)) }
if let a = reader_author(book) { print("author:", String(cString: a)) }

let chapters = reader_chapter_count(book)
print("chapters:", chapters)

// Find the first non-empty chapter, then render + free its first page (owned).
var firstNonEmpty = 0
while firstNonEmpty < chapters, reader_page_count(book, firstNonEmpty) == 0 {
    firstNonEmpty += 1
}
if firstNonEmpty < chapters, let page = reader_render_page(book, firstNonEmpty, 0) {
    let text = String(cString: page)
    reader_free_string(page)
    let firstLine = text.split(separator: "\n", maxSplits: 1).first ?? ""
    print("chapter \(firstNonEmpty) page 0 first line:", firstLine)
}

// Optional timing report (non-nil only when READER_TIMING was set).
if let report = reader_timing_report(book) {
    print("--- timing ---")
    print(String(cString: report))
    reader_free_string(report)
}

print("ok")
