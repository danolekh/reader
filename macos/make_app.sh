#!/bin/bash
# Build the Reader macOS app end-to-end and assemble a launchable .app bundle.
#   ./macos/make_app.sh          build + assemble
#   ./macos/make_app.sh open     also `open Reader.app`
#
# No Xcode required — pure zig + SwiftPM. `zig build macos` stages an aligned,
# ReleaseFast libreader.a + headers into macos/CReader/; swift build links it.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MACOS_DIR="$REPO_ROOT/macos"
APP="$MACOS_DIR/Reader.app"

echo "==> staging C interface (zig build macos)"
( cd "$REPO_ROOT" && zig build macos )

echo "==> building Swift app (release)"
( cd "$MACOS_DIR" && swift build -c release )

BIN="$MACOS_DIR/.build/release/Reader"

echo "==> assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp "$BIN" "$APP/Contents/MacOS/Reader"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>            <string>Reader</string>
    <key>CFBundleDisplayName</key>     <string>Reader</string>
    <key>CFBundleIdentifier</key>      <string>com.reader.app</string>
    <key>CFBundleVersion</key>         <string>1</string>
    <key>CFBundleShortVersionString</key><string>0.1</string>
    <key>CFBundleExecutable</key>      <string>Reader</string>
    <key>CFBundlePackageType</key>     <string>APPL</string>
    <key>NSPrincipalClass</key>        <string>NSApplication</string>
    <key>NSHighResolutionCapable</key> <true/>
    <key>LSMinimumSystemVersion</key>  <string>14.0</string>
</dict>
</plist>
PLIST

echo "==> done: $APP"
if [ "${1:-}" = "open" ]; then
    # Pass a sample book if present, else the app prompts with ⌘O on launch.
    SAMPLE="$REPO_ROOT/books/moby-dick.epub"
    if [ -f "$SAMPLE" ]; then
        open "$APP" --args "$SAMPLE"
    else
        open "$APP"
    fi
fi
