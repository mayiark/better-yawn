// The real worker in Cloudflare's own runtime, on this Mac only. It comes with wrangler.
import test, { after, before } from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import net from "node:net";
import { fileURLToPath } from "node:url";
import { Miniflare, convertV4MiniflareOptions } from "miniflare";
import { frame, readFrames } from "../../tests/server-wake/ws.mjs";
import { macId } from "../src/protocol.js";

const src = fileURLToPath(new URL("../src/", import.meta.url));
let mf, url, count = 0;

before(async () => {
  mf = new Miniflare(convertV4MiniflareOptions({
    name: "relay", host: "127.0.0.1", cf: false, compatibilityDate: "2026-12-01", modulesRoot: src,
    modules: ["worker.js", "core.js", "protocol.js"].map((name) => ({ type: "ESModule", path: src + name, contents: fs.readFileSync(src + name, "utf8") })),
    durableObjects: { MAC: { className: "MacObject", useSQLite: true } },
    ratelimits: { LIMITER: { namespace_id: "1", simple: { limit: 1000, period: 60 } } },
  }));
  url = await mf.ready;
});
after(() => mf.dispose());

// Each test is another Mac.
function pair() {
  const authorization = "Bearer " + (++count).toString(16).padStart(64, "0");
  const mac = {
    press: async () => {
      const m = { v: 1, type: "wake", ts: Math.floor(Date.now() / 1000), nonce: (++count).toString(16).padStart(32, "0"), lane: "main", proof: "b".repeat(64) };
      return (await fetch(new URL("/send", url), { method: "POST", headers: { authorization }, body: JSON.stringify(m) })).json();
    },
    // A plain socket that answers nothing by itself, not even a goodbye, like a connection that has died.
    connect: () => new Promise((done) => {
      const socket = net.connect(url.port, "127.0.0.1");
      const c = { got: [], closed: [], answer: (m, body) => socket.write(frame(1, JSON.stringify({ t: "reply", nonce: m.nonce, body, proof: "p" }), true)) };
      let buffer = Buffer.alloc(0), open = false;
      socket.on("error", () => {});
      socket.on("data", (chunk) => {
        buffer = Buffer.concat([buffer, chunk]);
        if (!open) {
          const end = buffer.indexOf("\r\n\r\n");
          if (end < 0) return;
          open = true;
          buffer = buffer.subarray(end + 4);
          done(c);
        }
        buffer = readFrames(buffer, (op, data) => op === 8 ? c.closed.push(data.readUInt16BE(0)) : c.got.push(JSON.parse(data)));
      });
      socket.write(["GET /mac?lane=main HTTP/1.1", "Host: relay", "Connection: Upgrade", "Upgrade: websocket", "Sec-WebSocket-Version: 13",
        "Sec-WebSocket-Key: MDEyMzQ1Njc4OWFiY2RlZg==", "Authorization: " + authorization, "", ""].join("\r\n"));
    }),
    hibernate: async () => mf.unsafeEvictDurableObject("relay", "MacObject", { name: ":" + (await macId(authorization)), webSockets: "hibernate" }),
  };
  return mac;
}
async function until(check) {
  for (const end = Date.now() + 3000; !check();) {
    assert.ok(Date.now() < end, "nothing happened for 3 s");
    await new Promise((done) => setTimeout(done, 5));
  }
}

test("a waiting wake arrives on the new connection while the dead one still looks open", async () => {
  const mac = pair();
  const old = await mac.connect();
  const answer = mac.press();
  await until(() => old.got.length);
  const fresh = await mac.connect();
  await until(() => fresh.got.length);
  assert.deepEqual(fresh.got, old.got);
  fresh.answer(fresh.got[0], "new");
  assert.equal((await answer).reply.body, "new");
});
test("an answer that comes late on the old connection still counts", async () => {
  const mac = pair();
  const old = await mac.connect();
  const answer = mac.press();
  await until(() => old.got.length);
  const fresh = await mac.connect();
  await until(() => fresh.got.length && old.closed.length);
  assert.deepEqual(old.closed, [4000]);
  old.answer(old.got[0], "old");
  assert.equal((await answer).reply.body, "old");
});
test("two reconnects during one wait", async () => {
  const mac = pair();
  const first = await mac.connect();
  const answer = mac.press();
  await until(() => first.got.length);
  const second = await mac.connect();
  await until(() => second.got.length);
  const third = await mac.connect();
  await until(() => third.got.length);
  third.answer(third.got[0], "third");
  assert.equal((await answer).reply.body, "third");
});
test("it also works after the object has hibernated, and nothing old is sent afterwards", async () => {
  const mac = pair();
  const old = await mac.connect();
  await mac.hibernate();
  const answer = mac.press();
  await until(() => old.got.length);
  const fresh = await mac.connect();
  await until(() => fresh.got.length);
  fresh.answer(fresh.got[0], "awake");
  assert.equal((await answer).reply.body, "awake");

  await mac.hibernate();
  const last = await mac.connect();
  const next = mac.press();
  await until(() => last.got.length);
  assert.notEqual(last.got[0].nonce, old.got[0].nonce);
  last.answer(last.got[0], "next");
  assert.equal((await next).reply.body, "next");
});
