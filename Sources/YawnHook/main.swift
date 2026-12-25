import Foundation

// Run by Claude Code's and Codex's hooks: `yawn-hook <agent> [events folder]`, with the hook's JSON on stdin.
// Saves when each kind of event last happened in each session. Never prints and always exits 0, because
// both agents act on a hook's output and exit code.

/// Yawn clears old files itself. This keeps the folder small if Yawn isn't opened for a long time.
func tidy(_ folder: URL, after event: String, prefix: String, keeping name: String) {
    let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
    if event == "SessionEnd" {
        for file in files where file.lastPathComponent.hasPrefix(prefix) && file.lastPathComponent != name { unlink(file.path) }
    } else if files.count > 500 {
        func age(_ file: URL) -> Date { (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast }
        for (file, _) in files.map({ ($0, age($0)) }).sorted(by: { $0.1 < $1.1 }).prefix(files.count - 400) { unlink(file.path) }
    }
}

/// Safe to use in a file name, whatever the agent sent.
func clean(_ value: Any?) -> String? {
    guard let text = value as? String else { return nil }
    let kept = String(text.unicodeScalars.filter { $0.isASCII && ($0.properties.isAlphabetic || "0123456789-_".unicodeScalars.contains($0)) }.prefix(80).map(Character.init))
    return kept.isEmpty ? nil : kept
}

func parse(_ data: Data) -> [String: Any]? {
    if let object = try? JSONSerialization.jsonObject(with: data) { return object as? [String: Any] }
    // Agents cut long text, sometimes through the middle of an emoji. The half that is left isn't valid JSON.
    return (try? JSONSerialization.jsonObject(with: Data(mended(Array(String(decoding: data, as: UTF8.self).utf8))))) as? [String: Any]
}

/// Replaces half emoji (`\ud83d` without its `\ude00`) with `\ufffd`.
func mended(_ bytes: [UInt8]) -> [UInt8] {
    func unit(_ i: Int) -> UInt16? {   // the \uXXXX at i, if there is one
        guard i + 6 <= bytes.count, bytes[i] == UInt8(ascii: "\\"), bytes[i + 1] == UInt8(ascii: "u") else { return nil }
        return UInt16(String(decoding: bytes[i + 2..<i + 6], as: UTF8.self), radix: 16)
    }
    var result: [UInt8] = [], i = 0
    result.reserveCapacity(bytes.count)
    while i < bytes.count {
        guard bytes[i] == UInt8(ascii: "\\") else { result.append(bytes[i]); i += 1; continue }
        var length = 2, half = false
        if let first = unit(i) {
            length = 6
            if (0xD800...0xDBFF).contains(first), let second = unit(i + 6), (0xDC00...0xDFFF).contains(second) { length = 12 }
            else { half = (0xD800...0xDFFF).contains(first) }
        }
        result += half ? Array("\\ufffd".utf8) : Array(bytes[i..<min(i + length, bytes.count)])
        i += length
    }
    return result
}

/// How a program was started. An update deletes its file while it runs, and then macOS has no other path for it.
/// The block also holds the program's environment, so only the path is read and all of it is wiped. As in ProcessSnapshot.
func startedPath(_ pid: pid_t) -> String {
    var name = [CTL_KERN, KERN_PROCARGS2, pid], size = 0
    guard sysctl(&name, 3, nil, &size, nil, 0) == 0, size > 4 else { return "" }
    let block = UnsafeMutableRawBufferPointer.allocate(byteCount: size, alignment: 8)
    defer { memset_s(block.baseAddress!, block.count, 0, block.count); block.deallocate() }
    guard sysctl(&name, 3, block.baseAddress!, &size, nil, 0) == 0, size > 4, let end = block[4..<size].firstIndex(of: 0) else { return "" }
    return String(decoding: block[4..<end], as: UTF8.self)
}

/// Nil if there is no such process.
func info(_ pid: pid_t) -> (parent: pid_t, started: Double)? {
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout<proc_bsdinfo>.size)
    guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
    return (pid_t(info.pbi_ppid), Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1e6)
}

