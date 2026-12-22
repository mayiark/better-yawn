// Pure sums for the battery test, so they can be tested with pretend nights.
export const NIGHT = 8;      // hours; every night is scaled to this length
export const MIN_HOURS = 4;  // shorter nights don't count
export const MIN_NIGHTS = 5; // of each kind, before any verdict
export const MATTERS = 2;    // percentage points a night worth knowing about
const GAP = 8000;            // looks are 5 s apart, so a longer gap means the Mac was asleep
const VOLTS = 11.58;         // resting voltage of a MacBook battery, to turn its size into watt-hours

// Text of `ioreg -rn AppleSmartBattery` -> { charger, mah, full, mv, percent }
export function readBattery(text) {
  const top = (name) => text.match(new RegExp(`^\\s*"${name}" = (\\w+)`, "m"))?.[1];
  const inner = (name) => text.match(new RegExp(`"${name}"=(\\d+)`))?.[1];
  const mah = Number(top("AppleRawCurrentCapacity") ?? inner("RemainingCapacity"));
  const full = Number(top("AppleRawMaxCapacity") ?? inner("FullChargeCapacity"));
  const mv = Number(top("Voltage"));
  if (!(mah >= 0 && full > 500 && mv > 1000)) return null;
  return { charger: top("ExternalConnected") === "Yes", mah, full, mv, percent: (100 * mah) / full };
}

// looks: [{ at, lid: closed?, charger, mah, full, mv }], 5 s apart while awake. events: from readSleepLog.
export function measureNight(looks, events = []) {
  let wh = 0, ms = 0, skipped = 0, awake = 0, first = null, last = null;
  for (let i = 1; i < looks.length; i++) {
    const a = looks[i - 1], b = looks[i], length = b.at - a.at, slept = length > GAP;
    if (!slept && !a.lid && !b.lid) continue; // lid open and awake: somebody is using the Mac
    first ??= a;
    last = b;
    if (!slept) awake += length;
    // Plugged in at either end, plugged in for a while in between, or the level went up: leave this stretch out.
    const charged = a.charger || b.charger || b.mah - a.mah > a.full * 0.01 ||
      events.some((e) => e.charger && e.at >= a.at && e.at <= b.at);
    if (charged) { skipped += length; continue; }
    // Energy, not percent: a percent holds less energy in a low battery than in a full one.
    wh += (((a.mah - b.mah) / 1000) * (a.mv + b.mv)) / 2 / 1000;
    ms += length;
  }
  const wakes = { schedule: 0, network: 0, charger: 0, person: 0, other: 0 };
  if (!first) return { hours: 0, chargerHours: 0, why: "the lid was never closed", wakes };
  for (const e of events) if (e.what === "wake" && e.at > first.at && e.at < last.at - 15_000) wakes[e.kind]++;
  const hours = ms / 3.6e6;
  const used = hours ? ((wh / ((first.full / 1000) * VOLTS)) * 100 * NIGHT) / hours : 0;
  const why = hours < MIN_HOURS ? `only ${hours.toFixed(1)} h on battery, it needs ${MIN_HOURS}`
    : (100 * last.mah) / last.full < 10 ? "the battery got too low, where macOS behaves differently"
    : null;
  return { used, hours, chargerHours: skipped / 3.6e6, awakeMinutes: awake / 60000, from: (100 * first.mah) / first.full, to: (100 * last.mah) / last.full, wakes, why };
}

const mean = (list) => list.reduce((a, b) => a + b, 0) / list.length;
const variance = (list) => list.reduce((sum, x) => sum + (x - mean(list)) ** 2, 0) / (list.length - 1);
// 95% point of Student's t. Rounds the degrees of freedom down, which is the careful direction.
const T = [12.71, 4.303, 3.182, 2.776, 2.571, 2.447, 2.365, 2.306, 2.262, 2.228, 2.201, 2.179, 2.16, 2.145, 2.131, 2.12, 2.11, 2.101, 2.093, 2.086];
const t95 = (df) => (df >= 60 ? 2.0 : df >= 20 ? 2.09 : T[Math.max(1, Math.floor(df)) - 1]);

// nights: rows of { kind: "yawn" | "without", used, hours, from, awakeMinutes, wakes, why }
export function compare(nights) {
  const good = nights.filter((n) => !n.why);
  const groups = Object.fromEntries(["yawn", "without"].map((kind) => {
    const list = good.filter((n) => n.kind === kind);
    if (!list.length) return [kind, { count: 0 }];
    const hours = list.reduce((sum, n) => sum + n.hours + n.chargerHours, 0);
    const perHour = (...kinds) => list.reduce((sum, n) => sum + kinds.reduce((s, k) => s + n.wakes[k], 0), 0) / hours;
    return [kind, { count: list.length, used: mean(list.map((n) => n.used)), from: mean(list.map((n) => n.from)),
      awake: mean(list.map((n) => n.awakeMinutes)), network: perHour("network"), others: perHour("schedule", "charger", "person", "other") }];
  }));
  const { yawn, without } = groups;
  const warnings = [];
  if (yawn.count && without.count) {
    if (Math.abs(yawn.from - without.from) > 25) warnings.push("The two kinds of night started at very different battery levels. Start them closer together.");
    const [low, high] = [yawn.others, without.others].sort((a, b) => a - b);
    if (high - low > 1 && high > low * 1.5) warnings.push("One kind of night had many more wakes that Yawn can't have caused (schedule, charger or a person). That alone could explain a difference.");
  }
  if (yawn.count < MIN_NIGHTS || without.count < MIN_NIGHTS) return { groups, warnings, verdict: "NOT ENOUGH" };
  const [a, b] = [yawn, without].map((g, i) => variance(good.filter((n) => n.kind === (i ? "without" : "yawn")).map((n) => n.used)) / g.count);
  const error = Math.sqrt(a + b);
  const df = a + b ? (a + b) ** 2 / (a ** 2 / (yawn.count - 1) + b ** 2 / (without.count - 1)) : Infinity;
  const extra = yawn.used - without.used;
  const low = extra - t95(df) * error, high = extra + t95(df) * error;
  return { groups, warnings, extra, low, high,
    // Nights of each kind for a good (80%) chance of noticing a difference of MATTERS points.
    needed: Math.max(MIN_NIGHTS, Math.ceil((2 * 2.8 ** 2 * ((a * yawn.count + b * without.count) / 2)) / MATTERS ** 2) + 1),
    verdict: low > 0 ? "USES MORE" : high < 0 ? "USES LESS" : "NO CLEAR DIFFERENCE" };
}
