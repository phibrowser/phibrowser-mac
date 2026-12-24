#!/bin/bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
# A signed product selects its own flavor: the Canary trial or the 3.0 RC.
flavors=(canary release)
if [[ $# -gt 0 ]]; then
    case "$(plutil -extract CFBundleIdentifier raw "$1/Contents/Info.plist")" in
        com.phibrowser.canary.Mac) flavors=(canary) ;;
        com.phibrowser.Mac) flavors=(release) ;;
        *) echo "Expected a signed Phi that runs Athena" >&2; exit 1 ;;
    esac
fi
for flavor in "${flavors[@]}"; do
    flags=(-DATHENA_CANARY_TRIAL)
    if [[ "$flavor" == canary ]]; then flags+=(-DNIGHTLY_BUILD); fi
    xcrun swiftc "${flags[@]}" \
        "$root/Sources/ChromiumBridge/AgentCDP/AgentPeerIdentity.swift" \
        "$root/Sources/Application/AthenaPairIdentity.swift" \
        "$root/Sources/Application/AthenaCanaryInstaller.swift" \
        "$root/Sources/Application/ReplacedSentinel.swift" \
        "$root/Tests/AthenaInstaller/ReplacedSentinelCheck.swift" \
        "$root/Tests/AthenaInstaller/Check.swift" -o "$scratch/check"
    # With no product, exercise metadata validation only.
    "$scratch/check" "$@"
done