/// The agent that ran this hook, usually with a shell in between.
func findAgent() -> (pid: pid_t, started: Double, file: String)? {
    var pid = getppid()
    for _ in 0..<6 where pid > 1 {
        var path = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard let info = info(pid) else { return nil }
        let length = Int(proc_pidpath(pid, &path, UInt32(path.count)))
        let file = length > 0 ? String(decoding: path.prefix(length), as: UTF8.self) : startedPath(pid)
        // The same test as ProcessSnapshot.agent(at:).
        if ["/claude", "/claude.exe", "/.claude-wrapped", "/codex", "/.codex-wrapped"].contains(where: file.hasSuffix) || file.contains("/claude/versions/") {
            return (pid, info.started, file)
        }
        pid = info.parent
    }
    return nil
}

/// Which version a Claude Code in Terminal is, by its own word: "claude-code_2-1-355_harness". The commands of a chat get another
/// ending, so an old Claude Code that one of them starts doesn't pass for the new one. Those in apps and editors don't count here.
/// "unknown" for one that doesn't say it, which is an older one.
func claudeVersion(_ file: String?) -> String? {
    if ["/Application Support/Claude/", "/extensions/", "/Xcode/"].contains(where: { file?.contains($0) ?? false }) { return nil }
    guard let said = getenv("AI_AGENT").map({ String(cString: $0) }), said.wholeMatch(of: /claude-code_\d{1,6}-\d{1,6}-\d{1,6}_harness/) != nil else { return "unknown" }
    return String(said.split(separator: "_")[1]).replacing("-", with: ".")
}

/// When a used-up limit of a Claude plan ends. Only the text says it: "You've hit your 5-hour limit · resets 3:45pm (Europe/Berlin)".
/// Whole minutes, up to one too early. With a date before the time it is more than a day away, and Claude Code doesn't wait for that.
func limitEnds(_ text: Any?, now: Date) -> Date? {
    guard let text = text as? String,
          let found = text.range(of: #"limit · resets [0-9]{1,2}(:[0-9]{2})?[ap]m \([\w+/-]+\)"#, options: .regularExpression) else { return nil }
    let parts = text[found].dropFirst("limit · resets ".count).split(separator: " "), time = parts[0].dropLast(2).split(separator: ":").compactMap { Int($0) }
    guard let zone = TimeZone(identifier: String(parts[1].dropFirst().dropLast())), (1...12).contains(time[0]) else { return nil }
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = zone
    let at = DateComponents(hour: time[0] % 12 + (parts[0].hasSuffix("pm") ? 12 : 0), minute: time.count > 1 ? time[1] : 0, second: 0)
    // In its own last minute, the next such time is tomorrow's.
    return calendar.nextDate(after: now - 60, matching: at, matchingPolicy: .nextTime).flatMap { $0 > now ? $0 : nil }
}

func bootID() -> String {
    var buffer = [UInt8](repeating: 0, count: 64), size = 64
    guard sysctlbyname("kern.bootsessionuuid", &buffer, &size, nil, 0) == 0 else { return "" }
    return String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self)
}

// MARK: The hook itself

signal(SIGALRM) { _ in _exit(0) }   // never hold an agent up, even if stdin stays open
alarm(2)

let args = CommandLine.arguments
let time = Date().timeIntervalSince1970
let awake = Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9       // stands still while the Mac sleeps
let total = Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1e9    // doesn't, and neither follows clock changes
let input = FileHandle.standardInput.readDataToEndOfFile()

let folder = args.count > 2 ? URL(fileURLWithPath: args[2])
    : FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Application Support/Yawn/events")

// Yawn notes where its app is. If that is gone, so is Yawn, and nothing should be saved any more.
guard let app = try? String(contentsOf: folder.deletingLastPathComponent().appending(path: "app"), encoding: .utf8),
      access(app, F_OK) == 0 else { exit(0) }

guard args.count > 1, let agent = clean(args[1]), let hook = parse(input),
      let session = clean(hook["session_id"]), var event = clean(hook["hook_event_name"]) else { exit(0) }
