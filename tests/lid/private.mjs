// Takes names, addresses and home folders out of anything that goes into a log.
import os from "node:os";
import { execFileSync } from "node:child_process";

export function words() {
  const { username, homedir } = os.userInfo();
  const host = os.hostname();
  let fullName = "";
  try { fullName = execFileSync("/usr/bin/id", ["-F"], { timeout: 5000 }).toString().trim(); } catch {}
  return [homedir, fullName, ...fullName.split(" "), host, host.split(".")[0], username];
}

export function cleaner(extra, secret = words()) {
  // Longest first, so a full name goes before its parts. Very short ones would hit ordinary words.
  const list = [...secret].filter((w) => w && w.length > 2).sort((a, b) => b.length - a.length)
    .map((w) => new RegExp(`(?<![A-Za-z0-9])${w.replace(/[^\w]/g, "\\$&")}(?![A-Za-z0-9])`, "gi"));
  const patterns = [
    /\/Users\/[^/\s"]+/g,
    /[\w.+-]+@[\w-]+(\.[\w-]+)+/g,
    /\b([0-9a-f]{2}:){5}[0-9a-f]{2}\b/gi,
    /\b\d{1,3}(\.\d{1,3}){3}\b/g,
    /[0-9a-f:]*::[0-9a-f:]*|\b[0-9a-f]{1,4}(:[0-9a-f]{1,4}){4,7}\b/gi,
  ];
  return (text) => [...patterns, ...list].reduce((t, w) => t.replace(w, "[private]"), extra ? text.replaceAll(extra, "[private]") : text);
}
