// Small jobs like the ones agents do. Each has a time limit and cleans up after itself.
// Only "worked", "failed" or "too slow" is kept, never what a job printed.
import fs from "node:fs";
import http from "node:http";
import path from "node:path";
import zlib from "node:zlib";
import { spawn } from "node:child_process";

const running = new Set();
const stop = (child) => { try { process.kill(-child.pid, "SIGKILL"); } catch {} };
export const stopAll = () => running.forEach(stop);

/// Runs a program in its own group, so that everything it started can be stopped too.
export function run(command, args, { seconds = 20, env = {}, cwd } = {}) {
  return new Promise((done) => {
    const child = spawn(command, args, { cwd, detached: true, stdio: ["ignore", "pipe", "ignore"], env: { ...process.env, ...env } });
    let text = "", slow = false, finished = false;
    running.add(child);
    const finish = (ok, why) => {
      if (finished) return;
      finished = true;
      clearTimeout(timer);
      stop(child);
      running.delete(child);
      done({ ok, why, text });
    };
    const timer = setTimeout(() => { slow = true; stop(child); setTimeout(() => finish(false, "too slow"), 1000); }, seconds * 1000);
    child.stdout.on("data", (d) => { if (text.length < 5e6) text += d; });
    child.on("error", () => finish(false, "could not start"));
    child.on("exit", (code) => { if (!slow) setTimeout(() => finish(code === 0, code === 0 ? "" : "failed"), 100); else finish(false, "too slow"); });
  });
}
const limit = (work, seconds) => {
  let timer;
  return Promise.race([work, new Promise((_, no) => { timer = setTimeout(() => no(new Error("too slow")), seconds * 1000); })]).finally(() => clearTimeout(timer));
};

/// True if the picture really shows something: an empty page is one repeated colour.
export function hasPicture(file) {
  const png = fs.readFileSync(file);
  const parts = [];
  for (let at = 8; at + 8 < png.length;) {
    const size = png.readUInt32BE(at);
    if (png.toString("latin1", at + 4, at + 8) === "IDAT") parts.push(png.subarray(at + 8, at + 8 + size));
    at += size + 12;
  }
  return new Set(zlib.inflateSync(Buffer.concat(parts))).size > 10;
}

const CHROME = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome";

/// Every job returns { ok, why }. `tmp` is a new folder that run.mjs deletes at the end.
export function makeJobs({ tmp, recorder, ssh, keychain }) {
  let turn = 0;
  const jobs = {
    build: async () => {
      const source = path.join(tmp, "small.swift"), program = path.join(tmp, "small"), number = ++turn + 40;
      fs.writeFileSync(source, `import Foundation\nlet n = (1...${number}).map { _ in 1 }.reduce(0, +)\nprint("built \\(n)")\n`);
      const built = await run("/usr/bin/xcrun", ["swiftc", source, "-o", program], { seconds: 60 });
      if (!built.ok) return built;
      const ran = await run(program, [], { seconds: 10 });
      return ran.ok && ran.text.trim() !== `built ${number}` ? { ok: false, why: "wrong answer" } : ran;
    },
    localhost: async () => {
      const server = http.createServer((_, answer) => answer.end("hello"));
      try {
        await new Promise((ready, no) => server.once("error", no).listen(0, "127.0.0.1", ready));
        const page = await fetch(`http://127.0.0.1:${server.address().port}/`, { signal: AbortSignal.timeout(10_000) });
        return (await page.text()) === "hello" ? { ok: true, why: "" } : { ok: false, why: "wrong answer" };
      } finally { server.closeAllConnections(); server.close(); }
    },
    folder: async () => {
      const here = import.meta.dirname;
      const names = await limit(fs.promises.readdir(path.join(here, "..")), 10);
      const text = await limit(fs.promises.readFile(path.join(here, "jobs.mjs"), "utf8"), 10);
      return names.includes("lid") && text.length > 0 ? { ok: true, why: "" } : { ok: false, why: "failed" };
    },
    // A mock keychain and a throwaway profile, so Chrome never asks for anything or touches the real one.
    screenshot: async () => {
      if (!fs.existsSync(CHROME)) return { ok: false, why: "Chrome is not installed" };
      const picture = path.join(tmp, "page.png");
      fs.rmSync(picture, { force: true });
      const page = "data:text/html,<body style='background:linear-gradient(red,blue)'><h1>Yawn</h1>";
      const shot = await run(CHROME, ["--headless=new", `--user-data-dir=${path.join(tmp, "chrome")}`, "--use-mock-keychain", "--no-first-run",
        "--no-default-browser-check", "--disable-background-networking", "--disable-component-update", "--disable-sync", "--disable-breakpad",
        "--window-size=400,300", `--screenshot=${picture}`, page], { seconds: 30 });
      if (!shot.ok) return shot;
      return fs.existsSync(picture) && hasPicture(picture) ? { ok: true, why: "" } : { ok: false, why: "empty picture" };
    },
    simulators: async () => {
      const list = await run("/usr/bin/xcrun", ["simctl", "list", "devices", "-j"], { seconds: 30 });
      return list.ok && !list.text.includes('"devices"') ? { ok: false, why: "wrong answer" } : list;
    },
  };
  // Only lists what is there. Never asks for a password and never trusts a new host.
  if (ssh) jobs["git over ssh"] = () => run("/usr/bin/git", ["ls-remote", "--heads", "--", ssh], { seconds: 25, cwd: tmp, env: {
    GIT_TERMINAL_PROMPT: "0", SSH_ASKPASS_REQUIRE: "never",
    GIT_SSH_COMMAND: "ssh -o BatchMode=yes -o ConnectTimeout=15 -o StrictHostKeyChecking=yes -o UpdateHostKeys=no -o ControlMaster=no -o ControlPath=none",
  } });
  if (keychain) jobs.keychain = () => run(recorder, ["keychain-read"], { seconds: 10 });

  return Object.entries(jobs).map(([name, work]) => ({ name, run: async () => {
    const began = Date.now();
    const { ok, why } = await work().catch((e) => ({ ok: false, why: /too slow|timeout/i.test(e.message) ? "too slow" : "failed" }));
    return { name, ok, why, ms: Date.now() - began };
  } }));
}
