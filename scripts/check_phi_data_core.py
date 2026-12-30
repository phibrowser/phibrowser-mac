#!/usr/bin/env python3
"""Check that the Phi data core binary beside this checkout is the pinned one.

The client and the core are built from one core revision. This script compares
the manifest of `PhiCore.xcframework` in the sibling `phi-data-core` checkout
with `PackageCollection/PhiDataCore.pin.json`. It fails when the binary is
missing, was built from uncommitted changes, or has another revision or version.

Since the core's manifest of 2026-12-01 it also compares what that manifest
names beyond the versions: the architecture, the deployment target and the
compiler of the binary, the digest of the core's source baseline, and the
pins of SQLite and of the cryptographic crates, each against the pin; and the
manifest's hashes of the vendored files against the files themselves (the
library, its header and module map, and the host schema of the checkout). The
hashes are not part of the pin: two builds of one revision need not give the
same library bytes, and the manifest that comes with a library names its own.

The pin also names the public release that official builds fetch the binary
from (`scripts/download_phi_data_core.sh`): its tag, the URL of its asset
`PhiCore.xcframework.zip` and the asset's SHA-256. The check refuses a pin
without them or with a malformed one; it cannot hash an asset that was
unpacked and removed, which the download script verifies before unpacking.

    python3 scripts/check_phi_data_core.py                         check
    python3 scripts/check_phi_data_core.py --pin                   write the pin from the binary,
                                                                   keeping the pinned release
    python3 scripts/check_phi_data_core.py --pin-source            pin a local source build without a release
    python3 scripts/check_phi_data_core.py --release TAG SHA256    name the release in the pin
"""
import hashlib
import json
import os
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
PIN = ROOT / "PackageCollection" / "PhiDataCore.pin.json"
# The core checkout: the sibling that the build uses, or PHI_DATA_CORE_DIR
# (scripts/download_phi_data_core.sh into another destination).
CORE = pathlib.Path(os.environ.get("PHI_DATA_CORE_DIR") or ROOT.parent / "phi-data-core")
FRAMEWORK = CORE / "bindings" / "swift" / "PhiCore.xcframework"
MANIFEST = FRAMEWORK / "manifest.json"
KEYS = ["core_revision", "abi_major", "abi_minor", "host_schema", "data_schema"]
# The public repository whose releases carry the prebuilt binary.
REPOSITORY = "https://github.com/phibrowser/phi-data-core"
ASSET = "PhiCore.xcframework.zip"
# What the binary was built for and from, beyond its versions.
BUILD_KEYS = ["architecture", "deployment_target", "rustc", "source_baseline", "sqlite", "crypto"]
# The files that the manifest hashes, where this checkout's build takes them.
VENDORED = {
    "libphi_ffi.a": FRAMEWORK / "macos-arm64" / "libphi_ffi.a",
    "phi_core.h": FRAMEWORK / "macos-arm64" / "Headers" / "phi_core.h",
    "module.modulemap": FRAMEWORK / "macos-arm64" / "Headers" / "module.modulemap",
    "phi_host.proto": CORE / "include" / "phi_host.proto",
}


def fail(message):
    sys.exit(f"check_phi_data_core: {message}")


def manifest():
    if not MANIFEST.is_file():
        fail(f"{MANIFEST} is missing; build it with scripts/test-swift-binding.sh in phi-data-core")
    built = json.loads(MANIFEST.read_text())
    if built.get("format") != 1:
        fail("unknown manifest format")
    if built.get("core_tree_clean") is not True:
        fail("the binary was built from a core tree with uncommitted changes")
    for key in KEYS + BUILD_KEYS:
        if key not in built:
            fail(f"the manifest does not name {key}; build the binary again from the pinned core")
    return built


def files(built):
    """The manifest's hashes are those of the files that the build uses."""
    listed = built.get("files")
    if not isinstance(listed, dict) or sorted(listed) != sorted(VENDORED):
        fail("the manifest does not list exactly the vendored files")
    for name, path in VENDORED.items():
        if not path.is_file():
            fail(f"{path} is missing")
        if hashlib.sha256(path.read_bytes()).hexdigest() != listed[name]:
            fail(f"{name} is not the file that the manifest names")


def asset_url(tag):
    return f"{REPOSITORY}/releases/download/{tag}/{ASSET}"


def release_problem(release):
    """Why the pin's release is malformed, or None."""
    if not isinstance(release, dict) or sorted(release) != ["asset", "sha256", "tag"]:
        return "the pin's release does not name exactly tag, asset and sha256"
    if not isinstance(release["tag"], str) or not re.fullmatch(r"v\d+\.\d+\.\d+", release["tag"]):
        return "the pin's release tag is not of the form vX.Y.Z"
    if release["asset"] != asset_url(release["tag"]):
        return f"the pin's release asset is not {asset_url(release['tag'])}"
    if not isinstance(release["sha256"], str) or not re.fullmatch(r"[0-9a-f]{64}", release["sha256"]):
        return "the pin's release sha256 is not 64 lowercase hex digits"
    return None


def write_pin(pin):
    PIN.write_text(json.dumps(pin, indent=2, sort_keys=True) + "\n")


def main():
    arguments = sys.argv[1:]
    if arguments[:1] == ["--release"]:
        if len(arguments) != 3:
            fail("usage: check_phi_data_core.py --release TAG SHA256")
        if not PIN.is_file():
            fail(f"{PIN} is missing")
        pin = json.loads(PIN.read_text())
        pin.pop("source_only", None)
        pin["release"] = {"tag": arguments[1], "asset": asset_url(arguments[1]), "sha256": arguments[2]}
        problem = release_problem(pin["release"])
        if problem:
            fail(problem)
        write_pin(pin)
        print(f"Pinned release {arguments[1]}")
        return
    built = manifest()
    files(built)
    if arguments == ["--pin-source"]:
        write_pin({**{key: built[key] for key in KEYS + BUILD_KEYS}, "source_only": True})
        print(f"Pinned local source build {built['core_revision'][:12]}")
        return
    if arguments == ["--pin"]:
        pin = {key: built[key] for key in KEYS + BUILD_KEYS}
        kept = json.loads(PIN.read_text()).get("release") if PIN.is_file() else None
        if kept is not None:
            pin["release"] = kept
        write_pin(pin)
        print(f"Pinned core {built['core_revision'][:12]}"
              + ("" if kept is not None else "; name its release with --release TAG SHA256"))
        return
    if arguments:
        fail("usage: check_phi_data_core.py [--pin | --pin-source | --release TAG SHA256]")
    if not PIN.is_file():
        fail(f"{PIN} is missing")
    pin = json.loads(PIN.read_text())
    source_only = pin.get("source_only") is True
    origin = "source_only" if source_only else "release"
    if sorted(pin) != sorted(KEYS + BUILD_KEYS + [origin]):
        fail("the pin does not name exactly the expected keys")
    if not source_only:
        problem = release_problem(pin["release"])
        if problem:
            fail(problem)
    label = "local source" if source_only else pin["release"]["tag"]
    for key in KEYS + BUILD_KEYS:
        if built.get(key) != pin[key]:
            fail(f"{key} is {built.get(key)} in the binary and {pin[key]} in the pin")
    print(
        f"Phi data core {pin['core_revision'][:12]} ({label}): ABI {pin['abi_major']}.{pin['abi_minor']}, "
        f"host schema {pin['host_schema']}, data schema {pin['data_schema']}"
    )


if __name__ == "__main__":
    main()
