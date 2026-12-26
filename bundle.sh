#!/bin/sh
# Builds build/Treadmate.app. A bundle with Info.plist is required: macOS kills apps that use Bluetooth without a usage description.
# Optional env: VERSION (default 1.0), ARCHS (e.g. "--arch arm64 --arch x86_64" for a universal build)
set -e
cd "$(dirname "$0")"
VERSION="${VERSION:-1.0}"
swift build -c release $ARCHS
BIN=$(swift build -c release $ARCHS --show-bin-path)
APP=build/Treadmate.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp "$BIN/Treadmate" "$APP/Contents/MacOS/"
cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>Treadmate</string>
  <key>CFBundleIdentifier</key><string>local.walkingpad</string><!-- kept from the old name: settings, Keychain, Bluetooth permission -->
  <key>CFBundleName</key><string>Treadmate</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>NSBluetoothAlwaysUsageDescription</key><string>Connects to your walking pad to control speed and record sessions.</string>
</dict></plist>
EOF
codesign --force --sign - "$APP"
echo "Built $APP  (open it, or: cp -R $APP /Applications/)"
