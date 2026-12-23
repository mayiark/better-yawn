import Foundation
import Observation
import os
import Testing
import YawnCore
@testable import Yawn
@testable import YawnPower
@testable import YawnUI

// Something other than Yawn turned sleep off. Yawn's real parts, the helper's own rules included, on a pretend Mac.
// Lease.swift here is a link to the real helper's file, as in YawnPowerTests.

private final class PretendMac: PowerControl, @unchecked Sendable {
    private struct State { var disabled = true, marker = false, broken = false, otherAppIsQuick = false, lidIsClosed = false }
    private let state = OSAllocatedUnfairLock(initialState: State())
    var disabled: Bool { get { state.withLock { $0.disabled } } set { state.withLock { $0.disabled = newValue } } }
    var broken: Bool { get { state.withLock { $0.broken } } set { state.withLock { $0.broken = newValue } } }
    /// Turns sleep off again before anybody can look.
    var otherAppIsQuick: Bool { get { state.withLock { $0.otherAppIsQuick } } set { state.withLock { $0.otherAppIsQuick = newValue } } }

    func danger() -> Danger { Danger(battery: .none, criticalHeat: false) }
    func isSleepDisabled() -> Bool? { disabled }
    func setSleepDisabled(_ value: Bool) -> Bool {
        state.withLock {
            if !$0.broken { $0.disabled = value || $0.otherAppIsQuick }
            return !$0.broken
        }
    }
    func lidIsClosed() -> Bool? { state.withLock { $0.lidIsClosed } }
    func close(_ closed: Bool) { state.withLock { $0.lidIsClosed = closed } }
    func shouldSleepWithLid() -> Bool { false }
    func sleepNow() -> Bool { false }
    func hasMarker() -> Bool { state.withLock { $0.marker } }
    func setMarker(_ present: Bool) -> Bool { state.withLock { $0.marker = present }; return true }
}

/// The helper without the connection to it, and how it gets onto the Mac.
private actor PretendHelper: HelperLinking {
    private let lease: Lease<String>
    private(set) var sent: [HelperOp] = []
    var isOld = false
    init(_ mac: PretendMac) { lease = Lease(power: mac, now: { 0 }) }

    func send(_ op: HelperOp, _ connection: ConnectionEnds?) throws -> UInt64 {
        sent.append(op)
        let worked = switch op {
        case .hold: lease.hold("Yawn")
        case .release: lease.release("Yawn")
        case .allowSleep where isOld: throw HelperError.noAnswer
        case .allowSleep: lease.allowSleep()
        case .sleepNow, .keepConnection: false
        }
        if !worked { throw HelperError.refused }
        return isOld ? HelperWire.version - 1 : HelperWire.version
    }
    func set(isOld: Bool) { self.isOld = isOld }
    func someoneElse(works: Bool) -> Bool { works ? lease.hold("another Yawn") : lease.release("another Yawn") }
    var asked: Int { sent.count { $0 == .allowSleep } }
}

private final class Installer: HelperInstalling, @unchecked Sendable {
    private struct State { var isThere = true, answer: HelperError?, windows = 0, waits = false }
    private let state = OSAllocatedUnfairLock(initialState: State()), helper: PretendHelper
    init(_ helper: PretendHelper) { self.helper = helper }
    var isThere: Bool { get { state.withLock { $0.isThere } } set { state.withLock { $0.isThere = newValue } } }
    var answer: HelperError? { get { state.withLock { $0.answer } } set { state.withLock { $0.answer = newValue } } }
    /// How often the password window came, and whether it stays open for now.
    var windows: Int { state.withLock { $0.windows } }
    var waits: Bool { get { state.withLock { $0.waits } } set { state.withLock { $0.waits = newValue } } }

    func status() -> BlockerStatus { isThere ? .ready : .notInstalled }
    func install() async throws {
        state.withLock { $0.windows += 1 }
        while waits { try? await Task.sleep(for: .milliseconds(1)) }
        if let answer { throw answer }
        isThere = true
        await helper.set(isOld: false)
    }
    func remove() async throws { isThere = false }
    func leftovers() -> Bool { isThere }
}

