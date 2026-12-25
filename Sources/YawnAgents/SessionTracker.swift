import Foundation
import YawnCore

/// Turns hook events and running processes into sessions. Ages here never count time the Mac was asleep.
struct SessionTracker {
    /// Agents measured 0.00-0.11% of a CPU core when idle, and 0.25% or more while an answer streams in. But an open window of
    /// Claude Code takes 0.35-0.60% once it wrote a file in a git folder or shows the list of chats, see `AgentProcess.drew`.
    var busyAgent = 0.0018
    /// Below this, a command that listens on a port is a server waiting around, not a build or a test run.
    var busyServer = 0.1
    /// Below this, a command isn't doing anything at all.
    var busyCommand = 0.001
    /// Agents that don't tell when the user stops them in the middle of a turn.
    var silentAboutInterrupts: Set<AgentKind> = []
    /// Since when each agent's events should arrive. One that starts later and works must send some.
    var expected: [AgentKind: TimeInterval] = [:]
    /// Whether an agent without events may be at work, so the next look should come soon.
    private(set) var isUnsure = false
    /// Agents that clearly work and never sent an event.
    private(set) var unheard: Set<AgentKind> = []
    /// The commands of each process without events, by when both started.
    private var silentWork: [AgentKind: [TimeInterval: Set<TimeInterval>]] = [:]

    /// How hard a process works, averaged over about a minute, and since when it has been above or below a limit.
    private struct Load { var cpu, at: TimeInterval; var average = 0.0; var above, below: TimeInterval? }
    private struct Limit: Hashable { var pid: pid_t, share: Double }
    private var loads: [Limit: Load] = [:]
    /// The time of each command's last output, and when that was first seen.
    private var outputs: [pid_t: (time: TimeInterval?, seen: TimeInterval)] = [:]
    /// The same for `Command.steps`.
    private var steps: [pid_t: (count: UInt64, seen: TimeInterval)] = [:]
    /// Seconds awake at this look.
    private var now = 0.0
    private var lastBusy: [AgentKind: Moment] = [:]
    /// The session each command belongs to, by its process id. `left` is one that a closed session left running.
    private typealias Owner = (started: TimeInterval, session: String, left: Bool)
    private var owners: [pid_t: Owner] = [:]
    /// When each process with sessions last had news of one, and of which, also if that one has ended since.
    private var latest: [TimeInterval: (awake: TimeInterval, session: String)] = [:]
    /// The commands that counted at the last look, by session. One that was given up on is no longer in here.
    private var counted: [String: [AgentProcess.Command]] = [:]
    /// When a session's last command ended, and how many did since its last event (`after`).
    private var ended: [String: (at: Moment, after: TimeInterval, times: Int)] = [:]
    /// Since when a session's requests fail, if nothing has worked since.
    private var failing: [String: Moment] = [:]

