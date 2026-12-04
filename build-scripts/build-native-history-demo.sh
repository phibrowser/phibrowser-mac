#!/bin/bash
set -euo pipefail
task_root="$(cd "$(dirname "$0")/.." && pwd)"
task_build="$task_root/build/NativeHistory"
task_app="$task_build/Phi History Demo.app"
mkdir -p "$task_app/Contents/MacOS"
xcrun swiftc -swift-version 5 -D HISTORY_MOCK_HARNESS -parse-as-library \
  -module-cache-path "$task_build/modules" \
  "$task_root"/Sources/UserInterface/WebContent/History/*.swift \
  "$task_root"/Tests/NativeHistory/Harness.swift -o "$task_app/Contents/MacOS/PhiHistoryDemo"
cat > "$task_app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.phibrowser.native-history-demo</string>
<key>CFBundleName</key><string>Phi History Demo</string>
<key>CFBundleExecutable</key><string>PhiHistoryDemo</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>NSHighResolutionCapable</key><true/>
<key>LSMinimumSystemVersion</key><string>14.0</string>
</dict></plist>
PLIST
printf '%s\n' "$task_app"
