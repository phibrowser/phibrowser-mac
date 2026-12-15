#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d "$PWD/.athena-sidebar.XXXXXX")"
trap 'rm -rf "$work"' EXIT
python3 -B Tests/AthenaSidebar/packaging.py
for build in trial regular; do
    flags=(-D NIGHTLY_BUILD)
    if [[ "$build" == trial ]]; then flags+=(-D ATHENA_CANARY_TRIAL); fi
    swiftc -swift-version 5 -parse-as-library -module-cache-path "$work/modules" \
        "${flags[@]}" Sources/Networking/ServiceBroker/*.swift \
        Sources/Utilities/SharedAuthTokenStore.swift Sources/States/ApplicationState.swift \
        Tests/AthenaSidebar/*.swift \
        -o "$work/$build"
    "$work/$build"
done
