#!/bin/sh
# Installs the pinned Phi data core beside this repository for builds with the
# data core import check (docs/data-core-import-check.md, "What an official
# build needs"):
#
#   1. a shallow clone of the pinned tag of the public repository, whose commit
#      must be the pinned revision (the Swift package `bindings/swift`, its
#      header and its host schema);
#   2. the release asset PhiCore.xcframework.zip, verified against the pinned
#      SHA-256 before it is unpacked, put where the package expects it
#      (`bindings/swift/PhiCore.xcframework`);
#   3. the pin check (scripts/check_phi_data_core.py).
#
# Everything it needs is in PackageCollection/PhiDataCore.pin.json. It is
# idempotent: an installation of the pinned revision whose library it unpacked
# from the pinned asset is left as it is. A library of the pinned revision from
# anywhere else (the release's asset before it was replaced, a local build) is
# replaced by the pinned asset, downloaded and verified again. It never
# overwrites a directory that is not a clean clone of the pinned revision.
#
#   scripts/download_phi_data_core.sh
#   PHI_DATA_CORE_DIR=/elsewhere/phi-data-core scripts/download_phi_data_core.sh
#
# PHI_DATA_CORE_DIR names another destination than the default sibling
# `../phi-data-core` (the build uses only the sibling; the pin check follows the
# same variable). For tests only: PHI_DATA_CORE_REPOSITORY overrides the repository to clone and
# PHI_DATA_CORE_ASSET_URL the asset's URL (both may be file: URLs).

set -eu
# Read-only git queries must not refresh the index of an existing clone.
GIT_OPTIONAL_LOCKS=0
export GIT_OPTIONAL_LOCKS

root=$(cd "$(dirname "$0")/.." && pwd)
pin="$root/PackageCollection/PhiDataCore.pin.json"
destination=${PHI_DATA_CORE_DIR:-"$(cd "$root/.." && pwd)/phi-data-core"}
case $destination in
    /*) ;;
    *) destination="$(pwd)/$destination" ;;
esac
export PHI_DATA_CORE_DIR="$destination"
framework_path="bindings/swift/PhiCore.xcframework"
# In a library that this script unpacked: the SHA-256 of the asset it came from.
asset_record="release-asset.sha256"

pinned() {
    /usr/bin/python3 -c 'import json, sys
pin = json.load(open(sys.argv[1]))
value = pin
for key in sys.argv[2].split("."):
    value = value[key]
print(value)' "$pin" "$1"
}

revision=$(pinned core_revision)
# The revision that the unpacked library's manifest names, or nothing.
framework_revision() {
    /usr/bin/python3 -c 'import json, sys
try:
    manifest = json.load(open(sys.argv[1]))
except Exception:
    sys.exit(0)
if manifest.get("core_tree_clean") is True:
    print(manifest.get("core_revision", ""))' "$1/manifest.json"
}

# The SHA-256 of the release asset that the library at $1 was unpacked from,
# or nothing for a library that this script did not install. Two builds of one
# revision need not give the same bytes, so the revision alone does not say
# that an installed library is the pinned asset.
installed_asset_sha256() {
    if [ -f "$1/$asset_record" ]; then
        /usr/bin/head -n 1 "$1/$asset_record"
    fi
}

# Whether $1 is a work tree at the pinned revision without changes of
# tracked or untracked files (the ignored library does not count).
clean_clone_of_pin() {
    [ -d "$1/.git" ] || return 1
    [ "$(/usr/bin/git -C "$1" rev-parse HEAD 2>/dev/null)" = "$revision" ] || return 1
    [ -z "$(/usr/bin/git -C "$1" status --porcelain 2>/dev/null)" ] || return 1
}

if [ "$(pinned source_only 2>/dev/null || true)" = "True" ]; then
    if ! clean_clone_of_pin "$destination"; then
        echo "error: this pin needs a clean local source checkout of $revision at $destination" >&2
        exit 1
    fi
    exec /usr/bin/python3 "$root/scripts/check_phi_data_core.py"
fi

tag=$(pinned release.tag)
asset_url=${PHI_DATA_CORE_ASSET_URL:-$(pinned release.asset)}
expected_sha256=$(pinned release.sha256)
repository=${PHI_DATA_CORE_REPOSITORY:-"https://github.com/phibrowser/phi-data-core.git"}

work=""
cleanup() {
    if [ -n "$work" ] && [ -d "$work" ]; then
        /bin/rm -rf "$work"
    fi
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

if [ -e "$destination" ]; then
    if ! clean_clone_of_pin "$destination"; then
        echo "error: $destination is not a clean clone of the pinned revision $revision;" >&2
        echo "       move it away and run this script again" >&2
        exit 1
    fi
    if [ "$(framework_revision "$destination/$framework_path")" = "$revision" ] \
        && [ "$(installed_asset_sha256 "$destination/$framework_path")" = "$expected_sha256" ] \
        && /usr/bin/python3 "$root/scripts/check_phi_data_core.py" >/dev/null 2>&1; then
        echo "Phi data core $tag (${revision%"${revision#????????????}"}) is installed"
        exit 0
    fi
fi

work=$(/usr/bin/mktemp -d "$(dirname "$destination")/.phi-data-core-download.XXXXXX")

# The library first: a wrong asset stops before anything is cloned or moved.
archive="$work/PhiCore.xcframework.zip"
echo "Downloading PhiCore.xcframework.zip of $tag..."
/usr/bin/curl --fail --location --show-error --silent --retry 3 --output "$archive" "$asset_url"
actual_sha256=$(/usr/bin/shasum -a 256 "$archive" | /usr/bin/awk '{print $1}')
if [ "$actual_sha256" != "$expected_sha256" ]; then
    echo "error: SHA-256 verification failed for PhiCore.xcframework.zip ($actual_sha256)" >&2
    exit 1
fi
/bin/mkdir -p "$work/unpacked"
/usr/bin/ditto -x -k "$archive" "$work/unpacked"
if [ ! -d "$work/unpacked/PhiCore.xcframework" ] \
    || [ "$(framework_revision "$work/unpacked/PhiCore.xcframework")" != "$revision" ]; then
    echo "error: the asset does not hold a PhiCore.xcframework built from a clean $revision" >&2
    exit 1
fi
printf '%s\n' "$actual_sha256" > "$work/unpacked/PhiCore.xcframework/$asset_record"

# The package sources: the pinned tag, whose commit must be the pin.
if [ ! -e "$destination" ]; then
    echo "Cloning $tag of $repository..."
    /usr/bin/git -c advice.detachedHead=false clone --quiet --depth 1 --branch "$tag" "$repository" "$work/source"
    cloned=$(/usr/bin/git -C "$work/source" rev-parse HEAD)
    if [ "$cloned" != "$revision" ]; then
        echo "error: tag $tag is $cloned, not the pinned revision $revision" >&2
        exit 1
    fi
    /bin/mv "$work/source" "$destination"
fi

# The library into the package, replacing an older or partial one.
target="$destination/$framework_path"
if [ -e "$target" ]; then
    /bin/mv "$target" "$work/previous.xcframework"
fi
/bin/mv "$work/unpacked/PhiCore.xcframework" "$target"
if ! clean_clone_of_pin "$destination"; then
    echo "error: the library is not ignored by the clone at $destination" >&2
    exit 1
fi

/usr/bin/python3 "$root/scripts/check_phi_data_core.py"
