#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP="$ROOT/.build/fixtures/FixtureApp.app"
CONTENTS="$APP/Contents"
MACOS="$CONTENTS/MacOS"
ARCH="$(uname -m)"
TARGET="${ARCH}-apple-macos13.0"

mkdir -p "$MACOS"
cat > "$CONTENTS/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleExecutable</key>
  <string>FixtureApp</string>
  <key>CFBundleIdentifier</key>
  <string>dev.friday.fixtures</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>FridayFixtures</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>1.0</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>LSMinimumSystemVersion</key>
  <string>13.0</string>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSPrincipalClass</key>
  <string>NSApplication</string>
</dict>
</plist>
PLIST

swiftc -O -swift-version 6 -parse-as-library -target "$TARGET" \
  -framework AppKit -framework WebKit \
  -o "$MACOS/FixtureApp" \
  "$ROOT/Fixtures/FixtureApp/FixtureState.swift" \
  "$ROOT/Fixtures/FixtureApp/NativeFixture.swift" \
  "$ROOT/Fixtures/FixtureApp/WebFixture.swift" \
  "$ROOT/Fixtures/FixtureApp/App.swift"

echo "$APP"
