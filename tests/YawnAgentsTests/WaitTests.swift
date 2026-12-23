import Foundation
import Testing
import YawnCore
@testable import YawnAgents

private func event(_ name: String, _ seconds: Double, _ agent: AgentKind, shells: Int? = nil) -> AgentEvent {
    AgentEvent(agent: agent, session: "s", event: name, time: 1_000_000 + seconds, total: 7000 + seconds, awake: 5000 + seconds,
               boot: "b", pid: 7, started: 1, shells: agent == .claude ? shells : nil)
}
private func command(_ pid: pid_t = 9, at start: Double, cpu: Double = 0, listens: Bool = false) -> AgentProcess.Command {
    .init(pid: pid, started: 5000 + start, cpu: cpu, listens: listens)
}

/// The usual 5 minutes, counted from the end of work that went on after the reply. Looks every 2 s, as the monitor does.
@Suite struct WaitTests {
    private var tracker = SessionTracker(), now = 0.0
    /// How hard the agent itself works.
    private var share = 0.0
    private static let grace = YawnSettings().graceMinutes * 60

    /// Goes on until `end` and returns the seconds in which Yawn would have let the Mac sleep.
    private mutating func asleep(_ agent: AgentKind, until end: Double, _ events: [AgentEvent],
                                 _ commands: (Double) -> [AgentProcess.Command]) -> [Double] {
        var asleep: [Double] = []
        while now < end {
            now += 2
            let clock = Clock(now: Moment(time: 1_000_000 + now, total: 7000 + now, awake: 5000 + now), boot: "b")
            let sessions = tracker.sessions(events: events.filter { $0.awake <= 5000 + now },
                                            processes: [AgentProcess(agent: agent, pid: 7, started: 1, cpu: now * share, commands: commands(now))], hooked: [agent], clock: clock)
            if case .allowSleep = decide(sessions: sessions, phoneSeen: nil, mac: MacState(), settings: YawnSettings(), now: Date(timeIntervalSince1970: 1_000_000 + now)) {
                asleep.append(now)
            }
        }
        return asleep
    }

    /// Claude goes on by itself when a command it left running ends.
    @Test(arguments: AgentKind.allCases, [420.0, 10_800.0]) mutating func startsWhenTheLastCommandEnds(agent: AgentKind, end: Double) {
        let events = [event("UserPromptSubmit", 0, agent), event("Stop", 3, agent, shells: 1)]
        let slept = asleep(agent, until: end + 1000, events) { $0 < end ? [command(at: 1, cpu: $0 * 0.1)] : [] }
        #expect(slept.first.map { abs($0 - end - Self.grace) <= 4 } ?? false)
        #expect(slept.count > 300, "and only once")
    }

    /// Yawn gave up on it, so its end is no news either.
    @Test(arguments: AgentKind.allCases, [false, true]) mutating func notWhenAForgottenCommandEnds(agent: AgentKind, listens: Bool) {
        let events = [event("UserPromptSubmit", 0, agent), event("Stop", 3, agent, shells: 1)]
        #expect(!asleep(agent, until: 3700, events) { _ in [command(at: 1, listens: listens)] }.isEmpty)
        #expect(asleep(agent, until: 5000, events) { $0 < 4000 ? [command(at: 1, listens: listens)] : [] }.count == 650)
    }

    /// Whatever an idle agent starts now and then, such as a slow status line, isn't the work that was asked for.
    @Test(arguments: AgentKind.allCases, ["Stop", "PermissionRequest"]) mutating func notForWhatStartsLater(agent: AgentKind, last: String) {
        let events = [event("UserPromptSubmit", 0, agent), event(last, 3, agent, shells: 1)]
        let slept = asleep(agent, until: 8000, events) { t in
            t.truncatingRemainder(dividingBy: 60) < 4 ? [command(pid_t(100 + t / 60), at: (t / 60).rounded(.down) * 60)] : []
        }
        #expect(slept.filter { $0 > 1500 }.count > 2800)
    }

    /// The agent's next event comes a moment after its command ended, and a look may fall in between.
    @Test(arguments: AgentKind.allCases, ["UserPromptSubmit", "PermissionRequest"]) mutating func notBetweenACommandAndTheNextEvent(agent: AgentKind, last: String) {
        let events = [event("UserPromptSubmit", 0, agent), event(last, 1, agent)]
        #expect(asleep(agent, until: 9008, events) { t in t < 4500 ? [command(at: 2, cpu: t)] : t > 4504 && t < 9000 ? [command(10, at: 4503, cpu: t)] : [] }.isEmpty)
        #expect(!asleep(agent, until: 9200, events) { _ in [] }.isEmpty)
    }

    /// Codex may start a command before the request that asked for it is reported as done. It is still what the turn waits for.
    @Test mutating func aCommandMayStartBeforeItsRequestIsDone() {
        let events = [event("UserPromptSubmit", 0, .codex), event("PreModelRequest", 1, .codex), event("ModelRequestDone", 9, .codex)]
        #expect(asleep(.codex, until: 10_000, events) { $0 > 5 ? [command(at: 5)] : [] }.isEmpty)
        #expect(!asleep(.codex, until: 11_000, events) { _ in [command(at: 5)] }.isEmpty)
    }

    /// Yawn was opened again and doesn't know how long the agent has been idle. An agent that works shows it within minutes.
    @Test(arguments: AgentKind.allCases, ["UserPromptSubmit", "ToolRequest"]) mutating func openingYawnDoesNotReviveAnOldTurn(agent: AgentKind, last: String) {
        now = 4000
        let slept = asleep(agent, until: 5000, [event("UserPromptSubmit", 0, agent), event(last, 1, agent)]) { _ in [] }
        #expect(slept.first.map { $0 < 4310 } ?? false && slept.count > 340)
        // One that streams an answer goes on.
        tracker = SessionTracker(); now = 4000; share = 0.0025
        #expect(asleep(agent, until: 5000, [event("UserPromptSubmit", 0, agent)]) { _ in [] }.isEmpty)
    }
}
