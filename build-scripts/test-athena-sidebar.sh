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
