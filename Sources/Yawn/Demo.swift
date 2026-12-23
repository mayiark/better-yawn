import AppKit
import YawnCore

// A pretend Mac for looking at the screens: YAWN_DEMO=1. No hooks, settings, network, power or password windows.

extension Pieces {
    @MainActor static func demo() -> Pieces {
        let story = DemoStory()
        return Pieces(
            agents: story, hooks: DemoHooks(), installedAgents: { [.claude: .app, .codex: .app] }, sensors: story, blocker: DemoBlocker(story: story),
            phone: (DemoPhone(), URL(string: "https://www.icloud.com/shortcuts/0123456789abcdef0123456789abcdef")!),
            login: DemoLoginItem(), updates: DemoUpdates(),
            shareModel: { print("Demo: would send the Mac's model\($0 ? ", for the first time" : "")"); return true },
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
    private let seconds = 12.0
    private let began = Date()

    var scene: Scene { Self.scenes[Int(Date().timeIntervalSince(began) / seconds) % Self.scenes.count] }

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
    private var installed = false
    init(story: DemoStory) { self.story = story }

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
    func status(of agent: AgentKind) -> HookStatus {
        guard let date = lock.withLock({ installed[agent] }) else { return .notInstalled }
        return agent == .codex && Date().timeIntervalSince(date) < 6 ? .needsTrust : .installed
    }
    func install(for agent: AgentKind) { lock.withLock { installed[agent] = installed[agent] ?? Date() } }
    func refresh() {}
    func uninstall(for agent: AgentKind) { lock.withLock { installed[agent] = nil } }
}

/// The pretend iPhone presses the button a while after the code is shown.
final class DemoPhone: PhonePairing, @unchecked Sendable {
    private let lock = NSLock()
    private var paired = false
    private let stream: AsyncStream<PhoneEvent>, input: AsyncStream<PhoneEvent>.Continuation
    init() { (stream, input) = AsyncStream.makeStream() }

    var isPaired: Bool { lock.withLock { paired } }
    func pairIfNeeded(replacing: Bool, newKey: Bool) {
        lock.withLock { paired = true }
        Task { [input] in
            try? await Task.sleep(for: .seconds(40))
            input.yield(.wake(Date()))
        }
    }
    func unpair() -> Bool? { lock.withLock { defer { paired = false }; return paired } }
    func events() -> AsyncStream<PhoneEvent> { stream }
    func start(answer: @escaping @Sendable (PhoneEvent) async -> PhoneReply) async {}
    func stop() async {}
    func check() {}
}