    /// `hooked` are the agents whose hooks can be relied on. The events of others are ignored.
    mutating func sessions(events: [AgentEvent], processes: [AgentProcess], hooked: Set<AgentKind>, clock: Clock) -> [AgentSession] {
        measure(processes, clock)
        struct Live {
            var session: AgentSession, events: [AgentEvent], last: AgentEvent, state: State, process: AgentProcess?
            /// The last event that comes before the commands it leads to. The others may come while one runs.
            var asked: TimeInterval
        }
        let late: Set = ["ModelRequestDone", "ReviewRequestDone", "CompactionDone", "SubagentStop", "RequestReminder", "OpenQuestion"]
        var live: [Live] = [], finished: [AgentSession] = [], covered: Set<pid_t> = [], left: [(session: AgentSession, last: AgentEvent, process: AgentProcess)] = []
        let usable = events.filter { hooked.contains($0.agent) && $0.boot == clock.boot }
        for (id, group) in Dictionary(grouping: usable, by: { "\($0.agent.rawValue)-\($0.session)" }) {
            let sorted = group.sorted { $0.awake < $1.awake }
            guard let last = sorted.last else { continue }
            let process = processes.first(where: last.isFrom)
            if let process {
                covered.insert(process.pid)
                if last.awake > latest[process.started]?.awake ?? 0 { latest[process.started] = (last.awake, id) }
            }
            var state = Self.replay(sorted)
            // The user may have taken that message back. Claude draws every second while it works.
            if state?.unannounced == true, let drew = process?.drew, clock.now.time - drew >= 15, state.map({ clock.age(of: $0.since) >= 15 }) == true {
                state?.working = false; state?.over = true
            }
            // Its program or chat has ended. A script may start the next one in a moment, so the usual wait goes on. Not if
            // it crashed in the middle of a turn. An hour is longer than anyone's wait.
            guard let state, process != nil || last.pid == nil else {
                if let left = state.map({ $0.over ? $0.since : nil }) ?? last.leftSince, clock.age(of: left) < 3600 {
                    finished.append(AgentSession(id: id, agent: last.agent, state: .waitingForUser, since: clock.date(of: left), hasEnded: true))
                } else if let process, last.agent == .claude {
                    left.append((AgentSession(id: id, agent: last.agent, state: .waitingForUser, since: clock.date(of: last.moment)), last, process))
                }
                continue
            }
            // Without internet, Codex tries again every minute and never gives up, and Claude's `/loop` begins one turn after
            // another. The wait must not start again each time.
            failing[id] = failing[id] ?? sorted.last { ["ModelRequestFailed", "StopFailure"].contains($0.event) }?.moment      // the next try may be there already
            let worked = sorted.last { !Self.isAnotherTry($0, sorted) }?.awake ?? 0
            if failing[id].map({ $0.awake < worked }) ?? true { failing[id] = ["ModelRequestFailed", "StopFailure"].contains(last.event) ? last.moment : nil }
            let since = state.working ? state.since : failing[id] ?? state.since
            live.append(Live(session: AgentSession(id: id, agent: last.agent, state: state.working ? .working : .waitingForUser, since: clock.date(of: since),
                                                   runs: Self.runs(in: sorted, clock).map(Date.init(timeIntervalSince1970:))),
                             events: sorted, last: last, state: state, process: process,
                             asked: (sorted.last { !late.contains($0.event) } ?? last).awake))
        }

        // What Claude left running goes on after `/clear`, `/resume` and `/branch`. The new chat sends nothing before its first prompt,
        // and what a subagent that was stopped since did there is no news, see `withoutStopped`.
        for (session, last, process) in left where !usable.contains(where: { $0.awake > last.awake && $0.isFrom(process) }) {
            var session = session
            let silent = clock.age(of: last.moment)
            session.runningCommands = worthwhile(process, silent: silent, unfinishedSince: nil, shared: false).count + (silent < 3600 ? last.tasks ?? 0 : 0)
            if session.runningCommands > 0 { finished.append(session) }
        }

        // One Codex process can hold many sessions, and nothing says which of them started a command or is busy.
        var newest: [pid_t: String] = [:], owned: [pid_t: Owner] = [:]
        for (pid, together) in Dictionary(grouping: live.filter { $0.process != nil }, by: { $0.process!.pid }) {
            newest[pid] = together.max { $0.last.awake < $1.last.awake }!.session.id
            for command in together[0].process!.commands {
                /// The one that was active last most likely started it, but only one in the middle of a turn can. One that
                /// asks comes second: a question that goes away unanswered is worse than one that stays a little longer.
                func sign(_ item: Live) -> (Int, TimeInterval) {
                    let before = item.events.filter { $0.awake < command.started }
                    guard let last = before.last, let state = Self.replay(before), !state.over else { return (0, item.last.awake) }
                    // A newer event of the same kind may already have replaced the one that answered a question.
                    return (state.question == nil || item.state.question == nil ? 2 : 1, last.awake)
                }
                let known = owners[command.pid].flatMap { $0.started == command.started ? $0 : nil }
                if let known, together.contains(where: { $0.session.id == known.session }) { owned[command.pid] = known }
                else { owned[command.pid] = (command.started, known == nil ? together.max { sign($0) < sign($1) }!.session.id : newest[pid]!, known != nil) }
            }
        }
        owners = owned
        live = live.map { item in
            var item = item
            let commands = item.process?.commands ?? []
            item.process?.commands = commands.compactMap { command in
                var command = command
                let owner = owned[command.pid]!
                if owner.left { command.started = 0 }       // so it answers no question, and no turn waits for it
                return owner.session == item.session.id ? command : nil
            }
            return item
        }

        var sessions: [AgentSession] = [], counting: [String: [AgentProcess.Command]] = [:]
        defer {
            counted = counting
            ended = ended.filter { id, _ in live.contains { $0.session.id == id } }
            failing = failing.filter { id, _ in live.contains { $0.session.id == id } }
        }
        for item in live {
            var session = item.session, silent = clock.age(of: item.last.moment), last = item.last.moment
            var running: Int?
            // The user's own hooks for the end of a turn start just before Yawn's. One may run all the tests for minutes.
            let afterReply = (item.state.reply ?? 1) - 1
            if let process = item.process {
                // The turn that waits for it may also be one of the others here.
                let others = live.filter { $0.process?.pid == process.pid }, since = others.filter { !$0.state.over }.map(\.asked).min()
                let commands = worthwhile(process, silent: silent, unfinishedSince: since, shared: others.count > 1)
                running = commands.count
                counting[session.id] = item.state.shells == 0 ? commands.filter { $0.started > afterReply } : commands
                noteEnds(of: process, session.id, item.state, item.asked, clock)
            }
            if let shells = item.state.shells {     // Claude knows if a child isn't a command
                // But not what comes later: another Stop hook, or `/goal`, can send it back to work without a new prompt.
                let later = item.process?.commands.count { $0.started > afterReply } ?? 0
                // If its process is unknown, nothing shows whether they still do anything.
                running = min(shells + later, running ?? (silent < 3 * 3600 ? shells : 0))
            }
            let approved = item.process?.commands.contains(where: item.state.isApproved) ?? false
            // A subagent in the background that waits for an answer is one of them, but does nothing.
            let asking = approved ? 0 : item.state.open(clock).keys.count { !["", "?"].contains($0) && !item.state.tools.contains($0) }
            session.runningCommands = (running ?? 0) + max(0, (item.state.tasks ?? 0) - asking)
            // No answer takes this long, so its end got lost.
            session.runningCommands += item.state.thinking.values.count { clock.age(of: $0) < 1800 }
            if item.state.open(clock).isEmpty, !item.state.questions.isEmpty, !approved { session.state = .working }
            // On a network that swallows everything a turn fails so late that the loop's next one begins at once, faster than any user
            // could write. After two such turns only one that gets through counts. Without a loop it is the user, who tries again at
            // once or wrote this one while the last was still running.
            if item.last.event == "UserPromptSubmit", let first = failing[session.id], item.events.contains(where: { $0.event == "Stop" && $0.goesOn == true }),
               item.events.contains(where: { $0.event == "StopFailure" && $0.awake > first.awake && item.last.awake - $0.awake < 2 }) {
                session.state = .waitingForUser; session.since = clock.date(of: first)
            }
            // The wait may be over by the time a second long answer breaks off, and Codex asks again a few seconds later.
            if item.last.event == "ModelRequestFailed", silent < 5, let first = failing[session.id], first.awake < item.last.awake { session.state = .working }
            if let asked = item.state.open(clock).values.min(by: { $0.awake < $1.awake }), !approved {
                session.question = AgentQuestion(session: session.id, agent: session.agent, asked: asked.awake, pid: item.last.pid, started: item.last.started)
            }
            if session.question == nil, let asked = item.state.later {
                session.question = AgentQuestion(session: session.id, agent: session.agent, asked: asked.awake, pid: item.last.pid, started: item.last.started)
            }
            if running ?? 0 == 0, let ended = ended[session.id] {
                if item.state.over {        // Claude goes on by itself then, or the user looks at the result
                    if ended.at.awake > item.state.since.awake { session.since = clock.date(of: ended.at); silent = min(silent, clock.age(of: ended.at)) }
                } else if ended.after == item.asked, ended.times <= 30 {
                    if clock.age(of: ended.at) < 10 {
                        // The agent waited for it or hears of it, and its next event is about to come.
                        session.state = .working; session.since = clock.date(of: ended.at)
                        sessions.append(session)
                        continue
                    }
                    last = ended.at
                }
            }
            // Some requests never end, and an agent that shows it is busy uses enough of a CPU to look like it for good.
            if running ?? 0 == 0, session.state == .working, session.question == nil, min(silent, clock.age(of: last)) > 3 * 3600 { continue }
            let patience = item.state.reviewed || item.state.shortens || item.state.unannounced ? 600 : item.state.tools.isEmpty ? patience(session.agent) : 3600     // an MCP tool that may be running is just as quiet
            // Work in a shared process counts for the session that was active last, or a forgotten turn would hold the Mac for as long.
            // That one may have been closed, which doesn't make it the work of another. A session's own news can be gone, see `withoutStopped`.
            if running ?? 0 == 0, item.process.map({ process in
                latest[process.started].map { $0.session != session.id && item.last.awake < $0.awake } ?? false || quietTime(process.pid, busyAgent) > patience }) ?? true {
                // A question stays, or its answer would be noticed late and the closed Mac might be asleep by then. A day is enough, and only while its agent runs.
                if min(silent, clock.age(of: last)) > (session.question == nil || item.process == nil ? 2 : 24) * 3600,
                   session.runs.isEmpty || item.process == nil { continue }     // a planned run may be days away
                // No event ever came to say the turn ended: Claude has none for some cases, and hooks can fail.
                if silent > patience {
                    session.runningCommands = 0
                    if session.state == .working { session.state = .waitingForUser; session.since = clock.date(of: last) }
                }
            }
            sessions.append(session)
        }
        isUnsure = false
        for agent in AgentKind.allCases {
            // Also when hooks are installed: they may be blocked, or the agent may use another settings folder.
            // A doorman is never at work, and asking for news every 2 seconds is enough to look like it.
            let unknown = processes.filter { $0.agent == agent && $0.role != .doorman && !covered.contains($0.pid) && !covered.contains($0.parent) }
            // If Codex's server tells what it does, its windows are only busy with drawing that and what the user types. Not one
            // from before Yawn was connected, whose chat may tell nothing.
            let told = processes.contains { $0.agent == agent && $0.role == .server && covered.contains($0.pid) }
            let drawing = unknown.filter { told && $0.role == .window && $0.started > expected[agent] ?? .infinity }.map(\.pid)
            if let guess = guess(agent, unknown, drawing: Set(drawing), clock) { sessions.append(guess) }
            lookForSilentWork(agent, unknown.filter { one in one.role != .hand && !processes.contains { $0.pid == one.parent } })
        }
        return (sessions + finished).sorted { $0.id < $1.id }
    }

