import Foundation
import Testing
import YawnCore
@testable import Yawn
@testable import YawnAgents
@testable import YawnUI

// What people do in an order nobody planned. The screens, the app and the agents' settings are the real ones, in a
// temporary folder. The rest is pretended.

private struct Quiet: AgentMonitoring, MacSensing, Surroundings {
    func sessions() -> AsyncStream<[AgentSession]> { AsyncStream { $0.yield([]) } }
    func states() -> AsyncStream<MacState> { AsyncStream { $0.yield(MacState()) } }
    func lidIsClosed() async -> Bool { false }
    func frontApps() -> AsyncStream<pid_t?> { AsyncStream { $0.yield(50) } }
    func screenVisible() -> AsyncStream<Bool> { AsyncStream { $0.yield(true) } }
    func app(of question: AgentQuestion) -> HostApp? { nil }
    func open(_ app: HostApp) {}
}

private actor Helper: RemovableBlocking {
    var error: (any Error)?, now = BlockerStatus.ready, isAsking = false
    func set(_ status: BlockerStatus, _ error: (any Error)? = nil) { now = status; self.error = error }
    func status() -> BlockerStatus { now }
    func prepare() throws { if let error { throw error }; now = .ready }
    func setBlocked(_ blocked: Bool) {}
    func sleepNow() {}
    /// The password window is open until the test cancels it.
    func uninstall() async throws {
        isAsking = true
        while isAsking { try await Task.sleep(for: .milliseconds(1)) }
        throw BlockerError.cancelled
    }
    func cancel() { isAsking = false }
    nonisolated var asksBeforeUninstall: Bool { false }
}

private final class Login: LoginItem {
    var state = LoginItemState.off
    func turnOn() { state = .on }
    func turnOff() { state = .off }
    func openSystemSettings() {}
}

/// Its iPhone never presses anything.
private final class Phone: PhonePairing, @unchecked Sendable {
    var isPaired = false
    func pairIfNeeded(replacing: Bool, newKey: Bool) { isPaired = true }
    func makeKeys(new: Bool) -> Bool { false }
    func unpair() -> Bool? { nil }
    func unpairIfUnused() -> Bool { isPaired = false; return true }
    func owner() -> ButtonOwner { .unknown }
    func events() -> AsyncStream<PhoneEvent> { AsyncStream { _ in } }
    func start(answer: @escaping @Sendable (PhoneEvent) async -> PhoneReply) async {}
    func stop() async {}
    func check() {}
}

@MainActor private final class Mac {
    let top = FileManager.default.temporaryDirectory.appending(path: "yawn-journey-\(UUID())")
    let login = Login(), helper = Helper(), hooks: HookInstaller, time = PatientClock(step: 5)
    var installed: [AgentKind: AgentForm] = [.claude: .app], phone: Phone?
    var settings: URL { top.appending(path: "claude/settings.json") }
    private(set) var app: Controller!

    init() throws {
        try FileManager.default.createDirectory(at: top.appending(path: "claude"), withIntermediateDirectories: true)
        let program = top.appending(path: "YawnHook")
        try Data("pretend".utf8).write(to: program)
        let paths = AgentPaths(claude: top.appending(path: "claude"), codex: top.appending(path: "codex"), yawn: top.appending(path: "Yawn"))
        hooks = HookInstaller(paths: paths, program: program) { _ in throw HookError.codexTooOld }
    }

    /// Yawn, opened again if it was open.
    func open() async {
        await app?.stop()
        app = Controller(Pieces(agents: Quiet(), hooks: hooks, installedAgents: { self.installed }, sensors: Quiet(), blocker: helper,
                                phone: phone.map { ($0, URL(filePath: "/")) }, login: login, clock: time, folder: top.appending(path: "Yawn"),
                                sleepIsOff: { false }, open: { _ in }, forgetPreferences: {}, trashYawn: {}, quit: {}, surroundings: Quiet()))
        app.popUps?.staysOpen(true)     // until the test closes it
        await app.start()
    }

    /// Whether Yawn says something about itself in this many seconds.
    func isTold(_ need: YawnNeed = .connection([.claude]), within seconds: Double = 200) async -> Bool {
        guard await time.until(within: seconds, { app.popUps?.popUp != nil }) else { return false }
        #expect(app.popUps?.popUp == .yawn(need))
        return true
    }

    /// Connected to Claude Code, and opened again since.
    static func connected() async throws -> Mac {
        let mac = try Mac()
        await mac.open()
        await mac.app.run(.claude)
        #expect(mac.app.steps[.claude] == .done)
        await mac.open()
        return mac
    }

    func setUp(only: [AgentKind]? = nil) -> SetupFlow {
        let pace = SetupFlow.Pace(lookAway: .zero, look: .zero, done: .milliseconds(20), search: .milliseconds(10), listen: .seconds(5))
        let flow = SetupFlow(controller: app, pace: pace, only: only)
        flow.start()
        return flow
    }

