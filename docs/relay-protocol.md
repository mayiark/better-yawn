# Relay protocol, version 1

The single source of truth for the iPhone, the relay and the Mac. Change this file first, then the code.

## Secrets

| Name | Who has it | What it does |
|---|---|---|
| `K`, wake key | iPhone and Mac, and whoever can read the shortcut or the pairing file | Proves a message is genuine. Never sent to the relay. |
| `R`, relay pass | the same, and the relay | Lets the relay drop junk before it can wake the Mac. |

Both are 32 random bytes, written as 64 lowercase hex characters and always used as that text.
Each Mac makes its own `K` and `R`. One relay serves many Macs: it turns `R` into a private name, `sha256hex("yawn-id\n" + R)`, and each name gets its own object. `R` itself is never stored, and there is no sign-up.
Nobody can reach another Mac's object without its `R`.

## How the iPhone gets them

Normally the Mac app makes Wake Mac itself, with the server's address, `K` and `R` inside, and opens it in Shortcuts on the Mac. The user adds it there, and iCloud brings it to every device with the same Apple Account where iCloud Sync is on in Shortcuts. Apple could read it there, unless Advanced Data Protection is on. macOS signs it with `shortcuts sign --mode people-who-know-me`, which works on the Mac alone; the other mode, `anyone`, sends the shortcut to Apple. The file is deleted as soon as the shortcut was added or setup ends. Whoever the user shares this shortcut with has both secrets. Another server or new secrets need a new shortcut.

If iCloud doesn't bring it, setup makes the same shortcut again and opens macOS's AirDrop window with it, where the user picks the iPhone. So it goes straight to that device, with both secrets inside, and the file on the Mac is deleted once that window is closed. If the file was sent, it can stay about 90 seconds longer, because macOS may still be reading it.

If that doesn't work either, setup shows a code for a shared Wake Mac without any secrets, and that one reads the pairing file.

## Pairing file

Only for the shared Wake Mac. The Mac app writes `yawn-pairing.json` to the Shortcuts folder in iCloud Drive, and the shortcut reads it from there:

    {"v":1,"url":"https://<relay>","key":"<K>","pass":"<R>","region":"","lane":"main"}

Both secrets are readable in it. iCloud Drive brings it to every device with the same Apple Account, and Apple could read it too, unless Advanced Data Protection is on.

## Proof

`sha256hex(s)` is the lowercase hex SHA-256 of the UTF-8 text `s`; `+` joins text.

    proof(K, m) = sha256hex(K + sha256hex(K + m))

A nested hash is used instead of HMAC because Apple Shortcuts can hash text but has no HMAC action.
Compare proofs in constant time.

- Request text: `yawn1\n<type>\n<ts>\n<nonce>\n<lane>`
- Reply text: `yawn1-reply\n<nonce>\n<body>`, where `body` is the exact reply string

`ts` is Unix time in whole seconds. `nonce` is 32 lowercase hex characters, new for every message.
`lane` matches `[a-z0-9-]{1,32}`; the normal lane is `main`.

A Wake Mac made by the Mac app marks every press by hand, unless the iPhone's iOS is clearly older than 27: `nonce = h + first 16 characters of proof(K, "yawn1-by-hand\n" + h)`, where `h` is 16 random hex characters. In every other nonce all 32 are random: when the automation ran it, on an older iOS, and in the shared Wake Mac. So setup doesn't take a press for the automation, and only the first marked press opens the iPhone's list of automations, see "The Mac's answer". Without the mark, a first press during setup means that the iPhone has no such automation, and setup is done. The Mac also stays awake for longer after a tap than after opening an app: once a mark has arrived, every wake without one counts as opening an app, and until then as a tap. A nonce without the mark wakes the Mac just the same. The proof covers the nonce, so nobody can change this on the way. The random characters come from a hash with `K` in it. So without `K` nobody can make the mark, or tell a nonce with it from one without. On a Mac, this Wake Mac sends nothing.

## HTTP

Every endpoint except `GET /` needs `Authorization: Bearer <R>`. Secrets never go in a path or query string.
`region` is optional: one of Cloudflare's location hints (`wnam`, `enam`, `sam`, `weur`, `eeur`, `apac`, `apac-ne`, `apac-se`, `oc`, `afr`, `me`). Left out or empty, the object is placed near whoever connects first. Each region is its own object, and so is no region, so the iPhone and the Mac must use the same one.

