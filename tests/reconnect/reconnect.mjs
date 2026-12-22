#!/usr/bin/env node
// Reconnect test: after a wake, how long until the network is back, and until Claude Code and Codex
// hear from their servers again?
//
//   node reconnect.mjs                    5 wakes, about 20 minutes, in the Terminal app
//   options: --wakes 5  --watch 60  --log reconnect.log
//   Self-test:  node --test reconnect.test.mjs
//
// First: open both apps, with one session in each that you can open from the phone. Unplug the charger.
// Then, 5 times: close the lid for 3 minutes, open it, leave it open for a minute.
//
// WHAT IT SEES. Four times a second after a wake it asks macOS (nettop) how much data each of the agents'
// connections has received. The first new data means that agent's server answered.
// WHAT IT PROVES. That this program could reach its server at that moment. It does NOT prove the phone could use it:
//   - Both agents have other connections (usage, updates, the model), and all are encrypted. It can't tell which is the phone's.
//   - An old connection that survived may have been usable earlier, but silent. Codex only checks its own every 10 s.
//   - If Remote Control is off, the agent still talks to its server and still shows a time here.
// So confirm each agent once with the phone check printed at the end.
//
// It only reads: connection counters, program paths (never their arguments), and the macOS sleep log. It opens
// Apple's own "is there internet" page until that answers. It never opens either app's files, and saves no addresses.
// It changes no settings, never keeps the Mac awake and needs no sudo.
import fs from "node:fs";
import http from "node:http";
import path from "node:path";
import { execFile } from "node:child_process";
import { parseArgs, promisify } from "node:util";
import { AGENTS, GOAL, MIN_WAKES, firstAnswers, readConnections, summarise, whose } from "./sums.mjs";
import { readSleepLog } from "../battery/sleep-log.mjs";

const { values: o } = parseArgs({ options: {
  wakes: { type: "string", default: "5" }, watch: { type: "string", default: "60" },
  log: { type: "string", default: path.join(import.meta.dirname, "reconnect.log") },
  // For the self-test: only look at programs in this folder, count connections inside this Mac, use another page.
  pretend: { type: "string" }, page: { type: "string", default: "http://captive.apple.com/hotspot-detect.html" },
} });
if (process.getuid() === 0) { console.error("Run it without sudo."); process.exit(1); }

const GAP = 3000; // this script is frozen while the Mac sleeps, so a longer silence means it slept
const WATCH = Number(o.watch) * 1000;
const run = async (command, ...args) => (await promisify(execFile)(command, args, { maxBuffer: 1 << 30 })).stdout;
const pause = (ms) => new Promise((done) => setTimeout(done, ms));
const clock = (ms) => new Date(ms).toLocaleTimeString("en-GB");
const seconds = (s) => (s === null ? "not seen" : `${s.toFixed(1)} s`);
const log = fs.createWriteStream(o.log);
const out = (text = "") => { console.log(text); log.write(text + "\n"); };

let parts = new Map(); // process number -> "claude engine" and so on
async function readPrograms() {
  parts = new Map();
  for (const line of (await run("/bin/ps", "-axo", "pid=,comm=")).split("\n")) {
    const m = line.match(/^\s*(\d+) (.+)$/);
    if (m && (!o.pretend || m[2].startsWith(o.pretend))) parts.set(Number(m[1]), whose(m[2]));
  }
}
async function look() {
  // nettop, not netstat: started from Node on macOS 27, netstat lists no connections at all.
  const connections = readConnections(await run("/usr/bin/nettop", "-x", "-n", "-L", "1", "-J", "state,bytes_in"), !!o.pretend);
  if (!o.pretend && connections.some((c) => !parts.has(c.pid))) {
    await readPrograms();
    for (const c of connections) if (!parts.has(c.pid)) parts.set(c.pid, null); // already gone, or not ours to see
  } else if (o.pretend) await readPrograms();
  return { at: Date.now(), connections: connections.map((c) => ({ ...c, part: parts.get(c.pid) ?? null })).filter((c) => c.part) };
}

