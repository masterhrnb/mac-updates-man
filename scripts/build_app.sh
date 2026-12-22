#!/bin/bash
# ソースからアプリ(build/ToolLedger.app)を組み立てる。
#   ./scripts/build_app.sh          組み立てるだけ
#   ./scripts/build_app.sh --open   組み立てて開く
#   ./scripts/build_app.sh --install  「アプリケーション」フォルダに入れて開く
set -euo pipefail
cd "$(dirname "$0")/.."

if ! xcrun --find swift >/dev/null 2>&1; then
  echo "Swiftが見つかりません。先に xcode-select --install を実行してください。" >&2
  exit 1
fi

VERSION="0.2.0"
APP="build/ToolLedger.app"

echo "組み立てています(初回は数分かかります)…"
swift build -c release --product ToolLedgerApp
BIN="$(swift build -c release --show-bin-path)"

# 前に組み立てた分だけを作り直す
rm -rf build/ToolLedger.app build/AppIcon.iconset
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/ja.lproj"
cp "$BIN/ToolLedgerApp" "$APP/Contents/MacOS/ToolLedger"

if swift scripts/make_icon.swift build/AppIcon.iconset && iconutil -c icns build/AppIcon.iconset -o "$APP/Contents/Resources/AppIcon.icns"; then
  :
else
  echo "アイコンを作れませんでした。アイコンなしで続けます。" >&2
fi

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key><string>ja</string>
  <key>CFBundleExecutable</key><string>ToolLedger</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleIdentifier</key><string>local.toolledger.app</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>ToolLedger</string>
  <key>CFBundleDisplayName</key><string>ToolLedger</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${VERSION}</string>
  <key>CFBundleVersion</key><string>${VERSION}</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
  <key>LSHasLocalizedDisplayName</key><true/>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
</dict>
</plist>
PLIST
cat > "$APP/Contents/Resources/ja.lproj/InfoPlist.strings" <<'STRINGS'
"CFBundleDisplayName" = "ツール台帳";
"CFBundleName" = "ツール台帳";
STRINGS

codesign --force --sign - "$APP"
echo "できました: $PWD/$APP"
case "${1:-}" in
  --open) open "$APP" ;;
  --install)
    # 開いたままだと古い版が動き続けるので、先に閉じる
    osascript -e 'if application id "local.toolledger.app" is running then tell application id "local.toolledger.app" to quit' >/dev/null 2>&1 || true
    rm -rf /Applications/ToolLedger.app
    ditto "$APP" /Applications/ToolLedger.app
    echo "「アプリケーション」に入れました"
    open /Applications/ToolLedger.app
    ;;
esac
