#!/bin/bash
set -euo pipefail
repo="$(cd "$(dirname "$0")/.." && pwd)"
build="$(mktemp -d "${TMPDIR:-/tmp}/phi-chat-attention.XXXXXX")"
xcrun swiftc -swift-version 5 -parse-as-library -D ATHENA_CANARY_TRIAL -module-cache-path "$build/modules" \
 "$repo/Sources/States/ChatAttentionStore.swift" "$repo/Tests/ChatAttention/main.swift" -o "$build/chat-attention-tests"
"$build/chat-attention-tests"
