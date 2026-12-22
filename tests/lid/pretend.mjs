// A pretend recorder for the self-test: tells run.mjs a short made-up story about a closed lid.
// STORY=A: the Mac falls asleep. STORY=B: Yawn holds and the Mac stays awake. STORY=codex: Codex works for a while, Yawn
// lets go 2 seconds later and the Mac sleeps. FAULT=slept: it already slept while Codex worked. FAULT=early: the lid
// is opened before Yawn lets go. EVENTS is the folder for Codex's events.
import fs from "node:fs";
import path from "node:path";
const send = (k, values = {}) => console.log(JSON.stringify({ k, t: Date.now(), ...values }));
const at = (ms, work) => setTimeout(work, ms);
const own = { online: true, active: true, builtIn: true, vendor: 1552, width: 1440, height: 900 };
const standIn = { online: true, active: true, builtIn: false, vendor: 0x756e6b6e, width: 1920, height: 1080 };
const holds = process.env.STORY === "B";
send("lid", { closed: false, first: true });
send("block", { on: holds });
send("locked", { on: false });
send("displays", { closed: false, list: [own] });
if (process.env.STORY === "codex") {
  const { EVENTS, FAULT } = process.env, codex = (kind) => fs.writeFileSync(path.join(EVENTS, `codex_made-up_${kind}.json`), "{}");
  at(1000, () => { codex("UserPromptSubmit"); send("block", { on: true }); });
  for (let ms = 1400; ms < 7000; ms += 400) at(ms, () => codex("PreModelRequest"));
  at(4500, () => { send("lid", { closed: true }); send("locked", { on: true }); });
  if (FAULT === "slept") at(6000, () => send("slept", { from: Date.now() - 500, seconds: 0.5 }));
  at(7000, () => codex("Stop"));
  if (FAULT === "early") at(8000, () => send("lid", { closed: false }));
  at(9000, () => send("block", { on: false }));
  if (FAULT !== "early") { at(10_500, () => send("slept", { from: Date.now() - 1000, seconds: 1 })); at(11_000, () => send("lid", { closed: false })); }
} else {
at(1000, () => { send("lid", { closed: true }); send("message", { type: "e0034100", closed: true }); send("locked", { on: true }); });
for (const ms of [1200, 1300, 1400]) at(ms, () => send("displays", { closed: true, list: [standIn] }));
if (!holds) at(2500, () => send("slept", { from: Date.now() - 1000, seconds: 1 }));
at(3000, () => send("timers", { main: 0.01, background: 0.01, renewal: 0.4 }));
at(4000, () => { send("lid", { closed: false }); send("message", { type: "e0034100", closed: false }); send("locked", { on: false }); });
}
process.stdin.on("end", () => process.exit(0)).resume();
