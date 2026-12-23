// node --test    (pretend data, plus the real recorder for a few seconds with the lid as it is)
import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { execFileSync, spawn } from "node:child_process";
import { analyse, plainReason, readSleepLog } from "./analyse.mjs";
import { conclusion, judge, lastWork } from "./codex.mjs";
import { run } from "./jobs.mjs";
import { cleaner } from "./private.mjs";

const here = import.meta.dirname;
const S = 1000, START = 1_000_000_000_000;
const own = { active: true, builtIn: true, vendor: 1552, width: 1, height: 1 };
const other = (vendor) => ({ active: true, builtIn: false, vendor, width: 1, height: 1 });
/// Ten minutes closed, from 10 s to 610 s. Every part can be changed.
function story({ list = [other(0)], close = 0.1, open = 0.1, late = 0.4, locked = true, held = true, extra = [] } = {}) {
  const at = (s, k, values) => ({ t: START + s * S, k, ...values });
  return [
    at(0, "lid", { closed: false, first: true }), at(0, "block", { on: held }), at(0, "locked", { on: false }),
    at(1, "displays", { closed: false, list: [own] }), at(10, "lid", { closed: true }), at(12, "locked", { on: locked }),
    ...(close === null ? [] : [at(10 + close, "message", { closed: true })]),
    ...[20, 30, 40].map((s) => at(s, "displays", { closed: true, list })),
    at(100, "timers", { main: 0.01, renewal: late, background: 0.01 }),
    at(610, "lid", { closed: false }), at(610 + open, "message", { closed: false }), at(620, "timers", { main: 0 }), ...extra,
  ].sort((a, b) => a.t - b.t);
}
const slept = (from, seconds) => ({ t: START + (from + seconds) * S, k: "slept", from: START + from * S, seconds });
const verdicts = (events, more = {}) => analyse({ part: "B", events, ...more }).map((a) => a.verdict);
const job = (round, ok, counted = round > 0) => ({ name: "build", round, ok, why: ok ? "" : "failed", counted });

