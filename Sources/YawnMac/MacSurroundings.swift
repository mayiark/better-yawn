import AppKit
import YawnCore

/// Reads which app is in front, whether the screen can be seen, and which app an agent runs in. macOS gives all of this
/// to every app without asking the user. Needs the app's main run loop.
public struct MacSurroundings: Surroundings {
    public init() {}

    public func frontApps() -> AsyncStream<pid_t?> {
        AsyncStream { continuation in
            Task { @MainActor in
                let watcher = Listener([(.workspace, NSWorkspace.didActivateApplicationNotification)]) { _ in
                    continuation.yield(NSWorkspace.shared.frontmostApplication?.processIdentifier)
                }
                continuation.onTermination = { _ in watcher.stop() }
                continuation.yield(NSWorkspace.shared.frontmostApplication?.processIdentifier)
            }
        }
    }

    public func screenVisible() -> AsyncStream<Bool> {
        AsyncStream { continuation in
            Task { @MainActor in
                var screen = Screen.now(), last = screen.isVisible
                let watcher = Listener(Screen.news) { name in
                    screen.heard(name)
                    if screen.isVisible != last { last = screen.isVisible; continuation.yield(last) }
                }
                continuation.onTermination = { _ in watcher.stop() }
                continuation.yield(last)
            }
        }
    }

    @MainActor public func app(of question: AgentQuestion) -> HostApp? {
        guard let pid = question.pid else { return nil }
        return ProcessTable.now().app(of: pid, started: question.started) { pid in
            guard let app = NSRunningApplication(processIdentifier: pid), app.activationPolicy != .prohibited,
                  let url = app.bundleURL else { return nil }
            let name = app.localizedName ?? url.deletingPathExtension().lastPathComponent
            return (HostApp(pid: pid, name: name, url: url), app.activationPolicy == .regular)
        }
    }

    /// Goes through macOS's own "open", like a click in the Dock. `NSRunningApplication.activate` may be ignored,
    /// because the pop-up never makes Yawn the active app.
    @MainActor public func open(_ app: HostApp) {
        guard NSRunningApplication(processIdentifier: app.pid)?.bundleURL == app.url else { return }    // it has quit
        NSWorkspace.shared.openApplication(at: app.url, configuration: .init())
    }
}

/// Whether someone could see something on the screen.
struct Screen: Equatable {
    var isOn = true, isLocked = false, isOurs = true
    var isVisible: Bool { isOn && !isLocked && isOurs }

    /// Apple doesn't document the two about locking, but they have been the same for many years.
    static let locked = Notification.Name("com.apple.screenIsLocked"), unlocked = Notification.Name("com.apple.screenIsUnlocked")
    static let news: [(Listener.Center, Notification.Name)] = [
        (.everyone, locked), (.everyone, unlocked),
        (.workspace, NSWorkspace.screensDidSleepNotification), (.workspace, NSWorkspace.screensDidWakeNotification),
        // Another user takes over the screen with fast user switching, or this one comes back.
        (.workspace, NSWorkspace.sessionDidResignActiveNotification), (.workspace, NSWorkspace.sessionDidBecomeActiveNotification),
    ]

    static func now() -> Screen {
        Screen(session: CGSessionCopyCurrentDictionary() as? [String: Any], isOn: CGDisplayIsAsleep(CGMainDisplayID()) == 0)
    }

    /// Without an answer from macOS, the screen counts as unlocked and as this user's.
    /// Otherwise the pop-up might never show.
    init(session: [String: Any]?, isOn: Bool) {
        self.isOn = isOn
        isLocked = session?["CGSSessionScreenIsLocked"] as? Bool ?? false
        isOurs = session?[kCGSessionOnConsoleKey] as? Bool ?? true
    }

    mutating func heard(_ name: Notification.Name) {
        switch name {
        case Self.locked: isLocked = true
        case Self.unlocked: isLocked = false
        case NSWorkspace.screensDidSleepNotification: isOn = false
        case NSWorkspace.screensDidWakeNotification: isOn = true
        case NSWorkspace.sessionDidResignActiveNotification: isOurs = false
        case NSWorkspace.sessionDidBecomeActiveNotification: isOurs = true
        default: break
        }
    }
}

/// Calls `heard` for each of these notifications until `stop`.
final class Listener: NSObject, @unchecked Sendable {
    enum Center { case workspace, everyone }
    private let heard: @MainActor (Notification.Name) -> Void

