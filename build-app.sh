#!/bin/zsh
# Builds DiffBar.app into ./build. Move it to /Applications to keep it.
set -euo pipefail
cd "${0:A:h}"

swift build -c release
app=build/DiffBar.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS"
cp .build/release/DiffBar "$app/Contents/MacOS/DiffBar"
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key><string>DiffBar</string>
    <key>CFBundleIdentifier</key><string>local.diffbar</string>
    <key>CFBundleName</key><string>DiffBar</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.0</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSMinimumSystemVersion</key><string>15.0</string>
    <key>LSUIElement</key><true/>
    <key>NSDocumentsFolderUsageDescription</key><string>DiffBar scans ~/Documents for git repositories.</string>
</dict>
</plist>
PLIST
codesign --force --sign - "$app"
echo "Built $app"
