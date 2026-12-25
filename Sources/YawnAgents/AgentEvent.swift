import Foundation
import YawnCore

/// A moment that can still be placed after the Mac slept or its clock was changed.
struct Moment: Equatable {
    /// What the clock said.
    var time: TimeInterval
    /// Seconds since the Mac started, with and without the time it was asleep.
    var total: TimeInterval, awake: TimeInterval
}

struct Clock {
    var now: Moment
    /// Changes each time the Mac starts.
    var boot: String

    static func read() -> Clock {
        var buffer = [UInt8](repeating: 0, count: 64), size = 64
        let boot = sysctlbyname("kern.bootsessionuuid", &buffer, &size, nil, 0) == 0 ? String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self) : ""
        return Clock(now: Moment(time: Date().timeIntervalSince1970, total: Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1e9,
                                 awake: Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9), boot: boot)
    }

    /// When a moment was, by today's clock. Whole minutes, so tiny corrections don't look like a change.
    func date(of moment: Moment) -> Date {
        let changed = (now.time - now.total) - (moment.time - moment.total)
        return Date(timeIntervalSince1970: moment.time + (changed / 60).rounded() * 60)
    }

    /// How long ago, not counting sleep.
    func age(of moment: Moment) -> TimeInterval { now.awake - moment.awake }
}

/// The latest hook event of one kind in one session. YawnHook writes these; keep the keys the same in both.
struct AgentEvent: Codable, Equatable {
    var agent: AgentKind
    var session: String
    var event: String
    var time, total, awake: TimeInterval
    var boot: String
    /// The agent's process. Missing if YawnHook didn't recognise it.
    var pid: pid_t?
    var started: TimeInterval?
    /// Only of a Claude Code in Terminal, by its own word. "unknown" if it doesn't say it.
    var version: String?
    /// The subagent it came from, or nil for the chat itself. Both have the chat's session.
    var by: String?
    /// The subagent's last step, as far as anybody knows. Only a stop hook of the user's own or a message lets it go on.
    var handedOver: Bool?
    /// The turn it belongs to. Claude gives a message that is written during a turn the id of that one.
    var turn: String?
    /// Said when a turn ended: the next one begins at once, with a message the user wrote meanwhile. No event will say so. Only for Claude.
    var begins: Bool?
    /// Background work when a turn ended: shell commands, and everything else. Only Claude says.
    var shells, tasks: Int?
    /// Which of those tasks are subagents, and the folder where Claude keeps what belongs to the chat. A subagent's own events have it too.
    var subagents: [String]?
    var chat: String?
    /// When that was so, if the list is older than the event, and all subagents that had begun and sent no end.
    var listed: TimeInterval?
    var begun: [String]?
    /// Only when a session ends without a list of its tasks: how many the last list had that aren't subagents.
    var others: Int?
    /// Whether the next turn may begin without the user, said when one ended: with `/loop`, or after background work. Only Claude says.
    var goesOn: Bool?
    /// When it goes on by itself, as planned when a turn ended or failed. Only Claude says. Seconds since 1970, by the clock as it is set.
    var runs: [TimeInterval]?
    /// The end of a used-up limit that ended the turn. Claude Code goes on after it.
    var limitEnds: TimeInterval?

    /// Only when a session ends: whether the user did that by hand, and for how long it had been done by then.
    var byHand: Bool?
    var idle: TimeInterval?

    var moment: Moment { Moment(time: time, total: total, awake: awake) }

    /// When a session that ended by itself was done.
    var leftSince: Moment? {
        guard event == "SessionEnd", byHand != true else { return nil }
        let idle = idle ?? 0
        return Moment(time: time - idle, total: total - idle, awake: awake - idle)
    }

    /// Leaves out the subagents that are over by now. When the user stops them, with Ctrl-C, by going back to an older message or in
    /// the app, Claude sends no event. If nobody knows for sure, they still count.
    static func withoutStopped(_ events: [AgentEvent]) -> [AgentEvent] {
        // What such a subagent did last is over too, or it would count as work for up to an hour.
        let left = events.filter { event in
            guard let by = event.by, event.event != "SubagentStop", let chat = event.chat else { return true }
            // Esc and the app's Stop also end one that the chat itself waited for, and Claude notes nothing.
            if SubagentNote.isInFront(by, in: chat), events.contains(where: {
                $0.event == "Interrupt" && $0.by == nil && $0.agent == event.agent && $0.session == event.session && $0.awake > event.awake }) { return false }
            return SubagentNote.isOver(by, in: chat, since: event.time) != true
        }
        // After `/clear`, Claude only notes that in the new chat's folder, and the closed chat still lists it.
        let over = Set(events.compactMap(\.by)).subtracting(left.compactMap(\.by)).union(events.filter { $0.event == "SessionEnd" }.flatMap { closed in
            let later = Set(events.filter { $0.awake > closed.awake && $0.pid == closed.pid && $0.started == closed.started }.compactMap(\.chat))
            return ((closed.subagents ?? []) + (closed.begun ?? [])).filter { id in later.contains { SubagentNote.isOver(id, in: $0) == true } }
        })
        return left.map { event in
            // No list came with it, so only those count of which Claude noted that they aren't over.
            if event.tasks == nil, event.subagents != nil || event.others != nil {
                let begun = event.subagents ?? [], chat = event.chat ?? ""
                var now = event
                now.tasks = (event.others ?? 0) + begun.count { !over.contains($0) && SubagentNote.isOver($0, in: chat) == false && !(event.event == "SessionEnd" && SubagentNote.isInFront($0, in: chat)) }
                return now
            }
            guard let subagents = event.subagents, let chat = event.chat, let tasks = event.tasks, tasks > 0 else { return event }
            let since = (event.listed ?? event.time) - 5, ended = subagents.count { over.contains($0) || SubagentNote.isOver($0, in: chat, since: since) == true }
            guard ended > 0 else { return event }
            // One of them may have started another at that moment, too late for the list. The other events tell.
            let others = events.filter { $0.agent == event.agent && $0.session == event.session && $0.awake > event.awake - 5 }
                .flatMap { ($0.subagents ?? []) + ($0.event == "SubagentStop" ? [] : [$0.by].compactMap { $0 }) }
            let late = Set(others + (event.begun ?? []).filter { !SubagentNote.isInFront($0, in: chat) }).subtracting(over.union(subagents)).count { SubagentNote.isOver($0, in: chat) != true }      // one may be over for long
            var now = event
            now.tasks = tasks - max(0, ended - late)
            return now
        }
    }