// Codex shortens a chat ahead of time beside everything else. That is no step of a turn, and nobody has to wait for it.
if hook["kind"] as? String == "background_compaction" { exit(0) }
if event == "PostModelRequest" {
    // Codex never says that a review or `/compact` is over. A review is a second thread in the chat, but no subagent.
    let isReview = clean(hook["agent_id"]) == nil && (hook["thread_id"] as? String).map { $0 != hook["session_id"] as? String } ?? false
    event = hook["status"] as? String == "failed" ? "ModelRequestFailed" : isReview ? "ReviewRequestDone"
        : hook["kind"] as? String == "foreground_compaction" ? "CompactionDone" : "ModelRequestDone"
}
// Once approved, a command shows up as a process. An MCP tool doesn't, so Yawn must know it may be running.
if event == "PermissionRequest", (hook["tool_name"] as? String)?.hasPrefix("mcp__") == true { event = "ToolRequest" }
// Codex goes on while this one is open, and the answer comes as a prompt.
if event == "PreToolUse", hook["tool_name"] as? String == "request_user_input_async" { event = "OpenQuestion" }
if event == "PostToolUse" { event = "PostToolBatch" }    // only from a Claude Code too old for the second
if event == "Notification", hook["notification_type"] as? String == "permission_prompt" { event = "RequestReminder" }

if event == "Notification", hook["notification_type"] as? String == "idle_prompt" { event = "IdleReminder" }   // not a question

// Only these are kept, and nothing is sent. Prompts, code, commands and output are never written. The only path is the one of the
// chat's folder, see `chat` below. Claude Code puts the project's folder in its name.
var saved: [String: Any] = ["agent": agent, "session": session, "event": event,
                            "time": time, "awake": awake, "total": total, "boot": bootID()]
let owner = findAgent()
if let owner { saved["pid"] = Int(owner.pid); saved["started"] = owner.started }
if agent == "claude" { saved["version"] = claudeVersion(owner?.file) }
// Subagents share the chat's session. What each of them did last is kept apart until it stops.
let subagent = clean(hook["agent_id"]), own = event != "SubagentStop" ? subagent.map { "_\($0)" } ?? "" : ""
saved["by"] = subagent
// A subagent of Claude Code hands over its report with a tool. The event for that one usually comes when it has stopped already.
if event == "PostToolBatch", subagent != nil, let calls = hook["tool_calls"] as? [[String: Any]] {
    saved["handedOver"] = calls.contains { $0["tool_name"] as? String == "SubagentHandback" } ? true : nil
}
saved["turn"] = clean(hook[agent == "codex" ? "turn_id" : "prompt_id"])
// When Claude Code goes on by itself, for example with `/loop`. What it will do then isn't kept. Milliseconds since 1970.
if event == "Stop", subagent == nil, let planned = hook["session_crons"] as? [[String: Any]] {
    let now = Date().timeIntervalSince1970
    saved["runs"] = planned.prefix(50).compactMap { $0["next_fire_at"] as? Double }.map { $0 / 1000 }.filter { $0 > now && $0 <= now + 7 * 86_400 }
}
/// What runs in the background. A page that Claude published is watched for the rest of the chat, which is no work.
let background = (hook["background_tasks"] as? [Any])?.filter {
    guard let task = $0 as? [String: Any], task["type"] as? String == "monitor", task["command"] == nil, let about = task["description"] as? String else { return true }
    return !["live updates for artifact ", "presence on artifact "].contains { about.hasPrefix($0) }
}
if let tasks = background as? [[String: Any]] {
    let shells = tasks.filter { $0["command"] != nil || $0["type"] as? String == "shell" }.count
    saved["shells"] = shells
    // Cloud sessions run elsewhere, so they don't need this Mac awake. A subagent that ends is still in the list itself.
    let ends = event == "SubagentStop" ? subagent : nil
    saved["tasks"] = tasks.count - shells - tasks.filter { $0["type"] as? String == "cloud session" || ends != nil && clean($0["id"]) == ends }.count
}
if event == "Stop", let planned = hook["session_crons"] as? [Any], let background {
    saved["goesOn"] = !planned.isEmpty || !background.isEmpty
}
if event == "StopFailure", hook["error"] as? String == "rate_limit" {
    saved["limitEnds"] = limitEnds(hook["last_assistant_message"], now: Date(timeIntervalSince1970: time))?.timeIntervalSince1970
}