test("a good part B", () => {
  assert.deepEqual(verdicts(story(), { jobs: [job(0, true), job(1, true)] }), ["PASS", "PASS", "PASS", "PASS", "PASS"]);
});
test("1: only a display with a known maker fools Yawn", () => {
  for (const vendor of [0, 0xffffffff, 0x756e6b6e]) assert.equal(verdicts(story({ list: [other(vendor)] }))[0], "PASS");
  assert.equal(verdicts(story({ list: [] }))[0], "PASS");
  assert.equal(verdicts(story({ list: [other(1552)] }))[0], "FAIL");
});
test("2: late, missing and stale lid messages", () => {
  assert.equal(verdicts(story({ close: 5 }))[1], "FAIL");
  assert.equal(verdicts(story({ close: null }))[1], "FAIL");
  // The message came at once, but the lid still read "open", so Yawn would have missed it.
  const stale = { t: START + 10 * S, k: "message", closed: false };
  assert.equal(verdicts(story({ close: null, extra: [stale] }))[1], "FAIL");
  // Time asleep is not the message's fault.
  assert.equal(verdicts(story({ close: 60, extra: [slept(10.5, 59)] }))[1], "PASS");
});
test("3: late timers, an unlocked Mac and too little time", () => {
  assert.equal(verdicts(story({ late: 5 }))[2], "FAIL");
  assert.equal(verdicts(story({ extra: [{ t: START + 200 * S, k: "late", timer: "main", seconds: 9 }] }))[2], "FAIL");
  assert.equal(verdicts(story({ locked: false }))[2], "UNKNOWN");
  assert.equal(verdicts(story({ extra: [slept(20, 500)] }))[2], "UNKNOWN");
  assert.equal(verdicts(story(), { part: "A" })[2], "UNKNOWN");
});
test("4: sleep with and without Yawn", () => {
  const wake = [{ t: START + 400 * S, kind: "DarkWake", reason: "wifibt" }];
  const a = (events, sleepLog = wake) => verdicts(events, { part: "A", sleepLog })[3];
  assert.equal(a(story({ held: false, extra: [slept(15, 385)] })), "PASS");
  assert.equal(a(story({ held: false, extra: [slept(15, 385)] }), []), "UNKNOWN");
  assert.equal(a(story({ held: false })), "FAIL");
  assert.equal(a(story({ held: true })), "UNKNOWN");
  assert.equal(verdicts(story({ extra: [slept(100, 20)] }))[3], "FAIL");
  assert.equal(verdicts(story({ held: false, extra: [slept(100, 20)] }))[3], "UNKNOWN");
  // Yawn let go after 490 s and the Mac slept 3 s later: that is what it should do.
  const end = { t: START + 500 * S, k: "block", on: false };
  const good = analyse({ part: "B", events: story({ extra: [end, slept(503, 100)] }) })[3];
  assert.equal(good.verdict, "PASS");
  assert.match(good.says, /slept 3\.0 s later/);
});
test("5: a job only counts if it worked with the lid open and ran while locked", () => {
  const five = (jobs) => verdicts(story(), { jobs })[4];
  assert.equal(five([job(0, true), job(1, true), job(2, false)]), "FAIL");
  assert.equal(five([job(0, false), job(1, false)]), "UNKNOWN");
  assert.equal(five([job(0, true), job(1, false, false)]), "UNKNOWN");
});
test("a lid that never closed gives no answers", () => {
  assert.deepEqual(verdicts(story().filter((e) => e.t < START + 5 * S)), Array(5).fill("UNKNOWN"));
});
test("the macOS sleep log", () => {
  const log = ["2027-01-15 08:00:00 +0000 Sleep               \tEntering Sleep state due to 'Clamshell Sleep':TCPKeepAlive=active Using Batt (Charge:50%) 180 secs",
    "2027-01-15 08:03:00 +0000 DarkWake            \tDarkWake from Deep Idle [CDNP] : due to smc.sysState.Wake(0x70070000) wifibt SMC.OutboxNotEmpty/ Using BATT (Charge:50%) 15 secs",
    "2027-01-15 08:03:00 +0000 Assertions          \tPID 1(SomeApp) Created PreventUserIdleSystemSleep",
    "2027-01-15 08:04:00 +0000 Wake                \tWake from Deep Idle [CDNVA] : due to smc.sysState.Wake(0x70070000) lid SMC.OutboxNotEmpty/HID Activity Using BATT (Charge:50%)"].join("\n");
  const from = Date.parse("2027-01-15T07:59:00Z"), found = readSleepLog(log, from, from + 600 * S);
  assert.deepEqual(found.map((e) => [e.kind, plainReason(e.reason)]), [["Sleep", "the lid closing"], ["DarkWake", "Wi-Fi or Bluetooth"], ["Wake", "the lid"]]);
  assert.deepEqual(found.map((e) => (e.t - from) / S), [60, 240, 300]);
  assert.equal(readSleepLog(log, from + 200 * S, from + 250 * S).length, 1);
});
test("nothing private reaches a log", () => {
  const clean = cleaner("git@code.example.com:a/b.git", ["/Users/sam", "Sam Example", "Sam", "Sams-Mac.local", "Sams-Mac"]);
  const text = clean("Sam Example on Sams-Mac.local /Users/sam/x /Users/kim/y 192.168.1.20 fe80::1c2a:3bff:fe4d:5e6f a4:83:e7:12:34:56 sam@example.com git@code.example.com:a/b.git");
  assert.doesNotMatch(text, /sam|kim|192|fe80|a4:83|example/i);
  assert.equal(clean('08:30:15.123 timers {"main":0.01}'), '08:30:15.123 timers {"main":0.01}');
});
test("a job that hangs is stopped, with everything it started", async () => {
  const began = Date.now();
  const hung = await run("/bin/sh", ["-c", "sleep 47.123 & sleep 47.123"], { seconds: 0.5 });
  assert.equal(hung.why, "too slow");
  assert.ok(Date.now() - began < 4000);
  assert.throws(() => execFileSync("/usr/bin/pgrep", ["-f", "sleep 47.123"]));
});


