#!/usr/bin/env node
// What the last 24 hours were like for waking this Mac from the iPhone. Run it on the Mac.
//
//   node day.mjs                  every press that arrived, every time the connection was gone, how the Mac slept
//   node day.mjs 7:05 22:41       also what became of the presses at these times
//
// Like why.mjs, it only reads macOS's own logs. It changes, saves and sends nothing, and shows no name or address.
import { spawn } from "node:child_process";
import { pathToFileURL } from "node:url";
import { wakeKind } from "../battery/sleep-log.mjs";
import { HELPER_IN_LOG, clock, explain, pressTime, readYawn, reason } from "./why.mjs";

const HOUR = 3600_000, MINUTE = 60_000;

function* linesOf(text) {
  for (const line of text.split("\n")) {
    let entry;
    try { entry = JSON.parse(line); } catch { continue; }
    if (typeof entry.eventMessage !== "string" || typeof entry.timestamp !== "string") continue;
    yield { at: Date.parse(entry.timestamp.replace(" ", "T").replace(/([+-]\d\d)(\d\d)$/, "$1:$2")), text: entry.eventMessage };
  }
}

// What macOS writes about sleep and the battery: { events, battery: [{ at, percent, charger }], off: [times] }
// `off`: when it had switched off keeping connections. At every sleep it writes whether that is on.
export function readPower(text) {
  const out = { events: [], battery: [], off: [] };
  for (const { at, text: line } of linesOf(text)) {
    let m;
    if (/^Entering Sleep/.test(line)) out.events.push({ at, what: "sleep", kind: null });
    else if (/^(DarkWake|Wake) (from|to)/.test(line)) out.events.push({ at, what: "wake", kind: wakeKind(line.match(/due to (.*)/)?.[1] ?? "") });
    else if ((m = line.match(/^Battery capacity change.*Capacity: ?(\d+) Source: ?(\w+)/))) out.battery.push({ at, percent: Number(m[1]), charger: m[2] !== "Batt" });
    else if (/^TCPKeepAliveState: (?!active)/.test(line)) out.off.push(at);
  }
  return out;
}

