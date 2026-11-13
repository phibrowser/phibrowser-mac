#!/usr/bin/env python3
"""Check that the Phi data core binary beside this checkout is the pinned one.

The client and the core are built from one core revision. This script compares
the manifest of `PhiCore.xcframework` in the sibling `phi-data-core` checkout
with `PackageCollection/PhiDataCore.pin.json`. It fails when the binary is
missing, was built from uncommitted changes, or has another revision or version.

    python3 scripts/check_phi_data_core.py            check
    python3 scripts/check_phi_data_core.py --pin      write the pin from the binary
"""
import json
import pathlib
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
PIN = ROOT / "PackageCollection" / "PhiDataCore.pin.json"
MANIFEST = ROOT.parent / "phi-data-core" / "bindings" / "swift" / "PhiCore.xcframework" / "manifest.json"
KEYS = ["core_revision", "abi_major", "abi_minor", "host_schema", "data_schema"]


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
    return built


def main():
    arguments = sys.argv[1:]
    built = manifest()
    if arguments == ["--pin"]:
        PIN.write_text(json.dumps({key: built[key] for key in KEYS}, indent=2, sort_keys=True) + "\n")
        print(f"Pinned core {built['core_revision'][:12]}")
        return
    if arguments:
        fail("usage: check_phi_data_core.py [--pin]")
    if not PIN.is_file():
        fail(f"{PIN} is missing")
    pin = json.loads(PIN.read_text())
    if sorted(pin) != sorted(KEYS):
        fail("the pin does not name exactly the expected keys")
    for key in KEYS:
        if built.get(key) != pin[key]:
            fail(f"{key} is {built.get(key)} in the binary and {pin[key]} in the pin")
    print(
        f"Phi data core {pin['core_revision'][:12]}: ABI {pin['abi_major']}.{pin['abi_minor']}, "
        f"host schema {pin['host_schema']}, data schema {pin['data_schema']}"
    )


if __name__ == "__main__":
    main()
