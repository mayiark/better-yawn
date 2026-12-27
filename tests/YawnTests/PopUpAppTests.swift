import Foundation
import Testing
import YawnCore
@testable import Yawn
@testable import YawnPower
@testable import YawnUI

// Nothing here touches the real Mac.

private let terminal = HostApp(pid: 10, name: "Terminal", url: URL(fileURLWithPath: "/T.app"))

@MainActor private final class Mac: AgentMonitoring, MacSensing, Surroundings {
    let agents = AsyncStream<[AgentSession]>.makeStream()
    var opened: [HostApp] = []
    nonisolated(unsafe) var state = MacState()
    nonisolated func sessions() -> AsyncStream<[AgentSession]> { agents.stream }
    nonisolated func states() -> AsyncStream<MacState> { AsyncStream { $0.yield(state) } }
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
    func setBlocked(_ blocked: Bool) async throws { if blocked, helper != .ready { throw HelperError.noAnswer } }
    func sleepNow() async throws {}
    func uninstall() async throws {}
    var asksBeforeUninstall: Bool { false }
    func status(of agent: AgentKind) -> HookStatus { hooks[agent] ?? .installed }
    func install(for agent: AgentKind) throws { hooks[agent] = .installed }
    func uninstall(for agent: AgentKind) throws {}
    nonisolated(unsafe) var slow: DispatchSemaphore?
    func refresh() { slow?.wait() }
}

@MainActor @Test func anAgentThatAsksMakesYawnPopUp() async throws {
    let mac = Mac(), clock = PatientClock(step: 0.25), folder = FileManager.default.temporaryDirectory.appending(path: "yawn-popup-test-\(UUID())")
    defer { try? FileManager.default.removeItem(at: folder) }
    let app = Controller(Pieces(agents: mac, hooks: Parts(), installedAgents: { [.claude: .app] }, sensors: mac, blocker: Parts(), phone: nil,
                                login: PretendLogin(), clock: clock, folder: folder, sleepIsOff: { false }, open: { _ in },
                                forgetPreferences: {}, trashYawn: {}, quit: {}, surroundings: mac))
    let popUps = try #require(app.popUps)
    /// Sooner than a pop-up goes away by itself.
    func until(_ done: () -> Bool) async -> Bool { await clock.until(within: 5, done) }
    func send(asking: Bool) {
        let question = AgentQuestion(session: "a", agent: .claude, asked: clock.steady)
        mac.agents.continuation.yield([AgentSession(id: "a", agent: .claude, state: .waitingForUser, since: Date(), question: asking ? question : nil)])
    }
    await app.start()
    await clock.pass(5)     // what was asked before Yawn was opened is old news
    send(asking: true)
    #expect(await until { if case .agents = popUps.popUp { true } else { false } })
    popUps.open()
    #expect(mac.opened == [terminal] && popUps.popUp == nil)
    await clock.pass(5)
    send(asking: true)
    #expect(await until { popUps.popUp != nil })
    send(asking: false)
    #expect(await until { popUps.popUp == nil })
    await clock.pass(5)
    app.settings.enabled = false
    send(asking: true)
    #expect(await until { popUps.popUp != nil }, "it has its own switch")
    send(asking: false)
    #expect(await until { popUps.popUp == nil })
    await clock.pass(5)
    app.settings.popsUp = false
    send(asking: true)
    // It would show after a second and go away by itself after nine, so look all the time.
    #expect(!(await clock.until(within: 12) { popUps.popUp != nil }))
    await app.stop()
}

// MARK: - When Yawn itself needs something

/// Yawn, opened again and again on the same Mac.
@MainActor private final class Launches {
    var mac = Mac()
    let parts = Parts(), clock = PatientClock(step: 0.5)
    let folder = FileManager.default.temporaryDirectory.appending(path: "yawn-popup-test-\(UUID())")
    var agents: [AgentKind: AgentForm] = [.claude: .app, .codex: .app]
    lazy var blocker: any RemovableBlocking = parts
    /// For a Yawn that was replaced while it runs.
    var isReplaced = false, isInUse = false, reopened = 0, reachable: Pieces.KeepReachable?

