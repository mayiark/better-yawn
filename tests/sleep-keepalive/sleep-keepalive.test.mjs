// node --test    Fakes only: no root, no request to macOS, no real sleep and no power setting is touched.
import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { execFileSync, spawn } from "node:child_process";
import { NAME, arrivals, blocker, causeOf, clockWakes, compare, judge, leftovers, plainAddress, planned, readChip, readPacket, readRequests, refusal, schedule, verdict } from "./judge.mjs";
import { startLocal } from "../server-wake/local-server.mjs";

const here = import.meta.dirname;
const wait = (ms) => new Promise((done) => setTimeout(done, ms));
// A packet as the Wi-Fi driver logs it, from 203.0.113.7 port 443 to 192.0.2.5.
const packet = (port) => "080045000034000040003306" + "0000" + "cb007107" + "c0000205" + "01bb" + port.toString(16).padStart(4, "0") + "00000000";
const line = (time, eventMessage) => JSON.stringify({ timestamp: `2026-01-02 ${time}+0000`, eventMessage });
const at = (time) => Date.parse(`2026-01-02T${time}Z`);
const driver = [
  '{"a broken line',
  line("12:00:00.100000", "wlan0 [dk] mDNSOffloadConfigureKeepAlives@1195:fHandoff data: timeout: 900, kas.retryCount: 10, kas.retryInterval: 30"),
  line("12:00:00.100000", "wlan0 [dk] mDNSOffloadConfigureKeepAlives@1205:fHandoff data: l[192.0.2.5/50001] r[198.51.100.1/5223], seq[1] ack[2] ws[65535]"),
  line("12:00:00.200000", "wlan0 [dk] mDNSOffloadConfigureKeepAlives@1195:fHandoff data: timeout: 240, kas.retryCount: 10, kas.retryInterval: 30"),
  line("12:00:00.200000", "wlan0 [dk] mDNSOffloadConfigureKeepAlives@1205:fHandoff data: l[192.0.2.5/50002] r[203.0.113.7/443], seq[1] ack[2] ws[65535]"),
  line("12:10:01.000000", `wlan0 [dk] updateWoWReasonToIoReg@6079:Wake reason<E_RX_IP_PACKET:2> <${packet(50002)}>`),
  line("12:10:01.000000", "wlan0 [dk] handleTCPKeepAliveStatusAsyncCallBack@1196:TKO Socket count[16], Id 1, Status: 6/'Data Wakeup'"),
  line("12:20:01.000000", "wlan0 [dk] updateWoWReasonToIoReg@6079:Wake reason<E_CONNECTION_LOSS:5> <00020000>"),
].join("\n");

