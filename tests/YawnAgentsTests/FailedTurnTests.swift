import Foundation
import Testing
import YawnCore
@testable import YawnAgents

private func clock(_ awake: Double) -> Clock { Clock(now: Moment(time: 1_000_000 + awake, total: 5000 + awake, awake: 5000 + awake), boot: "b") }
private func event(_ name: String, _ at: Double, goesOn: Bool? = nil) -> AgentEvent {
    let now = clock(at).now
    return AgentEvent(agent: .claude, session: "s", event: name, time: now.time, total: now.total, awake: now.awake, boot: "b", pid: 7, started: 7, goesOn: goesOn)
}

/// Without internet, a turn of Claude Code fails after about 3 minutes. A minute later it says that it waits for the user.
/// `/loop 5m` begins the next one before the 5 minutes since the last are over.
@Suite struct FailedTurnTests {
    private func failed(at start: Double) -> [AgentEvent] { [event("UserPromptSubmit", start), event("StopFailure", start + 190), event("IdleReminder", start + 250)] }
    private let loop = [event("UserPromptSubmit", 10), event("Stop", 20, goesOn: true)]

    /// Looks every 2 s and keeps one event of each kind, as the events folder does. The seconds in which a closed Mac would sleep.
    private func asleep(until end: Double, minutes: Double = 5, _ events: [AgentEvent]) -> [Double] {
        var tracker = SessionTracker(), asleep: [Double] = [], settings = YawnSettings()
        settings.graceMinutes = minutes
        for now in stride(from: 12.0, through: end, by: 2) {
            var latest: [String: AgentEvent] = [:]
            for event in events where event.awake <= 5000 + now { latest[event.event] = event }
            let sessions = tracker.sessions(events: Array(latest.values), processes: [AgentProcess(agent: .claude, pid: 7, started: 7)], hooked: [.claude], clock: clock(now))
            if case .allowSleep = decide(sessions: sessions, phoneSeen: nil, mac: MacState(), settings: settings, now: Date(timeIntervalSince1970: clock(now).now.time)) { asleep.append(now) }
        }
        return asleep
    }

    @Test func aLoopWithoutInternetLetsTheMacSleep() {
        let turns = stride(from: 300.0, to: 5000, by: 300).flatMap(failed)
        #expect(asleep(until: 5000, loop + turns).first == 790, "5 minutes after the first failure, the second is just over")
        #expect(asleep(until: 5000, minutes: 30, loop + turns).first == 2290, "the longest wait in Settings: 30 minutes, and the turn of that time")
        #expect(asleep(until: 5000, [loop[0], event("Stop", 20)] + turns).first == 790, "a Claude Code that doesn't say what it goes on with")
        #expect(asleep(until: 5000, [event("UserPromptSubmit", 10), event("PostToolBatch", 20)] + turns).first == 790, "the turn that made the loop never ended")
    }

    /// The turn before the loop was made ended with nothing left to do.
    @Test func theLoopMayBeNewerThanTheLastAnswer() {
        let made = [event("UserPromptSubmit", 10), event("Stop", 20, goesOn: false), event("UserPromptSubmit", 30), event("PostToolBatch", 40), event("StopFailure", 230)]
        #expect(asleep(until: 5000, made + stride(from: 300.0, to: 5000, by: 300).flatMap(failed)).first == 530)
    }

    /// One turn that fails takes nothing away: not from its own wait, and not from the next.
    @Test(arguments: ["Stop", "Interrupt", "PostToolBatch", "PermissionRequest"]) func oneShortHiccup(next: String) {
        #expect(asleep(until: 800, loop + failed(at: 300)).first == 790)
        let after = [event("UserPromptSubmit", 600), event(next, 700, goesOn: next == "Stop" ? true : nil)] + (next == "PostToolBatch" ? [event("StopFailure", 750)] : [])
        #expect(asleep(until: 1100, loop + failed(at: 300) + after).first == (next == "PostToolBatch" ? 1050 : 1000))
    }

    /// Some networks swallow everything. A turn takes 17 minutes to fail then, and the next one is overdue and begins at once.
    @Test func aLoopWithoutAPauseLetsTheMacSleep() {
        func turns(_ count: Int) -> [AgentEvent] { (0..<count).flatMap { [event("UserPromptSubmit", 300 + Double($0) * 1005), event("StopFailure", 1304.9 + Double($0) * 1005)] } }
        let times = asleep(until: 6000, loop + turns(6))
        #expect(times.first == 2310 && times.last == 6000 && times.count == 1846, "from the second failure on")
        let back = turns(2) + [event("UserPromptSubmit", 2310), event("PostToolBatch", 2400), event("Stop", 3300, goesOn: true)]
        #expect(asleep(until: 3500, loop + back).last { $0 < 3500 } == 2398, "it works again")
        #expect(asleep(until: 2300, loop + turns(1) + [event("UserPromptSubmit", 1305)]).isEmpty, "the internet is back, and the model thinks for long")
        #expect(asleep(until: 3500, loop + turns(2) + [event("UserPromptSubmit", 2340)]).last == 2338, "the user wrote something")
    }

    /// Claude's server is overloaded. The user tries again at once, or wrote something while the last try was still running, and
    /// closes the lid. This time it works.
    @Test(arguments: [0.1, 3], [nil, false]) func whoTriesAgainAtOnceIsNoLoop(after pause: Double, goesOn: Bool?) {
        let chat = [event("UserPromptSubmit", 10), event("Stop", 20, goesOn: goesOn), event("UserPromptSubmit", 30), event("PostToolBatch", 60)]
        let tries = stride(from: 230.0, to: 700, by: 190).flatMap { [event("StopFailure", $0), event("UserPromptSubmit", $0 + pause)] }
        #expect(asleep(until: 1000, chat + tries + [event("PostToolBatch", 900)]).allSatisfy { $0 <= 610 + pause })
    }

    @Test func aNewMessageHasItsOwnWait() {
        let chat = [event("UserPromptSubmit", 10), event("Stop", 20, goesOn: false)] + failed(at: 300)
        #expect(asleep(until: 1400, chat + failed(at: 700)).first == 1190, "nothing but the user could have begun it")
    }

    /// Two hiccups of a loop that runs every hour.
    @Test func aFailureLongAgoIsForgotten() {
        let times = asleep(until: 4500, loop + failed(at: 300) + failed(at: 3900))
        #expect(times.first == 790 && times.last { $0 < 3900 } == 3898 && times.first { $0 >= 3900 } == 4390)
    }
}