/// The subagents that began and sent no end. The user may have stopped some of them.
@MainActor func begun() -> [String] {
    let start = "\(agent)_\(session)_SubagentStart_", files = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
    return Array(files.filter { $0.hasPrefix(start) && parse((try? Data(contentsOf: folder.appending(path: $0))) ?? Data())?["pid"] as? Int == saved["pid"] as? Int }
        .map { String($0.dropFirst(start.count).dropLast(5)) }.prefix(50))
}
// Claude doesn't say what goes on in the background when the user presses Esc, a request fails or a command needs an answer.
if agent == "claude", event == "PermissionRequest" || subagent == nil && ["Interrupt", "StopFailure"].contains(event),
   let chat = hook["transcript_path"] as? String, chat.hasSuffix(".jsonl") {
    let subagents = begun()
    if !subagents.isEmpty { saved["subagents"] = subagents; saved["chat"] = String(chat.dropLast(6)) }
}

// Claude notes elsewhere when the user stops one of these, and tells nobody.
if agent == "claude", let chat = hook["transcript_path"] as? String, chat.hasSuffix(".jsonl") {
    let tasks = hook["background_tasks"] as? [[String: Any]] ?? []
    let subagents = tasks.filter { $0["type"] as? String == "subagent" }.compactMap { clean($0["id"]) }.filter { event != "SubagentStop" || $0 != subagent }
    if !subagents.isEmpty { saved["subagents"] = Array(subagents.prefix(50)) }
    if !subagents.isEmpty || !own.isEmpty { saved["chat"] = String(chat.dropLast(6)) }      // `own`: what a subagent did itself
}

/// How the names of this chat's files begin.
let prefix = "\(agent)_\(session)_"
/// What the chat's last event of a kind left. Not from before the Mac's last start, when the seconds awake were others.
func before(_ event: String) -> [String: Any]? {
    parse((try? Data(contentsOf: folder.appending(path: "\(prefix)\(event).json"))) ?? Data()).flatMap { $0["boot"] as? String == bootID() ? $0 : nil }
}
/// When the last of these events was, in seconds awake.
func last(_ events: String...) -> Double { events.compactMap { before($0)?["awake"] as? Double }.max() ?? 0 }
// A message written while Claude works is announced at once, with the id of the turn that goes on. If that one ends without having
// read it, which it does after a tool, the next turn begins without an event.
if agent == "claude", subagent == nil, ["UserPromptSubmit", "Stop", "StopFailure", "Interrupt"].contains(event), let turn = saved["turn"] as? String {
    func latest(_ events: String...) -> [String: Any]? {
        events.compactMap(before).filter { $0["pid"] as? Int == saved["pid"] as? Int }.max { $0["awake"] as? Double ?? 0 < $1["awake"] as? Double ?? 0 }
    }
    let one = latest("UserPromptSubmit", "Stop", "StopFailure", "Interrupt"), tool = latest("PostToolBatch")
    let left = tool?["awake"] as? Double ?? 0 > one?["awake"] as? Double ?? 0 ? 0 : one?["ahead"] as? Int ?? 0
    if event != "UserPromptSubmit" { saved["ahead"] = max(0, left - 1); saved["begins"] = left > 0 ? true : nil }
    // Nothing told the id of a turn that began without an event. A message that comes before its end was written meanwhile too,
    // unless Claude has said since that it rests: the user took the message back, and no turn began.
    else if one?["begins"] as? Bool == true && last("IdleReminder") < one?["awake"] as? Double ?? 0 || [before("UserPromptSubmit"), tool].contains(where: { $0?["turn"] as? String == turn }) { saved["ahead"] = left + 1 }
}
// The news that a subagent or a command is done starts a turn. At a used-up limit that one is refused at once, and no event says
// that it ended. If it isn't refused, `PostToolBatch` still tells that Claude works.
if event == "UserPromptSubmit", (hook["prompt"] as? String)?.hasPrefix("<task-notification>") == true, let failed = before("StopFailure"),
   let end = failed["limitEnds"] as? Double, end > time,
   failed["awake"] as? Double ?? 0 > last("UserPromptSubmit", "Stop", "Interrupt") { exit(0) }