/// Codex works from 0 to 300 s, the lid is closed from 40 s to 900 s, Yawn lets go at 605 s and the Mac sleeps at 610 s.
function withCodex({ done = 300, letGo = 605, sleeps = [slept(610, 280)], open = 900, extra = [] } = {}) {
  const at = (s, k, values) => ({ t: START + s * S, k, ...values });
  return [at(-10, "lid", { closed: false }), at(-10, "block", { on: false }), at(2, "block", { on: true }), at(40, "lid", { closed: true }), at(open, "lid", { closed: false }),
    ...Array.from({ length: 60 }, (_, i) => i * 5).filter((s) => s <= 300).map((s) => at(s, "codex", { last: START + s * S, state: "works", ended: null })),
    ...(done === null ? [] : [at(done + 3, "codex", { last: START + done * S, state: "finished", ended: START + done * S })]),
    ...(letGo === null ? [] : [at(letGo, "block", { on: false })]), at(100, "look", { charger: false }), ...sleeps, ...extra].sort((a, b) => a.t - b.t);
}
test("Codex: passes only if the Mac was awake for the work and slept afterwards", () => {
  const all = (story) => judge(withCodex(story)).map((a) => a.verdict), end = (story) => conclusion(judge(withCodex(story)));
  assert.deepEqual(all(), Array(5).fill("PASS"));
  assert.match(end(), /^YES/);
  assert.match(end({ sleeps: [slept(100, 30), slept(610, 280)] }), /^NO\. It slept 60 s after/);
  assert.match(end({ letGo: 320, sleeps: [slept(325, 500)] }), /^NO\. It took 20 s/);
  assert.match(end({ letGo: 1000, sleeps: [], open: 1300 }), /^NO\. It took 11.7 min/);
  assert.match(end({ sleeps: [] }), /^NO\. It didn't sleep/);
  assert.match(end({ letGo: null, sleeps: [], open: 500 }), /^NOT KNOWN YET\. It hadn't let go/);
  assert.match(end({ done: null, letGo: null, sleeps: [], open: 200 }), /^NOT KNOWN YET.*hadn't finished/);
  assert.match(end({ extra: [{ t: START + 200 * S, k: "look", charger: true }] }), /^NOT KNOWN YET\. The charger/);
  assert.match(end({ extra: [{ t: START + 200 * S, k: "other" }] }), /^NOT KNOWN YET\. Claude Code/);
  assert.match(conclusion(judge(withCodex().filter((e) => e.k !== "lid"))), /^NOT KNOWN YET\. The lid was never closed/);
});
test("Codex: what it last did comes from file names and times only", () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "yawn-lidtest-"));
  try {
    const put = (name, s) => { fs.writeFileSync(path.join(dir, name), "not even JSON"); fs.utimesSync(path.join(dir, name), s, s); };
    assert.equal(lastWork(dir, "codex"), null);
    assert.equal(lastWork(path.join(dir, "none"), "codex"), null);
    put("codex_old_UserPromptSubmit.json", 100); put("codex_old_Stop.json", 900); put("claude_x_UserPromptSubmit.json", 950);
    put("codex_new_UserPromptSubmit.json", 500); put("codex_new_Stop.json", 400); put("codex_new_PreModelRequest.json", 520); put("codex_new_Notification.json", 990);
    assert.deepEqual(lastWork(dir, "codex"), { since: 500_000, last: 520_000, state: "works", ended: null });
    put("codex_new_PermissionRequest.json", 530);
    assert.equal(lastWork(dir, "codex").state, "asks");
    put("codex_new_Stop.json", 600);
    assert.deepEqual(lastWork(dir, "codex"), { since: 500_000, last: 600_000, state: "finished", ended: 600_000 });
  } finally { fs.rmSync(dir, { recursive: true, force: true }); }
});
for (const [fault, end] of [["", /DID IT PASS\? YES\..*\n$/], ["slept", /DID IT PASS\? NO\. It slept.*\n$/], ["early", /Too early[\s\S]*DID IT PASS\? NOT KNOWN YET\..*\n$/]]) {
  test(`whole Codex part with a pretend lid${fault && `: ${fault}`}`, async () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "yawn-lidtest-")), folder = path.join(dir, "events");
    fs.mkdirSync(folder);
    try {
      const child = spawn(process.execPath, [path.join(here, "run.mjs"), "codex", "--pretend", path.join(here, "pretend.mjs"), "--dir", dir, "--events", folder, "--grace", "2", "--look", "0.2", "--after", "0.3"],
        { env: { ...process.env, STORY: "codex", FAULT: fault, EVENTS: folder } });
      let text = "";
      for (const from of [child.stdout, child.stderr]) from.on("data", (d) => (text += d));
      assert.equal(await new Promise((done) => child.on("exit", done)), 0, text);
      assert.match(text, /Paste this into a new Codex chat[\s\S]*Close the lid now/);
      assert.match(text, end);
      const log = fs.readFileSync(path.join(dir, fs.readdirSync(dir).find((f) => f.endsWith(".log"))), "utf8");
      assert.match(log, /lid closed, Yawn holds, Codex works/);
      assert.doesNotMatch(log, /made-up/);
    } finally { fs.rmSync(dir, { recursive: true, force: true }); }
  });
}

