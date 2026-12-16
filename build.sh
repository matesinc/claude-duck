#!/bin/bash
# Builds build/Claude Duck.app (universal: Apple silicon and Intel) and build/ClaudeDuck.zip.
# VERSION and BUILD set the version people see and the number the updater compares.
# Signed with the "MATES Claude Duck Signing" certificate when this Mac has it (releases need it),
# otherwise ad hoc (fine for trying it, but installed copies refuse such a build as an update).
set -euo pipefail
cd "$(dirname "$0")"
VERSION="${VERSION:-0.0.0}"
BUILD="${BUILD:-0}"
APP="build/Claude Duck.app"
rm -rf build && mkdir -p "$APP/Contents/MacOS" build/obj

for arch in arm64 x86_64; do
  swiftc -O -target "$arch-apple-macos14.2" Sources/*.swift -o "build/obj/ClaudeDuck-$arch"
done
lipo -create build/obj/ClaudeDuck-arm64 build/obj/ClaudeDuck-x86_64 -output "$APP/Contents/MacOS/ClaudeDuck"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleExecutable</key><string>ClaudeDuck</string>
  <key>CFBundleIdentifier</key><string>work.mates.claudeduck</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>Claude Duck</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${VERSION}</string>
  <key>CFBundleVersion</key><string>${BUILD}</string>
  <key>LSMinimumSystemVersion</key><string>14.2</string>
  <key>LSUIElement</key><true/>
  <key>NSAppleEventsUsageDescription</key><string>Claude Duck pauses or lowers Spotify while Claude reads a message aloud or listens to you, then puts it back.</string>
  <key>NSAudioCaptureUsageDescription</key><string>Claude Duck listens only to whether the Claude app is making sound, so it knows when Claude has finished talking. Nothing is recorded.</string>
  <key>NSHumanReadableCopyright</key><string>Copyright 2026 Mates Unipessoal Lda. All rights reserved.</string>
  <key>NSPrincipalClass</key><string>NSApplication</string>
</dict>
</plist>
PLIST

IDENTITY="${CODESIGN_IDENTITY:-}"
if [ -z "$IDENTITY" ] && security find-identity -p codesigning | grep -q "MATES Claude Duck Signing"; then
  IDENTITY="MATES Claude Duck Signing"
fi
codesign --force --timestamp=none --sign "${IDENTITY:--}" "$APP"
rm -rf build/obj
(cd build && ditto -c -k --keepParent "Claude Duck.app" ClaudeDuck.zip)
echo "Built $(pwd)/build/ClaudeDuck.zip (version $VERSION, build $BUILD, signed: ${IDENTITY:-ad hoc})"
