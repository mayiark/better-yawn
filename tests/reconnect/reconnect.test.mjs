// node --test reconnect.test.mjs   (pretend sleep: the programs are frozen for a few seconds, no power settings are touched)
import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import http from "node:http";
import net from "node:net";
import os from "node:os";
import path from "node:path";
import { spawn } from "node:child_process";
import { firstAnswers, readConnections, summarise, whose } from "./sums.mjs";

const c = (id, received, part = "claude engine", open = true) => ({ id, received, part, open });
const looks = (...lists) => lists.map((connections, i) => ({ at: 1000 + i * 1000, connections }));

test("knows whose program it is, treating both agents alike", () => {
  assert.equal(whose("/Users/x/Library/Application Support/Claude/claude-code/1/claude.app/Contents/MacOS/claude"), "claude engine");
  assert.equal(whose("/Users/x/.local/share/claude/versions/2.1.300"), "claude engine");
  assert.equal(whose("/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex"), "codex engine");
  assert.equal(whose("/Applications/Claude.app/Contents/Frameworks/Claude Helper.app/Contents/MacOS/Claude Helper"), "claude app");
  assert.equal(whose("/Applications/ChatGPT.app/Contents/MacOS/ChatGPT"), "codex app");
  assert.equal(whose("/Applications/Safari.app/Contents/MacOS/Safari"), null);
});
test("reads nettop, including names with spaces, and skips connections inside the Mac", () => {
  const text = `,state,bytes_in,
Claude Helper.20,,500,
tcp4 192.0.2.5:5001<->198.51.100.7:443,Established,500,
udp6 2001:db8::5.5002<->2001:db8::7.443,,700,
udp4 *:5353<->*:*,,0,
codex.12,,110,
tcp6 2001:db8::5.5003<->2001:db8::7.443,CloseWait,100,
tcp4 127.0.0.1:5000<->127.0.0.1:6000,Established,10,
`;
  assert.deepEqual(readConnections(text).map((x) => [x.pid, x.open, x.received]), [[20, true, 500], [20, true, 700], [12, false, 100]]);
  assert.equal(readConnections(text, true).length, 4);
});
test("an old connection that only looks alive doesn't count", () => {
  assert.deepEqual(firstAnswers([c("a", 50)], looks([c("a", 50)], [c("a", 50)], [c("a", 50)]), 1000), {});
});
test("data that came before the sleep doesn't count", () => {
  assert.deepEqual(firstAnswers([c("a", 50)], looks([c("a", 90)], [c("a", 90)]), 1000), {});
});
test("an old connection that speaks again, and a new one, both count", () => {
  assert.deepEqual(firstAnswers([c("a", 50)], looks([c("a", 50)], [c("a", 51)], [c("a", 51)]), 1000), { "claude engine": { after: 1, connection: "old" } });
  const fresh = looks([c("a", 50)], [c("b", 0)], [c("b", 9)], [c("b", 9)]);
  assert.deepEqual(firstAnswers([c("a", 50)], fresh, 1000), { "claude engine": { after: 2, connection: "new" } });
});
test("a server's goodbye isn't a reconnect", () => {
  assert.deepEqual(firstAnswers([c("a", 50)], looks([c("a", 50)], [c("a", 81)], [c("a", 81, "claude engine", false)]), 1000), {});
});
test("verdicts, the same for both agents", () => {
  const wake = (after, awake = 60) => ({ awake, network: 1, found: after === null ? {} : { "claude engine": { after }, "codex engine": { after } } });
  const verdicts = (times) => { const r = summarise(times.map((t) => wake(t)), 60); assert.deepEqual(r.claude, r.codex); return r.claude.verdict; };
  assert.equal(verdicts([1, 2, 3, 2, 1]), "FAST");
  assert.equal(verdicts([1, 2, 9, 2, 1]), "SLOW");
  assert.equal(verdicts([1, 2, null, 2, 1]), "UNRELIABLE");
  assert.equal(verdicts([null, null, null, null, null]), "NOT SEEN");
  assert.equal(verdicts([1, 1]), "NOT ENOUGH");
  assert.equal(summarise([wake(1), wake(null, 12)], 60).short, 1);
});

test("whole run with a pretend sleep and two pretend agents", { timeout: 40_000 }, async () => {
  const wait = (ms) => new Promise((done) => setTimeout(done, ms));
  const dir = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), "yawn-")));
  const children = [], sockets = [];
  // A pretend server that says something five times a second, and a pretend "is there internet" page.
  const server = net.createServer((s) => { sockets.push(s); s.on("error", () => {}); const t = setInterval(() => s.write("hello"), 200); s.on("close", () => clearInterval(t)); }).listen(0, "127.0.0.1");
  const page = http.createServer((_, answer) => answer.end("Success")).listen(0, "127.0.0.1");
  try {
    await wait(100);
    // The agents are Node under another name. When dropped, each connects again after a second and a half.
    fs.writeFileSync(path.join(dir, "agent.cjs"), `const go = () => require("net").connect(${server.address().port}, "127.0.0.1").on("error", () => {}).on("data", () => {}).on("close", () => setTimeout(go, 1500)); go();`);
    const start = async (name) => {
      fs.symlinkSync(process.execPath, path.join(dir, name));
      children.push(spawn(path.join(dir, name), [path.join(dir, "agent.cjs")], { stdio: "ignore" }));
      while (sockets.length < children.length) await wait(50);
    };
    await start("claude");
    await start("codex");
    const log = path.join(dir, "run.log");
    const tool = spawn(process.execPath, [path.join(import.meta.dirname, "reconnect.mjs"), "--wakes", "1", "--watch", "5", "--log", log,
      "--pretend", dir, "--page", `http://127.0.0.1:${page.address().port}/`]);
    children.push(tool);
    let text = "";
    tool.stdout.on("data", (d) => (text += d));
    tool.stderr.on("data", (d) => (text += d));
    const ended = new Promise((done) => tool.on("exit", done));
    while (!text.includes("Close the lid")) { assert.equal(tool.exitCode, null, text); await wait(50); }
    await wait(1500);
    for (const child of children) child.kill("SIGSTOP");
    sockets[0].destroy();              // Claude's connection dies during the "sleep", Codex's survives
    await wait(4500);
    for (const child of children) child.kill("SIGCONT");
    await ended;
    const saved = fs.readFileSync(log, "utf8");
    const claude = saved.match(/Claude Code: ([\d.]+) s \(new connection\)/), codex = saved.match(/Codex: ([\d.]+) s \(old connection\)/);
    assert.ok(claude && codex, saved);
    assert.ok(claude[1] >= 1.2 && claude[1] <= 3, `Claude took ${claude[1]}`);
    assert.ok(codex[1] <= 1, `Codex took ${codex[1]}`);
    assert.match(saved, /network 0\.\d s/);
    assert.doesNotMatch(saved, /127\.0\.0\.1|\d+\.\d+\.\d+\.\d+/, "an address was saved");
  } finally {
    for (const child of children) child.kill("SIGKILL");
    for (const s of sockets) s.destroy();
    server.close();
    page.close();
    fs.rmSync(dir, { recursive: true, force: true });
  }
});