test("reads the handover, the wake reason and which connection it was", () => {
  const chip = readChip(driver);
  assert.deepEqual(chip.handovers.map((h) => [h.seconds, h.port]), [[900, 50001], [240, 50002]]);
  assert.deepEqual(chip.wakes[0], { at: at("12:10:01"), reason: "E_RX_IP_PACKET", packet: { from: "203.0.113.7", toPort: 50002 } });
  assert.deepEqual(chip.statuses.map((s) => s.status), ["Data Wakeup"]);
  const ports = [{ lane: "root", port: 50002, server: "203.0.113.7", from: 0 }];
  assert.equal(causeOf(at("12:10:01.5"), chip, [], ports).lane, "root");
  assert.match(causeOf(at("12:10:01.5"), chip, [], []).by, /another connection/);
  assert.equal(causeOf(at("12:20:01.5"), chip, [], ports).by, "a Wi-Fi drop");
  assert.equal(causeOf(at("12:30:01.5"), chip, [{ at: at("12:30:01"), kind: "schedule" }], ports).by, "a clock wake");
  assert.equal(causeOf(at("12:40:01.5"), chip, [], ports).by, null);
});
// The lines macOS 27 really wrote for keep-root and for Apple's push service, with other numbers.
const bonjour = (program, id, hash) => [
  `[${id}] DNSServiceCreateConnection START PID[77](${program})`,
  `[${id}->Rec0] DNSServiceRegisterRecord START -- name: <private> <dn:${hash}>, type: NULL, flags: 0x20, interface index: 0, client pid: 77 (${program}), name hash: <dn:${hash}>`,
  `mDNS_Register_internal: adding to active record list -- name: <private> <dn:${hash}>, type: NULL, rdata: <private> <rd:abc>`,
];
test("reads from the Bonjour log whether macOS accepted the request", () => {
  const got = (lines) => readRequests(lines.map((l) => line("12:00:00.1", l)).join("\n"));
  const apple = bonjour("apsd", "R1", "aaaa=="), ours = bonjour("keep-root", "R2", "b/b+==");
  const stop = "[R2] DNSServiceCreateConnection STOP PID[77](keep-root)";
  const all = got([...apple, ...ours]);
  assert.deepEqual(all.map((r) => [r.id, r.state, r.lines.length]), [["R2", "active", 3]]);
  assert.equal(refusal(all), null);
  assert.match(refusal(got(apple)), /never reached/);
  assert.match(refusal(got(ours.slice(0, 1))), /held back/);
  assert.match(refusal(got([...ours.slice(0, 2), apple[2]])), /did not keep/);
  assert.match(refusal(got([...ours, "[R2->Rec0] DNSServiceRegisterRecord Result -- event: ERROR"])), /with an error/);
  assert.match(refusal(got([...ours, stop])), /ended by itself/);
  assert.equal(refusal(got([...ours, stop, ...bonjour("keep-root", "R3", "cccc==")])), null); // after a reconnect
});
test("IPv6 packets show the sender only", () => {
  const p = readPacket("86dd6000000000200634" + "20010db8000000000000000000000001" + "20010db8");
  assert.deepEqual(p, { from: plainAddress("2001:db8::1"), toPort: null });
  assert.equal(plainAddress("2001:db8:0:0:0:0:0:1"), plainAddress("2001:db8::1"));
  assert.equal(readPacket("00020000"), null);
});

