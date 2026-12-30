#!/bin/bash
# Embed a document-only browser before the enclosing application is signed.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
app="${1:?expected the built Phi application}"
identity="${2:?expected the signing identity}"
contents="$app/Contents"
info="$contents/Info.plist"
id=$(plutil -extract CFBundleIdentifier raw "$info")
case "$id" in com.phibrowser.canary.Mac|com.phibrowser.Mac) ;; *) exit 1 ;; esac
guest="$contents/Helpers/Phi Page Guest.app"
bridge="$root/Sources/ChromiumBridge"
icon="$root/Resources/AthenaHelper.icns"
test -f "$icon"
tmp=$(mktemp -d -t phi-page-guest)
trap 'rm -r "$tmp"' EXIT
mkdir -p "$guest/Contents/MacOS" "$guest/Contents/Resources"
plist="$guest/Contents/Info.plist"
plutil -create xml1 "$plist"
plutil -insert CFBundleIdentifier -string "$id.page-guest" "$plist"
plutil -insert CFBundleExecutable -string "Phi Page Guest" "$plist"
plutil -insert CFBundleName -string "Athena Helper" "$plist"
plutil -insert CFBundleDisplayName -string "Athena Helper" "$plist"
plutil -insert CFBundleIconFile -string "AthenaHelper.icns" "$plist"
plutil -insert NSCameraUsageDescription -string "Athena uses the camera for a page you opened." "$plist"
plutil -insert NSMicrophoneUsageDescription -string "Athena uses the microphone for a page you opened." "$plist"
plutil -insert CFBundlePackageType -string APPL "$plist"
plutil -insert CrProductDirName -string "$id.page-guest" "$plist"
for key in CFBundleVersion CFBundleShortVersionString; do
    plutil -insert "$key" -string "$(plutil -extract "$key" raw "$info")" "$plist"
done
cp "$icon" "$guest/Contents/Resources/AthenaHelper.icns"
target="${NATIVE_ARCH_ACTUAL:-arm64}-apple-macosx${MACOSX_DEPLOYMENT_TARGET:-14.0}"
xcrun clang -target "$target" -Wall -Werror -fobjc-arc -I"$bridge" -I"$root/Sources/Application" \
    -c "$bridge/PageGuest/main.m" -o "$tmp/main.o"
binary="$guest/Contents/MacOS/Phi Page Guest"
xcrun swiftc -target "$target" -O -D PHI_DOCUMENT_HOST -warnings-as-errors -parse-as-library \
    -import-objc-header "$bridge/PhiEmbeddedViewClient.h" -framework Security -framework Cocoa \
    "$bridge/AthenaPageCommand.swift" "$bridge/AthenaPagePool.swift" "$bridge/PageGuest/Host.swift" \
    "$tmp/main.o" -F "$contents/Frameworks" -framework 'Phi Framework' -o "$binary"
old=$(otool -L "$binary" | awk -F' \\(compatibility' '/Phi Framework.framework/{sub(/^[ \t]+/,""); print $1}')
[[ "$old" == @executable_path/../Frameworks/* ]]
install_name_tool -change "$old" "@executable_path/../../../../Frameworks/${old#@executable_path/../Frameworks/}" "$binary"
timestamp=--timestamp=none
if [[ "${ACTION:-}" == install && "$identity" != "-" ]]; then timestamp=--timestamp; fi
codesign --force --options runtime "$timestamp" --sign "$identity" "$guest"
codesign --verify --strict "$guest"
