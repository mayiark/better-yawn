import Foundation
import YawnCore

public struct AgentMonitor: AgentMonitoring {
    /// Seconds between looks. New events are noticed at once, so these are only for what no event announces.
    struct Pace {
        /// Something is working or asking: notice when a command ends or is approved. No event says either.
        var working = 2.0
        /// Waiting for the user, and the grace period is running.
        var waiting = 15.0
        /// Nothing going on: only an agent without working hooks can start unnoticed, and it must be busy for minutes anyway.
        var idle = 60.0
        /// The longest without a report, so whoever listens knows that this isn't stuck. A little under a minute.
        var report = 55.0
    }

    private let paths: AgentPaths
    private let pace: Pace
    private let hooksWork: @Sendable (AgentKind) -> Bool
    private let processes: @Sendable () -> [AgentProcess]

    /// `hooksWork` says whether an agent's hooks can be relied on. If not, its processes are watched instead.
    /// `interval` is how often to look while an agent is working. It looks far less often when none is.
    public init(paths: AgentPaths = .standard(), interval: Duration = .seconds(2), hooksWork: @escaping @Sendable (AgentKind) -> Bool) {
        self.init(paths: paths, pace: Pace(working: interval / .seconds(1)), hooksWork: hooksWork, processes: ProcessSnapshot.now)
    }

    init(paths: AgentPaths, pace: Pace, hooksWork: @escaping @Sendable (AgentKind) -> Bool, processes: @escaping @Sendable () -> [AgentProcess]) {
        self.paths = paths; self.pace = pace; self.hooksWork = hooksWork; self.processes = processes
    }

    /// Gives the current list at once, then again each time it changes, and once a minute in between.
    public func sessions() -> AsyncStream<[AgentSession]> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let watch = Watch(paths: paths, pace: pace, hooksWork: hooksWork, processes: processes) { continuation.yield($0) }
            continuation.onTermination = { _ in watch.stop() }
            watch.start()
        }
    }
}

/// Looks when the events folder changes, and now and then in between. Everything runs on `queue`.
private final class Watch: @unchecked Sendable {
    private let paths: AgentPaths, pace: AgentMonitor.Pace
    private let hooksWork: @Sendable (AgentKind) -> Bool, processes: @Sendable () -> [AgentProcess]
    private let report: @Sendable ([AgentSession]) -> Void

    private let queue = DispatchQueue(label: "yawn.agents", qos: .utility)
    private let timer: DispatchSourceTimer
    private var folders: [URL: (source: DispatchSourceFileSystemObject, inode: UInt64)] = [:]
    private var tracker = SessionTracker(), previous: [AgentSession]?, reported = 0.0
    private var hooked: Set<AgentKind> = [], checkedHooks = -Double.infinity
    private var changed = false, lastLook = DispatchTime(uptimeNanoseconds: 0), stopped = false

    init(paths: AgentPaths, pace: AgentMonitor.Pace, hooksWork: @escaping @Sendable (AgentKind) -> Bool,
         processes: @escaping @Sendable () -> [AgentProcess], report: @escaping @Sendable ([AgentSession]) -> Void) {
        self.paths = paths; self.pace = pace; self.hooksWork = hooksWork; self.processes = processes; self.report = report
        timer = DispatchSource.makeTimerSource(queue: queue)
    }

    func start() {
        queue.async { [self] in
            guard !stopped else { return timer.activate() }
            if let app = Bundle.main.executableURL { paths.noteApp(app) }   // it may have been moved since
            timer.setEventHandler { [weak self] in self?.look() }
            timer.schedule(deadline: .now())
            timer.activate()
        }
    }

    func stop() {
        queue.async { [self] in
            stopped = true
            timer.cancel()
            folders.values.forEach { $0.source.cancel() }
            folders = [:]
        }
    }

    private func look() {
        guard !stopped else { return }
        lastLook = .now()
        // Before reading, so nothing written in between is missed. Yawn's own folder shows when `events` appears.
        follow(paths.yawn); follow(paths.events)
        let clock = Clock.read()
        // An event from an agent whose hooks didn't work may mean that they do now.
        if clock.now.total - checkedHooks > 30 || (changed && hooked.count < AgentKind.allCases.count) {
            hooked = Set(AgentKind.allCases.filter(hooksWork)); checkedHooks = clock.now.total
        }
        changed = false
        // Processes first: an agent seen without its newest event would look like one without hooks.
        // The other way round, a new agent is only seen at the next look, which its event causes at once.
        let running = processes()
        let current = tracker.sessions(events: AgentEvent.readAndTidy(paths.events, clock, running), processes: running, hooked: hooked, clock: clock)
        if current != previous || clock.now.awake - reported >= pace.report {
            report(current); previous = current; reported = clock.now.awake
        }

        let busy = current.contains { $0.state == .working || $0.runningCommands > 0 || $0.question != nil }
        // An hour is longer than anyone's grace period.
        let waiting = current.contains { clock.now.time - $0.since.timeIntervalSince1970 < 3600 }
        let next = busy ? pace.working : waiting ? pace.waiting : pace.idle
        timer.schedule(deadline: lastLook + next, leeway: .milliseconds(Int(next * 100)))
    }

    /// Watches a folder, again if it was deleted and made anew.
    private func follow(_ folder: URL) {
        var info = stat()
        let inode = stat(folder.path, &info) == 0 ? UInt64(info.st_ino) : nil
        if let known = folders[folder] {
            if known.inode == inode { return }
            known.source.cancel(); folders[folder] = nil
        }
        guard let inode else { return }
        let file = open(folder.path, O_EVTONLY)
        guard file >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: file, eventMask: [.write, .delete, .rename], queue: queue)
        source.setEventHandler { [weak self] in
            guard let self, !changed else { return }
            changed = true
            timer.schedule(deadline: max(.now(), lastLook + pace.working / 4))   // many events at once need only one look
        }
        source.setCancelHandler { close(file) }
        source.activate()
        folders[folder] = (source, inode)
    }
}
