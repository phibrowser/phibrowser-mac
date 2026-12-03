#!/bin/bash
set -euo pipefail
task_root="$(cd "$(dirname "$0")/.." && pwd)"
task_build="$task_root/build/NativeHistory"
mkdir -p "$task_build"
xcrun swiftc -swift-version 5 -D HISTORY_MOCK_HARNESS -parse-as-library \
  -module-cache-path "$task_build/modules" \
  "$task_root"/Sources/UserInterface/WebContent/History/HistoryTypes.swift \
  "$task_root"/Sources/UserInterface/WebContent/History/HistoryCalendarSelection.swift \
  "$task_root"/Sources/UserInterface/WebContent/History/MockHistoryProvider.swift \
  "$task_root"/Sources/UserInterface/WebContent/History/MockArchiveProvider.swift \
  "$task_root"/Sources/UserInterface/WebContent/History/NativeHistoryModel.swift \
  "$task_root"/Tests/NativeHistory/main.swift -o "$task_build/tests"
"$task_build/tests"

"$task_build/tests" --check-mock-gate --native-history-mock
xcrun swiftc -swift-version 5 -parse-as-library -module-cache-path "$task_build/modules" \
  "$task_root/Sources/UserInterface/WebContent/History/HistoryTypes.swift" \
  "$task_root/Tests/NativeHistory/ReleaseGate.swift" -o "$task_build/release-gate"
"$task_build/release-gate" --native-history-mock
