// node --test website/test/    (Cloudflare's own server for such files, on this Mac only, with a copy of the website)
import test, { after, before } from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { spawn, spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import { brotliDecompressSync } from "node:zlib";

const site = fileURLToPath(new URL("..", import.meta.url));
const wrangler = path.join(site, "../relay/node_modules/.bin/wrangler");
const finished = fs.readFileSync(path.join(site, "../scripts/install.sh"), "utf8").replace("@VERSION@", "9.9.9").replace("@SHA256@", "a".repeat(64));
let lab, server, url;
if (!fs.existsSync(wrangler)) {
  console.error("These tests need Cloudflare's server. Run `npm ci` in relay/ first.");
  process.exit(1);
}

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
  for (const [at, status] of [["/", 200], ["/nope", 404], ["/_headers", 404], ["/install", 200], ["/round.woff2", 200], ["/icon.png", 200], ["/OFL.txt", 200]]) {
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
test("the font has every letter the page shows in it", async () => {
  const html = await (await fetch(url + "/")).text();
  const font = await fetch(url + "/round.woff2");
  assert.equal(font.headers.get("content-type"), "font/woff2");
  assert.match(font.headers.get("content-security-policy"), /; font-src 'self';/);
  const has = lettersIn(Buffer.from(await font.arrayBuffer()));
  const shown = html.replace(/^[^]*<body>/, "").replace(/<(script|code)\b[^]*?<\/\1>/g, "").replace(/<[^>]*>/g, "").replaceAll("&nbsp;", "\u00a0");
  const later = [...html.matchAll(/textContent = "(.*?)"/g)].map((found) => found[1]).join("");
  assert.match(shown, /Vibe code/);
  assert.match(shown, /Your iPhone needs the same Apple\sAccount\. Waking by opening Claude or ChatGPT needs macOS\s27 and iOS\s27\./);   // or somebody installs it for nothing
  assert.match(later, /Copied/);
  assert.doesNotMatch(shown, /&\w+;/);                   // another one like &nbsp; would have to be read here too
  // The 5 in "macOS 15" comes from the visitor's own font. Apple's devices never use this one, and phones hide that text.
  const missing = [...new Set(shown + later)].filter((letter) => !"\n5".includes(letter) && !has.has(letter));
  assert.deepEqual(missing, [], "add these to website/make-font.sh and run it");
});
// Safari enlarges letters sized by the window twice. Chrome gives both the same number.
test("an enlarged page stays inside the window, in Safari too", async () => {
  const html = await (await fetch(url + "/")).text();
  const code = /function findZoom\(\) \{[^]*?\n\}/.exec(html)[0];
  for (const [width, fontSize, zoom] of [["1440px", "1440px", 1], ["1152px", "1440px", 1.25], ["822.857px", "1440px", 1.75], ["720px", "1440px", 2]]) {
    let set;
    const body = { appendChild: (e) => e, style: { setProperty: (name, value) => { set = [name, value]; } } };
    Function("document", "getComputedStyle", `${code}; findZoom()`)({ body, createElement: () => ({ style: {}, remove() {} }) }, () => ({ width, fontSize }));
    assert.deepEqual(set, ["--zoom", zoom]);
  }
  for (const [size] of html.matchAll(/font(?:-size)?: [^;}]*(?:v[wh]\b|--u\)|--word\))[^;}]*/g)) {
    if (size !== "font-size: 100vw") assert.match(size, /--zoom/, size);
  }
});
test("the install line keeps away from its button", async () => {
  const html = await (await fetch(url + "/")).text();
  assert.match(html, /\ncode \{\n  flex: 1;\n  padding-right: \.9em;/);
  assert.match(html, /\n\.install \{[^}]*\n  min-width: min-content;/);   // a wide window less than 450 px high: "Copy" stuck out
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

// The letters in a .woff2 file: its list of tables, then the table "cmap" in the unpacked rest.
function lettersIn(file) {
  let at = 48, start = 0, cmap;
  const number = () => { let n = 0, byte; do { byte = file[at++]; n = n * 128 + (byte & 127); } while (byte & 128); return n; };
  for (let left = file.readUInt16BE(12); left; left--) {
    const flags = file[at++], name = flags & 63, version = flags >> 6;
    if (name === 63) at += 4;
    let size = number();
    if (name === 10 || name === 11 ? version === 0 : version !== 0) size = number();  // glyf and loca are the other way round
    if (name === 0) cmap = start;
    start += size;
  }
  const table = brotliDecompressSync(file.subarray(at, at + file.readUInt32BE(20))).subarray(cmap);
  const letters = new Set();
  for (let i = 0; i < table.readUInt16BE(2); i++) {
    const part = table.subarray(table.readUInt32BE(8 + 8 * i));
    if (part.readUInt16BE(0) !== 4) continue;            // the kind for letters up to U+FFFF
    const parts = part.readUInt16BE(6) / 2;
    for (let p = 0; p < parts; p++) {
      const end = part.readUInt16BE(14 + 2 * p), first = part.readUInt16BE(16 + 2 * parts + 2 * p);
      for (let code = first; code <= end && code < 0xffff; code++) letters.add(String.fromCharCode(code));
    }
  }
  return letters;
}

test("www.getyawn.dev leads to the same page on getyawn.dev", async () => {
  const { default: www } = await import("../www/redirect.js");
  for (const [from, to] of [["https://www.getyawn.dev/", "https://getyawn.dev/"], ["http://www.getyawn.dev/install?a=b", "https://getyawn.dev/install?a=b"]]) {
    const answer = www.fetch(new Request(from));
    assert.equal(answer.status, 301);
    assert.equal(answer.headers.get("location"), to);
  }
});