    /// `over` is whether the turn has ended, as opposed to waiting for an answer in the middle of it.
    private struct State {
        var working = true, over = false
        var since: Moment
        var tasks: Int? = nil, shells: Int? = nil
        /// Whether subagents were among them. `tasks` no longer counts those that are over by now, see `withoutStopped`.
        var hadSubagents = false
        /// When the chat itself last said that its turn is over. It may go on without a new prompt.
        var reply: TimeInterval?
        /// Open questions by who asks: a subagent's id, or "" for the chat itself.
        var questions: [String: Moment] = [:]
        /// A question that Codex doesn't wait for. Only a prompt answers it.
        var later: Moment?
        /// Who asked for an MCP tool. Nothing says when one is approved, so it may well be running.
        var tools: Set<String> = []
        /// Whose question Codex may answer itself. It asks another model first, and doesn't say who has to decide.
        var unsure: Set<String> = []
        /// Codex's reviewer got an answer, which may have been its last. If not, a command follows, or the next request.
        var reviewed = false
        /// Nothing but the end of the turn before says that this one began.
        var unannounced = false
        /// The user asked Claude to make the chat shorter. Nothing says when that fails or is stopped.
        var shortens = false
        /// Since when each of Codex's subagents waits for the model. They go on when the chat's turn is over, and Codex sends no list.
        var thinking: [String: Moment] = [:]
        /// When each subagent that is still there started or last finished a step, and when the chat itself did.
        var steps: [String: TimeInterval] = [:]

