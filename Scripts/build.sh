#!/bin/bash
# 构建 build/MoleFeed.app。
set -euo pipefail
cd "$(dirname "$0")/.."
source Scripts/common.sh
mkdir -p build
stage="$(mktemp -d build/.staging.XXXXXX)"
trap 'rm -rf "$stage"' EXIT
app="$stage/MoleFeed.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"

xcrun swiftc "${flags[@]}" -Osize -wmo -num-threads 8 -module-name MoleFeed -Xlinker -dead_strip \
    Sources/Core/*.swift Sources/App/*.swift -o "$app/Contents/MacOS/MoleFeed"
strip -x "$app/Contents/MacOS/MoleFeed"

cp Resources/Info.plist "$app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $(date +%s)" "$app/Contents/Info.plist"
# 只要出现这几个键之一，系统就会忽略 NSAllowsArbitraryLoads，明文 HTTP 的源将无法抓取。
for key in NSAllowsArbitraryLoadsForMedia NSAllowsArbitraryLoadsInWebContent NSAllowsLocalNetworking; do
    ! /usr/libexec/PlistBuddy -c "Print :NSAppTransportSecurity:$key" "$app/Contents/Info.plist" >/dev/null 2>&1 || { echo "Info.plist 不应包含 $key" >&2; exit 1; }
done

# 图标只在绘制脚本改变后重新生成。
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
rm -rf build/MoleFeed.app
mv "$app" build/
echo "$PWD/build/MoleFeed.app ($(du -sh build/MoleFeed.app | cut -f1 | tr -d ' '))"
