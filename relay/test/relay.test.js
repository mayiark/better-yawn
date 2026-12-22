import test from "node:test";
import assert from "node:assert/strict";
import { limitKey, macAccepts, macId, parseRequest, proof, replyText, requestText } from "../src/protocol.js";
import { RelayCore } from "../src/core.js";

const K = "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f";
let count = 0;
async function message(over = {}, now = 1_800_000_000_000) {
  const m = { v: 1, type: "wake", ts: Math.floor(now / 1000), nonce: (++count).toString(16).padStart(32, "0"), lane: "main", ...over };
  return { ...m, proof: over.proof || (await proof(K, requestText(m))) };
}
function relay({ connected = true, answer = true, testMode = true, wait = 30 } = {}) {
  const store = new Map();
  const r = { store, clock: 1_800_000_000_000, sent: [], alarms: [] };
  r.core = new RelayCore({
    get: async (k) => structuredClone(store.get(k)),
    put: async (k, v) => void store.set(k, structuredClone(v)),
    clear: async () => store.clear(),
    connected: () => connected,
    setAlarm: async (ms) => void r.alarms.push(ms),
    now: () => r.clock,
    testMode,
    send(lane, text) {
      if (!connected) return false;
      const m = JSON.parse(text);
      r.sent.push({ lane, ...m });
      if (answer && m.t === "msg") queueMicrotask(() => r.core.fromMac(lane, JSON.stringify({ t: "reply", nonce: m.nonce, body: "{}", proof: "p" })));
      return true;
    },
  }, wait);
  r.post = async (over) => r.core.send(JSON.stringify(await message(over, r.clock)));
  return r;
}

test("proof matches the vector in the protocol document", async () => {
  const m = { type: "wake", ts: 1800000000, nonce: "00112233445566778899aabbccddeeff", lane: "main" };
  assert.equal(await proof(K, requestText(m)), "f94de39d212a14ab187a54c6024e4ce9b77298f277519ca025c53ba6564b220d");
});
test("a wake reaches the Mac and its reply comes back", async () => {
  const r = relay();
  const out = await r.post();
  assert.equal(out.status, 200);
  assert.equal(out.body.reply.body, "{}");
  assert.equal(r.sent.length, 1);
});
test("only wake, presence and status exist", async () => {
  const r = relay();
  for (const type of ["shell", "sleep", "", null, "WAKE"]) assert.equal((await r.post({ type })).body.error, "bad_request");
  for (const type of ["presence", "status"]) assert.equal((await r.post({ type })).status, 200);
  assert.equal(r.sent.length, 2);
});
test("junk is refused and extra fields are dropped", async () => {
  for (const bad of ["", "{", "[]", "null", "x".repeat(2000), '{"v":1}']) assert.equal(parseRequest(bad), null);
  const m = await message();
  assert.equal("extra" in parseRequest(JSON.stringify({ ...m, extra: "run me" })), false);
});
test("old, future and repeated messages never reach the Mac", async () => {
  const r = relay();
  const now = r.clock / 1000;
  assert.equal((await r.post({ ts: now - 61 })).body.error, "stale");
  assert.equal((await r.post({ ts: now + 61 })).body.error, "stale");
  const nonce = "f".repeat(32);
  assert.equal((await r.post({ nonce })).status, 200);
  assert.equal((await r.post({ nonce })).body.error, "replayed");
  assert.equal(r.sent.length, 1);
});
test("messages of any type are limited to 6 a minute and 60 an hour", async () => {
  const r = relay();
  for (let i = 0; i < 6; i++) assert.equal((await r.post()).status, 200);
  assert.equal((await r.post()).body.error, "rate_limited");
  let ok = 6;
  for (let i = 0; i < 100; i++) { r.clock += 15_000; if ((await r.post({ type: ["wake", "status", "presence"][i % 3] })).status === 200) ok++; }
  assert.equal(ok, 60);
});
test("a missing or silent Mac gives a clear error", async () => {
  assert.equal((await relay({ connected: false }).post()).body.error, "mac_not_connected");
  assert.equal((await relay({ answer: false }).post()).body.error, "mac_timeout");
});
test("the Mac refuses bad keys, repeats and old messages", async () => {
  const now = 1_800_000_000_000;
  const seen = { newest: 0, seen: new Map() };
  const m = await message();
  assert.equal(await macAccepts({ ...m, proof: "0".repeat(64) }, K, seen, now, now), false);
  assert.equal(await macAccepts({ ...m, type: "status" }, K, seen, now, now), false);
  assert.equal(await macAccepts(m, K, seen, now, now), true);
  assert.equal(await macAccepts(m, K, seen, now, now), false);
  const old = await message({}, now - 120_000);
  assert.equal(await macAccepts(old, K, seen, now, now), false);
  assert.equal(await macAccepts(await message(), K, seen, now + 3600_000, now), true, "clock wrong just after a wake");
  assert.equal(await macAccepts(await message({}, now + 90_000), K, seen, now + 90_000, now + 90_000), true);
  assert.equal(await macAccepts(m, K, seen, now + 86_400_000, now), false, "a lying relay sends an old wake again");
  assert.notEqual(replyText("a", "b"), requestText(m));
});
test("the pass maps to a private name and bad passes are refused", async () => {
  const id = await macId("Bearer " + K);
  assert.match(id, /^[0-9a-f]{64}$/);
  assert.ok(!id.includes(K));
  for (const bad of [null, "", K, "Bearer short", "Bearer " + "g".repeat(64)]) assert.equal(await macId(bad), null);
});
test("timed test wakes go out once, on time, and record the answer", async () => {
  const r = relay();
  const at = r.clock + 60_000;
  assert.equal((await r.core.plan(JSON.stringify([{ id: "r2", lane: "plain", at: at + 60_000 }, { id: "r1", lane: "plain", at }]))).status, 200);
  assert.deepEqual(r.alarms, [at]);
  r.clock = at;
  await r.core.alarm();
  assert.deepEqual(r.sent.map((s) => s.id), ["r1"]);
  assert.equal(r.alarms.at(-1), at + 60_000);
  r.clock += 1500;
  await r.core.fromMac("plain", JSON.stringify({ t: "ack", id: "r1" }));
  const { rounds } = (await r.core.results()).body;
  assert.equal(rounds[0].replied - rounds[0].forwarded, 1500);
  assert.equal(rounds[1].forwarded, undefined);
});
test("timed wakes are off unless test mode is on, and bad plans are refused", async () => {
  assert.equal((await relay({ testMode: false }).core.plan("[]")).status, 404);
  assert.equal((await relay({ testMode: false }).core.results()).status, 404);
  const r = relay();
  for (const bad of ["", "[]", "{}", '[{"id":"a","lane":"plain","at":1}]']) assert.equal((await r.core.plan(bad)).status, 400);
});
test("a timed wake with no connection is recorded as such", async () => {
  const r = relay({ connected: false });
  await r.core.plan(JSON.stringify([{ id: "r1", lane: "plain", at: r.clock }]));
  await r.core.alarm();
  assert.equal((await r.core.results()).body.rounds[0].notConnected, true);
});

