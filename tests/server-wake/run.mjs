#!/usr/bin/env node
// Server wake test: can a message from the server wake a closed, sleeping Mac, and how fast?
//
//   node run.mjs --url https://<server>            about 45 minutes, 10 wakes
//   options: --rounds 10  --min 180  --max 300  --region <hint>  --log server-wake.log
//
// The server has to be your own, with its test mode on: `npx wrangler deploy --var TEST_MODE:1` in relay/.
// Nobody has to press anything: the server sends the wakes by itself at uneven times.
// It changes no settings, never keeps the Mac awake and needs no sudo.
// At the end it reads the macOS sleep log with `pmset -g log`, which is read-only.
//
// It holds two connections: "plain" stays silent, "keepalive" lets macOS check it once a minute.
// While the Mac sleeps this script is frozen, so a jump in the clock shows when it slept.
import fs from "node:fs";
import crypto from "node:crypto";
import { execFileSync } from "node:child_process";
import { parseArgs } from "node:util";
import { connect } from "../../relay/ws.mjs";
import { analyse, plan } from "./analyse.mjs";

const { values: o } = parseArgs({ options: {
  url: { type: "string" }, rounds: { type: "string", default: "10" }, min: { type: "string", default: "180" },
  max: { type: "string", default: "300" }, region: { type: "string", default: "" },
  log: { type: "string", default: "server-wake.log" }, "no-sleep-log": { type: "boolean", default: false },
} });
if (!o.url) { console.error("Add --url https://<server>"); process.exit(1); }
if (process.getuid() === 0) { console.error("Run it without sudo."); process.exit(1); }

const LANES = { plain: 0, keepalive: 60 };
const GAP = 3000;
const pass = crypto.randomBytes(32).toString("hex"); // new for every run, never written down
const auth = { Authorization: `Bearer ${pass}` };
const log = fs.createWriteStream(o.log);
const out = (text = "") => { console.log(text); log.write(text + "\n"); };
const clock = (ms) => new Date(ms).toLocaleTimeString("en-GB");
const note = (text) => log.write(`${clock(Date.now())} ${text}\n`);
const pause = (ms) => new Promise((done) => setTimeout(done, ms));
const api = async (path, init = {}) => {
  const answer = await fetch(new URL(`${path}?region=${o.region}`, o.url), { ...init, headers: auth, signal: AbortSignal.timeout(15_000) });
  const body = await answer.json();
  if (!answer.ok) throw new Error(`${path}: ${answer.status} ${body.error}`);
  return body;
};

// Sleep watcher: every caller reports in, and a long silence means the Mac was asleep.
const sleeps = [];
let last = Date.now();
function tick() {
  const now = Date.now();
  if (now - last > GAP) {
    sleeps.push([last, now]);
    note(`slept ${clock(last)} to ${clock(now)}`);
    for (const lane of Object.values(lanes)) lane.check();
  }
  last = now;
}

const drops = {};
class Lane {
  constructor(name) { this.name = name; this.wanted = true; this.open(); }
  open() {
    const url = new URL(`/mac?lane=${this.name}&region=${o.region}`, o.url);
    url.protocol = url.protocol.replace("http", "ws");
    const began = Date.now();
    this.up = false;
    const link = this.link = connect(url.href, {
      headers: auth, keepAlive: LANES[this.name],
      onOpen: () => { this.up = true; note(`${this.name}: connected in ${Date.now() - began} ms`); },
      onText: (text) => {
        tick();
        if (text === "yawn-pong") { clearTimeout(this.timer); return; }
        const m = JSON.parse(text);
        if (m.t !== "poke") return;
        this.link.send(JSON.stringify({ t: "ack", id: m.id }));
        note(`${this.name}: ${m.id} arrived`);
      },
      onClose: (why) => {
        tick();
        if (this.link !== link) return;
        clearTimeout(this.timer);
        note(`${this.name}: dropped (${why})`);
        if (this.up) drops[this.name] = (drops[this.name] || 0) + 1;
        this.up = false;
        if (this.wanted) setTimeout(() => this.wanted && this.open(), 1000);
      },
    });
  }
  // After a wake: is the connection still alive? If not, make a new one.
  check() {
    if (!this.up) return;
    clearTimeout(this.timer);
    this.link.send("yawn-ping");
    this.timer = setTimeout(() => this.link.close(), 4000);
  }
}

