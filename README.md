# mac-notify

A small macOS background app that sends you a Telegram message when files finish being copied, moved or deleted: what, how much, from where and to where.

```
Files

📋 Скопировано
📁 artists — 21 объект, 756 МБ
📄 update.bin — 9,5 МБ

Куда: 💾 Backup/music
Размер: 765 МБ (22 объекта)
```

- One message per Finder copy window, sent about 15 seconds after the whole copy finishes, not one per file.
- Copies made without a Finder copy window (by apps in the background, `cp`, instant copies on the same disk) are not reported.
- Separate messages for copied, moved, moved to Trash, restored from Trash, permanently deleted, and interrupted copies. Emptying the Trash is not reported.
- Watches your home folder and all writable external disks. Ejecting a disk is not reported.
- Event driven: it sleeps until macOS reports a file change.

Messages and installer prompts are in Russian.

## Requirements

- macOS (developed and tested on macOS 27, Apple silicon; other versions are untested)
- Xcode Command Line Tools: `xcode-select --install`
- A Telegram account

## Install

```bash
git clone https://github.com/vovsi/mac-notify.git
cd mac-notify
bash install.sh
```

The installer builds the app on your Mac and then walks you through:

1. **Bot token.** In Telegram open [@BotFather](https://t.me/BotFather), send `/newbot` and paste the token into the terminal. Input is hidden.
2. **Chat.** Send any message to your new bot, then confirm the chat in the terminal with `y`.
3. **Full Disk Access.** System Settings opens by itself. Turn on **MacNotify** under Privacy & Security → Full Disk Access. If it is not listed, drag it in from the Finder window that opens.

The terminal prints `✅ Работает.` when everything is running. The app starts automatically at login.

## Settings

Settings live in `~/Library/Application Support/MacNotify/config.json`, which the installer creates. See [config.example.json](config.example.json) for the format. Keep all keys except `watch`, which is optional.

| Key | Meaning |
| --- | --- |
| `token`, `chatId` | Telegram bot and chat, filled in by the installer |
| `watch` | Folders to watch. Leave it out for the home folder and all writable disks |
| `exclude` | Folders to ignore |
| `ignoreGitRepos` | Ignore copies and deletions inside git repositories (default `true`) |
| `minSizeBytes` | Skip operations smaller than this (default `0`) |

Apply changes:

```bash
launchctl kickstart -k gui/$UID/local.mac-notify
```

Connect a different bot or chat:

```bash
bash install.sh --reconfigure
```

## Update

```bash
git pull
bash install.sh
```

If the source changed, the app is rebuilt and macOS may drop its Full Disk Access. Turn MacNotify off and on again in System Settings; if that does not help, remove it with "−" and add `~/Applications/MacNotify.app` again.

## Uninstall

```bash
bash uninstall.sh
```

This stops the app and deletes the saved token. Then delete `~/Applications/MacNotify.app` and `~/Library/Application Support/MacNotify` by hand.

## Privacy

- File names, folder names and sizes are sent to Telegram. Nothing else leaves your Mac.
- The bot token is stored only in `config.json` on your Mac, readable by your user only. Never commit that file.

## Limitations

- `~/Library` (except iCloud Drive and other cloud folders), hidden files, `node_modules`, caches, and photo and music libraries are ignored.
- A Finder copy so short that its window closes almost at once can be missed.
- Two simultaneous Finder copies into the same folder are reported together, once both finish.

## Troubleshooting

The log is at `~/Library/Application Support/MacNotify/log.txt`. It contains no names of copied files.

- `no Full Disk Access`: grant access as described in step 3. The app retries every 15 seconds.
- `not configured`: run `bash install.sh --reconfigure`, or check that `config.json` is valid JSON.
