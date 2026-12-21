#!/bin/bash
# Otomado をビルドして ~/Applications に入れ、起動する
set -euo pipefail
cd "$(dirname "$0")"

APP_ID="io.github.otomado"
DEST="$HOME/Applications/Otomado.app"

[ "$(uname)" = "Darwin" ] || { echo "macOS で実行してください。"; exit 1; }
IFS=. read -r major minor _ <<< "$(sw_vers -productVersion).0.0"
if [ "$major" -lt 14 ] || { [ "$major" -eq 14 ] && [ "$minor" -lt 2 ]; }; then
  echo "macOS 14.2 以降が必要です（現在: $(sw_vers -productVersion)）。"; exit 1
fi
if ! xcode-select -p >/dev/null 2>&1; then
  echo "Apple の開発ツールが必要です。表示される画面でインストールし、終わったらもう一度実行してください。"
  xcode-select --install || true
  exit 1
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
APP="$WORK/Otomado.app"
mkdir -p "$APP/Contents/MacOS"

echo "ビルド中…"
xcrun swiftc -O -swift-version 5 -target "$(uname -m)-apple-macosx14.2" main.swift -o "$APP/Contents/MacOS/Otomado"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>$APP_ID</string>
  <key>CFBundleName</key><string>Otomado</string>
  <key>CFBundleExecutable</key><string>Otomado</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.2</string>
  <key>LSUIElement</key><true/>
  <key>NSAudioCaptureUsageDescription</key><string>アプリごとに音量を変えるために使います。音声は保存も送信もしません。</string>
</dict></plist>
PLIST
codesign --force --sign - "$APP"

# 入れ替え。ビルドし直すと以前の許可が効かなくなるので、このアプリの分だけ取り直す
pkill -x Otomado 2>/dev/null && sleep 1 || true
tccutil reset AudioCapture "$APP_ID" >/dev/null 2>&1 || true
mkdir -p "$HOME/Applications"
rm -rf "$DEST"
ditto "$APP" "$DEST"
open "$DEST"
echo "完了しました。メニューバーのつまみ型アイコンをクリックしてください。"
