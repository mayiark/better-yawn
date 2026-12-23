import Foundation
import Testing
import YawnCore
@testable import YawnAgents

private func event(_ name: String, _ seconds: Double) -> AgentEvent {
    AgentEvent(agent: .claude, session: "s", event: name, time: 1_000_000 + seconds, total: 7000 + seconds, awake: 5000 + seconds,
               boot: "b", pid: 7, started: 1)
}

/// How many seconds after the start the question was asked, 20 seconds in.
private func question(_ events: [(String, Double)], commandAt: Double? = nil) -> Double? {
    var tracker = SessionTracker()
    let commands = commandAt.map { [AgentProcess.Command(pid: 9, started: 5000 + $0, cpu: 0, listens: false)] } ?? []
    let clock = Clock(now: Moment(time: 1_000_020, total: 7020, awake: 5020), boot: "b")
    let session = tracker.sessions(events: [event("UserPromptSubmit", 0)] + events.map(event),
                                   processes: [AgentProcess(agent: .claude, pid: 7, started: 1, commands: commands)], hooked: [.claude], clock: clock).first
    #expect(session?.question.map { $0.pid == 7 && $0.started == 1 } ?? true)
    return session?.question.map { $0.asked - 5000 }
}

@Test func onlyRealQuestionsCount() {
    #expect(question([]) == nil)
    #expect(question([("Stop", 5)]) == nil, "done isn't a question")
    #expect(question([("Stop", 5), ("IdleReminder", 9)]) == nil)
    #expect(question([("IdleReminder", 9)]) == nil)
    #expect(question([("ModelRequestFailed", 9)]) == nil)
    #expect(question([("Notification", 6)]) == 6)
}

@Test func aReminderIsTheSameQuestion() {
    #expect(question([("PermissionRequest", 5), ("RequestReminder", 11)]) == 5)
    #expect(question([("ToolRequest", 5), ("RequestReminder", 11)]) == 5)
}

@Test func anAnswerEndsTheQuestion() {
    #expect(question([("PermissionRequest", 5), ("PostToolBatch", 11)]) == nil)
    #expect(question([("ToolRequest", 5), ("PostToolBatch", 11)]) == nil)
    #expect(question([("PermissionRequest", 5)], commandAt: 8) == nil, "approved, so it runs")
    #expect(question([("PermissionRequest", 5)], commandAt: 3) == 5, "that one was running before")
    #expect(question([("PostToolBatch", 1), ("RequestReminder", 11)], commandAt: 3) == 11, "the running command itself asks, for the network")
}

/// Nothing says when a command is approved, and the lid may be closed right after. An old question matters as much as a new one.
@Test(arguments: [10.0, 7000]) func approvalIsNoticedWithinSeconds(age: Double) async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "yawn-tests-\(UUID())")
    let paths = AgentPaths(claude: folder, codex: folder, yawn: folder), now = Clock.read()
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(at: paths.events, withIntermediateDirectories: true)
    for (name, seconds) in [("UserPromptSubmit", age + 1), ("PermissionRequest", age)] {
        let event = AgentEvent(agent: .claude, session: "s", event: name, time: now.now.time - seconds, total: now.now.total - seconds,
                               awake: now.now.awake - seconds, boot: now.boot, pid: 7, started: 1)
        try JSONEncoder().encode(event).write(to: paths.events.appending(path: "claude_s_\(name).json"))
    }
    let monitor = AgentMonitor(paths: paths, pace: .init(working: 0.05), hooksWork: { _ in true }, processes: {
        let approved = Clock.read().now.awake - now.now.awake > 0.5
        return [AgentProcess(agent: .claude, pid: 7, started: 1, commands: approved ? [.init(pid: 9, started: now.now.awake + 0.5, cpu: 0, listens: false)] : [])]
    })
    for await list in monitor.sessions() where list.first?.runningCommands == 1 { break }
    #expect(Clock.read().now.awake - now.now.awake < 10)     // the next look for any other reason comes after 15 s or a minute
}
