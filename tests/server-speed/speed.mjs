#!/usr/bin/env node
// Server speed test: how much of a press's time belongs to the server, and how long a quiet connection lasts.
// One script plays both the iPhone and the Mac. The Mac must stay awake for it: anything measured across a sleep is thrown out.
//
//   node speed.mjs --url https://<server> --part wake      time to reach the Mac and back, per region
//   node speed.mjs --url https://<server> --part connect   a new connection from nothing
//   node speed.mjs --url https://<server> --part quiet     how long an unused connection lasts
//       --keep none,ping:240,wsping:240,tcp:60,poke:240   what keeps it open, and every how many seconds. ping is the text
//       yawn-ping, wsping a WebSocket ping, tcp a TCP keepalive sent by macOS, poke a message from the server (test mode only)
//       --family 4,6   compare IPv4 with IPv6
//   node speed.mjs --url https://<server> --part cut       a connection lost without a goodbye
//   Several parts at once: --part wake,quiet. They share one request limit.
//
// Nothing secret or personal is saved: passes, keys, the server's address and network details are left out of the results.
import fs from "node:fs";
import net from "node:net";
import tls from "node:tls";
import http from "node:http";
import https from "node:https";
import crypto from "node:crypto";
import { execFile } from "node:child_process";
import { parseArgs } from "node:util";
import { pathToFileURL } from "node:url";
import { acceptKey, frame, readFrames } from "../server-wake/ws.mjs";
import { median } from "../server-wake/analyse.mjs";
import { REGIONS, proof, replyText, requestText, sameText } from "../../relay/src/protocol.js";

const pause = (ms) => new Promise((done) => setTimeout(done, Math.max(0, ms)));
const now = () => performance.now();
const round = (x) => (x === undefined ? undefined : Math.round(x));
const secret = () => crypto.randomBytes(32).toString("hex");
export const newMac = (region = "") => ({ region, pass: secret(), key: secret() });

// Never more than `perMinute` requests in any minute, or `max` in all.
export class Budget {
  constructor(perMinute, max) { Object.assign(this, { perMinute, max, used: 0, times: [], line: Promise.resolve() }); }
  take() {
    const turn = this.line.then(async () => {
      if (this.used >= this.max) throw new Error("request budget used up");
      while (this.times.length >= this.perMinute) {
        const wait = this.times[0] + 60_500 - now();
        if (wait <= 0) this.times.shift(); else await pause(wait);
      }
      this.used++;
      this.times.push(now());
    });
    this.line = turn.catch(() => {});
    return turn;
  }
}

export class Tester {
  constructor(url, { save = () => {}, perMinute = 15, max = 700 } = {}) {
    Object.assign(this, { url: new URL(url), save, budget: new Budget(perMinute, max), open: new Set(), gaps: [] });
    let last = Date.now();
    this.ticker = setInterval(() => {
      const t = Date.now();
      if (t - last > 3000) { this.gaps.push([last, t]); save({ part: "slept", seconds: round((t - last) / 1000) }); }
      last = t;
    }, 500);
  }
  stop() { clearInterval(this.ticker); for (const m of this.open) m.raw.destroy(); }
  // Did this Mac sleep since `from` (wall clock)? Waits for one tick first, so a sleep that just ended is noticed.
  async slept(from) { await pause(600); return this.gaps.some(([, to]) => to >= from); }