    @MainActor init(_ names: [(Center, Notification.Name)], heard: @escaping @MainActor (Notification.Name) -> Void) {
        self.heard = heard
        super.init()
        for (center, name) in names {
            switch center {
            case .workspace: NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(news), name: name, object: nil)
            // Without `.deliverImmediately`, macOS keeps these back until Yawn is the
            // active app, which it almost never is.
            case .everyone: DistributedNotificationCenter.default().addObserver(self, selector: #selector(news), name: name, object: nil,
                                                                                suspensionBehavior: .deliverImmediately)
            }
        }
    }

    /// macOS sends all of these on the main thread.
    @objc private func news(_ notification: Notification) {
        let name = notification.name
        MainActor.assumeIsolated { heard(name) }
    }

    func stop() {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        DistributedNotificationCenter.default().removeObserver(self)
    }
}

/// Every process with the one that started it.
struct ProcessTable {
    struct Entry: Equatable { var parent: pid_t, started: Double, name: String, inTerminal = false }
    var entries: [pid_t: Entry]

    /// These keep sessions running outside the terminal window that shows them. In Terminal, Codex does so with a server of its own.
    static let keepers: Set = ["tmux", "screen", "zellij", "codex"]

    /// Unlike `proc_pidinfo`, this also shows other users' processes. Terminal starts each shell through one of root's.
    static func now() -> ProcessTable {
        var name = [CTL_KERN, KERN_PROC, KERN_PROC_ALL], size = 0
        guard sysctl(&name, 3, nil, &size, nil, 0) == 0 else { return ProcessTable(entries: [:]) }
        let stride = MemoryLayout<kinfo_proc>.stride
        var list = [kinfo_proc](repeating: kinfo_proc(), count: size / stride + 64)     // some may start meanwhile
        size = list.count * stride
        guard sysctl(&name, 3, &list, &size, nil, 0) == 0 else { return ProcessTable(entries: [:]) }
        return ProcessTable(entries: Dictionary(list.prefix(size / stride).map { info in
            let started = info.kp_proc.p_un.__p_starttime
            let name = withUnsafeBytes(of: info.kp_proc.p_comm) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            return (info.kp_proc.p_pid, Entry(parent: info.kp_eproc.e_ppid, started: Double(started.tv_sec) + Double(started.tv_usec) / 1e6, name: name,
                                               inTerminal: info.kp_eproc.e_tdev != -1))
        }, uniquingKeysWith: { $1 }))
    }

    /// The app a process was started from. `isNormal` is false for apps without a Dock icon: some terminals can be
    /// set up that way, but so are the helpers inside other apps, so a normal app further up wins.
    func app(of pid: pid_t, started: Double?, find: (pid_t) -> (app: HostApp, isNormal: Bool)?) -> HostApp? {
        guard let entry = entries[pid] else { return nil }
        if let started, abs(entry.started - started) >= 0.001 { return nil }    // the number was given to a new process
        return app(showing: pid, find, besides: [])
    }

    /// The window may itself run in another keeper: Codex's server has its window in tmux,
    /// and tmux has its window in Terminal.
    private func app(showing pid: pid_t, _ find: (pid_t) -> (app: HostApp, isNormal: Bool)?, besides known: Set<String>) -> HostApp? {
        let (found, top) = climb(from: pid, find)
        guard found == nil, let keeper = entries[top], Self.keepers.contains(keeper.name), !known.contains(keeper.name) else { return found }
        // The window that shows the session belongs to another process with the keeper's name. Yawn only knows the app
        // for sure if all of those are in the same one. Only processes in a terminal count, because the ChatGPT app has
        // a Codex of its own, which isn't in one.
        let shown = entries.filter { $0.value.name == keeper.name && $0.key != top && $0.value.inTerminal }
            .compactMap { app(showing: $0.key, find, besides: known.union([keeper.name])) }
        return shown.allSatisfy { $0 == shown[0] } ? shown.first : nil
    }

    private func climb(from pid: pid_t, _ find: (pid_t) -> (app: HostApp, isNormal: Bool)?) -> (found: HostApp?, top: pid_t) {
        var pid = pid, top = pid, visited: Set<pid_t> = [], fallback: HostApp?
        while pid > 1, visited.insert(pid).inserted, let entry = entries[pid] {
            if let (app, isNormal) = find(pid) {
                if isNormal { return (app, pid) }
                fallback = app
            }
            top = pid; pid = entry.parent
            // iTerm2 runs its shells in a separate program. After iTerm2 was updated or has crashed, macOS doesn't show
            // iTerm2 as the parent of that program any more.
            if pid <= 1, entry.name.hasPrefix("iTermServer") { pid = entries.first { $0.value.name == "iTerm2" }?.key ?? pid }
        }
        return (fallback, top)
    }
}
