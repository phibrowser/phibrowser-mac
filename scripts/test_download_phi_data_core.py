#!/usr/bin/env python3
"""Controls of scripts/download_phi_data_core.sh, offline.

Runs the download script in a synthetic tree in a temporary directory: a copy
of the script and of the pin check, a local git repository standing in for the
public core repository (a tag with a package, a header and a host schema), and
a zipped synthetic PhiCore.xcframework served as a file: URL. Nothing is
fetched from the network and the real core is not read.

    python3 scripts/test_download_phi_data_core.py
"""
import hashlib
import json
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile

HERE = pathlib.Path(__file__).resolve().parent
TAG = "v1.2.3"


def git(directory, *arguments):
    return subprocess.run(["git", "-C", str(directory), *arguments], check=True, capture_output=True,
                          text=True).stdout.strip()


def main():
    with tempfile.TemporaryDirectory() as raw:
        tree = pathlib.Path(raw)
        mac = tree / "phibrowser-mac"
        (mac / "scripts").mkdir(parents=True)
        (mac / "PackageCollection").mkdir()
        for name in ["download_phi_data_core.sh", "check_phi_data_core.py"]:
            shutil.copy(HERE / name, mac / "scripts")
        destination = tree / "phi-data-core"

        # The public repository at its tag.
        origin = tree / "origin"
        (origin / "bindings" / "swift").mkdir(parents=True)
        (origin / "include").mkdir()
        (origin / "bindings" / "swift" / "Package.swift").write_text("// synthetic package\n")
        (origin / "include" / "phi_host.proto").write_text("synthetic proto\n")
        (origin / ".gitignore").write_text("/bindings/swift/PhiCore.xcframework/\n")
        git(tree, "init", "--quiet", "-b", "main", str(origin))
        git(origin, "add", ".")
        git(origin, "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "--quiet", "-m", "core")
        git(origin, "tag", TAG)
        revision = git(origin, "rev-parse", "HEAD")

        # The release asset: a library built from that revision.
        staging = tree / "asset"
        framework = staging / "PhiCore.xcframework"
        headers = framework / "macos-arm64" / "Headers"
        headers.mkdir(parents=True)
        (framework / "macos-arm64" / "libphi_ffi.a").write_text("synthetic library")
        (headers / "phi_core.h").write_text("synthetic header")
        (headers / "module.modulemap").write_text("synthetic module map")
        digest = lambda path: hashlib.sha256(path.read_bytes()).hexdigest()
        manifest = {
            "format": 1, "core_tree_clean": True, "core_revision": revision, "abi_major": 1, "abi_minor": 2,
            "host_schema": 1, "data_schema": 3, "architecture": "arm64", "deployment_target": "14.0",
            "rustc": "rustc synthetic", "source_baseline": "a" * 64, "sqlite": {"bundled": "3.0.0"},
            "crypto": {"one": "1.0.0"},
            "files": {
                "libphi_ffi.a": digest(framework / "macos-arm64" / "libphi_ffi.a"),
                "phi_core.h": digest(headers / "phi_core.h"),
                "module.modulemap": digest(headers / "module.modulemap"),
                "phi_host.proto": digest(origin / "include" / "phi_host.proto"),
            },
        }
        (framework / "manifest.json").write_text(json.dumps(manifest))
        archive = tree / "PhiCore.xcframework.zip"
        subprocess.run(["ditto", "-c", "-k", "--keepParent", str(framework), str(archive)], check=True)

        pin_path = mac / "PackageCollection" / "PhiDataCore.pin.json"
        good = {key: manifest[key] for key in manifest if key not in ("format", "core_tree_clean", "files")}
        good["release"] = {
            "tag": TAG,
            "asset": f"https://github.com/phibrowser/phi-data-core/releases/download/{TAG}/PhiCore.xcframework.zip",
            "sha256": digest(archive),
        }
        environment = dict(os.environ, PHI_DATA_CORE_REPOSITORY=origin.as_uri(),
                           PHI_DATA_CORE_ASSET_URL=archive.as_uri())

        def run(pin):
            pin_path.write_text(json.dumps(pin))
            return subprocess.run(["sh", str(mac / "scripts" / "download_phi_data_core.sh")],
                                  capture_output=True, text=True, env=environment)

        def leftovers():
            return [p.name for p in tree.iterdir() if p.name.startswith(".phi-data-core-download")]

        controls = 0
        # A wrong checksum stops before anything is cloned or unpacked.
        refused = run(dict(good, release=dict(good["release"], sha256="0" * 64)))
        assert refused.returncode != 0 and "SHA-256 verification failed" in refused.stderr, refused.stderr
        assert not destination.exists() and leftovers() == []
        controls += 1
        # An asset whose library names another revision than the pin.
        other = "1" * 40
        refused = run(dict(good, core_revision=other))
        assert refused.returncode != 0 and "does not hold a PhiCore.xcframework" in refused.stderr, refused.stderr
        assert not destination.exists() and leftovers() == []
        controls += 1
        # A tag whose commit is not the pinned revision (the asset agrees with the pin).
        (framework / "manifest.json").write_text(json.dumps(dict(manifest, core_revision=other)))
        moved = tree / "PhiCore-other.xcframework.zip"
        subprocess.run(["ditto", "-c", "-k", "--keepParent", str(framework), str(moved)], check=True)
        (framework / "manifest.json").write_text(json.dumps(manifest))
        environment["PHI_DATA_CORE_ASSET_URL"] = moved.as_uri()
        refused = run(dict(good, core_revision=other, release=dict(good["release"], sha256=digest(moved))))
        assert refused.returncode != 0 and "not the pinned revision" in refused.stderr, refused.stderr
        assert not destination.exists() and leftovers() == []
        environment["PHI_DATA_CORE_ASSET_URL"] = archive.as_uri()
        controls += 1

        source = {k: v for k, v in good.items() if k != "release"}
        source["source_only"] = True
        assert run(source).returncode != 0 and not destination.exists()
        controls += 1
        # A fresh installation.
        installed = run(good)
        assert installed.returncode == 0, installed.stderr + installed.stdout
        assert git(destination, "rev-parse", "HEAD") == revision
        library = destination / "bindings" / "swift" / "PhiCore.xcframework" / "macos-arm64" / "libphi_ffi.a"
        assert library.read_text() == "synthetic library"
        assert leftovers() == []
        assert run(source).returncode == 0
        assert run(dict(source, core_revision=other)).returncode != 0
        controls += 1
        # Idempotent: the installation is left as it is.
        stamp = library.stat().st_mtime_ns
        again = run(good)
        assert again.returncode == 0 and "is installed" in again.stdout, again.stderr + again.stdout
        assert library.stat().st_mtime_ns == stamp
        record = library.parent.parent / "release-asset.sha256"
        assert record.read_text().strip() == good["release"]["sha256"]
        # An installed library does not stand for another asset of the same
        # revision: a pin with another checksum downloads and verifies again.
        refused = run(dict(good, release=dict(good["release"], sha256="0" * 64)))
        assert refused.returncode != 0 and "SHA-256 verification failed" in refused.stderr, refused.stderr + refused.stdout
        assert leftovers() == []
        controls += 1
        # The release's asset was replaced by another build of the same
        # revision and the pin names its checksum: the new library is installed.
        (framework / "macos-arm64" / "libphi_ffi.a").write_text("synthetic library, built again")
        rebuilt_manifest = dict(manifest, files=dict(
            manifest["files"], **{"libphi_ffi.a": digest(framework / "macos-arm64" / "libphi_ffi.a")}))
        (framework / "manifest.json").write_text(json.dumps(rebuilt_manifest))
        rebuilt = tree / "PhiCore-rebuilt.xcframework.zip"
        subprocess.run(["ditto", "-c", "-k", "--keepParent", str(framework), str(rebuilt)], check=True)
        (framework / "macos-arm64" / "libphi_ffi.a").write_text("synthetic library")
        (framework / "manifest.json").write_text(json.dumps(manifest))
        repinned = dict(good, release=dict(good["release"], sha256=digest(rebuilt)))
        environment["PHI_DATA_CORE_ASSET_URL"] = rebuilt.as_uri()
        replaced = run(repinned)
        assert replaced.returncode == 0 and "is installed" not in replaced.stdout, replaced.stderr + replaced.stdout
        assert library.read_text() == "synthetic library, built again"
        assert record.read_text().strip() == repinned["release"]["sha256"] and leftovers() == []
        again = run(repinned)
        assert again.returncode == 0 and "is installed" in again.stdout, again.stderr + again.stdout
        environment["PHI_DATA_CORE_ASSET_URL"] = archive.as_uri()
        # A library of the pinned revision that this script did not install
        # (it has no record of its asset) is replaced by the pinned asset.
        record.unlink()
        replaced = run(good)
        assert replaced.returncode == 0 and "is installed" not in replaced.stdout, replaced.stderr + replaced.stdout
        assert library.read_text() == "synthetic library"
        assert record.read_text().strip() == good["release"]["sha256"]
        # A removed library is put back; the clone stays.
        shutil.rmtree(destination / "bindings" / "swift" / "PhiCore.xcframework")
        restored = run(good)
        assert restored.returncode == 0 and library.is_file(), restored.stderr

        # A checkout with changes, or of another revision, is never overwritten.
        (destination / "bindings" / "swift" / "Package.swift").write_text("// a developer's change\n")
        refused = run(good)
        assert refused.returncode != 0 and "not a clean clone" in refused.stderr, refused.stderr
        assert (destination / "bindings" / "swift" / "Package.swift").read_text() == "// a developer's change\n"
        controls += 1
        shutil.rmtree(destination)
        destination.mkdir()
        (destination / "notes.txt").write_text("not a clone")
        refused = run(good)
        assert refused.returncode != 0 and (destination / "notes.txt").is_file()
        controls += 1
        # Another destination: the default sibling is not touched.
        shutil.rmtree(destination)
        elsewhere = tree / "elsewhere" / "phi-data-core"
        elsewhere.parent.mkdir()
        environment["PHI_DATA_CORE_DIR"] = str(elsewhere)
        named = run(good)
        assert named.returncode == 0, named.stderr + named.stdout
        assert git(elsewhere, "rev-parse", "HEAD") == revision and not destination.exists()
        assert (elsewhere / "bindings" / "swift" / "PhiCore.xcframework" / "manifest.json").is_file()
        again = run(good)
        assert again.returncode == 0 and "is installed" in again.stdout, again.stderr + again.stdout
        print(f"download_phi_data_core: installed, idempotent, replaced for another asset and restored; "
              f"{controls} refusals left nothing behind")


if __name__ == "__main__":
    main()
