# Superhuman Open Notifier

A small macOS background app that posts a notification whenever someone opens an email you sent with [Superhuman](https://superhuman.com) read statuses on:

> **Jane Doe opened your email**\
> Re: Quick question\
> Work

It reads the "recent opens" feed that the Superhuman desktop app already keeps on your Mac. It never writes to Superhuman's data, talks to no servers, and has no dependencies beyond what ships with macOS.

Not affiliated with or endorsed by Superhuman.

**Status: complete.** No new features are planned. It relies on Superhuman's undocumented local storage, so the only expected changes are fixes if a Superhuman update breaks it.

## Requirements

- macOS 13 or later
- The Superhuman desktop app, signed in and running (opens only reach your Mac while it syncs)
- To build from source: Xcode Command Line Tools (`xcode-select --install`)

## Install

```sh
curl -fsSL https://raw.githubusercontent.com/KishanBagaria/superhuman-open-notifier/main/install.sh | bash
```

This downloads the latest release, copies it to `~/Applications`, and adds a login item (a LaunchAgent) that keeps it running. Allow notifications when macOS asks, or in **System Settings → Notifications → Superhuman Open Notifier**.

The icon, the Superhuman Mail logo, is downloaded from superhuman.com at build time; it isn't included in this repo.

To build from source instead:

```sh
git clone https://github.com/KishanBagaria/superhuman-open-notifier.git
cd superhuman-open-notifier
./install.sh
```

Run either command again to update.

The first run records your existing opens silently; you're only notified about new ones.

Check that notifications work:

```sh
~/Applications/Superhuman\ Open\ Notifier.app/Contents/MacOS/SuperhumanOpenNotifier --test
```

## Configure (optional)

By default every Superhuman account on the Mac is watched. To pick accounts, name them in notifications, or change the backup poll interval, create `~/Library/Application Support/Superhuman Open Notifier/config.json`:

```json
{
  "accounts": [
    { "email": "you@gmail.com", "label": "Personal" },
    { "email": "you@company.com", "label": "Work" }
  ],
  "pollIntervalMinutes": 10
}
```

Use the email address Superhuman shows for the account. To see which accounts it finds and their current opens:

```sh
~/Applications/Superhuman\ Open\ Notifier.app/Contents/MacOS/SuperhumanOpenNotifier --list
```

Restart after changing the config:

```sh
launchctl kickstart -k gui/$(id -u)/com.kishanbagaria.superhuman-open-notifier
```

## Uninstall

```sh
curl -fsSL https://raw.githubusercontent.com/KishanBagaria/superhuman-open-notifier/main/uninstall.sh | bash
```

State and config stay in `~/Library/Application Support/Superhuman Open Notifier`; delete that folder to remove them too.

## How it works

- Superhuman stores one SQLite database per account under `~/Library/Application Support/Superhuman/File System/`, in a pool of numbered "slot" files. Each slot starts with a 4 KB header holding the file's name (`/you@example.com.sqlite3`), followed by its data. Slots get reused, so the app finds each database by that name and re-checks the name before every read.
- `Sources/OffsetVFS.c` is a tiny read-only SQLite VFS that skips the header, so the database is read in place without copying it.
- Superhuman doesn't lock these files, so a read could catch it mid-write. The app skips reads while the account's rollback journal is active, and retries if the database changed during the read.
- Opens live in the `activity_feed` table: one row per thread and opener, with the time of the latest open. A new row or a newer time means a new open. Rows older than the app's previous check (less a day for late syncs) are recorded without notifying, so history that reappears after a re-sync doesn't trigger notifications.
- The app watches the database files for writes (checking at most every 5 seconds) and also polls every 10 minutes as a backup.
- Names come from the email thread's participants, then Superhuman's contacts. Opens Superhuman can't attribute (e.g. forwarded emails) show as "Someone".
- Recent opens it has already seen are kept in `state.json` next to the config. Logs go to `~/Library/Logs/SuperhumanOpenNotifier.log`.

If notifications stop, check the log for read errors.

## License

[MIT](LICENSE)