test("an offline Mac leaves nothing in storage and uses up no wakes", async () => {
  const r = relay({ connected: false });
  for (let i = 0; i < 10; i++) assert.equal((await r.post()).body.error, "mac_not_connected");
  assert.equal(r.store.size, 0);
});
test("everything is deleted after an idle hour", async () => {
  const r = relay({ testMode: false });
  await r.post();
  assert.equal(r.store.size, 1);
  assert.equal(r.alarms.at(-1), r.clock + 3600_000);
  await r.core.alarm();
  assert.equal(r.store.size, 0);
});
test("turning test mode off stops wakes that were already planned", async () => {
  const r = relay({ testMode: false });
  r.store.set("rounds", [{ id: "r1", lane: "plain", at: r.clock }]);
  await r.core.alarm();
  assert.equal(r.sent.length, 0);
});
test("a flooding connection is cut off", async () => {
  const r = relay();
  let ok = 0;
  for (let i = 0; i < 30; i++) if (await r.core.fromMac("main", "junk")) ok++;
  assert.equal(ok, 20);
  r.clock += 61_000;
  assert.equal(await r.core.fromMac("main", "junk"), true);
});
test("one IPv6 home counts as one address", () => {
  assert.equal(limitKey("203.0.113.7"), "203.0.113.7");
  assert.equal(limitKey("2001:db8:1:2:aaaa::1"), limitKey("2001:0DB8:1:2::ffff"));
  assert.notEqual(limitKey("2001:db8:1:2::1"), limitKey("2001:db8:1:3::1"));
  assert.equal(limitKey("2001:db8::1"), "2001:db8:0:0");
  assert.equal(limitKey(null), "local");
});
