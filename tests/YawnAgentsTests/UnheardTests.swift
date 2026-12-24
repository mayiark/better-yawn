import Foundation
import Testing
import YawnCore
@testable import YawnAgents

/// Claude Code may use another settings folder than the one Yawn is in. Then Yawn hears nothing, and shouldn't say that it's connected.
@Suite struct UnheardTests {
    private static let boot = 1_800_000_000.0

    /// An agent that is busy and runs a command of 20 s every minute, for a number of commands. The Mac started 1000 s before.
    private struct Agent {
        var pid: pid_t, starts: Double, commands = 5, cpu = 0.02, parent: pid_t = 0, says = false, role = AgentProcess.Role.worker, own = false
        func at(_ t: Double, _ kind: AgentKind) -> AgentProcess? {
            guard t >= starts else { return nil }
            let since = t - starts, number = Int(since / 60), runs = number >= 1 && number <= commands && since.truncatingRemainder(dividingBy: 60) < 20
            return AgentProcess(agent: kind, pid: pid, parent: parent, started: boot + starts, cpu: min(since, Double(commands + 1) * 60) * cpu,
                                commands: runs ? [.init(pid: pid * 100 + pid_t(number), started: 1000 + starts + Double(number) * 60, cpu: 0, listens: false)] : [], role: role, hasOwnSettings: own)
        }
    }

    private func isUnheard(_ agents: Agent..., installed: Double? = 0, kind: AgentKind = .claude, for seconds: Double = 1800) -> Bool {
        var tracker = SessionTracker()
        tracker.expected = installed.map { [kind: Self.boot + $0] } ?? [:]
        for t in stride(from: 0.0, through: seconds, by: 2) {
            let clock = Clock(now: Moment(time: Self.boot + t, total: 1000 + t, awake: 1000 + t), boot: "b")
            let events = agents.filter { $0.says && t >= $0.starts + 5 }.map {
                AgentEvent(agent: kind, session: "\($0.pid)", event: "UserPromptSubmit", time: Self.boot + $0.starts + 5, total: 1005 + $0.starts,
                           awake: 1005 + $0.starts, boot: "b", pid: $0.pid, started: Self.boot + $0.starts)
            }
            _ = tracker.sessions(events: events, processes: agents.compactMap { $0.at(t, kind) }, hooked: [kind], clock: clock)
        }
        return tracker.unheard == [kind]
    }

    @Test func twoThatWorkWithoutAWordAreEnough() {
        #expect(isUnheard(Agent(pid: 1, starts: 100), Agent(pid: 2, starts: 300)))
    }

    /// Codex runs many chats in one process: the ChatGPT app always, and Terminal by default.
    @Test func oneCodexWithManyCommandsIsEnough() {
        #expect(isUnheard(Agent(pid: 1, starts: 100, commands: 40), kind: .codex, for: 2700))
        #expect(!isUnheard(Agent(pid: 1, starts: 100, commands: 10), kind: .codex, for: 2700), "a few chats")
        #expect(!isUnheard(Agent(pid: 1, starts: 100, commands: 25), kind: .codex, for: 2700), "less than half an hour")
        #expect(!isUnheard(Agent(pid: 1, starts: 100, commands: 40, cpu: 0), kind: .codex, for: 2700), "nobody uses it")
        #expect(!isUnheard(Agent(pid: 1, starts: 100, commands: 40, says: true), kind: .codex, for: 2700))
        #expect(!isUnheard(Agent(pid: 1, starts: 100, commands: 40), installed: 100, kind: .codex, for: 2700), "it runs an older version")
        #expect(!isUnheard(Agent(pid: 1, starts: 100, commands: 40), for: 2700), "one Claude Code is one project")
    }

    /// ChatGPT works in the cloud and runs its commands here. That says nothing about Codex.
    @Test func whatNeverTellsAnything() {
        let hands = [Agent(pid: 1, starts: 100, commands: 40, role: .hand), Agent(pid: 2, starts: 300, role: .hand)]
        #expect(!isUnheard(hands[0], hands[1], kind: .codex, for: 2700))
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
        #expect(!isUnheard(one, Agent(pid: 2, starts: 300, own: true)), "another program started it, without the user's settings")
        #expect(!isUnheard(Agent(pid: 1, starts: 100, commands: 40, own: true), kind: .codex, for: 2700))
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

    /// After an update, Codex may want the approval again or use other names for its events. The old approval stays in its settings.
    @Test func anUpdatedCodexHasToSaySomethingAgain() throws {
        let place = try Place(), old = Date(timeIntervalSinceNow: -5000), update = Date(timeIntervalSinceNow: -1000), files = FileManager.default
        var hooks = place.hooks; defer { place.remove() }
        hooks.codexUpdated = { update }
        #expect(hooks.updated(.claude) == nil && hooks.updated(.codex) == update)
        // The same for both agents from here on, except that only Codex passes on a date.
        #expect(hooks.note(.claude, heard: true))
        #expect(!hooks.note(.claude, heard: false, updated: update), "an event came after the update")
        try files.setAttributes([.modificationDate: old], ofItemAtPath: place.paths.heard(.claude).path)
        #expect(!hooks.note(.claude, heard: false), "no update")
        #expect(hooks.note(.claude, heard: true, updated: update) && !hooks.note(.claude, heard: false, updated: update), "it still works")
        try files.setAttributes([.modificationDate: old], ofItemAtPath: place.paths.heard(.claude).path)
        #expect(hooks.status(of: .claude) == .installed, "nobody has used it since")
        #expect(hooks.note(.claude, heard: false, updated: update) && hooks.status(of: .claude) == .silent)
    }

    /// The new version may be silent while events of the old one still lie there.
    @Test(arguments: [true, false]) func onlyTheNewVersionCounts(startedAfterwards: Bool) async throws {
        let place = try Place(), now = Clock.read(), update = Date(timeIntervalSince1970: now.now.time - 1000); defer { place.remove() }
        let event = AgentEvent(agent: .codex, session: "s", event: "Stop", time: now.now.time, total: now.now.total, awake: now.now.awake,
                               boot: now.boot, pid: 7, started: now.now.time - (startedAfterwards ? 900 : 1100))
        try JSONEncoder().encode(event).write(to: place.paths.events.appending(path: "codex_s_Stop.json"))
        let hooks = place.hooks
        var monitor = AgentMonitor(paths: place.paths, pace: .init(), hooksWork: { _ in true }, processes: { [] })
        monitor.updated = { $0 == .codex ? update : nil }
        monitor.note = hooks.note
        var updates = monitor.sessions().makeAsyncIterator()
        _ = await updates.next()
        #expect(FileManager.default.fileExists(atPath: place.paths.heard(.codex).path) == startedAfterwards)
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
