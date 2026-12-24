// Stands in for the Mac, which checks every message itself. Yawn's own check is in Sources/YawnLink.
import { proof, requestText, TYPES, WINDOW } from "../src/protocol.js";

function sameText(a, b) {
  if (typeof a !== "string" || typeof b !== "string" || a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return diff === 0;
}

// `state` is { newest, seen: Map of nonce -> ts } and must survive a restart.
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
