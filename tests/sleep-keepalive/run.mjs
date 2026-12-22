#!/usr/bin/env node
// Can a message from the server wake a closed, sleeping Mac, even after long silence? And does Yawn need root for that?
//
//   node run.mjs check --url https://<server>    under a minute, lid open, charger and Yawn don't matter. Only asks
//                                                whether macOS accepts both requests.
//   node run.mjs short --url https://<server>    about 19 minutes. It begins with the same check.
//   node run.mjs long  --url https://<server>    about 2 hours and 15 minutes.
//   node run.mjs clock --url https://<server>    the backup way, about 45 minutes: the Mac also wakes itself
//                                                for a moment every few minutes to renew the connections
//   options: --every 180    seconds between the Wi-Fi chip's checks (60 to 900). Some routers forget a quiet
//                           connection after about 5 minutes. The chip repeats a lost check every 30 s, so
//                           180 leaves room for three more tries. It is 20 small packets an hour.
//            --clock 270    seconds between clock wakes (60 to 600). Also the longest a press can wait if only
//                           the clock wakes the Mac.
//   Self-test: node --test
//
// It holds two connections to the server. macOS is asked to let the Wi-Fi chip keep both alive during sleep, as it
// does for Apple's own push connection: one is asked for by a root program ("root"), the other by the same program
// without root ("user"). The server sends to one of them at a time, at set times, so nobody has to press anything.
// The Wi-Fi driver's log shows which connection woke the Mac, and only such wakes count. In the clock test the second
// connection is "ordinary": nobody asks for it to be kept.
//
// The root part needs the password. Both parts are keep-root.c (and clock-root.c for the backup way), built fresh
// into a private folder that is deleted at the end. No power setting is changed, nothing is installed, and the end of
// the run checks that nothing was left behind. To stop early: Control-C, which still shows what came so far.
// The log holds times and results, no addresses or network names.
import crypto from "node:crypto";
import fs from "node:fs";
import net from "node:net";
import os from "node:os";
import path from "node:path";
import tls from "node:tls";
import { execFileSync, spawn } from "node:child_process";
import { parseArgs } from "node:util";
import { connect } from "../server-wake/ws.mjs";
import { readBattery } from "../battery/sums.mjs";
import { CLOCK_WAKES, arrivals, blockers, clockWakes, compare, judge, lanesOf, leftovers, readChip, readRequests, readSleepLog, refusal, schedule, serverProblem, verdict } from "./judge.mjs";

