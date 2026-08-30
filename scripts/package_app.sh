#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/dist/Multi-ASR.app"
MACOS="$APP/Contents/MacOS"

DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
  swift build --package-path "$ROOT/app" --configuration release --disable-sandbox --jobs 1
mkdir -p "$MACOS"
cp -f "$ROOT/app/.build/release/Multi-ASR" "$MACOS/Multi-ASR"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleDevelopmentRegion</key><string>zh_CN</string>
  <key>CFBundleExecutable</key><string>Multi-ASR</string>
  <key>CFBundleIdentifier</key><string>local.multi-asr.app</string>
  <key>CFBundleName</key><string>Multi-ASR</string>
  <key>CFBundleDisplayName</key><string>Multi-ASR</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>26.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSMicrophoneUsageDescription</key><string>Multi-ASR 使用麦克风在本机进行近实时语音转录，音频不会上传到云端。</string>
</dict></plist>
PLIST
REVISION="$(git -C "$ROOT" rev-parse --short=12 HEAD)"
/usr/libexec/PlistBuddy -c "Add :MultiASRSourceRevision string $REVISION" "$APP/Contents/Info.plist"
codesign --force --deep --sign - "$APP"
echo "$APP"