  // The Mac's side: a WebSocket with every step timed. Answers wakes unless `mute` is set.
  async mac(who, { lane = "main", tcpKeepAlive = 0, family } = {}) {
    await this.budget.take();
    const { url } = this;
    const secure = url.protocol === "https:";
    const m = { got: new Map(), step: {}, mute: false, pongs: 0, pokes: 0 };
    const start = now();
    const mark = (name) => (m.step[name] = now() - start);
    m.raw = net.connect({ host: url.hostname, port: Number(url.port) || (secure ? 443 : 80), ...(family ? { family } : {}) });
    m.raw.once("lookup", () => mark("dns"));
    m.raw.once("connect", () => mark("tcp"));
    m.raw.setNoDelay(true);
    if (tcpKeepAlive) m.raw.setKeepAlive(true, tcpKeepAlive * 1000);
    m.socket = secure ? tls.connect({ socket: m.raw, servername: url.hostname, ALPNProtocols: ["http/1.1"] }) : m.raw;
    this.open.add(m);
    m.send = (text) => m.closed === undefined && m.socket.write(frame(1, text, true));
    m.wsPing = () => m.closed === undefined && m.socket.write(frame(9, "", true));
    let buffer = Buffer.alloc(0);
    let ready = false;
    const wsKey = crypto.randomBytes(16).toString("base64");
    m.socket.once(secure ? "secureConnect" : "connect", () => {
      mark("tls");
      m.socket.write(`GET /mac?lane=${lane}&region=${who.region} HTTP/1.1\r\nHost: ${url.host}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n` +
        `Sec-WebSocket-Key: ${wsKey}\r\nSec-WebSocket-Version: 13\r\nUser-Agent: yawn-mac/1\r\nAuthorization: Bearer ${who.pass}\r\n\r\n`);
    });
    const onText = async (text) => {
      const at = now();
      if (text === "yawn-pong") { m.pongs++; m.onPong?.(); return; }
      const msg = JSON.parse(text);
      if (msg.t === "poke") m.pokes++;
      if (msg.t !== "msg" || m.mute) return;
      m.got.set(msg.nonce, at);
      const body = JSON.stringify({ awake: true, battery: 50, charging: false, agents: [] });
      m.send(JSON.stringify({ t: "reply", nonce: msg.nonce, body, proof: await proof(who.key, replyText(msg.nonce, body)) }));
    };
    await new Promise((done, fail) => {
      const timer = setTimeout(() => m.end("connect timeout"), 15_000);
      m.end = (why) => {
        clearTimeout(timer);
        if (m.closed !== undefined) return;
        Object.assign(m, { closed: why, closedAt: now() });
        this.open.delete(m);
        m.raw.destroy();
        m.onClose?.();
        fail(new Error(`Mac connection: ${why}`));
      };
      m.socket.on("data", (chunk) => {
        if (m.closed !== undefined) return;
        buffer = Buffer.concat([buffer, chunk]);
        if (!ready) {
          const end = buffer.indexOf("\r\n\r\n");
          if (end < 0) return;
          const head = buffer.subarray(0, end).toString();
          if (!/^HTTP\/1\.1 101/.test(head) || !head.includes(acceptKey(wsKey))) return m.end(`refused ${/^HTTP\/1\.1 (\d+)/.exec(head)?.[1]}`);
          mark("open");
          ready = true;
          clearTimeout(timer);
          buffer = buffer.subarray(end + 4);
          done();
        }
        buffer = readFrames(buffer, (op, data) => {
          if (op === 1) onText(data.toString());
          else if (op === 10) { m.pongs++; m.onPong?.(); }
          else if (op === 9) m.socket.write(frame(10, data, true));
          else if (op === 8) m.end(`server said goodbye, code ${data.length >= 2 ? data.readUInt16BE(0) : "none"}`);
        });
      });
      // Only the error's code is kept: its text can hold an address.
      for (const s of new Set([m.raw, m.socket])) {
        s.on("error", (e) => m.end(e.code || "error"));
        s.on("close", () => m.end("ended"));
      }
    });
    return m;
  }

  // Test mode only: plan messages from the server, or read what the server noticed.
  async rounds(who, list) {
    await this.budget.take();
    const res = await fetch(new URL(`/rounds?region=${who.region}`, this.url), { method: list ? "POST" : "GET", body: list && JSON.stringify(list),
      headers: { Authorization: `Bearer ${who.pass}` }, signal: AbortSignal.timeout(15_000) });
    let answer;
    try { answer = JSON.parse(await res.text()); } catch { throw new Error(`error page, status ${res.status}`); }
    if (!answer.ok) throw new Error(`server said ${answer.error}`);
    return answer;
  }

