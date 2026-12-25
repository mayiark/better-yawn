import Foundation
import Testing
import YawnCore
@testable import YawnAgents

private func clock(_ awake: Double) -> Clock { Clock(now: Moment(time: 1_800_000_000 + awake, total: 5000 + awake, awake: 5000 + awake), boot: "b") }
private func event(_ name: String, _ at: Double, pid: pid_t? = 7, session: String = "s", by: String? = nil, tasks: Int? = nil, runs: [Double]? = nil,
                   limitEnds: Double? = nil) -> AgentEvent {
    let now = clock(at).now
    return AgentEvent(agent: .claude, session: session, event: name, time: now.time, total: now.total, awake: now.awake, boot: "b",
                      pid: pid, started: pid.map(Double.init), by: by, tasks: tasks, runs: runs, limitEnds: limitEnds)
}
private let claude = AgentProcess(agent: .claude, pid: 7, parent: 0, started: 7, cpu: 0, commands: [])
/// In 40 hours.
private let later = 1_800_000_000 + 40 * 3600.0

@Suite struct PlannedRunTests {
    private func look(_ events: [AgentEvent], _ processes: [AgentProcess] = [claude], at time: Double) -> [AgentSession] {
        var tracker = SessionTracker()
        _ = tracker.sessions(events: events, processes: processes, hooked: [.claude], clock: clock(time - 4000))
        return tracker.sessions(events: events, processes: processes, hooked: [.claude], clock: clock(time))
    }

    @Test func theLastTurnSaysWhatIsPlanned() {
        let turn = [event("UserPromptSubmit", 10), event("Stop", 20, runs: [later])]
        let session = look(turn, at: 30).first
        #expect(session?.runs == [Date(timeIntervalSince1970: later)])
        #expect(look([event("Stop", 20, runs: [])], at: 30).first?.runs == [])
        #expect(look([event("Stop", 20)], at: 30).first?.runs == [])
        // The next turn hasn't ended, or was stopped, and nothing says that a plan is gone.
        #expect(look(turn + [event("SubagentStop", 25, by: "x"), event("Interrupt", 40)], at: 50).first?.runs.count == 1)
    }

    /// Claude Code only lists its plans when a turn ends normally. Without this, Yawn would wait for a run that is over already.
    @Test func aRunThatHasBegunIsNoPlanAnyMore() {
        let run = 1_800_000_000 + 300.0, next = run + 1800
        let turns = [event("Stop", 20, runs: [run, next]), event("UserPromptSubmit", 300.4)]
        #expect(look([turns[0]], at: 310).map(\.runs.count) == [2], "it is only late")
        for last in ["PermissionRequest", "Interrupt"] {
            let session = look(turns + [event(last, 310)], at: 320).first
            #expect(session?.runs == [Date(timeIntervalSince1970: next)] && session?.state == .waitingForUser)
        }
        // The user wrote something before the time of the run, so that still comes.
        #expect(look([turns[0], event("UserPromptSubmit", 200), event("Interrupt", 210)], at: 220).map(\.runs.count) == [2])
    }

    /// `/compact` between two runs is work of its own, and says nothing about what is planned.
    @Test func shorteningTheChatKeepsThePlan() {
        var events = [event("UserPromptSubmit", 10), event("Stop", 20, runs: [later]), event("PreCompact", 1000)]
        #expect(look(events, at: 1100).map(\.state) == [.working] && look(events, at: 1100).first?.runs.count == 1)
        events.append(event("SubagentStop", 1200, by: "x"))
        #expect(look(events, at: 1300).map(\.state) == [.waitingForUser] && look(events, at: 1300).first?.runs.count == 1)
        #expect(look(events, at: 30 * 3600).first?.runs.count == 1)
    }