// The network is back when a fresh request gets a real answer. A new try starts every half second.
function waitForNetwork(wake) {
  const attempt = () => {
    if (wake.network !== null || wake.over) return clearInterval(timer);
    const request = http.get(o.page, { agent: false, timeout: 5000 }, (answer) => {
      let body = "";
      answer.on("data", (d) => (body += d));
      answer.on("end", () => { if (body.includes("Success")) wake.network ??= (Date.now() - wake.at) / 1000; });
      answer.on("error", () => {});
    });
    request.on("timeout", () => request.destroy());
    request.on("error", () => {});
  };
  const timer = setInterval(attempt, 500);
  attempt();
}

const wakes = [];
let before, current = null, last;
function finish(slept) {
  if (!current) return;
  current.over = true;
  current.awake = (last - current.at) / 1000;
  current.found = firstAnswers(current.before, current.looks, current.at);
  // An agent's answer also proves there was a network.
  const earliest = Math.min(current.network ?? Infinity, ...Object.values(current.found).map((f) => f.after));
  current.network = earliest === Infinity ? null : earliest;
  delete current.looks;
  delete current.before;
  wakes.push(current);
  out(`Wake ${wakes.length} at ${clock(current.at)}: network ${seconds(current.network)}`);
  for (const [agent, name] of Object.entries(AGENTS)) {
    const say = (part) => { const f = current.found[`${agent} ${part}`]; return f ? `${seconds(f.after)} (${f.connection} connection)` : "not seen"; };
    out(`  ${name}: ${say("engine")}. Its app: ${say("app")}.`);
  }
  if (slept) out(`  The Mac went back to sleep after ${current.awake.toFixed(0)} s, so this wake isn't counted.`);
  current = null;
}

await readPrograms();
const began = Date.now();
before = (await look()).connections;
last = Date.now();
out(`Reconnect test: ${o.wakes} wakes.`);
for (const [agent, name] of Object.entries(AGENTS)) {
  const running = [...parts.values()].includes(`${agent} engine`);
  out(`${name} is ${running ? "running" : "NOT running, so it can't be measured. Open a session in it first"}.`);
}
out("Close the lid for 3 minutes, open it, and leave it open for a minute. Control-C ends early.");
let stop = false;
process.on("SIGINT", () => (stop = true));

const enough = () => wakes.filter((w) => w.awake >= Number(o.watch) * 0.95).length >= Number(o.wakes);
while (!stop && !enough()) {
  await pause(current ? 250 : 1000);
  const now = await look();
  if (now.at - last > GAP) {
    finish(true);
    current = { at: now.at, network: null, before, looks: [now] };
    waitForNetwork(current);
  } else if (current) current.looks.push(now);
  before = now.connections;
  last = now.at;
  if (current && now.at - current.at >= WATCH) {
    finish(false);
    if (!enough()) out("  You can close the lid again.");
  }
}
finish(false);

const r = summarise(wakes, Number(o.watch));
out("\n==== RESULT ====");
const line = (name, x) => out(`${name}: ${x.verdict}. ${x.count} wake(s)${x.usual === null ? "" : `, usual ${seconds(x.usual)}, worst ${seconds(x.worst)}`}, not seen ${x.missed} time(s).`);
line("Network", r.network);
for (const [agent, name] of Object.entries(AGENTS)) line(`${name}, first answer from its server`, r[agent]);
if (r.short) out(`${r.short} wake(s) not counted, because the Mac went back to sleep too soon.`);
out(`FAST means every time within ${GOAL} s. It takes ${MIN_WAKES} wakes to say anything.`);
out(`
These times are not proof that the phone works. Check each agent once, with Wi-Fi off on the phone:
  Claude Code: Claude app, open this Mac's session. As the Mac wakes, send: run date
  Codex: ChatGPT app, open Codex and this Mac's session. As the Mac wakes, send: run date
The time in the reply, minus the wake time above, is the real number. It includes a few seconds of thinking.`);
if (!o.pretend) {
  const own = readSleepLog(await run("/usr/bin/pmset", "-g", "log")).filter((e) => e.at >= began - 1000 && e.what === "wake");
  out("\nWhat woke the Mac, from the macOS log:");
  for (const e of own) out(`  ${clock(e.at)} ${e.kind}`);
}
out(`\nSaved to: ${o.log}`);
log.end(() => process.exit(0));