- `GET /`: plain text, so people can see the relay is up. The first line is always `Yawn relay`.
- `GET /mac?lane=&region=`: WebSocket upgrade for the Mac. A new socket on a lane replaces the old one, which is closed with code 4000. Requests still waiting on that lane are sent again on the new one.
- `POST /send?region=`: body `{"v":1,"type","ts","nonce","lane","proof"}`, at most 1 KB.
- `POST /rounds`, `GET /rounds`: timed test wakes and their results. `GET /time?region=`: `{"now":<ms>}`, the object's clock. Both only when `TEST_MODE` is `"1"`; it is off unless a deploy turns it on, and the public server (`scripts/wake-server.jsonc`) ignores it.

`type` is always `wake`. Anything else is refused, by the relay and by the Mac.
The relay refuses a `ts` more than 60 s off, a repeated `nonce`, and more than 6 messages a minute or 60 an hour. When the Mac isn't connected, a message doesn't count towards the limits, and nothing is saved except what "Said once" below describes.
It then forwards the message and holds the request for up to 20 s while it waits for the Mac's reply.

A connection can die without the relay noticing. So if the Mac connects while a request is waiting, the relay sends that request again on the new connection at once, exactly as before, `forwarded` included. This doesn't make the wait longer and doesn't count towards the limits. The first reply with the right nonce is the answer, whether it comes on the new connection or late on the old one. The waiting request is only kept with the open line to the iPhone, never in storage, and is gone once it is answered or the 20 s are over. Meanwhile the object can sleep. If the iPhone hangs up, the wait still goes on, so that a Mac that is just reconnecting gets the wake. If the Mac isn't connected when the request arrives, the answer is still `mac_not_connected` at once.

Success:

    {"ok":true,"reply":{"nonce","body","proof"},"t":{"received":<ms>,"forwarded":<ms>,"replied":<ms>}}