    /// The Mac may be used all day while a chat waits for the next morning.
    @Test func aChatThatWaitsForALateRunIsKept() {
        let day = 30 * 3600.0, turn = [event("UserPromptSubmit", 10), event("Stop", 20, runs: [later])]
        #expect(look(turn, at: day).map(\.runs.count) == [1] && look(turn, at: day).map(\.state) == [.waitingForUser])
        #expect(look([turn[0], event("Stop", 20, runs: [])], at: day).isEmpty)
        #expect(look(turn, at: 42 * 3600).isEmpty, "nothing came")
        #expect(look(turn, [], at: day).isEmpty, "Claude Code is gone")
        #expect(look(turn + [event("SessionEnd", 60)], at: day).isEmpty)
        #expect(look([event("Stop", 20, pid: nil, runs: [later])], at: day).isEmpty, "nobody knows whether it is still there")
    }

    @Test func plansOfAnEarlierClaudeCodeAreGone() {
        let events = [event("Stop", 20, pid: 6, runs: [later]), event("UserPromptSubmit", 30), event("Interrupt", 40)]
        #expect(look(events, at: 50).map(\.runs) == [[]])
    }

    /// Claude Code waits for the end of a used-up limit.
    @Test func aUsedUpLimitIsPlannedToo() {
        let end = 1_800_000_000 + 4 * 3600.0, failed = [event("UserPromptSubmit", 10), event("StopFailure", 20, limitEnds: end)]
        let ends = [Date(timeIntervalSince1970: end)]
        #expect(look(failed, at: 30).map(\.runs) == [ends] && look(failed, at: 30).map(\.state) == [.waitingForUser])
        #expect(look(failed, at: 3 * 3600).map(\.runs) == [ends])
        #expect(look(failed, at: 3 * 3600).first?.since == look(failed, at: 30).first?.since, "the usual wait doesn't start again")
        #expect(look([event("Stop", 5, runs: [later])] + failed, at: 30).first?.runs.count == 2, "beside a loop")
        #expect(look([event("StopFailure", 20)], at: 30).map(\.runs) == [[]], "another error")
        // It went on, or the user did.
        #expect(look(failed + [event("Stop", 40, runs: [])], at: 50).map(\.runs) == [[]])
        #expect(look(failed + [event("UserPromptSubmit", 30), event("Interrupt", 40)], at: 50).map(\.runs) == [[]])
        // A new try that hits it again has a file of its own kind only once, with the new time.
        #expect(look([event("UserPromptSubmit", 30), event("StopFailure", 31, limitEnds: end)], at: 50).map(\.runs) == [ends])
        #expect(look(failed, [], at: 7 * 3600).isEmpty, "Claude Code is gone")
        #expect(look([event("StopFailure", 20, pid: 6, limitEnds: end), event("UserPromptSubmit", 30)], at: 50).map(\.runs) == [[]])
        #expect(look([event("StopFailure", 20, limitEnds: 1e300)], at: 30).map(\.runs) == [[]])
    }

    /// Its agents wait and go on by themselves, while the chat rests. Seen with 2.1.355: nothing but these events says so.
    @Test func aWorkflowThatWaitsForTheEndOfALimitIsPlannedToo() {
        let end = 1_800_000_000 + 4 * 3600.0, ends = [Date(timeIntervalSince1970: end)]
        let begun = [event("UserPromptSubmit", 10), event("Stop", 20, tasks: 1, runs: [])]
        let failed = begun + [event("StopFailure", 60, by: "a", limitEnds: end), event("StopFailure", 61, by: "b", limitEnds: end)]
        #expect(look(failed, at: 70).map(\.runs) == [ends] && look(failed, at: 70).map(\.state) == [.waitingForUser])
        #expect(look(failed, at: 3 * 3600).map(\.runs) == [ends])
        #expect(look(failed + [event("PostToolBatch", 80, by: "a")], at: 90).map(\.runs) == [ends], "the other one still waits")
        #expect(look(failed + [event("PostToolBatch", 80, by: "a"), event("PostToolBatch", 80, by: "b")], at: 90).map(\.runs) == [[]], "they went on")
        // The chat answers with another model, or the user stopped the workflow.
        #expect(look([begun[0], failed[2], event("Stop", 100, tasks: 1, runs: [])], at: 110).map(\.runs) == [ends])
        #expect(look([begun[0], failed[2], event("Stop", 100, tasks: 0, runs: [])], at: 110).map(\.runs) == [[]])
        #expect(look(failed + [event("Interrupt", 100)], at: 110).map(\.runs) == [[]])
        #expect(look(failed, [], at: 110).flatMap(\.runs).isEmpty, "Claude Code is gone")
        #expect(look(begun + [event("StopFailure", 60, by: "a", limitEnds: end + 3 * 86_400)], at: 70).map(\.runs) == [[]], "too far away, it doesn't wait")
    }

