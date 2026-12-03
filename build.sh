#!/bin/bash
# Builds Charge.app (menu bar UI, no root) and the helper binary. Install the helper with: sudo ./install-helper.sh
# Needs Xcode Command Line Tools (clang, swiftc, strip, codesign). Run from anywhere; it builds in this folder.
set -euo pipefail
cd "$(dirname "$0")"
# Host architecture, macOS 13 minimum (matches LSMinimumSystemVersion in the Info.plist below).
TARGET="$(uname -m)-apple-macos13"
APP=Charge.app
# Start clean: Charge.app and build/ are recreated on every run.
rm -rf "$APP" build && mkdir -p "$APP/Contents/MacOS" build

# 1. shim.m (PowerUI/SMC/socket bridge) to an object file, 2. the Swift app linked with it, 3. the root helper.
clang -O2 -fobjc-arc -Wall -Wno-multichar -target "$TARGET" -c shim.m -o build/shim.o
swiftc -O -target "$TARGET" -import-objc-header shim.h Charge.swift build/shim.o -framework IOKit -o "$APP/Contents/MacOS/Charge"
clang -O2 -Wall -Wno-multichar -target "$TARGET" helper.c -framework IOKit -o build/local.charge.helper
# Drop local symbols to keep the binaries small.
strip -x "$APP/Contents/MacOS/Charge" build/local.charge.helper

# Info.plist: LSUIElement keeps the app out of the Dock; MallocSpaceEfficient lowers its memory use.
cat > "$APP/Contents/Info.plist" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Charge</string>
  <key>CFBundleIdentifier</key><string>local.charge</string>
  <key>CFBundleExecutable</key><string>Charge</string>
  <key>CFBundleIconFile</key><string>Charge</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleVersion</key><string>1.0</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
  <key>LSEnvironment</key><dict><key>MallocSpaceEfficient</key><string>1</string></dict>
</dict></plist>
PL
# Ad-hoc sign the helper, then bundle it with its installer and the icon so the app can install it itself.
codesign --force -s - -i local.charge.helper build/local.charge.helper
mkdir -p "$APP/Contents/Resources"
cp build/local.charge.helper install-helper.sh Charge.icns "$APP/Contents/Resources/"
# Ad-hoc sign the app with a designated requirement that checks only the bundle identifier.
codesign --force -s - -i local.charge -r='designated => identifier "local.charge"' "$APP"
# Print the final binary sizes.
ls -la "$APP/Contents/MacOS/Charge" build/local.charge.helper | awk '{printf "%-40s %6.0f KB\n", $9, $5/1024}'
