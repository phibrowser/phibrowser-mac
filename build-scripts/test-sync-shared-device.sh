#!/bin/bash
# The shared device item against a fake Keychain, compiled once per channel (release and
# NIGHTLY_BUILD). Never touches the user's Keychain.
set -euo pipefail
task_root="$(cd "$(dirname "$0")/.." && pwd)"
task_build="$(mktemp -d "${TMPDIR:-/tmp}/phi-sync-shared-device.XXXXXX")"
trap 'rm -rf "$task_build"' EXIT
sources=(
  "$task_root/Sources/Sync/Keys/SharedDeviceItemStore.swift"
  "$task_root/Sources/Sync/Keys/SharedDeviceItemPublisher.swift"
  "$task_root/Sources/Sync/Keys/SyncPairingState.swift"
  "$task_root/Tests/SyncSharedDevice/main.swift"
)
# The store alone, as a signed tool would build it: Foundation and Security only.
xcrun swiftc -swift-version 5 -parse-as-library -module-cache-path "$task_build/modules" \
  -emit-library -o "$task_build/libstore.dylib" "$task_root/Sources/Sync/Keys/SharedDeviceItemStore.swift"
xcrun swiftc -swift-version 5 -parse-as-library -module-cache-path "$task_build/modules" \
  "${sources[@]}" -o "$task_build/release-tests"
"$task_build/release-tests"
xcrun swiftc -swift-version 5 -parse-as-library -module-cache-path "$task_build/modules" -D NIGHTLY_BUILD \
  "${sources[@]}" -o "$task_build/canary-tests"
"$task_build/canary-tests"
