<div align="center">
  <h1>Better Yawn</h1>
  <img src="design/readme/betteryawn.svg" width="40%" alt="Better Yawn logo">
  <br><br>
  <a href="#install"><img src="design/readme/install.svg" height="40" alt="Install"></a>&nbsp;
  <a href="https://github.com/mayiark/better-yawn/releases/latest"><img src="design/readme/release.svg" height="40" alt="Latest release"></a>&nbsp;
</div>

## What is Yawn?
Yawn is a Mac app that wakes up your closed MacBook when you open Claude or ChatGPT on your iPhone, so you can keep vibe coding.

## Requirements
- a MacBook with an M1 chip or newer, and macOS 15 or newer
- Codex or Claude Code (Antigravity support is planned)

To wake up your Mac from your iPhone:
- your iPhone and MacBook must be signed in to the same Apple Account
- your Mac needs to be on Wi-Fi, without a VPN or a network cable. Your iPhone can be anywhere

Waking up your Mac by opening Claude/ChatGPT requires iOS 27 and macOS 27 or newer.

## Install
1. Download the Yawn zip from [releases](https://github.com/mayiark/better-yawn/releases/latest), open it, and move Yawn to your Applications folder
2. Open Yawn. macOS will block it the first time since the app doesn't have the 100 dollar apple certificate.
3. Go to **System Settings > Privacy & Security > Open Anyway**, then the app will guide you through setup

You can also paste this into your terminal if you want to skip changing your settings:

```bash
curl -fsSL https://getyawn.dev/install | bash
```

<sub>If Terminal says "Possible malware, Paste blocked", click "Paste Anyway".</sub>

<br>

[How does Yawn Work?](docs/work.md)
**Your chats, code, and files are never sent to the server.**

<br>

## Your own server
If you don't want to use my server, you can run your own. It's free, and you need a Cloudflare account and a GitHub account.

1. Press the button below and follow Cloudflare's steps
2. Copy the address of your new server
3. In Yawn, go to Settings > "Use your own server…" and paste it
4. Add Wake Mac to your iPhone again

[![Deploy to Cloudflare](https://deploy.workers.cloudflare.com/button)](https://deploy.workers.cloudflare.com/?url=https://github.com/starlit-sh/yawn/tree/main/relay)

## Removing Yawn
Go to Settings > "Remove Yawn…", then delete the Wake Mac shortcut on your iPhone.

---

Made by [starlit.sh](https://starlit.sh), forked by [mayiar](https://mayiar.com)
This repo is temporary and will merge with the original later.
