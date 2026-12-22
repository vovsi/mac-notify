#!/bin/bash
LABEL=local.mac-notify
"$HOME/Applications/MacNotify.app/Contents/MacOS/MacNotify" claude-remove 2>/dev/null
launchctl bootout "gui/$UID/$LABEL" 2>/dev/null
rm -f "$HOME/Library/LaunchAgents/$LABEL.plist"
rm -f "$HOME/Library/Application Support/MacNotify/config.json"
echo "Остановлено, токен удалён. MacNotify.app в ~/Applications можно удалить вручную."
