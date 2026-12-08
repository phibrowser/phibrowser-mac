#!/bin/bash
# Hostless tests of the data core import check (Tests/DataCoreImportCheck,
# docs/data-core-import-check.md). Nothing here launches the app or touches
# the network, the Keychain or the app's data: every legacy store is synthetic
# and lives in a temporary directory.
#
# Needs:
#   - the sibling phi-data-core checkout with its built binding
#     (PHI_DATA_CORE_PATH, default ../phi-data-core), at the revision of
#     PackageCollection/PhiDataCore.pin.json;
#   - an existing checkout of swift-protobuf 1.38.1, the version that the
#     binding pins (SWIFT_PROTOBUF_PATH, or the one that Xcode resolved into
#     DerivedData for this project).
set -euo pipefail
task_root="$(cd "$(dirname "$0")/.." && pwd)"
task_package="$task_root/Tests/DataCoreImportCheck"
task_deps="$task_package/.deps"
task_core="${PHI_DATA_CORE_PATH:-$task_root/../phi-data-core}"
task_binding="$task_core/bindings/swift"
# The negative controls of the pin check on a synthetic tree, then the pin
# check itself against the sibling checkout.
python3 "$task_root/scripts/test_check_phi_data_core.py"
# The download of the pinned release, offline against a synthetic repository and asset.
python3 "$task_root/scripts/test_download_phi_data_core.py"
# The local trigger exists only in DEBUG builds (docs/data-core-import-check.md).
python3 "$task_root/scripts/check_data_core_import_check_debug_only.py"
if [[ ! -d "$task_binding/PhiCore.xcframework" ]]; then
  echo "The core binding at $task_binding has no PhiCore.xcframework; build it in phi-data-core first." >&2
  exit 1
fi
if [[ -z "${PHI_DATA_CORE_PATH:-}" ]]; then
  python3 "$task_root/scripts/check_phi_data_core.py"
fi
task_protobuf="${SWIFT_PROTOBUF_PATH:-}"
if [[ -z "$task_protobuf" ]]; then
  task_protobuf="$(find "$HOME/Library/Developer/Xcode/DerivedData" -maxdepth 5 -type d \
    -path '*SourcePackages/checkouts/swift-protobuf' 2>/dev/null | head -n 1 || true)"
fi
if [[ -z "$task_protobuf" || ! -f "$task_protobuf/Package.swift" ]]; then
  echo "No local swift-protobuf checkout found; set SWIFT_PROTOBUF_PATH to a checkout of 1.38.1." >&2
  exit 1
fi
mkdir -p "$task_deps"
ln -sfn "$task_protobuf" "$task_deps/swift-protobuf"
ln -sfn "$task_binding" "$task_deps/PhiDataCore"
swift test --package-path "$task_package" --disable-automatic-resolution "$@"
