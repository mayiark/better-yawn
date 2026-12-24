import Foundation
import Testing
import YawnCore
@testable import YawnAgents

private func event(_ name: String, _ seconds: Double) -> AgentEvent {
    AgentEvent(agent: .claude, session: "s", event: name, time: 1_000_000 + seconds, total: 7000 + seconds, awake: 5000 + seconds, boot: "b", pid: 7, started: 7)
}

/// `claude remote-control` stays open and asks for messages from the phone every 2 seconds. Each chat is a program of its own.
/// `claude --bg` starts a `claude daemon` that does the same for chats without a window.
@Suite struct RemoteControlTests {
    /// The one that waits (7) and a chat it started (8), looked at every 2 s for 20 minutes.
    private func look(_ role: AgentProcess.Role, chat: Double? = nil, _ events: [AgentEvent] = []) -> [AgentSession] {
        var tracker = SessionTracker(), sessions: [AgentSession] = []
        for now in stride(from: 2.0, through: 1200, by: 2) {
            let processes = [AgentProcess(agent: .claude, pid: 9, started: 9, cpu: now * 0.003, role: role)]
                + (chat.map { [AgentProcess(agent: .claude, pid: 7, parent: 9, started: 7, cpu: now * $0)] } ?? [])
            sessions = tracker.sessions(events: events.filter { $0.awake <= 5000 + now }, processes: processes, hooked: [.claude],
                                        clock: Clock(now: Moment(time: 1_000_000 + now, total: 7000 + now, awake: 5000 + now), boot: "b"))
        }
        return sessions
    }

    @Test func waitingForThePhoneIsNoWork() {
        #expect(look(.doorman).isEmpty)
        #expect(look(.doorman, chat: 0.0003).isEmpty, "its chat waits too")
        #expect(look(.worker).map(\.state) == [.working], "nobody knows what another one does")
    }

    @Test func itsChatsStillCount() {
        #expect(look(.doorman, chat: 0.0003, [event("UserPromptSubmit", 1100)]).map(\.state) == [.working])
        #expect(look(.doorman, chat: 0.0003, [event("UserPromptSubmit", 900), event("Stop", 1100)]).map(\.state) == [.waitingForUser])
        #expect(look(.doorman, chat: 0.02).map(\.state) == [.working], "one that tells nothing")
    }

    @Test(arguments: [
        ("remote-control", AgentProcess.Role.doorman), ("remote-control --spawn=same-dir", .doorman), ("rc", .doorman),
        ("daemon run --origin transient", .doorman), ("agents", .doorman), ("attach x", .worker),
        ("--dangerously-skip-permissions agents", .doorman), ("--model opus remote-control", .doorman), ("--model opus fix agents", .worker),
        ("--remote-control", .worker), ("--rc", .worker), ("--print --sdk-url x", .worker), ("fix remote-control", .worker), ("", .worker), ("--bare fix", .worker),
    ]) func tellsThemApart(arguments: String, role: AgentProcess.Role) throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "yawn-test-\(UUID())"), run = Process()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        run.executableURL = folder.appending(path: "claude")
        try FileManager.default.copyItem(at: HookTests.hook, to: run.executableURL!)       // any program will do
        run.arguments = arguments.split(separator: " ").map(String.init)
        run.standardInput = Pipe()
        try run.run()
        kill(run.processIdentifier, SIGSTOP)                                                // or it would end after 2 seconds
        let found = ProcessSnapshot.now().first { $0.pid == run.processIdentifier }
        kill(run.processIdentifier, SIGKILL); run.waitUntilExit()
        #expect(found?.role == role && found?.hasOwnSettings == arguments.hasPrefix("--bare"))
    }
}
