# Security

## Report a problem

Please don't open a public issue. Use "Report a vulnerability" in this repository's Security tab, so it stays private.

Say which versions of Yawn and macOS you have, and how to make it happen. Leave out your key: don't attach Wake Mac, a screenshot of its steps, `yawn-pairing.json`, or files from `~/Library/Application Support/Yawn`.

What counts: anything that lets somebody else wake or control your Mac, get your key, misuse the part of Yawn that runs as root, or get a changed Yawn installed. Only the newest version gets fixes.

## Don't share Wake Mac

The key to your Mac is inside the shortcut. Anyone who has the shortcut, a link to it or a picture of the key can:

- wake your Mac and keep it awake, on battery down to your limit
- see the battery, whether it's charging, which agents work and why it last slept
- pose as your Mac, so that your own wake requests don't reach it

They can't unlock your Mac, open or run anything on it, or read your files or chats.

If someone else might have it, open Yawn's Settings and click "Set up again" beside iPhone, then "Make a new key". The old Wake Mac stops working right away. Delete it and add the new one. If you lost the iPhone, remove it from your Apple Account first.

If setup showed you a QR code instead, the key isn't in the shortcut but in `yawn-pairing.json` in iCloud Drive > Shortcuts. Don't share that file either. "Make a new key" also puts the new key into this file, so the Wake Mac from the QR code keeps working.

## What the server sees

Yawn only uses this server for waking your Mac from the iPhone. The server never gets the key, so it can't make up a wake request.

- It sees your internet address, when your Mac is connected, when you wake it, and your Mac's answer: whether it stays awake, the battery, whether it's charging, which agents work, why it last slept, whether this was the first press of a new Wake Mac, and whether an earlier answer already said that it can't stay awake.
- It stores when your latest wakes came and the random number of each, and deletes all of this an hour after the last one. While your Mac can't be reached, it also stores that your iPhone was told so, and deletes that a week after your iPhone last asked. The server runs at Cloudflare, which can restore deleted data for up to 30 days.
- Yawn's server doesn't save your internet address. But Cloudflare keeps samples of the requests for up to 31 days, and the person who runs the server can look through them, also by internet address.
- A hacked server could hold back a wake request, deliver it later, or disturb your Mac's sleep.

It never gets your chats, code or passwords. The details are in [docs/relay-protocol.md](docs/relay-protocol.md).

On your Mac, Yawn doesn't open Claude Code's chat files. Of a chat, it only opens the small status file of each subagent, to see whether that subagent was stopped, is finished, or works in the background.