  // The iPhone's side: one wake on a brand-new connection, as a shortcut would make.
  async wake(who, mac, onSend) {
    const msg = { v: 1, type: "wake", ts: 0, nonce: crypto.randomBytes(16).toString("hex"), lane: "main" };
    await this.budget.take();
    const wall = Date.now();
    onSend?.();
    msg.ts = Math.floor(wall / 1000);
    msg.proof = await proof(who.key, requestText(msg));
    const start = now();
    let sent;
    const { status, text } = await new Promise((done, fail) => {
      const req = (this.url.protocol === "https:" ? https : http).request(new URL(`/send?region=${who.region}`, this.url), {
        method: "POST", agent: false, headers: { Authorization: `Bearer ${who.pass}`, "Content-Type": "application/json" }, signal: AbortSignal.timeout(30_000),
      }, (res) => {
        let all = "";
        res.setEncoding("utf8").on("data", (d) => (all += d)).on("end", () => done({ status: res.statusCode, text: all })).on("error", fail);
      });
      req.on("socket", (s) => s.once(this.url.protocol === "https:" ? "secureConnect" : "connect", () => (sent = now())));
      req.on("error", (e) => fail(new Error(`phone: ${e.code || e.name}`)));
      req.end(JSON.stringify(msg));
    });
    const end = now();
    let answer;
    try { answer = JSON.parse(text); } catch { throw new Error(`error page, status ${status}`); }
    if (["rate_limited", "unauthorized", "bad_request", "unavailable"].includes(answer.error)) throw new Error(`server said ${answer.error}`);
    const got = mac?.got.get(msg.nonce);
    const { t = {} } = answer;
    if (answer.ok && !sameText(answer.reply.proof, await proof(who.key, replyText(msg.nonce, answer.reply.body)))) throw new Error("bad reply proof");
    return {
      result: answer.ok ? "ok" : answer.error,
      connect: round(sent - start),                                   // phone: DNS, TCP and TLS
      toMac: got === undefined ? undefined : round(got - sent),      // request sent -> Mac's socket has it
      toReply: round(end - sent),                                    // request sent -> phone has the Mac's answer
      inServer: t.forwarded === undefined ? undefined : t.forwarded - t.received,
      macTrip: t.replied === undefined ? undefined : t.replied - t.forwarded,
      ...((await this.slept(wall)) ? { invalid: true } : {}),
    };
  }
}

// ---- The four parts ----

export async function wakePart(t, { regions, tries, cycle, warmGap }) {
  const macs = [];
  for (const region of regions) {
    const who = newMac(region);
    const mac = await t.mac(who);
    t.save({ part: "wake", kind: "first-connect", region, open: round(mac.step.open - mac.step.tls) });
    macs.push({ who, mac });
  }
  await pause(cycle * (1 - 1 / regions.length));
  await Promise.all(macs.map(async (x, i) => {
    await pause((i * cycle) / regions.length);
    for (let n = 0; n < tries; n++) {
      const next = now() + cycle;
      for (const kind of ["cold", "warm"]) {
        if (x.mac.closed !== undefined) {
          t.save({ part: "wake", kind: "dropped", region: x.who.region, why: x.mac.closed });
          x.mac = await t.mac(x.who);
        }
        t.save({ part: "wake", kind, region: x.who.region, ...(await t.wake(x.who, x.mac)) });
        if (kind === "cold") await pause(warmGap);
      }
      if (n < tries - 1) await pause(next - now());
    }
    x.mac.raw.destroy();
  }));
}

export async function connectPart(t, { regions, tries }) {
  const macs = regions.map((region) => ({ who: newMac(region) }));
  for (let n = 0; n <= tries; n++) for (const x of macs) {
    const from = Date.now();
    x.mac?.raw.destroy();
    x.mac = await t.mac(x.who);
    const s = x.mac.step;
    t.save({ part: "connect", kind: n ? "again" : "first-ever", region: x.who.region, dns: round(s.dns), tcp: round(s.tcp - (s.dns || 0)), tls: round(s.tls - s.tcp),
      open: round(s.open - s.tls), total: round(s.open), ...((await t.slept(from)) ? { invalid: true } : {}) });
  }
  for (const x of macs) x.mac.raw.destroy();
}

// What macOS thinks of this script's own connection: its state and any bytes sent but not yet confirmed. No addresses.
const macosState = (port) => new Promise((done) => execFile("/usr/sbin/lsof", ["-nP", "-a", "-p", process.pid, `-iTCP:${port}`, "-FT"], (e, out = "") => {
  const [, state] = /TST=(\w+)/.exec(out) || [];
  const [, waiting] = /TQS=(\d+)/.exec(out) || [];
  done(state ? `${state}${Number(waiting) ? `, ${waiting} bytes unconfirmed` : ""}` : "gone");
}));