    /// The first thing Yawn shows about itself in this many seconds.
    func popUp(within seconds: Double, setup: Bool? = nil, then: (Controller) async -> Void = { _ in }) async -> PopUp? {
        let app = Controller(Pieces(agents: mac, hooks: parts, installedAgents: { self.agents }, sensors: mac, blocker: blocker,
                                    phone: nil, login: PretendLogin(), isInUse: { self.isInUse }, clock: clock, folder: folder, sleepIsOff: { false },
                                    open: { _ in }, wasReplaced: { self.isReplaced }, reopen: { self.reopened += 1 },
                                    forgetPreferences: {}, trashYawn: {}, quit: {}, surroundings: mac, keepPhoneReachable: reachable))
        await app.start()
        if let setup { #expect(app.opensSetup(quietly: true) == setup) }
        _ = await clock.until(within: seconds) { app.popUps?.popUp != nil }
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
        _ = await mac.clock.until(within: 600) { app.steps[.keepAwake] == .done }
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
        _ = await mac.clock.until(within: 600) { app.popUps?.popUp == nil }
        #expect(app.popUps?.popUp == nil, "the helper is back")
    }
    #expect(late == .yawn(.password))
    mac.end()
}

/// Somebody turned it off in System Settings, or an app that cleans up took it. Nobody opens Yawn's menu because of that.
@MainActor @Test(arguments: [silent, .notInstalled]) func aHelperLostWhileYawnIsOpenIsMissedOnceItIsNeeded(helper: BlockerStatus) async {
    let mac = Launches()
    _ = await mac.popUp(within: 5) { app in
        #expect(app.steps[.keepAwake] == .done)
        mac.parts.helper = helper
        mac.mac.agents.continuation.yield([AgentSession(id: "a", agent: .claude, state: .working, since: Date())])
        #expect(await mac.clock.until(within: 200) { app.popUps?.popUp == .yawn(.password) })
        mac.parts.helper = .ready
        #expect(await mac.clock.until(within: 200) { app.popUps?.popUp == nil && app.steps[.keepAwake] == .done && app.status.problem == nil })
    }
    mac.end()
}

/// Another user of this Mac updated Yawn. The helper hangs up on the old one from then on, and no password changes that.
@MainActor @Test func aYawnThatWasReplacedOpensTheNewOne() async {
    let mac = Launches()
    _ = await mac.popUp(within: 5) { app in
        mac.parts.helper = silent
        (mac.isReplaced, mac.isInUse) = (true, true)
        mac.mac.agents.continuation.yield([AgentSession(id: "a", agent: .claude, state: .working, since: Date())])
        #expect(await mac.clock.until(within: 200) { app.steps[.keepAwake] == .waiting })
        #expect(mac.reopened == 0, "a window is open")
        mac.isInUse = false
        #expect(await mac.clock.until(within: 200) { mac.reopened > 0 })
        await mac.clock.pass(100)
        #expect(mac.reopened == 1, "it is quitting already")
    }
    mac.end()
}

/// The helper waits 15 seconds for a Yawn it listens to. After that a closed Mac sleeps, also in the middle of the work.
@MainActor @Test func aClosedMacThatWorksGetsTheNewYawnInTime() async {
    let mac = Launches()
    mac.mac.state = MacState(lidClosedSince: Date())
    _ = await mac.popUp(within: 5) { app in
        mac.mac.agents.continuation.yield([AgentSession(id: "a", agent: .claude, state: .working, since: Date())])
        #expect(await mac.clock.until(within: 20) { app.status.decision == .hold(.agentsWorking) })
        await mac.clock.pass(1)
        (mac.parts.helper, mac.isReplaced) = (silent, true)
        #expect(await mac.clock.until(within: 10) { mac.reopened > 0 }, "at the next renewal, 8 seconds later at most")
    }
    mac.end()
}

/// No agent works, so only the iPhone's connection shows that the helper no longer listens.
@MainActor @Test(arguments: [true, false]) func aReplacedYawnIsNoticedByTheIPhonesConnectionToo(isReplaced: Bool) async {
    let mac = Launches()
    mac.isReplaced = isReplaced
    mac.reachable = { tell in await tell(.helper) }
    _ = await mac.popUp(within: 5) { _ in
        _ = await mac.clock.until(within: 60) { mac.reopened > 0 }
        #expect(mac.reopened == (isReplaced ? 1 : 0))
    }
    mac.end()
}

@MainActor @Test func aPasswordNeverGivenIsNoPopUp() async {
    let mac = Launches()
    mac.parts.helper = .notInstalled
    #expect(await mac.popUp(within: 5) { $0.opensAtLogin = true } == nil)
    #expect(await mac.popUp(within: 100) == nil)
    mac.end()
}

/// Setup opens by itself then, so a pop-up half a minute later would only say it again. After the next login it does.
@MainActor @Test func aHelperThatIsGoneIsSaidBySetupFirst() async {
    let mac = Launches()
    #expect(await mac.popUp(within: 5, setup: false) == nil)
    mac.parts.helper = .notInstalled
    #expect(await mac.popUp(within: 100, setup: true) == nil)
    #expect(await mac.popUp(within: 200, setup: false) == .yawn(.password))
    mac.end()
}

@MainActor @Test(.holdsAThread) func onlyAnAgentThatWorkedIsMissed() async {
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
        _ = await mac.clock.until(within: 3000) { app.popUps?.popUp != nil }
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
        _ = await mac.clock.until(within: 600) { app.steps[.claude] != .done }
        await mac.clock.pass(200)
        #expect(app.popUps?.popUp == nil && app.steps[.claude] == .waiting, "not after every try")
    }
    #expect(again == nil)
    #expect(await mac.popUp(within: 300) == nil)
    mac.parts.hooks = [.claude: .outdated]
    #expect(await mac.popUp(within: 300) == .yawn(.setup), "that is something else")
    mac.end()
}

