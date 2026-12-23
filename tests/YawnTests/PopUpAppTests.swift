import Foundation
import Testing
import YawnCore
@testable import Yawn
@testable import YawnPower
@testable import YawnUI

// Nothing here touches the real Mac.

private let terminal = HostApp(pid: 10, name: "Terminal", url: URL(fileURLWithPath: "/T.app"))

/// A second takes ten milliseconds.
private struct FastClock: TimeKeeping {
    var now: Date { Date() }
    var steady: Double { ProcessInfo.processInfo.systemUptime * 100 }
    var timeAsleep: Double { 0 }
    func sleep(_ seconds: Double) async throws { try await Task.sleep(for: .milliseconds(seconds * 10)) }
}

@MainActor private final class Mac: AgentMonitoring, MacSensing, Surroundings {
    let agents = AsyncStream<[AgentSession]>.makeStream()
    var opened: [HostApp] = []
    nonisolated func sessions() -> AsyncStream<[AgentSession]> { agents.stream }
    nonisolated func states() -> AsyncStream<MacState> { AsyncStream { $0.yield(MacState()) } }
    nonisolated func lidIsClosed() async -> Bool { false }
    nonisolated func frontApps() -> AsyncStream<pid_t?> { AsyncStream { $0.yield(50) } }
    nonisolated func screenVisible() -> AsyncStream<Bool> { AsyncStream { $0.yield(true) } }
    func app(of question: AgentQuestion) -> HostApp? { terminal }
    func open(_ app: HostApp) { opened.append(app) }
}

private final class Parts: RemovableBlocking, HookInstalling, @unchecked Sendable {
    private let lock = NSLock()
    private var helperNow = BlockerStatus.ready, hooksNow: [AgentKind: HookStatus] = [:]
    var helper: BlockerStatus { get { lock.withLock { helperNow } } set { lock.withLock { helperNow = newValue } } }
    var hooks: [AgentKind: HookStatus] { get { lock.withLock { hooksNow } } set { lock.withLock { hooksNow = newValue } } }
    func status() async -> BlockerStatus { helper }
    func prepare() async throws {}
    func setBlocked(_ blocked: Bool) async throws {}
    func sleepNow() async throws {}
    func uninstall() async throws {}
    var asksBeforeUninstall: Bool { false }
    func status(of agent: AgentKind) -> HookStatus { hooks[agent] ?? .installed }
    func install(for agent: AgentKind) throws { hooks[agent] = .installed }
    func uninstall(for agent: AgentKind) throws {}
    nonisolated(unsafe) var slow: DispatchSemaphore?
    func refresh() { slow?.wait() }
}

private struct Login: LoginItem {
    var state: LoginItemState { .off }
    func turnOn() throws {}
    func turnOff() throws {}
    func openSystemSettings() {}
}

@MainActor @Test func anAgentThatAsksMakesYawnPopUp() async throws {
    let mac = Mac(), clock = FastClock(), folder = FileManager.default.temporaryDirectory.appending(path: "yawn-popup-test-\(UUID())")
    defer { try? FileManager.default.removeItem(at: folder) }
    let app = Controller(Pieces(agents: mac, hooks: Parts(), installedAgents: { [.claude: .app] }, sensors: mac, blocker: Parts(), phone: nil,
                                login: Login(), clock: clock, folder: folder, sleepIsOff: { false }, open: { _ in },
                                forgetPreferences: {}, trashYawn: {}, quit: {}, surroundings: mac))
    let popUps = try #require(app.popUps)
    func until(_ done: () -> Bool) async -> Bool {
        for _ in 0..<1000 { if done() { return true }; try? await Task.sleep(for: .milliseconds(2)) }
        return false
    }
    func send(asking: Bool) {
        let question = AgentQuestion(session: "a", agent: .claude, asked: clock.steady)
        mac.agents.continuation.yield([AgentSession(id: "a", agent: .claude, state: .waitingForUser, since: Date(), question: asking ? question : nil)])
    }
    await app.start()
    send(asking: true)
    #expect(await until { if case .agents = popUps.popUp { true } else { false } })
    popUps.open()
    #expect(mac.opened == [terminal] && popUps.popUp == nil)
    try await Task.sleep(for: .milliseconds(50))
    send(asking: true)
    #expect(await until { popUps.popUp != nil })
    send(asking: false)
    #expect(await until { popUps.popUp == nil })
    try await Task.sleep(for: .milliseconds(50))
    app.settings.enabled = false
    send(asking: true)
    #expect(await until { popUps.popUp != nil }, "it has its own switch")
    send(asking: false)
    #expect(await until { popUps.popUp == nil })
    try await Task.sleep(for: .milliseconds(50))
    app.settings.popsUp = false
    send(asking: true)
    // It would show after 10 ms and go away by itself after 90, so look all the time.
    var shown = false
    for _ in 0..<60 { shown = shown || popUps.popUp != nil; try await Task.sleep(for: .milliseconds(2)) }
    #expect(!shown)
    await app.stop()
}

