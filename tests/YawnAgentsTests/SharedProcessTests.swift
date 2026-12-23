import Foundation
import Testing
import YawnCore
@testable import YawnAgents

private func event(_ chat: String, _ name: String, _ seconds: Double) -> AgentEvent {
    AgentEvent(agent: .codex, session: chat, event: name, time: 1_000_000 + seconds, total: 7000 + seconds, awake: 5000 + seconds,
               boot: "b", pid: 7, started: 1)
}
private func command(_ pid: pid_t = 9, at start: Double, cpu: Double = 0, listens: Bool = false) -> AgentProcess.Command {
    .init(pid: pid, started: 5000 + start, cpu: cpu, listens: listens)
}

/// The ChatGPT app runs all its Codex chats in one process.
@Suite struct SharedProcessTests {
    private var tracker = SessionTracker(), now = 0.0
    /// How hard Codex itself works.
    private var share = 0.0
    /// The seconds in which Yawn would have let the Mac sleep, and those with a question.
    private var asleep: [Double] = [], asking: [Double] = []

    /// Looks every 2 s until `end` and returns the last look.
    private mutating func look(until end: Double, _ events: [AgentEvent], _ commands: (Double) -> [AgentProcess.Command] = { _ in [] }) -> [String: AgentSession] {
        var sessions: [AgentSession] = []
        while now < end {
            now += 2
            var latest: [String: AgentEvent] = [:]      // one file for each kind, as in the folder
            for event in events where event.awake <= 5000 + now {
                if event.event == "SessionEnd" { latest = latest.filter { $0.value.session != event.session } }
                latest["\(event.session) \(event.event)"] = event
            }
            sessions = tracker.sessions(events: Array(latest.values), processes: [AgentProcess(agent: .codex, pid: 7, started: 1, cpu: now * share, commands: commands(now))],
                                        hooked: [.codex], clock: Clock(now: Moment(time: 1_000_000 + now, total: 7000 + now, awake: 5000 + now), boot: "b"))
            if case .allowSleep = decide(sessions: sessions, phoneSeen: nil, mac: MacState(), settings: YawnSettings(), now: Date(timeIntervalSince1970: 1_000_000 + now)) { asleep.append(now) }
            if sessions.contains(where: { $0.question != nil }) { asking.append(now) }
        }
        return Dictionary(uniqueKeysWithValues: sessions.map { (String($0.id.dropFirst("codex-".count)), $0) })
    }

    /// B finished after A asked, so only A can have started the command.
    @Test mutating func aFinishedChatStartsNoCommands() {
        let events = [event("a", "UserPromptSubmit", 0), event("a", "PermissionRequest", 5), event("b", "UserPromptSubmit", 10), event("b", "Stop", 60)]
        #expect(look(until: 98, events)["a"]?.question != nil)
        let after = look(until: 110, events) { $0 > 101 ? [command(at: 100)] : [] }
        #expect(after["a"]?.question == nil && after["a"]?.runningCommands == 1 && after["b"]?.runningCommands == 0)
    }

    /// Both may have started it, B after a long request. A question that goes away too early is the worse mistake.
    @Test(arguments: [2.0, 12]) mutating func aDoubtfulCommandAnswersNoQuestion(asked: Double) {
        let events = [event("a", "UserPromptSubmit", 0), event("b", "UserPromptSubmit", 10), event("b", "PreModelRequest", 11), event("a", "PermissionRequest", asked)]
        let after = look(until: 34, events) { $0 > 21 ? [command(at: 20)] : [] }
        #expect(after["a"]?.question != nil && after["b"]?.runningCommands == 1)
    }

    /// B's next request came between its command and the first look, and replaced the event that had answered its question.
    @Test mutating func aRequestRightAfterTheCommandHidesNothing() {
        let events = [event("b", "UserPromptSubmit", 0), event("b", "PermissionRequest", 5), event("a", "UserPromptSubmit", 6), event("a", "PermissionRequest", 10),
                      event("b", "PreModelRequest", 12), event("b", "PreModelRequest", 20.5)]
        let after = look(until: 30, events) { $0 > 21 ? [command(at: 20)] : [] }
        #expect(after["a"]?.question != nil && after["b"]?.runningCommands == 1)
    }

