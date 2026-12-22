#!/usr/bin/env node
// Lid test: what does this Mac really do while it is locked with the lid closed?
//
//   node run.mjs A      without Yawn. Lid closed for 3 minutes.
//   node run.mjs B      with Yawn holding the Mac awake. Lid closed for 10 minutes.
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
import { makeJobs, run, stopAll } from "./jobs.mjs";
import { cleaner } from "./private.mjs";

const { values: o, positionals } = parseArgs({ allowPositionals: true, options: {
  ssh: { type: "string" }, keychain: { type: "boolean", default: false },
  // For the self-test only: a pretend recorder, fewer jobs, shorter times (in seconds).
  pretend: { type: "string" }, jobs: { type: "string" }, dir: { type: "string", default: import.meta.dirname },
  first: { type: "string", default: "20" }, every: { type: "string", default: "200" }, after: { type: "string", default: "10" }, "min-awake": { type: "string", default: "300" },
} });
const part = { a: "A", b: "B", try: "try" }[(positionals[0] ?? "").toLowerCase()];
const fail = (text) => { console.error(text); process.exit(1); };
if (!part) fail("Use: node run.mjs A, node run.mjs B, or node run.mjs try");
if (process.platform !== "darwin") fail("This test only runs on a Mac.");
if (process.getuid() === 0) fail("Run it without sudo.");
if (o.ssh && !/^(ssh:\/\/|[\w.-]+@[\w.-]+:)[^\s]+$/.test(o.ssh)) fail("--ssh needs an address like git@host:owner/repo.git");
if (part === "A" && (o.ssh || o.keychain)) fail("--ssh and --keychain only do something in part B.");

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
for (const signal of ["SIGINT", "SIGTERM", "SIGHUP"]) process.on(signal, () => { console.log("\nStopped early, no result."); process.exit(1); });

// ---- Start watching ----

say({ A: "Lid test, part A: without Yawn.", B: "Lid test, part B: with Yawn holding the Mac awake.", try: "Trying everything out for 20 seconds. Keep the lid open." }[part]);
if (o.pretend) {
  program = process.execPath;
  recorder = spawn(process.execPath, [o.pretend], { stdio: ["pipe", "pipe", "inherit"] });
} else {
  program = path.join(tmp, "recorder");
  const built = await run("/usr/bin/xcrun", ["swiftc", "-suppress-warnings", "-O", path.join(import.meta.dirname, "recorder.swift"), "-o", program], { seconds: 90 });
  if (!built.ok) fail("Could not build the recorder. Is Xcode installed?");
  recorder = spawn(program, ["watch"], { stdio: ["pipe", "pipe", "ignore"] });
}
recorder.on("exit", () => { if (!over) { say("The recorder stopped by itself, so there is no result."); process.exit(1); } });
readline.createInterface({ input: recorder.stdout }).on("line", (line) => heard(JSON.parse(line)));
for (let i = 0; !events.some((e) => e.k === "displays"); i++) { if (i > 100) fail("The recorder says nothing."); await pause(100); }
if (part !== "try" && now.displays.some(looksExternal)) fail("Unplug the external display first, then start again.");
if (part === "A" && now.block) fail("Something is blocking sleep, probably Yawn. Quit it, wait 30 seconds, then start again.");

// ---- Jobs, once with the lid open so there is something to compare with ----

const jobs = part === "A" ? [] : makeJobs({ tmp, recorder: program, ssh: o.ssh, keychain: o.keychain })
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

if (part === "try") while (Date.now() - began < 20_000) await pause(200);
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
say(`\n==== RESULT, ${part === "try" ? "lid open" : `part ${part}`} ====`);
for (const a of analyse({ part, events, jobs: tried, sleepLog, minAwake: Number(o["min-awake"]) })) say(`${a.n}. ${a.verdict.padEnd(7)} ${a.title}\n   ${a.says}`);
say(`\nSaved to: ${path.basename(file)}`);
process.exit(0);
