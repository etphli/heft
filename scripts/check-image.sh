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
lipo "$program" -verify_arch "$(uname -m)"
minimum=$(vtool -show-build "$program" | awk '$1 == "minos" { print $2; exit }')
case "$minimum" in
    14.0|14.0.0) ;;
    *) echo "Executable deployment target is $minimum, expected macOS 14.0" >&2; exit 1 ;;
esac
otool -L "$program"
if otool -L "$program" | tail -n +2 | awk '{ print $1 }' | grep -Ev '^(@|/usr/lib/|/System/Library/)'; then
    echo "Unexpected build-machine library dependency" >&2
    exit 1
fi
xcrun swift - "$tmp/Heft.app" <<'SWIFT'
import AppKit
import Foundation

let bundle = URL(fileURLWithPath: CommandLine.arguments[1]).resolvingSymlinksInPath()
let config = NSWorkspace.OpenConfiguration()
config.activates = false
config.createsNewApplicationInstance = true
config.arguments = ["-backgroundRefresh", "NO", "-notifications", "NO"]
let app: NSRunningApplication = try await withCheckedThrowingContinuation { continuation in
    NSWorkspace.shared.openApplication(at: bundle, configuration: config) { application, error in
        if let application {
            continuation.resume(returning: application)
        } else {
            continuation.resume(throwing: error ?? CocoaError(.executableLoad))
        }
    }
}
guard app.bundleURL?.resolvingSymlinksInPath().path == bundle.path else {
    fatalError("Launch Services opened a different copy of Heft.")
}
defer { app.terminate() }
try await Task.sleep(for: .seconds(4))
guard app.isFinishedLaunching, !app.isTerminated else {
    fatalError("The installed copy failed to finish launching.")
}
print("Launch Services opened the verified application.")
SWIFT
