// What the relay does for one Mac, with no Cloudflare code in it so it can be tested anywhere.
// platform: { get(key), put(key, value), clear(), setAlarm(ms), connected(lane), send(lane, text) -> boolean, now(), testMode }
import { LANE, WINDOW, parseRequest } from "./protocol.js";

const PER_MINUTE = 6;
const PER_HOUR = 60;
const FROM_MAC_PER_MINUTE = 20;
const MAX_ROUNDS = 200;
const MAX_EVENTS = 200;
const DAY = 24 * 3600_000;

export class RelayCore {
  constructor(platform, replyWait = 20_000) {
    this.p = platform;
    this.replyWait = replyWait;
    this.waiting = new Map();
    this.fromMacTimes = [];
    // Everything is deleted after this long without use, so made-up passes leave nothing behind.
    this.keep = platform.testMode ? DAY : 3600_000;
  }

  async send(text) {
    const received = this.p.now();
    const fail = (status, error, t = { received }) => ({ status, body: { ok: false, error, t } });
    const m = parseRequest(text);
    if (!m) return fail(400, "bad_request");
    if (Math.abs(received / 1000 - m.ts) > WINDOW) return fail(403, "stale");

    // Checked before anything is saved: no Mac, no storage, and presses while it is offline don't use up the limit.
    if (!this.p.connected(m.lane)) return fail(503, "mac_not_connected");

    const guard = (await this.p.get("guard")) || { nonces: [], times: [] };
    guard.nonces = guard.nonces.filter(([, at]) => received - at < 3 * WINDOW * 1000);
    guard.times = guard.times.filter((at) => received - at < 3600_000);
    if (guard.nonces.some(([nonce]) => nonce === m.nonce)) return fail(403, "replayed");
    // Every type counts the same, because any packet can wake the Mac.
    const lastMinute = guard.times.filter((at) => received - at < 60_000).length;
    if (lastMinute >= PER_MINUTE || guard.times.length >= PER_HOUR) return fail(429, "rate_limited");
    guard.times.push(received);
    guard.nonces.push([m.nonce, received]);
    await this.p.put("guard", guard);
    await this.schedule();

    const forwarded = this.p.now();
    const message = JSON.stringify({ t: "msg", ...m, forwarded });
    let timer;
    const answer = new Promise((resolve) => {
      this.waiting.set(m.nonce, { lane: m.lane, message, resolve });
      timer = setTimeout(() => resolve(null), this.replyWait);
    });
    try {
      if (!this.p.send(m.lane, message)) return fail(503, "mac_not_connected");
      const reply = await answer;
      const t = { received, forwarded, replied: this.p.now() };
      return reply ? { status: 200, body: { ok: true, reply, t } } : fail(504, "mac_timeout", t);
    } finally {
      clearTimeout(timer);
      this.waiting.delete(m.nonce);
    }
  }

  // The Mac has a new connection. The old one may have died without anyone noticing, so whatever is still waiting
  // is sent again, unchanged. The Mac ignores what it already had, and the answer may come on either connection.
  macConnected(lane) {
    for (const w of this.waiting.values()) if (w.lane === lane) this.p.send(lane, w.message);
  }

  // Returns false when the sender is flooding and should be cut off.
  async fromMac(lane, text) {
    const now = this.p.now();
    this.fromMacTimes = this.fromMacTimes.filter((at) => now - at < 60_000);
    if (this.fromMacTimes.push(now) > FROM_MAC_PER_MINUTE) return false;
    if (typeof text !== "string" || text.length > 2048) return true;
    let m;
    try { m = JSON.parse(text); } catch { return true; }
    if (m?.t === "reply" && [m.nonce, m.body, m.proof].every((x) => typeof x === "string")) {
      this.waiting.get(m.nonce)?.resolve({ nonce: m.nonce, body: m.body, proof: m.proof });
    }
    if (m?.t === "ack" && this.p.testMode) {
      const replied = this.p.now();
      const rounds = (await this.p.get("rounds")) || [];
      const round = rounds.find((r) => r.id === m.id && r.lane === lane && !r.replied);
      if (round) {
        round.replied = replied;
        await this.p.put("rounds", rounds);
      }
    }
    return true;
  }

  // The next alarm: a planned test wake if there is one, otherwise the clean-up.
  async schedule() {
    const next = this.p.testMode && ((await this.p.get("rounds")) || []).find((r) => !r.forwarded);
    await this.p.setAlarm(next ? next.at : this.p.now() + this.keep);
  }

  // Test only: [{ id, lane, at }], sent by alarm() when their time comes.
  async plan(text) {
    if (!this.p.testMode) return { status: 404, body: { ok: false, error: "not_found" } };
    const now = this.p.now();
    let list;
    try { list = JSON.parse(text); } catch { list = null; }
    const good = Array.isArray(list) && list.length > 0 && list.length <= MAX_ROUNDS && list.every((r) =>
      r && /^[a-z0-9-]{1,40}$/.test(r.id) && LANE.test(r.lane) && Number.isSafeInteger(r.at) && r.at > now - 1000 && r.at < now + DAY);
    if (!good) return { status: 400, body: { ok: false, error: "bad_request" } };
    const rounds = list.map(({ id, lane, at }) => ({ id, lane, at })).sort((a, b) => a.at - b.at);
    await this.p.put("rounds", rounds);
    await this.p.put("events", []);
    await this.schedule();
    return { status: 200, body: { ok: true, planned: rounds.length } };
  }

  async alarm() {
    const rounds = (this.p.testMode && (await this.p.get("rounds"))) || [];
    if (!rounds.some((r) => !r.forwarded)) return this.p.clear();
    const due = rounds.filter((r) => !r.forwarded && r.at <= this.p.now() + 50);
    for (const r of due) r.forwarded = this.p.now();
    // Saved before sending, so a very fast answer always finds its round.
    if (due.length) await this.p.put("rounds", rounds);
    const missed = due.filter((r) => !this.p.send(r.lane, JSON.stringify({ t: "poke", id: r.id, forwarded: r.forwarded })));
    if (missed.length) {
      const latest = (await this.p.get("rounds")) || [];
      for (const r of latest) if (missed.some((x) => x.id === r.id)) r.notConnected = true;
      await this.p.put("rounds", latest);
    }
    await this.schedule();
  }

  // Test only: when each connection opened and closed, to learn how long an idle one lasts.
  async note(event, lane, code) {
    if (!this.p.testMode) return;
    const events = (await this.p.get("events")) || [];
    events.push({ at: this.p.now(), event, lane, ...(code === undefined ? {} : { code }) });
    await this.p.put("events", events.slice(-MAX_EVENTS));
    await this.schedule();
  }

  async results() {
    if (!this.p.testMode) return { status: 404, body: { ok: false, error: "not_found" } };
    return { status: 200, body: { ok: true, rounds: (await this.p.get("rounds")) || [], events: (await this.p.get("events")) || [] } };
  }
}
