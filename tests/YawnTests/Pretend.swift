import Foundation
import YawnCore
@testable import Yawn

// What more than one test of the app pretends. Nothing here touches the real Mac.

/// Nobody works and nothing changes.
struct QuietMac: AgentMonitoring, MacSensing, Surroundings {
    func sessions() -> AsyncStream<[AgentSession]> { AsyncStream { $0.yield([]) } }
    func states() -> AsyncStream<MacState> { AsyncStream { $0.yield(MacState()) } }
    func lidIsClosed() async -> Bool { false }
    func frontApps() -> AsyncStream<pid_t?> { AsyncStream { $0.yield(50) } }
    func screenVisible() -> AsyncStream<Bool> { AsyncStream { $0.yield(true) } }
    func app(of question: AgentQuestion) -> HostApp? { nil }
    func open(_ app: HostApp) {}
}

/// Says again and again what the test has put in, so a change arrives soon.
@MainActor final class ChangingMac: AgentMonitoring, MacSensing {
    var working: [AgentSession] = [], mac = MacState()
    nonisolated func sessions() -> AsyncStream<[AgentSession]> { again { await self.working } }
    nonisolated func states() -> AsyncStream<MacState> { again { await self.mac } }
    nonisolated func lidIsClosed() async -> Bool { false }
    private nonisolated func again<Value: Sendable>(_ value: @escaping @Sendable () async -> Value) -> AsyncStream<Value> {
        AsyncStream { continuation in
            let task = Task { while !Task.isCancelled { continuation.yield(await value()); try? await Task.sleep(for: .milliseconds(3)) } }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

/// Installed, and always does what it should.
struct WorkingHelper: RemovableBlocking {
    func status() -> BlockerStatus { .ready }
    func prepare() {}
    func uninstall() {}
    func setBlocked(_ blocked: Bool) {}
    func sleepNow() {}
    var asksBeforeUninstall: Bool { false }
}

/// The same for all agents.
final class PretendHooks: HookInstalling, @unchecked Sendable {
    var state: HookStatus
    /// Holds up `refresh`.
    var slow: DispatchSemaphore?
    init(_ state: HookStatus = .installed) { self.state = state }
    func status(of agent: AgentKind) -> HookStatus { state }
    func install(for agent: AgentKind) {}
    func uninstall(for agent: AgentKind) {}
    func refresh() { slow?.wait() }
}

final class PretendLogin: LoginItem {
    var state: LoginItemState
    init(_ state: LoginItemState = .off) { self.state = state }
    func turnOn() { state = .on }
    func turnOff() { state = .off }
    func openSystemSettings() {}
}
