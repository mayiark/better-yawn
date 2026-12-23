// Pure logic: when to send, what the system log says, and the verdicts. Nothing here runs a command.
import { analyse } from "../server-wake/analyse.mjs";
import { readSleepLog } from "../battery/sleep-log.mjs";

export const LIMIT = 5;        // seconds from "server sends" to "the Mac has answered"
export const ROUTER = 5;       // minutes; some routers forget a quiet connection soon after that
export const QUIET = 10;       // minutes; so a message after this long proves that the chip kept it alive
export const LOW = 20;         // percent; the test uses one or two, and this keeps well away from nearly empty
export const CLOCK_WAKES = 10; // in the backup test
export const NAME = "sh.starlit.yawn.test"; // the same as in clock-root.c

// Which connections a test holds. The Wi-Fi chip is asked to keep "root" and "user" alive, once by a root program and
// once by a normal one. "ordinary" is left alone.
export const lanesOf = (mode) => mode === "clock" ? ["root", "ordinary"] : ["root", "user"];

// Every message goes to one connection only, at least 2.5 minutes from any other, so the Mac is asleep again and the log
// shows which connection woke it. After the last "root" message the root part ends, so the last "user" ones show
// whether it also works when nothing asks as root.
export function schedule(mode, start, every = 270) {
  const list = (steps) => steps.map(([lane, seconds], i) => ({ id: `r${i + 1}`, lane, at: Math.round(start + seconds * 1000) }));
  // An early one shows whether a message wakes the Mac at all, the second whether that lasts.
  if (mode === "short") return list([["root", 130], ["user", 280], ["root", 800], ["user", 980]]);
  // In minutes. Neither connection is always first, and both get short and long waits. The last waits are 52, 70 and 100 minutes,
  // because a real press may come after an hour of nothing.
  if (mode === "long") return list([["root", 5], ["user", 11], ["user", 22], ["root", 33], ["root", 44], ["user", 54], ["root", 62], ["user", 78], ["user", 130], ["user", 200], ["user", 300]].map(([lane, m]) => [lane, m * 60]));
  // Halfway between two clock wakes, so a press has to wake the Mac by itself.
  if (mode === "clock") return list(Array.from({ length: CLOCK_WAKES - 2 }, (_, k) => [k % 2 ? "ordinary" : "root", (k + 2.5) * every]));
  throw new Error("unknown mode");
}

// What has to change before this Mac can sleep. `power` is ioreg's text about IOPMrootDomain. `battery` is left out
// while the test runs, and only `first` needs it to be full enough.
export function blockers(power, yawnIsOpen, battery, first) {
  const list = [], low = first && battery?.percent < LOW;
  if (yawnIsOpen) list.push("- Quit Yawn: click it in the menu bar and choose Quit Yawn. It keeps this Mac awake while an agent works.");
  else if (/"SleepDisabled" = Yes/.test(power)) list.push("- Something keeps this Mac awake even with the lid closed. If you just quit Yawn, wait a few seconds. Otherwise quit the app that does it.");
  else if (!/"SleepDisabled" = No/.test(power)) list.push("- macOS doesn't say whether this Mac may sleep, so the test can't be trusted. Restart the Mac.");
  if (low) list.push(`- The battery is at ${Math.floor(battery.percent)}%, and macOS sleeps differently when it is nearly empty. Charge it to ${LOW}%, then unplug the charger.`);
  else if (battery?.charger) list.push("- Unplug the charger.");
  return list;
}

// What to tell the user when the server didn't answer as it should. `error` is its own word for it.
export function serverProblem(status, error, why) {
  if (status === undefined) return why === "TimeoutError" ? "the server didn't answer within 15 seconds. Check the Wi-Fi, or try later" : "the server can't be reached. Check the Wi-Fi and the address after --url";
  if (status === 404 && error === "not_found") return "this is Yawn's server, but its test mode is off, so it can't send test messages";
  if (error === "rate_limited") return "the server got too many requests. Wait two minutes";
  if (status >= 500) return `the server has a problem (${status}). Try later`;
  return "the address after --url isn't Yawn's server";
}

