#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")"
case "$#:${1-}" in
    0:) profile=release; set -- --release ;;
    1:--debug) profile=debug; set -- ;;
    *) echo "用法：$0 [--debug]" >&2; exit 2 ;;
esac

name="星巡音乐"
identifier=com.xingxun.music
dist="$(dirname "$PWD")/dist"
app="$dist/$name.app"
if [[ -L "$dist" || -L "$app" ]] || {
    [[ -e "$app" ]] && [[ "$(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist" 2>/dev/null)" != "$identifier" ]]
}; then
    echo "输出目录是符号链接，或已有同名的其他应用，已取消打包。" >&2
    exit 1
fi

cargo build --locked "$@" --target-dir target
package=$(cargo pkgid --locked)
version=${package##*[#@]}

mkdir -p "$dist"
work=$(mktemp -d "$dist/.xingxun-music.XXXXXXXX")
cleanup() {
    if [[ -d "$work/previous.app" && ! -e "$app" ]]; then
        mv "$work/previous.app" "$app" || return 1
    fi
    rm -r "$work"
}
trap cleanup EXIT

contents="$work/$name.app/Contents"
icons="$work/AppIcon.iconset"
mkdir -p "$contents/MacOS" "$contents/Resources" "$icons"
install -m 755 "target/$profile/xingxun-music" "$contents/MacOS/xingxun-music"
install -m 644 Spleeter-LICENSE "$contents/Resources/Spleeter-LICENSE"
install -m 644 Hanconv-LICENSE "$contents/Resources/Hanconv-LICENSE"
for size in 16 32 128 256 512; do
    base="$icons/icon_${size}x${size}"
    sips -z "$size" "$size" ui/logo.png --out "$base.png" >/dev/null
    sips -z "$((2 * size))" "$((2 * size))" ui/logo.png --out "$base@2x.png" >/dev/null
done
iconutil -c icns "$icons" -o "$contents/Resources/AppIcon.icns"

cat > "$contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>$name</string>
    <key>CFBundleDisplayName</key><string>$name</string>
    <key>CFBundleIdentifier</key><string>$identifier</string>
    <key>CFBundleExecutable</key><string>xingxun-music</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleIconFile</key><string>AppIcon.icns</string>
    <key>CFBundleShortVersionString</key><string>$version</string>
    <key>CFBundleVersion</key><string>$version</string>
    <key>CFBundleDevelopmentRegion</key><string>zh_CN</string>
    <key>LSMinimumSystemVersion</key><string>13.0</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.music</string>
    <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
EOF
plutil -lint "$contents/Info.plist"
codesign --force --sign - "$work/$name.app"
codesign --verify --strict "$work/$name.app"

# 完整构建并验证后再替换已有应用，失败时由 cleanup 恢复。
if [[ -e "$app" ]]; then
    mv "$app" "$work/previous.app"
fi
mv "$work/$name.app" "$app"
echo "已生成 $app"
