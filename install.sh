#!/bin/bash
# Usage: install.sh [--reconfigure]   |   install.sh --build-only <dir>
set -euo pipefail
cd "$(dirname "$0")"
LABEL=local.mac-notify
SOURCES="main.swift notices.swift ui.swift"
ICON=icon/AppIcon.icns
SUPPORT="$HOME/Library/Application Support/MacNotify"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
DEST="$HOME/Applications"
[ "${1:-}" = "--build-only" ] && DEST="$2"
APP="$DEST/MacNotify.app"
BIN="$APP/Contents/MacOS/MacNotify"

if ! xcrun --find swiftc >/dev/null 2>&1; then
  echo "Нужны инструменты разработчика Apple. Выполните: xcode-select --install"
  exit 1
fi

# Without a certificate, rebuilding resets Full Disk Access, so build only when the source changed.
HASH=$(cat $SOURCES $ICON | shasum -a 256 | cut -d' ' -f1)
if [ ! -x "$BIN" ] || [ "$(cat "$APP/Contents/Resources/source.sha" 2>/dev/null)" != "$HASH" ]; then
  mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
  xcrun swiftc -O $SOURCES -o "$BIN"
  cp "$ICON" "$APP/Contents/Resources/AppIcon.icns"
  cat > "$APP/Contents/Info.plist" <<P
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$LABEL</string>
<key>CFBundleName</key><string>MacNotify</string>
<key>CFBundleExecutable</key><string>MacNotify</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>LSUIElement</key><true/>
</dict></plist>
P
  echo "$HASH" > "$APP/Contents/Resources/source.sha"
  # With a certificate the signature stays the same after a rebuild, so macOS keeps Full Disk Access.
  IDENTITY=$(security find-identity -v -p codesigning | awk '$2 ~ /^[0-9A-F]{40}$/ {print $2; exit}')
  codesign --force --sign "${IDENTITY:--}" "$APP"
fi
[ "${1:-}" = "--build-only" ] && exit 0

# The app used to be called FileNotify: stop it and take over its settings.
OLD_LABEL=local.file-notify
OLD_SUPPORT="$HOME/Library/Application Support/FileNotify"
launchctl bootout "gui/$UID/$OLD_LABEL" 2>/dev/null || true
rm -f "$HOME/Library/LaunchAgents/$OLD_LABEL.plist"
if [ -d "$OLD_SUPPORT" ] && [ ! -e "$SUPPORT" ]; then
  FROM_OLD=0; [ "$PWD" = "$OLD_SUPPORT" ] && FROM_OLD=1
  mv "$OLD_SUPPORT" "$SUPPORT"
  if [ "$FROM_OLD" = 1 ]; then cd "$SUPPORT"; fi
fi
rm -rf "$DEST/FileNotify.app"

mkdir -p "$SUPPORT" "$HOME/Library/LaunchAgents"
# Keep the source and scripts next to the settings.
[ "$PWD" = "$SUPPORT" ] || { cp $SOURCES install.sh uninstall.sh "$SUPPORT/"; mkdir -p "$SUPPORT/icon"; cp "$ICON" "$SUPPORT/icon/"; }
if [ ! -f "$SUPPORT/config.json" ] || [ "${1:-}" = "--reconfigure" ]; then "$BIN" setup; fi

cat > "$PLIST" <<P
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>$LABEL</string>
<key>ProgramArguments</key><array><string>$BIN</string></array>
<key>RunAtLoad</key><true/>
<key>KeepAlive</key><true/>
<key>ThrottleInterval</key><integer>15</integer>
<key>StandardErrorPath</key><string>$SUPPORT/log.txt</string>
</dict></plist>
P
launchctl bootout "gui/$UID/$LABEL" 2>/dev/null && sleep 1 || true
: > "$SUPPORT/log.txt"
launchctl bootstrap "gui/$UID" "$PLIST"
sleep 3
if grep -q "no Full Disk Access" "$SUPPORT/log.txt"; then
  echo "Последний шаг: включите MacNotify в «Полный доступ к диску» (если его нет в списке, перетащите туда из открывшейся папки)."
  open -R "$APP"
  open "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles"
  echo "Жду разрешения…"
  for _ in $(seq 100); do
    grep -q "watching" "$SUPPORT/log.txt" && break
    sleep 3
  done
fi
if grep -q "watching" "$SUPPORT/log.txt"; then echo "✅ Работает."; else echo "Пока не запущено, смотрите: $SUPPORT/log.txt"; fi
