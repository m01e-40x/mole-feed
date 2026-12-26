#!/bin/bash
# Build build/MoleFeed.app. Pass --install to install into /Applications and remove build products.
set -euo pipefail
cd "$(dirname "$0")/.."
source Scripts/common.sh

install=0
case "${1:-}" in
    "") ;;
    --install) install=1 ;;
    *) echo "usage: $0 [--install]" >&2; exit 2 ;;
esac

mkdir -p build
stage="$(mktemp -d build/.staging.XXXXXX)"
installed_tmp=""
cleanup() {
    rm -rf "$stage"
    if [ -n "$installed_tmp" ]; then rm -rf "$installed_tmp"; fi
}
trap cleanup EXIT
app="$stage/MoleFeed.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"

xcrun swiftc "${flags[@]}" -Osize -wmo -num-threads 8 -module-name MoleFeed -Xlinker -dead_strip \
    Sources/Core/*.swift Sources/App/*.swift Sources/WeChat/*.swift -o "$app/Contents/MacOS/MoleFeed"
strip -x "$app/Contents/MacOS/MoleFeed"

cp Resources/Info.plist "$app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $(date +%s)" "$app/Contents/Info.plist"
# Any of these keys makes macOS ignore NSAllowsArbitraryLoads, blocking feeds over plain HTTP.
for key in NSAllowsArbitraryLoadsForMedia NSAllowsArbitraryLoadsInWebContent NSAllowsLocalNetworking; do
    ! /usr/libexec/PlistBuddy -c "Print :NSAppTransportSecurity:$key" "$app/Contents/Info.plist" >/dev/null 2>&1 || { echo "Info.plist 不应包含 $key" >&2; exit 1; }
done

# Regenerate the icon only when the drawing script changes.
if [ ! -f build/AppIcon.icns ] || [ Scripts/draw-icon.swift -nt build/AppIcon.icns ]; then
    iconset="$stage/AppIcon.iconset"
    mkdir "$iconset"
    xcrun swift Scripts/draw-icon.swift "$stage/icon.png"
    for size in 16 32 128 256 512; do
        sips -z $size $size "$stage/icon.png" --out "$iconset/icon_${size}x${size}.png" >/dev/null
        sips -z $((size * 2)) $((size * 2)) "$stage/icon.png" --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
    done
    iconutil -c icns "$iconset" -o build/AppIcon.icns
fi
cp build/AppIcon.icns "$app/Contents/Resources/"

codesign --force --sign - --timestamp=none "$app"
codesign --verify --strict "$app"

if [ "$install" = 1 ]; then
    dest="/Applications"
    [ -d "$dest" ] || { echo "$dest does not exist." >&2; exit 1; }
    [ -w "$dest" ] || { echo "Cannot write to $dest. Check permissions and try again." >&2; exit 1; }
    installed_tmp="$(mktemp -d "$dest/.molefeed.XXXXXX")"
    ditto "$app" "$installed_tmp/MoleFeed.app"
    codesign --verify --strict "$installed_tmp/MoleFeed.app"
    rm -rf "$dest/MoleFeed.app"
    mv "$installed_tmp/MoleFeed.app" "$dest/MoleFeed.app"
    rmdir "$installed_tmp"
    installed_tmp=""
    echo "$dest/MoleFeed.app ($(du -sh "$dest/MoleFeed.app" | cut -f1 | tr -d ' '))"
    rm -rf build
else
    rm -rf build/MoleFeed.app
    mv "$app" build/
    echo "$PWD/build/MoleFeed.app ($(du -sh build/MoleFeed.app | cut -f1 | tr -d ' '))"
fi
