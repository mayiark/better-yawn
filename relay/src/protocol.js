// Message rules shared by the relay and the tests. See docs/relay-protocol.md.
// Anything else is refused.
export const TYPES = ["wake"];
// Every place Cloudflare lets us ask for.
export const REGIONS = ["wnam", "enam", "sam", "weur", "eeur", "apac", "apac-ne", "apac-se", "oc", "afr", "me"];
export const WINDOW = 60;
// How long the iPhone waits for the Mac's answer.
export const REPLY_WAIT = 20_000;
const HEX64 = /^[0-9a-f]{64}$/;
const HEX32 = /^[0-9a-f]{32}$/;
export const LANE = /^[a-z0-9-]{1,32}$/;

export async function sha256hex(text) {
  const hash = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(text));
  return [...new Uint8Array(hash)].map((b) => b.toString(16).padStart(2, "0")).join("");
}

export const proof = async (key, text) => sha256hex(key + (await sha256hex(key + text)));
export const requestText = (m) => `yawn1\n${m.type}\n${m.ts}\n${m.nonce}\n${m.lane}`;
export const replyText = (nonce, body) => `yawn1-reply\n${nonce}\n${body}`;

export function sameText(a, b) {
  if (typeof a !== "string" || typeof b !== "string" || a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return diff === 0;
}

// "Bearer <pass>" -> the private name of that Mac's object, or null. The pass itself is never stored.
export async function macId(authorization) {
  const pass = /^Bearer (\S+)$/.exec(authorization || "")?.[1];
  return pass && HEX64.test(pass) ? sha256hex("yawn-id\n" + pass) : null;
}

// Returns a clean copy holding only the known fields, or null.
export function parseRequest(text) {
  if (typeof text !== "string" || text.length > 1024) return null;
  let m;
  try { m = JSON.parse(text); } catch { return null; }
  if (!m || typeof m !== "object" || m.v !== 1) return null;
  if (!TYPES.includes(m.type) || !Number.isSafeInteger(m.ts)) return null;
  for (const [value, rule] of [[m.nonce, HEX32], [m.proof, HEX64], [m.lane, LANE]]) {
    if (typeof value !== "string" || !rule.test(value)) return null;
  }
  return { type: m.type, ts: m.ts, nonce: m.nonce, lane: m.lane, proof: m.proof };
}

// One home or phone gets a whole IPv6 /64, so the limit counts that, not each address in it.
export function limitKey(ip) {
  if (!ip || !ip.includes(":")) return ip || "local";
  const [head, tail] = ip.toLowerCase().split("::");
  const left = head ? head.split(":") : [];
  const right = tail ? tail.split(":") : [];
  const all = tail === undefined ? left : [...left, ...Array(Math.max(0, 8 - left.length - right.length)).fill("0"), ...right];
  return all.slice(0, 4).map((x) => parseInt(x || "0", 16).toString(16)).join(":");
}

// Many providers give one customer up to 65,536 such /64, a whole /48. So those together have a limit too, a higher one.
// Null for IPv4.
export const networkKey = (ip) => ip?.includes(":") ? limitKey(ip).split(":").slice(0, 3).join(":") : null;

// The Mac's own check. `state` is { newest, seen: Map of nonce -> ts } and must survive a restart.
// `forwarded` comes from the relay, so it may be a lie: `newest` stops old messages being used again.
export async function macAccepts(m, key, state, now, forwarded) {
  if (!m || !TYPES.includes(m.type)) return false;
  if (!sameText(m.proof, await proof(key, requestText(m)))) return false;
  const near = (ms) => Number.isFinite(ms) && Math.abs(ms / 1000 - m.ts) <= WINDOW;
  if (!near(now) && !near(forwarded)) return false;
  if (m.ts <= state.newest - WINDOW || state.seen.has(m.nonce)) return false;
  state.newest = Math.max(state.newest, m.ts);
  state.seen.set(m.nonce, m.ts);
  for (const [nonce, ts] of state.seen) if (ts <= state.newest - WINDOW) state.seen.delete(nonce);
  return true;
}
