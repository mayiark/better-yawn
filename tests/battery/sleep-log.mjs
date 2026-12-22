// Reads the text of `pmset -g log`. Also used by ../reconnect. Nothing here runs a command.

// Who woke the Mac? "network" can be Yawn's phone wake or any other Wi-Fi traffic: macOS doesn't say which.
export function wakeKind(why) {
  if (/\blid\b|multi-touch|HID|UserActivity|Notification/i.test(why)) return "person";
  if (/USB-C|acattach|acdetach|\bAC\b|charger/i.test(why)) return "charger";
  if (/wifibt|wlan|ethernet|\bARPT\b/i.test(why)) return "network";
  if (/\brtc\b|Maintenance|SleepService|alarm/i.test(why)) return "schedule";
  return "other";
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
