// node --test battery.test.mjs    (pretend nights only: nothing sleeps and no settings are touched)
import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { execFileSync } from "node:child_process";
import { readSleepLog, wakeKind } from "./sleep-log.mjs";
import { compare, measureNight, readBattery } from "./sums.mjs";

const HOUR = 3.6e6, FULL = 6000, MV = 11580;
const look = (hour, percent, extra = {}) => ({ at: hour * HOUR, lid: true, charger: false, mah: (FULL * percent) / 100, full: FULL, mv: MV, ...extra });
const close = (got, want, room = 0.05) => assert.ok(Math.abs(got - want) < room, `got ${got}, wanted ${want}`);
const night = (kind, used, extra = {}) => ({ date: "2027-01-01", kind, used, hours: 8, chargerHours: 0, from: 80, to: 70, awakeMinutes: 9, why: null,
  wakes: { schedule: 32, network: 8, charger: 0, person: 0, other: 0 }, ...extra });
const nights = (yawn, without, extra) => [...yawn.map((u) => night("yawn", u, extra)), ...without.map((u) => night("without", u))];

test("reads the sleep log", () => {
  const log = `2027-01-15 08:00:00 +0000 Sleep               \tEntering Sleep state due to 'Maintenance Sleep':TCPKeepAlive=active Using Batt (Charge:50%) 901 secs
2027-01-15 08:00:01 +0000 Wake Requests       \t[process=dasd request=SleepService deltaSecs=900 wakeAt=2027-01-15 08:15:01 info="x"]
2027-01-15 08:15:01 +0000 DarkWake            \tDarkWake from Deep Idle [CDNP] : due to NUB.SPMI0Sw3IRQ nub-spmi0.0x02 rtc/Maintenance Using BATT (Charge:50%) 20 secs
2027-01-15 08:20:00 +0000 Wake                \tWake from Deep Idle [CDNVA] : due to smc.sysState.Wake(0x70070000) lid SMC.OutboxNotEmpty Using AC (Charge:49%)`;
  assert.deepEqual(readSleepLog(log).map((e) => [e.what, e.kind, e.charger, e.percent]),
    [["sleep", null, false, 50], ["wake", "schedule", false, 50], ["wake", "person", true, 49]]);
  assert.equal(readSleepLog(log)[0].at, Date.UTC(2027, 0, 15, 8, 0, 0));
  assert.equal(wakeKind("smc.sysState.Wake(0x70070000) wifibt SMC.OutboxNotEmpty/"), "network");
  assert.equal(wakeKind("smc.sysState.Wake USB-C_plug SMC.OutboxNotEmpty"), "charger");
  for (const reason of ["rtc/Maintenance", "rtc/UserActivity Assertion", "rtc/", "rtc"]) assert.equal(wakeKind(`NUB.SPMI0Sw3IRQ nub-spmi0.0x02 ${reason}`), "schedule");
  for (const reason of ["HID Activity", "UserActivity Assertion", "smc.sysState.Wake(0x70070000) lid SMC.OutboxNotEmpty/HID Activity"]) assert.equal(wakeKind(reason), "person");
});
test("reads the battery, in both layouts macOS uses", () => {
  const now = readBattery(`      "ExternalConnected" = No\n      "Voltage" = 11400\n      "BatteryData" = {"FullChargeCapacity"=6000,"RemainingCapacity"=3000,"TrueRemainingCapacity"=0}`);
  assert.deepEqual([now.charger, now.mah, now.full, now.mv], [false, 3000, 6000, 11400]);
  const older = readBattery(`      "ExternalConnected" = Yes\n      "AppleRawCurrentCapacity" = 3000\n      "AppleRawMaxCapacity" = 6000\n      "Voltage" = 11500`);
  assert.deepEqual([older.charger, older.percent], [true, 50]);
  assert.equal(readBattery("nothing here"), null);
});
test("a plain night, scaled to 8 hours", () => {
  const r = measureNight([look(0, 80, { lid: false }), look(10, 75, { lid: false })]); // the lid can close and open between two looks
  close(r.used, 4);
  assert.equal(r.why, null);
});
test("different starting levels give the same answer for the same energy", () => {
  const high = measureNight([look(0, 90, { mv: 12400 }), look(8, 86, { mv: 12400 })]);
  const low = measureNight([look(0, 40, { mv: 11160 }), look(8, 40 - (4 * 12400) / 11160, { mv: 11160 })]);
  close(high.used, low.used);
});
test("charger time is left out", () => {
  const plugged = measureNight([look(0, 80), look(5, 75), look(6, 95, { charger: true }), look(7, 100, { charger: true }), look(12, 95)]);
  close(plugged.hours, 5);
  close(plugged.chargerHours, 7);
  close(plugged.used, 8);
  const between = measureNight([look(0, 80), look(5, 75), look(10, 75)], [{ at: 7 * HOUR, what: "wake", kind: "charger", charger: true }]);
  close(between.hours, 5);
  const silent = measureNight([look(0, 80), look(5, 75), look(10, 90)]);
  close(silent.hours, 5);
});
test("nights that can't count say why", () => {
  assert.match(measureNight([look(0, 80), look(2, 79)]).why, /only 2.0 h/);
  assert.match(measureNight([look(0, 12), look(8, 5)]).why, /too low/);
  const open = { lid: false };
  assert.match(measureNight([look(0, 80, open), look(0.001, 80, open)]).why, /never closed/);
});
test("wakes are sorted by cause, and opening the lid isn't one", () => {
  const wake = (hour, kind) => ({ at: hour * HOUR, what: "wake", kind, charger: false });
  const r = measureNight([look(0, 80), look(3, 79), look(3.001, 79), look(8, 76, { lid: false })],
    [wake(3, "network"), wake(4, "schedule"), wake(5, "schedule"), wake(7.999, "person")]);
  assert.deepEqual(r.wakes, { schedule: 2, network: 1, charger: 0, person: 0, other: 0 });
  close(r.awakeMinutes, 0.06, 0.001);
});
test("verdicts", () => {
  assert.equal(compare(nights([9, 9, 9, 9], [1, 1, 1, 1, 1])).verdict, "NOT ENOUGH");
  assert.equal(compare(nights([5, 6, 5, 6, 5], [1, 2, 1, 2, 1])).verdict, "USES MORE");
  assert.equal(compare(nights([1, 2, 1, 2, 1], [5, 6, 5, 6, 5])).verdict, "USES LESS");
  assert.equal(compare(nights([1, 4, 2, 3, 1], [2, 3, 1, 4, 1])).verdict, "NO CLEAR DIFFERENCE");
  assert.equal(compare(nights([2, 2, 2, 2, 2], [2, 2, 2, 2, 2])).verdict, "NO CLEAR DIFFERENCE");
  const bad = night("yawn", 60, { why: "the battery got too low" });
  assert.equal(compare([...nights([2, 2, 2, 2], [2, 2, 2, 2, 2]), bad]).verdict, "NOT ENOUGH");
});
test("same nights by luck are rarely called different", () => {
  let seed = 7, wrong = 0;
  const random = () => (seed = (seed * 48271) % 2147483647) / 2147483647;
  const bell = () => 2 + Math.sqrt(-2 * Math.log(random())) * Math.cos(2 * Math.PI * random());
  const five = () => Array.from({ length: 5 }, bell);
  for (let i = 0; i < 2000; i++) if (compare(nights(five(), five())).verdict !== "NO CLEAR DIFFERENCE") wrong++;
  assert.ok(wrong / 2000 < 0.06, `wrong ${wrong} times in 2000`);
});
test("warns when the nights weren't alike", () => {
  const busy = { from: 30, wakes: { schedule: 90, network: 8, charger: 0, person: 0, other: 0 } };
  assert.equal(compare(nights([2, 2, 2, 2, 2], [2, 2, 2, 2, 2], busy)).warnings.length, 2);
});
test("the compare command, start to finish", () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "yawn-"));
  const file = path.join(dir, "nights.log");
  const show = () => execFileSync(process.execPath, [path.join(import.meta.dirname, "battery.mjs"), "compare", "--log", file]).toString();
  assert.match(show(), /No nights saved/);
  fs.writeFileSync(file, nights([5, 6, 5, 6, 5], [1, 2, 1, 2, 1]).map((n) => JSON.stringify(n) + "\n").join(""));
  assert.match(show(), /USES MORE: nights with Yawn used about 4\.0 points more/);
  fs.rmSync(dir, { recursive: true });
});