async function wholeRun(part, extra) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "yawn-lidtest-"));
  const child = spawn(process.execPath, [path.join(here, "run.mjs"), part, "--pretend", path.join(here, "pretend.mjs"), "--dir", dir, "--after", "0.5", "--min-awake", "2", ...extra],
    { env: { ...process.env, STORY: part } });
  let text = "";
  for (const from of [child.stdout, child.stderr]) from.on("data", (d) => (text += d));
  const code = await new Promise((done) => child.on("exit", done));
  const logs = fs.readdirSync(dir);
  fs.rmSync(dir, { recursive: true });
  assert.equal(code, 0, text);
  assert.equal(logs.length, 1);
  return [...text.matchAll(/^\d\. (\w+)/gm)].map((m) => m[1]);
}
test("whole part A with a pretend lid", { timeout: 20_000 }, async () => {
  assert.deepEqual(await wholeRun("A", []), ["PASS", "PASS", "UNKNOWN", "UNKNOWN", "UNKNOWN"]);
});
test("whole part B with a pretend lid", { timeout: 20_000 }, async () => {
  assert.deepEqual(await wholeRun("B", ["--jobs", "localhost,folder", "--first", "0.3", "--every", "1"]), ["PASS", "PASS", "PASS", "PASS", "PASS"]);
});
test("the real recorder starts, reads, doesn't keep the Mac awake, and ends with its parent", { timeout: 60_000 }, async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "yawn-lidtest-")), program = path.join(dir, "recorder");
  try {
    execFileSync("/usr/bin/xcrun", ["swiftc", "-suppress-warnings", "-O", path.join(here, "recorder.swift"), "-o", program]);
    const child = spawn(program, ["watch"]);
    let text = "";
    child.stdout.on("data", (d) => (text += d));
    const kinds = () => new Set(text.split("\n").slice(0, -1).map((l) => JSON.parse(l).k));
    const missing = () => ["lid", "block", "locked", "displays", "timers"].filter((kind) => !kinds().has(kind));
    // The timers come last, after about 5 seconds, or later on a slow Mac.
    for (let i = 0; i < 300 && missing().length; i++) await new Promise((r) => setTimeout(r, 100));
    const holds = execFileSync("/usr/bin/pmset", ["-g", "assertions"]).toString();
    const ended = new Promise((done) => child.on("exit", done));
    child.stdin.end();
    await ended;
    assert.deepEqual(missing(), []);
    assert.ok(!holds.includes(`pid ${child.pid}(`));
  } finally { fs.rmSync(dir, { recursive: true, force: true }); }
});
