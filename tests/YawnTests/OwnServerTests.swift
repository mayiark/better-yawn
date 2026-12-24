import Foundation
import Testing
import YawnCore
@testable import Yawn

private struct Quiet: AgentMonitoring, MacSensing {
    func sessions() -> AsyncStream<[AgentSession]> { AsyncStream { $0.yield([]) } }
    func states() -> AsyncStream<MacState> { AsyncStream { $0.yield(MacState()) } }
    func lidIsClosed() async -> Bool { false }
}

private struct Helper: RemovableBlocking {
    func status() -> BlockerStatus { .ready }
    func prepare() {}
    func setBlocked(_ blocked: Bool) {}
    func sleepNow() {}
    func uninstall() {}
    var asksBeforeUninstall: Bool { false }
}

private struct Hooks: HookInstalling {
    func status(of agent: AgentKind) -> HookStatus { .agentMissing }
    func install(for agent: AgentKind) {}
    func uninstall(for agent: AgentKind) {}
    func refresh() {}
}

private struct Login: LoginItem {
    var state: LoginItemState { .off }
    func turnOn() {}
    func turnOff() {}
    func openSystemSettings() {}
}

private struct Clock: TimeKeeping {
    var now: Date { Date() }
    var steady: Double { ProcessInfo.processInfo.systemUptime }
    var timeAsleep: Double { 0 }
    func sleep(_ seconds: Double) async throws { try await Task.sleep(for: seconds == 30 ? .seconds(1) : .milliseconds(seconds >= 8 ? 50 : 1)) }
}

/// The user never adds it.
private struct Shortcut: ShortcutMaking {
    func add() -> Bool { false }
    func isThere() -> Bool { false }
    func wasAdded() -> Bool { false }
    func file() -> URL { URL(filePath: "/") }
    func delete(_ file: URL) {}
    func clean() {}
}

/// An iPhone link with two servers to choose from. Every other address is wrong.
@MainActor private final class Phone: PhonePairing, ServerChoosing, @unchecked Sendable {
    nonisolated(unsafe) var isPaired = false, ownServer: URL?, failure: (any Error)?
    nonisolated static let own = URL(string: "https://yawn.example.invalid")!
    private nonisolated let feed = AsyncStream<PhoneEvent>.makeStream()
    nonisolated func press() { feed.continuation.yield(.wake(Date())) }

    nonisolated func server(at typed: String) async throws -> URL? {
        if typed.isEmpty { return nil }
        if typed == Self.own.absoluteString { return Self.own }
        throw ServerProblem.noAnswer
    }
    nonisolated func use(_ server: URL?) async throws {
        if let failure { throw failure }
        (ownServer, isPaired) = (server, false)
    }

    nonisolated func pairIfNeeded(replacing: Bool, newKey: Bool) { isPaired = true }
    nonisolated func makeKeys(new: Bool) -> Bool { isPaired = true; return false }
    nonisolated func unpair() -> Bool? { isPaired = false; return true }
    nonisolated func unpairIfUnused() -> Bool { isPaired = false; return true }
    nonisolated func owner() -> ButtonOwner { .thisMac }
    nonisolated func events() -> AsyncStream<PhoneEvent> { feed.stream }
    nonisolated func start(answer: @escaping @Sendable (PhoneEvent) async -> PhoneReply) async {}
    nonisolated func stop() async {}
    nonisolated func check() {}
}

@MainActor struct OwnServerTests {
    private let phone = Phone(), folder = FileManager.default.temporaryDirectory.appending(path: "yawn-own-server-\(UUID())")

    private func controller(_ servers: (any ServerChoosing)?, _ shortcut: (any ShortcutMaking)? = nil) -> Controller {
        Controller(Pieces(agents: Quiet(), hooks: Hooks(), installedAgents: { [:] }, sensors: Quiet(), blocker: Helper(),
                          phone: (phone, URL(filePath: "/")), servers: servers, ownShortcut: shortcut, login: Login(), clock: Clock(), folder: folder,
                          sleepIsOff: { false }, open: { _ in }, forgetPreferences: {}, trashYawn: {}, quit: {}))
    }

