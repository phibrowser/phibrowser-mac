#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/phi-page-pool.XXXXXX")"
trap 'rm -rf "$work"' EXIT
fixture="$root/Tests/AthenaPagePool"
bridge="$root/Sources/ChromiumBridge"
states="$root/Sources/States"

grep -Fq '"--disable-notifications"' "$bridge/PageGuest/main.m"
for feature in NativeNotifications SystemNotifications; do
    grep -Eq '"--disable-features=([^",]+,)*'"$feature"'(,|")' "$bridge/PageGuest/main.m" || {
        echo "Missing disabled Page Guest feature: $feature" >&2
        exit 1
    }
done
test -s "$root/Resources/AthenaHelper.icns"
grep -Fq 'CFBundleName -string "Athena Helper"' "$root/build-scripts/build-page-guest.sh"
grep -Fq 'CFBundleIconFile -string "AthenaHelper.icns"' "$root/build-scripts/build-page-guest.sh"
grep -Fq 'NSCameraUsageDescription -string' "$root/build-scripts/build-page-guest.sh"
grep -Fq 'NSMicrophoneUsageDescription -string' "$root/build-scripts/build-page-guest.sh"

clang -fobjc-arc -Wall -Werror -framework Foundation -I"$bridge" \
    "$fixture/TestGuestCrashpad.m" -o "$work/crashpad"
"$work/crashpad" "$work"

# Verify that only the matching bundle identity can consume the inherited port.
clang -fobjc-arc -Wall -Werror -framework Cocoa -I"$bridge" "$fixture/TestBridgeABI.m" -o "$work/bridge"
"$work/bridge"
for prefix in com.phibrowser com.phibrowser.canary; do
    bundle="$work/$prefix.app/Contents"
    mkdir -p "$bundle/MacOS"
    cp "$work/bridge" "$bundle/MacOS/bridge"
    cat > "$bundle/Info.plist" <<PLIST
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>bridge</string>
<key>CFBundleIdentifier</key><string>$prefix.Mac</string>
</dict></plist>
PLIST
    "$bundle/MacOS/bridge" "$prefix.athena"
done

pool=("$bridge/AthenaPageCommand.swift" "$bridge/AthenaPagePool.swift"
      "$fixture/TestBridge.swift" "$fixture/PoolMain.swift")
swiftc -warnings-as-errors -typecheck -D CHECK_NATIVE_BRIDGE \
    -import-objc-header "$bridge/PhiEmbeddedViewClient.h" "${pool[@]}"
swiftc -warnings-as-errors "${pool[@]}" -o "$work/guest"
python3 "$fixture/test_guest.py" "$work/guest"

swiftc -warnings-as-errors -D PHI_DOCUMENT_HOST "${pool[@]}" -o "$work/document-host"
python3 "$fixture/test_guest.py" "$work/document-host" --document-host

for mode in production qa; do
    flags=(-warnings-as-errors -parse-as-library)
    if [[ "$mode" == qa ]]; then flags+=(-D ATHENA_LIVE_QA); fi
    swiftc "${flags[@]}" \
        "$states/AthenaLaunchRole.swift" "$states/ApplicationState.swift" "$fixture/GuestRole.swift" -o "$work/role"
    "$work/role"
    "$work/role" --athena-page-guest --user-data-dir=/unused --athena-multi-page
    "$work/role" --athena-background
    "$work/role" --athena-background --user-data-dir=/unused
    "$work/role" --athena-live-check --user-data-dir=/unused
done
