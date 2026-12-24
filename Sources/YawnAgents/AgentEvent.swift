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
    /// The subagent it came from, or nil for the chat itself. Both have the chat's session.
    var by: String?
    /// The subagent's last step, as far as anybody knows. Only a stop hook of the user's own or a message lets it go on.
    var handedOver: Bool?
    /// The turn it belongs to. Only Codex says.
    var turn: String?
    /// Background work when a turn ended: shell commands, and everything else. Only Claude says.
    var shells, tasks: Int?
    /// Whether the next turn may begin without the user, said when one ended: with `/loop`, or after background work. Only Claude says.
    var goesOn: Bool?
    /// When it goes on by itself, as planned when a turn ended. Only Claude says. Seconds since 1970, by the clock as it is set.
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
