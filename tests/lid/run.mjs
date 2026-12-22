#!/usr/bin/env node
// Lid test: what does this Mac really do while it is locked with the lid closed?
//
//   node run.mjs A      without Yawn. Lid closed for 3 minutes.
//   node run.mjs B      with Yawn holding the Mac awake. Lid closed for 10 minutes.
//   node run.mjs codex  with Yawn and Codex, about 20 minutes. It says what to give Codex to do and when to close the
//                       lid, notes the state every 5 seconds, and ends with whether it passed.
//   node run.mjs try    20 seconds with the lid open, to see that everything runs.
//
//   Extras for part B, both off unless you add them:
//   --ssh git@host:owner/repo.git    lists the branches of a repo you already use, over ssh
//   --keychain                       adds a dummy keychain item, reads it while locked, then removes it
//
// Yawn's sleep block is only needed for part B: timers, and what still works while locked. Without it the Mac sleeps.
// Displays, lid messages and sleep are looked at in both parts.
//
// It only watches. It never keeps the Mac awake, changes no settings and needs no sudo.
// At the end it reads the macOS sleep log with `pmset -g log`, which is read-only.
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import readline from "node:readline";
import { execFileSync, spawn } from "node:child_process";
import { parseArgs } from "node:util";
import { analyse, inWords, looksExternal, readSleepLog } from "./analyse.mjs";
import { TASK, conclusion, judge, lastWork } from "./codex.mjs";
import { makeJobs, run, stopAll } from "./jobs.mjs";
import { cleaner } from "./private.mjs";
import { readBattery } from "../battery/sums.mjs";

const { values: o, positionals } = parseArgs({ allowPositionals: true, options: {
  ssh: { type: "string" }, keychain: { type: "boolean", default: false },
  // For the self-test only: a pretend recorder, fewer jobs, shorter times (in seconds).
  pretend: { type: "string" }, jobs: { type: "string" }, dir: { type: "string", default: import.meta.dirname },
  first: { type: "string", default: "20" }, every: { type: "string", default: "200" }, after: { type: "string", default: "10" }, "min-awake": { type: "string", default: "300" },
  events: { type: "string", default: path.join(os.homedir(), "Library/Application Support/Yawn/events") }, grace: { type: "string", default: "300" }, look: { type: "string", default: "5" },
} });
const part = { a: "A", b: "B", try: "try", codex: "codex" }[(positionals[0] ?? "").toLowerCase()];
const fail = (text) => { console.error(text); if (part === "codex") lastLine(`NOT KNOWN YET. ${text} Run it again.`); process.exit(1); };
const lastLine = (text) => console.log(`\nDID IT PASS? ${text}`);
if (!part) fail("Use: node run.mjs A, node run.mjs B, node run.mjs codex, or node run.mjs try");
if (process.platform !== "darwin") fail("This test only runs on a Mac.");
if (process.getuid() === 0) fail("Run it without sudo.");
if (o.ssh && !/^(ssh:\/\/|[\w.-]+@[\w.-]+:)[^\s]+$/.test(o.ssh)) fail("--ssh needs an address like git@host:owner/repo.git");
if (part !== "B" && (o.ssh || o.keychain)) fail("--ssh and --keychain only do something in part B.");

const MINUTES = { A: 3, B: 10 };
const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "yawn-lid-"));
const began = Date.now();
const stamp = new Date(began).toLocaleString("sv-SE").replace(/[-:]/g, "").replace(" ", "-");
const file = path.join(o.dir, `lid-${part.toLowerCase()}-${stamp}.log`);
const clean = cleaner(o.ssh);
const clock = (ms) => new Date(ms).toLocaleTimeString("en-GB");
const save = (t, text) => fs.appendFileSync(file, clean(`${clock(t)}.${String(t % 1000).padStart(3, "0")} ${text}`) + "\n");
const say = (text = "") => { console.log(text); fs.appendFileSync(file, clean(text) + "\n"); };
const pause = (ms) => new Promise((done) => setTimeout(done, ms));

