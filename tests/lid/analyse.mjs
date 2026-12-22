// Turns what was recorded into five answers. Pure sums, so they can be tested with pretend data.
// Times are in ms. "awake" always means time the Mac was not asleep.

const UNKNOWN_MAKERS = [0, 0xffffffff, 0x756e6b6e];
const LATEST_MESSAGE = 2;    // seconds for a lid message
const LATEST_TIMER = 3;      // Yawn renews every 8 s and its hold lasts 15 s, so it has 7 s to spare
const FALL_ASLEEP = 60;      // seconds macOS gets to fall asleep after the lid closes

/// The same rule as Yawn's own `isExternal` in Sources/YawnMac.
export const looksExternal = (d) => d.active && !d.builtIn && !UNKNOWN_MAKERS.includes(d.vendor);
const describe = (d) => `${d.width}x${d.height}, ${d.builtIn ? "built-in" : "not built-in"}, maker ${d.vendor}, ${d.active ? "active" : "not active"}`;
const plural = (n, word) => `${n} ${word}${n === 1 ? "" : "s"}`;
export const inWords = (s) => (s < 10 ? `${s.toFixed(1)} s` : s < 120 ? `${Math.round(s)} s` : `${Math.round(s / 60)} min`);

// ---- The macOS sleep log ----

/// Keeps only the time, the kind and macOS's reason, so app names and the like never reach our log.
export function readSleepLog(text, from, to) {
  const found = [];
  for (const line of text.split("\n")) {
    const m = /^(\d{4}-\d\d-\d\d) (\d\d:\d\d:\d\d) ([+-]\d\d)(\d\d) (Sleep|DarkWake|Wake) +\t(.*)/.exec(line);
    if (!m || !/^(Entering Sleep|DarkWake from|Wake from)/.test(m[6])) continue;
    const t = Date.parse(`${m[1]}T${m[2]}${m[3]}:${m[4]}`);
    if (t < from - 1000 || t > to) continue;
    const reason = /due to '?(.*?)'?(?::TCPKeepAlive|\s+Using|$)/i.exec(m[6])?.[1] ?? "";
    found.push({ t, kind: m[5], reason: reason.replace(/[^\w.()/ -]/g, "").replace(/\s+/g, " ").slice(0, 120) });
  }
  return found;
}
export function plainReason(reason) {
  if (/\blid\b/i.test(reason)) return "the lid";
  if (/clamshell/i.test(reason)) return "the lid closing";
  if (/wifibt|wlan/i.test(reason)) return "Wi-Fi or Bluetooth";
  if (/\brtc\b|maintenance/i.test(reason)) return "macOS's own timer or upkeep";
  if (/HID|UserActivity|multi-touch|pwrbtn/i.test(reason)) return "a key, the trackpad or the power button";
  if (/AC attach|charger|usb-c|\bacattach/i.test(reason)) return "the charger";
  return reason ? "something else, see the log" : "no reason given";
}

// ---- The five questions ----

