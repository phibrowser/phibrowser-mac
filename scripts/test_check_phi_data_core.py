#!/usr/bin/env python3
"""Negative controls of scripts/check_phi_data_core.py.

Runs the check on a synthetic tree in a temporary directory: a copy of the
script, a stand-in for the sibling core checkout with four small files, and a
manifest written here. Nothing is built and the real core is not read. The
check must pass on the tree as pinned and refuse each change below.

    python3 scripts/test_check_phi_data_core.py
"""
import copy
import hashlib
import json
import pathlib
import shutil
import subprocess
import sys
import tempfile

HERE = pathlib.Path(__file__).resolve().parent


def run(tree, *arguments):
    script = tree / "phibrowser-mac" / "scripts" / "check_phi_data_core.py"
    return subprocess.run([sys.executable, str(script), *arguments], capture_output=True, text=True)


def main():
    with tempfile.TemporaryDirectory() as raw:
        tree = pathlib.Path(raw)
        scripts = tree / "phibrowser-mac" / "scripts"
        scripts.mkdir(parents=True)
        (tree / "phibrowser-mac" / "PackageCollection").mkdir()
        shutil.copy(HERE / "check_phi_data_core.py", scripts)
        framework = tree / "phi-data-core" / "bindings" / "swift" / "PhiCore.xcframework"
        headers = framework / "macos-arm64" / "Headers"
        headers.mkdir(parents=True)
        include = tree / "phi-data-core" / "include"
        include.mkdir(parents=True)
        files = {
            "libphi_ffi.a": framework / "macos-arm64" / "libphi_ffi.a",
            "phi_core.h": headers / "phi_core.h",
            "module.modulemap": headers / "module.modulemap",
            "phi_host.proto": include / "phi_host.proto",
        }
        for name, path in files.items():
            path.write_text("synthetic " + name)
        good = {
            "format": 1,
            "core_tree_clean": True,
            "core_revision": "0" * 40,
            "abi_major": 1,
            "abi_minor": 2,
            "host_schema": 1,
            "data_schema": 3,
            "architecture": "arm64",
            "deployment_target": "14.0",
            "rustc": "rustc synthetic",
            "source_baseline": "a" * 64,
            "sqlite": {"bundled": "3.0.0", "libsqlite3-sys": "0.1.0", "rusqlite": "0.2.0"},
            "crypto": {"one": "1.0.0", "two": "2.0.0"},
            "files": {name: hashlib.sha256(path.read_bytes()).hexdigest() for name, path in files.items()},
        }

        def write(manifest):
            (framework / "manifest.json").write_text(json.dumps(manifest))

        write(good)
        pinned = run(tree, "--pin")
        assert pinned.returncode == 0, pinned.stderr
        assert run(tree).returncode != 0, "not refused: a pin without its release"
        released = run(tree, "--release", "v1.2.3", "d" * 64)
        assert released.returncode == 0, released.stderr
        passed = run(tree)
        assert passed.returncode == 0, passed.stderr
        # A re-pin keeps the release.
        assert run(tree, "--pin").returncode == 0 and run(tree).returncode == 0
        assert run(tree, "--release", "1.2.3", "d" * 64).returncode != 0, "not refused: a tag without v"
        assert run(tree, "--release", "v1.2.3", "D" * 64).returncode != 0, "not refused: an upper-case sha256"
        assert run(tree, "--release", "v1.2.3", "d" * 63).returncode != 0, "not refused: a short sha256"

        def changed(change):
            manifest = copy.deepcopy(good)
            change(manifest)
            return manifest

        controls = {
            "another revision": lambda m: m.update(core_revision="1" * 40),
            "another ABI": lambda m: m.update(abi_minor=3),
            "a tree with uncommitted changes": lambda m: m.update(core_tree_clean=False),
            "another format": lambda m: m.update(format=2),
            "another architecture": lambda m: m.update(architecture="x86_64"),
            "another deployment target": lambda m: m.update(deployment_target="15.0"),
            "another compiler": lambda m: m.update(rustc="rustc other"),
            "another source baseline": lambda m: m.update(source_baseline="b" * 64),
            "no source baseline": lambda m: m.pop("source_baseline"),
            "another bundled SQLite": lambda m: m["sqlite"].update(bundled="3.0.1"),
            "another crypto pin": lambda m: m["crypto"].update(two="2.0.1"),
            "a missing crypto pin": lambda m: m["crypto"].pop("one"),
            "an extra crypto pin": lambda m: m["crypto"].update(three="3.0.0"),
            "a file that the manifest does not list": lambda m: m["files"].pop("phi_core.h"),
            "another hash of the library": lambda m: m["files"].update({"libphi_ffi.a": "c" * 64}),
        }
        for name, change in controls.items():
            write(changed(change))
            refused = run(tree)
            assert refused.returncode != 0, f"not refused: {name}"
            assert "check_phi_data_core:" in refused.stderr, name
        # The manifest as pinned, beside a file that is not the one it names.
        write(good)
        for name, path in files.items():
            kept = path.read_bytes()
            path.write_text("another " + name)
            refused = run(tree)
            assert refused.returncode != 0, f"not refused: another {name}"
            path.write_bytes(kept)
        # A pin of the form before 2026-12-01 names too few keys.
        pin = tree / "phibrowser-mac" / "PackageCollection" / "PhiDataCore.pin.json"
        full = json.loads(pin.read_text())
        # A release whose asset is another tag's, or that lacks its checksum.
        releases = {
            "an asset of another tag": dict(full["release"],
                                            asset=full["release"]["asset"].replace("v1.2.3", "v1.2.4")),
            "a release without its sha256": {k: v for k, v in full["release"].items() if k != "sha256"},
        }
        for name, release in releases.items():
            pin.write_text(json.dumps(dict(full, release=release)))
            assert run(tree).returncode != 0, f"not refused: {name}"
        pin.write_text(json.dumps({key: full[key] for key in
                                   ["core_revision", "abi_major", "abi_minor", "host_schema", "data_schema"]}))
        assert run(tree).returncode != 0, "not refused: a pin without the build keys"
        pin.write_text(json.dumps(full))
        assert run(tree).returncode == 0
        assert run(tree, "--pin-source").returncode == 0 and run(tree).returncode == 0
        source = json.loads(pin.read_text())
        assert source["source_only"] is True and "release" not in source
        pin.write_text(json.dumps(dict(source, release=full["release"])))
        assert run(tree).returncode != 0, "a pin must select one origin"
        pin.write_text(json.dumps(source))
        assert run(tree, "--release", "v1.2.3", "d" * 64).returncode == 0 and run(tree).returncode == 0
        print(f"check_phi_data_core: {len(controls) + len(files) + len(releases) + 5} negative controls refused, the pinned tree passes")


if __name__ == "__main__":
    main()
