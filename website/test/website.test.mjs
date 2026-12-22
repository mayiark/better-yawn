// node --test website/test/    (Cloudflare's own server for such files, on this Mac only, with a copy of the website)
import test, { after, before } from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { spawn, spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";

const site = fileURLToPath(new URL("..", import.meta.url));
const wrangler = path.join(site, "../relay/node_modules/.bin/wrangler");
const finished = fs.readFileSync(path.join(site, "../scripts/install.sh"), "utf8").replace("@VERSION@", "9.9.9").replace("@SHA256@", "a".repeat(64));
let lab, server, url;

before(async () => {
  lab = fs.mkdtempSync(path.join(os.tmpdir(), "yawn-website-"));
  fs.cpSync(path.join(site, "public"), path.join(lab, "public"), { recursive: true });
  fs.copyFileSync(path.join(site, "wrangler.jsonc"), path.join(lab, "wrangler.jsonc"));
  fs.writeFileSync(path.join(lab, "public/install"), finished);
  server = spawn(wrangler, ["dev", "--ip", "127.0.0.1", "--port", "0"], { cwd: lab,
    env: { ...process.env, CI: "1", WRANGLER_SEND_METRICS: "false", WRANGLER_HIDE_BANNER: "true", CLOUDFLARE_CF_FETCH_ENABLED: "false", WRANGLER_LOG_PATH: lab } });
  let said = "";
  url = await new Promise((done, fail) => {
    for (const stream of [server.stdout, server.stderr]) stream.on("data", (data) => {
      const at = /Ready on (http:\/\/127\.0\.0\.1:\d+)/.exec(said += data);
      if (at) done(at[1]);
    });
    server.on("exit", () => fail(new Error(said)));
  });
}, { timeout: 60_000 });
after(async () => {
  if (server?.exitCode === null) await new Promise((done) => { server.on("exit", done); server.kill(); });
  fs.rmSync(lab, { recursive: true, force: true });
});

test("the page and a plain 404, both with the security headers", async () => {
  for (const [at, status] of [["/", 200], ["/nope", 404], ["/_headers", 404], ["/install", 200]]) {
    const r = await fetch(url + at);
    assert.equal(r.status, status, at);
    const policy = r.headers.get("content-security-policy");
    assert.match(policy, /^default-src 'none';/);
    assert.doesNotMatch(policy, /https?:|\*/);          // nothing from other servers
    assert.equal(r.headers.get("x-content-type-options"), "nosniff");
    assert.match(r.headers.get("cache-control"), /^public, max-age=0, must-revalidate, no-transform$/);
    assert.equal(r.headers.get("set-cookie"), null);
  }
});
test("the install line gets the whole script, with and without -L", () => {
  for (const flags of ["-fsSL", "-fsS"]) {
    const r = spawnSync("curl", [flags, url + "/install"], { encoding: "utf8" });
    assert.equal(r.status, 0);
    assert.equal(r.stdout, finished);
  }
  const type = spawnSync("curl", ["-fsSo", "/dev/null", "-w", "%{content_type}", url + "/install"], { encoding: "utf8" });
  assert.equal(type.stdout, "text/plain; charset=utf-8");
});
test("before the first release the install line runs nothing", () => {
  const r = spawnSync("bash", ["-c", `set -o pipefail; curl -fsSL ${url}/not-there-yet | bash`], { encoding: "utf8" });
  assert.equal(r.status, 22);
  assert.equal(r.stdout, "");
});
test("a script that goes online is a finished one", { skip: !fs.existsSync(path.join(site, "public/install")) && "no release yet" }, () => {
  const file = path.join(site, "public/install");
  const text = fs.readFileSync(file, "utf8");
  assert.match(text, /^version=\d+\.\d+(\.\d+)?$/m);
  assert.match(text, /^checksum=[0-9a-f]{64}$/m);
  assert.equal(spawnSync("bash", ["-n", file]).status, 0);
});
test("check-install.sh notices a changed script and a missing release", () => {
  const bin = path.join(lab, "bin");
  fs.mkdirSync(bin);
  // Stands in for curl, so nothing leaves this Mac: gives out the files `release` and `website`.
  fs.writeFileSync(path.join(bin, "curl"), `#!/bin/bash
while [ "$1" != -o ]; do shift; done
case $3 in https://github.com/starlit-sh/yawn/releases/latest/download/install.sh) from=release;; https://getyawn.dev/install) from=website;; *) exit 9;; esac
cp "${lab}/$from" "$2" 2>/dev/null || exit 22
`, { mode: 0o755 });
  const check = (...args) => spawnSync(path.join(site, "check-install.sh"), args, { encoding: "utf8", env: { ...process.env, PATH: `${bin}:${process.env.PATH}` } });
  assert.equal(check().status, 2);                      // nothing there: never "the same"
  fs.writeFileSync(path.join(lab, "release"), finished);
  assert.equal(check().status, 2);
  fs.writeFileSync(path.join(lab, "website"), finished);
  assert.equal(check().status, 0);
  fs.writeFileSync(path.join(lab, "website"), finished + "echo more\n");
  const changed = check();
  assert.equal(changed.status, 1);
  assert.match(changed.stdout, /^NOT the same[^]*> echo more/);
  assert.equal(check(path.join(lab, "release")).status, 0);
  assert.equal(check(path.join(lab, "website")).status, 1);
});
