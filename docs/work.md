## How does Yawn work?

### Waking up

After pressing the Wake Mac shortcut on your iPhone or opening the Claude/ChatGPT app, your iPhone notifies Yawn's server, which tells the MacBook to wake up.

Yawn is able to wake up your MacBook because while a MacBook is asleep, its Wi-Fi chip is still on. Yawn keeps the connection to its server open, so your iPhone can wake up your MacBook at any time.

### Staying awake

Yawn is notified by Claude Code/Codex when agents start working, when they're done, and when your attention is needed. Yawn does not [send or save](Sources/YawnHook/main.swift) your chats or code.

Closing a MacBook's lid normally forces it to sleep. Yawn needs your password to install a small helper with admin access, which lets your agents keep working when your MacBook is closed.

### Sleeping

When all agents are done, Yawn waits 5 minutes in case you want to work on anything, then your closed MacBook goes to sleep.

## Heat and battery
Yawn lets your Mac sleep even if agents are working when it gets very hot, or when it's unplugged and at 20% battery. You can change these values in Settings.

Don't put your Mac in a bag while working as your Mac can get extremely hot.

## Telemetry
Once a day, Yawn sends its version number so I can see how many people use it. The first time, it also says that it's a new install.

You can turn this off in Settings with "Count this Mac".

## Yawn's server
Yawn has a server that is used so that your iPhone can wake up your Mac. All of the server's code is [in the repo](relay), and everything else works without it.

### What's sent to Yawn's server?
Your iPhone sends:
  - that you want your Mac to wake up
  - the time, a random number, an access token, and proof that it has the key

Your MacBook sends:
  - its battery and if it's charging
  - which agents are working
  - why it last slept, and if it has to go right back to sleep

[How all of this works](docs/relay-protocol.md)

### Server safety
The server can only pass on your iPhone's message. Keeping your Mac awake needs a key, which the server does not have or store.
