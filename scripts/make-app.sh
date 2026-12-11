#!/usr/bin/env bash
# 把 release 可执行文件包装成可运行的 Afterglow.app（ad-hoc 签名）。
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/Afterglow.app"
BIN="$ROOT/.build/release/Afterglow"

[ -x "$BIN" ] || { echo "缺少 release 二进制，请先 swift build -c release"; exit 1; }

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Afterglow"

# 由 1024 主图生成 10 档 icns，必须在 codesign 前完成（资源须纳入签名）
ICON_SRC="$ROOT/assets/AppIcon.png"
ICONSET="$ROOT/.build/Afterglow.iconset"
rm -rf "$ICONSET"; mkdir -p "$ICONSET"
while read -r sz out; do
  if [ "$sz" = 1024 ]; then cp "$ICON_SRC" "$ICONSET/$out";
  else sips -z "$sz" "$sz" "$ICON_SRC" --out "$ICONSET/$out" >/dev/null; fi
done <<'SIZES'
16 icon_16x16.png
32 icon_16x16@2x.png
32 icon_32x32.png
64 icon_32x32@2x.png
128 icon_128x128.png
256 icon_128x128@2x.png
256 icon_256x256.png
512 icon_256x256@2x.png
512 icon_512x512.png
1024 icon_512x512@2x.png
SIZES
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
rm -rf "$ICONSET"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key><string>zh_CN</string>
    <key>CFBundleExecutable</key><string>Afterglow</string>
    <key>CFBundleIdentifier</key><string>com.afterglow.mac</string>
    <key>CFBundleName</key><string>余光 Afterglow</string>
    <key>CFBundleDisplayName</key><string>余光 Afterglow</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundleShortVersionString</key><string>0.7.2</string>
    <key>CFBundleVersion</key><string>0.7.2</string>
    <key>LSMinimumSystemVersion</key><string>12.0</string>
    <key>LSUIElement</key><true/>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSHumanReadableCopyright</key><string>余光 Afterglow — 不打扰的打字陪伴</string>
</dict>
</plist>
PLIST

plutil -lint "$APP/Contents/Info.plist"
codesign --force --deep --sign - "$APP"
xattr -cr "$APP" 2>/dev/null || true
echo "✅ 已生成 $APP"
