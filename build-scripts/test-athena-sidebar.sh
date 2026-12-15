#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/phi-sidebar.XXXXXX")"
trap 'rm -rf "$work"' EXIT
channel="$root/Sources/ChromiumBridge/AgentCDP/AgentDirectChannel.swift"
# Include the real synchronous observer for Chromium menu requests.
sed -n '/^    static let shared = AgentDirectChannelRegistry()/p; /^    private var menuObserver:/,/^    var hasConnections: Bool {/ { /var hasConnections:/!p; }' "$channel" > "$work/Observer.swift"
{
    sed "/^final class AgentDirectChannelRegistry {/r $work/Observer.swift" "$root/Tests/AthenaSidebar/Fixture.swift"
    echo '@MainActor extension SpaceWindowSlot {'
    sed -n '/^    func returnSidebarSession(/,/^    }/p' "$root/Sources/States/Space/SpaceManager.swift"
    echo '}'
    sed -n '/^\/\/ MARK: - Athena sidebar commands$/,$p' "$channel"
    cat "$root/Tests/AthenaSidebar/Check.swift"
} > "$work/Sidebar.swift"
swiftc -parse-as-library -warnings-as-errors "$work/Sidebar.swift" -o "$work/check"
"$work/check"
