# yawn
## what is yawn?
yawn is a Mac app that wakes up your closed MacBook when you open Claude or ChatGPT on your iPhone, so you can keep vibe coding.

it also:
- keeps your MacBook awake while agents are working, even with the lid closed
- puts your MacBook to sleep once your agents are done
- lets you wake it up by pressing a button on your iPhone
## install
you can install yawn by going to [releases](https://github.com/starlit-sh/yawn/releases/latest) and installing the newest version. macOS will block it the first time you open yawn because I don't have a paid developer account.

you can go to **System Settings > Privacy & Security > Open Anyway** to be able to open yawn, then the app will guide you through setup.

you can also paste this into your terminal if you want to skip changing your settings. if Terminal says "Possible malware, Paste blocked", click "Paste Anyway".

```bash
curl -fsSL https://getyawn.dev/install | bash
```
## how does yawn work?
### staying awake
yawn is notified by Claude Code/Codex when agents start working, when they're done, and when your attention is needed. yawn does not [send or save](Sources/YawnHook/main.swift) your chats or code.

closing a MacBook's lid normally forces it to sleep. yawn needs your password once to let your agents keep working when your MacBook is closed.
### sleeping
when all agents are done, yawn waits 5 minutes in case you want to work on anything, then your closed MacBook goes to sleep.
### waking up
after pressing the yawn shortcut on your iPhone or opening the Claude/ChatGPT app, your iPhone notifies yawn's server, which tells the MacBook to wake up.

yawn is able to wake up your MacBook because while a MacBook is asleep, its Wi-Fi chip is still on. yawn keeps the connection to its server open, so the server can wake up your MacBook at any time.
## compatibility
yawn works with Codex and Claude Code. Antigravity support is planned in the future.

currently, yawn only works on MacBooks with macOS 14 or newer, with an M1 chip or newer.

your iPhone and MacBook must be signed in to the same Apple account.

your Mac needs to be on Wi-Fi, without a VPN or a network cable, for your iPhone to wake it up.

waking up your Mac by opening Claude/ChatGPT requires iOS 27 and macOS 27 or newer.
## heat and battery
yawn lets your Mac sleep even if agents are working when it gets very hot, or when it's unplugged and at 20% battery. you can change these values in Settings.

don't put your Mac in a bag while working as your Mac can get extremely hot.
## telemetry
once a day, yawn sends its version number so i can see how many people use it. the first time, it also says that it's a new install.

you can turn this off in Settings with "Count this Mac".
## yawn's server
yawn has a server that is used so that your iPhone can wake up your Mac. all of the server's code is in the repo, and everything else works without it.
**your chats, code, and files are never sent to the server.**
### what's sent to yawn's server?
your iPhone sends:
  - that you want your Mac to wake up
  - the time, a random number, an access token, and proof that it has the key

your MacBook sends:
  - its battery and if it's charging
  - which agents are working
  - why it last slept, and if it has to go right back to sleep

[how all of this works](docs/relay-protocol.md)
### server safety
the only thing the server can do is tell your Mac to wake up, and waking up your Mac needs a key, which the server does not have or store.
## your own server
if you don't want to use my server, you can run your own. it's free, and you need a Cloudflare account and a GitHub account.

1. press the button below and follow Cloudflare's steps
2. copy the address of your new server
3. in yawn, go to Settings > "Use your own server…" and paste it
4. add Wake Mac to your iPhone again

your server doesn't update itself when i change yawn's server.

[![Deploy to Cloudflare](https://deploy.workers.cloudflare.com/button)](https://deploy.workers.cloudflare.com/?url=https://github.com/starlit-sh/yawn/tree/main/relay)
