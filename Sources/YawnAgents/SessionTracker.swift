import Foundation
import YawnCore

/// Turns hook events and running processes into sessions. Ages here never count time the Mac was asleep.
struct SessionTracker {
    /// Agents measured 0.00-0.11% of a CPU core when idle, and 0.25% or more while an answer streams in.
    var busyAgent = 0.0018
    /// Below this, a command that listens on a port is a server waiting around, not a build or a test run.
    var busyServer = 0.1
    /// Below this, a command isn't doing anything at all.
    var busyCommand = 0.001

    /// How hard a process works, averaged over about a minute, and since when it has been above or below a limit.
    private struct Load { var cpu, at: TimeInterval; var average = 0.0; var above, below: TimeInterval? }
    private struct Limit: Hashable { var pid: pid_t, share: Double }
    private var loads: [Limit: Load] = [:]
    /// The time of each command's last output, and when that was first seen.
    private var outputs: [pid_t: (time: TimeInterval?, seen: TimeInterval)] = [:]
    /// Seconds awake at this look.
    private var now = 0.0
    private var lastBusy: [AgentKind: Moment] = [:]
    /// The commands that counted at the last look, by agent process. One that was given up on is no longer in here.
    private var counted: [pid_t: [AgentProcess.Command]] = [:]
    /// When a session's last command ended, and how many did since its last event (`after`).
    private var ended: [String: (at: Moment, after: TimeInterval, times: Int)] = [:]

    /// `hooked` are the agents whose hooks can be relied on. The events of others are ignored.
    mutating func sessions(events: [AgentEvent], processes: [AgentProcess], hooked: Set<AgentKind>, clock: Clock) -> [AgentSession] {
        measure(processes, clock)
        struct Live {
            var session: AgentSession, last: AgentEvent, state: State, process: AgentProcess?
            /// The last event that comes before the commands it leads to. The others may come while one runs.
            var asked: TimeInterval
        }
        let late: Set = ["ModelRequestDone", "SubagentStop", "RequestReminder"]
        var live: [Live] = [], covered: Set<pid_t> = []
        let usable = events.filter { hooked.contains($0.agent) && $0.boot == clock.boot }
        for (id, group) in Dictionary(grouping: usable, by: { "\($0.agent.rawValue)-\($0.session)" }) {
            let sorted = group.sorted { $0.awake < $1.awake }
            guard let last = sorted.last else { continue }
            let process = processes.first(where: last.isFrom)
            if let process { covered.insert(process.pid) }
            else if last.pid != nil { continue }   // the agent crashed or was closed
            guard let state = Self.replay(sorted) else { continue }
            live.append(Live(session: AgentSession(id: id, agent: last.agent, state: state.working ? .working : .waitingForUser, since: clock.date(of: state.since)),
                             last: last, state: state, process: process,
                             asked: (sorted.last { !late.contains($0.event) } ?? last).awake))
        }

        // One Codex process can hold many sessions. Its commands go to the one that was active last.
        var newest: [pid_t: Int] = [:]
        for (i, item) in live.enumerated() {
            if let pid = item.process?.pid, newest[pid].map({ live[$0].last.awake < item.last.awake }) ?? true { newest[pid] = i }
        }
        var sessions: [AgentSession] = [], counting: [pid_t: [AgentProcess.Command]] = [:]
        defer { counted = counting; ended = ended.filter { id, _ in live.contains { $0.session.id == id } } }
        for (i, item) in live.enumerated() {
            var session = item.session, silent = clock.age(of: item.last.moment)
            var running: Int?
            if let process = item.process {
                let commands = newest[process.pid] == i ? worthwhile(process, silent: silent, unfinishedSince: item.state.over ? nil : item.asked) : []
                running = commands.count
                if newest[process.pid] == i {
                    counting[process.pid] = item.state.shells == 0 ? [] : commands
                    noteEnds(of: process, item.session.id, item.state, item.asked, clock)
                }
            }
            if let shells = item.state.shells { running = min(shells, running ?? shells) }   // Claude knows if a child isn't a command
            session.runningCommands = (running ?? 0) + (item.state.tasks ?? 0)
            // Nothing says when a command is approved, but then it starts.
            func approved(_ asked: Moment) -> Bool { item.process.map { newest[$0.pid] == i && $0.commands.contains { $0.started > asked.awake } } ?? false }
            if let asked = item.state.question, !approved(asked) {
                session.question = AgentQuestion(session: session.id, agent: session.agent, asked: asked.awake, pid: item.last.pid, started: item.last.started)
            }
            if running ?? 0 == 0, let ended = ended[session.id] {
                if item.state.over {        // Claude goes on by itself then, or the user looks at the result
                    if ended.at.awake > item.state.since.awake { session.since = clock.date(of: ended.at); silent = min(silent, clock.age(of: ended.at)) }
                } else if ended.after == item.asked, ended.times <= 30, clock.age(of: ended.at) < 10 {
                    // The agent waited for it or hears of it, and its next event is about to come.
                    session.state = .working; session.since = clock.date(of: ended.at)
                    sessions.append(session)
                    continue
                }
            }
            if running ?? 0 == 0, item.process.map({ quietTime($0.pid, busyAgent) > 3600 }) ?? true {
                if silent > 2 * 3600 { continue }
                // No event ever came to say the turn ended: Claude has none for some cases, and hooks can fail.
                if silent > 3600 {
                    session.runningCommands = 0
                    if session.state == .working { session.state = .waitingForUser; session.since = clock.date(of: item.last.moment) }
                }
            }
            sessions.append(session)
        }
        for agent in AgentKind.allCases {
            // Also when hooks are installed: they may be blocked, or the agent may use another settings folder.
            let unknown = processes.filter { $0.agent == agent && !covered.contains($0.pid) && !covered.contains($0.parent) }
            if let guess = guess(agent, unknown, clock) { sessions.append(guess) }
        }
        return sessions.sorted { $0.id < $1.id }
    }