private struct Senses: AgentMonitoring, MacSensing, Surroundings {
    let feed = AsyncStream<[AgentSession]>.makeStream(), lid = AsyncStream<MacState>.makeStream(), mac: PretendMac
    func sessions() -> AsyncStream<[AgentSession]> { feed.stream }
    func states() -> AsyncStream<MacState> { lid.continuation.yield(MacState()); return lid.stream }
    func lidIsClosed() async -> Bool { mac.lidIsClosed() == true }
    func frontApps() -> AsyncStream<pid_t?> { AsyncStream { $0.yield(50) } }
    func screenVisible() -> AsyncStream<Bool> { AsyncStream { $0.yield(true) } }
    func app(of question: AgentQuestion) -> HostApp? { nil }
    func open(_ app: HostApp) {}
}

private struct Hooks: HookInstalling {
    func status(of agent: AgentKind) -> HookStatus { .installed }
    func refresh() {}
    func install(for agent: AgentKind) {}
    func uninstall(for agent: AgentKind) {}
}

private final class Login: LoginItem {
    var state = LoginItemState.on
    func turnOn() {}
    func turnOff() { state = .off }
    func openSystemSettings() {}
}

private struct QuickClock: TimeKeeping {
    var now: Date { Date() }
    var steady: Double { ProcessInfo.processInfo.systemUptime }
    var timeAsleep: Double { 0 }
    func sleep(_ seconds: Double) async throws { try await Task.sleep(for: .milliseconds(seconds >= 8 ? 50 : 10)) }
}

/// 500 times as fast as real time. Ten minutes take 1.2 seconds.
private struct FastClock: TimeKeeping {
    var now: Date { Date() }
    var steady: Double { ProcessInfo.processInfo.systemUptime * 500 }
    var timeAsleep: Double { 0 }
    func sleep(_ seconds: Double) async throws { try await Task.sleep(for: .milliseconds(seconds * 2)) }
}

@MainActor private final class Around {
    let mac: PretendMac, senses: Senses, helper: PretendHelper, installer: Installer, folder: URL
    /// What macOS says instead, in the order it is asked. The last one stays.
    var says: [Bool?] = []
    let app: Controller

    init(_ folder: URL = FileManager.default.temporaryDirectory.appending(path: "yawn-sleep-off-test-\(UUID())"), popsUp: Bool = false) {
        self.folder = folder
        let mac = PretendMac()
        self.mac = mac
        senses = Senses(mac: mac)
        helper = PretendHelper(mac)
        installer = Installer(helper)
        let real = HelperSleepBlocker(installer: installer, link: helper, keepLink: helper, allowLink: helper)
        nonisolated(unsafe) weak var me: Around?
        app = Controller(Pieces(
            agents: senses, hooks: Hooks(), installedAgents: { [:] }, sensors: senses, blocker: RealBlocker(helper: real), phone: nil, login: Login(),
            clock: popsUp ? FastClock() : QuickClock(), folder: folder,
            sleepIsOff: { if let me, !me.says.isEmpty { me.says.count > 1 ? me.says.removeFirst() : me.says[0] } else { mac.disabled } },
            sleepIsOffForYawn: { mac.hasMarker() }, allowSleep: { try await real.allowSleep() },
            open: { _ in }, forgetPreferences: {}, trashYawn: {}, quit: {}, surroundings: popsUp ? senses : nil))
        app.popUps?.staysOpen(true)     // until the test closes it
        me = self
    }

    enum Before: CaseIterable { case works, isMissing, isOld }
    func start(_ helperBefore: Before = .works) async {
        installer.isThere = helperBefore != .isMissing
        await helper.set(isOld: helperBefore == .isOld)
        await app.start()
    }
    func agent(works: Bool) { senses.feed.continuation.yield(works ? [AgentSession(id: "a", agent: .claude, state: .working, since: Date())] : []) }
    func lid(isClosed: Bool) {
        mac.close(isClosed)
        senses.lid.continuation.yield(MacState(lidClosedSince: isClosed ? Date() : nil))
    }
    func until(_ done: () async -> Bool) async -> Bool {
        for _ in 0..<2000 { if await done() { return true }; try? await Task.sleep(for: .milliseconds(2)) }
        return false
    }
    var choices: [String] { MenuCard(app, enterPassword: {}, openSetup: {}, openSettings: {}).choices.map(\.title) }
    func end() async { await app.stop(); try? FileManager.default.removeItem(at: folder) }
}

