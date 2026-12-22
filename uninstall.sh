#!/bin/bash
LABEL=local.mac-notify
launchctl bootout "gui/$UID/$LABEL" 2>/dev/null
rm -f "$HOME/Library/LaunchAgents/$LABEL.plist"
rm -f "$HOME/Library/Application Support/MacNotify/config.json"
echo "Остановлено, токен удалён. MacNotify.app в ~/Applications можно удалить вручную."