const events = [], tried = [], now = { closed: false, block: false, locked: false, displays: [] };
let recorder, program, added = false, over = false;
function heard(e) {
  events.push(e);
  if (e.k === "lid") { now.closed = e.closed; if (e.closed) now.closedAt = e.t; else if (now.closedAt) now.openedAt = e.t; }
  if (e.k === "block") now.block = e.on;
  if (e.k === "locked") now.locked = e.on;
  if (e.k === "displays") now.displays = e.list;
  const { t, k, ...rest } = e;
  save(t, `${k} ${JSON.stringify(rest)}`);
}

let cleaned = false;
function cleanUp() {
  if (cleaned) return;
  cleaned = true;
  over = true;
  recorder?.kill("SIGKILL");
  stopAll();
  if (added) {
    let gone = false;
    try { execFileSync(program, ["keychain-remove"], { timeout: 10_000, stdio: "ignore" }); gone = true; } catch {}
    console.log(gone ? "The dummy keychain item is removed." : 'Could not remove the dummy keychain item. Delete "yawn-lid-test" in Keychain Access.');
  }
  // Anything still running from our own temporary folder, for example a helper of Chrome.
  try { execFileSync("/usr/bin/pkill", ["-9", "-f", tmp], { stdio: "ignore" }); } catch {}
  fs.rmSync(tmp, { recursive: true, force: true, maxRetries: 5, retryDelay: 100 });
}
process.on("exit", cleanUp);
let stopped = false;
for (const signal of ["SIGINT", "SIGTERM", "SIGHUP"]) process.on(signal, () => {
  if (part === "codex" && signal === "SIGINT" && now.closedAt && !stopped) { stopped = true; return; } // it still says what it saw
  console.log("\nStopped early, no result.");
  if (part === "codex") lastLine("NOT KNOWN YET. The test was stopped. Run it again.");
  process.exit(1);
});

// ---- Start watching ----

say({ A: "Lid test, part A: without Yawn.", B: "Lid test, part B: with Yawn holding the Mac awake.", codex: "Lid test with Codex. Keep the lid open for now.", try: "Trying everything out for 20 seconds. Keep the lid open." }[part]);
if (o.pretend) {
  program = process.execPath;
  recorder = spawn(process.execPath, [o.pretend], { stdio: ["pipe", "pipe", "inherit"] });
} else {
  program = path.join(tmp, "recorder");
  const built = await run("/usr/bin/xcrun", ["swiftc", "-suppress-warnings", "-O", path.join(import.meta.dirname, "recorder.swift"), "-o", program], { seconds: 90 });
  if (!built.ok) fail("Could not build the recorder. Is Xcode installed?");
  recorder = spawn(program, ["watch"], { stdio: ["pipe", "pipe", "ignore"] });
}
// Control-C ends it too, so that gets a moment to arrive here.
recorder.on("exit", () => setTimeout(() => { if (!over && !stopped) fail("The recorder stopped by itself, so there is no result."); }, 300));
readline.createInterface({ input: recorder.stdout }).on("line", (line) => heard(JSON.parse(line)));
for (let i = 0; !events.some((e) => e.k === "displays"); i++) { if (i > 100) fail("The recorder says nothing."); await pause(100); }
if (["A", "B"].includes(part) && now.displays.some(looksExternal)) fail("Unplug the external display first, then start again.");
if (part === "A" && now.block) fail("Something is blocking sleep, probably Yawn. Quit it, wait 30 seconds, then start again.");

// ---- Jobs, once with the lid open so there is something to compare with ----

const jobs = part === "A" || part === "codex" ? [] : makeJobs({ tmp, recorder: program, ssh: o.ssh, keychain: o.keychain })
  .filter((j) => !o.jobs || o.jobs.split(",").includes(j.name));