    static func read(from folder: URL) -> [(file: URL, event: AgentEvent)] {
        // Hidden files are still being written, and may be gone under that name a moment later.
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
        return files.compactMap { file in
            guard let data = try? Data(contentsOf: file), let event = try? JSONDecoder().decode(AgentEvent.self, from: data) else { return nil }
            return (file, event)
        }
    }

    /// Whether this is the process it came from, and not a later one with the same number.
    func isFrom(_ process: AgentProcess) -> Bool { process.pid == pid && abs(process.started - (started ?? 0)) < 0.001 }

    /// Reads every event, deleting those of ended sessions, very old ones and unreadable leftovers.
    static func readAndTidy(_ folder: URL, _ clock: Clock, _ processes: [AgentProcess]) -> [AgentEvent] {
        let found = read(from: folder), readable = Set(found.map(\.file.lastPathComponent))
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where !readable.contains(name) {
            let path = folder.appending(path: name).path
            if let changed = try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date,
               abs(changed.timeIntervalSince1970 - clock.now.time) > 60 { try? FileManager.default.removeItem(atPath: path) }
        }
        for group in Dictionary(grouping: found, by: { "\($0.event.agent) \($0.event.session)" }).values {
            guard let last = group.max(by: { $0.event.awake < $1.event.awake })?.event else { continue }
            // Yawn still waits a while after the end, see `SessionTracker`.
            let keep: TimeInterval = last.event == "SessionEnd" ? 3600 : 24 * 3600
            // In the middle of a turn, the agent may be waiting for a command that runs for days.
            // Or a planned run is days away.
            var isWaiting: Bool {
                processes.contains(where: last.isFrom) && (SessionTracker.turnIsOpen(group.map(\.event)) || !SessionTracker.runs(in: group.map(\.event), clock).isEmpty)
            }
            if group.allSatisfy({ $0.event.boot != clock.boot }) || (last.boot == clock.boot && clock.age(of: last.moment) > keep && !isWaiting) {
                group.forEach { try? FileManager.default.removeItem(at: $0.file) }
            }
        }
        return found.map(\.event)
    }
}

/// The small file in which Claude Code notes how a subagent is. It isn't the chat. It also holds a title of the task, which Yawn
/// takes no notice of: only these answers leave this type.
private struct SubagentNote: Decodable {
    var finished, stoppedByUser: Bool?
    var requestShape: String?

    /// Whether Claude noted since then that it is over. It takes that back if the subagent goes on. Nil if there is no such note.
    static func isOver(_ id: String, in chat: String, since: TimeInterval = 0) -> Bool? {
        read(id, in: chat, since: since).map { $0.finished == true || $0.stoppedByUser == true }
    }

    /// Whether whoever started it waits for it, instead of letting it work in the background.
    static func isInFront(_ id: String, in chat: String) -> Bool { read(id, in: chat, since: 0)?.requestShape == "foreground" }

    private static func read(_ id: String, in chat: String, since: TimeInterval) -> SubagentNote? {
        let chat = URL(filePath: chat)
        // The user may keep Claude's folder elsewhere. Below that nothing is a link.
        guard let folder = realpath(chat.deletingLastPathComponent().path, nil) else { return nil }
        defer { free(folder) }
        let file = open("\(String(cString: folder))/\(chat.lastPathComponent)/subagents/agent-\(id).meta.json", O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK)
        guard file >= 0 else { return nil }
        defer { close(file) }
        var info = stat()
        guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= 64 * 1024, TimeInterval(info.st_mtimespec.tv_sec) >= since.rounded(.down) else { return nil }
        var bytes = Data(count: Int(info.st_size))
        let count = bytes.withUnsafeMutableBytes { Darwin.read(file, $0.baseAddress, $0.count) }
        return count == bytes.count ? try? JSONDecoder().decode(SubagentNote.self, from: bytes) : nil
    }
}