/// events: lines from the recorder. jobs: [{ name, round, ok, why, counted }], where round 0 is with the lid open.
export function analyse({ part, events, jobs = [], sleepLog = [], minAwake = 300 }) {
  const only = (kind) => events.filter((e) => e.k === kind);
  const end = Math.max(...events.map((e) => e.t), 0);
  const sleeps = only("slept").map((s) => ({ from: s.from, to: s.from + s.seconds * 1000 }));
  const asleepIn = (a, b) => sleeps.reduce((sum, s) => sum + Math.max(0, Math.min(b, s.to) - Math.max(a, s.from)), 0) / 1000;
  const awakeIn = (a, b) => Math.max(0, (b - a) / 1000 - asleepIn(a, b));
  const during = (list, [a, b]) => list.filter((e) => e.t >= a && e.t <= b);
  /// True if `kind` was on at any time in the window, or for all of it.
  const states = (kind, [a, b]) => [...only(kind).filter((e) => e.t <= a).slice(-1), ...only(kind).filter((e) => e.t > a && e.t < b)];

  const lids = only("lid");
  let shut = null;       // the longest time the lid was closed
  lids.forEach((e, i) => {
    const until = lids[i + 1]?.t ?? end;
    if (e.closed && (!shut || until - e.t > shut[1] - shut[0])) shut = [e.t, until];
  });
  const closedFor = shut ? (shut[1] - shut[0]) / 1000 : 0;
  const locked = !!shut && states("locked", shut).some((e) => e.on);
  // Yawn may let go at the end. What counts is that it was holding when the lid closed.
  const held = !!shut && !!states("block", shut)[0]?.on;
  const letGo = shut && states("block", shut).slice(1).find((e) => !e.on);
  const heldUntil = held ? letGo?.t ?? shut[1] : null;
  const answers = [];
  const answer = (title, verdict, says) => answers.push({ title, verdict, says });
  const never = "The lid was never closed.";

  // 1. Displays
  const seen = only("displays").filter((e) => e.closed && shut);
  const before = only("displays").filter((e) => !e.closed && (!shut || e.t < shut[0]));
  const open = before.at(-1)?.list ?? [];
  const shown = [...new Set(seen.flatMap((e) => e.list.map(describe)))];
  const list = shown.length ? `With the lid closed macOS listed: ${shown.join("; ")}.` : "With the lid closed macOS listed no displays.";
  const q1 = "No display fools Yawn";
  if (!shut) answer(q1, "UNKNOWN", `${never} With it open macOS listed: ${open.map(describe).join("; ") || "nothing"}.`);
  else if (open.some(looksExternal)) answer(q1, "UNKNOWN", "Another display was connected. Unplug it and try again.");
  else if (seen.some((e) => e.list.some(looksExternal))) answer(q1, "FAIL", `${list} Yawn would take that for a real display and never ask for sleep.`);
  else if (seen.length < 3) answer(q1, "UNKNOWN", `Only ${plural(seen.length, "reading")} with the lid closed. ${list}`);
  else answer(q1, "PASS", `${list} Yawn's rule ignores that. ${plural(seen.length, "reading")}.`);

  // 2. Lid messages: how long until a message arrives while the lid already reads the new state?
  const moves = lids.slice(1).map((e, i) => {
    const until = lids[i + 2]?.t ?? Infinity;
    const message = only("message").find((m) => m.closed === e.closed && m.t >= e.t - 1000 && m.t < until);
    return { closed: e.closed, delay: message ? awakeIn(Math.min(e.t, message.t), message.t) : null };
  });
  const each = moves.map((m) => `${m.closed ? "closing" : "opening"} ${m.delay === null ? "never arrived" : inWords(m.delay)}`).join(", ");
  const q2 = "Lid messages arrive quickly";
  if (!moves.length) answer(q2, "UNKNOWN", "The lid never moved.");
  else answer(q2, moves.every((m) => m.delay !== null && m.delay <= LATEST_MESSAGE) ? "PASS" : "FAIL", `Delay after the lid really moved: ${each}.`);

  // 3. Timers
  const window = shut ?? [events[0]?.t ?? 0, end];
  const names = { main: "main thread", renewal: "Yawn-style renewal", background: "background" };
  const worst = {};
  for (const e of during([...only("timers"), ...only("late").map((l) => ({ t: l.t, [l.timer]: l.seconds }))], window)) {
    for (const name in names) if (name in e) worst[name] = Math.max(worst[name] ?? 0, e[name]);
  }
  const lateness = Object.keys(worst).length
    ? `Latest: ${Object.entries(worst).map(([n, s]) => `${names[n]} ${s < 1 ? `${Math.round(s * 1000)} ms` : inWords(s)}`).join(", ")}.` : "No readings.";
  const awake = shut ? awakeIn(...shut) : 0;
  const q3 = "Timers stay on time while locked";
  if (!shut) answer(q3, "UNKNOWN", `${never} With it open: ${lateness}`);
  else if (part === "A") answer(q3, "UNKNOWN", `Part B answers this, because here the Mac sleeps. ${lateness}`);
  else if (!locked) answer(q3, "UNKNOWN", `The Mac never locked. ${lateness}`);
  else if (Object.values(worst).some((s) => s > LATEST_TIMER)) answer(q3, "FAIL", `${lateness} Yawn has 7 s to spare before its hold runs out.`);
  else if (awake < minAwake || !("main" in worst) || !("renewal" in worst)) answer(q3, "UNKNOWN", `Only ${inWords(awake)} awake with the lid closed, ${inWords(minAwake)} needed. ${lateness}`);
  else answer(q3, "PASS", `${lateness} Over ${inWords(awake)} awake.`);

  // 4. Sleep and wake
  const inside = shut ? sleeps.filter((s) => s.from < shut[1] && s.to > shut[0]) : [];
  const wakes = shut ? sleepLog.filter((e) => e.kind !== "Sleep" && e.t >= shut[0] - 1000 && e.t <= shut[1] + 5000) : [];
  const counts = {};
  for (const w of wakes) counts[plainReason(w.reason)] = (counts[plainReason(w.reason)] ?? 0) + 1;
  const why = wakes.length ? `Woken by: ${Object.entries(counts).map(([r, n]) => `${r} (${n})`).join(", ")}.` : "The macOS sleep log gave no wake reasons.";
  const firstSleep = inside.length ? Math.max(0, (inside[0].from - shut[0]) / 1000) : null;
  const total = shut ? asleepIn(...shut) : 0;
  const slept = firstSleep === null ? "" : `Asleep ${inWords(firstSleep)} after the lid closed, ${inWords(total)} in total, in ${plural(inside.length, "stretch").replace("stretchs", "stretches")}. ${why}`;
  const q4 = part === "B" ? "Stays awake while Yawn holds" : "Sleeps by itself when the lid closes";
  if (!shut) answer(q4, "UNKNOWN", never);
  else if (part === "B") {
    const early = inside.find((s) => held && s.from < heldUntil - 1000);
    const after = letGo && inside.find((s) => s.from >= letGo.t - 1000);
    const gone = letGo ? ` The hold ended ${inWords((letGo.t - shut[0]) / 1000)} after the lid closed, and the Mac ${after ? `slept ${inWords(Math.max(0, (after.from - letGo.t) / 1000))} later` : "did not sleep after that"}.` : "";
    if (!held) answer(q4, "UNKNOWN", `Yawn was not holding when the lid closed. ${slept}`);
    else if (early) answer(q4, "FAIL", `It slept while Yawn was holding. ${slept}${gone}`);
    else if ((heldUntil - shut[0]) / 1000 < minAwake) answer(q4, "UNKNOWN", `Yawn held for only ${inWords((heldUntil - shut[0]) / 1000)} with the lid closed.${gone}`);
    else answer(q4, "PASS", `Awake for all ${inWords((heldUntil - shut[0]) / 1000)} of the hold.${gone}`);
  } else if (held) answer(q4, "UNKNOWN", "Something was blocking sleep, so this wasn't a test without Yawn.");
  else if (firstSleep === null) answer(q4, closedFor < FALL_ASLEEP ? "UNKNOWN" : "FAIL", `It stayed awake for the ${inWords(closedFor)} the lid was closed, with no sleep block on.`);
  else answer(q4, firstSleep > FALL_ASLEEP ? "FAIL" : wakes.length ? "PASS" : "UNKNOWN", slept);

  // 5. What still works
  const q5 = "Agent work goes on while locked";
  const works = [], broken = [], untested = [];
  for (const name of new Set(jobs.map((j) => j.name))) {
    const mine = jobs.filter((j) => j.name === name), start = mine.find((j) => j.round === 0), runs = mine.filter((j) => j.round > 0 && j.counted);
    const bad = runs.filter((r) => !r.ok);
    if (start && !start.ok) untested.push(`${name} (${start.why}, even with the lid open)`);
    else if (!runs.length) untested.push(name);
    else if (bad.length) broken.push(`${name} (${bad[0].why}, ${bad.length} of ${plural(runs.length, "try").replace("trys", "tries")})`);
    else works.push(name);
  }
  const lines = [works.length && `Worked: ${works.join(", ")}.`, broken.length && `Broke: ${broken.join(", ")}.`, untested.length && `Not tested: ${untested.join(", ")}.`].filter(Boolean).join(" ");
  const openOk = jobs.filter((j) => j.round === 0 && j.ok).map((j) => j.name);
  if (part === "A") answer(q5, "UNKNOWN", "Part B answers this, because here the Mac sleeps.");
  else if (!shut) answer(q5, "UNKNOWN", `${never} With it open these worked: ${openOk.join(", ") || "none"}.${untested.some((u) => u.includes("(")) ? ` These did not: ${untested.filter((u) => u.includes("(")).join(", ")}.` : ""}`);
  else answer(q5, broken.length ? "FAIL" : works.length ? "PASS" : "UNKNOWN", lines || "Nothing was tried.");

  return answers.map((a, i) => ({ n: i + 1, ...a }));
}
