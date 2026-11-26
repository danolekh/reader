// swift-tools-version:5.9
import PackageDescription

// The `CReader` module wraps the Zig-built C ABI. `zig build macos` stages
// libreader.a + reader.h + module.modulemap into macos/CReader/ before `swift build`.
let package = Package(
    name: "Reader",
    platforms: [.macOS(.v14)], // SwiftUI .onKeyPress
    targets: [
        // systemLibrary provides the C module map; the static archive is pulled
        // in by the executable's linker flags below (co-located in CReader/).
        .systemLibrary(name: "CReader", path: "CReader"),
        .executableTarget(
            name: "Reader",
            dependencies: ["CReader"],
            linkerSettings: [
                .unsafeFlags(["-L", "CReader", "-lreader"]),
            ]
        ),
        // Headless boundary check: no window, exercises open→render→free→close.
        //   swift run reader-smoke ../books/moby-dick.epub
        .executableTarget(
            name: "reader-smoke",
            dependencies: ["CReader"],
            linkerSettings: [
                .unsafeFlags(["-L", "CReader", "-lreader"]),
            ]
        ),
    ]
)
