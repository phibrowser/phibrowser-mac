#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/phi-sidebar.XXXXXX")"
trap 'rm -rf "$work"' EXIT
# Compile the production session, command parser, ownership and UI observers
# against the fixture's window, native bridge and authenticated connection.
swiftc -parse-as-library -warnings-as-errors -D EMBEDDED_BROWSER_TEST \
    "$root"/Sources/ChromiumBridge/EmbeddedBrowser/*.swift \
    "$root"/Tests/AthenaSidebar/{Fixture,Check}.swift -o "$work/check"
"$work/check"

# The trial extension and broker have their own host and test entry point.
cd "$root"
python3 -B Tests/AthenaSidebar/packaging.py
for build in trial rc regular; do
    flags=()
    if [[ "$build" != rc ]]; then flags+=(-D NIGHTLY_BUILD); fi
    if [[ "$build" != regular ]]; then flags+=(-D ATHENA_CANARY_TRIAL); fi
    swiftc -swift-version 5 -parse-as-library -module-cache-path "$work/modules" \
        "${flags[@]}" Sources/Networking/ServiceBroker/*.swift \
        Sources/Utilities/SharedAuthTokenStore.swift Sources/States/AthenaLaunchRole.swift Sources/States/ApplicationState.swift \
        Sources/Application/AthenaPairIdentity.swift \
        Tests/AthenaSidebar/{Host,main}.swift \
        -o "$work/$build"
    "$work/$build"
    if [[ "$build" == regular ]]; then continue; fi
    # The mode lives in PhiPreferences, which needs the whole app to compile.
    awk 'BEGIN { print "import Foundation" } /^    enum AthenaSettings: String \{$/ { copy = 1 } copy; copy && /^    \}$/ { exit }' \
        Sources/UserInterface/Preferences/PhiPreferences.swift > "$work/AthenaSettings.swift"
    swiftc -swift-version 5 -parse-as-library -module-cache-path "$work/modules" \
        "${flags[@]}" "$work/AthenaSettings.swift" Tests/AthenaSidebar/Mode.swift -o "$work/mode-$build"
    "$work/mode-$build"
done
