#!/bin/sh
set -eu
cd "$(dirname "$0")/.."

export PATH="/opt/homebrew/bin:$HOME/.cargo/bin:$PATH"
export MACOSX_DEPLOYMENT_TARGET="14.0"

SWIFT_TARGET="$(uname -m)-apple-macosx14.0"
APP="${CONTROLFORGE_APP_DIR:-$PWD/target/棱影.app}"

echo "[1/5] 编译 Rust 核心静态库（目标 macOS 14.0+）..."
cargo build --release

echo "[2/5] 生成独立应用图标（PrismCap 奶油小黑猫）..."
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
ICON_WORK="$(mktemp -d "${TMPDIR:-/tmp}/controlforge-icon.XXXXXXXX")"
ICONSET="$ICON_WORK/AppIcon.iconset"
mkdir -p "$ICONSET"
if [ -f "$PWD/assets/prismcap-icon-1024.png" ]; then
    cp "$PWD/assets/prismcap-icon-1024.png" "$ICON_WORK/icon_1024.png"
else
    swift scripts/make-icon.swift "$ICON_WORK/icon_1024.png"
fi
for size in 16 32 128 256 512; do
    /usr/bin/sips --resampleHeightWidth "$size" "$size" "$ICON_WORK/icon_1024.png" --out "$ICONSET/icon_${size}x${size}.png" >/dev/null
    pixels=$((size * 2))
    /usr/bin/sips --resampleHeightWidth "$pixels" "$pixels" "$ICON_WORK/icon_1024.png" --out "$ICONSET/icon_${size}x${size}@2x.png" >/dev/null
done
/usr/bin/iconutil -c icns -o "$APP/Contents/Resources/AppIcon.icns" "$ICONSET"
rm -rf "$ICON_WORK"
if [ -f "$PWD/assets/prismcap-menubar.png" ]; then
    cp "$PWD/assets/prismcap-menubar.png" "$APP/Contents/Resources/MenuBarIcon.png"
fi
if [ -f "$PWD/assets/prismcap-menubar@2x.png" ]; then
    cp "$PWD/assets/prismcap-menubar@2x.png" "$APP/Contents/Resources/MenuBarIcon@2x.png"
fi
if [ -f "$PWD/assets/prismcap-cat-transparent.png" ]; then
    cp "$PWD/assets/prismcap-cat-transparent.png" "$APP/Contents/Resources/HeaderCatIcon.png"
fi

echo "[3/5] 编译并链接原生 Swift 控制中心..."
xcrun swiftc -O -j "$(sysctl -n hw.ncpu)" -swift-version 5 \
    -target "$SWIFT_TARGET" \
    -module-cache-path "$PWD/target/SwiftModuleCache" \
    -parse-as-library \
    -import-objc-header include/controlforge_core.h \
    target/release/libcontrolforge_core.a \
    -Xlinker -dead_strip \
    -framework AppKit \
    -framework SwiftUI \
    -framework Carbon \
    -framework ServiceManagement \
    -framework CoreAudio \
    -framework AudioToolbox \
    -framework CoreGraphics \
    -framework CoreImage \
    -framework CoreMedia \
    -framework ScreenCaptureKit \
    -framework Vision \
    -framework NaturalLanguage \
    -framework Speech \
    -framework AVFoundation \
    -framework QuartzCore \
    -framework UniformTypeIdentifiers \
    app/SystemHardware.swift \
    app/RegionSelector.swift \
    app/OcrAndPin.swift \
    app/CaptureAnalyzer.swift \
    app/BatchOrganizerWindow.swift \
    app/VoiceAnnotator.swift \
    app/VideoStudioWindow.swift \
    app/SystemAudioRecorder.swift \
    app/FloatingSupport.swift \
    app/RustBridge.swift \
    app/ControlPanelView.swift \
    app/ControlForgeApp.swift \
    -o "$APP/Contents/MacOS/ControlForge"

echo "[4/5] 写入 Info.plist..."
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
 <key>CFBundleExecutable</key><string>ControlForge</string>
 <key>CFBundleIdentifier</key><string>local.controlforge.app</string>
 <key>CFBundleName</key><string>棱影</string>
 <key>CFBundleDisplayName</key><string>棱影</string>
 <key>CFBundleIconFile</key><string>AppIcon</string>
 <key>CFBundlePackageType</key><string>APPL</string>
 <key>CFBundleShortVersionString</key><string>0.6.1</string>
 <key>CFBundleVersion</key><string>7</string>
 <key>LSMinimumSystemVersion</key><string>14.0</string>
 <key>LSUIElement</key><true/>
 <key>CFBundleDevelopmentRegion</key><string>zh_CN</string>
 <key>CFBundleLocalizations</key><array><string>zh_CN</string><string>en</string></array>
 <key>NSScreenCaptureUsageDescription</key><string>棱影（PrismCap）需要屏幕录制权限以提供防卡死录屏、系统声音内录与零动画极速截屏功能。</string>
 <key>NSMicrophoneUsageDescription</key><string>棱影（PrismCap）仅在开启同步录麦、点击口播批注或调整输入静音时访问麦克风。</string>
 <key>NSSpeechRecognitionUsageDescription</key><string>棱影（PrismCap）仅在你主动点击口播批注时使用本地语音识别将口播内容转为图片字幕，平时不进行任何后台监听。</string>
</dict>
</plist>
PLIST

plutil -lint "$APP/Contents/Info.plist" >/dev/null

echo "[5/5] 执行代码签名..."
SIGN_ID="${CONTROLFORGE_SIGN_IDENTITY:-}"
if [ -z "$SIGN_ID" ] && security find-identity -p codesigning 2>/dev/null | grep -q '"ControlForge Local Signer"'; then
    SIGN_ID="ControlForge Local Signer"
fi

if [ -n "$SIGN_ID" ]; then
    echo "使用本机固定代码签名证书: ${SIGN_ID}（升级不再掉权限）"
    codesign --force --deep --sign "$SIGN_ID" --timestamp=none --identifier local.controlforge.app "$APP"
else
    echo "未检测到本地固定证书，使用临时自签名（ad-hoc）"
    codesign --force --deep --sign - --timestamp=none --identifier local.controlforge.app "$APP"
fi

echo "构建完成: $APP"