        /// The questions somebody has to answer. Codex's own answer takes a few seconds.
        func open(_ clock: Clock) -> [String: Moment] { questions.filter { !unsure.contains($0.key) || clock.age(of: $0.value) >= 20 } }

        var question: (by: String, asked: Moment)? { questions.min { $0.value.awake < $1.value.awake }.map { ($0.key, $0.value) } }

        /// Nothing says when a command is approved, but then it starts. So may one of a subagent, but that is gone at the
        /// subagent's next step. The chat itself only counts if it goes on while a subagent asks.
        func isApproved(by command: AgentProcess.Command) -> Bool {
            guard let (by, asked) = question, command.started > asked.awake else { return false }
            return steps.allSatisfy { $0.key == by || $0.value > command.started || $0.key == "" && $0.value < asked.awake }
        }
    }

    /// Whether an event says no more than that an agent tries again, or gave up again.
    private static func isAnotherTry(_ event: AgentEvent, _ events: [AgentEvent]) -> Bool {
        switch event.event {
        case "PreModelRequest", "ModelRequestFailed", "StopFailure", "IdleReminder": return true
        case "UserPromptSubmit" where event.agent == .claude:
            // Claude doesn't say who wrote it. It was the user if nothing else could begin a turn when the last one ended, and
            // none was begun since that could have changed that. After half an hour no wait is left that could start again.
            let isByUser = events.contains { stop in
                stop.event == "Stop" && stop.goesOn == false && (stop.pid, stop.started) == (event.pid, event.started)
                    && !events.contains { $0.event == "PostToolBatch" && $0.awake > stop.awake }
            }
            return !isByUser && !events.contains { $0.event == "StopFailure" && $0.awake < event.awake - 1800 }
        default: return false
        }
    }

