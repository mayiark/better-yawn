#!/usr/bin/env node
// Battery test: how much battery does a closed Mac use overnight with Yawn, and without it?
//
//   At bedtime, in the Terminal app:
//     node battery.mjs yawn        Yawn is open
//     node battery.mjs without     Yawn is quit
//   Unplug the charger, close the lid, and open it in the morning. The night is saved by itself.
//     node battery.mjs compare     any time, to see the result so far
//   Self-test:  node --test battery.test.mjs
//
// It needs at least 5 good nights of each kind. Swap every night, so that a warm week or a macOS
// update hits both kinds equally. Let the agents finish first: Yawn holding the Mac awake for a
// working agent uses battery too, but that is Yawn doing its job and not what this measures.
//
// It only reads: the battery's charge (ioreg), the macOS sleep log (`pmset -g log`), and whether an app
// called Yawn is running. It changes no settings, never keeps the Mac awake and needs no sudo.
// nights.log gets one line of numbers per night.
import fs from "node:fs";
import path from "node:path";
import { execFileSync } from "node:child_process";
import { parseArgs } from "node:util";
import { readSleepLog } from "./sleep-log.mjs";
import { MATTERS, MIN_HOURS, MIN_NIGHTS, NIGHT, compare, measureNight, readBattery } from "./sums.mjs";

const { values: o, positionals: [job] } = parseArgs({ allowPositionals: true, options: {
  log: { type: "string", default: path.join(import.meta.dirname, "nights.log") },
} });
const run = (command, ...args) => execFileSync(command, args, { maxBuffer: 1 << 30 }).toString();
const clock = (ms) => new Date(ms).toLocaleTimeString("en-GB").slice(0, 5);
const NAMES = { yawn: "With Yawn", without: "Without  " };
const wakesText = (w) => `${w.network} by the network, ${w.schedule} by the Mac's own schedule, ${w.charger + w.person + w.other} other`;

if (job === "compare") showComparison();
else if (job === "yawn" || job === "without") await record(job);
else { console.error("Use one of: yawn, without, compare"); process.exit(1); }

function showComparison() {
  const nights = fs.existsSync(o.log) ? fs.readFileSync(o.log, "utf8").split("\n").filter(Boolean).map((l) => JSON.parse(l)) : [];
  if (!nights.length) return console.log("No nights saved yet.");
  console.log(`Battery used, scaled to ${NIGHT} hours:`);
  for (const n of nights) console.log(`${n.date} ${NAMES[n.kind]} ${n.why ? `not counted: ${n.why}` : `${n.used.toFixed(1)}%  (started at ${n.from.toFixed(0)}%, awake ${n.awakeMinutes.toFixed(0)} min)`}`);
  const r = compare(nights);
  console.log();
  for (const [kind, g] of Object.entries(r.groups)) {
    console.log(`${NAMES[kind]}: ${g.count} good night(s)${g.count ? `, average ${g.used.toFixed(1)}%, awake ${g.awake.toFixed(0)} min, ${g.network.toFixed(1)} network and ${g.others.toFixed(1)} other wakes an hour` : ""}`);
  }
  for (const w of r.warnings) console.log(`Careful: ${w}`);
  console.log();
  if (r.verdict === "NOT ENOUGH") {
    const left = (kind) => Math.max(0, MIN_NIGHTS - r.groups[kind].count);
    console.log(`NOT ENOUGH: ${left("yawn")} more with Yawn and ${left("without")} more without. Until then, any difference could be luck.`);
    return;
  }
  const range = `between ${r.low.toFixed(1)} and ${r.high.toFixed(1)}`;
  if (r.verdict === "USES MORE") console.log(`USES MORE: nights with Yawn used about ${r.extra.toFixed(1)} points more. The true number is probably ${range}.`);
  if (r.verdict === "USES LESS") console.log(`USES LESS: nights with Yawn used less, which Yawn can't cause by itself. Something else differed between the nights.`);
  if (r.verdict === "NO CLEAR DIFFERENCE") console.log(`NO CLEAR DIFFERENCE: Yawn's cost is probably ${range} points a night. That is not proof of zero.`);
  console.log(`With nights that vary this much, noticing a ${MATTERS}-point difference takes about ${r.needed} nights of each kind.`);
}

async function record(kind) {
  if (process.getuid() === 0) { console.error("Run it without sudo."); process.exit(1); }
  const yawnRunning = () => /\/Yawn$/m.test(run("/bin/ps", "-axo", "comm="));
  if (kind === "yawn" && !yawnRunning()) { console.error("Yawn isn't running. Open it first."); process.exit(1); }
  if (kind === "without" && yawnRunning()) { console.error("Yawn is running. Quit it first."); process.exit(1); }
  const lidClosed = () => /"AppleClamshellState" = Yes/.test(run("/usr/sbin/ioreg", "-r", "-k", "AppleClamshellState", "-d", "1"));
  const look = () => {
    const battery = readBattery(run("/usr/sbin/ioreg", "-rn", "AppleSmartBattery", "-d", "1"));
    return battery && { at: Date.now(), lid: lidClosed(), ...battery };
  };

  const began = look();
  if (!began) { console.error("Couldn't read this Mac's battery."); process.exit(1); }
  console.log(`Recording a night ${kind === "yawn" ? "with" : "without"} Yawn. Battery at ${began.percent.toFixed(0)}%.`);
  if (began.charger) console.log("Unplug the charger. Time on the charger doesn't count.");
  console.log("Leave this window open, close the lid, and open it in the morning. To give up, press Control-C.");

  const looks = [began];
  let opened = null, labelRight = true;
  while (true) {
    await new Promise((done) => setTimeout(done, 5000));
    const now = look();
    if (!now) continue;
    looks.push(now);
    if (now.lid) { opened = null; labelRight &&= yawnRunning() === (kind === "yawn"); continue; }
    opened ??= now.at;
    const soFar = measureNight(looks);
    const long = soFar.hours + soFar.chargerHours >= MIN_HOURS;
    if (now.at - opened > 30_000 && (long || now.at - began.at > 16 * 3.6e6)) break;
  }

  const events = readSleepLog(run("/usr/bin/pmset", "-g", "log")).filter((e) => e.at >= began.at);
  const night = measureNight(looks, events);
  if (!labelRight) night.why = kind === "yawn" ? "Yawn stopped during the night" : "Yawn was opened during the night";
  fs.appendFileSync(o.log, JSON.stringify({ date: new Date(began.at).toLocaleDateString("sv-SE"), kind, ...night }) + "\n");

  console.log(`\n==== LAST NIGHT, ${clock(began.at)} to ${clock(opened)} ====`);
  if (night.why) console.log(`Not counted: ${night.why}.`);
  if (night.hours) console.log(`Used ${night.used.toFixed(1)}% of a full battery per ${NIGHT} hours (${night.from.toFixed(0)}% to ${night.to.toFixed(0)}%, ${night.hours.toFixed(1)} h on battery, ${night.chargerHours.toFixed(1)} h left out for the charger).`);
  console.log(`Woke ${wakesText(night.wakes)}.`);
  console.log(`Saved. Tomorrow, record a night ${kind === "yawn" ? "without" : "with"} Yawn. To see the result so far: node battery.mjs compare`);
}
