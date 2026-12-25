// node --test counter/test/    (the real worker in Cloudflare's own runtime, on this Mac only. It comes with wrangler.)
import test, { after } from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import { createRequire } from "node:module";
import { fileURLToPath, pathToFileURL } from "node:url";

const root = fileURLToPath(new URL("../../", import.meta.url));
if (!fs.existsSync(root + "relay/node_modules/wrangler")) {
  console.error("These tests need Cloudflare's server. Run `npm ci` in relay/ first.");
  process.exit(1);
}
const relay = createRequire(root + "relay/");
const { Miniflare, convertV4MiniflareOptions } = await import(pathToFileURL(relay.resolve("miniflare")));
const { unstable_readConfig: readConfig } = await import(pathToFileURL(relay.resolve("wrangler")));
const config = readConfig({ config: root + "counter/wrangler.jsonc" }, { hideWarnings: true });

const running = [];
after(() => Promise.all(running.map((mf) => mf.dispose())));

// A fresh counter. `limits` stands in for the ones in wrangler.jsonc.
async function start(limits = config.ratelimits.map((l) => ({ ...l, simple: { limit: 100_000, period: 60 } }))) {
  const mf = new Miniflare(convertV4MiniflareOptions({
    name: "counter", host: "127.0.0.1", cf: false, compatibilityDate: config.compatibility_date, modulesRoot: root,
    modules: ["counter/src/worker.js", "relay/src/protocol.js"].map((path) => ({ type: "ESModule", path: root + path, contents: fs.readFileSync(root + path, "utf8") })),
    durableObjects: { COUNTS: { className: "Counts", useSQLite: true } }, unsafeInspectDurableObjects: true,
    ratelimits: Object.fromEntries(limits.map(({ name, ...rest }) => [name, rest])),
  }));
  running.push(mf);
  const url = await mf.ready;
  // Looks into the storage from outside, like Cloudflare's dashboard does. The worker itself has no way to do that.
  const sql = async (query) => (await mf.unsafeGetDurableObjectStorage("counter", "Counts", { name: "all" })).exec(query);
  return { url, sql, send: async (body, init) => (await fetch(url, { method: "POST", body, ...init })).status };
}
const message = (version = "0.1.0", first) => JSON.stringify({ version, first });      // undefined is left out