    /// `over` is whether the turn has ended, as opposed to waiting for an answer in the middle of it.
    private typealias State = (working: Bool, since: Moment, tasks: Int?, shells: Int?, over: Bool, question: Moment?)

    static func turnIsOpen(_ events: [AgentEvent]) -> Bool { replay(events.sorted { $0.awake < $1.awake }).map { !$0.over } ?? false }

    /// What a session's events add up to. Nil when it has ended.
    private static func replay(_ events: [AgentEvent]) -> State? {
        var working: Bool?, since = events[0].moment, tasks: Int?, shells: Int?, turnOver = false, toolRequested = false, question: Moment?
        func set(_ state: Bool?, _ e: AgentEvent) { working = state; since = e.moment; tasks = e.tasks; shells = e.shells; question = nil }
        for e in events {
            defer { if e.event != "RequestReminder" { toolRequested = e.event == "ToolRequest" } }
            switch e.event {
            case "UserPromptSubmit":
                set(true, e); turnOver = false
            case "PostToolBatch", "PreModelRequest":
                if working == true { tasks = nil; shells = nil; question = nil } else { set(true, e) }
            case "Stop", "StopFailure", "Interrupt":
                set(false, e); turnOver = true
            // PreToolUse is only installed for Codex's questions. A failed request may be tried again.
            case "PermissionRequest", "PreToolUse", "ModelRequestFailed":
                set(false, e)
                if e.event != "ModelRequestFailed" { question = e.moment }
            case "ToolRequest":   // nothing says when an MCP tool is approved, so it may well be running
                set(true, e); question = e.moment
            case "Notification", "RequestReminder", "IdleReminder":   // late reminders of a wait that usually started earlier
                if working != false, !(e.event == "RequestReminder" && toolRequested) { set(false, e); if e.event != "IdleReminder" { question = e.moment } }
            case "SubagentStop", "ModelRequestDone":   // only matter for work that went on after the turn
                if turnOver, working == true { set(false, e) }
            case "SessionEnd":
                set(nil, e)
            default: break
            }
        }
        return working.map { ($0, since, tasks, shells, turnOver && !$0, question) }
    }