    /// What was planned when a session's last turn ended, and the end of a used-up limit that it waits for. Not if its agent is
    /// another one by now or that is long over.
    static func runs(in events: [AgentEvent], _ clock: Clock) -> [TimeInterval] {
        guard let last = events.max(by: { $0.awake < $1.awake }) else { return [] }
        func latest(_ name: String) -> AgentEvent? {
            events.last { $0.event == name && $0.by == nil && ($0.pid == nil || last.pid == nil || ($0.pid, $0.started) == (last.pid, last.started)) }
        }
        let stop = latest("Stop"), failure = latest("StopFailure")
        // A turn that ended well since then shows that the limit is gone, and one that the user stopped that nothing waits.
        let over = max(stop?.awake ?? 0, latest("Interrupt")?.awake ?? 0), waits = failure.map { $0.awake > over } ?? false
        var runs = stop?.runs ?? []
        if waits, let end = failure?.limitEnds, end < clock.now.time + 86_400 { runs.append(end) }
        if waits { runs += failure?.runs ?? [] }
        // A workflow waits for the end of the limit too. It is only in the chat's list as long as it is there, and an agent of it that goes on
        // says so. After another subagent that failed, the chat hears of it, and its next answer comes without one in the list.
        let left = max(latest("Interrupt")?.awake ?? 0, stop.map { $0.tasks == 0 ? $0.awake : 0 } ?? 0)
        runs += Set(events.compactMap { e in
            guard e.event == "StopFailure", let by = e.by, let end = e.limitEnds, end < clock.now.time + 86_400, e.awake > left, (e.pid, e.started) == (last.pid, last.started),
                  !events.contains(where: { $0.by == by && $0.awake > e.awake }) else { return nil }
            return end
        })
        return runs.filter { $0 > clock.now.time - 3600 }
    }

    static func turnIsOpen(_ events: [AgentEvent]) -> Bool { replay(events.sorted { $0.awake < $1.awake }).map { !$0.over } ?? false }