@MainActor struct SleepIsOffTests {
    private static let ask = ["Turn sleep back on", "Leave it", "Settings", "Quit Yawn"]

    @Test func onlyIfItIsSomebodyElses() async {
        let around = Around()
        #expect(around.app.sleepIsOffElsewhere)
        _ = around.mac.setMarker(true)
        #expect(!around.app.sleepIsOffElsewhere, "Yawn is holding, letting go, or was stopped meanwhile")
        _ = around.mac.setMarker(false)
        for says in [[false], [nil], [true, false]] {       // the last one: the helper let go between the two looks
            around.says = says
            #expect(!around.app.sleepIsOffElsewhere)
        }
        await around.end()
    }

    @Test func theChoiceToLeaveItStays() async {
        let first = Around()
        await first.start()
        #expect(first.app.asksAboutSleep && first.choices == Self.ask)
        first.app.knowsSleepIsOff = true
        await first.app.stop()
        let next = Around(first.folder)
        await next.start()
        #expect(next.app.sleepIsOffElsewhere && !next.app.asksAboutSleep && next.mac.disabled)
        await next.end()
    }

    /// Also for someone who wanted to leave it at first.
    @Test(arguments: Around.Before.allCases, [true, false]) private func turnsItBackOn(helper: Around.Before, known: Bool) async {
        let around = Around(), app = around.app
        await around.start(helper)
        app.knowsSleepIsOff = known
        let other: [Around.Before: String] = known ? [.isOld: "Enter password", .isMissing: "Finish setup"] : [:]
        #expect(app.sleepIsOffNow && around.choices.first == other[helper] ?? "Turn sleep back on")
        await app.turnSleepBackOn()
        #expect(!around.mac.disabled && !around.mac.hasMarker() && app.steps[.keepAwake] == .done)
        #expect(around.installer.windows == (helper == .works ? 0 : 1), "the password only if the helper needs it")
        #expect(app.sleepTrouble == nil && !app.sleepIsOffNow && !around.choices.contains("Turn sleep back on"))
        #expect(!app.knowsSleepIsOff, "if it's ever off again, that is news")
        await around.end()
    }

    @Test(arguments: [Around.Before.isMissing, .isOld]) private func cancelChangesNothing(helper: Around.Before) async {
        let around = Around(), app = around.app
        await around.start(helper)
        around.installer.answer = .cancelled
        for _ in 0..<2 {
            await app.turnSleepBackOn()
            #expect(around.mac.disabled && app.steps[.keepAwake] == .waiting && app.sleepTrouble == nil)
            #expect(app.menuLook.words == .sleepIsOff(nil) && around.choices == Self.ask)
        }
        #expect(await around.helper.asked == 0 && around.installer.windows == 2)
        around.installer.answer = nil
        await app.turnSleepBackOn()
        #expect(!around.mac.disabled)
        await around.end()
    }

    /// Then the menu says what went wrong with the password, like in setup.
    @Test func aHelperThatCannotBeInstalled() async {
        let around = Around(), app = around.app
        await around.start(.isMissing)
        around.installer.answer = .macOSRefused
        await app.turnSleepBackOn()
        #expect(around.mac.disabled && app.passwordProblem?.isEmpty == false && around.choices.first == "Try again")
        await around.end()
    }