    func end() async { await app.stop(); try? FileManager.default.removeItem(at: top) }
}

@MainActor private func until(_ done: () -> Bool) async -> Bool {
    for _ in 0..<1000 { if done() { return true }; try? await Task.sleep(for: .milliseconds(2)) }
    return false
}

@MainActor struct JourneyTests {
    @Test(arguments: [false, true]) func closingSetupEarlyIsAnEndToo(theyTurnedItOff: Bool) async throws {
        let mac = try Mac()
        mac.phone = Phone()
        await mac.open()
        let flow = mac.setUp()
        #expect(await until { flow.page == .phone })
        #expect(mac.login.state == .off)
        if theyTurnedItOff { mac.app.opensAtLogin = true; mac.app.opensAtLogin = false }
        flow.close()        // the window's red button
        #expect(mac.app.opensAtLogin == !theyTurnedItOff)
        if !theyTurnedItOff { mac.app.opensAtLogin = false }
        for _ in 0..<2 {
            await mac.open()
            let again = mac.setUp()
            #expect(await until { again.page == .phone })
            again.close()
            #expect(mac.login.state == .off, "their choice")
        }
        await mac.end()
    }

    @Test(arguments: [false, true]) func restartingTheMacDuringSetupIsAnEndToo(theyTurnedItOff: Bool) async throws {
        let mac = try Mac()
        mac.phone = Phone()
        await mac.open()
        let flow = mac.setUp()
        #expect(await until { flow.page == .phone })
        if theyTurnedItOff { mac.app.opensAtLogin = true; mac.app.opensAtLogin = false }
        #expect(mac.login.state == .off)
        await mac.app.stop(macIsShuttingDown: true)     // the window is still open
        #expect((mac.login.state == .on) == !theyTurnedItOff)
        await mac.end()
    }

    @Test func restartingItBeforeYawnCanDoAnythingIsNot() async throws {
        let mac = try Mac()
        await mac.helper.set(.notInstalled)
        await mac.open()
        _ = mac.setUp()
        await mac.app.stop(macIsShuttingDown: true)
        #expect(mac.login.state == .off)
        await mac.end()
    }

    @Test func closingItBeforeYawnCanDoAnythingIsNot() async throws {
        let mac = try Mac()
        await mac.helper.set(.notInstalled)
        await mac.open()
        let flow = mac.setUp()
        #expect(flow.page == .password)
        flow.close()
        #expect(mac.login.state == .off)
        await mac.end()
    }

    @Test(arguments: [AgentForm.app, .command]) func anAgentNobodyUsedYetIsLeftOut(form: AgentForm) async throws {
        let mac = try Mac()
        mac.installed[.codex] = form        // but ~/.codex isn't there
        await mac.open()
        let flow = mac.setUp()
        #expect(await until { flow.page == .finish })
        #expect(flow.connected == [.claude] && flow.agents == [.claude] && flow.problem == nil && !mac.app.needsSetup)
        flow.close()
        // Codex was used for the first time.
        try FileManager.default.createDirectory(at: mac.top.appending(path: "codex"), withIntermediateDirectories: true)
        mac.app.cameToFront()
        #expect(await until { mac.app.steps[.codex] == .waiting && mac.app.needsSetup })
        await mac.end()
    }

    /// There is only ChatGPT for chatting, or nothing. Then Claude Code is installed while setup waits, and not opened.
    @Test(arguments: [true, false]) func goesOnWithAnAgentNobodyOpenedYet(installedLater: Bool) async throws {
        let mac = try Mac()
        mac.installed = installedLater ? [:] : [.claude: .command, .codex: .app]
        try FileManager.default.removeItem(at: mac.settings.deletingLastPathComponent())
        await mac.open()
        let flow = mac.setUp()
        if installedLater {
            #expect(await until { flow.page == .agents && flow.agents.isEmpty })
            mac.installed[.claude] = .command
        }
        #expect(await until { flow.page == .finish })
        #expect(flow.connected == [.claude] && flow.agents == [.claude] && !mac.app.needsSetup)
        #expect(try String(contentsOf: mac.settings, encoding: .utf8).contains("yawn-hook"))
        flow.close()
        await mac.end()
    }

    enum Loss: CaseIterable { case madeAnew, olderCopy, broken, turnedOff }

