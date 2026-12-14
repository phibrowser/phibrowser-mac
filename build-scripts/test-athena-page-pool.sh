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
    echo 'MainActor.assumeIsolated { AthenaPagePool().start(parent: getppid()) }'
    echo 'RunLoop.main.run()'
} > "$work/main.swift"
{
    echo '#import <Cocoa/Cocoa.h>'
    sed -n '/^#import <mach/,$p' "$root/Sources/Other/PhiBrowser-Bridging-Header.h"
} > "$work/Bridge.h"
clang -fobjc-arc -Wall -Werror -framework Cocoa -I"$work" "$fixture/TestBridgeABI.m" -o "$work/bridge"
"$work/bridge"
swiftc -warnings-as-errors -typecheck -D CHECK_NATIVE_BRIDGE -import-objc-header "$work/Bridge.h" "$work/main.swift"
swiftc -warnings-as-errors "$work/main.swift" -o "$work/guest"
python3 "$fixture/test_guest.py" "$work/guest"