    /// A waits for a silent command, which may take 3 hours. B's events change nothing about that.
    @Test mutating func aCommandStaysWithItsChat() {
        let events = [event("a", "UserPromptSubmit", 0), event("a", "PreModelRequest", 1), event("b", "UserPromptSubmit", 100), event("b", "Stop", 160)]
        let during = look(until: 9000, events) { $0 > 6 ? [command(at: 5)] : [] }
        #expect(during["a"]?.runningCommands == 1 && during["b"].map { $0.runningCommands == 0 } ?? true)
        #expect(look(until: 11_000, events) { _ in [command(at: 5)] }["a"]?.runningCommands ?? 0 == 0)
    }

    /// A waits for a silent command that was taken for one of B, which has finished. A's question may be approved or not.
    @Test(arguments: [true, false]) mutating func aCommandOfTheOtherChatStillCounts(asked: Bool) {
        let events = [event("a", "UserPromptSubmit", 0), event("b", "UserPromptSubmit", 40), event("b", "PreModelRequest", 50)]
            + (asked ? [event("a", "PermissionRequest", 55)] : []) + [event("b", "Stop", 130)]
        _ = look(until: 9000, events) { $0 > 61 ? [command(at: 60)] : [] }
        #expect(asleep.isEmpty)
        _ = look(until: 12_000, events) { _ in [command(at: 60)] }
        #expect(asleep.first.map { $0 < 11_200 } ?? false, "3 hours at most")
    }

    /// Once A has gone on, it doesn't wait for it. B left it running.
    @Test mutating func aSilentCommandInTheBackgroundCountsForAnHour() {
        let events = [event("a", "UserPromptSubmit", 0), event("b", "UserPromptSubmit", 10), event("b", "Stop", 30), event("a", "PreModelRequest", 40), event("a", "Stop", 100)]
        _ = look(until: 6000, events) { $0 > 21 ? [command(at: 20)] : [] }
        #expect(asleep.first.map { $0 < 4000 } ?? false)
    }

    /// B left a server running and was closed. A still asks, and C is done or was never there.
    @Test(arguments: [true, false]) mutating func aServerOfAClosedChatAnswersNothing(third: Bool) {
        let events = [event("a", "UserPromptSubmit", 0), event("a", "PermissionRequest", 10), event("b", "UserPromptSubmit", 20), event("b", "Stop", 50)]
            + (third ? [event("c", "UserPromptSubmit", 60), event("c", "Stop", 90)] : []) + [event("b", "SessionEnd", 1000)]
        _ = look(until: 20_000, events) { $0 > 31 ? [command(at: 30, cpu: ($0 - 30) * 0.005, listens: true)] : [] }
        #expect(asking.filter { $0 < 7000 }.count == 3485, "all the time, from 20 s on")
        #expect(asleep.count > 9000)
    }

    /// The same if B is closed while its build runs: that still counts, but only until it is done.
    @Test mutating func aBuildOfAClosedChatStillCounts() {
        let events = [event("a", "UserPromptSubmit", 0), event("a", "PermissionRequest", 10), event("b", "UserPromptSubmit", 20), event("b", "Stop", 50), event("b", "SessionEnd", 1000)]
        _ = look(until: 9000, events) { $0 > 31 && $0 < 8000 ? [command(at: 30, cpu: $0 * 0.3)] : [] }
        #expect(asleep.first.map { $0 >= 8000 && $0 < 8320 } ?? false && asking.filter { $0 < 7000 }.count == 3485)
    }

    /// Nothing said that A's turn ended, and the server seems to be one that A waits for.
    @Test mutating func aServerDoesNotKeepAForgottenTurn() {
        let events = [event("a", "UserPromptSubmit", 0), event("b", "UserPromptSubmit", 100), event("b", "Stop", 200)]
        _ = look(until: 20_000, events) { $0 > 301 ? [command(at: 300, cpu: ($0 - 300) * 0.005, listens: true)] : [] }
        #expect(asleep.count > 5000)
    }

    /// A's turn ended and nothing said so. B goes on for hours.
    @Test mutating func aForgottenTurnDoesNotLiveOnTheWorkOfAnother() {
        share = 0.006
        let events = [event("a", "UserPromptSubmit", 0)] + stride(from: 100.0, to: 9000, by: 60).map { event("b", "PreModelRequest", $0) }
        let before = look(until: 3500, events), after = look(until: 3700, events)
        #expect(before["a"]?.state == .working && after["a"]?.state == .waitingForUser)
        #expect(after["b"]?.state == .working)
    }
}
