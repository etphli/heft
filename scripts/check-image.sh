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
mkdir -p "$tmp/home/Library/Application Support" "$tmp/tree"
touch "$tmp/tree/sample"
xcrun swift - "$tmp/Heft.app" "$tmp/home" "$tmp/tree" <<'SWIFT'
import AppKit
import Foundation
import Metal

let bundle = URL(fileURLWithPath: CommandLine.arguments[1]).resolvingSymlinksInPath()
guard let appBundle = Bundle(url: bundle),
      let resourceURL = appBundle.url(forResource: "HeftMap_HeftMap", withExtension: "bundle"),
      let resources = Bundle(url: resourceURL),
      let shader = resources.url(forResource: "HeftMap", withExtension: "metal"),
      let device = MTLCreateSystemDefaultDevice() else {
    fatalError("The installed map resources or Metal device are unavailable.")
}
let library = try device.makeLibrary(source: String(contentsOf: shader, encoding: .utf8), options: nil)
for name in ["map_vertex", "map_fragment", "map_pick_fragment"] {
    guard library.makeFunction(name: name) != nil else { fatalError("Missing map shader: \(name)") }
}
print("Verified the installed map shaders.")
let config = NSWorkspace.OpenConfiguration()
config.activates = false
config.createsNewApplicationInstance = true
let home = CommandLine.arguments[2]
let root = URL(fileURLWithPath: CommandLine.arguments[3]).resolvingSymlinksInPath().path
let roots = try String(decoding: PropertyListSerialization.data(fromPropertyList: [root], format: .xml, options: 0), as: UTF8.self)
config.environment = ["HOME": home, "CFFIXED_USER_HOME": home]
config.arguments = ["-scanRoots", roots, "-lastIndexedRoots", roots, "-backgroundRefresh", "YES", "-notifications", "NO"]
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
let ledger = URL(fileURLWithPath: home).appendingPathComponent("Library/Application Support/Heft/heft.sqlite").path
let deadline = ContinuousClock.now + .seconds(60)
while true {
    guard !app.isTerminated, ContinuousClock.now < deadline else {
        fatalError("The installed app failed its first scan.")
    }
    if FileManager.default.fileExists(atPath: ledger) {
        let query = Process()
        query.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        query.arguments = ["-readonly", ledger, "SELECT count(*) FROM dir_snapshots, json_each(payload) WHERE json_extract(json_each.value, '$.fileCount') = 1"]
        let pipe = Pipe()
        query.standardOutput = pipe
        query.standardError = FileHandle.nullDevice
        try query.run()
        query.waitUntilExit()
        let count = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        if query.terminationStatus == 0, (Int(count.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0) > 0 { break }
    }
    try await Task.sleep(for: .milliseconds(250))
}
try await Task.sleep(for: .seconds(4))
guard app.isFinishedLaunching, !app.isTerminated else {
    fatalError("The installed copy failed to finish launching.")
}
print("The installed application completed its first scan and stayed open.")
SWIFT
