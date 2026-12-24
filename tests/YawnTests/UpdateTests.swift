import AppKit
import Testing
import YawnCore
@testable import Yawn

// When a new version may go in. Nothing here touches the real Mac, the internet or Sparkle.

private final class Updates: Updating {
    let clock: PatientClock
    init(_ clock: PatientClock) { self.clock = clock }
    var isOn = true, canInstall = true, forgotten = 0, starts = 0
    /// When each try to install came.
    var installs: [Date] = [], installed: () -> Void = {}
    func start(ready: @escaping (@escaping () -> Void) -> Void) { starts += 1; ready { self.installs.append(self.clock.now); self.installed() } }
    func forget() { forgotten += 1 }
}

/// Everything around Yawn: idle, set up, and changed by the tests.
@MainActor private final class Around: AgentMonitoring, MacSensing {
    var working: [AgentSession] = [], mac = MacState()
    nonisolated func sessions() -> AsyncStream<[AgentSession]> { again { await self.working } }
    nonisolated func states() -> AsyncStream<MacState> { again { await self.mac } }
    nonisolated func lidIsClosed() async -> Bool { false }
    private nonisolated func again<Value: Sendable>(_ value: @escaping @Sendable () async -> Value) -> AsyncStream<Value> {
        AsyncStream { continuation in
            let task = Task { while !Task.isCancelled { continuation.yield(await value()); try? await Task.sleep(for: .milliseconds(5)) } }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

private actor Helper: RemovableBlocking {
    var now = BlockerStatus.ready, hangs = false
    private var asking: CheckedContinuation<Void, Never>?
    func status() async -> BlockerStatus {
        while hangs { try? await Task.sleep(for: .milliseconds(5)) }
        return now
    }
    func set(_ status: BlockerStatus) { now = status }
    func hang(_ now: Bool) { hangs = now }
    /// Both wait like the password window does.
    func prepare() async { await withCheckedContinuation { asking = $0 }; now = .ready }
    func uninstall() async { await withCheckedContinuation { asking = $0 }; now = .notInstalled }
    func answer() { asking?.resume(); asking = nil }
    func setBlocked(_ blocked: Bool) {}
    func sleepNow() {}
    nonisolated var asksBeforeUninstall: Bool { true }
}

/// Never put on screen, it only says that it is.
private final class PretendWindow: NSWindow {
    var shown = false, small = false
    override var isVisible: Bool { shown }
    override var isMiniaturized: Bool { small }
    init(_ style: NSWindow.StyleMask, shown: Bool = false, small: Bool = false) {
        super.init(contentRect: .zero, styleMask: style, backing: .buffered, defer: true)
        isReleasedWhenClosed = false
        (self.shown, self.small) = (shown, small)
    }
}

private final class Hooks: HookInstalling, @unchecked Sendable {
    var state = HookStatus.installed
    func status(of agent: AgentKind) -> HookStatus { state }
    func install(for agent: AgentKind) {}
    func uninstall(for agent: AgentKind) {}
    func refresh() {}
}

private struct Phone: PhonePairing {
    private let pipe = AsyncStream<PhoneEvent>.makeStream()
    func press(at now: Date) { pipe.continuation.yield(.wake(now)) }
    var isPaired: Bool { true }
    func pairIfNeeded(replacing: Bool, newKey: Bool) {}
    func makeKeys(new: Bool) -> Bool { false }
    func unpair() -> Bool? { nil }
    func unpairIfUnused() -> Bool { false }
    func owner() -> ButtonOwner { .unknown }
    func events() -> AsyncStream<PhoneEvent> { pipe.stream }
    func start(answer: @escaping @Sendable (PhoneEvent) async -> PhoneReply) async {}
    func stop() async {}
    func check() {}
}

private final class Login: LoginItem {
    var state = LoginItemState.on
    func turnOn() {}
    func turnOff() { state = .off }
    func openSystemSettings() {}
}

@MainActor private final class World {
    let around = Around(), helper = Helper(), hooks = Hooks(), phone = Phone(), updates: Updates, clock = PatientClock(step: 5, from: Date())
    init() { updates = Updates(clock) }
    let folder = FileManager.default.temporaryDirectory.appending(path: "yawn-update-test-\(UUID())")
    var inUse = false, quits = 0
    lazy var app = Controller(Pieces(
        agents: around, hooks: hooks, installedAgents: { [.claude: .app] }, sensors: around, blocker: helper,
        phone: (phone, URL(filePath: "/")), login: Login(), updates: updates, isInUse: { self.inUse }, clock: clock, folder: folder,
        sleepIsOff: { false }, open: { _ in }, forgetPreferences: {}, trashYawn: {}, quit: { self.quits += 1 }))

    func session(_ state: AgentSession.State, asks: Bool = false) -> AgentSession {
        AgentSession(id: "a", agent: .claude, state: state, since: clock.now,
                     question: asks ? AgentQuestion(session: "a", agent: .claude, asked: clock.steady) : nil)
    }
    /// Longer than the quiet moment an update waits for.
    func staysAway() async -> Bool { await clock.pass(200); return updates.installs.isEmpty }
    func installs() async -> Bool { await clock.until(within: 4000) { !updates.installs.isEmpty } }
    func end() async { await helper.answer(); await app.stop(); try? FileManager.default.removeItem(at: folder) }
}

@MainActor @Suite(.serialized) struct UpdateTests {
    @Test func aNewVersionGoesInOnceYawnIsIdle() async throws {
        let w = World(), began = w.clock.now
        await w.app.start()
        #expect(await w.installs())
        #expect(w.updates.installs[0].timeIntervalSince(began) >= 60)
        await w.end()
    }

    enum Busy: CaseIterable { case agentWorks, agentHasNoPower, question, lidClosed, window, setupStep, noPassword, switchedOff }

    @Test(arguments: Busy.allCases) func itWaitsWhile(_ busy: Busy) async {
        let w = World()
        var step: Task<Void, Never>?
        switch busy {
        case .agentWorks: w.around.working = [w.session(.working)]
        case .agentHasNoPower: w.around.working = [w.session(.working)]; w.around.mac = MacState(onBattery: true, batteryPercent: 5)
        // Long ago, so the minutes after it stopped are over.
        case .question: w.around.working = [w.session(.waitingForUser, asks: true)]; w.around.working[0].since = .distantPast
        case .lidClosed: w.around.mac = MacState(lidClosedSince: w.clock.now)
        case .window: w.inUse = true
        case .setupStep: await w.helper.set(.notInstalled)
        case .noPassword: await w.helper.set(.notInstalled)     // the new version would open setup
        case .switchedOff: w.app.updatesItself = false
        }
        if busy == .setupStep { step = Task { await w.app.run(.keepAwake) }; await Task.yield() }
        await w.app.start()
        #expect(await w.staysAway())

        w.around.working = []; w.around.mac = MacState(); w.inUse = false
        w.hooks.state = .installed
        w.app.updatesItself = true
        await w.helper.answer()
        await step?.value
        if busy == .noPassword { await w.helper.set(.ready); w.app.cameToFront() }
        #expect(await w.installs(), "and goes in afterwards")
        await w.end()
    }

    @Test func aWorkingAgentDoesNotHoldItUpWhileYawnIsTurnedOff() async {
        let w = World()
        w.app.settings.enabled = false
        w.around.working = [w.session(.working)]
        await w.app.start()
        #expect(await w.installs())
        await w.end()
    }

    @Test func itWaitsForTheMinutesAfterAnAgent() async {
        let w = World(), stopped = w.session(.waitingForUser)
        w.around.working = [stopped]
        await w.app.start()
        #expect(await w.installs())
        #expect(w.updates.installs[0].timeIntervalSince(stopped.since) >= 340, "five minutes, then a quiet moment")
        await w.end()
    }

    @Test func itWaitsForTheMinutesAfterAWake() async {
        let w = World()
        w.inUse = true      // until the press has arrived
        await w.app.start()
        let pressed = w.clock.now
        w.phone.press(at: pressed)
        _ = await w.clock.until(within: 200) { w.app.status.decision == .hold(.phoneInUse) }
        w.inUse = false
        #expect(await w.installs())
        #expect(w.updates.installs[0].timeIntervalSince(pressed) >= 340)
        await w.end()
    }

    /// The lid is open, so nothing else holds the update up.
    @Test func itWaitsWhileTheMacOnlyWakesForAMoment() async {
        let w = World()
        await w.app.start()
        for awake in [5.0, 20, 10, 40, 5, 15, 25, 5] {
            w.clock.nap(600)
            await w.clock.pass(awake)
        }
        #expect(w.updates.installs.isEmpty)
        w.clock.nap(600)
        #expect(await w.installs(), "somebody uses the Mac again")
        await w.end()
    }

    /// Yawn is asked to quit a moment after it said yes, and by then something else may have begun.
    @Test func workThatBeginsInTheLastMomentWins() async {
        let w = World()
        let delegate = AppDelegate()
        delegate.controller = w.app
        delegate.started = true
        var idle: Bool?, busy: Bool?, loggingOut: Bool?, reply: NSApplication.TerminateReply?
        w.updates.installed = {
            guard idle == nil else { return }
            idle = w.app.updateCameTooLate()
            w.inUse = true
            busy = w.app.updateCameTooLate()
            loggingOut = w.app.updateCameTooLate(macOSAsked: true)
            reply = delegate.applicationShouldTerminate(.shared)
        }
        #expect(!w.app.updateCameTooLate())
        await w.app.start()
        #expect(await w.installs())
        #expect(idle == false && busy == true && loggingOut == false)
        #expect(reply == .terminateCancel)
        w.updates.installs = []
        #expect(await w.staysAway())
        #expect(!w.app.updateCameTooLate(), "only for a moment, or the user couldn't quit")
        w.inUse = false
        #expect(await w.installs(), "it tries again")
        await w.end()
    }

    @Test func nothingIsInstalledWhileOrAfterRemovingYawn() async {
        let w = World()
        await w.app.start()
        let removing = Task { await w.app.remove() }
        #expect(await w.staysAway())
        #expect(w.updates.forgotten == 0, "the user can still say no")
        await w.helper.answer()
        await removing.value
        #expect(await w.staysAway())
        #expect(w.updates.forgotten == 1)
        w.app.updatesItself = false
        #expect(w.app.updatesItself == true, "nothing is saved any more")
        await w.end()
    }

    @Test func theSwitchIsOnlyThereIfYawnCanUpdateItself() async {
        let w = World()
        #expect(w.app.updatesItself == true)
        w.app.updatesItself = false
        #expect(w.app.updatesItself == false && !w.updates.isOn)
        #expect(realUpdates() == nil, "no key in the tests' Info.plist")
        let folder = w.folder
        w.updates.canInstall = false
        let blocked = Controller(Pieces(agents: w.around, hooks: w.hooks, installedAgents: { [:] }, sensors: w.around, blocker: w.helper, phone: nil,
                                        login: Login(), updates: w.updates, folder: folder, sleepIsOff: { false }, open: { _ in },
                                        forgetPreferences: {}, trashYawn: {}, quit: {}))
        blocked.updatesItself = true
        #expect(blocked.updatesItself == nil && blocked.accountCannotUpdate && !w.updates.isOn)
        let without = Controller(Pieces(agents: w.around, hooks: w.hooks, installedAgents: { [:] }, sensors: w.around, blocker: w.helper, phone: nil,
                                        login: Login(), folder: folder, sleepIsOff: { false }, open: { _ in }, forgetPreferences: {}, trashYawn: {}, quit: {}))
        without.updatesItself = true
        #expect(without.updatesItself == nil && !without.accountCannotUpdate)
    }

    @Test func onlyACopyInApplicationsUpdatesItself() {
        let updates = Updates(PatientClock(step: 1))
        #expect(Pieces.updates(at: "/Applications/Yawn.app") { updates } === updates)
        #expect(Pieces.updates(at: "/Users/me/Downloads/Yawn.app") { updates } == nil)
    }

    /// A mistake in one version must not keep the next one away, which may be the one that mends it.
    @Test func aStepThatNeverEndsDoesNotKeepNewVersionsAway() async {
        let w = World()
        await w.helper.hang(true)
        let start = Task { await w.app.start() }
        for _ in 0..<500 where w.updates.starts == 0 { try? await Task.sleep(for: .milliseconds(2)) }
        #expect(w.updates.starts == 1, "it is looked for and downloaded, and goes in when Yawn quits")
        #expect(await w.staysAway(), "but not while Yawn is still starting")
        await w.helper.hang(false)
        await start.value
        #expect(await w.installs())
        #expect(w.updates.starts == 1)
        await w.end()
    }

    @Test func openWindowsCountAsInUse() {
        func inUse(_ windows: PretendWindow...) -> Bool { Pieces.isInUse(keyWindow: nil, windows: windows) }
        #expect(!inUse())
        #expect(!inUse(PretendWindow(.titled)), "closed")
        #expect(!inUse(PretendWindow(.borderless, shown: true)), "the menu bar icon and the pop-up")
        #expect(inUse(PretendWindow(.borderless, shown: true), PretendWindow([.titled, .closable], shown: true)))
        #expect(inUse(PretendWindow(.titled, small: true)), "in the Dock")
        #expect(Pieces.isInUse(keyWindow: PretendWindow(.borderless), windows: []), "the open menu")
    }

    @Test func itDoesNotEvenLookIfThisAccountMayNotChangeYawn() async {
        let w = World()
        w.updates.canInstall = false
        await w.app.start()
        #expect(await w.staysAway())
        await w.end()
    }

    @Test func theAppAndItsFolderBothHaveToAllowIt() throws {
        let files = FileManager.default, folder = files.temporaryDirectory.appending(path: "yawn-place-test-\(UUID())")
        let app = folder.appending(path: "Yawn.app")
        try files.createDirectory(at: app, withIntermediateDirectories: true)
        func allow(_ place: URL, _ rights: Int) throws { try files.setAttributes([.posixPermissions: rights], ofItemAtPath: place.path) }
        #expect(canReplace(app))
        try allow(app, 0o555)
        #expect(!canReplace(app))
        try allow(app, 0o755)
        try allow(folder, 0o555)
        #expect(!canReplace(app))
        try allow(folder, 0o755)
        try files.removeItem(at: folder)
    }
}