/// An agent asked and got no answer, and Yawn was opened again since, perhaps after an update. The person knows about it.
@MainActor @Test func anOldQuestionDoesNotPopUpAgain() async {
    let mac = Launches()
    func ask(at asked: Double) {
        let question = AgentQuestion(session: "a", agent: .claude, asked: asked)
        mac.mac.agents.continuation.yield([AgentSession(id: "a", agent: .claude, state: .waitingForUser, since: Date(), question: question)])
    }
    func isAboutTheAgent(_ popUp: PopUp?) -> Bool { if case .agents = popUp { true } else { false } }
    await mac.clock.pass(5)
    let asked = mac.clock.steady + 1
    ask(at: asked)
    #expect(isAboutTheAgent(await mac.popUp(within: 20)))
    mac.mac = Mac()     // its list of agents can only be read once
    ask(at: asked)
    let old = await mac.popUp(within: 20) { app in
        #expect(app.status.questions.map(\.asked) == [asked], "the menu still says it")
        ask(at: mac.clock.steady)
        _ = await mac.clock.until(within: 20) { app.popUps?.popUp != nil }
        #expect(isAboutTheAgent(app.popUps?.popUp), "a new one")
    }
    #expect(old == nil)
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
    func setWake(at time: UInt64?) {}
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

/// It knows nothing of "Very hot". Until it is replaced, Yawn doesn't either.
@MainActor @Test func veryHotWaitsForTheNewHelper() async {
    let mac = Launches(), old = OldHelper()
    mac.blocker = RealBlocker(helper: HelperSleepBlocker(installer: Installed(), link: old, keepLink: old))
    mac.mac.state.heat = .serious
    mac.mac.agents.continuation.yield([AgentSession(id: "a", agent: .claude, state: .working, since: Date())])
    _ = await mac.popUp(within: 2) { app in
        #expect(await mac.clock.until(within: 600) { app.helperIsOutdated && app.status.decision == .allowSleep(.heat) })
        #expect(app.settings.heatLimit == .critical)
        mac.blocker = mac.parts
    }
    mac.mac = Mac()
    mac.mac.state.heat = .serious
    mac.mac.agents.continuation.yield([AgentSession(id: "a", agent: .claude, state: .working, since: Date())])
    _ = await mac.popUp(within: 2) { app in
        #expect(await mac.clock.until(within: 600) { app.status.decision == .hold(.agentsWorking) })
    }
    mac.end()
}

/// Cancel, or a password that changes nothing. The old helper goes on, so nothing may say that the Mac falls asleep.
@MainActor @Test(arguments: [HelperError.cancelled, .macOSRefused]) func anOldHelperWorksUntilItIsReplaced(error: HelperError) async {
    let mac = Launches(), old = OldHelper()
    mac.blocker = RealBlocker(helper: HelperSleepBlocker(installer: Installed(error: error), link: old, keepLink: old))
    mac.mac.agents.continuation.yield([AgentSession(id: "a", agent: .claude, state: .working, since: Date())])
    _ = await mac.popUp(within: 2) { app in
        _ = await mac.clock.until(within: 600) { await old.sent.contains(.hold) }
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
        _ = await mac.clock.until(within: 600) { await old.sent.dropFirst(before).last == .hold }
        #expect(app.helperIsOutdated)
        await app.run(.keepAwake)
        #expect(!app.helperIsOutdated && app.steps[.keepAwake] == .done)
    }
    mac.end()
}

// MARK: - The Mac slept in the middle of the work

/// A MacBook with an agent that never stops, and a helper that does what it is told.
@MainActor private final class Laptop: AgentMonitoring, MacSensing, Surroundings {
    nonisolated let agents = AsyncStream<[AgentSession]>.makeStream(), macs = AsyncStream<MacState>.makeStream(), screens = AsyncStream<Bool>.makeStream()
    private(set) var state = MacState()
    nonisolated func sessions() -> AsyncStream<[AgentSession]> { agents.stream }
    nonisolated func states() -> AsyncStream<MacState> { macs.stream }
    nonisolated func lidIsClosed() async -> Bool { await state.lidClosedSince != nil }
    nonisolated func frontApps() -> AsyncStream<pid_t?> { AsyncStream { $0.yield(50) } }
    nonisolated func screenVisible() -> AsyncStream<Bool> { screens.stream }
    func app(of question: AgentQuestion) -> HostApp? { nil }
    func open(_ app: HostApp) {}
    func change(_ how: (inout MacState) -> Void) { how(&state); macs.continuation.yield(state) }
}

@MainActor @Test(arguments: [SleepReason.heat, .batteryFloor], [true, false]) func yawnSaysByItselfWhyTheMacSlept(limit: SleepReason, popsUp: Bool) async {
    let mac = Laptop(), clock = PatientClock(step: 0.5), folder = FileManager.default.temporaryDirectory.appending(path: "yawn-popup-test-\(UUID())")
    defer { try? FileManager.default.removeItem(at: folder) }
    let app = Controller(Pieces(agents: mac, hooks: Parts(), installedAgents: { [.claude: .app] }, sensors: mac, blocker: Parts(), phone: nil,
                                login: PretendLogin(), clock: clock, folder: folder, sleepIsOff: { false }, open: { _ in },
                                forgetPreferences: {}, trashYawn: {}, quit: {}, surroundings: mac))
    app.settings.popsUp = popsUp
    var shown: [PopUp] = []
    func look(for seconds: Double) async {
        _ = await clock.until(within: seconds) {
            if let popUp = app.popUps?.popUp, shown.last != popUp { shown.append(popUp) }
            return false
        }
    }
    await app.start()
    mac.agents.continuation.yield([AgentSession(id: "a", agent: .claude, state: .working, since: Date())])
    mac.screens.continuation.yield(true)
    mac.change { _ in }
    #expect(await clock.until(within: 60) { app.status.decision == .hold(.agentsWorking) })
    mac.screens.continuation.yield(false)
    mac.change { $0.lidClosedSince = clock.now }
    await clock.pass(5)
    mac.change { if limit == .heat { $0.heat = .critical } else { $0.onBattery = true; $0.batteryPercent = 15 } }
    #expect(await clock.until(within: 60) { app.status.decision == .allowSleep(limit) && app.status.lastSleep == limit })
    clock.nap(3600)
    mac.change { $0 = MacState() }
    #expect(await clock.until(within: 60) { app.status.decision == .hold(.agentsWorking) }, "it goes on")
    await look(for: 30)
    #expect(shown.isEmpty, "macOS's login screen")
    mac.screens.continuation.yield(true)
    await look(for: 60)
    #expect(shown == (popsUp ? [.yawn(.cutOff(limit))] : []))
    #expect(app.popUps?.popUp == nil && app.status.cutOff == nil)
    app.settings.popsUp = true
    mac.screens.continuation.yield(false); await clock.pass(2); mac.screens.continuation.yield(true)
    await look(for: 60)
    #expect(shown.count == (popsUp ? 1 : 0), "only once")
    await app.stop()
}

/// Everything Yawn asks of the helper goes through here. If the choice got lost, "Very hot" would quietly mean "Hot".
@MainActor @Test func theChoiceOfHeatIsPassedOn() async throws {
    @MainActor final class Ear: SleepBlocking {
        var heard: [Heat] = []
        func status() async -> BlockerStatus { .ready }
        func prepare() async throws {}
        func setBlocked(_ blocked: Bool) async throws {}
        func hold(until heat: Heat) async throws { heard.append(heat) }
        func sleepNow() async throws {}
    }
    let ear = Ear(), blocker = RealBlocker(helper: ear, remove: {})
    for heat in [Heat.critical, .serious] { try await blocker.hold(until: heat) }
    #expect(ear.heard == [.critical, .serious])
}