test("one more for this day and version, and nothing else is kept", async () => {
  const c = await start();
  for (const body of [message(), message(), message("0.2.0")]) assert.equal(await c.send(body), 204);
  const day = new Date().toISOString().slice(0, 10);
  assert.deepEqual(await c.sql("SELECT * FROM counts ORDER BY version"), [
    { day, version: "0.1.0", messages: 2, new_macs: 0 },
    { day, version: "0.2.0", messages: 1, new_macs: 0 },
  ]);
  const tables = await c.sql("SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE '\\_%' ESCAPE '\\'");
  assert.deepEqual(tables.map((t) => t.name), ["counts"]);

  // The next day starts again.
  await c.sql("UPDATE counts SET day = '2020-01-01'");
  await c.send(message());
  assert.deepEqual(await c.sql(`SELECT messages FROM counts WHERE day = '${day}'`), [{ messages: 1 }]);
  assert.equal((await c.sql("SELECT * FROM counts")).length, 3);
});
test("the total is every first message, over all days", async () => {
  const c = await start();
  for (const body of [message(undefined, true), message(), message("0.2.0", true), message(undefined, true)]) assert.equal(await c.send(body), 204);
  await c.sql("UPDATE counts SET day = '2020-01-01'");
  for (const body of [message(), message(undefined, true)]) assert.equal(await c.send(body), 204);
  // The queries in wrangler.jsonc, as someone would copy them.
  const queries = [...fs.readFileSync(root + "counter/wrangler.jsonc", "utf8").matchAll(/\/\/ +(SELECT .*)/g)].map((m) => m[1].replace("2030-01-31", "2020-01-01"));
  const answers = [];
  for (const query of queries) answers.push((await c.sql(query)).map((row) => Object.values(row)));
  assert.deepEqual(answers, [[[new Date().toISOString().slice(0, 10), 2], ["2020-01-01", 4]], [[4]], [["0.1.0", 3], ["0.2.0", 1]]]);
});
test("anything but the one message is refused and leaves nothing", async () => {
  const c = await start();
  const junk = ["", "{}", "hello", message("other"), message("1.0"), message("0.1.0-mine"), message("0.1.0' --"), message("0.1.100"), message() + " ", message() + "\n", " " + message(),
    message("0.1.0", false), message("0.1.0", 1), message("0.1.0", "x"), `{"first":true,"version":"0.1.0"}`, message("0.1.0", true).replace("}", `,"first":true}`), `{"first":true}`,
    // Nothing about the Mac, wherever it stands.
    `{"model":"Mac16,1","version":"0.1.0"}`, `{"version":"0.1.0","model":"Mac16,1"}`, `{"version":"0.1.0","id":1}`, message().padEnd(41), "x".repeat(100_000)];
  for (const body of junk) assert.equal(await c.send(body), 400, body.slice(0, 80));
  // Without a length it could go on forever.
  assert.equal(await c.send(new Blob([message()]).stream(), { duplex: "half" }), 400);
  assert.equal(await c.send(message()), 204);
  assert.equal((await c.sql("SELECT * FROM counts")).length, 1);
  assert.equal(await c.send(message("10.10.10", true)), 204);     // the longest there can be fits
});
test("there is nothing to read from outside", async () => {
  const c = await start();
  await c.send(message());
  const page = await fetch(c.url);
  assert.equal(page.status, 200);
  assert.doesNotMatch(await page.text(), /\d/);
  for (const path of ["/counts", "/all", "/?day=2030-01-31", "/.."]) {
    const r = await fetch(new URL(path, c.url));
    assert.doesNotMatch(await r.text(), /\d/);
  }
  assert.equal((await fetch(c.url, { method: "PUT", body: message() })).status, 405);
  assert.equal((await fetch(new URL("/x", c.url), { method: "POST", body: message() })).status, 404);
});
test("made-up versions can't fill the storage, and every message still counts", async () => {
  const c = await start();
  await c.send(message());
  for (let n = 0; n < 520; n += 40) {
    await Promise.all(Array.from({ length: 40 }, (_, i) => c.send(message(`9.${Math.floor((n + i) / 100)}.${(n + i) % 100}`, i % 2 ? true : undefined))));
  }
  const [{ rows, total, new: ever }] = await c.sql("SELECT count(*) AS rows, sum(messages) AS total, sum(new_macs) AS new FROM counts");
  assert.equal(rows, 501);
  assert.equal(total, 521);
  assert.equal(ever, 260, "a full day loses no first message either");
  assert.equal(await c.send(message()), 204);
  assert.deepEqual(await c.sql("SELECT messages FROM counts WHERE version = '0.1.0'"), [{ messages: 2 }]);
});
test("one address can't send on and on", async () => {
  const c = await start(config.ratelimits);
  let n = 0;
  while (n < 20 && (await c.send(message())) === 204) n++;
  assert.ok(n >= 5 && n <= 10, `${n} went through`);     // the minute can end once in between
  const [{ messages }] = await c.sql("SELECT messages FROM counts");
  assert.equal(messages, n);
});
test("one customer with very many IPv6 addresses can't either", async () => {
  const c = await start(config.ratelimits);
  let through = 0;
  for (let i = 0; i < 200; i++) if (await c.send(message(), { headers: { "CF-Connecting-IP": `2001:db8:1:${i.toString(16)}::1` } }) === 204) through++;
  assert.ok(through >= 50 && through <= 100, `${through} went through`);
  assert.equal(await c.send(message(), { headers: { "CF-Connecting-IP": "2001:db8:2::1" } }), 204);
});
// Any web page can make every visitor's browser send this message. A browser always says that it came from a page, and Yawn never does.
test("a web page can't make its visitors count as Macs", async () => {
  const c = await start();
  for (const Origin of ["https://example.com", "null"]) assert.equal(await c.send(message(undefined, true), { headers: { Origin } }), 403);
  assert.deepEqual(await c.sql("SELECT * FROM counts"), []);
});
test("the settings: apart from the wake servers, no logs, no second address", () => {
  const relayConfigs = ["relay/wrangler.jsonc", "scripts/wake-server.jsonc"].map((file) => readConfig({ config: root + file }, { hideWarnings: true }));
  assert.equal(config.workers_dev, false);
  assert.equal(config.preview_urls, false);
  assert.equal(config.observability.enabled, false);
  for (const other of relayConfigs) {
    assert.notEqual(config.name, other.name);
    for (const theirs of other.ratelimits) for (const ours of config.ratelimits) assert.notEqual(ours.namespace_id, theirs.namespace_id);
  }
});