    /// The other app's block does the job while the agent works. After that, sleep comes back.
    @Test func theWorkGoesOn() async {
        let around = Around(), app = around.app
        await around.start()
        around.agent(works: true)
        #expect(await around.until { await around.helper.sent.contains(.hold) })
        #expect(app.sleepIsOffElsewhere && !app.sleepIsOffNow, "the menu is about the agent now")
        await app.turnSleepBackOn()
        #expect(around.mac.disabled && around.mac.hasMarker() && !app.sleepIsOffElsewhere && app.sleepTrouble == nil)
        #expect(app.status.decision == .hold(.agentsWorking) && app.status.problem == nil)
        around.agent(works: false)
        #expect(await around.until { !around.mac.disabled })
        #expect(app.sleepTrouble == nil && !app.sleepIsOffNow)
        await around.end()
    }

    /// Then the closed Mac stayed awake after the work, and whoever opens it again wants to know why.
    @Test(arguments: [true, false], [true, false]) func aClosedMacCouldNotSleepBecauseOfIt(leavesIt: Bool, popsUp: Bool) async {
        let around = Around(popsUp: popsUp), app = around.app
        await around.start()
        around.agent(works: true)
        #expect(await around.until { await around.helper.sent.contains(.hold) })
        around.lid(isClosed: true)
        around.agent(works: false)
        #expect(await around.until { app.status.problem != nil })
        around.lid(isClosed: false)
        #expect(await around.until { app.status.mac.lidIsOpen })
        #expect(app.menuLook.words == .sleepIsOff(nil) && around.choices == Self.ask)
        if popsUp { #expect(await around.until { app.popUps?.popUp == .yawn(.sleep) }) }
        if leavesIt { app.knowsSleepIsOff = true } else { await app.turnSleepBackOn() }
        #expect(app.menuLook.words == .init(title: "No agents are working", text: leavesIt ? MenuWords.sleepStaysOff + "." : "Your Mac goes to sleep when you close the lid."))
        #expect(around.mac.disabled == leavesIt)
        await around.end()
    }

    @Test func anotherUsersWorkGoesOnToo() async {
        let around = Around(), app = around.app
        await around.start()
        #expect(await around.helper.someoneElse(works: true))
        await app.turnSleepBackOn()
        #expect(around.mac.disabled && !app.sleepIsOffNow && app.sleepTrouble == nil)
        #expect(await around.helper.someoneElse(works: false))
        #expect(!around.mac.disabled)
        await around.end()
    }

    /// Before Yawn has looked, or a moment later. The open menu hears of it.
    @Test(arguments: [true, false]) func anotherAppTurnsItOffAgain(atOnce: Bool) async {
        let around = Around(), app = around.app
        await around.start()
        app.knowsSleepIsOff = true
        around.mac.otherAppIsQuick = atOnce
        let turning = Task { await app.turnSleepBackOn() }
        if !atOnce {
            #expect(await around.until { !around.mac.disabled })
            await turning.value
            #expect(app.sleepTrouble == nil && !app.sleepIsOffNow)
            around.mac.disabled = true
        }
        #expect(await around.until { app.sleepTrouble == .offAgain })
        #expect(app.menuLook.words == .sleepIsOff(.offAgain) && around.choices == Self.ask)
        // The user quit that app. The next look at the menu has nothing to say.
        around.mac.otherAppIsQuick = false
        around.mac.disabled = false
        app.cameToFront()
        #expect(app.sleepTrouble == nil && !app.sleepIsOffNow)
        await around.end()
    }

    @Test func saysIfItDidNotWork() async {
        let around = Around(), app = around.app
        await around.start()
        around.mac.broken = true
        await app.turnSleepBackOn()
        #expect(app.sleepTrouble == .failed && app.menuLook.words == .sleepIsOff(.failed) && around.choices == Self.ask)
        around.mac.broken = false
        await app.turnSleepBackOn()
        #expect(app.sleepTrouble == nil && !around.mac.disabled)
        await around.end()
    }

    @Test(arguments: [Around.Before.works, .isMissing]) private func clickingTwiceIsClickingOnce(helper: Around.Before) async {
        let around = Around(), app = around.app
        await around.start(helper)
        around.installer.waits = true
        var clicks = 0
        let both = (0..<2).map { _ in Task { await app.turnSleepBackOn(); clicks += 1 } }
        if helper == .isMissing { #expect(await around.until { around.installer.windows == 1 && clicks == 1 }, "the second one is over") }
        around.installer.waits = false
        for click in both { await click.value }
        #expect(!around.mac.disabled && around.installer.windows == (helper == .works ? 0 : 1))
        #expect(await around.helper.asked == 1)
        await around.end()
    }

    /// Before the click, or while macOS asks for the password.
    @Test(arguments: [true, false]) func nothingHappensWhileYawnIsRemoved(before: Bool) async {
        let around = Around(), app = around.app
        await around.start(before ? .works : .isMissing)
        around.installer.waits = true
        let click = before ? nil : Task { await app.turnSleepBackOn() }
        if !before { #expect(await around.until { around.installer.windows == 1 }) }
        await app.remove()
        #expect(app.removal != .no && !app.sleepIsOffElsewhere && !around.choices.contains("Turn sleep back on"))
        around.installer.waits = false
        await click?.value
        await app.turnSleepBackOn()
        #expect(await around.helper.asked == 0)
        #expect(around.mac.disabled && app.sleepTrouble == nil)
        #expect(!FileManager.default.fileExists(atPath: around.folder.appending(path: "state.json").path))
        await around.end()
    }

    // MARK: The pop-up

    @Test(arguments: [true, false]) func aPopUpSaysItOnce(leavesIt: Bool) async {
        let around = Around(popsUp: true), app = around.app
        await around.start()
        try? await Task.sleep(for: .milliseconds(600))
        #expect(app.popUps?.popUp == nil, "five minutes aren't enough")
        #expect(await around.until { app.popUps?.popUp == .yawn(.sleep) })
        app.popUps?.close()
        if !leavesIt { await app.turnSleepBackOn() }
        #expect(app.knowsSleepIsOff == leavesIt && around.mac.disabled == leavesIt)
        for works in [true, false] { around.agent(works: works); try? await Task.sleep(for: .milliseconds(1000)) }
        #expect(app.popUps?.popUp == nil, "never again")
        await around.end()
    }

    /// Another app did it for a moment, or the user wants it, or an agent is working and nothing would sleep anyway.
    @Test(arguments: 0..<3) func noPopUpWithoutAReason(why: Int) async {
        let around = Around(popsUp: true), app = around.app
        await around.start()
        switch why {
        case 0: around.mac.disabled = false; try? await Task.sleep(for: .milliseconds(1800)); around.mac.disabled = true
        case 1: app.knowsSleepIsOff = true
        default: break
        }
        for _ in 0..<(why == 0 ? 11 : 18) {
            if why == 2 { around.agent(works: true) }       // the real watcher repeats itself too
            try? await Task.sleep(for: .milliseconds(100))
        }
        #expect(app.popUps?.popUp == nil)
        if why == 2 {
            around.agent(works: false)
            #expect(await around.until { app.popUps?.popUp == .yawn(.sleep) }, "but afterwards")
        }
        await around.end()
    }

    /// macOS tells nobody that sleep is on or off, so Yawn has to.
    @Test func theOpenMenuNoticesIt() async {
        let around = Around(), app = around.app
        await around.start()
        let menu = OpenMenu(app)
        #expect(menu.words == .sleepIsOff(nil))
        await app.turnSleepBackOn()
        #expect(await around.until { menu.words?.title == "No agents are working" })
        around.mac.disabled = true
        #expect(await around.until { menu.words == .sleepIsOff(.offAgain) })
        app.knowsSleepIsOff = true
        #expect(await around.until { menu.words?.text == "Sleep is turned off on this Mac, so it stays awake." })
        await around.end()
    }
}

/// Follows Yawn like the real menu does.
@MainActor private final class OpenMenu {
    private let app: Controller
    private(set) var words: MenuWords?
    init(_ app: Controller) { self.app = app; follow() }
    private func follow() {
        withObservationTracking { words = app.menuLook.words } onChange: { [weak self] in Task { @MainActor in self?.follow() } }
    }
}
