#!/bin/bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
xcrun swiftc -DATHENA_CANARY_TRIAL -DNIGHTLY_BUILD \
    "$root/Sources/ChromiumBridge/AgentCDP/AgentPeerIdentity.swift" \
    "$root/Sources/Application/AthenaCanaryInstaller.swift" \
    "$root/Tests/AthenaInstaller/Check.swift" -o "$scratch/check"
: "${1:?path to a signed Phi Canary containing the companion}"
"$scratch/check" "$@"