    /// With `/goal`, Claude Code tries again by itself after an error.
    @Test func theNextTryOfAGoalIsPlannedToo() {
        let next = 1_800_000_000 + 400.0, failed = [event("UserPromptSubmit", 90), event("StopFailure", 100, runs: [next])]
        #expect(look(failed, at: 110).map(\.runs) == [[Date(timeIntervalSince1970: next)]] && look(failed, at: 110).map(\.state) == [.waitingForUser])
        #expect(look(failed + [event("Stop", 500, runs: [])], at: 510).map(\.runs) == [[]], "it worked")
        #expect(look(failed + [event("UserPromptSubmit", 200), event("Interrupt", 210)], at: 220).map(\.runs) == [[]], "the user stopped it")
        #expect(look(failed, [], at: 110).flatMap(\.runs).isEmpty, "Claude Code is gone")
    }

    @Test(arguments: [true, false]) func itsFilesStayAsLongAsClaudeCodeRuns(runs: Bool) throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "yawn-runs-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "claude_s_Stop.json")
        try JSONEncoder().encode(event("Stop", 20, runs: runs ? [later] : [])).write(to: file)
        #expect(AgentEvent.readAndTidy(folder, clock(30 * 3600), [claude]).count == 1)
        #expect(FileManager.default.fileExists(atPath: file.path) == runs)
        _ = AgentEvent.readAndTidy(folder, clock(30 * 3600), [])
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }
}

/// Without internet, Codex fails all the time, and Claude goes on in 40 minutes.
@Suite struct PlannedRunOfflineTests {
    /// Keeps one event of each kind, as the events folder does. The seconds in which a closed Mac would sleep.
    private func asleep(until end: Double, run: Double, _ events: [AgentEvent]) -> Set<Double> {
        var tracker = SessionTracker(), asleep: Set<Double> = []
        for now in stride(from: 22.0, through: end, by: 2) {
            var latest: [String: AgentEvent] = [:]
            for event in events where event.awake <= 5000 + now { latest["\(event.agent) \(event.event)"] = event }
            let sessions = tracker.sessions(events: Array(latest.values), processes: [claude, AgentProcess(agent: .codex, pid: 8, started: 8)],
                                            hooked: [.claude, .codex], clock: clock(now))
            #expect(sessions.first { $0.agent == .claude }?.runs.count == (now < run ? 1 : 0), "it stays planned until it begins")
            if case .allowSleep = decide(sessions: sessions, phoneSeen: nil, mac: MacState(), settings: YawnSettings(), now: Date(timeIntervalSince1970: clock(now).now.time)) { asleep.insert(now) }
        }
        return asleep
    }

    @Test func codexDoesNotKeepTheMacAwakeUntilClaudesNextRun() {
        let run = 2400.0
        let codex = ([("UserPromptSubmit", 31), ("ModelRequestDone", 39)] + stride(from: 40.0, to: 4000, by: 63).flatMap { [("PreModelRequest", $0), ("ModelRequestFailed", $0 + 3)] }).map {
            var one = event($0.0, $0.1, pid: 8, session: "c"); one.agent = .codex; return one
        }
        let claude = [event("UserPromptSubmit", 10), event("Stop", 20, runs: [1_800_000_000 + run]),
                      event("UserPromptSubmit", run), event("StopFailure", run + 190), event("IdleReminder", run + 250)]
        let times = asleep(until: 4000, run: run, codex + claude)
        #expect(times.min().map { (343...350).contains($0) } ?? false, "5 minutes after Codex's first failure")
        #expect(times.isDisjoint(with: stride(from: run, to: run + 490, by: 2)), "Claude's turn, and the wait after it")
        #expect(times.contains { $0 >= run + 490 && $0 < run + 500 }, "Codex adds nothing to it")
    }
}
