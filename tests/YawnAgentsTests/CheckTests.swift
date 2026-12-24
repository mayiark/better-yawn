import Foundation
import Testing
import YawnCore
@testable import YawnAgents

/// The user's own hooks for the end of a turn, which may run all the tests and send Claude back to work.
@Suite struct CheckTests {
    /// What Yawn decides with a closed Mac, looking every 10 s. The turn ends after 100 s, and a program of Claude's runs.
    private func decision(after seconds: Double, startedAt: Double, endsAt: Double = .infinity, tasks: Int = 0) -> Decision {
        var tracker = SessionTracker(), decision = Decision.allowSleep(.agentsDone)
        for t in stride(from: 0, through: seconds, by: 10) {
            let now = Moment(time: 1_000_000 + t, total: 7000 + t, awake: 5000 + t)
            let events = [("UserPromptSubmit", 0.0), ("Stop", 100)].filter { $0.1 <= t }.map { name, at in
                AgentEvent(agent: .claude, session: "s", event: name, time: 1_000_000 + at, total: 7000 + at, awake: 5000 + at, boot: "b", pid: 7, started: 1,
                           shells: name == "Stop" ? 0 : nil, tasks: name == "Stop" ? tasks : nil)
            }
            let runs = startedAt <= t && t < endsAt, one = AgentProcess.Command(pid: 9, started: 5000 + startedAt, cpu: 0, listens: false)
            let sessions = tracker.sessions(events: events, processes: [AgentProcess(agent: .claude, pid: 7, started: 1, commands: runs ? [one] : [])],
                                            hooked: [.claude], clock: Clock(now: now, boot: "b"))
            decision = decide(sessions: sessions, phoneSeen: nil, mac: MacState(), settings: YawnSettings(), now: Date(timeIntervalSince1970: now.time))
        }
        return decision
    }

    @Test func aLongCheckKeepsTheMacAwake() {
        #expect(decision(after: 690, startedAt: 99.9) == .hold(.agentsWorking))
        #expect(decision(after: 690, startedAt: 100.2) == .hold(.agentsWorking))
    }

    /// Claude may go on, but says so only at its next step. So the wait begins when the check ends.
    @Test func theWaitBeginsAfterTheCheck() {
        #expect(decision(after: 700, startedAt: 99.9, endsAt: 520) == .hold(.waitingForYou))
        #expect(decision(after: 830, startedAt: 99.9, endsAt: 520) == .allowSleep(.agentsDone))
        #expect(decision(after: 420, startedAt: 99.9, endsAt: 105) == .allowSleep(.agentsDone), "a short one")
    }

    /// Claude says how many commands it left running, and this is none of them.
    @Test func whatWasThereBeforeDoesNotCount() {
        #expect(decision(after: 420, startedAt: 40) == .allowSleep(.agentsDone))
    }
}