export async function quietPart(t, { region, ages, each, keeps = ["none"], families = [0], reviveAfter = 6000, askServerAfter = 60_000 }) {
  const jobs = [];
  for (const keep of keeps) for (let n = 0; n < each; n++) for (const family of families) for (const age of ages) {
    const [type, seconds] = keep.split(":");
    const every = Number(seconds) * 1000;
    const who = newMac(region);
    const wall = Date.now();
    const base = { part: "quiet", kind: type === "none" ? "quiet" : `${type} ${seconds} s`, region, family, age };
    let mac;
    try { mac = await t.mac(who, { tcpKeepAlive: type === "tcp" ? every / 1000 : 0, family }); } catch (e) {
      if (/refused/.test(e.message)) throw e;
      t.save({ ...base, result: e.message });
      continue;
    }
    const born = now();
    const port = mac.raw.localPort;
    if (type === "poke") {
      const count = Math.floor((age * 60_000 - 1000) / every);
      await t.rounds(who, Array.from({ length: count }, (_, i) => ({ id: `p${i}`, lane: "main", at: Date.now() + (i + 1) * every })));
    }
    jobs.push((async () => {
      const pinger = type === "ping" ? setInterval(() => mac.send("yawn-ping"), every) : type === "wsping" ? setInterval(mac.wsPing, every) : 0;
      await pause(age * 60_000 - (now() - born));
      clearInterval(pinger);
      const row = { ...base, pongs: mac.pongs, pokes: mac.pokes, macos: await macosState(port) };
      if (mac.closed) Object.assign(row, { closed: mac.closed, closedAfter: round((mac.closedAt - born) / 1000) });
      let sent;
      const leaving = new Promise((done) => (sent = done));
      const waking = t.wake(who, mac, () => { row.sentAfter = round((now() - born) / 1000); sent(); });
      waking.catch(sent);
      await leaving;                       // the request limit can hold a wake back, and the Mac must not speak before it
      // No sign of the wake: does speaking first, from the Mac's side, bring the connection back?
      const pongs = mac.pongs;
      await Promise.race([waking.catch(() => {}), pause(reviveAfter)]);
      const lost = !mac.got.size;
      if (lost && !mac.closed) {
        const asked = now();
        mac.send("yawn-ping");
        await new Promise((done) => { mac.onPong = mac.onClose = done; setTimeout(done, 12_000); });
        row.revive = `${mac.pongs > pongs ? "answered" : mac.closed ? "closed: " + mac.closed : "silence"} after ${round(now() - asked)} ms`;
      }
      Object.assign(row, await waking);
      if (lost && row.result === "ok") row.result = "lost until the Mac spoke";
      if (lost) {
        if (!mac.closed) row.secondWake = (await t.wake(who, mac)).result;
        await pause(askServerAfter);
        const { events } = await t.rounds(who);
        const opened = events.find((e) => e.event === "open");
        row.server = events.filter((e) => e.event !== "open").map((e) => `${e.event} ${e.code ?? ""} at ${round((e.at - opened?.at) / 1000)} s`).join(", ") || "still open";
      }
      t.save({ ...row, ...((await t.slept(wall)) ? { invalid: true } : {}) });
      mac.raw.destroy();
    })().catch((e) => {
      if (/error page|server said/.test(e.message)) throw e;
      t.save({ ...base, result: e.message });
    }));
  }
  await Promise.all(jobs);
}

// "ended": the connection closes with no WebSocket goodbye. "reset": thrown away at once.
// "frozen": it stays up but nobody answers, which is all the server can see at first when a Mac really vanishes.
export async function cutPart(t, { region, each, probes = [0, 500, 1000, 2000, 5000, 10_000] }) {
  for (let n = 0; n < each; n++) for (const kind of ["ended", "reset"]) {
    const who = newMac(region);
    const mac = await t.mac(who);
    await pause(1500);
    if (kind === "reset") mac.raw.resetAndDestroy(); else mac.raw.destroy();
    const cut = now();
    let known = false;
    await Promise.all(probes.map(async (at) => {
      await pause(at);
      if (known) return;
      const sentAt = round(now() - cut);
      const { result, toReply, invalid } = await t.wake(who, mac);
      if (result === "mac_not_connected") known = true;
      t.save({ part: "cut", kind, region, sentAt, result, toReply, invalid });
    }));
  }
  for (const kind of ["frozen", "frozen, new connection after 2 s"]) {
    const who = newMac(region);
    const mac = await t.mac(who);
    await pause(1500);
    mac.mute = true;
    const first = t.wake(who, mac);
    let again;
    if (kind !== "frozen") { await pause(2000); again = await t.mac(who); }
    const { result, toReply, invalid } = await first;
    t.save({ part: "cut", kind, region, result, toReply, invalid });
    if (again) t.save({ part: "cut", kind: "next wake after that", region, ...(await t.wake(who, again)) });
    mac.raw.destroy();
    again?.raw.destroy();
  }
}

// ---- Report ----

