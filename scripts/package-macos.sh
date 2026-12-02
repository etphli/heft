#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
version=${1:-0.1.0}
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "Expected a numeric release version" >&2; exit 2; }
export MACOSX_DEPLOYMENT_TARGET=14.0
unset HEFT_FIXTURE_BUILD
./scripts/build-core.sh --release
swift build --package-path app -c release --product Heft
bin=$(swift build --package-path app -c release --show-bin-path)
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
bundle="$stage/image/Heft.app"
mkdir -p "$bundle/Contents/"{MacOS,Resources} "$stage/Heft.iconset" dist
install -m 755 "$bin/Heft" "$bundle/Contents/MacOS/Heft"
for resource in "$bin"/*.bundle; do
    [[ -d $resource ]] && ditto "$resource" "$bundle/Contents/Resources/$(basename "$resource")"
done
sips -s format png assets/icon.svg --out "$stage/icon.png" >/dev/null
for points in 16 32 128 256 512; do
    for scale in 1 2; do
        suffix=""
        if [[ $scale == 2 ]]; then suffix="@2x"; fi
        pixels=$((points * scale))
        sips -z "$pixels" "$pixels" "$stage/icon.png" --out "$stage/Heft.iconset/icon_${points}x${points}${suffix}.png" >/dev/null
    done
done
iconutil -c icns "$stage/Heft.iconset" -o "$bundle/Contents/Resources/Heft.icns"
sed "s/@VERSION@/$version/g" packaging/Info.plist > "$bundle/Contents/Info.plist"
plutil -lint "$bundle/Contents/Info.plist"
cp LICENSE* "$bundle/Contents/Resources/"
codesign --force --options runtime --sign - "$bundle"
codesign --verify --strict --deep "$bundle"
ln -s /Applications "$stage/image/Applications"
name="Heft-$version-$(uname -m).dmg"
hdiutil create -quiet -fs HFS+ -volname Heft -srcfolder "$stage/image" -format UDZO "$stage/$name"
hdiutil verify "$stage/$name"
mv "$stage/$name" "dist/$name"
(cd dist && shasum -a 256 "$name" > "$name.sha256")
du -sh "$bundle"