const M = 60_000;
const setup = (rounds, sleeps, wakes = [], macWakes = [], more = {}) => judge({
  ...more,
  rounds: rounds.map(([lane, forwarded, took], i) => ({ id: `r${i}`, lane, at: forwarded, forwarded, ...(took === null ? {} : { replied: forwarded + took }) })),
  sleeps, offset: 0, macWakes, contacts: { root: [0], user: [0], ordinary: [0] },
  chip: { wakes: wakes.map(([t, port]) => port ? { at: t, reason: "E_RX_IP_PACKET", packet: { from: "203.0.113.7", toPort: port } } : { at: t, reason: "E_CONNECTION_LOSS", packet: null }) },
  ports: [{ lane: "root", port: 1, server: "203.0.113.7", from: 0 }, { lane: "ordinary", port: 2, server: "203.0.113.7", from: 0 }, { lane: "user", port: 3, server: "203.0.113.7", from: 0 }],
});
test("every kind of round gets the right result", () => {
  const sleeps = [[M, 12 * M + 1500]];
  const one = (...a) => setup(...a)[0];
  const good = one([["root", 12 * M, 1700]], sleeps, [[12 * M + 900, 1]]);
  assert.equal(good.result, "PASS");
  assert.equal(good.quiet, 12);
  assert.equal(one([["root", 12 * M, 1700]], sleeps).result, "PASS"); // the log is silent
  assert.equal(one([["root", 12 * M, 1700]], sleeps, [[12 * M + 900, 9]]).result, "NOT COUNTED"); // Apple's connection
  assert.equal(one([["root", 12 * M, 1700]], sleeps, [[12 * M + 900, 2]]).result, "NOT COUNTED"); // our other one
  assert.equal(one([["root", 12 * M, 1700]], sleeps, [[12 * M + 900, 0]]).result, "NOT COUNTED"); // a Wi-Fi drop
  assert.equal(one([["root", 12 * M, 1700]], sleeps, [], [{ at: 12 * M + 900, kind: "schedule" }]).result, "NOT COUNTED");
  assert.equal(one([["root", 12 * M, 1700]], sleeps, [], [{ at: 12 * M + 900, kind: "network" }]).result, "PASS");
  assert.equal(one([["root", 12 * M, 9000]], sleeps, [[12 * M + 900, 1]]).result, "FAIL"); // too slow
  assert.equal(one([["root", 12 * M, null]], sleeps, [[12 * M + 900, 1]]).result, "FAIL");
  assert.equal(one([["root", 5 * M, null]], sleeps).result, "FAIL"); // slept on for 7 minutes
  assert.equal(one([["root", 20 * M, 100]], sleeps).result, "NOT COUNTED"); // already awake
});
test("says when a sleep had no handover, and doesn't blame a connection the router dropped", () => {
  const base = { sleeps: [[M, 12 * M]], offset: 0, macWakes: [], contacts: { root: [0], user: [0], ordinary: [0] }, ports: [{ lane: "root", port: 1, server: "203.0.113.7", from: 0 }] };
  const one = (lane, at, handovers) => judge({ ...base, rounds: [{ id: "r", lane, at, forwarded: at }], chip: { wakes: [], handovers } })[0];
  assert.match(one("root", 4 * M, [{ at: M, port: 9 }]).why, /had not handed/);
  assert.doesNotMatch(one("root", 4 * M, [{ at: M, port: 1 }]).why, /had not handed/);
  assert.doesNotMatch(one("root", 4 * M, undefined).why, /had not handed/);
  assert.equal(one("ordinary", 4 * M).result, "FAIL");
  assert.equal(one("ordinary", 8 * M).result, "NOT COUNTED");
  assert.deepEqual(arrivals([{ woke: 1, answered: 1 }, { woke: 1, answered: 130 }, { woke: 1, answered: null }, { answered: 0 }]), { sent: 3, came: 2, slowest: 130 });
});
test("only a wake by the connection's own message counts", () => {
  const sleeps = [[M, 12 * M + 1500], [13 * M, 24 * M + 1500]], strict = { strict: true, rootEnded: 12 * M + 5000 };
  const two = (first, second, more = strict) => setup([["root", 12 * M, 1700], ["user", 24 * M, 1600]], sleeps, [[12 * M + 900, first], [24 * M + 900, second]], [], more);
  assert.deepEqual(two(1, 3).map((r) => [r.result, r.alone]), [["PASS", false], ["PASS", true]]);
  assert.equal(two(1, 3, { strict: true, rootEnded: 14 * M })[1].alone, false); // the root part was still there when this sleep began
  assert.deepEqual(two(3, 1).map((r) => r.result), ["NOT COUNTED", "NOT COUNTED"]); // each looks alive because of the other
  const silent = setup([["user", 12 * M, 1700]], sleeps, [], [{ at: 12 * M + 900, kind: "network" }], strict)[0];
  assert.equal(silent.result, "NOT COUNTED");
  assert.match(silent.why, /doesn't say which connection/);
  const dropped = setup([["user", 24 * M, null]], sleeps, [[12 * M, 0]], [], strict)[0];
  assert.equal(dropped.dropped, true);
});
const list = (lane, ...rows) => rows.map(([result, quiet, more]) => ({ lane, result, quiet, ...more }));
test("the answer for one connection", () => {
  const say = (rows, handed, mode) => verdict(list("root", ...rows), "root", handed, mode);
  assert.match(say([["PASS", 2], ["PASS", 11]], true, "short"), /^YES/);
  assert.match(say([["PASS", 2], ["NOT COUNTED", 11]], true, "short"), /^PARTLY/);
  assert.match(say([["PASS", 2], ["FAIL", 11]], true, "short"), /^NOT RELIABLE/);
  assert.match(say([["FAIL", 2], ["FAIL", 11]], true, "short"), /^NO\./);
  assert.match(say([["PASS", 11]], false, "short"), /^NO\. macOS did not/);
  assert.match(say([["NOT COUNTED", 11]], true, "short"), /^NOT ENOUGH/);
  assert.match(say([["PASS", 15], ["PASS", 15]], true, "long"), /^NOT ENOUGH/);
  assert.match(say([["PASS", 15], ["PASS", 15], ["PASS", 15]], null, "long"), /^YES/);
});
test("does it need root?", () => {
  const good = [["PASS", 5], ["PASS", 12], ["PASS", 20]], bad = [["FAIL", 5], ["FAIL", 12], ["FAIL", 20]], alone = ["PASS", 52, { alone: true }], both = { root: true, user: true };
  const say = (root, user, handed = both) => compare([...list("root", ...root), ...list("user", ...user)], handed, "long");
  assert.match(say(good, [...good, alone]), /^NO\. It works without root/);
  assert.match(say(bad, [...good, alone]), /^NO\..*did worse/);
  assert.match(say(good, good), /^PROBABLY NOT/);
  assert.match(say(good, bad, { root: true, user: false }), /^YES\. macOS handed over/);
  assert.match(say(good, bad), /^YES\. In the same test/);
  assert.match(say(good, [...good, ["FAIL", 52]]), /^MAYBE/);
  assert.match(say(bad, bad), /^NOT KNOWN YET\. Both/);
  assert.match(say(good, [...good, ["FAIL", 52, { dropped: true }]]), /^NOT KNOWN YET.*Wi-Fi/);
  assert.match(say(good, [["NOT COUNTED", 12]]), /^NOT KNOWN YET\. Too little/);
  assert.match(say(bad, bad, { root: false, user: false }), /^NOT KNOWN YET/);
});
test("the plans", () => {
  for (const [mode, longest] of [["short", 11], ["long", 50]]) {
    const plan = schedule(mode, 0.5), of = (lane) => plan.filter((r) => r.lane === lane);
    assert.ok(plan.every((r, i) => Number.isInteger(r.at) && (i === 0 || r.at - plan[i - 1].at >= 2.5 * M))); // asleep again in between
    for (const lane of ["root", "user"]) assert.ok(of(lane).some((r, i, all) => i && r.at - all[i - 1].at >= 11 * M)); // longer than a quiet connection lasts
    assert.ok(of("user").at(-1).at - of("root").at(-1).at >= 3 * M); // the root part is gone by then
    assert.ok(of("user").some((r, i, all) => i && r.at - all[i - 1].at >= longest * M));
  }
  assert.ok(schedule("long", 0).at(-1).at <= 130 * M);
  for (const r of schedule("clock", 0, 270)) assert.equal((r.at / 1000) % 270, 135);
});
test("says why the Mac can't sleep", () => {
  assert.equal(blocker('  "SleepDisabled" = No\n', false), null);
  assert.match(blocker('  "SleepDisabled" = Yes\n', false), /keeps this Mac awake/);
  assert.match(blocker('  "SleepDisabled" = No\n', true), /Quit Yawn/);
  assert.match(blocker("", false), /can't be trusted/);
});
test("clock wakes: on time, missed, already awake", () => {
  const got = clockWakes([10 * M, 20 * M, 30 * M], [[5 * M, 10 * M + 1000], [15 * M, 24 * M]], []);
  assert.deepEqual(got.map((g) => g.result), ["ON TIME", "MISSED", "ALREADY AWAKE"]);
});
test("notices anything left behind, and leaves Apple's own wakes out", () => {
  const sched = (...rows) => "Scheduled power events:\n" + rows.map(([time, owner], i) => ` [${i}]  wake at 12/30/2099 ${time} by '${owner}'`).join("\n");
  const settings = "Battery Power:\n sleep 1";
  const before = { settings, sched: sched(["10:00:00", "com.apple.alarm.x"], ["11:00:00", "mine"]) };
  assert.equal(planned(before.sched).length, 1);
  assert.deepEqual(leftovers(before, { settings, sched: sched(["12:00:00", "com.apple.alarm.y"], ["11:00:00", "mine"]) }, 0), []);
  const left = leftovers(before, { settings, sched: sched(["11:00:00", "mine"], ["12:00:00", NAME]) }, 0);
  assert.equal(left.length, 1);
  assert.match(left[0], /sudo pmset schedule cancel wake "12\/30\/99 12:00:00" sh\.starlit\.yawn\.test/);
  assert.match(leftovers(before, { settings, sched: "" }, 0)[0], /is gone/);
  assert.match(leftovers(before, { settings: "sleep 0", sched: before.sched }, 0)[0], /settings/);
  const repeating = "Repeating power events:\n  wake at 8:00AM every day\n";
  assert.match(leftovers({ ...before, sched: repeating + before.sched }, before, 0)[0], /repeating/);
});

const dir = fs.mkdtempSync(path.join(os.tmpdir(), "yawn-sleep-self-"));
test.after(() => fs.rmSync(dir, { recursive: true, force: true }));
const build = (name, pretend) => {
  const out = path.join(dir, name + (pretend ? "-pretend" : ""));
  execFileSync("/usr/bin/cc", ["-O2", "-Wall", "-Wextra", "-Werror", ...(pretend ? ["-DPRETEND"] : []), "-framework", "IOKit", "-framework", "CoreFoundation", "-o", out, path.join(here, name + ".c")]);
  return out;
};
const start = (program, ...args) => {
  const child = spawn(program, args, { stdio: ["pipe", "pipe", "inherit"] });
  const it = { child, text: "", ended: new Promise((done) => child.on("close", done)) };
  child.stdout.on("data", (d) => (it.text += d));
  child.stdin.on("error", () => {});
  return it;
};
const until = async (check) => { for (let i = 0; !check(); i++) { assert.ok(i < 100, "took too long"); await wait(50); } };

test("both real root programs build without warnings and refuse to run without root", async () => {
  for (const [name, ...args] of [["keep-root", "240"], ["clock-root", "270", "10"]]) {
    const it = start(build(name, false), ...args);
    assert.equal(await it.ended, 2);
    assert.equal(it.text, "refused: needs sudo\n");
  }
});
test("keep-root takes connections, follows a new one, and ends with its input", async () => {
  const program = build("keep-root", true);
  const it = start(program, "240");
  it.child.stdin.write("192.0.2.5 50001 203.0.113.7 443\n");
  await until(() => it.text.includes("sent"));
  it.child.stdin.write("2001:db8::5 50002 2001:db8::1 443\n");
  await until(() => it.text.split("sent").length === 3);
  it.child.stdin.end();
  assert.equal(await it.ended, 0);
  assert.match(it.text, /ended\n$/);
  for (const line of ["", "ls", "192.0.2.5 50001 203.0.113.7 443 more", "192.0.2.5 0 203.0.113.7 443", "192.0.2.5 70000 203.0.113.7 443", "192.0.2.5 1 2001:db8::1 443", "192.0.2.300 1 203.0.113.7 443", "1".repeat(500)]) {
    const bad = start(program, "240");
    bad.child.stdin.write(line + "\n");
    assert.equal(await bad.ended, 2, line);
    assert.ok(!bad.text.includes("sent"), line);
  }
  for (const args of [[], ["59"], ["901"], ["240x"], ["240", "1"]]) assert.equal(await start(program, ...args).ended, 2);
});
test("the part without root refuses anything but an open connection to port 443, and ends with its input", async () => {
  const real = build("keep-root", false), pretend = build("keep-root", true);
  const nothing = start(real, "180", "socket"); // no file 3 at all
  assert.equal(await nothing.ended, 2);
  assert.equal(nothing.text, "refused: not a connection\n");
  const it = start(pretend, "180", "socket");
  await until(() => it.text.includes("sent"));
  it.child.stdin.end();
  assert.equal(await it.ended, 0);
  assert.equal(it.text, "ready\nsent\nended\n");
  for (const args of [["180", "sockets"], ["59", "socket"]]) assert.equal(await start(pretend, ...args).ended, 2);
});
test("clock-root cancels what it planned, however it is stopped", async () => {
  const program = build("clock-root", true);
  for (const stop of [(c) => c.stdin.end(), (c) => c.kill("SIGINT"), (c) => c.kill("SIGTERM"), (c) => c.kill("SIGHUP")]) {
    const it = start(program, "270", "10");
    await until(() => it.text.includes("ready"));
    stop(it.child);
    assert.equal(await it.ended, 0);
    const times = (word) => [...it.text.matchAll(new RegExp(`^${word} (\\d+)$`, "gm"))].map((m) => m[1]);
    assert.equal(times("wake").length, 10);
    assert.deepEqual(times("cancel"), times("wake"));
  }
  for (const args of [[], ["270"], ["59", "1"], ["270", "31"], ["270", "0"], ["270", "x"]]) assert.equal(await start(program, ...args).ended, 2);
});

const running = (folder) => { try { return execFileSync("/usr/bin/pgrep", ["-f", folder]).toString().trim(); } catch { return ""; } };
const begin = async (mode, rounds, sign = "Ready.") => {
  const server = await startLocal();
  const file = path.join(dir, `${mode}-${Math.random()}.log`);
  const temp = fs.mkdtempSync(path.join(dir, "tmp-"));
  const child = spawn(process.execPath, [path.join(here, "run.mjs"), mode, "--url", server.url, "--pretend", rounds, "--log", file], { env: { ...process.env, TMPDIR: temp } });
  const it = { child, server, file, temp, text: "", ended: new Promise((done) => child.on("close", done)) };
  for (const s of [child.stdout, child.stderr]) s.on("data", (d) => (it.text += d));
  for (let i = 0; !it.text.includes(sign); i++) { assert.ok(!child.exitCode && i < 300, it.text); await wait(50); }
  return it;
};
test("a whole run with pretend sleeps: the root part ends first, the other one stays", { timeout: 60_000 }, async () => {
  const it = await begin("long", "root:8,user:17");
  try {
    const nap = async (ms) => { it.child.kill("SIGSTOP"); await wait(ms); it.child.kill("SIGCONT"); }; // "asleep" until just after a message
    await wait(1500);
    assert.equal(running(it.temp).split("\n").length, 2);
    await nap(7500);
    await until(() => running(it.temp).split("\n").length === 1);
    assert.match(running(it.temp), /^\d+$/);
    await wait(500);
    await nap(8000);
    assert.equal(await it.ended, 0, it.text);
    assert.match(it.text, /root +PASS +woke the Mac/);
    assert.match(it.text, /user +PASS +woke the Mac.*root part already gone/);
    assert.match(it.text, /WITH root: PARTLY[\s\S]*WITHOUT root: PARTLY[\s\S]*DOES YAWN NEED ROOT FOR THIS\?/);
    assert.match(it.text, /Checked: the root part has ended/);
    const log = fs.readFileSync(it.file, "utf8");
    assert.match(log, /keep-root: sent[\s\S]*root: finished/);
    assert.match(log, /keep-user: sent/);
    assert.deepEqual(fs.readdirSync(it.temp), []);
  } finally { it.server.stop(); }
});
test("the check ends by itself without waiting for a sleep", { timeout: 60_000 }, async () => {
  const it = await begin("check", "root:60", "RESULT");
  try {
    assert.equal(await it.ended, 0, it.text);
    assert.match(it.text, /RESULT: macOS accepts both[\s\S]*nothing is left behind/);
    assert.deepEqual(fs.readdirSync(it.temp), []);
  } finally { it.server.stop(); }
});
test("a connection that dies is replaced and handed over again", { timeout: 60_000 }, async () => {
  const it = await begin("short", "root:9,user:10");
  try {
    for (const lane of ["root", "user"]) [...it.server.macs.values()][0].sockets.get(lane).destroy();
    assert.equal(await it.ended, 0, it.text);
    for (const name of ["keep-root", "keep-user"]) assert.equal(fs.readFileSync(it.file, "utf8").split(`${name}: sent`).length, 3);
    assert.match(it.text, /Lost and made again: 1 time[\s\S]*Lost and made again: 1 time/);
  } finally { it.server.stop(); }
});
test("all parts end when the test is stopped or crashes", { timeout: 60_000 }, async () => {
  for (const [mode, signal] of [["clock", "SIGINT"], ["clock", "SIGKILL"], ["short", "SIGINT"], ["short", "SIGHUP"], ["short", "SIGKILL"]]) {
    const it = await begin(mode, "root:60");
    try {
      assert.equal(running(it.temp).split("\n").length, 2);
      it.child.kill(signal);
      await it.ended;
      await until(() => !running(it.temp));
      if (signal !== "SIGKILL") assert.match(it.text, /Stopped early[\s\S]*nothing is left behind/);
    } finally { it.server.stop(); }
  }
});
