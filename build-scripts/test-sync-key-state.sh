#!/bin/bash
set -euo pipefail
task_root="$(cd "$(dirname "$0")/.." && pwd)"
task_build="$(mktemp -d "${TMPDIR:-/tmp}/phi-sync-key-state.XXXXXX")"
trap 'rm -rf "$task_build"' EXIT
xcrun swiftc -swift-version 5 -parse-as-library -module-cache-path "$task_build/modules" \
  "$task_root/Sources/Sync/Keys/KeyEnvelopeAPIClient.swift" \
  "$task_root/Sources/Sync/Keys/AccountKeyManager.swift" \
  "$task_root/Sources/Sync/Keys/DeviceApprovalService.swift" \
  "$task_root/Sources/Sync/Keys/ProfileKeyManager.swift" \
  "$task_root/Sources/Sync/Keys/PhiKeyCrypto.swift" \
  "$task_root/Sources/Sync/Keys/RecoveryCode.swift" \
  "$task_root/Sources/Sync/Phi/PhiDomainKeyManager.swift" \
  "$task_root/Tests/SyncKeyState/main.swift" -o "$task_build/tests"
"$task_build/tests"