    /// Without events: working while a command runs or the agent has been busy for 3 minutes, then waiting.
    private mutating func guess(_ agent: AgentKind, _ processes: [AgentProcess], _ clock: Clock) -> AgentSession? {
        guard !processes.isEmpty else { lastBusy[agent] = nil; return nil }
        let commands = processes.reduce(0) { $0 + worthwhile($1, silent: .infinity, unfinishedSince: nil).count }
        let busy = processes.contains { loads[Limit(pid: $0.pid, share: busyAgent)]?.above.map { clock.now.awake - $0 >= 180 } ?? false }
        if commands > 0 || busy { lastBusy[agent] = clock.now }
        guard let last = lastBusy[agent] else { return nil }
        let working = last == clock.now
        return AgentSession(id: "\(agent.rawValue)-processes", agent: agent, state: working ? .working : .waitingForUser,
                            // Working has no known start, and a changing one would look like news every time.
                            since: working ? Date(timeIntervalSince1970: processes[0].started) : clock.date(of: last), runningCommands: commands)
    }

    /// Commands worth staying awake for. `silent` is how long ago the session's last event was, and
    /// `unfinishedSince` when that was if its turn isn't over.
    private func worthwhile(_ process: AgentProcess, silent: TimeInterval, unfinishedSince: TimeInterval?) -> [AgentProcess.Command] {
        process.commands.filter { command in
            let lastOutput = outputs[command.pid].map { now - $0.seen } ?? 0
            let quiet = min(quietTime(command.pid, busyCommand), lastOutput)
            // Started after the last event of such a turn, so the agent is waiting for it. Only one that hangs is this quiet.
            if let unfinishedSince, command.started > unfinishedSince { return quiet < 3 * 3600 }
            // Left running in the background: a server nobody uses, or something like `tail -f`.
            if command.listens, quietTime(command.pid, busyServer) >= 300 { return false }
            return min(silent, quiet) < 3600
        }
    }

    /// After a reply, only what was started before it makes Yawn wait again. Other things that an idle agent starts now
    /// and then would otherwise keep the Mac awake forever.
    private mutating func noteEnds(of process: AgentProcess, _ session: String, _ state: State, _ asked: TimeInterval, _ clock: Clock) {
        let gone = counted[process.pid, default: []].filter { old in !process.commands.contains { $0.pid == old.pid && $0.started == old.started } }
        guard gone.contains(where: { !state.over || $0.started <= state.since.awake }) else { return }
        ended[session] = (clock.now, asked, ended[session].map { $0.after == asked ? $0.times + 1 : 1 } ?? 1)
    }

    /// For how long a process has stayed below a limit.
    private func quietTime(_ pid: pid_t, _ share: Double) -> TimeInterval {
        loads[Limit(pid: pid, share: share)]?.below.map { now - $0 } ?? 0
    }

    private mutating func measure(_ processes: [AgentProcess], _ clock: Clock) {
        now = clock.now.awake
        let commands = processes.flatMap(\.commands)
        let all = processes.map { ($0.pid, $0.cpu, busyAgent) } + commands.flatMap { [($0.pid, $0.cpu, busyServer), ($0.pid, $0.cpu, busyCommand)] }
        var next: [Limit: Load] = [:]
        for (pid, cpu, share) in all {
            let limit = Limit(pid: pid, share: share)
            // An agent seen for the first time may have been idle for hours before Yawn was opened. It gets 5 minutes to
            // show that it works, or each start of Yawn would give an old turn another hour.
            var load = loads[limit] ?? Load(cpu: cpu, at: now, below: share == busyAgent ? now - 3300 : now)
            let passed = now - load.at
            if passed > 0 {
                let keep = exp(-passed / 60)
                load.average = load.average * keep + max(0, cpu - load.cpu) / passed * (1 - keep)
                load.cpu = cpu; load.at = now
                if load.average > share { load.above = load.above ?? load.at; load.below = nil }
                else { load.below = load.below ?? load.at; load.above = nil }
            }
            next[limit] = load
        }
        loads = next
        outputs = Dictionary(commands.map { command in
            (command.pid, outputs[command.pid].flatMap { $0.time == command.output ? $0 : nil } ?? (command.output, now))
        }, uniquingKeysWith: { $1 })
    }
}
