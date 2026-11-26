import SwiftUI
import AppKit
import UniformTypeIdentifiers

@main
struct ReaderApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var controller = BookController()

    var body: some Scene {
        WindowGroup {
            ReaderView(controller: controller)
                .frame(minWidth: 400, minHeight: 300)
                .onAppear {
                    // Launch-arg path for quick CLI iteration:
                    //   swift run Reader books/moby-dick.epub
                    // Otherwise (double-click / `open` with no args) prompt for a file.
                    if let path = launchPath() {
                        controller.open(path: path, cols: 80, rows: 24)
                    } else {
                        DispatchQueue.main.async { openBook() }
                    }
                }
        }
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Open…") { openBook() }
                    .keyboardShortcut("o", modifiers: .command)
            }
        }
    }

    private func launchPath() -> String? {
        let args = CommandLine.arguments.dropFirst()
        return args.first { !$0.hasPrefix("-") }
    }

    private func openBook() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "epub") ?? .data]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url {
            controller.open(path: url.path, cols: 80, rows: 24)
        }
    }
}

/// Makes a plain SwiftPM executable behave as a real, focusable GUI app even
/// before it's wrapped in an .app bundle.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}
