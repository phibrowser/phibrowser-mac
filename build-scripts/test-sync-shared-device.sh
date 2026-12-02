#!/bin/bash
# The shared device item against a fake Keychain, compiled once per channel (release and
# NIGHTLY_BUILD). Never touches the user's Keychain.
set -euo pipefail
task_root="$(cd "$(dirname "$0")/.." && pwd)"
task_build="$(mktemp -d "${TMPDIR:-/tmp}/phi-sync-shared-device.XXXXXX")"
trap 'rm -rf "$task_build"' EXIT
# marker.json's type and its file store, as production has them, without the engine they sit beside.
python3 - "$task_root" "$task_build/MarkerStore.swift" <<'PYMARKER'
from pathlib import Path
import sys
marker = (Path(sys.argv[1]) / 'Sources/Sync/Phi/PhiSyncMarkerFile.swift').read_text()
a = marker.index('struct PhiSyncMarkerFile:')
b = marker.index('/// Fallback for tests/unwired construction', a)
Path(sys.argv[2]).write_text('import Foundation\n' + marker[a:b])
PYMARKER
sources=(
  "$task_build/MarkerStore.swift"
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
