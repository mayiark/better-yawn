// Pure sums for the reconnect test, so they can be tested without a sleeping Mac.
export const GOAL = 4;      // seconds from wake to usable; the user's 5 to 6 s also has to cover the tap reaching the Mac
export const MIN_WAKES = 5; // before a verdict
export const AGENTS = { claude: "Claude Code", codex: "Codex" };

// Which agent does a program belong to, going by its path only?
// "engine" is the program that runs the work and, in both agents, holds the phone's connection. "app" is the window around it.
export function whose(path) {
  const name = path.split("/").at(-1);
  if (name === "claude" || path.includes("/claude/versions/")) return "claude engine";
  if (name === "codex") return "codex engine";
  if (path.includes("/Claude.app/")) return "claude app";
  if (path.includes("/ChatGPT.app/") || path.includes("/Codex.app/")) return "codex app";
  return null;
}

// Text of `nettop -x -n -L 1 -J state,bytes_in` -> [{ id, pid, open, received }]. A program's line comes before its
// connections' lines. `id` holds the addresses, so it must never be saved.
export function readConnections(text, keepLocal = false) {
  const list = [];
  let pid = null;
  for (const line of text.split("\n").slice(1)) {
    const [name, state, received] = line.split(",");
    const link = name.match(/^(tcp|udp|quic)\S* (.+)<->(.+)$/);
    if (!link) { pid = Number(name.match(/\.(\d+)$/)?.[1]); continue; }
    const [, kind, , far] = link;
    if (!pid || far.startsWith("*") || (!keepLocal && /^(127\.|::1\b|localhost|fe80:)/.test(far))) continue;
    list.push({ id: `${pid} ${name}`, pid, open: kind !== "tcp" || state === "Established", received: Number(received) });
  }
  return list;
}

// When did each part first hear from its server after the wake?
// before: the last look before sleep. looks: [{ at, connections }], the first one taken right at the wake.
// "Established" alone means nothing: after a sleep, macOS still calls dead connections established. Only new data counts,
// and only if the connection is still open at the next look, because a server's goodbye is data too.
export function firstAnswers(before, looks, wokeAt) {
  const old = new Set(before.map((c) => c.id));
  const atWake = new Map(looks[0].connections.map((c) => [c.id, c.received]));
  const found = {};
  for (let i = 0; i < looks.length - 1; i++) {
    const next = new Set(looks[i + 1].connections.filter((c) => c.open).map((c) => c.id));
    for (const c of looks[i].connections) {
      if (!c.part || found[c.part] || !c.open || !next.has(c.id)) continue;
      const had = old.has(c.id) ? atWake.get(c.id) ?? 0 : 0;
      if (c.received > had) found[c.part] = { after: (looks[i].at - wokeAt) / 1000, connection: old.has(c.id) ? "old" : "new" };
    }
  }
  return found;
}

const median = (list) => {
  const s = [...list].sort((a, b) => a - b);
  return (s[(s.length - 1) >> 1] + s[s.length >> 1]) / 2;
};
// wakes: [{ awake: seconds watched, network: seconds or null, found }]
export function summarise(wakes, watch) {
  const full = wakes.filter((w) => w.awake >= watch * 0.95); // the Mac fell asleep again too soon in the others
  const judge = (times) => {
    const seen = times.filter((t) => t !== null);
    return {
      count: times.length, missed: times.length - seen.length,
      usual: seen.length ? median(seen) : null, worst: seen.length ? Math.max(...seen) : null,
      verdict: times.length < MIN_WAKES ? "NOT ENOUGH" : !seen.length ? "NOT SEEN" : seen.length < times.length ? "UNRELIABLE" : Math.max(...seen) <= GOAL ? "FAST" : "SLOW",
    };
  };
  const result = { short: wakes.length - full.length, network: judge(full.map((w) => w.network)) };
  for (const agent of Object.keys(AGENTS)) result[agent] = judge(full.map((w) => w.found[`${agent} engine`]?.after ?? null));
  return result;
}