// When macOS had the helper's request to keep the connection alive: [[from, until]]
export function readKept(text) {
  const asked = new Map(), out = [];
  for (const { at, text: line } of linesOf(text)) {
    const id = line.match(/^\[(R\d+)/)?.[1];
    if (id && line.includes("RegisterRecord START") && line.includes(`(${HELPER_IN_LOG})`)) asked.set(id, { hash: line.match(/name: \S+ (<dn:[^>]+>)/)?.[1] ?? "?" });
    else if (line.includes("active record list")) {
      const it = [...asked.values()].findLast((r) => !r.time && line.includes(r.hash));
      if (it) out.push(it.time = [at, Infinity]);
    } else if (id && line.includes("CreateConnection STOP") && asked.get(id)?.time) asked.get(id).time[1] = at;
  }
  return out;
}

// Each time the Mac was asleep: [{ from, until, kind }]. `until` is Infinity if the log doesn't say when it woke.
export function sleepsOf(events) {
  const out = [];
  for (const e of events) {
    const last = out.at(-1), open = last?.until === Infinity;
    if (e.what === "sleep" && !open) out.push({ from: e.at, until: Infinity, kind: null });
    else if (e.what === "wake" && open) Object.assign(last, { until: e.at, kind: e.kind });
  }
  return out;
}

// Each time the Mac had no connection: [{ from, until, code, since }]. `since`: it may have been dead from then on. A new
// connection that took over from a silent one has no code.
export function lossesOf(yawn, sleeps) {
  const out = [];
  let last = null, sign = -Infinity;      // the last sure sign that it worked
  const asleepBefore = (at) => sleeps.filter((s) => s.until <= at);
  const dead = (at, wakes) => {
    const recent = asleepBefore(at), slept = recent.at(-wakes);
    return slept && at - recent.at(-1).until < 15_000 && slept.from > sign ? slept.from : at;
  };
  for (const e of yawn) {
    if (e.what === "not connected" && last?.what !== "not connected") {
      out.push({ from: e.at, until: Infinity, code: e.code, since: e.code === "stopped" ? e.at : dead(e.at, 1) });
    } else if (e.what === "connected") {
      if (last?.what === "not connected") out.at(-1).until = e.at;
      // A new one takes over in the second wake without an answer. Leaving IPv6 is no loss.
      else if (last && last.code !== "IPv6") {
        const since = dead(e.at, 2);
        out.push({ from: e.at, until: e.at, since, restarted: last.pid !== e.pid });
      }
    }
    if (e.what === "connected" || e.what === "not connected") last = e;
    if (e.what !== "helper" && e.what !== "not connected") sign = e.at;
  }
  return out;
}

const span = (ms) => {
  const s = Math.round(ms / 1000), m = Math.round(ms / MINUTE);
  return ms < 100 ? "under 0.1 s" : ms < 9950 ? `${(ms / 1000).toFixed(1)} s` : s < 90 ? `${s} s` : m < 90 ? `${m} min` : `${Math.floor(m / 60)} h ${m % 60} min`;
};
const some = (list, n = 20) => list.length > n ? [...list.slice(0, n), `  and ${list.length - n} more`] : list;

// The whole report, line by line. yawn may begin long before `from`: a good connection says nothing for days.
export function report({ from, now, yawn, power, kept, times = [] }) {
  const sleeps = sleepsOf(power.events).filter((s) => s.from < now), known = yawn.filter((e) => e.at <= now), day = known.filter((e) => e.at >= from);
  const link = (at) => known.findLast((e) => e.at <= at && (e.what === "connected" || e.what === "not connected"));
  const out = [`From ${new Date(from).toLocaleString("en-GB")} to ${new Date(now).toLocaleString("en-GB")}`, ""];
  if (!known.length) return [...out, "Yawn wrote nothing. It wasn't open, its iPhone part isn't set up, or \"Let my iPhone wake this Mac\" is off."];
  if (known[0].at > from) out.push(`Yawn's first line is from ${clock(known[0].at)}. Nothing is known about the time before.`, "");

  // Presses
  const presses = day.filter((e) => e.what === "press"), woken = new Set(), detail = [];
  let awake = 0, slowest = 0;
  for (const [i, press] of presses.entries()) {
    const next = presses[i + 1]?.at ?? Infinity, after = day.filter((e) => e.at >= press.at && e.at < Math.min(next, press.at + 60_000));
    const answer = after.find((e) => e.what === "answered"), took = answer && answer.at - press.at;
    const slept = sleeps.findLast((s) => s.from <= press.at), wait = press.at - slept?.until;
    const said = answer ? `answered in ${span(took)}` : "NEVER ANSWERED";
    const isFirst = wait < 20_000 && !woken.has(slept) && !presses.some((p) => p !== press && p.at < press.at && p.at >= slept.until);
    if (!isFirst) {
      if (answer && took < 5000) { awake += 1; slowest = Math.max(slowest, took); } else detail.push(`  ${clock(press.at)}  Mac awake, ${said}`);
      continue;
    }
    // The first sleep without a longer time awake in between.
    let start = sleeps.indexOf(slept);
    while (start > 0 && sleeps[start].from - sleeps[start - 1].until < 2 * MINUTE) start -= 1;
    const long = `after ${span(slept.until - slept.from)} of sleep${slept.from - sleeps[start].from > MINUTE ? ` (asleep since ${clock(sleeps[start].from)}, with short wakes)` : ""}`;
    if (slept.kind === "network") woken.add(slept);
    const how = slept.kind === "network" ? "WOKE THE MAC" : "arrived when the Mac had just woken for another reason,";
    detail.push(`  ${clock(press.at)}  ${how} ${long}. Yawn had it ${span(Math.max(0, wait))} after the Mac woke, ${said}.`);
  }
  out.push(`Presses and opened apps that arrived: ${presses.length} (the log can't tell the two apart)`, ...some(detail));
  if (awake) out.push(`  ${detail.length ? "The other " : ""}${awake} came while the Mac was awake, the slowest answer took ${span(slowest)}.`);
  const refused = day.filter((e) => e.what === "ignored something").length;
  if (refused) out.push(`  Yawn refused ${refused} more: an old key, or a wrong clock.`);
  out.push("  A press that never arrived leaves no trace here. Add its time: node tests/phone/day.mjs 7:05 22:41");
  for (const { text, at } of times) {
    const near = presses.find((p) => p.at >= at - 10_000 && p.at <= at + 90_000);
    if (near) out.push(`  ${text}: arrived at ${clock(near.at)}.`);
    else {
      const slept = sleeps.findLast((s) => s.from <= at);
      out.push(`  ${text}: ${explain({ at, yawn: known, sleeps: power.events, kept: slept && whyNot(slept) }).join(" ")}`);
    }
  }

  // The connection
  function whyNot(s) {
    const up = link(s.from);
    if (!up) return null;
    if (up.what === "not connected") return "there was no connection";
    if (up.code === "IPv6") return "it was an IPv6 connection, which Yawn can't keep alive";
    if (power.off.some((at) => Math.abs(at - s.from) < 2000)) return "macOS had switched off keeping connections during sleep";
    // The request comes a moment after the connection, and the log is only read from the connection on.
    return kept.some(([a, b]) => a <= s.from && b >= s.from) ? null : "macOS didn't have Yawn's request to keep it";
  }
  const losses = lossesOf(known, sleeps).filter((l) => l.until >= from), gaps = [];
  out.push("", `Times without a connection: ${losses.length}`);
  out.push(...some(losses.map((l) => {
    const until = Math.min(l.until, now), end = l.until === Infinity ? "until now" : `to ${clock(l.until)}`;
    gaps.push([Math.max(from, l.since), until]);
    const maybe = l.since < l.from ? `, perhaps already dead since ${clock(l.since)}, when the Mac fell asleep` : "";
    if (l.restarted) return `  ${clock(l.from)}  Yawn was opened again. The log doesn't say when it had ended.`;
    if (!l.code) return `  ${clock(l.from)}  a new connection took over, because the old one didn't answer${maybe}`;
    return `  ${clock(l.from)} ${end} (${span(until - l.from)}): ${reason(l.code)}${maybe}`;
  })));
  const slept = sleeps.filter((s) => s.until > from).map((s) => ({ from: Math.max(from, s.from), until: Math.min(s.until, now), kind: s.kind, why: s.from >= known[0].at ? whyNot(s) : null, known: s.from >= known[0].at }));
  const open = slept.filter((s) => s.why), covered = slept.filter((s) => s.known);
  if (covered.length) out.push(open.length ? `Not kept alive in ${open.length} of ${covered.length} sleeps:` : `macOS kept the connection alive in all ${covered.length} sleeps.`);
  out.push(...some(open.map((s) => (gaps.push([s.from, s.until]), `  ${clock(s.from)} to ${clock(s.until)} (${span(s.until - s.from)}): ${s.why}`))));
  let gone = 0, end = -Infinity;
  for (const [a, b] of gaps.sort((x, y) => x[0] - y[0])) { gone += Math.max(0, b - Math.max(a, end)); end = Math.max(end, b); }
  out.push(`The iPhone couldn't reach the Mac for ${gone ? `up to ${span(gone)} in all` : "no time that the log knows of"}.`);
  if (losses.length) out.push("Yawn needs 4 s to 2 min to notice a dead connection. That isn't in there.");

  // Sleep and battery
  const total = slept.reduce((sum, s) => sum + s.until - s.from, 0), count = (kind) => slept.filter((s) => s.kind === kind && !woken.has(sleeps.find((x) => x.until === s.until))).length;
  out.push("", `Asleep for ${span(total)}, in ${slept.length} parts`);
  if (!slept.length) return out;
  const wakes = [[woken.size, "for a press"], [count("network"), "from the network without a press. The log doesn't say who sent something"], [count("schedule"), "planned by macOS itself"],
    [count("person"), "by a person"], [count("charger"), "by the charger"], [count("other"), "for another reason"]].filter(([n]) => n);
  if (wakes.length) out.push("  It woke:", ...wakes.map(([n, why]) => `  ${String(n).padStart(4)}  ${why}`));
  const level = (at) => power.battery.findLast((b) => b.at <= at);
  let used = 0, long = 0, full = false;
  for (let i = 0; i < slept.length; i += 1) {
    const first = slept[i], start = i;
    while (slept[i + 1]?.from - slept[i].until < 2 * MINUTE) i += 1;
    const last = slept[i], a = level(first.from), b = level(Math.min(last.until + MINUTE, slept[i + 1]?.from ?? Infinity));
    if (!a || a.charger || power.battery.some((x) => x.charger && x.at > first.from && x.at <= last.until)) continue;
    used += Math.max(0, a.percent - b.percent);
    long += slept.slice(start, i + 1).reduce((sum, s) => sum + s.until - s.from, 0);
    if (b.percent === 100) full = true;
  }
  out.push(!long ? "  Battery: it was charging, or the log doesn't say." : long < 2 * HOUR ? `  Battery: ${used}% in ${span(long)}, too short to say how much an hour.`
    : `  Battery: ${used}% in ${span(long)} without the charger, about ${(used / long * HOUR).toFixed(1)}% an hour.${full ? " macOS goes on saying 100% for a while, so it may be a little more." : ""}`);
  return out;
}

// Several parts at once, because macOS needs a minute for a whole day.
async function log(since, until, predicate, parts = 1) {
  const time = (at) => new Date(at).toLocaleString("sv-SE"), step = (until - since) / parts;
  const texts = await Promise.all(Array.from({ length: parts }, (_, i) => new Promise((done, failed) => {
    const run = spawn("/usr/bin/log", ["show", "--style", "ndjson", "--start", time(since + i * step), "--end", time(since + (i + 1) * step), "--predicate", predicate], { stdio: ["ignore", "pipe", "ignore"] });
    const all = [];
    run.stdout.on("data", (data) => all.push(data));
    run.on("error", failed);
    run.on("close", (code) => code ? failed(new Error("macOS didn't let this script read its log")) : done(Buffer.concat(all).toString()));
  })));
  return [...new Set(texts.join("\n").split("\n"))].join("\n");     // two parts can both have the second between them
}

async function main() {
  const now = Date.now(), from = now - 24 * HOUR, times = process.argv.slice(2).map((text) => ({ text, at: pressTime(text, now) }));
  if (times.some((t) => t.at === null)) { console.error("Write the times like this: node tests/phone/day.mjs 7:05 22:41"); process.exit(1); }
  console.log("Reading macOS's logs. This takes about half a minute.\n");
  const helper = `process == "mDNSResponder" AND (eventMessage CONTAINS "(${HELPER_IN_LOG}" OR (eventMessage CONTAINS "active record list" AND eventMessage CONTAINS "type: NULL"))`;
  const [lines, power, today] = await Promise.all([
    log(now - 7 * 24 * HOUR, now + 1000, 'process == "Yawn" AND subsystem == "sh.starlit.yawn" AND category == "iphone"'),
    log(from - 12 * HOUR, now + 1000, 'process == "powerd" AND (eventMessage BEGINSWITH "Entering Sleep" OR eventMessage BEGINSWITH "DarkWake" OR eventMessage BEGINSWITH "Wake from" OR '
      + 'eventMessage BEGINSWITH "Battery capacity change" OR (eventMessage BEGINSWITH "TCPKeepAliveState" AND NOT eventMessage CONTAINS ": active"))'),
    log(from, now + 1000, helper, 8)]);
  const yawn = readYawn(lines), up = yawn.findLast((e) => e.what === "connected" && e.at < from);
  const kept = readKept((up ? await log(up.at - 1000, Math.min(from, up.at + 2 * MINUTE), helper) : "") + "\n" + today);
  for (const line of report({ from, now, yawn, power: readPower(power), kept, times })) console.log(line);
}

if (import.meta.url === pathToFileURL(process.argv[1] ?? "").href) main().catch((error) => { console.error(`It didn't work: ${error.message}`); process.exit(1); });
