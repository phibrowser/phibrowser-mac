#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/phi-sidebar.XXXXXX")"
trap 'rm -rf "$work"' EXIT
{
    cat "$root/Tests/AthenaSidebar/Fixture.swift"
    echo '@MainActor extension SpaceWindowSlot {'
    sed -n '/^    func returnSidebarSession(/,/^    }/p' "$root/Sources/States/Space/SpaceManager.swift"
    echo '}'
    sed -n '/^\/\/ MARK: - Athena sidebar commands$/,$p' "$root/Sources/ChromiumBridge/AgentCDP/AgentDirectChannel.swift"
    cat "$root/Tests/AthenaSidebar/Check.swift"
} > "$work/Sidebar.swift"
swiftc -parse-as-library -warnings-as-errors "$work/Sidebar.swift" -o "$work/check"
"$work/check"