const { values: o, positionals: [mode] } = parseArgs({ allowPositionals: true, options: {
  url: { type: "string" }, every: { type: "string", default: "180" }, clock: { type: "string", default: "270" },
  region: { type: "string", default: "" }, log: { type: "string" },
  // Only for the self-test: no root and a much shorter run. Without `tools`, a folder with stand-ins for macOS's own
  // programs, this Mac isn't checked at all.
  pretend: { type: "string" }, tools: { type: "string" },
} });
const every = Number(o.every), clockEvery = Number(o.clock), pretend = o.pretend !== undefined, bare = pretend && !o.tools;
const quit = (text) => { console.error(text); process.exit(1); };
if (!["check", "short", "long", "clock"].includes(mode)) quit("Use one of: check, short, long, clock. The top of run.mjs explains them.");
if (!o.url) quit("Add --url https://<server>");
let server;
try { server = new URL(/^https?:\/\//.test(o.url) ? o.url : `https://${o.url}`); } catch { quit("What comes after --url isn't an address. It looks like https://name.example.com"); }
if (!pretend) server.protocol = "https:";
if (!(every >= 60 && every <= 900) || !(clockEvery >= 60 && clockEvery <= 600)) quit("--every is 60 to 900, --clock is 60 to 600.");
if (process.getuid() === 0) quit("Run it without sudo. It asks for the password itself, for the root part only.");

const here = import.meta.dirname;
const GAP = 3000;
const LANES = lanesOf(mode);
const stamp = new Date().toLocaleString("sv-SE").replace(/[-:]/g, "").replace(" ", "-").slice(0, 13);
const file = o.log || path.join(here, `result-${mode}-${stamp}.log`);
const clock = (ms) => new Date(ms).toLocaleTimeString("en-GB");
const save = (text) => fs.appendFileSync(file, text + "\n");
const out = (text = "") => { console.log(text); save(text); };
const note = (text) => save(`${clock(Date.now())} ${text}`);
const pause = (ms) => new Promise((done) => setTimeout(done, ms));
const tool = (command) => pretend && o.tools ? path.join(o.tools, path.basename(command)) : command;
const read = (command, ...args) => execFileSync(tool(command), args, { maxBuffer: 1 << 30, stdio: ["ignore", "pipe", "ignore"] }).toString();
const powerState = () => bare ? { settings: "", sched: "" } : { settings: read("/usr/bin/pmset", "-g", "custom"), sched: read("/usr/bin/pmset", "-g", "sched") };
const battery = () => bare ? null : readBattery(read("/usr/sbin/ioreg", "-rn", "AppleSmartBattery", "-d", "1"));
const secret = crypto.randomBytes(32).toString("hex"); // new for every run, never written down
const auth = { Authorization: `Bearer ${secret}` };
const api = async (route, init = {}, tries = 3) => {
  for (let i = 1; ; i++) {
    let status, body, why;
    try {
      const answer = await fetch(new URL(`${route}?region=${o.region}`, server), { ...init, headers: auth, signal: AbortSignal.timeout(15_000) });
      body = await answer.json().catch(() => null);
      status = answer.status;
      if (answer.ok && body) return body;
    } catch (e) { why = e.name; }
    // Asking again doesn't help if this is the wrong server.
    const final = status !== undefined && status !== 429 && status < 500;
    if (final || i >= tries) throw Object.assign(new Error(serverProblem(status, body?.error, why)), { final });
    await pause(2000);
  }
};

if (!bare) {
  const { settings } = powerState();
  if (/tcpkeepalive\s+0/.test(settings)) quit("The setting tcpkeepalive is off on this Mac, so this can't work.");
  if (!battery()) quit("No battery found. The test is about a MacBook on battery.");
}

const thisMac = () => {
  let yawn = true;
  try { read("/usr/bin/pgrep", "-x", "Yawn"); } catch { yawn = false; }
  return { yawn, power: read("/usr/sbin/ioreg", "-r", "-d1", "-n", "IOPMrootDomain") };
};
async function untilItCanSleep(first) {
  for (let told = ""; !bare; await pause(2000)) {
    const { yawn, power } = thisMac(), problems = blockers(power, yawn, battery(), first).join("\n");
    if (!problems && told) out("Good, that's all.");
    if (!problems) return;
    if (problems !== told) out(`\n${told ? "Still to do" : "Before the test can start"}:\n${problems}\nThe test goes on by itself after that.`);
    told = problems;
  }
}

// ---- the parts that ask macOS ----
const before = powerState();
const folder = fs.mkdtempSync(path.join(os.tmpdir(), "yawn-sleep-test-"));
const parts = [];
function build(name, source = name, extra = []) {
  const program = path.join(folder, name);
  execFileSync("/usr/bin/cc", ["-O2", "-Wall", "-Wextra", "-Werror", ...(pretend ? ["-DPRETEND"] : []), ...extra, "-o", program, path.join(here, `${source}.c`)]);
  return program;
}
// `socket` is only for the part without root: the open connection it asks for.
function start(program, args, onLine, socket) {
  const name = path.basename(program), root = socket === undefined;
  const command = bare || !root ? [program, ...args] : [tool("/usr/bin/sudo"), "-k", "--", program, ...args];
  if (!bare && root) console.log(`This runs as root, so macOS asks for your password:\n  ${command.join(" ")}\n  (source: tests/sleep-keepalive/${name}.c)`);
  const child = spawn(command[0], command.slice(1), { stdio: ["pipe", "pipe", "inherit", ...(root ? [] : [socket])] });
  const it = { name, root, child, alive: true, last: "" };
  parts.push(it);
  child.stdin.on("error", () => {});
  let text = "";
  it.ready = new Promise((yes, no) => {
    child.on("error", (e) => { it.alive = false; no(e); });
    child.on("close", (code) => { it.alive = false; note(`${name} ended (${code})`); no(new Error(it.last ? `${name} did not start: ${it.last}` : "the password was wrong or wasn't typed in time")); });
    child.stdout.on("data", (chunk) => {
      const lines = (text += chunk).split("\n");
      text = lines.pop();
      for (const line of lines) { it.last = line; note(`${name}: ${line}`); if (line === "ready") yes(); else onLine(line); }
    });
  });
  it.ready.catch(() => {});
  return it;
}
// Closing its input ends it. It then undoes what it asked macOS for.
async function end(list) {
  for (const p of list) p.child.stdin.end();
  for (let i = 0; i < 100 && list.some((p) => p.alive); i++) await pause(100);
  return list.filter((p) => p.alive).map((p) => `${p.name} is still running. End it with:\n  ${p.root ? "sudo " : ""}pkill -x ${p.name}`);
}

// Everything macOS's Bonjour service logged about our requests. Names and addresses are hidden in there.
const requestsSince = (ms, program) => readRequests(read("/usr/bin/log", "show", "--style", "ndjson", "--info", "--start", new Date(ms).toLocaleString("sv-SE"), "--predicate",
  'process == "mDNSResponder" AND (eventMessage CONTAINS "DNSServiceCreateConnection" OR eventMessage CONTAINS "RegisterRecord" OR eventMessage CONTAINS "active record list" OR eventMessage CONTAINS "regrecord_callback")'), program);

// ---- the connections ----
const sleeps = [], ports = [], contacts = Object.fromEntries(LANES.map((l) => [l, []]));
const said = { root: [], user: [] }; // every line from keep-root and keep-user after "ready"
let last = Date.now(), rounds = [], until, offset = 0, keeper, userProgram, rootEnded, closing = false;
let looked = 0, heldSince, lidWasClosed = false, openSince, chargerSeen = false; // what look() saw
let running = false, stopped; // why the test ended early
let began, answer; // began: when it said "Ready". answer: the last line of the run

// ws.mjs doesn't hand out its socket or take an address type, so both are caught while it connects.
function open(address, options) {
  let socket;
  const catchIn = (module) => {
    const real = module.connect;
    module.connect = (settings) => (socket = real.call(module, { ...settings, ...(pretend ? {} : { family: 4 }) }));
    return () => { module.connect = real; };
  };
  const undo = [catchIn(net), catchIn(tls)];
  try { return { link: connect(address, options), socket }; } finally { undo.forEach((f) => f()); }
}
class Lane {
  constructor(name) { this.name = name; this.open(); }
  open() {
    const url = new URL(`/mac?lane=${this.name}&region=${o.region}`, server);
    url.protocol = url.protocol.replace("http", "ws");
    this.up = false;
    this.got = new Set();
    const { link, socket } = open(url.href, {
      headers: auth,
      onOpen: () => {
        this.up = true;
        contacts[this.name].push(Date.now());
        ports.push({ lane: this.name, port: socket.localPort, server: socket.remoteAddress, from: Date.now() });
        note(`${this.name}: connected`);
        this.handOver();
      },
      onText: (text) => {
        tick();
        contacts[this.name].push(Date.now());
        if (text === "yawn-pong") return clearTimeout(this.timer);
        const m = JSON.parse(text);
        if (m.t !== "poke") return;
        this.got.add(m.id);
        link.send(JSON.stringify({ t: "ack", id: m.id }));
        note(`${this.name}: ${m.id} arrived`);
      },
      onClose: (why) => {
        if (this.link !== link || closing || this.retired) return;
        clearTimeout(this.timer);
        note(`${this.name}: lost (${why})`);
        // Not faster, because the server only takes so many tries a minute.
        setTimeout(() => closing || this.retired || this.open(), this.up ? 1000 : 5000);
        this.up = false;
      },
    });
    Object.assign(this, { link, socket });
  }
  handOver() {
    const s = this.socket;
    if (!this.up || closing || stopped || this.retired) return;
    if (this.name === "root") keeper.child.stdin.write(`${s.localAddress} ${s.localPort} ${s.remoteAddress} ${s.remotePort}\n`);
    if (this.name !== "user") return;
    this.keeper?.child.stdin.end();
    const mine = this.keeper = start(userProgram, [String(every), "socket"], (line) => {
      said.user.push(line);
    }, s._handle.fd);
    // It only ends by itself if macOS's Bonjour service restarted or something went wrong.
    mine.child.on("close", () => setTimeout(() => this.keeper === mine && this.handOver(), 10_000));
  }
  retire() {
    this.retired = true;
    clearTimeout(this.timer);
    this.link.close();
  }
  ping() {
    if (!this.up) return;
    clearTimeout(this.timer);
    this.link.send("yawn-ping");
    this.timer = setTimeout(() => this.link.close(), 10_000); // Wi-Fi may need a moment after a wake
  }
  // A message that should have come by now means the connection is dead: make a new one. Nothing else is
  // ever sent in the short and long tests, because that would keep the ordinary connection alive too.
  check(now) {
    const missed = rounds.find((r) => r.lane === this.name && !r.seen && now > r.at - offset + 1000);
    if (!missed) return;
    if (this.got.has(missed.id)) { missed.seen = true; return; }
    missed.waited = (missed.waited || 0) + 1;
    // About 3 s awake. In the clock test 12 s: the ping after a wake can still bring a stuck message.
    if (missed.waited < (mode === "clock" ? 48 : 12)) return;
    missed.seen = true;
    note(`${this.name}: ${missed.id} never came, connecting again`);
    if (this.up) this.link.close();
  }
}
const lanes = {};
function tick() {
  const now = Date.now();
  if (now - last > GAP) {
    sleeps.push([last, now]);
    note(`slept from ${clock(last)}`);
    if (mode === "clock") for (const lane of Object.values(lanes)) lane.ping();
  }
  last = now;
}

// Says once what would spoil the test while it runs.
async function look() {
  if (bare || Date.now() - looked < (pretend ? 500 : 5000)) return;
  looked = Date.now();
  let mac, charger;
  try { mac = thisMac(); charger = battery()?.charger; } catch { return; }
  const shut = /"AppleClamshellState" = Yes/.test(mac.power), [why] = blockers(mac.power, mac.yawn);
  if (why && !heldSince) { heldSince = looked; out(`\n${clock(looked)} This Mac can't sleep now, so the messages don't count:\n${why}`); }
  if (charger && !chargerSeen) { chargerSeen = true; out(`\n${clock(looked)} The charger is plugged in. Please unplug it.`); }
  if (mode === "clock") return;
  if (shut) { lidWasClosed = true; openSince = null; return; }
  const soon = pretend ? 2000 : 60_000;
  // Left open it may still fall asleep by itself, and then the test runs as planned.
  if (!lidWasClosed && !sleeps.length && rounds[0].at - offset - looked < soon) {
    if (openSince === undefined) out(`\nThe lid is still open, so the test waits. It starts when you close the lid, and takes ${Math.floor((until - began) / 3_600_000)} h ${Math.round((until - began) / 60_000) % 60} min.`);
    openSince = null;
    await plan(looked).catch((e) => note(e.message)); // then the next look tries again
  }
  if (!lidWasClosed || until - looked < soon) return;
  if (openSince === null) openSince = looked;
  else if (openSince && looked - openSince > (pretend ? 1000 : 15_000)) {
    openSince = undefined;
    out(`\n${clock(looked)} The lid is open, and messages only count while this Mac sleeps. Close it again and open it after ${clock(until)}.\nTo stop and see what came so far, press Control-C.`);
  }
}

// ---- ending ----
let finished;
function cleanUp() {
  return (finished ||= (async () => {
    closing = true;
    for (const lane of Object.values(lanes)) lane.link.close();
    const problems = await end(parts);
    fs.rmSync(folder, { recursive: true, force: true });
    problems.push(...leftovers(before, powerState(), Date.now()));
    out();
    out(problems.length ? "PLEASE FIX THIS:\n" + problems.join("\n") : "Checked: the root part has ended, nothing is left behind, and the power settings are as before.");
    if (mode !== "check") out("If you quit Yawn for this, you can open it again.");
    console.log(`Saved to: ${file}`);
    const again = " Run the same command again.";
    if (mode === "check") out(`\nRESULT: ${answer || `NOT KNOWN YET. The check didn't finish.${again}`}`);
    else if (mode !== "clock") out(`\nDOES YAWN NEED ROOT FOR THIS? ${answer || `NOT KNOWN YET. The test didn't finish.${again}`}`);
    return problems.length;
  })());
}
for (const signal of ["SIGINT", "SIGTERM", "SIGHUP"]) process.on(signal, async () => {
  if (signal === "SIGINT" && running && !stopped) { stopped = "You stopped the test."; return; } // main() goes on with what came so far
  try { if (!finished) out("\nStopped early."); await cleanUp(); } finally { process.exit(130); }
});

process.stdout.on("error", () => {}); // the Terminal window was closed
process.on("uncaughtException", async (e) => {
  try { out(`\nStopped: ${e.message}`); await cleanUp(); } finally { process.exit(1); }
});

let bad = 0;
try { await main(); } catch (e) { if (!finished) out(`\nStopped: ${e.message}.`); bad = 1; }
bad += await cleanUp();
process.exit(bad || stopped ? 1 : 0);

async function main() {
  out(`Sleep connection test: ${mode}, chip checks every ${every} s, IPv4.`);
  // Before the password, so a wrong address costs nothing.
  let best = Infinity;
  for (let i = 0; i < 5; i++) {
    const sent = Date.now(), { now } = await api("/time"), trip = Date.now() - sent;
    if (!(now > 0)) throw new Error(serverProblem(200));
    if (trip < best) { best = trip; offset = now - (sent + trip / 2); }
  }
  if (best > 2000) throw new Error(`the server takes ${(best / 1000).toFixed(0)} s to answer, which is too slow for this test. Go closer to the router, or try later`);
  await api("/rounds"); // only works while the server's test mode is on
  if (mode !== "check") await untilItCanSleep(true);
  if (!bare) out(`\nKeep the lid open${mode === "check" ? "" : " until it says Ready, about half a minute after the password"}.`);
  const asked = Date.now() - 1000;
  if (LANES.includes("user")) userProgram = build("keep-user", "keep-root");
  keeper = start(build("keep-root"), [String(every)], (line) => {
    said.root.push(line);
    if (line === "service gone") setTimeout(() => lanes.root?.handOver(), 2000);
  });
  await keeper.ready;
  const clockTimes = [];
  if (mode === "clock") {
    out("The clock wakes need it once more:");
    await start(build("clock-root", "clock-root", ["-framework", "IOKit", "-framework", "CoreFoundation"]), [String(clockEvery), String(CLOCK_WAKES)],
      (line) => { const m = line.match(/^wake (\d+)/); if (m) clockTimes.push(m[1] * 1000); }).ready;
  }

  for (const name of LANES) lanes[name] = new Lane(name);
  const kept = LANES.filter((l) => l !== "ordinary"), ready = Date.now() + 15_000;
  while (!(LANES.every((l) => lanes[l].up) && kept.every((l) => said[l].length))) {
    if (!keeper.alive) throw new Error("the root part ended by itself");
    if (lanes.user?.keeper?.alive === false) throw new Error(`the part without root ended by itself (${lanes.user.keeper.last})`);
    if (Date.now() > ready) {
      const down = LANES.filter((l) => !lanes[l].up);
      throw new Error(down.length ? `no connection to the server after 15 s (${down.join(" and ")})` : "a request was not sent to macOS");
    }
    await pause(100);
  }
  for (const l of kept) if (said[l][0] !== "sent") throw new Error(`the ${l} request could not be sent to macOS (${said[l][0]})`);
  if (!bare) {
    const wifi = read("/usr/sbin/networksetup", "-listallhardwareports").match(/Hardware Port: Wi-Fi\s+Device: (\w+)/)?.[1];
    const mine = kept.every((l) => os.networkInterfaces()[wifi]?.some((a) => a.address === lanes[l].socket.localAddress));
    if (!mine) throw new Error("the connections don't go over Wi-Fi. Turn off any VPN and unplug network cables");
  }
  if (!bare) for (const l of kept) await accepted(l, asked);
  if (mode === "check") {
    if (!bare) { await pause(pretend ? 500 : 15_000); for (const l of kept) await accepted(l, asked); } // still there?
    const errors = kept.flatMap((l) => said[l].filter((line) => line !== "sent").map((line) => `${l}: ${line}`));
    if (errors.length) throw new Error(`macOS answered: ${errors.join(", ")}`);
    answer = "macOS accepts both requests, with and without root. Only a closed lid can show whether the Wi-Fi chip takes them: run short or long.";
    return;
  }
  if (mode !== "clock") await untilItCanSleep(); // typing the password takes a moment
  await plan(clockTimes.length ? clockTimes[0] - clockEvery * 1000 : Date.now(), clockTimes);
  began = Date.now();
  const power = battery();
  running = true;
  out(`\nReady. Close the lid now. Open it in the morning, or after ${clock(until)}.\nLeave the charger unplugged and this window open.`);
  last = Date.now();
  while (Date.now() < until && !stopped) {
    await pause(250);
    tick();
    if (!rootEnded && !keeper.alive) {
      await pause(500); // Control-C ends the root part too
      stopped ||= "The root part ended by itself.";
      break;
    }
    for (const lane of Object.values(lanes)) if (!lane.retired) lane.check(Date.now());
    // After its last message the root part goes, so the messages after that show the other connection by itself.
    if (mode !== "clock" && !rootEnded && rounds.every((r) => r.lane !== "root" || r.seen)) {
      lanes.root.retire();
      const stuck = await end([keeper]);
      if (stuck.length) throw new Error(stuck[0]);
      rootEnded = Date.now();
      note("root: finished, only the connection without root is left");
    }
    await look();
  }
  running = false;
  const ended = Date.now(), left = battery();
  if (stopped) {
    if (rounds[0].at - offset > ended) throw new Error("no message was sent yet, so there is no result");
    out(`\n${stopped} This is what came so far.`);
  }

  out("\nFinishing. Reading the system log can take a minute...");
  let result; // with the lid still closed the Mac is only awake for moments, so this may take many tries
  for (let i = 0; !result; i++) {
    try { result = await api("/rounds", {}, 1); } catch (e) {
      if (e.final || i > 1000) throw e;
      if (i === 2) out("The results are on the server, and it can't be reached. Is Wi-Fi on? This tries again until it works. Control-C gives up.");
      await pause(3000);
    }
  }
  if (!result.rounds?.length) throw new Error("the server has lost the results");
  report(result.rounds, { began, ended, power, left, clockTimes, asked });
}

// Tells the server when to send. A new plan replaces the one before it.
async function plan(first, clockTimes = []) {
  rounds = pretend ? o.pretend.split(",").map((s, i) => { const [lane, at] = s.split(":"); return { id: `r${i + 1}`, lane, at: Math.round(first + offset + at * 1000) }; })
    : schedule(mode, first + offset, clockEvery);
  until = Math.max(rounds.at(-1).at - offset, ...clockTimes) + (pretend ? 1500 : 60_000);
  await api("/rounds", { method: "POST", body: JSON.stringify(rounds) });
}

// Stops the test before anybody closes the lid if macOS didn't accept the request.
async function accepted(lane, since) {
  let requests, why;
  for (let i = 0; i < 5; i++) {
    await pause(1500); // the log is a little behind
    try { requests = requestsSince(since, `keep-${lane}`); } catch { return out("The system log couldn't be read, so it isn't known whether macOS accepted the request."); }
    why = refusal(requests);
    if (!why) return note(`${lane}: macOS accepted the request (it gives no answer to a request it accepts)`);
  }
  for (const text of requests.at(-1)?.lines || []) note(`Bonjour: ${text}`);
  throw new Error(`${lane}: ${why}`);
}

function report(sent, { began, ended, power, left, clockTimes, asked }) {
  const kept = LANES.filter((l) => l !== "ordinary"), requests = {};
  let chip = null, macWakes = [];
  if (!bare) {
    const local = (ms) => new Date(ms).toLocaleString("sv-SE");
    macWakes = readSleepLog(read("/usr/bin/pmset", "-g", "log")).filter((e) => e.what === "wake" && e.at >= began && e.at <= ended);
    try {
      chip = readChip(read("/usr/bin/log", "show", "--style", "ndjson", "--info", "--start", local(began), "--end", local(ended + 1000), "--predicate",
        'process == "kernel" AND (eventMessage CONTAINS "fHandoff data:" OR eventMessage CONTAINS "Wake reason<" OR eventMessage CONTAINS "Socket count[")'));
    } catch { out("The system log couldn't be read, so nothing can be counted."); }
    try { for (const l of kept) requests[l] = requestsSince(asked, `keep-${l}`); } catch { /* the lines from both parts are in the log file */ }
  }
  const results = judge({ rounds: sent, sleeps, offset, chip: chip ? { ...chip, handovers: chip.handovers.length ? chip.handovers : undefined } : { wakes: [] }, macWakes, ports, contacts, rootEnded, strict: !bare && mode !== "clock" });

  out("\n==== RESULT ====");
  for (const r of results) out(`${clock(r.at)} ${r.lane.padEnd(8)} ${r.result.padEnd(11)} ${r.why}${r.quiet === null ? "" : ` (quiet for ${r.quiet.toFixed(0)} min before${r.alone ? ", root part already gone" : ""})`}`);
  const handed = {};
  for (const l of kept) {
    const mine = new Set(ports.filter((p) => p.lane === l).map((p) => p.port));
    const handovers = chip?.handovers.filter((h) => mine.has(h.port)) || [], failed = said[l].filter((line) => line.startsWith("answer -"));
    // No lines at all from the Wi-Fi driver means the log can't answer this, so that doesn't count as a no.
    handed[l] = handovers.length ? true : chip?.handovers.length || chip?.wakes.length || failed.length ? false : null;
    const good = results.filter((r) => r.lane === l && r.result === "PASS"), times = good.map((r) => r.answered);
    out(`\n${l === "root" ? "Connection asked for WITH root" : "Connection asked for WITHOUT root"}: ${verdict(results, l, handed[l], mode)}`);
    if (good.length) out(`  Answered after ${Math.min(...times).toFixed(1)} to ${Math.max(...times).toFixed(1)} s. Quiet before: ${good.map((r) => (r.quiet ?? 0).toFixed(0)).join(", ")} min.`);
    out(handed[l] ? `  Handed to the Wi-Fi chip: yes, ${handovers.length} time(s), checked every ${[...new Set(handovers.map((h) => h.seconds))].join(" or ")} s.`
      : `  Handed to the Wi-Fi chip: ${handed[l] === false ? "NO" : "the log doesn't say"}.`);
    if (failed.length) out(`  macOS said ${failed.length} time(s) that it could not hand it over (${[...new Set(failed)].join(", ")}).`);
    if (requests[l]) out(`  Requests to macOS: ${requests[l].length}, accepted: ${requests[l].filter((r) => r.state === "active").length}.`);
    out(`  Lost and made again: ${Math.max(0, ports.filter((p) => p.lane === l).length - 1)} time(s).`);
  }
  out();
  if (macWakes.length) {
    out("Every wake:");
    for (const w of macWakes) {
      const near = chip?.wakes.find((c) => Math.abs(c.at - w.at) < 6000);
      const reason = near?.packet ? "a message" : near?.reason === "E_CONNECTION_LOSS" ? "a Wi-Fi drop" : near ? near.reason : { schedule: "clock", person: "lid or keyboard" }[w.kind] || w.kind;
      const port = near?.packet?.toPort;
      const owner = port ? ports.findLast((p) => p.port === port)?.lane : null;
      out(`  ${clock(w.at)} ${reason}${near?.packet ? (owner ? `, ${owner} connection` : port ? ", not from this test" : "") : ""}`);
    }
  }
  const asleep = sleeps.reduce((sum, [a, b]) => sum + b - a, 0) / 60_000;
  out(`Asleep ${asleep.toFixed(0)} of ${((ended - began) / 60_000).toFixed(0)} minutes.${power && left ? ` Battery: ${power.percent.toFixed(1)}% to ${left.percent.toFixed(1)}%.` : ""}`);
  if (chargerSeen || left?.charger) out("The charger was plugged in for a while, so the battery numbers say little. The rest still counts.");
  if (heldSince) out(`NOT A CLEAN TEST: from ${clock(heldSince)} on, something kept this Mac awake (see above).`);
  if (mode !== "clock") return void (answer = compare(results, handed, mode));

  const times = clockWakes(clockTimes, sleeps, macWakes);
  const count = (what) => times.filter((t) => t.result === what).length;
  out(`Clock wakes: ${count("ON TIME")} on time, ${count("MISSED")} missed, ${count("ALREADY AWAKE")} while already awake.`);
  for (const t of times) out(`  ${clock(t.at)} ${t.result}${t.late > 3 ? `, ${Math.round(t.late)} s late` : ""}`);
  const { sent: number, came, slowest } = arrivals(results);
  out(`Messages sent while asleep: ${number}, arrived in the end: ${came}${came ? `, the slowest after ${Math.round(slowest)} s` : ""}.`);
  const ordinary = results.filter((r) => r.lane === "ordinary" && r.result !== "NOT COUNTED");
  out(`Ordinary connection: ${ordinary.length ? `woke the Mac ${ordinary.filter((r) => r.result === "PASS").length} of ${ordinary.length} times.` : "nothing counted."}`);
}
