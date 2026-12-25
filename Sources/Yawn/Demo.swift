import AppKit
import YawnCore

// A pretend Mac for looking at the screens: YAWN_DEMO=1. No hooks, settings, network, power or password windows.
// YAWN_DEMO=last-page opens the last page of setup. "Set up" works there too, and the pretend iPhone answers after a few
// seconds. With YAWN_DEMO=last-page-iphone it can already wake the Mac.

extension Pieces {
    /// With `lastPage`, everything is set up, the iPhone only with `iPhone`, and no agent works or waits.
    @MainActor static func demo(lastPage: Bool = false, iPhone: Bool = false) -> Pieces {
        let story = DemoStory(scenes: lastPage ? [.init()] : DemoStory.scenes)
        return Pieces(
            agents: story, hooks: DemoHooks(installed: lastPage), installedAgents: { [.claude: .app, .codex: .app] }, sensors: story, blocker: DemoBlocker(story: story, installed: lastPage),
            phone: (DemoPhone(paired: iPhone, answersAfter: lastPage ? 12 : 40), URL(string: "https://www.icloud.com/shortcuts/0123456789abcdef0123456789abcdef")!),
            servers: DemoServers(), ownShortcut: DemoShortcut(),
            airDrop: { _ in
                print("Demo: would send Wake Mac with AirDrop")
                try? await Task.sleep(for: .seconds(6))
                return .sent
            },
            login: DemoLoginItem(), updates: DemoUpdates(),
            sendCount: { print("Demo: would send Yawn's version\($0 ? ", for the first time" : "")"); return true },
            folder: FileManager.default.temporaryDirectory.appending(path: "yawn-demo-\(UUID().uuidString)"),
            sleepIsOff: { false },
            open: { print("Demo: would open \($0)") },
            forgetPreferences: {},
            trashYawn: { print("Demo: would move Yawn to the Trash") },
            quit: quitYawn)
    }
}

/// Goes round through what the menu bar can show, a few seconds each.
struct DemoStory: AgentMonitoring, MacSensing {
    struct Scene: Sendable { var working: [AgentKind] = [], waiting: [AgentKind] = [], battery = 64, broken = false }

    static let scenes = [
        Scene(working: [.claude]), Scene(working: [.claude, .codex]), Scene(waiting: [.codex]), Scene(),
        Scene(working: [.codex], battery: 18), Scene(working: [.claude], broken: true),
    ]
    private let story: [Scene]
    private let seconds = 12.0
    private let began = Date()
    init(scenes: [Scene]) { story = scenes }

    var scene: Scene { story[Int(Date().timeIntervalSince(began) / seconds) % story.count] }

    func sessions() -> AsyncStream<[AgentSession]> {
        stream { scene in
            scene.working.map { AgentSession(id: "demo-\($0)", agent: $0, state: .working, since: Date()) }
                + scene.waiting.map { AgentSession(id: "demo-\($0)", agent: $0, state: .waitingForUser, since: Date()) }
        }
    }
    func states() -> AsyncStream<MacState> { stream { MacState(onBattery: true, batteryPercent: $0.battery) } }
    func lidIsClosed() async -> Bool { false }

