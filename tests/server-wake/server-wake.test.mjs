// node --test    (uses a pretend sleep: the test script is frozen for a few seconds, no power settings are touched)
import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { spawn } from "node:child_process";
import { analyse, plan } from "./analyse.mjs";
import { frame, readFrames } from "./ws.mjs";
import { startLocal } from "./local-server.mjs";

const round = (id, at, took, lane = "plain") => ({ id, lane, at, forwarded: at, ...(took === null ? {} : { replied: at + took }) });

test("messages survive being split into pieces", () => {
  for (const masked of [true, false]) for (const text of ["hi", "x".repeat(125), "y".repeat(126), "é".repeat(900)]) {
    const got = [];
    let rest = Buffer.alloc(0);
    for (const byte of Buffer.concat([frame(1, text, masked), frame(1, "end", masked)])) {
      rest = readFrames(Buffer.concat([rest, Buffer.from([byte])]), (op, data) => got.push(data.toString()));
    }
    assert.deepEqual(got, [text, "end"]);
  }
});
test("verdicts", () => {
  const sleeps = Array.from({ length: 6 }, (_, i) => [i * 100_000, i * 100_000 + 61_000]);
  const at = (i) => i * 100_000 + 60_000;
  const run = (times) => analyse(times.map((t, i) => round("r" + i, at(i), t)), sleeps).lanes.plain.verdict;
  assert.equal(run([1000, 1000, 1000, 1000, 1000]), "PASS");
  assert.equal(run([1000, 1000, 9000, 1000, 1000]), "SLOW");
  assert.equal(run([1000, null, 1000, 1000, 1000]), "UNRELIABLE");
  assert.equal(run([null, null, null, null, null]), "FAIL");
  assert.equal(run([1000, 1000]), "NOT ENOUGH");
});
test("wakes while already awake are not counted, and clocks that differ are corrected", () => {
  const r = analyse([round("a", 70_000, 100), round("b", 1_050_000, 1000)], [[0, 51_000], [200_000, 300_000]], 1_000_000);
  assert.equal(r.rows[0].asleepFor, null);
  assert.equal(r.rows[1].asleepFor, 50);
});
test("planned gaps stay in range and lanes take turns", () => {
  const list = plan({ start: 0, count: 20, minGap: 180, maxGap: 300, lanes: ["a", "b"] });
  list.forEach((r, i) => {
    const gap = r.at - (i ? list[i - 1].at : 0);
    assert.ok(gap >= 180_000 && gap <= 300_000);
    assert.equal(r.lane, i % 2 ? "b" : "a");
  });
  // The clock offset can end in half a millisecond, and the relay refuses times that aren't whole.
  assert.ok(plan({ start: 0.5, count: 2, minGap: 5, maxGap: 6, lanes: ["a"] }).every((r) => Number.isInteger(r.at)));
});
test("whole run with a pretend sleep", { timeout: 60_000 }, async () => {
  const server = await startLocal();
  const log = path.join(fs.mkdtempSync(path.join(os.tmpdir(), "yawn-")), "run.log");
  const child = spawn(process.execPath, [new URL("run.mjs", import.meta.url).pathname,
    "--url", server.url, "--rounds", "2", "--min", "8", "--max", "8", "--log", log, "--no-sleep-log"]);
  let text = "";
  child.stdout.on("data", (d) => (text += d));
  child.stderr.on("data", (d) => (text += d));
  const wait = (ms) => new Promise((r) => setTimeout(r, ms));
  while (!text.includes("Ready.")) { assert.equal(child.exitCode, null, text); await wait(50); }
  await wait(2000);
  child.kill("SIGSTOP");               // "asleep" from 2 s to 9 s; round 1 is sent at 8 s
  await wait(7000);
  child.kill("SIGCONT");
  await wait(9000);                    // round 2 is sent at 16 s, while "awake"
  const { rounds } = (await [...server.macs.values()][0].core.results()).body;
  child.kill("SIGKILL");
  server.stop();
  const saved = fs.readFileSync(log, "utf8");
  assert.match(saved, /slept \d/);
  const took = rounds.map((r) => r.replied - r.forwarded);
  assert.ok(took[0] > 500 && took[0] < 2500, `round 1 took ${took[0]}`);
  assert.ok(took[1] < 500, `round 2 took ${took[1]}`);
});
