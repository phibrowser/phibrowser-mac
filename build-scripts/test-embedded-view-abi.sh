#!/bin/bash
set -euo pipefail
if [[ $# -lt 1 || $# -gt 2 ]]; then
    echo "usage: $0 ATHENA_CHECKOUT [CHROMIUM_PUBLIC_HEADER]" >&2
    exit 2
fi

root="$(cd "$(dirname "$0")/.." && pwd)"
bridge="$root/Sources/ChromiumBridge"
runtime="$1/mac/app/Sources/Athena/PhiRuntime"
if [[ $# -eq 2 ]]; then
    cmp "$bridge/phi_embedded_view_bridge.h" "$2"
fi

work="$(mktemp -d "${TMPDIR:-/tmp}/phi-embedded-view.XXXXXX")"
trap 'rm -rf "$work"' EXIT
swiftc -swift-version 6 -warnings-as-errors -import-objc-header "$bridge/PhiEmbeddedViewClient.h" \
    "$runtime/PhiRuntime.swift" "$runtime/PhiNativeABI.swift" "$root/Tests/EmbeddedViewABI/main.swift" \
    -o "$work/check"
"$work/check"