// MARK: - When Yawn itself needs something

/// Yawn, opened again and again on the same Mac.
@MainActor private final class Launches {
    var mac = Mac()
    let parts = Parts(), clock = FastClock()
    let folder = FileManager.default.temporaryDirectory.appending(path: "yawn-popup-test-\(UUID())")
    var agents: [AgentKind: AgentForm] = [.claude: .app, .codex: .app]
    lazy var blocker: any RemovableBlocking = parts

    /// The first thing Yawn shows about itself in this many seconds.
    func popUp(within seconds: Double, then: (Controller) async -> Void = { _ in }) async -> PopUp? {
        let app = Controller(Pieces(agents: mac, hooks: parts, installedAgents: { self.agents }, sensors: mac, blocker: blocker,
                                    phone: nil, login: Login(), clock: clock, folder: folder, sleepIsOff: { false },
                                    open: { _ in }, forgetPreferences: {}, trashYawn: {}, quit: {}, surroundings: mac))
        await app.start()
        let end = clock.steady + seconds
        while app.popUps?.popUp == nil, clock.steady < end { try? await Task.sleep(for: .milliseconds(2)) }
        let found = app.popUps?.popUp
        await then(app)
        await app.stop()
        return found
    }
    func end() { try? FileManager.default.removeItem(at: folder) }
}

private let silent = BlockerStatus.unavailable("Not answering.")

@MainActor @Test func aSlowHelperIsNotAMissingPassword() async {
    let mac = Launches()
    #expect(await mac.popUp(within: 5) == nil)
    mac.parts.helper = silent
    let early = await mac.popUp(within: 15) { app in
        mac.parts.helper = .ready
        for _ in 0..<1000 where app.steps[.keepAwake] != .done { try? await Task.sleep(for: .milliseconds(2)) }
        #expect(app.steps[.keepAwake] == .done, "it recovered, and Yawn noticed")
    }
    #expect(early == nil)
    mac.end()
}

@MainActor @Test func aLostHelperNeedsThePasswordUntilItAnswers() async {
    let mac = Launches()
    _ = await mac.popUp(within: 5)
    mac.parts.helper = silent
    let late = await mac.popUp(within: 200) { app in
        app.popUps?.pointer(inside: true)       // so it can't go away by itself
        mac.parts.helper = .ready
        for _ in 0..<1000 where app.popUps?.popUp != nil { try? await Task.sleep(for: .milliseconds(2)) }
        #expect(app.popUps?.popUp == nil, "the helper is back")
    }
    #expect(late == .yawn(.password))
    mac.end()
}

@MainActor @Test func aPasswordNeverGivenIsNoPopUp() async {
    let mac = Launches()
    mac.parts.helper = .notInstalled
    #expect(await mac.popUp(within: 5) { $0.opensAtLogin = true } == nil)
    #expect(await mac.popUp(within: 100) == nil)
    mac.end()
}

