import Foundation
import os
import Testing
@testable import YawnLink

/// A port that takes connections and never says a word.
private final class DeafPort {
    private let door: Int32
    let port: Int
    init() throws {
        var name = sockaddr_in(), size = socklen_t(MemoryLayout<sockaddr_in>.size)
        name.sin_family = sa_family_t(AF_INET)
        name.sin_addr.s_addr = inet_addr("127.0.0.1")
        let door = socket(AF_INET, SOCK_STREAM, 0)
        let works = withUnsafeMutablePointer(to: &name) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(door, $0, size) == 0 && listen(door, 5) == 0 && getsockname(door, $0, &size) == 0 }
        }
        self.door = door
        port = Int(UInt16(bigEndian: name.sin_port))
        try #require(works)
    }
    deinit { close(door) }
}

private final class Copy: Sendable {
    let connection: Connection
    private let passed: OSAllocatedUnfairLock<Double>, isUp: OSAllocatedUnfairLock<Bool>, log: OSAllocatedUnfairLock<[String]>
    var lives: Bool { isUp.withLock { $0 } }
    var replaced: Int { log.withLock { $0.count { $0 == "not connected: replaced" } } }

    /// Over IPv6 first. `deaf` is where IPv4 seems to work later.
    init(_ relay: LocalRelay, deaf: OSAllocatedUnfairLock<[Data]> = .init(initialState: [])) {
        let passed = OSAllocatedUnfairLock(initialState: 0.0), isUp = OSAllocatedUnfairLock(initialState: false), log = OSAllocatedUnfairLock(initialState: [String]())
        (self.passed, self.isUp, self.log) = (passed, isUp, log)
        var clock = Clock(hearsNetwork: false)
        clock.awake = { [real = clock.awake] in passed.withLock { $0 } + real() }
        connection = Connection(.init(url: relay.plain, lane: "main", region: nil, pass: String(repeating: "a", count: 64)), clock: clock,
                                resolver: Resolver { _, port in deaf.withLock { $0 } + Resolver.ask("::1", port) }, log: { line in log.withLock { $0.append(line) } }) { event in
            switch event {
            case .up: isUp.withLock { $0 = true }
            case .down: isUp.withLock { $0 = false }
            case .message: break
            }
            return true
        }
        connection.start()
    }
    func pass(_ seconds: Double) { passed.withLock { $0 += seconds }; connection.poke() }
    deinit { connection.stop() }
}

/// A move to IPv4 got as far as sending its request, and nobody ever heard it. Hours later another copy of Yawn takes over.
/// The first one still thinks that this may be its own doing and connects once more, but it doesn't fight.
@Test func anOldAttemptIsNoReasonToFight() async throws {
    let relay = try LocalRelay(), deaf = try DeafPort(), ipv4 = OSAllocatedUnfairLock(initialState: [Data]())
    let old = Copy(relay, deaf: ipv4)
    try await until("the first is up") { old.lives }
    relay.staySilentOverIPv4()      // from now on it also says why it hangs up, as the real one does
    let port = deaf.port
    ipv4.withLock { $0 = Resolver.ask("127.0.0.1", port) }
    old.connection.check()
    try await until("a ping") { relay.pings == 1 }
    try await Task.sleep(for: .seconds(Connection.ipv4Limit + 0.3))
    #expect(old.lives && old.replaced == 0)
    ipv4.withLock { $0 = [] }
    old.pass(100)

    let new = Copy(relay)
    try await until("the first gave up") { old.replaced == 2 }
    try await until("the second has it") { new.lives && !old.lives }
    try await Task.sleep(for: .milliseconds(500))
    #expect(new.lives && !old.lives && old.replaced == 2 && new.replaced == 1, "each connected once more, and then the newest stays")
    #expect(relay.macs == 1)
}
