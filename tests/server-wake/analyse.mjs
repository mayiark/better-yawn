// Pure sums for the report, so they can be tested without a sleeping Mac.
export const GOAL = 3; // seconds from "server sends" to "the Mac has answered"; leaves about 2 for the phone and the agent

export const median = (list) => {
  const s = [...list].sort((a, b) => a - b);
  return s.length ? (s[(s.length - 1) >> 1] + s[s.length >> 1]) / 2 : null;
};

// rounds: from the server, in its clock. sleeps: [[from, to]] in the Mac's clock. offset: server clock minus Mac clock, ms.
export function analyse(rounds, sleeps, offset = 0) {
  const caused = new Set();
  const rows = rounds.filter((r) => r.forwarded).map((r) => {
    const at = r.forwarded - offset;
    const sleep = sleeps.find(([from, to]) => from <= at && at <= to);
    const answered = r.replied ? (r.replied - r.forwarded) / 1000 : null;
    if (sleep && answered !== null && (sleep[1] - at) / 1000 <= 10) caused.add(sleep);
    return { id: r.id, lane: r.lane, forwarded: r.forwarded, asleepFor: sleep ? (at - sleep[0]) / 1000 : null, answered, notConnected: !!r.notConnected };
  });
  const lanes = {};
  for (const row of rows.filter((x) => x.asleepFor !== null)) {
    const lane = (lanes[row.lane] ||= { sent: 0, fast: 0, slow: 0, missed: 0, times: [] });
    lane.sent++;
    if (row.answered === null) lane.missed++;
    else {
      lane.times.push(row.answered);
      if (row.answered <= GOAL) lane.fast++; else lane.slow++;
    }
  }
  for (const lane of Object.values(lanes)) {
    lane.median = median(lane.times);
    lane.worst = lane.times.length ? Math.max(...lane.times) : null;
    lane.verdict = lane.sent < 5 ? "NOT ENOUGH" : lane.fast === lane.sent ? "PASS" : lane.missed === lane.sent ? "FAIL" : lane.missed ? "UNRELIABLE" : "SLOW";
  }
  const asleep = sleeps.reduce((sum, [from, to]) => sum + (to - from) / 1000, 0);
  // The last wake is the lid being opened.
  const own = sleeps.slice(0, -1).filter((s) => !caused.has(s)).length;
  return { rows, lanes, asleep, own, luck: asleep ? Math.min(100, (100 * own * GOAL) / asleep) : 0 };
}

// Test wakes at uneven gaps, so they can't line up with wakes the Mac does by itself.
export function plan({ start, count, minGap, maxGap, lanes, random = Math.random }) {
  let at = Math.round(start); // the relay refuses times that are not whole
  return Array.from({ length: count }, (_, i) => {
    at += Math.round((minGap + random() * (maxGap - minGap)) * 1000);
    return { id: `r${i + 1}`, lane: lanes[i % lanes.length], at };
  });
}