const spread = (rows, name) => {
  const list = rows.map((r) => r[name]).filter((x) => x !== undefined);
  return list.length ? `${Math.round(median(list))}/${Math.max(...list)}` : "-";
};
export function report(rows) {
  const lines = [];
  const good = rows.filter((r) => !r.invalid);
  const group = (part, by) => Object.entries(Object.groupBy(good.filter((r) => r.part === part), by));
  const table = (title, groups, names) => {
    if (!groups.length) return;
    lines.push("", `${title} (median/worst, ms)`);
    for (const [name, list] of groups) lines.push(`  ${name.padEnd(28)} n=${String(list.length).padEnd(3)} ${names.map((x) => `${x} ${spread(list, x)}`).join("  ")}`);
  };
  table("WAKE", group("wake", (r) => `${r.kind} ${r.region || "(none)"}${r.result && r.result !== "ok" ? " " + r.result : ""}`).sort(), ["connect", "toMac", "toReply", "inServer", "macTrip", "open"]);
  table("NEW CONNECTION", group("connect", (r) => `${r.kind} ${r.region || "(none)"}`).sort(), ["dns", "tcp", "tls", "open", "total"]);
  const quiet = good.filter((r) => r.part === "quiet");
  if (quiet.length) lines.push("", "QUIET CONNECTIONS");
  for (const r of quiet.sort((x, y) => x.kind.localeCompare(y.kind) || (x.family || 0) - (y.family || 0) || x.age - y.age)) {
    lines.push(`  ${r.kind}${r.family ? ` IPv${r.family}` : ""} ${r.age} min: ${r.result}, to Mac ${r.toMac ?? "-"} ms, to reply ${r.toReply} ms${r.macos ? `, macOS says ${r.macos}` : ""}` +
      `${r.closed ? `, closed after ${r.closedAfter} s: ${r.closed}` : ""}${r.pongs ? `, ${r.pongs} pongs` : ""}${r.pokes ? `, ${r.pokes} pokes` : ""}` +
      `${r.revive ? `, Mac speaks: ${r.revive}` : ""}${r.secondWake ? `, then ${r.secondWake}` : ""}${r.server ? `, server: ${r.server}` : ""}`);
  }
  const cut = good.filter((r) => r.part === "cut");
  if (cut.length) lines.push("", "CUT WITHOUT A GOODBYE");
  for (const r of cut) lines.push(`  ${r.kind}${r.sentAt === undefined ? "" : `, wake ${r.sentAt} ms later`}: ${r.result} after ${r.toReply} ms`);
  const bad = rows.length - good.length;
  if (bad) lines.push("", `${bad} result(s) thrown out because this Mac slept.`);
  for (const r of rows.filter((x) => x.part === "stopped")) lines.push("", `STOPPED ${r.which}: ${r.why}`);
  return lines.join("\n");
}

async function main() {
  const text = (def) => ({ type: "string", default: def });
  const { values: o } = parseArgs({ options: {
    url: { type: "string" }, part: text("wake"), out: text("results.ndjson"), regions: text(["none", ...REGIONS].join(",")),
    region: text(""), tries: text("15"), cycle: text("75"), gap: text("3"), ages: text("2,5,10,15,20,30"), each: text("3"),
    keep: text("none"), family: text("0"), "per-minute": text("15"), max: text("700"), limit: text("45"), report: { type: "boolean", default: false },
  } });
  if (o.report) return console.log(report(fs.readFileSync(o.out, "utf8").trim().split("\n").map((l) => JSON.parse(l))));
  if (!o.url) { console.error("Add --url https://<server>"); process.exit(1); }
  const num = (name) => Number(o[name]);
  const rows = [];
  const save = (row) => { rows.push(row); fs.appendFileSync(o.out, JSON.stringify(row) + "\n"); };
  const t = new Tester(o.url, { save, perMinute: num("per-minute"), max: num("max") });
  const finish = (code) => { t.stop(); console.log(report(rows), `\n\n${t.budget.used} requests used.`); process.exit(code); };
  setTimeout(() => { save({ part: "stopped", which: "everything", why: "time limit" }); finish(1); }, num("limit") * 60_000);
  const regions = o.regions.split(",").map((r) => (r === "none" ? "" : r));
  const parts = {
    wake: () => wakePart(t, { regions, tries: num("tries"), cycle: num("cycle") * 1000, warmGap: num("gap") * 1000 }),
    connect: () => connectPart(t, { regions, tries: num("tries") }),
    quiet: () => quietPart(t, { region: o.region, ages: o.ages.split(",").map(Number), each: num("each"), keeps: o.keep.split(","), families: o.family.split(",").map(Number) }),
    cut: () => cutPart(t, { region: o.region, each: num("each") }),
  };
  await Promise.all(o.part.split(",").map(async (which) => {
    try { await parts[which](); } catch (e) { save({ part: "stopped", which, why: e.message }); }
  }));
  finish(0);
}
if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) await main();
