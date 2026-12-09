#!/bin/bash
# Hostless tests of the data core's effect executors (Tests/DataCoreAdapter,
# docs/phi-data-core.md). Nothing here launches the app or touches the
# network, the Keychain or the app's data.
#
# Needs:
#   - the sibling phi-data-core checkout with its binding's library
#     (PHI_DATA_CORE_PATH, default ../phi-data-core; install it with
#     scripts/download_phi_data_core.sh first);
#   - an existing checkout of swift-protobuf 1.38.1, the version that the
#     binding pins (SWIFT_PROTOBUF_PATH, or Vendor/swift-protobuf).
set -euo pipefail
task_root="$(cd "$(dirname "$0")/.." && pwd)"
task_package="$task_root/Tests/DataCoreAdapter"
task_deps="$task_package/.deps"
task_core="${PHI_DATA_CORE_PATH:-$task_root/../phi-data-core}"
task_binding="$task_core/bindings/swift"
# The call-site gate first (docs/phi-data-core-call-sites.md): built code
# outside the allowlist that names a legacy store reader or writer of a moved
# family fails here, before anything is compiled. It reads source files only.
python3 "$task_root/build-scripts/check-data-core-call-sites.py"
# The negative controls of the pin check (scripts/check_phi_data_core.py) on a
# synthetic tree: nothing is built and the real core is not read.
python3 "$task_root/scripts/test_check_phi_data_core.py"
# The download of the pinned release (scripts/download_phi_data_core.sh) against
# a local repository and asset: no network, and the real core is not touched.
python3 "$task_root/scripts/test_download_phi_data_core.py"
if [[ ! -d "$task_binding/PhiCore.xcframework" ]]; then
  echo "The core binding at $task_binding has no PhiCore.xcframework; run scripts/download_phi_data_core.sh." >&2
  exit 1
fi
task_protobuf="${SWIFT_PROTOBUF_PATH:-}"
if [[ -z "$task_protobuf" && -d "$task_root/Vendor/swift-protobuf" ]]; then
  task_protobuf="$task_root/Vendor/swift-protobuf"
fi
if [[ -z "$task_protobuf" || ! -f "$task_protobuf/Package.swift" ]]; then
  echo "No local swift-protobuf checkout found; set SWIFT_PROTOBUF_PATH to a checkout of 1.38.1." >&2
  exit 1
fi
mkdir -p "$task_deps"
ln -sfn "$task_protobuf" "$task_deps/swift-protobuf"
ln -sfn "$task_binding" "$task_deps/PhiDataCore"
swift test --package-path "$task_package" --disable-automatic-resolution "$@"