    private func until(_ done: () -> Bool) async -> Bool {
        for _ in 0..<1000 { if done() { return true }; try? await Task.sleep(for: .milliseconds(2)) }
        return false
    }

    /// Someone whose iPhone wakes this Mac.
    private func setUp() async -> Controller {
        let app = controller(phone)
        await app.start()
        let step = Task { await app.run(.phone) }
        _ = await until { phone.isPaired }
        phone.press()
        await step.value
        #expect(app.phoneIsPaired && app.steps[.phone] == .done && app.ownServer == "")
        return app
    }

    private func end(_ app: Controller) async { await app.stop(); try? FileManager.default.removeItem(at: folder) }

    @Test func aWrongAddressChangesNothing() async {
        let app = await setUp()
        #expect(await app.useServer("https://typo.example.invalid") == .noAnswer)
        #expect(app.phoneIsPaired && app.steps[.phone] == .done && app.ownServer == "" && phone.isPaired)
        for (failure, problem) in [(CocoaError(.fileWriteUnknown), .notSaved), (DiskIsFull(), .diskFull)] as [(any Error, ServerProblem)] {
            phone.failure = failure
            #expect(await app.useServer(Phone.own.absoluteString) == problem)
            #expect(app.phoneIsPaired && app.steps[.phone] == .done && app.ownServer == "" && phone.isPaired)
        }
        #expect(await app.useServer("") == nil, "that is the one in use")
        #expect(app.phoneIsPaired && phone.isPaired)
        await end(app)
    }

    @Test func thereAndBackTheIPhoneIsSetUpAgainEachTime() async {
        let app = await setUp()
        for (typed, now) in [(Phone.own.absoluteString, Phone.own.absoluteString), ("", "")] {
            #expect(await app.useServer(typed) == nil)
            #expect(app.ownServer == now && !app.phoneIsPaired && app.steps[.phone] == .waiting)
            app.setUpPhoneAgain(newKey: false)      // as Settings does
            let step = Task { await app.run(.phone) }
            #expect(await until { phone.isPaired })
            #expect(!app.phoneIsPaired, "an old press doesn't count")
            phone.press()
            await step.value
            app.closePhoneStep()
            #expect(app.phoneIsPaired && app.steps[.phone] == .done)
        }
        await end(app)
    }

    @Test func waitsUntilSetupIsClosed() async {
        let app = await setUp()
        app.setUpPhoneAgain(newKey: false)
        #expect(await app.useServer(Phone.own.absoluteString) == .setupIsOpen)
        #expect(app.phoneIsPaired && phone.ownServer == nil)
        app.closePhoneStep()
        #expect(await app.useServer(Phone.own.absoluteString) == nil)
        await end(app)
    }

    /// Yawn still waits then, in case Wake Mac is added after all.
    @Test func movesAtOnceAfterTheIPhonePageWasLeft() async {
        let app = controller(phone, Shortcut())
        await app.start()
        app.setUpPhoneAgain(newKey: false)
        let step = Task { await app.run(.phone) }
        #expect(await until { app.phoneShortcut == .open(mayReplace: false) })
        step.cancel()
        await step.value
        app.closePhoneStep()
        try? await Task.sleep(for: .milliseconds(100))
        let began = ContinuousClock.now
        #expect(await app.useServer(Phone.own.absoluteString) == nil)
        #expect(ContinuousClock.now - began < .seconds(10) && app.ownServer == Phone.own.absoluteString && !phone.isPaired)
        await end(app)
    }

    @Test func withoutAChoiceThereIsNothingToShow() async {
        let app = controller(nil)
        #expect(app.ownServer == nil)
        #expect(await app.useServer(Phone.own.absoluteString) == nil)
        #expect(phone.ownServer == nil)
    }
}
