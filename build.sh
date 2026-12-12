#!/bin/zsh
# 构建「秒截」：swiftc 编译 + 打包成 .app + 签名
# 用法：./build.sh
set -e
cd "$(dirname "$0")"

APP="秒截.app"
BIN="clipcircle"
BUNDLE_ID="com.local.miaojie.clipcircle"

echo "→ 编译"
swiftc -O -swift-version 5 main.swift -o "$BIN"

echo "→ 打包"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>秒截</string>
    <key>CFBundleDisplayName</key><string>秒截</string>
    <key>CFBundleExecutable</key><string>ClipCircle</string>
    <key>CFBundleIdentifier</key><string>${BUNDLE_ID}</string>
    <key>CFBundleVersion</key><string>1.0</string>
    <key>CFBundleShortVersionString</key><string>1.0</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>LSMinimumSystemVersion</key><string>13.0</string>
    <key>LSUIElement</key><true/>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSScreenCaptureUsageDescription</key><string>用于随时保存刚刚过去的一小段画面</string>
</dict>
</plist>
PLIST
cp "$BIN" "$APP/Contents/MacOS/ClipCircle"

# 用固定的开发者证书签名：系统把「屏幕录制」权限记在签名身份上，
# 换签名就会被当成新 App、权限失效。没有证书则退回临时签名（ad-hoc）。
IDENTITY=$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development/{print $2; exit}')
if [[ -n "$IDENTITY" ]]; then
    echo "→ 签名（$IDENTITY）"
    codesign --force --deep --sign "$IDENTITY" --identifier "$BUNDLE_ID" "$APP"
else
    echo "→ 签名（ad-hoc，重新编译后需要重新授权屏幕录制）"
    codesign --force --sign - --identifier "$BUNDLE_ID" "$APP"
fi

echo "✅ 完成：$APP"
