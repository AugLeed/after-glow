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
    <key>CFBundleShortVersionString</key><string>0.4.0</string>
    <key>CFBundleVersion</key><string>0.4.0</string>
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
