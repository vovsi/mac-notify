#!/bin/bash
LABEL=local.file-notify
launchctl bootout "gui/$UID/$LABEL" 2>/dev/null
rm -f "$HOME/Library/LaunchAgents/$LABEL.plist"
rm -f "$HOME/Library/Application Support/FileNotify/config.json"
echo "Остановлено, токен удалён. FileNotify.app в ~/Applications можно удалить вручную."
