// Reads the text of `pmset -g log`. Nothing here runs a command.

// Who woke the Mac? "network" can be Yawn's phone wake or any other Wi-Fi traffic: macOS doesn't say which.
// macOS names the part of the Mac that woke it, then "/" and what for: "nub-spmi0.0x02 rtc/UserActivity Assertion Using AC (Charge:50%)".
// The clock says "UserActivity" too, and "Using AC" is only where the power comes from.
export function wakeKind(why) {
  const [part, ...reasons] = why.split(" Using ")[0].split("/"), reason = reasons.join("/");
  if (/\blid\b|multi-touch|HID/i.test(part)) return "person";
  if (/USB-C|acattach|acdetach|\bAC\b|charger/i.test(part)) return "charger";
  if (/wifibt|wlan|ethernet|\bARPT\b/i.test(part)) return "network";
  if (/\brtc\b|Maintenance|SleepService|alarm/i.test(part)) return "schedule";
  if (/HID|UserActivity|Notification/i.test(why)) return "person";
  return /Maintenance|SleepService|alarm/i.test(reason) ? "schedule" : "other";
}

// One entry for each time the Mac fell asleep or woke: { at, what: "sleep" | "wake", kind, charger, percent }
export function readSleepLog(text) {
  const events = [];
  for (const line of text.split("\n")) {
    const m = line.match(/^(\d{4}-\d\d-\d\d) (\d\d:\d\d:\d\d) ([+-]\d\d)(\d\d) (Sleep|Wake|DarkWake)\s+(.*)/);
    if (!m) continue;
    const [, day, clock, hours, minutes, name, rest] = m;
    if (!/^Entering Sleep|^(DarkWake|Wake) from|^DarkWake to FullWake/.test(rest)) continue; // skips "Wake Requests" and the like
    const why = rest.match(/due to (.*?)(?::TCPKeepAlive| Using |$)/)?.[1] ?? "";
    const power = rest.match(/Using (AC|BATT) ?\(Charge: ?(\d+)/i);
    events.push({
      at: Date.parse(`${day}T${clock}${hours}:${minutes}`),
      what: name === "Sleep" ? "sleep" : "wake",
      kind: name === "Sleep" ? null : wakeKind(why),
      charger: power ? power[1] === "AC" : null,
      percent: power ? Number(power[2]) : null,
    });
  }
  return events;
}