Failure: `{"ok":false,"error":"<code>","t":{...}}` with a code of `unauthorized`, `bad_request`, `stale`, `replayed`, `rate_limited`, `mac_not_connected` or `mac_timeout`. Before a message gets that far it can also be `not_found` (404, no such address, or test mode is off), `too_big` (413, over 32 KB; a message over 1 KB is a `bad_request`) or `unavailable` (503, the object didn't answer: try again later). An error can come without `t`.

Before anything reaches a Mac's object, the front door also refuses more than 60 presses and 60 other requests a minute from one internet address (an IPv6 /64 counts as one), more than 600 requests from one IPv6 /48, and more than 30 with one pass, connecting included. All of these answer `rate_limited`. Cloudflare counts them roughly, and separately in each of its locations.

### Said once

`mac_not_connected` and `mac_timeout` also carry `"again":true` if the iPhone has already heard one of the two since the Mac last answered a message or was back for a while. Wake Mac's automation then shows nothing, so a Mac that is off is said once, not each time Claude or ChatGPT is opened. A press by hand always says why. It counts as heard too, and the relay isn't told which of the two it was. An answer ends this, and so does a connection on which the Mac was there for 10 minutes since the iPhone was told, going by its last `yawn-ping`. A shorter one doesn't, because a closed Mac in a bag may find a network for a few seconds. After an answer, a failure less than 10 minutes after the last one that was said still counts as the same, for a Mac on bad Wi-Fi. A relay that doesn't know `again` leaves it out, and the automation says it each time.

The Mac's own answer, see below, has `again` (true) as well: when `awake` is false and an earlier answer said so already, with none in between that said the Mac stays awake. It is also left out again once the lid was opened or the limit was over. The automation shows a notification for the first one and nothing for the others. A press by hand always says it and counts as heard. The Mac remembers this.

For this the relay keeps the lane, when the iPhone was told, when it last asked, to the day, and whether the Mac has answered or was back since. Only for one lane, the latest. It is deleted with everything else an hour after the last wake if the Mac has answered or was back since, and otherwise a week after the iPhone last asked.

## WebSocket messages, JSON text

Relay to Mac:
- `{"t":"msg","type","ts","nonce","lane","proof","forwarded":<ms>}`
- `{"t":"poke","id":"<text>","forwarded":<ms>}`: a timed test wake. Test mode only.

Mac to relay:
- `{"t":"reply","nonce","body","proof"}`
- `{"t":"ack","id":"<text>"}`: the answer to a poke. Test mode only.
- the exact text `yawn-ping`: answered with `yawn-pong` without waking the object

The relay never sends anything unprompted, because any packet can wake the Mac. Sending a waiting request again only happens when the Mac itself has just connected.

## The Mac's checks

The Mac ignores a message unless the type is allowed, the proof matches, `ts` is within 60 s and the nonce is new.
After a wake its clock may be briefly wrong, so it judges `ts` against `forwarded` as well as its own clock and accepts if either is within 60 s.
Right after pairing, or if it lost what it had saved, the Mac has no newest `ts` to compare with yet, so only its own clock counts. If that is more than a minute fast then, it ignores every press until its clock is right.
`forwarded` comes from the relay and could be a lie, so the Mac also keeps the newest `ts` it has accepted. It refuses any message 60 s or more older than that, and any nonce it has already seen within that minute. Both must survive a restart of the app. The relay may send the same message twice, so a repeat is normal: for a minute the Mac gives an exact repeat the same answer again, without counting it as another wake. After that it ignores it. One limit remains: a dishonest relay can hold back a genuine wake and deliver it hours later, if the Mac has accepted nothing newer since.
The Mac may send at most 20 messages a minute; the relay closes a connection that sends more (code 4008). If more than 60 come anyway, the relay hangs up on every connection of that Mac without a goodbye. `yawn-ping` doesn't count. An error page that isn't JSON must be treated as "try again later", waiting longer each time.

Anything that arrives can wake a closed Mac. So after more than 100 useless arrivals in an hour, hang-ups and a `yawn-pong` that comes during sleep included, the Mac stays away from the relay for 5 to 6 minutes.

## The Mac's answer

A `wake` keeps the Mac awake for the usual time, or starts that time again if it was awake already.
`body` is a JSON string with only: `awake` (bool, false if a limit like a low battery sends the Mac back to sleep), `battery` (0-100), `charging` (bool), `agents` (list of `claude`, `codex`), `lastSleep` (`agentsDone`, `batteryFloor`, `heat`, `turnedOff`, `yawnFailed`, `choseSleep`, or left out when unknown). More reasons may be added, so ignore one you don't know.
It also has `first` (true) in the answer to the first press with the mark that comes while setup waits for one, since the Mac app made a Wake Mac. The shortcut then opens the iPhone's list of automations, where the switch is, instead of the pop-up. Every later answer leaves it out, except when the relay asks for the same one again. The Mac remembers this, so no time limit is needed. If the first answer gets lost, setup on the Mac says how to get to the list as soon as the next press arrives. The relay can read it, so it learns that somebody has just set up an iPhone with iOS 27 or newer.

## What the server stores and sees

- **Stored**, under the Mac's private name: when its latest wakes came, at most 60, and their nonces. It is deleted an hour after the last wake. And while the Mac can't be reached, that the iPhone was told so, see "Said once". That goes a week after the iPhone last asked. Cloudflare keeps a history of such storage for up to 30 days, so it may still be possible to bring it back.
- **Seen in passing**, but not stored or logged by Yawn: the pass, the internet address, what iOS adds to a request by itself, such as its version, whether the Mac is connected, the wake, and the Mac's answer in readable form. An object never gets the pass or the address. While a wake waits for its answer, at most 20 s, it stays with the open line to the iPhone.
- **In test mode** it also stores the planned wakes and when connections opened and closed, for a day.
- Cloudflare carries the traffic and sees what any host sees. For a domain of one's own, like Yawn's, it also [keeps samples of the requests](https://developers.cloudflare.com/waf/analytics/security-analytics/) for up to 31 days. Whoever runs the server can look through those, also by internet address, gets totals such as the number of requests, and could watch requests live or change the code. That's why `K` never goes there.

## What a stranger could do

- With both secrets, which are in the shortcut or in the pairing file in iCloud Drive: wake the Mac, keep it awake by pressing again and again (on battery down to the limit), and read its answers. They can also pose as the Mac, so that real presses don't arrive and the iPhone gets a false answer. No message runs, opens, reads or unlocks anything. New secrets shut out somebody with an old copy, but not somebody who can still open that Apple Account's shortcuts and iCloud Drive. Whoever can change the shortcut or the file can also send the iPhone to another server.
- With only the pass: pose as the Mac and catch a `wake`, use up the limits so that real ones are refused, make the automation say once more, or not at all, that the Mac can't be reached, or briefly disturb the Mac's sleep with junk and by taking over its connection. The limits above and the Mac's own break slow this down, and new secrets end it.
- As a dishonest relay: the same without limits, and read the answers.
- Neither can make a `wake` up or change one, because each needs its own proof made with `K`. An old one works again only if somebody also sets the Mac's clock back by more than an hour.
- Without any secret, but with the same internet address as the iPhone, as in a café, a dormitory or some mobile networks: send so many requests that presses from there are refused with `rate_limited`, or a Mac there can't connect again. A Mac that is connected stays connected. It ends about a minute after they stop, and they can't wake or read anything.

## Test vector

    K    = 000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f
    m    = yawn1\nwake\n1800000000\n00112233445566778899aabbccddeeff\nmain
    proof = f94de39d212a14ab187a54c6024e4ce9b77298f277519ca025c53ba6564b220d

A nonce with the mark of a press by hand, with the same `K`: `001122334455667719f78713f088aa88`