@MainActor @Test func onlyAnAgentThatWorkedIsMissed() async {
    let mac = Launches()
    mac.parts.hooks[.codex] = .needsTrust
    #expect(await mac.popUp(within: 5) { $0.opensAtLogin = true } == nil)
    #expect(await mac.popUp(within: 20) == nil, "the user skipped it")
    mac.parts.hooks[.codex] = .installed
    #expect(await mac.popUp(within: 5) == nil)
    mac.parts.hooks[.codex] = .needsTrust
    #expect(await mac.popUp(within: 200) == .yawn(.setup))
    let slow = DispatchSemaphore(value: 0)
    mac.parts.slow = slow
    #expect(await mac.popUp(within: 60) == nil, "Yawn is still bringing it up to date")
    slow.signal()
    mac.parts.slow = nil
    mac.agents[.codex] = nil
    #expect(await mac.popUp(within: 20) == nil, "Codex was uninstalled")
    mac.end()
}

@MainActor @Test func aLostConnectionNamesTheAgents() async {
    let mac = Launches(), close = { (app: Controller) in _ = app.popUps?.close() }
    #expect(await mac.popUp(within: 5) == nil)
    mac.parts.hooks = [.claude: .notInstalled, .codex: .notInstalled]
    #expect(await mac.popUp(within: 300, then: close) == .yawn(.connection([.claude, .codex])))
    #expect(await mac.popUp(within: 300) == nil, "once")
    mac.parts.hooks = [:]
    #expect(await mac.popUp(within: 5) == nil)
    mac.parts.hooks = [.codex: .notInstalled]
    #expect(await mac.popUp(within: 300, then: close) == .yawn(.connection([.codex])))
    mac.parts.hooks[.claude] = .notInstalled
    #expect(await mac.popUp(within: 300, then: close) == .yawn(.connection([.claude])), "Codex was already told")
    #expect(await mac.popUp(within: 300) == nil)
    // One is lost and the other only has to approve Yawn: "Finish setup" covers both.
    mac.parts.hooks = [:]
    #expect(await mac.popUp(within: 5) == nil)
    mac.parts.hooks = [.claude: .notInstalled, .codex: .needsTrust]
    #expect(await mac.popUp(within: 300) == .yawn(.setup))
    mac.end()
}

/// Someone removed Codex on purpose. Later Claude Code is lost too.
@MainActor @Test func connectAgainIsOnlyAboutTheAgentsItNames() async {
    let mac = Launches()
    #expect(await mac.popUp(within: 5) == nil)
    mac.parts.hooks = [.codex: .notInstalled]
    _ = await mac.popUp(within: 300) { $0.popUps?.close() }
    mac.parts.hooks[.claude] = .notInstalled
    var asked: [[AgentKind]?] = []
    let press = { (app: Controller) in app.popUps?.showSetup = { asked.append($0) }; app.popUps?.open() }
    #expect(await mac.popUp(within: 300, then: press) == .yawn(.connection([.claude])))
    mac.parts.hooks = [.codex: .needsTrust]
    #expect(await mac.popUp(within: 300, then: press) == .yawn(.setup))
    #expect(asked == [[.claude], nil])
    mac.end()
}

/// It may use another settings folder. "No longer" would be wrong, and trying again can't help.
@MainActor @Test func anAgentThatNeverToldYawnAnythingIsSaidOnce() async {
    let mac = Launches()
    let first = await mac.popUp(within: 5) { app in
        #expect(app.steps[.claude] == .done)
        mac.parts.hooks = [.claude: .silent]
        for _ in 0..<3000 where app.popUps?.popUp == nil { try? await Task.sleep(for: .milliseconds(2)) }
        #expect(app.popUps?.popUp == .yawn(.setup) && app.steps[.claude] == .waiting, "while Yawn is open")
        app.popUps?.close(unseen: true)
    }
    #expect(first == nil)
    #expect(await mac.popUp(within: 300) { $0.popUps?.close() } == .yawn(.setup), "nobody saw the one before")
    #expect(await mac.popUp(within: 300) == nil)
    let again = await mac.popUp(within: 5) { app in
        await app.run(.claude)
        #expect(app.steps[.claude] == .done)
        mac.parts.hooks = [.claude: .silent]
        app.cameToFront()
        for _ in 0..<1000 where app.steps[.claude] == .done { try? await Task.sleep(for: .milliseconds(2)) }
        try? await Task.sleep(for: .milliseconds(200))
        #expect(app.popUps?.popUp == nil && app.steps[.claude] == .waiting, "not after every try")
    }
    #expect(again == nil)
    #expect(await mac.popUp(within: 300) == nil)
    mac.parts.hooks = [.claude: .outdated]
    #expect(await mac.popUp(within: 300) == .yawn(.setup), "that is something else")
    mac.end()
}

