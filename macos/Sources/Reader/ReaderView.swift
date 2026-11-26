import SwiftUI
import AppKit

/// The reading surface: sizes a monospaced character grid to the window, drives
/// the engine's viewport, and renders the page text the engine wrapped. This is
/// the same cols×rows model as the terminal reader — no Metal, no custom layout.
struct ReaderView: View {
    @ObservedObject var controller: BookController

    // Menlo metrics, measured once. The engine wraps to `cols`, so the same
    // monospaced font at the same size lays each page out to fit exactly.
    private static let font = NSFont(name: "Menlo", size: 13) ?? .monospacedSystemFont(ofSize: 13, weight: .regular)
    private static let charWidth: CGFloat = ("M" as NSString)
        .size(withAttributes: [.font: font]).width
    private static let lineHeight: CGFloat = NSLayoutManager().defaultLineHeight(for: font)

    @FocusState private var focused: Bool

    var body: some View {
        GeometryReader { geo in
            VStack(alignment: .leading, spacing: 0) {
                Text(controller.isOpen ? controller.pageText : "No book open — press ⌘O to open an EPUB.")
                    .font(Font(Self.font))
                    .foregroundColor(.primary)
                    .lineSpacing(0)
                    .padding(8)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

                Text(controller.statusLine)
                    .font(Font(Self.font))
                    .foregroundStyle(.background)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(.primary)
            }
            .onAppear { focused = true; syncViewport(geo.size) }
            .onChange(of: geo.size) { _, newSize in syncViewport(newSize) }
        }
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .onKeyPress { press in handleKey(press) }
        .background(Color(nsColor: .textBackgroundColor))
    }

    private func syncViewport(_ size: CGSize) {
        // Reserve one row for the status line; leave a little slack for padding.
        let cols = max(Int((size.width - 16) / Self.charWidth), 1)
        let rows = max(Int((size.height - 16) / Self.lineHeight) - 1, 1)
        controller.setViewport(cols: cols, rows: rows)
    }

    private func handleKey(_ press: KeyPress) -> KeyPress.Result {
        let key: NavKey?
        switch press.key {
        case .rightArrow, .downArrow, .space: key = .nextPage
        case .leftArrow, .upArrow: key = .prevPage
        default:
            switch press.characters {
            case "j", " ": key = .nextPage
            case "k", "b": key = .prevPage
            case "]": key = .nextChapter
            case "[": key = .prevChapter
            case "g": key = .first
            case "G": key = .last
            default: key = nil
            }
        }
        guard let key else { return .ignored }
        controller.handle(key)
        return .handled
    }
}
