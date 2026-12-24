// node --test tests/phone/    (made-up log lines only; nothing is read from this Mac)
import test from "node:test";
import assert from "node:assert/strict";
import { lossesOf, readKept, readPower, report, sleepsOf } from "./day.mjs";

const at = (time, day = 2) => new Date(`2030-01-0${day}T${time}`).getTime();
const from = at("12:00:00", 1), now = at("12:00:00");
const yawn = (...lines) => lines.map(([time, text, pid = 1, day = 2]) => { const [what, code] = text.split(": "); return { at: at(time, day), what, code, pid }; });
const sleep = (time) => ({ at: at(time), what: "sleep" }), wake = (time, kind = "network") => ({ at: at(time), what: "wake", kind });
const full = (time, percent, charger = false) => ({ at: at(time), percent, charger });
const day = (lines, events = [], more = {}) => report({ from, now, yawn: yawn(...lines), power: { events, battery: more.battery ?? [], off: more.off ?? [] },
  kept: more.kept ?? [[from, Infinity]], times: (more.times ?? []).map((text) => ({ text, at: at(`${text}:00`) })) }).join("\n");
const up = ["01:00:00", "connected: 50002"], night = [sleep("02:00:00"), wake("04:00:00", "schedule"), sleep("04:00:05"), wake("07:00:00")];

test("reads what macOS writes about sleep, the battery and the connection", () => {
  const line = (time, eventMessage) => JSON.stringify({ timestamp: `2030-01-02 ${time}.000000+0000`, eventMessage }), utc = (time) => Date.parse(`2030-01-02T${time}Z`);
  const power = readPower([line("01:00:00", "Battery capacity change posted(0x1). Capacity:81 Source:Batt"), "{broken", '{"count":1,"finished":1}',
    line("01:00:01", "TCPKeepAliveState: active"), line("01:00:02", "TCPKeepAliveState: inactive"), line("01:00:02", "Entering Sleep state due to 'Clamshell Sleep'"),
    line("01:10:00", "DarkWake from Deep Idle [CDNP] : due to smc.x wifibt x/"), line("01:10:09", "DarkWake to FullWake from Deep Idle [CDNVA] : due to HID Activity"),
    line("02:00:00", "Battery capacity change posted(0x2). Capacity:82 Source:AC")].join("\n"));
  assert.deepEqual(power, {
    events: [{ at: utc("01:00:02"), what: "sleep", kind: null }, { at: utc("01:10:00"), what: "wake", kind: "network" }, { at: utc("01:10:09"), what: "wake", kind: "person" }],
    battery: [{ at: utc("01:00:00"), percent: 81, charger: false }, { at: utc("02:00:00"), percent: 82, charger: true }], off: [utc("01:00:02")] });
  assert.deepEqual(sleepsOf(power.events), [{ from: utc("01:00:02"), until: utc("01:10:00"), kind: "network" }]);
  // "Using AC" doesn't mean that the charger woke it.
  const woke = (why) => readPower(line("03:00:00", `DarkWake from Deep Idle [CDNP] : due to ${why} Using AC (Charge:82%)`)).events[0].kind;
  assert.deepEqual(["NUB.SPMI0Sw3IRQ nub-spmi0.0x02 rtc/Maintenance", "smc.x wifibt x/", "smc.x lid x/HID Activity", "smc.x USB-C_plug x"].map(woke), ["schedule", "network", "person", "charger"]);
  const ask = (id, time, program = "sh.starlit.yawn") => line(time, `[${id}->Rec0] DNSServiceRegisterRecord START -- name: <private> <dn:${id}==>, type: NULL, client pid: 7 (${program})`);
  const took = (id, time) => line(time, `mDNS_Register_internal: adding to active record list -- name: <private> <dn:${id}==>, type: NULL`);
  assert.deepEqual(readKept([ask("R1", "01:00:00"), took("R1", "01:00:01"), line("01:30:00", "[R1] DNSServiceCreateConnection STOP PID[7](sh.starlit.yawn)"),
    ask("R2", "01:30:01"), ask("R3", "01:31:00", "other"), took("R3", "01:31:00"), ask("R4", "02:00:00"), took("R4", "02:00:01")].join("\n")),
    [[utc("01:00:01"), utc("01:30:00")], [utc("02:00:01"), Infinity]]);
});

