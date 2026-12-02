#!/bin/bash
# Verify an installed copy outside both the mounted image and the build tree.
set -euo pipefail
image=${1:?Pass a packaged Heft disk image}
tmp=$(mktemp -d "${TMPDIR:-/tmp}/heft-image.XXXXXXXX")
cleanup() {
    if mount | grep -Fq " on $tmp/volume "; then
        hdiutil detach "$tmp/volume" -quiet || return
    fi
    rm -rf "$tmp"
}
trap cleanup EXIT
mkdir "$tmp/volume"
hdiutil attach -readonly -nobrowse "$image" -mountpoint "$tmp/volume" -quiet
ditto "$tmp/volume/Heft.app" "$tmp/Heft.app"
hdiutil detach "$tmp/volume" -quiet
codesign --verify --strict --deep "$tmp/Heft.app"
program="$tmp/Heft.app/Contents/MacOS/Heft"
test -x "$program"
otool -L "$program"
if otool -L "$program" | tail -n +2 | awk '{ print $1 }' | grep -Ev '^(@|/usr/lib/|/System/Library/)'; then
    echo "Unexpected build-machine library dependency" >&2
    exit 1
fi
"$program" &
app_pid=$!
sleep 4
kill -0 "$app_pid"
kill "$app_pid"
wait "$app_pid" || true
