#!/bin/bash
# Usage: install.sh [--reconfigure]   |   install.sh --build-only <dir>
set -euo pipefail
cd "$(dirname "$0")"
LABEL=local.file-notify
SUPPORT="$HOME/Library/Application Support/FileNotify"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
DEST="$HOME/Applications"
[ "${1:-}" = "--build-only" ] && DEST="$2"
APP="$DEST/FileNotify.app"
BIN="$APP/Contents/MacOS/FileNotify"

if ! xcrun --find swiftc >/dev/null 2>&1; then
  echo "Нужны инструменты разработчика Apple. Выполните: xcode-select --install"
  exit 1
fi

# Rebuilding changes the signature and resets Full Disk Access, so build only when the source changed.
HASH=$(shasum -a 256 main.swift | cut -d' ' -f1)
if [ ! -x "$BIN" ] || [ "$(cat "$APP/Contents/Resources/source.sha" 2>/dev/null)" != "$HASH" ]; then
  mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
  xcrun swiftc -O main.swift -o "$BIN"
  cat > "$APP/Contents/Info.plist" <<P
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$LABEL</string>
<key>CFBundleName</key><string>FileNotify</string>
<key>CFBundleExecutable</key><string>FileNotify</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>LSUIElement</key><true/>
</dict></plist>
P
  echo "$HASH" > "$APP/Contents/Resources/source.sha"
  codesign --force --sign - "$APP"
fi
[ "${1:-}" = "--build-only" ] && exit 0

mkdir -p "$SUPPORT" "$HOME/Library/LaunchAgents"
# Keep the source and scripts next to the settings.
[ "$PWD" = "$SUPPORT" ] || cp main.swift install.sh uninstall.sh "$SUPPORT/"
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
<key>ProcessType</key><string>Background</string>
<key>StandardErrorPath</key><string>$SUPPORT/log.txt</string>
</dict></plist>
P
launchctl bootout "gui/$UID/$LABEL" 2>/dev/null && sleep 1 || true
: > "$SUPPORT/log.txt"
launchctl bootstrap "gui/$UID" "$PLIST"
sleep 3
if grep -q "no Full Disk Access" "$SUPPORT/log.txt"; then
  echo "Последний шаг: включите FileNotify в «Полный доступ к диску» (если его нет в списке, перетащите туда из открывшейся папки)."
  open -R "$APP"
  open "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles"
  echo "Жду разрешения…"
  for _ in $(seq 100); do
    grep -q "watching" "$SUPPORT/log.txt" && break
    sleep 3
  done
fi
if grep -q "watching" "$SUPPORT/log.txt"; then echo "✅ Работает."; else echo "Пока не запущено, смотрите: $SUPPORT/log.txt"; fi