const steady = () => now.closed && now.locked && now.block;
const nap = () => events.filter((e) => e.k === "slept").length;
async function round(number) {
  if (!o.pretend) {
    const fresh = await run(program, ["displays"], { seconds: 10 });
    if (fresh.ok) heard(JSON.parse(fresh.text));
  }
  for (const job of jobs) {
    if (over || (number > 0 && !steady())) return;
    const naps = nap(), result = await job.run();
    // Opening the lid, unlocking or falling asleep halfway spoils the answer.
    tried.push({ ...result, round: number, counted: number > 0 && steady() && nap() === naps });
    save(Date.now(), `job ${JSON.stringify(tried.at(-1))}`);
  }
}
if (jobs.length) {
  if (o.keychain) {
    added = true;
    const add = await run(program, ["keychain-add"], { seconds: 10 });
    if (!add.ok) say("The dummy keychain item could not be added, so that part will be skipped.");
  }
  say("Trying the jobs once with the lid open...");
  await round(0);
  for (const j of tried) say(`  ${j.name}: ${j.ok ? "works" : j.why} (${inWords(j.ms / 1000)})`);
}

// ---- The test itself ----

if (part === "codex") await withCodex();
else if (part === "try") while (Date.now() - began < 20_000) await pause(200);
else {
  if (part === "B" && !now.block) {
    say('\nYawn is not holding yet. Ask Claude Code: "Run sleep 1200 in the background and wait for it."');
    say("Waiting for Yawn...");
    const giveUp = Date.now() + 15 * 60_000;
    while (!now.block) { if (Date.now() > giveUp) fail("Yawn never started holding, so there is nothing to test."); await pause(200); }
    say("Yawn is holding.");
  }
  say(`\nClose the lid now. Open it after ${clock(Date.now() + (MINUTES[part] * 60 + 20) * 1000)}, then unlock.`);
  const giveUp = Date.now() + 15 * 60_000;
  while (!now.closedAt) { if (Date.now() > giveUp) fail("The lid was never closed."); await pause(100); }
  let due = now.closedAt + Number(o.first) * 1000, number = 0;
  // Lid closed: do the jobs now and then. It ends a little after the lid opens, to catch late messages.
  while (now.closed || Date.now() - now.openedAt < Number(o.after) * 1000) {
    if (jobs.length && Date.now() >= due && steady()) { await round(++number); due = Date.now() + Number(o.every) * 1000; }
    await pause(100);
  }
}
over = true;
recorder.stdin.end();

// ---- Result ----

let sleepLog = [];
if (!o.pretend) {
  try { sleepLog = readSleepLog(execFileSync("/usr/bin/pmset", ["-g", "log"], { maxBuffer: 1 << 30, timeout: 60_000 }).toString(), began, Date.now()); }
  catch { say("The macOS sleep log could not be read."); }
  for (const e of sleepLog) save(e.t, `macOS ${e.kind}: ${e.reason}`);
}
if (part === "codex") {
  const answers = judge(events, Number(o.grace));
  say("\n==== RESULT ====");
  for (const a of answers) say(`${a.verdict.padEnd(7)} ${a.title}\n        ${a.says}`);
  say(`\nYou can plug the charger in again. Saved to: ${path.basename(file)}`);
  save(Date.now(), conclusion(answers));
  lastLine(conclusion(answers));
  process.exit(0);
}
say(`\n==== RESULT, ${part === "try" ? "lid open" : `part ${part}`} ====`);
for (const a of analyse({ part, events, jobs: tried, sleepLog, minAwake: Number(o["min-awake"]) })) say(`${a.n}. ${a.verdict.padEnd(7)} ${a.title}\n   ${a.says}`);
say(`\nSaved to: ${path.basename(file)}`);
process.exit(0);

// ---- With Codex ----

