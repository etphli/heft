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
mkdir -p "$bundle/Contents/"{MacOS,Resources} dist
install -m 755 "$bin/Heft" "$bundle/Contents/MacOS/Heft"
for resource in "$bin"/*.bundle; do
    [[ -d $resource ]] && ditto "$resource" "$bundle/Contents/Resources/$(basename "$resource")"
done
cp assets/Heft.icns "$bundle/Contents/Resources/"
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
