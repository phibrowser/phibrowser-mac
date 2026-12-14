#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
fixture="$root/Tests/ChromiumGuestImage"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/phi-guest-image.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
path="Contents/Frameworks/Phi Framework.framework"
linked="$tmp/Phi Canary.app.bundle/$path"
original="$tmp/Phi Canary.app/$path"
mkdir -p "$linked/Versions/1" "$original"
ln -s 1 "$linked/Versions/Current"
ln -s 'Versions/Current/Phi Framework' "$linked/Phi Framework"
flags=(-Wall -Wextra -Werror -fobjc-arc -framework Foundation)
clang "${flags[@]}" -dynamiclib "$fixture/Linked.m" -o "$linked/Versions/1/Phi Framework" \
  -install_name "@executable_path/$path/Phi Framework"
echo 'int ChromeMain(void) { return 8; }' | clang -dynamiclib -x c - -o "$original/Phi Framework"
echo 'int Marker(void) { return 3; }' | clang -dynamiclib -x c - -o "$tmp/missing.dylib"
clang "${flags[@]}" -I"$root/Sources/ChromiumBridge" "$fixture/main.m" \
  "$linked/Phi Framework" -o "$tmp/Phi Canary.app.bundle/check"
"$tmp/Phi Canary.app.bundle/check" "$original/Phi Framework" "$tmp/missing.dylib"
echo 'Guest framework image tests passed'