out(`Server wake test: ${o.rounds} wakes.`);
let best = { trip: Infinity, offset: 0 };
for (let i = 0; i < 5; i++) {
  const sent = Date.now();
  const { now } = await api("/time");
  const trip = Date.now() - sent;
  if (trip < best.trip) best = { trip, offset: now - (sent + trip / 2) };
}
out(`Server answers in ${best.trip} ms.`);

const lanes = {};
for (const name of Object.keys(LANES)) lanes[name] = new Lane(name);
const ready = Date.now() + 15_000;
while (!Object.values(lanes).every((l) => l.up)) {
  if (Date.now() > ready) { out("Could not connect. See " + o.log); process.exit(1); }
  await pause(100);
}
const rounds = plan({ start: Date.now() + best.offset, count: Number(o.rounds), minGap: Number(o.min), maxGap: Number(o.max), lanes: Object.keys(LANES) });
await api("/rounds", { method: "POST", body: JSON.stringify(rounds) });
const began = Date.now();
const end = rounds.at(-1).at - best.offset + 60_000;
out(`Ready. Close the lid now and open it after ${clock(end)}. No need to press anything.`);
last = Date.now();
while (Date.now() < end) { await pause(250); tick(); }

out("Finishing...");
let result;
for (let i = 0; !result; i++) {
  try { result = await api("/rounds"); } catch (e) { if (i > 20) throw e; await pause(3000); }
}
for (const lane of Object.values(lanes)) { lane.wanted = false; lane.link.close(); }

const r = analyse(result.rounds, sleeps, best.offset);
out();
out("==== RESULT ====");
for (const row of r.rows) {
  const what = row.answered !== null ? `answered in ${row.answered.toFixed(1)} s` : row.notConnected ? "NO ANSWER, the connection was gone" : "NO ANSWER";
  out(`${clock(row.forwarded - best.offset)} ${row.lane}: ${what}${row.asleepFor === null ? " (not counted, already awake)" : ` (asleep for ${Math.round(row.asleepFor)} s)`}`);
}
out();
for (const [name, l] of Object.entries(r.lanes)) {
  out(`${name}: ${l.verdict}. ${l.fast} of ${l.sent} fast, ${l.slow} slow, ${l.missed} missed.${l.median === null ? "" : ` Usual ${l.median.toFixed(1)} s, worst ${l.worst.toFixed(1)} s.`} Dropped ${drops[name] || 0} time(s).`);
}
if (!Object.keys(r.lanes).length) out("NOT ENOUGH: no wake was sent while the Mac was asleep.");
out(`Asleep for ${Math.round(r.asleep / 60)} minutes. It also woke by itself ${r.own} time(s). Pure luck would look fast about ${r.luck.toFixed(0)}% of the time.`);
note("server events " + JSON.stringify(result.events));
if (!o["no-sleep-log"]) {
  const since = new Date(began).toLocaleString("sv-SE");
  const lines = execFileSync("/usr/bin/pmset", ["-g", "log"], { maxBuffer: 1 << 30 }).toString().split("\n")
    .filter((l) => /^\d{4}-\d\d-\d\d /.test(l) && l.slice(0, 19) >= since && /Wake from|Entering Sleep|DarkWake/.test(l));
  log.write("\nWhy macOS says it woke:\n" + lines.map((l) => "  " + l.replace(/\s+/g, " ").slice(0, 240)).join("\n") + "\n");
}
out(`Saved to: ${o.log}`);
log.end(() => process.exit(0));