    private func stream<Value: Sendable>(_ value: @escaping @Sendable (Scene) -> Value) -> AsyncStream<Value> {
        AsyncStream { continuation in
            let task = Task {
                while !Task.isCancelled {
                    continuation.yield(value(scene))
                    try? await Task.sleep(for: .seconds(seconds / 2))
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

final class DemoLoginItem: LoginItem {
    private(set) var state = LoginItemState.off
    func turnOn() { state = .on }
    func turnOff() { state = .off }
    func openSystemSettings() {}
}

/// There never is a new version.
final class DemoUpdates: Updating {
    var isOn = true, canInstall = true
    func start(ready: @escaping (@escaping () -> Void) -> Void) {}
    func forget() {}
}

/// "Installed" a few seconds after setup asks.
actor DemoBlocker: RemovableBlocking {
    struct Broken: Error {}
    private let story: DemoStory
    private var installed: Bool
    init(story: DemoStory, installed: Bool) { self.story = story; self.installed = installed }

    func status() -> BlockerStatus { !installed ? .notInstalled : story.scene.broken ? .unavailable("Pretend problem") : .ready }
    func prepare() async throws { try await Task.sleep(for: .seconds(2)); installed = true }
    func setBlocked(_ blocked: Bool) throws { if blocked, status() != .ready { throw Broken() } }
    func sleepNow() {}
    func uninstall() { installed = false }
    nonisolated var asksBeforeUninstall: Bool { true }
}

/// Codex "trusts" the hooks after a few seconds.
final class DemoHooks: HookInstalling, @unchecked Sendable {
    private let lock = NSLock()
    private var installed: [AgentKind: Date] = [:]
    init(installed: Bool) { if installed { self.installed = [.claude: .distantPast, .codex: .distantPast] } }
    func status(of agent: AgentKind) -> HookStatus {
        guard let date = lock.withLock({ installed[agent] }) else { return .notInstalled }
        return agent == .codex && Date().timeIntervalSince(date) < 6 ? .needsTrust : .installed
    }
    func install(for agent: AgentKind) { lock.withLock { installed[agent] = installed[agent] ?? Date() } }
    func refresh() {}
    func uninstall(for agent: AgentKind) { lock.withLock { installed[agent] = nil } }
}

/// Every server answers, except one called "wrong".
final class DemoServers: ServerChoosing, @unchecked Sendable {
    private let lock = NSLock()
    private var own: URL?
    var ownServer: URL? { lock.withLock { own } }
    func server(at typed: String) async throws -> URL? {
        try? await Task.sleep(for: .seconds(1))
        if typed.contains("wrong") { throw ServerProblem.noAnswer }
        return typed.isEmpty ? nil : URL(string: typed)
    }
    func use(_ server: URL?) { lock.withLock { own = server } }
}

/// "Added" a few seconds after setup asks.
final class DemoShortcut: ShortcutMaking, @unchecked Sendable {
    private let lock = NSLock()
    private var since: Date?
    func add() -> Bool {
        print("Demo: would open Wake Mac in Shortcuts")
        lock.withLock { since = Date() }
        return false
    }
    func wasAdded() -> Bool { lock.withLock { since.map { Date().timeIntervalSince($0) > 5 } ?? false } }
    func isThere() -> Bool { wasAdded() }
    func file() -> URL { URL(filePath: "/dev/null") }
    func delete(_ file: URL) {}
    func clean() {}
}

/// The pretend iPhone sends a tap on Wake Mac a while after it got keys, and opens Claude ten seconds later. If it is `paired`,
/// one wake request has already arrived.
final class DemoPhone: PhonePairing, @unchecked Sendable {
    private let lock = NSLock()
    private var paired: Bool
    private let wait: Double
    private let stream: AsyncStream<PhoneEvent>, input: AsyncStream<PhoneEvent>.Continuation
    init(paired: Bool, answersAfter wait: Double) {
        self.paired = paired
        self.wait = wait
        (stream, input) = AsyncStream.makeStream()
        if paired { input.yield(.wake(Date())) }
    }

    var isPaired: Bool { lock.withLock { paired } }
    func pairIfNeeded(replacing: Bool, newKey: Bool) { pressLater() }
    func makeKeys(new: Bool) -> Bool { pressLater(); return false }
    private func pressLater() {
        lock.withLock { paired = true }
        Task { [input, wait] in
            for (seconds, byHand) in [(wait, true), (10, false)] {
                try? await Task.sleep(for: .seconds(seconds))
                input.yield(.wake(Date(), byHand: byHand))
            }
        }
    }
    func unpair() -> Bool? { lock.withLock { defer { paired = false }; return paired } }
    func unpairIfUnused() -> Bool { lock.withLock { paired = false }; return true }
    func owner() -> ButtonOwner { .unknown }
    func events() -> AsyncStream<PhoneEvent> { stream }
    func start(answer: @escaping @Sendable (PhoneEvent) async -> PhoneReply) async {}
    func stop() async {}
    func check() {}
}
