# Contributing

You need an Apple Silicon Mac and Xcode 27. Xcode 27.1 needs macOS 26.6 or newer, only the finished app runs on macOS 14 too. Older Xcode versions aren't tested. `xcode-select -p` must show a folder in Xcode, not the Command Line Tools. Some tests also need Node 24 or newer.

## Build and try

    swift build
    YAWN_DEMO=1 swift run Yawn    # the demo: nothing real happens, your Mac and your agents' settings stay as they are
    scripts/make-app.sh           # the real app, in .build/package/Yawn.app

Of these, only `make-app.sh` downloads something: Sparkle, which installs updates. It checks that it's the right file.

The real app changes your Mac once you set it up: it goes into your agents' settings, opens at login and installs a part that runs as root. "Remove Yawn" in its Settings undoes that.

## Test

    scripts/swift-tests.sh                           # swift test, but also notices if a test program crashes. Needs Node
    node --test tests/*/*.test.mjs                   # the tools in tests/
    (cd iphone && python3 -m unittest test_shortcuts)

The server, the counter and the website also need Cloudflare's own test program, so run `npm ci` in `relay/` once:

    (cd relay && npm ci && npm test)
    node --test counter/test/counter.test.mjs
    node --test website/test/website.test.mjs

If you change something in `scripts/`:

    scripts/make-release.sh --test && scripts/test-check-app.sh .build/package/Yawn.app
    scripts/test-sign-update.sh
    scripts/test-install.sh

GitHub runs all of these on pull requests, except the tests that need Codex.

## Folders

- `Sources/Yawn`: the app. `Sources/YawnUI`: menu bar, setup and settings.
- `Sources/YawnCore`: the rules for when the Mac stays awake, with no side effects.
- `Sources/YawnAgents`: whether Claude Code or Codex is working. `Sources/YawnHook`: the small command they run to tell Yawn.
- `Sources/YawnPower`: keeps the Mac awake or lets it sleep. `Sources/YawnHelper`: the part of it that runs as root.
- `Sources/YawnMac`: what Yawn reads from macOS: lid, screen, battery, heat and network.
- `Sources/YawnCrash`: notices a crash, so that Yawn can be opened again.
- `Sources/YawnLink`: the connection to the server. `relay/`: the server. [docs/relay-protocol.md](docs/relay-protocol.md) says how they talk.
- `counter/`: a second server, which counts how many Macs use Yawn.
- `tests/`: the tests of the app, and tools for trying things on a real Mac. `docs/`: how the parts talk.
- `iphone/`: the iPhone shortcut. `website/`: the website. `design/`: the logo and pictures for installing. `scripts/`: packing, installing and releasing.

## Tests you can leave out

These check a real Mac by hand. Someone has to close the lid and wait, some need a server of your own or the password, and one takes many nights:
`tests/battery/battery.mjs`, `tests/lid/run.mjs`, `tests/server-wake/run.mjs` and `tests/sleep-keepalive/run.mjs`.
Each says at the top what it does. Their own `*.test.mjs` files run without any of that.

`scripts/make-app.sh && tests/update/run.sh` and `tests/update/again.sh` try updates with small stand-ins for Yawn. No lid needed.
If a press on the iPhone didn't wake your Mac, `node tests/phone/why.mjs` says why. It only reads macOS's logs.

## Pull requests

Keep them small, one change each, with a test if it can be tested. Leave your own logs, server address, Wake Mac shortcut and pairing file out.