// The first bytes of the packet that woke the Mac: who sent it and, for IPv4, to which of our ports.
export function readPacket(hex) {
  const b = Buffer.from(hex, "hex");
  if (b.length >= 26 && b[0] === 0x08 && b[1] === 0x00) {
    const head = (b[2] & 15) * 4, ports = 2 + head;
    return { from: [...b.subarray(14, 18)].join("."), toPort: b[11] === 6 && b.length >= ports + 4 ? b.readUInt16BE(ports + 2) : null };
  }
  if (b.length >= 26 && b[0] === 0x86 && b[1] === 0xdd) return { from: b.subarray(10, 26).toString("hex"), toPort: null };
  return null;
}
// An address as readPacket writes it, so the two can be compared.
export function plainAddress(text) {
  if (!text.includes(":")) return text;
  const [left, right] = text.split("::").map((s) => (s ? s.split(":") : []));
  const middle = right ? Array(8 - left.length - right.length).fill("0") : [];
  return [...left, ...middle, ...(right || [])].map((s) => s.padStart(4, "0")).join("");
}

// Lines of `log show --style ndjson` from the Wi-Fi driver.
export function readChip(text) {
  const out = { handovers: [], wakes: [], statuses: [] };
  let seconds = null;
  for (const line of text.split("\n")) {
    let entry;
    try { entry = JSON.parse(line); } catch { continue; }
    const message = entry.eventMessage;
    if (typeof message !== "string") continue;
    const at = Date.parse(entry.timestamp.replace(" ", "T").replace(/([+-]\d\d)(\d\d)$/, "$1:$2"));
    let m;
    if ((m = message.match(/fHandoff data: timeout: (\d+)/))) seconds = Number(m[1]);
    else if ((m = message.match(/fHandoff data: l\[[^\]]*\/(\d+)\] r\[/))) {
      if (seconds !== null) out.handovers.push({ at, seconds, port: Number(m[1]) });
      seconds = null;
    } else if ((m = message.match(/Wake reason<(\w+):\d+> <([0-9a-f]*)>/))) {
      out.wakes.push({ at, reason: m[1], packet: m[1] === "E_RX_IP_PACKET" ? readPacket(m[2]) : null });
    } else if ((m = message.match(/Socket count\[\d+\], Id \d+, Status: \d+\/'([^']+)'/))) out.statuses.push({ at, status: m[1] });
  }
  return out;
}

// Lines of `log show --style ndjson` from macOS's Bonjour service, which takes the request. It never answers
// a request it accepts, so this is the only place that shows it. One entry per request, the oldest first.
// state: "arrived" (nothing more), "asked" (let through, but not kept) or "active" (accepted).
export function readRequests(text, program = "keep-root") {
  const out = [];
  for (const line of text.split("\n")) {
    let message;
    try { message = JSON.parse(line).eventMessage; } catch { continue; }
    if (typeof message !== "string") continue;
    const id = message.match(/^\[(R\d+)/)?.[1];
    let it = id && out.findLast((r) => r.id === id);
    if (!it && id && message.includes("DNSServiceCreateConnection START") && message.includes(`(${program})`)) out.push(it = { id, state: "arrived", hash: null, answers: [], ended: false, lines: [] });
    if (!it && message.includes("adding to active record list")) {
      it = out.findLast((r) => r.state === "asked" && message.includes(r.hash));
      if (it) it.state = "active";
    }
    if (!it) continue;
    it.lines.push(message);
    if (message.includes("DNSServiceRegisterRecord START")) { it.state = "asked"; it.hash = message.match(/name: \S+ (<dn:[^>]+>)/)?.[1] ?? "?"; }
    else if (/RegisterRecord Result|regrecord_callback/.test(message)) it.answers.push(message);
    else if (message.includes("DNSServiceCreateConnection STOP")) it.ended = true;
  }
  return out;
}
// What went wrong with the newest request, or null if macOS accepted it.
export function refusal(requests) {
  const it = requests.at(-1);
  if (!it) return "the request never reached macOS's Bonjour service";
  if (it.state === "arrived") return "the request reached macOS but was held back or refused, probably by Local Network privacy";
  if (it.answers.length) return "macOS answered with an error";
  if (it.state === "asked") return "macOS took the request but did not keep it";
  return it.ended ? "macOS accepted the request but it ended by itself" : null;
}

const KINDS = { schedule: "a clock wake", person: "a person", charger: "the charger" };
const REASONS = { E_CONNECTION_LOSS: "a Wi-Fi drop", E_PFN_NET_FOUND: "Wi-Fi finding a network" };
const near = (list, at, before, after) => list.filter((x) => x.at >= at - before && x.at <= at + after)
  .sort((a, b) => Math.abs(a.at - at) - Math.abs(b.at - at))[0];

// What ended the sleep at `at`. ports: [{ lane, port, from, server }], the newest one with that port counts.
export function causeOf(at, chip, macWakes, ports) {
  const wake = near(chip.wakes, at, 6000, 3000);
  if (wake) {
    if (!wake.packet) return { by: REASONS[wake.reason] || wake.reason };
    const { from, toPort } = wake.packet;
    if (toPort !== null) {
      const ours = ports.findLast((p) => p.port === toPort && p.from <= wake.at);
      return ours ? { by: `a message on the ${ours.lane} connection`, lane: ours.lane } : { by: "another connection, probably Apple's" };
    }
    return ports.some((p) => plainAddress(p.server) === from) ? { by: "a message from our server", lane: "either" } : { by: "another connection, probably Apple's" };
  }
  const mac = near(macWakes, at, 6000, 3000);
  if (mac?.kind === "network") return { by: "the network", lane: "either" };
  return { by: KINDS[mac?.kind] || null };
}

// One verdict per message. contacts: { lane: [times anything was sent or received on it] }
// rootEnded: when the root part ended. strict: only count a wake if the log names the connection that caused it.
export function judge({ rounds, sleeps, offset, chip, macWakes, ports, contacts, rootEnded = Infinity, strict = false }) {
  const { rows } = analyse(rounds, sleeps, offset);
  return rows.map((row) => {
    const at = row.forwarded - offset;
    const before = Math.max(...(contacts[row.lane] || []).filter((t) => t < at - 1000));
    const base = { ...row, at, quiet: Number.isFinite(before) ? (at - before) / 60_000 : null };
    // A lost Wi-Fi network breaks every connection, whoever asked for it to be kept.
    base.dropped = chip.wakes.some((w) => w.reason === "E_CONNECTION_LOSS" && w.at > before && w.at < at);
    const sleep = sleeps.find(([from, to]) => from <= at && at <= to);
    if (!sleep) return { ...base, result: "NOT COUNTED", why: "the Mac was already awake" };
    base.alone = row.lane === "user" && sleep[0] >= rootEnded;
    const woke = sleep[1], after = (woke - at) / 1000;
    const cause = causeOf(woke, chip, macWakes, ports);
    // Handed over when this sleep began? undefined if the log has nothing about it.
    const own = ports.filter((p) => p.lane === row.lane).map((p) => p.port);
    const handed = row.lane !== "ordinary" ? chip.handovers?.some((h) => own.includes(h.port) && h.at >= sleep[0] - 15_000 && h.at <= at) : undefined;
    const lacking = handed === false ? "; macOS had not handed the connection over for this sleep" : base.dropped ? "; the Wi-Fi had dropped since the last message" : "";
    const answer = row.answered === null ? "never answered" : `answered after ${row.answered.toFixed(1)} s`;
    if (after > LIMIT && row.lane === "ordinary" && base.quiet > ROUTER) return { ...base, woke, result: "NOT COUNTED", why: `it did not wake the Mac, but after so long the router had probably dropped the connection; ${answer}` };
    if (after > LIMIT) return { ...base, woke, result: "FAIL", why: `did not wake the Mac; it slept ${Math.round(after)} s more until ${cause.by || "something unknown"} woke it; ${answer}${lacking}` };
    if (cause.by && cause.lane !== row.lane && cause.lane !== "either") return { ...base, woke, result: "NOT COUNTED", why: `${cause.by} woke the Mac at that moment; ${answer}` };
    if (strict && cause.lane !== row.lane) return { ...base, woke, result: "NOT COUNTED", why: `the Mac woke, but the log doesn't say which connection did it; ${answer}` };
    if (row.answered === null || row.answered > LIMIT) return { ...base, woke, result: "FAIL", why: `the Mac woke but ${answer}` };
    return { ...base, woke, result: "PASS", why: `woke the Mac, ${answer}${cause.by ? "" : ", though the log doesn't say what woke it"}` };
  });
}

// Did the messages on this connection wake the Mac?
export function verdict(results, lane, handed, mode) {
  const mine = results.filter((r) => r.lane === lane && r.result !== "NOT COUNTED");
  const good = mine.filter((r) => r.result === "PASS");
  const lasting = good.filter((r) => r.quiet >= QUIET).length;
  if (handed === false) return "NO. macOS did not hand the connection to the Wi-Fi chip.";
  if (!mine.length) return "NOT ENOUGH. No message was counted, see above.";
  if (!good.length) return `NO. None of ${mine.length} messages woke the Mac.`;
  if (good.length < mine.length) return `NOT RELIABLE. ${good.length} of ${mine.length} messages woke the Mac in time.`;
  if (!lasting) return `PARTLY. Messages wake the Mac (${good.length} of ${mine.length}), but none was counted after ${QUIET} quiet minutes.`;
  if (mode === "long" && good.length < 3) return `NOT ENOUGH. ${good.length} of ${mine.length} worked, but that is too few to trust.`;
  return `YES. ${good.length} of ${mine.length} messages woke the Mac in time, ${lasting} of them after ${QUIET} or more quiet minutes.`;
}

// The question behind the test: does Yawn need root for this? handed: { root, user }
export function compare(results, handed, mode) {
  const [root, user] = ["root", "user"].map((lane) => verdict(results, lane, handed[lane], mode));
  const works = (text) => text.startsWith("YES");
  const failed = results.filter((r) => r.lane === "user" && r.result === "FAIL");
  const more = mode === "short" ? " The long test shows whether it lasts." : "";
  if (works(user)) {
    if (!results.some((r) => r.alone && r.result === "PASS")) return "PROBABLY NOT, but it only worked while the root part was asking too. Run it again.";
    return `NO. It works without root, also after the root part had ended.${results.some((r) => r.lane === "root" && r.result === "FAIL") ? " The root connection did worse this time, and that can't be because of root." : ""}${more}`;
  }
  if (handed.user === false && handed.root) return "YES. macOS handed over the root connection and never the other one.";
  if (!failed.length) return "NOT KNOWN YET. Too little was counted for the connection without root. Run it again, and keep the lid closed until the time it says.";
  if (!works(root)) return "NOT KNOWN YET. Both connections had trouble or too little was counted, so this says nothing about root. Run it again, close to the router.";
  if (failed.every((r) => r.dropped)) return "NOT KNOWN YET. The connection without root only failed after the Wi-Fi itself had dropped. Run it again.";
  return user.startsWith("NO.") ? "YES. In the same test it worked with root and never without." : "MAYBE. It always worked with root and only sometimes without. Keep the root part, or run it again to be sure.";
}

// The backup way: a message that can't wake the Mac waits for the next clock wake. Did they all arrive then?
export function arrivals(results) {
  const asleep = results.filter((r) => r.woke), came = asleep.filter((r) => r.answered !== null);
  return { sent: asleep.length, came: came.length, slowest: came.length ? Math.max(...came.map((r) => r.answered)) : null };
}

// Did macOS wake at the planned times? A Mac that was already awake counts separately.
export function clockWakes(times, sleeps, macWakes) {
  return times.map((at) => {
    const sleep = sleeps.find(([from, to]) => from < at - 2000 && at <= to);
    if (!sleep) return { at, result: "ALREADY AWAKE" };
    const woke = near(macWakes, sleep[1], 6000, 3000)?.at ?? sleep[1];
    const late = Math.max(0, (woke - at) / 1000);
    return { at, late, result: late <= 30 ? "ON TIME" : "MISSED" };
  });
}

// `pmset -g sched`: every planned wake with its owner. Apple's own ones change all the time and are left out.
export function planned(text) {
  return [...text.matchAll(/^\s*\[\d+\]\s+(\S+) at (\S+ \S+) by '([^']*)'/gm)]
    .map(([, type, at, owner]) => ({ type, at, owner, time: Date.parse(at) })).filter((e) => !e.owner.startsWith("com.apple."));
}
// What is different after the test. Empty means the Mac is as it was.
export function leftovers(before, after, now) {
  const key = (e) => `${e.type} ${e.at} ${e.owner}`;
  const old = planned(before.sched), current = planned(after.sched);
  const repeat = (t) => t.match(/Repeating power events:[\s\S]*?(?=Scheduled power events:|$)/)?.[0].trim() ?? "";
  const problems = current.filter((e) => e.owner === NAME)
    .map((e) => `A test wake is still planned. Cancel it with:\n  sudo pmset schedule cancel ${e.type} "${e.at.replace(/\/(\d\d)(\d\d) /, "/$2 ")}" ${NAME}`);
  for (const e of old) if (e.owner !== NAME && e.time > now && !current.some((c) => key(c) === key(e))) problems.push(`A planned wake that isn't from this test is gone: ${key(e)}`);
  if (repeat(before.sched) !== repeat(after.sched)) problems.push("The repeating wake schedule is different.");
  if (before.settings !== after.settings) problems.push("The power settings are different. Compare them with: pmset -g custom");
  return problems;
}

export { readSleepLog };
