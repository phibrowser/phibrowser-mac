#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
work="$(mktemp -d "${TMPDIR:-/tmp}/phi-handoff.XXXXXX")"
trap 'rm -rf "$work"' EXIT
# Exercise the real channel cleanup and registry with no app, sockets or tab UI.
source=Sources/ChromiumBridge/AgentCDP/AgentDirectChannel.swift
{
    cat Tests/AthenaHandoff/Check.swift
    echo 'extension AgentDirectChannelRegistry {'
    sed -n '/^    private struct TabClaim {/,/^    }$/p;
            /^    private func disconnectPreviews(/,/^    fileprivate func handoff(/{ /fileprivate func handoff(/!p; }
            /^    private func observeRelease(/,/^    }$/p' "$source"
    echo '}'
} > "$work/Fixture.swift"
swiftc -warnings-as-errors -parse-as-library "$work/Fixture.swift" \
    Sources/States/AgentSpace/AgentUserSpaceDriveRegistry.swift -o "$work/check"
"$work/check"
