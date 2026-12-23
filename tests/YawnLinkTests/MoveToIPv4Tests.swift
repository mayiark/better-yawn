import Foundation
import os
import Testing
@testable import YawnLink

/// A port on this Mac that is taken but not listened on. macOS gives no answer there, and refuses once it is closed.
final class SilentPort {
    private let door = socket(AF_INET, SOCK_STREAM, 0)
    let port: Int
    init() throws {
        var name = sockaddr_in(), size = socklen_t(MemoryLayout<sockaddr_in>.size)
        name.sin_family = sa_family_t(AF_INET)
        name.sin_addr.s_addr = inet_addr("127.0.0.1")
        let door = door
        let bound = withUnsafeMutablePointer(to: &name) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(door, $0, size) == 0 && getsockname(door, $0, &size) == 0 }
        }
        try #require(bound)
        port = Int(UInt16(bigEndian: name.sin_port))
    }
    private var isOpen = true
    func shut() { if isOpen { close(door); isOpen = false } }
    deinit { shut() }
}

/// One connection to a relay whose IPv4 address can come and go.
private final class Moving: @unchecked Sendable {
    let relay: LocalRelay, connection: Connection
    let ipv4: OSAllocatedUnfairLock<[Data]>, used = OSAllocatedUnfairLock(initialState: [String]()), slept = OSAllocatedUnfairLock(initialState: 0.0)
    let downs = OSAllocatedUnfairLock(initialState: 0), awake = OSAllocatedUnfairLock(initialState: 0.0)

    init(ipv4: [Data] = []) throws {
        relay = try LocalRelay()
        self.ipv4 = OSAllocatedUnfairLock(initialState: ipv4)
        var clock = Clock(hearsNetwork: false)
        clock.asleep = { [slept] in slept.withLock { $0 } }
        clock.awake = { [awake, real = clock.awake] in awake.withLock { $0 } + real() }
        let resolver = Resolver { [ipv4 = self.ipv4] _, port in ipv4.withLock { $0 } + Resolver.ask("::1", port) }
        connection = Connection(.init(url: relay.plain, lane: "main", region: nil, pass: String(repeating: "a", count: 64)), clock: clock, resolver: resolver, log: { _ in }) { [used, downs] event in
            switch event {
            case .up(let live): used.withLock { $0.append(live.server.address) }
            case .down: downs.withLock { $0 += 1 }
            case .message: break
            }
            return true
        }
        connection.start()
    }
    deinit { connection.stop() }

    func until(_ done: () -> Bool) async throws -> Bool {
        for _ in 0..<1000 { if done() { return true }; try await Task.sleep(for: .milliseconds(5)) }
        return false
    }
    func isUp(_ count: Int = 1) async throws -> Bool { try await until { used.withLock { $0.count } >= count } }
}

@Suite(.serialized) struct MoveToIPv4Tests {
    /// Right after joining a network there may only be IPv6. Once IPv4 is there, the connection moves without a gap.
    @Test(arguments: ["check", "sleep", "two quiet minutes"]) func movesToIPv4OnceItIsThere(news: String) async throws {
        let one = try Moving()
        #expect(try await one.isUp())
        one.ipv4.withLock { $0 = Resolver.ask("127.0.0.1", one.relay.plain.port!) }
        // On a very busy Mac one try may take longer than `ipv4Limit`. The next news brings another.
        for _ in 1...5 where one.used.withLock({ $0.count }) < 2 {
            switch news {
            case "check": one.connection.check()
            case "sleep": one.slept.withLock { $0 += 600 }; one.connection.poke()
            default: one.awake.withLock { $0 += Connection.quietLimit + 1 }; one.connection.poke()
            }
            _ = try await one.isUp(2)
        }
        #expect(try await one.isUp(2))
        let pings = one.relay.pings
        // It doesn't ask again while an answer is still on its way.
        #expect(try await one.until { one.connection.check(); return one.relay.pings >= pings + 3 })
        #expect(one.used.withLock { $0 } == ["::1", "127.0.0.1"], "and then it stays")
    }

    /// Where IPv4 never works, the connection over IPv6 is never dropped, and still answers in between.
    @Test(arguments: ["missing", "refused", "silent"]) func staysOnIPv6WhereIPv4NeverWorks(kind: String) async throws {
        let port = try SilentPort()
        if kind == "refused" { port.shut() }
        defer { port.shut() }
        let one = try Moving(ipv4: kind == "missing" ? [] : Resolver.ask("127.0.0.1", port.port))
        #expect(try await one.isUp())
        for round in 1...3 {
            one.connection.check()
            #expect(try await one.until { one.relay.pings >= round && one.relay.pongsSent >= round })
            try await Task.sleep(for: .milliseconds(kind == "silent" ? 1700 : 100))
        }
        #expect(one.used.withLock { $0 } == ["::1"] && one.downs.withLock { $0 } == 0)
        #expect(one.relay.pings == 3, "no loop")
    }

    /// The Mac falls asleep in the middle of the move. The old connection is still the one that counts after the wake.
    @Test func fallingAsleepEndsTheMove() async throws {
        let silent = try SilentPort()
        defer { silent.shut() }
        let one = try Moving(ipv4: Resolver.ask("127.0.0.1", silent.port))
        #expect(try await one.isUp())
        one.connection.check()
        #expect(try await one.until { one.relay.pings == 1 })
        one.ipv4.withLock { $0 = [] }
        one.slept.withLock { $0 += 600 }
        one.connection.poke()
        #expect(try await one.until { one.relay.pings == 2 }, "asks again after the wake")
        try await Task.sleep(for: .milliseconds(300))
        #expect(one.used.withLock { $0 } == ["::1"] && one.downs.withLock { $0 } == 0)
    }

    /// The relay takes the attempt, but its answer comes too late. The old connection is replaced then, and not by another
    /// Mac, which would mean minutes without a connection.
    @Test func anAttemptGivenUpTooLateIsNotAnotherMac() async throws {
        let one = try Moving()
        #expect(try await one.isUp())
        one.relay.staySilentOverIPv4()
        for round in 1...2 {
            one.ipv4.withLock { $0 = Resolver.ask("127.0.0.1", one.relay.plain.port!) }
            one.connection.check()
            #expect(try await one.until { one.relay.pings == round })
            try await Task.sleep(for: .milliseconds(500))
            one.ipv4.withLock { $0 = [] }
            #expect(try await one.isUp(round + 1), "connects again right away")
        }
        #expect(one.used.withLock { $0 } == ["::1", "::1", "::1"])
    }
}
