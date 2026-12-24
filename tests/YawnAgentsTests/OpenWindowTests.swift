import Foundation
import os
import Testing
import YawnCore
@testable import YawnAgents

/// Once Claude Code wrote a file in a git folder, its open window stays as busy as one that works. So does the list of chats, which
/// the left arrow opens in any window. But only one that works draws every second.
@Suite struct OpenWindowTests {
    /// 80 minutes of a window that is always just as busy, looked at as often as `AgentMonitor` does. `drew` says when it last drew.
    private func look(_ events: [AgentEvent] = [], drew: (Double) -> Double?) -> (last: [AgentSession], worked: [Double]) {
        var tracker = SessionTracker(), sessions: [AgentSession] = [], worked: [Double] = [], now = 2.0
        while now < 4800 {
            let process = AgentProcess(agent: .claude, pid: 7, started: 7, cpu: now * 0.006, drew: drew(now).map { 1_000_000 + $0 })
            sessions = tracker.sessions(events: events, processes: [process], hooked: [.claude],
                                        clock: Clock(now: Moment(time: 1_000_000 + now, total: 7000 + now, awake: 5000 + now), boot: "b"))
            if sessions.contains(where: { $0.state == .working }) { worked.append(now) }
            now += worked.last == now ? 2 : !sessions.isEmpty || tracker.isUnsure ? 15 : 60
        }
        return (sessions, worked)
    }

    @Test func anOpenWindowIsNoWork() {
        #expect(look { _ in 0 }.last.isEmpty, "it never worked")
        let ended = look { min($0, 600) }
        #expect(ended.last.map(\.state) == [.waitingForUser] && ended.worked.last.map { (598...616).contains($0) } ?? false)
        #expect(look { $0 }.last.map(\.state) == [.working])
        #expect(look { _ in nil }.last.map(\.state) == [.working], "no window")
    }

    /// It says how long ago each chat was. Yawn may look at any second of that minute.
    @Test(arguments: [0.0, 7, 14, 21, 28, 35, 42, 49, 56]) func theListOfChatsIsNoWork(shift: Double) {
        #expect(look { (($0 + shift) / 60).rounded(.down) * 60 - shift }.worked.isEmpty)
    }

    /// Claude Code has no event for some ends of a turn.
    @Test func aForgottenTurnEndsThereToo() {
        let turn = [AgentEvent(agent: .claude, session: "s", event: "UserPromptSubmit", time: 1_000_002, total: 7002, awake: 5002, boot: "b", pid: 7, started: 7)]
        #expect(look(turn) { min($0, 600) }.last.map(\.state) == [.waitingForUser])
        #expect(look(turn) { $0 }.last.map(\.state) == [.working])
    }

    /// Nothing announces an agent without events, so Yawn looks more often once one seems to work.
    @Test(.timeLimit(.minutes(5))) func looksMoreOftenWhenUnsure() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "yawn-tests-\(UUID())")
        let looks = OSAllocatedUnfairLock(initialState: [ContinuousClock.Instant]())
        let monitor = AgentMonitor(paths: AgentPaths(claude: folder, codex: folder, yawn: folder), pace: .init(waiting: 0.01, idle: 4), hooksWork: { _ in false }) {
            [AgentProcess(agent: .claude, pid: 1, started: 1, cpu: looks.withLock { $0.append(.now); return Double($0.count) * 1000 })]
        }
        // The first 20 looks count, not a set time: on a busy Mac all of them may come late. They would be 4 seconds apart when it doesn't.
        let sessions = monitor.sessions()
        while looks.withLock({ $0.count }) < 20 { try await Task.sleep(for: .milliseconds(100)) }
        let times = looks.withLock { $0.prefix(20) }
        #expect(zip(times, times.dropFirst()).count { $1 - $0 < .seconds(2) } >= 14)
        withExtendedLifetime(sessions) {}
    }

    @Test(arguments: [("", true), ("--model opus fix it", true), ("--permission-mode plan", true), ("-c", true),
                      ("-p x", false), ("--print x", false), ("--model opus -cp x", false)]) func onlyWindowsDraw(arguments: String, draws: Bool) throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "yawn-test-\(UUID())"), run = Process()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        run.executableURL = folder.appending(path: "claude")
        try FileManager.default.copyItem(at: HookTests.hook, to: run.executableURL!)       // any program will do
        var ours: Int32 = -1, its: Int32 = -1
        try #require(openpty(&ours, &its, nil, nil, nil) == 0)
        let terminal = FileHandle(fileDescriptor: its, closeOnDealloc: true)
        defer { close(ours) }
        run.arguments = arguments.split(separator: " ").map(String.init)
        run.standardInput = Pipe(); run.standardOutput = terminal
        try run.run()
        kill(run.processIdentifier, SIGSTOP)                                                // or it would end after 2 seconds
        let found = ProcessSnapshot.now().first { $0.pid == run.processIdentifier }
        kill(run.processIdentifier, SIGKILL); run.waitUntilExit()
        #expect(found != nil && (found?.drew != nil) == draws)
    }
}