// With `/goal`, Claude Code tries again by itself after such an error: a minute later, then 5 and 15 minutes after that. The first
// comes within the usual wait, and its prompt is the only thing that tells of the rest.
if event == "UserPromptSubmit", (hook["prompt"] as? String)?.contains("<summary>Goal check-in: continuing after the last turn ended early<") == true {
    saved["tries"] = (last("StopFailure") > last("Stop", "Interrupt") ? before("UserPromptSubmit")?["tries"] as? Int ?? 0 : 0) + 1
}
if event == "StopFailure", subagent == nil, ["server_error", "overloaded", "unknown"].contains(hook["error"] as? String),
   let prompt = before("UserPromptSubmit"), prompt["awake"] as? Double ?? 0 > last("Stop", "StopFailure", "Interrupt"),
   let tries = prompt["tries"] as? Int, let wait = [1: 300.0, 2: 900][tries] {
    saved["runs"] = [time + wait]
}

if event == "SessionEnd" {
    let files = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
    // A chat can be open twice, for example after `claude --continue` in a second window. If one of them is closed while the other
    // works, the chat goes on, and what is known about it stays.
    let latest = files.filter { $0.hasPrefix(prefix) }.compactMap { parse((try? Data(contentsOf: folder.appending(path: $0))) ?? Data()) }
        .filter { $0["boot"] as? String == bootID() }.max { $0["awake"] as? Double ?? 0 < $1["awake"] as? Double ?? 0 }
    if let pid = latest?["pid"] as? Int, pid != saved["pid"] as? Int, let started = latest?["started"] as? Double,
       let other = info(pid_t(pid)), abs(other.started - started) < 0.001 { exit(0) }
    // Claude says "other" when a script's run is over. Codex always does.
    saved["byHand"] = ["clear", "resume", "logout", "prompt_input_exit"].contains(hook["reason"] as? String)
    // The other files go below, so what Yawn needs from them is kept here. Subagents go on after `/clear`.
    let left = [before("Stop"), before("SubagentStop"), before("Interrupt"), before("StopFailure")].compactMap { $0 }.max { $0["awake"] as? Double ?? 0 < $1["awake"] as? Double ?? 0 }
    for key in ["tasks", "subagents", "chat"] { saved[key] = left?[key] }
    // Esc and an error only list subagents. What else was in the last list, for example a workflow, goes on as well.
    if ["Interrupt", "StopFailure"].contains(left?["event"] as? String),
       let list = [before("Stop"), before("SubagentStop")].compactMap({ $0 }).max(by: { $0["awake"] as? Double ?? 0 < $1["awake"] as? Double ?? 0 }), let tasks = list["tasks"] as? Int {
        saved["others"] = tasks - ((list["subagents"] as? [Any])?.count ?? 0)
    }
    // The user may have stopped them since that list, long before this. One that another subagent started isn't always in there.
    if left?["subagents"] != nil { saved["listed"] = left?["time"]; saved["begun"] = begun() }
    let done = last("Stop", "StopFailure", "Interrupt")
    if done > last("UserPromptSubmit"), done < awake { saved["idle"] = awake - done }
    // A chat that was only opened and closed again did nothing, so there is nothing new to wait for. Codex also ends one half
    // an hour after somebody looked at it. If it ended before, the wait of that time goes on.
    if !files.contains(where: { $0.hasPrefix(prefix) && $0 != "\(prefix)SessionEnd.json" }) {
        let earlier = before("SessionEnd")
        if earlier?["byHand"] as? Bool == false, let ended = earlier?["awake"] as? Double, ended < awake {
            saved["idle"] = awake - ended + (earlier?["idle"] as? Double ?? 0)
        } else { saved["byHand"] = true }
    }
}

try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
let name = "\(prefix)\(event)\(own).json"
let temporary = folder.appending(path: ".\(getpid()).tmp").path
if let data = try? JSONSerialization.data(withJSONObject: saved) {
    let written = FileManager.default.createFile(atPath: temporary, contents: data, attributes: [.posixPermissions: 0o600])
    if !written || rename(temporary, folder.appending(path: name).path) != 0 { unlink(temporary) }
}
if event == "SubagentStop", let subagent {
    for file in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where file.hasPrefix(prefix) && file.hasSuffix("_\(subagent).json") {
        unlink(folder.appending(path: file).path)
    }
}
if event == "SessionEnd" || event == "UserPromptSubmit" { tidy(folder, after: event, prefix: prefix, keeping: name) }
exit(0)
