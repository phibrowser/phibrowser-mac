#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/phi-page-pool.XXXXXX")"
trap 'rm -rf "$work"' EXIT
fixture="$root/Tests/AthenaPagePool"
{
    cat "$fixture/TestBridge.swift"
    sed -n '/^\/\/ MARK: - Athena multi-page guest$/,/^\/\/ MARK: - End Athena multi-page guest$/p' \
        "$root/Sources/ChromiumBridge/PhiChromiumCoordinator.swift"
    echo 'MainActor.assumeIsolated {'
    echo '    let pool = AthenaPagePool.shared'
    echo '    if CommandLine.arguments.contains("--quit-before-start") {'
    echo '        NotificationCenter.default.post(name: .init("PhiWillTryToTerminateApplicationNotification"), object: nil)'
    echo '    }'
    echo '    pool.start(parent: getppid())'
    echo '}'
    echo 'RunLoop.main.run()'
} > "$work/main.swift"
cp "$root/Sources/ChromiumBridge/PhiEmbeddedViewClient.h" "$work/Bridge.h"
clang -fobjc-arc -Wall -Werror -framework Cocoa -I"$work" "$fixture/TestBridgeABI.m" -o "$work/bridge"
"$work/bridge"
swiftc -warnings-as-errors -typecheck -D CHECK_NATIVE_BRIDGE -import-objc-header "$work/Bridge.h" "$work/main.swift"
swiftc -warnings-as-errors "$work/main.swift" -o "$work/guest"
python3 "$fixture/test_guest.py" "$work/guest"
swiftc -warnings-as-errors -parse-as-library -D ATHENA_LIVE_QA \
    "$root/Sources/States/ApplicationState.swift" "$fixture/GuestRole.swift" -o "$work/role"
"$work/role"
"$work/role" --athena-page-guest --user-data-dir=/unused --athena-multi-page
"$work/role" --athena-temporary-space
"$work/role" --athena-live-check
"$work/role" --no-first-run --athena-page-guest
"$work/role" --athena-background
"$work/role" --athena-background --user-data-dir=/unused