    /// What a session's events add up to. Nil when it has ended.
    private static func replay(_ all: [AgentEvent]) -> State? {
        // An agent that was killed left its events behind, and the chat may go on in a new process. Not every event has one.
        let last = all.last!, events = all.filter { $0.pid == nil || last.pid == nil || ($0.pid, $0.started) == (last.pid, last.started) }
        var working: Bool?, turnOver = false, now = State(since: events[0].moment)
        // Whether the chat's own turn goes on, which ends by itself, which one the user started, and which ended last. Only for Codex.
        var isAnswering = false, hasEnded = false, prompted: String?, ended: String?, begun: AgentEvent?
        func set(_ state: Bool?, _ e: AgentEvent) { working = state; now.since = e.moment; now.tasks = e.tasks; now.shells = e.shells; now.hadSubagents = e.subagents != nil }
        for e in events {
            let by = e.by ?? ""
            if e.by == nil { now.unannounced = false }
            let thought = now.thinking[by] != nil
            if e.by != nil { now.thinking[by] = e.event == "PreModelRequest" ? e.moment : nil }
            /// Whoever goes on got its answer. Nobody knows whose question a reminder alone was about ("?").
            func answered() { now.questions[by] = nil; now.questions["?"] = nil; now.tools.remove(by); now.unsure.remove(by) }
            switch e.event {
            case "UserPromptSubmit" where e.by == nil:
                set(true, e); turnOver = false; answered(); prompted = e.turn; begun = e; now.later = nil
            // The news that a subagent is done begins a turn in the same moment in which Esc ends the one before. Either may come first.
            case "Interrupt" where e.agent == .claude && e.turn != nil && e.turn != begun?.turn && begun.map { e.awake - $0.awake < 0.5 } ?? false: break
            case "OpenQuestion":
                now.later = e.moment; if working == nil { set(true, e) }
            case "PostToolBatch", "PreModelRequest", "UserPromptSubmit", "SubagentStart":
                // With `/goal`, Codex starts the next turn itself, without a prompt.
                if e.by == nil, let turn = e.turn, let ended, turn != ended { turnOver = false }
                if working == true { now.tasks = nil; now.shells = nil } else { set(true, e) }
                if e.by == nil, e.event == "PostToolBatch" { turnOver = false }     // it was sent back to work, see `reply`
                answered()
                // It still counts as work, in case it goes on. But no command is its own until it takes another step.
                now.steps[by] = e.handedOver == true ? nil : e.awake
            // `/compact` has no prompt, and SubagentStop says when it is done. In a turn, Claude does the same by itself and goes on.
            case "PreCompact" where working != true:
                set(true, e); turnOver = true; answered()
            case "Stop" where e.by == nil, "StopFailure" where e.by == nil, "Interrupt":
                set(false, e); turnOver = true; now.reply = e.awake; answered(); isAnswering = false; ended = e.turn
                if e.event == "Interrupt" { now.later = nil }
                if e.begins == true { working = true; turnOver = false; now.unannounced = true }
                if e.tasks ?? (e.event == "Interrupt" ? 0 : 1) == 0 { now.questions = [:]; now.tools = []; now.steps = [:] }      // no subagent is left
            // PreToolUse is only installed for Codex's questions. A failed request may be tried again.
            case "PermissionRequest", "PreToolUse":
                answered(); set(!now.tools.isEmpty, e); now.questions[by] = e.moment
                if e.agent == .codex, e.event == "PermissionRequest" { now.unsure.insert(by) }
            case "ModelRequestFailed":
                set(false, e); answered()
                if e.by == nil { isAnswering = false }
            case "ToolRequest":
                set(true, e); now.questions[by] = e.moment; now.tools.insert(by)
                if e.agent == .codex { now.unsure.insert(by) }
            case "RequestReminder" where !now.questions.isEmpty: break
            case "Notification", "RequestReminder", "IdleReminder":   // late reminders of a wait that usually started earlier
                guard working != false else { break }
                set(false, e); answered()
                if e.event != "IdleReminder" { now.questions[e.event == "RequestReminder" ? "?" : by] = e.moment }
            // 3 minutes after the user looked away, Claude writes a short summary of the chat. That ends like a subagent, but none is left.
            case "SubagentStop" where working == false && turnOver && now.tasks == 0 && !now.hadSubagents: break
            case "SubagentStop", "Stop", "StopFailure":
                if e.by != nil, working != nil {
                    // It worked until now, but its own events are gone. What is left may be an old reminder of its question.
                    let waits = working == false && now.questions.isEmpty
                    answered(); now.steps[by] = nil
                    if waits { set(false, e) } else { working = true }
                }
                // It may have been the last one to work while a question is open or after the turn.
                if working == true, turnOver { set(false, e) }
                else if working == true, !now.questions.isEmpty, now.tools.isEmpty { set(false, e); now.shells = nil }   // an approved command isn't among them
            // In a turn, Codex goes on at once after it shortened the chat. Without one, the user asked for just that.
            case "CompactionDone" where e.by == nil && !isAnswering && e.turn != prompted:
                set(false, e); turnOver = true; ended = ""      // whatever comes next is new
            case "ModelRequestDone", "ReviewRequestDone", "CompactionDone":   // mostly matters for work that went on after the turn
                // Codex was at work when Yawn was approved, and the start of this answer got lost. If it was the last one, Stop comes at once.
                if working == nil, !hasEnded, e.event != "CompactionDone" { set(true, e) }
                if e.by == nil, e.event == "ModelRequestDone" { isAnswering = true }
                if turnOver, working == true || thought { set(false, e) }
            case "SessionEnd":
                set(nil, e); hasEnded = true; now.later = nil; now.questions = [:]; now.tools = []; now.steps = [:]
            default: break
            }
        }
        guard let working else { return nil }
        now.working = working; now.over = turnOver && !working
        now.shortens = working && turnOver && last.event == "PreCompact"
        now.reviewed = last.event == "ReviewRequestDone" && !isAnswering && now.steps.keys.allSatisfy(\.isEmpty)
        return now
    }