    @Test(arguments: Loss.allCases) func aLostConnectionIsToldOnce(how: Loss) async throws {
        let mac = try await Mac.connected(), connected = try Data(contentsOf: mac.settings)
        func lose() throws {
            switch how {
            case .madeAnew:
                try FileManager.default.removeItem(at: mac.settings.deletingLastPathComponent())
                try FileManager.default.createDirectory(at: mac.settings.deletingLastPathComponent(), withIntermediateDirectories: true)
            case .olderCopy: try Data(#"{"model":"opus"}"#.utf8).write(to: mac.settings)
            case .broken: try connected.dropLast(3).write(to: mac.settings)
            case .turnedOff: try (Data(#"{"disableAllHooks":true,"#.utf8) + connected.dropFirst()).write(to: mac.settings)
            }
        }
        #expect(!(await mac.isTold()))
        try lose()
        #expect(await mac.isTold(within: 2000), "while Yawn is open")
        await mac.open()
        #expect(await mac.isTold(), "nobody closed it, so nobody may have seen it")
        for _ in 0..<2 {
            mac.app.popUps?.putOff()
            #expect(mac.app.popUps?.popUp == nil)
            #expect(await mac.isTold(), "something was in the way")
        }
        mac.app.popUps?.putOff()
        await mac.open()
        #expect(await mac.isTold(), "nobody saw it")
        mac.app.popUps?.close()
        #expect(!(await mac.isTold(within: 800)))
        let left = try? Data(contentsOf: mac.settings)
        for _ in 0..<2 {
            await mac.open()
            #expect(!(await mac.isTold()))
        }
        #expect((try? Data(contentsOf: mac.settings)) == left, "it may be on purpose")
        #expect(mac.app.hasBegunSetup && mac.app.needsSetup)
        // Connected and lost once more.
        try connected.write(to: mac.settings)
        await mac.open()
        #expect(mac.app.steps[.claude] == .done)
        try lose()
        await mac.open()
        #expect(await mac.isTold())
        // The button opens setup, and that connects it.
        var flow: SetupFlow?
        mac.app.popUps?.showSetup = { flow = mac.setUp(only: $0) }
        mac.app.popUps?.open()
        if how == .madeAnew || how == .olderCopy {
            #expect(await until { flow?.page == .finish } && mac.app.steps[.claude] == .done)
        } else {
            #expect(await until { flow?.problem != nil })
            #expect((try? Data(contentsOf: mac.settings)) == left, "Yawn says what is in the way and leaves it alone")
        }
        flow?.close()
        await mac.end()
    }

    /// Yawn was updated, and the password for the new helper can wait, because the old one works.
    @Test func aLostConnectionIsToldAlsoWhileTheHelperNeedsAnUpdate() async throws {
        let mac = try await Mac.connected()
        await mac.helper.set(.outdated)
        await mac.open()
        #expect(await mac.isTold(.password, within: 1000))
        mac.app.popUps?.close()
        #expect(!(await mac.isTold(within: 800)))
        try Data("{}".utf8).write(to: mac.settings)
        #expect(await mac.isTold(within: 2000), "while Yawn is open")
        mac.app.popUps?.close()
        #expect(!(await mac.isTold(within: 800)), "each of them once")
        await mac.open()
        #expect(await mac.isTold(.password, within: 1000), "the update again when Yawn is opened, and only that")
        mac.app.popUps?.close()
        #expect(!(await mac.isTold(within: 800)))
        await mac.end()
    }

    /// Then nothing keeps the Mac awake, and that matters more.
    @Test func withoutAHelperThePasswordGoesFirst() async throws {
        let mac = try await Mac.connected()
        await mac.helper.set(.notInstalled)
        try Data("{}".utf8).write(to: mac.settings)
        await mac.open()
        #expect(await until { mac.app.popUps?.popUp == .yawn(.password) })
        mac.app.popUps?.close()
        #expect(!(await mac.isTold(within: 800)))
        await mac.end()
    }

    @Test func aFileThatIsJustBeingWrittenIsNoLoss() async throws {
        let mac = try await Mac.connected(), connected = try Data(contentsOf: mac.settings)
        try Data().write(to: mac.settings)
        await mac.open()
        await mac.time.pass(20)     // Yawn has looked once, and looks again after a minute
        #expect(mac.app.steps[.claude] == .waiting)
        try connected.write(to: mac.settings)
        #expect(!(await mac.isTold()))
        await mac.end()
    }

    @Test func updatingRemovingAndUninstallingAreNoLoss() async throws {
        let mac = try await Mac.connected()
        try Data("newer".utf8).write(to: mac.top.appending(path: "YawnHook"))
        await mac.open()
        #expect(!(await mac.isTold()) && mac.app.steps[.claude] == .done)
        try Data("{}".utf8).write(to: mac.settings)
        await mac.open()
        let removing = Task { await mac.app.remove() }
        #expect(!(await mac.isTold()), "Yawn is being removed")
        await mac.helper.cancel()
        await removing.value
        #expect(await mac.isTold(within: 2000), "they changed their mind")
        mac.installed = [:]
        await mac.open()
        #expect(!(await mac.isTold()), "Claude Code was uninstalled")
        await mac.end()
    }

    /// Someone who never gave the password still did begin.
    @Test func hearingOfALossDoesNotStartSetupAllOver() async throws {
        let mac = try Mac()
        await mac.helper.set(.notInstalled)
        await mac.open()
        await mac.app.run(.claude)
        try Data("{}".utf8).write(to: mac.settings)
        await mac.open()
        #expect(await mac.isTold())
        mac.app.popUps?.close()
        await mac.open()
        #expect(mac.app.hasBegunSetup)
        await mac.end()
    }
}