private struct Installed: HelperInstalling {
    var error: HelperError?
    func status() -> BlockerStatus { .ready }
    func install() async throws { if let error { throw error } }
    func remove() async throws {}
    func leftovers() -> Bool { true }
}

/// The helper of the Yawn before this one.
private actor OldHelper: HelperLinking {
    private(set) var sent: [HelperOp] = []
    func send(_ op: HelperOp, _ connection: ConnectionEnds?) -> UInt64 { sent.append(op); return HelperWire.version - 1 }
}

/// Yawn was updated, and an agent is already working when it opens again.
@MainActor @Test func anOldHelperNeedsThePasswordWhileAnAgentWorks() async {
    let mac = Launches(), old = OldHelper()
    #expect(await mac.popUp(within: 5) == nil)      // the helper worked before
    mac.blocker = RealBlocker(helper: HelperSleepBlocker(installer: Installed(), link: old, keepLink: old))
    mac.mac = Mac()     // its list of agents can only be read once
    mac.mac.agents.continuation.yield([AgentSession(id: "a", agent: .claude, state: .working, since: Date())])
    let found = await mac.popUp(within: 600) { app in     // much longer than it takes, for a slow Mac
        #expect(app.status.decision == .hold(.agentsWorking) && app.steps[.keepAwake] == .waiting)
        let sent = await old.sent
        #expect(sent.contains(.hold) && !sent.drop { $0 != .hold }.contains(.release), "the old helper goes on until then")
    }
    #expect(found == .yawn(.password))
    mac.end()
}

/// Cancel, or a password that changes nothing. The old helper goes on, so nothing may say that the Mac falls asleep.
@MainActor @Test(arguments: [HelperError.cancelled, .macOSRefused]) func anOldHelperWorksUntilItIsReplaced(error: HelperError) async {
    let mac = Launches(), old = OldHelper()
    mac.blocker = RealBlocker(helper: HelperSleepBlocker(installer: Installed(error: error), link: old, keepLink: old))
    mac.mac.agents.continuation.yield([AgentSession(id: "a", agent: .claude, state: .working, since: Date())])
    _ = await mac.popUp(within: 2) { app in
        for _ in 0..<1000 where await !old.sent.contains(.hold) { try? await Task.sleep(for: .milliseconds(2)) }
        for _ in 0..<2 {
            #expect(app.helperIsOutdated && app.steps[.keepAwake] != .done && app.status.decision == .hold(.agentsWorking))
            #expect(app.menuLook.face == .work && app.menuLook.words != .password)
            #expect(SetupFlow(controller: app, page: .finish).isUpdate)
            await app.run(.keepAwake)
        }
        #expect(await old.sent.drop { $0 != .hold }.allSatisfy { $0 == .hold })
    }
    mac.blocker = RealBlocker(helper: HelperSleepBlocker(installer: Installed(), link: old, keepLink: old))
    mac.mac = Mac()
    mac.mac.agents.continuation.yield([AgentSession(id: "a", agent: .claude, state: .working, since: Date())])
    let before = await old.sent.count
    _ = await mac.popUp(within: 2) { app in
        for _ in 0..<1000 where await old.sent.dropFirst(before).last != .hold { try? await Task.sleep(for: .milliseconds(2)) }
        #expect(app.helperIsOutdated)
        await app.run(.keepAwake)
        #expect(!app.helperIsOutdated && app.steps[.keepAwake] == .done)
    }
    mac.end()
}
