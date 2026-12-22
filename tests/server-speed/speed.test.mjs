// node --test    (only talks to the pretend server on this Mac)
import test from "node:test";
import assert from "node:assert/strict";
import { startLocal } from "../server-wake/local-server.mjs";
import { Budget, Tester, connectPart, cutPart, quietPart, report, wakePart } from "./speed.mjs";

async function local(run) {
  const server = await startLocal();
  const rows = [];
  const t = new Tester(server.url, { save: (r) => rows.push(r), perMinute: 1000 });
  try { await run(t, rows, server); } finally { t.stop(); server.stop(); }
}

test("the budget holds requests back and stops at the end", async () => {
  const b = new Budget(2, 3);
  await b.take(); await b.take();
  let third = false;
  b.take().then(() => (third = true));
  await new Promise((r) => setTimeout(r, 300));
  assert.equal(third, false);
  b.times = [];                         // pretend the minute is over
  await assert.rejects(new Budget(5, 0).take(), /used up/);
});
test("wake, connect and quiet parts", { timeout: 30_000 }, () => local(async (t, rows, server) => {
  await wakePart(t, { regions: ["", "weur"], tries: 2, cycle: 500, warmGap: 50 });
  await connectPart(t, { regions: [""], tries: 2 });
  await quietPart(t, { region: "", ages: [0.02], each: 2, keeps: ["ping:0.5"], families: [4] });
  const wakes = rows.filter((r) => r.kind === "cold" || r.kind === "warm");
  assert.equal(wakes.length, 8);
  for (const r of [...wakes, ...rows.filter((x) => x.part === "quiet")]) {
    assert.equal(r.result, "ok");
    assert.ok(r.toMac >= 0 && r.toMac <= r.toReply && r.toReply < 500, JSON.stringify(r));
  }
  assert.equal(rows.filter((r) => r.part === "connect" && r.kind === "again").length, 2);
  assert.ok(rows.filter((r) => r.part === "quiet").every((r) => r.pongs === 2));
  assert.equal(rows.some((r) => r.part === "stopped"), false);
  // No secrets or addresses in what gets saved.
  assert.doesNotMatch(JSON.stringify(rows) + report(rows), new RegExp(`[0-9a-f]{32}|127\\.0\\.0|localhost|${new URL(server.url).port}`));
}));
test("a cut connection is noticed, a frozen one times out", { timeout: 120_000 }, () => local(async (t, rows) => {
  await cutPart(t, { region: "", each: 1, probes: [200] });
  const of = (kind) => rows.find((r) => r.kind === kind);
  // The pretend server doesn't notice a plain "ended", so only the real one can answer that.
  assert.equal(of("ended").sentAt >= 200, true);
  assert.equal(of("reset").result, "mac_not_connected");
  assert.equal(of("frozen").result, "mac_timeout");
  assert.equal(of("next wake after that").result, "ok");
}));
test("server messages arrive, and a lost connection is looked into", { timeout: 100_000 }, () => local(async (t, rows, server) => {
  await quietPart(t, { region: "", ages: [0.05], each: 1, keeps: ["poke:0.8", "tcp:1"] });
  assert.deepEqual(rows.map((r) => [r.result, r.pokes, r.macos]), [["ok", 2, "ESTABLISHED"], ["ok", 0, "ESTABLISHED"]]);
  // The server's messages go nowhere, as when a router forgets the connection. Speaking first still works.
  const real = Tester.prototype.mac;
  t.mac = async (...a) => { const m = await real.apply(t, a); m.mute = true; return m; };
  await quietPart(t, { region: "", ages: [0.01], each: 1, reviveAfter: 300, askServerAfter: 10 });
  assert.match(rows[2].revive, /^answered/);
  assert.equal(rows[2].result, "mac_timeout");
  assert.equal(rows[2].server, "still open");
  // A wake that only gets through because the Mac spoke must never count as "ok".
  t.mac = async (...a) => {
    const m = await real.apply(t, a);
    const { wake } = t;
    t.wake = async (who, mac, onSend) => {
      t.wake = wake;
      onSend();
      await new Promise((done) => { mac.send = done; });
      return { result: "ok", toMac: 400 };
    };
    return m;
  };
  await quietPart(t, { region: "", ages: [0.01], each: 1, reviveAfter: 300, askServerAfter: 10 }).catch(() => {});
  assert.equal(rows[3].result, "lost until the Mac spoke");
}));
test("results measured across a sleep are thrown out", () => {
  const row = { part: "wake", kind: "cold", region: "", result: "ok", toReply: 100 };
  const text = report([row, { ...row, toReply: 99_999, invalid: true }]);
  assert.match(text, /toReply 100\/100/);
  assert.match(text, /1 result\(s\) thrown out/);
});
