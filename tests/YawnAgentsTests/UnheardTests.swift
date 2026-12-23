import Foundation
import Testing
import YawnCore
@testable import YawnAgents

/// Claude Code may use another settings folder than the one Yawn is in. Then Yawn hears nothing, and shouldn't say that it's connected.
@Suite struct UnheardTests {
    private static let boot = 1_800_000_000.0

    /// An agent that is busy and runs a command of 20 s every minute, for a number of commands. The Mac started 1000 s before.
    private struct Agent {
        var pid: pid_t, starts: Double, commands = 5, cpu = 0.02, parent: pid_t = 0, says = false
        func at(_ t: Double) -> AgentProcess? {
            guard t >= starts else { return nil }
            let since = t - starts, number = Int(since / 60), runs = number >= 1 && number <= commands && since.truncatingRemainder(dividingBy: 60) < 20
            return AgentProcess(agent: .claude, pid: pid, parent: parent, started: boot + starts, cpu: min(since, Double(commands + 1) * 60) * cpu,
                                commands: runs ? [.init(pid: pid * 100 + pid_t(number), started: 1000 + starts + Double(number) * 60, cpu: 0, listens: false)] : [])
        }
    }

    private func isUnheard(_ agents: Agent..., installed: Double? = 0) -> Bool {
        var tracker = SessionTracker()
        tracker.expected = installed.map { [.claude: Self.boot + $0] } ?? [:]
        for t in stride(from: 0.0, through: 1800, by: 2) {
            let clock = Clock(now: Moment(time: Self.boot + t, total: 1000 + t, awake: 1000 + t), boot: "b")
            let events = agents.filter { $0.says && t >= $0.starts + 5 }.map {
                AgentEvent(agent: .claude, session: "\($0.pid)", event: "UserPromptSubmit", time: Self.boot + $0.starts + 5, total: 1005 + $0.starts,
                           awake: 1005 + $0.starts, boot: "b", pid: $0.pid, started: Self.boot + $0.starts)
            }
            _ = tracker.sessions(events: events, processes: agents.compactMap { $0.at(t) }, hooked: [.claude], clock: clock)
        }
        return tracker.unheard == [.claude]
    }

    @Test func twoThatWorkWithoutAWordAreEnough() {
        #expect(isUnheard(Agent(pid: 1, starts: 100), Agent(pid: 2, starts: 300)))
    }

    @Test func noFalseAlarm() {
        let one = Agent(pid: 1, starts: 100)
        #expect(!isUnheard(one), "this project may turn hooks off")
        #expect(!isUnheard(one, Agent(pid: 2, starts: 300, commands: 2)), "it only just started")
        #expect(!isUnheard(one, Agent(pid: 2, starts: 300), installed: 280), "they were open before the setup")
        #expect(!isUnheard(one, Agent(pid: 2, starts: 300), installed: nil))
        #expect(!isUnheard(one, Agent(pid: 2, starts: 300, cpu: 0)), "nobody asked it anything, and it starts things now and then")
        #expect(!isUnheard(one, Agent(pid: 2, starts: 300, commands: 0)), "somebody is typing")
        #expect(!isUnheard(one, Agent(pid: 2, starts: 300, parent: 1)), "one started the other")
        #expect(!isUnheard(one, Agent(pid: 2, starts: 300, says: true)))
    }

    private struct Place {
        let root = FileManager.default.temporaryDirectory.appending(path: "yawn-tests-\(UUID())")
        var paths: AgentPaths { AgentPaths(claude: root.appending(path: "claude"), codex: root.appending(path: "codex"), yawn: root.appending(path: "yawn")) }
        var hooks: HookInstaller
        init() throws {
            hooks = HookInstaller(paths: AgentPaths(claude: root.appending(path: "claude"), codex: root.appending(path: "codex"), yawn: root.appending(path: "yawn")),
                                  program: root.appending(path: "YawnHook"))
            hooks.claudeCode = { AgentVersion(3, 0, 0) }
            for folder in [paths.claude, paths.events] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
            try Data("program".utf8).write(to: root.appending(path: "YawnHook"))
            try hooks.install(for: .claude)
        }
        func remove() { try? FileManager.default.removeItem(at: root) }
    }

    @Test func isNotConnectedUntilAnEventArrives() throws {
        let place = try Place(), hooks = place.hooks; defer { place.remove() }
        let settings = try Data(contentsOf: place.paths.settings(.claude))
        #expect(abs(try #require(hooks.installed(.claude)).timeIntervalSinceNow) < 60)
        #expect(hooks.note(.claude, heard: false) && !hooks.note(.claude, heard: false))
        #expect(hooks.status(of: .claude) == .silent)
        hooks.refresh()
        #expect(hooks.status(of: .claude) == .silent, "opening Yawn again changes nothing")
        try hooks.install(for: .claude)
        #expect(hooks.status(of: .claude) == .installed, "the user pressed the button again")
        #expect(hooks.note(.claude, heard: false) && hooks.note(.claude, heard: true))
        #expect(hooks.status(of: .claude) == .installed)
        #expect(!hooks.note(.claude, heard: false) && hooks.status(of: .claude) == .installed, "it did work once")
        #expect(try Data(contentsOf: place.paths.settings(.claude)) == settings)
        try hooks.uninstall(for: .claude)
        #expect(!FileManager.default.fileExists(atPath: place.paths.heard(.claude).path))
        #expect(!hooks.note(.claude, heard: false), "not set up")
    }

    /// The first event counts at once, although Yawn had given up on them.
    @Test func theMonitorHearsTheFirstEvent() async throws {
        let place = try Place(), hooks = place.hooks, now = Clock.read(); defer { place.remove() }
        _ = hooks.note(.claude, heard: false)
        let event = AgentEvent(agent: .claude, session: "s", event: "UserPromptSubmit", time: now.now.time, total: now.now.total, awake: now.now.awake,
                               boot: now.boot, pid: 7, started: 1)
        try JSONEncoder().encode(event).write(to: place.paths.events.appending(path: "claude_s_UserPromptSubmit.json"))
        var monitor = AgentMonitor(paths: place.paths, pace: .init(), hooksWork: { hooks.status(of: $0) == .installed },
                                   processes: { [AgentProcess(agent: .claude, pid: 7, started: 1)] })
        monitor.note = hooks.note
        var updates = monitor.sessions().makeAsyncIterator()
        #expect(await updates.next()?.map(\.state) == [.working])
        #expect(hooks.status(of: .claude) == .installed)
    }
}
