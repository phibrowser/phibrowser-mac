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

    python3 scripts/check_phi_data_core.py            check
    python3 scripts/check_phi_data_core.py --pin      write the pin from the binary
"""
import hashlib
import json
import pathlib
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
PIN = ROOT / "PackageCollection" / "PhiDataCore.pin.json"
CORE = ROOT.parent / "phi-data-core"
FRAMEWORK = CORE / "bindings" / "swift" / "PhiCore.xcframework"
MANIFEST = FRAMEWORK / "manifest.json"
KEYS = ["core_revision", "abi_major", "abi_minor", "host_schema", "data_schema"]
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


def main():
    arguments = sys.argv[1:]
    built = manifest()
    files(built)
    if arguments == ["--pin"]:
        PIN.write_text(json.dumps({key: built[key] for key in KEYS + BUILD_KEYS}, indent=2, sort_keys=True) + "\n")
        print(f"Pinned core {built['core_revision'][:12]}")
        return
    if arguments:
        fail("usage: check_phi_data_core.py [--pin]")
    if not PIN.is_file():
        fail(f"{PIN} is missing")
    pin = json.loads(PIN.read_text())
    if sorted(pin) != sorted(KEYS + BUILD_KEYS):
        fail("the pin does not name exactly the expected keys")
    for key in KEYS + BUILD_KEYS:
        if built.get(key) != pin[key]:
            fail(f"{key} is {built.get(key)} in the binary and {pin[key]} in the pin")
    print(
        f"Phi data core {pin['core_revision'][:12]}: ABI {pin['abi_major']}.{pin['abi_minor']}, "
        f"host schema {pin['host_schema']}, data schema {pin['data_schema']}"
    )


if __name__ == "__main__":
    main()