test("a press that woke the Mac, and one while it was awake", () => {
  const text = day([up, ["07:00:00", "press"], ["07:00:01", "answered"], ["07:03:00", "press"], ["07:03:00", "answered"]], night);
  assert.match(text, /arrived: 2 /);
  assert.match(text, /07:00:00 {2}WOKE THE MAC after 3 h 0 min of sleep \(asleep since 02:00:00, with short wakes\)\. Yawn had it under 0\.1 s after the Mac woke, answered in 1\.0 s/);
  assert.match(text, /The other 1 came while the Mac was awake/);
  assert.match(text, /kept the connection alive in all 2 sleeps/);
  assert.match(text, / 1 {2}for a press\n +1 {2}planned by macOS/);
  assert.doesNotMatch(text, /without a press/);
});
test("a press in a wake that had another reason proves nothing", () => {
  const text = day([up, ["04:00:02", "press"], ["04:00:02", "answered"]], night);
  assert.match(text, /04:00:02 {2}arrived when the Mac had just woken for another reason/);
  assert.doesNotMatch(text, /WOKE|for a press/);
});
test("presses that went wrong stand out", () => {
  assert.match(day([up, ["07:00:00", "press"]], night), /NEVER ANSWERED/);
  assert.match(day([up, ["08:00:00", "press"], ["08:00:09", "answered"]]), /08:00:00 {2}Mac awake, answered in 9\.0 s/);
  assert.match(day([up, ["08:00:00", "ignored something"]]), /refused 1 more/);
});
test("presses that never arrived can be added", () => {
  const lines = [up, ["07:00:00", "press"], ["07:00:01", "answered"]];
  const text = day(lines, night, { times: ["07:00", "03:00"] });
  assert.match(text, /07:00: arrived at 07:00:00/);
  assert.match(text, /03:00: The Mac slept since 02:00:00 and nothing woke it.*had agreed to keep/);
  assert.match(day(lines, night, { times: ["03:00"], kept: [] }), /03:00: .*hadn't given.*didn't have Yawn's request/);
  assert.match(day(lines, night), /leaves no trace/);
});
test("a lost connection, and since when it may have been dead", () => {
  assert.match(day([up, ["09:00:00", "not connected: timeout"], ["09:00:01", "not connected: noAddress"], ["09:03:00", "connected: 50003"]]),
    /connection: 1\n {2}09:00:00 to 09:03:00 \(3 min\): the server didn't answer in time/);
  const asleep = day([up, ["07:00:04", "not connected: timeout"], ["07:00:05", "connected: 50003"]], night);
  assert.match(asleep, /07:00:04 to 07:00:05 \(1\.0 s\).*perhaps already dead since 04:00:05/);
  assert.match(asleep, /for up to 3 h 0 min in all/);
  // Taken over in the second wake without an answer, so it was dead during the sleep before the first.
  const quiet = day([up, ["07:00:01", "connected: 50003"]], night);
  assert.match(quiet, /07:00:01 {2}a new connection took over.*perhaps already dead since 02:00:00/);
  assert.match(quiet, /for up to 5 h 0 min in all/);
  // A press showed that it worked after that sleep.
  assert.deepEqual(lossesOf(yawn(up, ["04:00:03", "press"], ["07:00:04", "not connected: timeout"]), sleepsOf(night)).map((l) => l.since), [at("04:00:05")]);
  assert.match(day([up, ["11:00:00", "not connected: noAddress"]]), /11:00:00 until now \(60 min\)/);
  assert.match(day([["01:00:00", "connected: IPv6"], ["01:05:00", "connected: 50002"]]), /connection: 0\n/);
  assert.match(day([up, ["01:05:00", "connected: 50003", 2]]), /opened again/);
});
test("sleeps in which macOS didn't keep the connection", () => {
  assert.match(day([up], night, { kept: [[at("01:00:01"), at("03:00:00")]] }), /Not kept alive in 1 of 2 sleeps:\n {2}04:00:05 to 07:00:00 \(3 h 0 min\): macOS didn't have Yawn's request[^\n]*\nThe iPhone couldn't reach the Mac for up to 3 h 0 min/);
  assert.match(day([up], night, { off: [at("02:00:00")] }), /1 of 2 sleeps:\n {2}02:00:00.*switched off/);
  assert.match(day([["01:00:00", "connected: IPv6"]], night), /2 of 2 sleeps:.*\n.*IPv6/);
  assert.match(day([up, ["01:30:00", "not connected: noAddress"]], night), /2 of 2 sleeps:.*\n.*no connection/);
});
test("a connection from days ago counts, and nothing at all is said to be nothing", () => {
  assert.match(day([["01:00:00", "connected: 50002", 1, 1]], night), /connection: 0\nmacOS kept/);
  assert.match(day([]), /wrote nothing/);
  assert.match(day([up]), /first line is from 01:00:00/);
});
test("the battery only counts without the charger and over hours", () => {
  const battery = [full("01:00:00", 90), full("07:00:02", 85)];
  assert.match(day([up], night, { battery }), /5% in 5 h 0 min without the charger, about 1\.0% an hour\.$/);
  assert.match(day([up], night, { battery: [full("01:00:00", 90), full("03:00:00", 90, true)] }), /it was charging/);
  assert.match(day([up], [sleep("02:00:00"), wake("02:30:00")], { battery }), /0% in 30 min, too short/);
  assert.match(day([up], night, { battery: [full("01:00:00", 100)] }), /saying 100% for a while/);
  assert.match(day([up], night), /the log doesn't say/);
});