async function withCodex() {
  const every = Number(o.look) * 1000, grace = Number(o.grace) * 1000, start = Date.now();
  const inA = (ms) => clock(Date.now() + ms).slice(0, 5);
  let codex = null, power = null, yawn = true;
  // One line in the log every 5 seconds: only states, no names.
  function look() {
    if (!o.pretend) {
      power = readBattery(execFileSync("/usr/sbin/ioreg", ["-rn", "AppleSmartBattery", "-d", "1"], { maxBuffer: 1 << 26 }).toString());
      try { execFileSync("/usr/bin/pgrep", ["-x", "Yawn"], { stdio: "ignore" }); yawn = true; } catch { yawn = false; }
    }
    const t = Date.now(), claude = lastWork(o.events, "claude");
    codex = lastWork(o.events, "codex");
    if (codex?.since < start) codex = null; // an older chat
    events.push({ k: "look", t, charger: !!power?.charger });
    if (codex) events.push({ k: "codex", t, ...codex });
    if (claude?.last > start) events.push({ k: "other", t });
    save(t, `lid ${now.closed ? "closed" : "open"}, ${power ? `${power.charger ? "charger" : "battery"} ${power.percent.toFixed(1)}%, ` : ""}Yawn ${!yawn ? "not open" : now.block ? "holds" : "does not hold"}, Codex ${codex?.state ?? "not started"}`);
  }
  const next = async () => { for (let i = 0; i * 100 < every && !stopped; i++) await pause(100); look(); };

  look();
  for (let told; ; await next()) {
    const list = [!yawn && "- Open Yawn.", power?.charger && "- Unplug the charger.", power?.percent < 20 && "- Charge the battery to 20% first.", now.displays.some(looksExternal) && "- Unplug the external display.",
      now.block && "- Something keeps this Mac awake already. Stop Claude Code, Codex and other agents. Yawn lets go 5 minutes after they stop."].filter(Boolean).join("\n");
    if (!list) break;
    if (list !== told) say(`\nBefore the test can start:\n${list}\nThe test goes on by itself after that.`);
    told = list;
  }

  say(`\nPaste this into a new Codex chat and send it:\n\n${TASK}\n\nWaiting for Codex...`);
  const asked = Date.now();
  let hint = false, question = false;
  // Its first command has to be over, so that no question can come once the lid is closed.
  for (let seen = new Set(); !(codex?.state === "works" && now.block && seen.size >= 3 && Date.now() - codex.since > every * 5); await next()) {
    if (codex) seen.add(codex.last);
    if (codex?.state === "asks" && !question) { question = true; say("Codex asks for something. Allow it, for the whole chat if you can."); }
    if (codex?.state === "finished") fail("Codex finished before the lid was closed.");
    if (now.closed) fail("The lid was closed too early.");
    if (!hint && Date.now() - asked > 180_000 && !(codex && now.block)) { hint = true; say(codex ? "Codex works, but Yawn doesn't keep the Mac awake. That is a mistake in Yawn. Control-C ends the test." : "Yawn hasn't heard from Codex yet. If Codex is working, stop here with Control-C: then Yawn doesn't notice it."); }
  }
  say(`\nCodex works and Yawn keeps the Mac awake.\nClose the lid now. Open it after ${inA(15 * 60_000)}.`);
  while (!now.closedAt && !stopped) {
    if (codex?.state === "finished") fail("Codex finished before the lid was closed.");
    await next();
  }
  // Opened too early it can be closed again. It is over once the Mac has slept, or a minute after opening.
  for (let told = false; !stopped; await next()) {
    if (now.closed) { told = false; continue; }
    const slept = judge(events, grace / 1000)[3]?.verdict === "PASS", open = Date.now() - now.openedAt;
    if (slept ? open > Number(o.after) * 1000 : open > every * 12) break;
    if (!slept && !told) { told = true; say(`\nToo early: ${codex?.state === "finished" ? "Yawn still waits its 5 minutes" : "Codex isn't done"}. Close the lid again within a minute, and open it after ${inA(codex?.state === "finished" ? grace + 120_000 : 2 * grace + 120_000)}.`); }
  }
  if (stopped) say("\nYou stopped the test. This is what came so far.");
}
