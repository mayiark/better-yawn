// The Codex part of the lid test: what to give Codex to do, when it works, and whether the Mac did the right thing.
import fs from "node:fs";
import path from "node:path";
import { inWords } from "./analyse.mjs";

// Harmless: it only waits. Each wait is its own command, so Codex has to reach its server again after every one.
export const TASK = `Run the command "sleep 25" ten times, one after another. Start each one only after the one before has ended. Make each one its own command: no loop, no script, nothing in the background. Don't change any files. Before each one, write one short line with its number. After the tenth, write: finished.`;

/// What an agent last did, from the files Yawn's helpers leave: one for each kind of event and session, always the
/// newest. Only the kind and the time are used. Null if there is nothing.
export function lastWork(folder, agent) {
  const sessions = new Map();
  let names = [];
  try { names = fs.readdirSync(folder); } catch {}
  for (const name of names) {
    const m = /^([a-z]+)_(.+)_([A-Za-z]+)\.json$/.exec(name);
    if (m?.[1] !== agent || ["Notification", "IdleReminder", "RequestReminder", "SessionEnd"].includes(m[3])) continue; // not work
    let t;
    try { t = Math.round(fs.statSync(path.join(folder, name)).mtimeMs); } catch { continue; }
    sessions.set(m[2], { ...sessions.get(m[2]), [m[3]]: t });
  }
  let best = null;
  for (const s of sessions.values()) if (s.UserPromptSubmit && s.UserPromptSubmit > (best?.UserPromptSubmit ?? 0)) best = s;
  if (!best) return null;
  const since = best.UserPromptSubmit, last = Math.max(...Object.values(best));
  const ended = Math.max(best.Stop ?? 0, best.Interrupt ?? 0);
  return { since, last, state: ended >= since ? "finished" : [best.PermissionRequest, best.PreToolUse].includes(last) ? "asks" : "works", ended: ended >= since ? ended : null };
}

/// events: lines from the recorder, plus { k: "codex", t, state, last, ended }, { k: "look", t, charger } and { k: "other", t }
/// for work by Claude Code. grace: seconds Yawn stays awake after an agent has finished.
export function judge(events, grace = 300) {
  const only = (kind) => events.filter((e) => e.k === kind);
  const answers = [], answer = (title, verdict, says) => answers.push({ title, verdict, says });
  const lids = only("lid"), codex = only("codex"), sleeps = only("slept"), end = Math.max(...events.map((e) => e.t), 0);
  const shut = lids.find((e) => e.closed)?.t;
  if (!shut) return [{ title: "The test ran", verdict: "UNKNOWN", says: "The lid was never closed." }];
  const opened = lids.findLast((e) => !e.closed && e.t > shut)?.t ?? end;
  const closed = (t) => !!lids.findLast((e) => e.t <= t)?.closed;
  const done = codex.find((e) => e.ended && e.ended > shut - 1000)?.ended ?? null;
  const held = only("block").findLast((e) => e.t <= shut)?.on;
  const letGo = only("block").find((e) => !e.on && e.t > shut)?.t ?? null;
  const early = held && sleeps.find((s) => s.from > shut - 1000 && (!letGo || s.from < letGo - 1000));

  // The recorder's looks are 5 s apart, so work is only counted where the lid was closed.
  const steps = new Set(codex.map((e) => e.last).filter((t) => closed(t) && (!done || t <= done))).size;
  const worked = `It reported ${steps} time${steps === 1 ? "" : "s"} with the lid closed`;
  answer("Codex worked with the lid closed", !done || steps < 3 ? "UNKNOWN" : closed(done) ? "PASS" : "UNKNOWN",
    !done ? `${worked} and hadn't finished when the lid was opened.` : !closed(done) ? "It finished while the lid was open." : `${worked} and finished ${inWords((done - shut) / 1000)} after the lid closed.`);

  answer("The Mac stayed awake meanwhile", !held ? "UNKNOWN" : early ? "FAIL" : "PASS",
    !held ? "Yawn wasn't keeping the Mac awake when the lid closed." : early ? `It slept ${inWords((early.from - shut) / 1000)} after the lid closed, while Yawn was keeping it awake.`
      : `No sleep until Yawn let go.`);

  const wait = done && letGo ? (letGo - done) / 1000 : null, about = inWords(grace);
  answer(`Yawn let go about ${about} after Codex finished`, wait === null ? "UNKNOWN" : wait < grace * 0.8 || wait > grace * 1.4 ? "FAIL" : "PASS",
    wait !== null ? wait < 0 ? `It let go ${inWords(-wait)} before Codex finished.` : `It took ${wait < 120 ? inWords(wait) : `${(wait / 60).toFixed(1)} min`}.`
      : letGo ? "It let go, but when Codex finished isn't known." : "It hadn't let go when the lid was opened.");

  const after = letGo && sleeps.find((s) => s.from >= letGo - 1000), slow = after && (after.from - letGo) / 1000;
  answer("Then the Mac slept", !letGo ? "UNKNOWN" : after ? (slow > 60 ? "FAIL" : "PASS") : opened - letGo < 60_000 ? "UNKNOWN" : "FAIL",
    !letGo ? "Yawn hadn't let go yet." : after ? `Asleep ${inWords(Math.max(0, slow))} later.` : opened - letGo < 60_000 ? "The lid was opened too soon after that." : "It didn't sleep after that.");

  const charged = only("look").some((e) => e.charger && e.t >= shut && e.t <= opened), other = only("other").some((e) => e.t >= shut - grace * 1000 && e.t <= opened);
  answer("Only Codex and the battery", charged || other ? "UNKNOWN" : "PASS",
    [charged && "The charger was plugged in.", other && "Claude Code was working too, so it may have kept the Mac awake."].filter(Boolean).join(" ") || "No charger, and Claude Code didn't work.");
  return answers;
}

/// The last line of the test.
export function conclusion(answers) {
  const failed = answers.find((a) => a.verdict === "FAIL"), open = answers.find((a) => a.verdict === "UNKNOWN");
  if (failed) return `NO. ${failed.says}`;
  if (open) return `NOT KNOWN YET. ${open.says} Run it again.`;
  return "YES. The Mac stayed awake while Codex worked with the lid closed, and slept when it was done.";
}
