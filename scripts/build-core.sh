#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
root="$PWD"
package="$root/app/HeftKit"

if [[ $# -gt 1 || "${1:-}" != "" && "${1:-}" != "--release" ]]; then
    echo "Usage: $0 [--release]" >&2
    exit 2
fi

cargo_profile=dev
profile_dir=debug
if [[ "${1:-}" == "--release" ]]; then
    cargo_profile=release
    profile_dir=release
fi

target_dir="$(cargo metadata --locked --no-deps --format-version 1 | /usr/bin/plutil -extract target_directory raw -)"
stage="$(mktemp -d "${TMPDIR:-/tmp}/heft-core.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT

cargo build --locked -p heft-ffi --bin heft-bindgen --features bindgen --profile "$cargo_profile"
cargo build --locked -p heft-ffi --lib --profile "$cargo_profile"

mkdir -p "$stage/Headers"
library="$target_dir/$profile_dir/libheft_ffi.a"
"$target_dir/$profile_dir/heft-bindgen" "$library" "$stage/Headers" \
    --metadata-no-deps --swift-sources --headers --modulemap \
    --module-name HeftCoreFFI --modulemap-filename module.modulemap
mv "$stage/Headers/HeftKit.swift" "$stage/HeftKit.swift"

xcodebuild -create-xcframework -library "$library" -headers "$stage/Headers" \
    -output "$stage/HeftCoreFFI.xcframework"

mkdir -p "$package/Sources/HeftKit/Generated"
cp "$stage/HeftKit.swift" "$package/Sources/HeftKit/Generated/HeftKit.swift"
if [[ -d "$package/HeftCoreFFI.xcframework" ]]; then
    mv "$package/HeftCoreFFI.xcframework" "$stage/Previous.xcframework"
fi
mv "$stage/HeftCoreFFI.xcframework" "$package/HeftCoreFFI.xcframework"