    /// Without events: working while a command runs or the agent has been busy for 3 minutes, then waiting.
    private mutating func guess(_ agent: AgentKind, _ processes: [AgentProcess], drawing: Set<pid_t>, _ clock: Clock) -> AgentSession? {
        guard !processes.isEmpty else { lastBusy[agent] = nil; return nil }
        let commands = processes.reduce(0) { $0 + worthwhile($1, silent: .infinity, unfinishedSince: nil, shared: false).count }
        let busy = processes.contains { one in
            guard !drawing.contains(one.pid), let above = loads[Limit(pid: one.pid, share: busyAgent)]?.above else { return false }
            isUnsure = true
            return clock.now.awake - above >= 180
        }
        if commands > 0 || busy { lastBusy[agent] = clock.now }
        guard let last = lastBusy[agent] else { return nil }
        let working = last == clock.now
        return AgentSession(id: AgentSession.guess(agent), agent: agent, state: working ? .working : .waitingForUser,
                            // Working has no known start, and a changing one would look like news every time.
                            since: working ? Date(timeIntervalSince1970: processes[0].started) : clock.date(of: last), runningCommands: commands)
    }

    /// Only an agent in the middle of a turn runs commands while it is busy itself, and each turn begins with an event. Three
    /// commands in each of two agents are enough. One could be in a project whose settings turn hooks off. All of Codex's
    /// chats are often in one process, so there many commands over half an hour are enough too.
    private mutating func lookForSilentWork(_ agent: AgentKind, _ processes: [AgentProcess]) {
        guard let expected = expected[agent] else { silentWork[agent] = nil; unheard.remove(agent); return }
        for process in processes where !process.hasOwnSettings && process.started > expected + 60 && loads[Limit(pid: process.pid, share: busyAgent)]?.above != nil {
            silentWork[agent, default: [:]][process.started, default: []].formUnion(process.commands.map(\.started))
        }
        let work = silentWork[agent, default: [:]].filter { $0.key > expected + 60 }.values     // the agent may have been updated since
        let isEnough = work.count { $0.count >= 3 } >= 2 || agent == .codex && work.contains { $0.count >= 20 && $0.max()! - $0.min()! >= 1800 }
        if isEnough { unheard.insert(agent) } else { unheard.remove(agent) }
    }

