#!/bin/sh
# Builds "build/iMessage Archive.app". Run from the repository root on a Mac:
#   ./Scripts/build-app.sh
set -eu
swift build -c release
APP="build/iMessage Archive.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp "$(swift build -c release --show-bin-path)/iMessageArchive" "$APP/Contents/MacOS/iMessageArchive"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>iMessage Archive</string>
  <key>CFBundleDisplayName</key><string>iMessage Archive</string>
  <key>CFBundleIdentifier</key><string>com.github.akeith7.imessagearchive</string>
  <key>CFBundleExecutable</key><string>iMessageArchive</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.2.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSAppleEventsUsageDescription</key>
  <string>Used to delete the conversations you chose from Messages.</string>
</dict>
</plist>
PLIST
codesign --force --sign - "$APP"
echo "Built $APP"