    /// Commands worth staying awake for. `silent` is how long ago the session's last event was, and
    /// `unfinishedSince` when that was if its turn isn't over. If the process is `shared`, nobody knows whose they are.
    private func worthwhile(_ process: AgentProcess, silent: TimeInterval, unfinishedSince: TimeInterval?, shared: Bool) -> [AgentProcess.Command] {
        process.commands.filter { command in
            let lastOutput = outputs[command.pid].map { now - $0.seen } ?? 0
            let quiet = min(quietTime(command.pid, busyCommand), lastOutput)
            // Started after the last event of such a turn, so the agent is waiting for it. Only one that hangs is this quiet.
            if let unfinishedSince, command.started > unfinishedSince, !(shared && command.listens) { return quiet < 3 * 3600 }
            // Left running in the background: a server nobody uses, or something like `tail -f`.
            if command.listens, quietTime(command.pid, busyServer) >= 300 { return false }
            // Or a watcher that looks for changed files all day, which takes more than `busyCommand`.
            // What Codex's commands print goes into a pipe, where nobody sees it, so there one that only prints counts as still too.
            // Without events nobody knows whether the agent waits for it.
            let still = silent == .infinity || command.isConnected ? 0 : steps[command.pid].map { now - $0.seen } ?? 0
            return min(silent, max(quiet, min(quietTime(command.pid, busyServer), lastOutput, still))) < 3600
        }
    }

    /// After a reply, only what was started before it makes Yawn wait again, or what ran for a minute. Other things that an
    /// idle agent starts now and then would otherwise keep the Mac awake forever.
    private mutating func noteEnds(of process: AgentProcess, _ session: String, _ state: State, _ asked: TimeInterval, _ clock: Clock) {
        let gone = counted[session, default: []].filter { old in !process.commands.contains { $0.pid == old.pid && $0.started == old.started } }
        guard gone.contains(where: { !state.over || $0.started <= state.since.awake || now - $0.started > 60 }) else { return }
        ended[session] = (clock.now, asked, ended[session].map { $0.after == asked ? $0.times + 1 : 1 } ?? 1)
    }

    /// How long an unfinished turn in which nothing happens still counts. A request to the model can take 10 minutes to answer.
    private func patience(_ agent: AgentKind) -> TimeInterval { silentAboutInterrupts.contains(agent) ? 900 : 3600 }

    /// For how long a process has stayed below a limit.
    private func quietTime(_ pid: pid_t, _ share: Double) -> TimeInterval {
        loads[Limit(pid: pid, share: share)]?.below.map { now - $0 } ?? 0
    }

    private mutating func measure(_ processes: [AgentProcess], _ clock: Clock) {
        now = clock.now.awake
        let commands = processes.flatMap(\.commands)
        /// Claude Codes that rest, however busy they look. The list of chats draws once a minute, one that works every second.
        let still = Set(processes.filter { $0.drew.map { clock.now.time - $0 >= 15 } ?? false }.map(\.pid))
        // An agent seen for the first time may have been idle for hours before Yawn was opened. It gets 5 minutes to
        // show that it works, or each start of Yawn would give an old turn another hour.
        let all = processes.map { ($0.pid, $0.cpu, busyAgent, now - patience($0.agent) + 300) }
            + commands.flatMap { [($0.pid, $0.cpu, busyServer, now), ($0.pid, $0.cpu, busyCommand, now)] }
        var next: [Limit: Load] = [:]
        for (pid, cpu, share, quietSince) in all {
            let limit = Limit(pid: pid, share: share)
            var load = loads[limit] ?? Load(cpu: cpu, at: now, below: quietSince)
            let passed = now - load.at
            if passed > 0 {
                let keep = exp(-passed / 60)
                load.average = load.average * keep + max(0, cpu - load.cpu) / passed * (1 - keep)
                load.cpu = cpu; load.at = now
                if load.average > share, share != busyAgent || !still.contains(pid) { load.above = load.above ?? load.at; load.below = nil }
                else { load.below = load.below ?? load.at; load.above = nil }
            }
            next[limit] = load
        }
        loads = next
        latest = latest.filter { started, _ in processes.contains { $0.started == started } }
        outputs = Dictionary(commands.map { command in
            (command.pid, outputs[command.pid].flatMap { $0.time == command.output ? $0 : nil } ?? (command.output, now))
        }, uniquingKeysWith: { $1 })
        steps = Dictionary(commands.map { command in
            (command.pid, steps[command.pid].flatMap { $0.count == command.steps ? $0 : nil } ?? (command.steps, now))
        }, uniquingKeysWith: { $1 })
    }
}
