import Foundation
import os
import Testing
@testable import YawnLink

/// One connection on a closed Mac that wakes by itself now and then, but only briefly.
private final class Napping: Sendable {
    let relay: LocalRelay, connection: Connection, time = TestClock()
    /// Where the next connection goes.
    let addresses: OSAllocatedUnfairLock<[Data]>
    private let events = OSAllocatedUnfairLock(initialState: (ups: 0, downs: 0))
    var ups: Int { events.withLock { $0.ups } }
    var downs: Int { events.withLock { $0.downs } }

    init(ipv6: Bool = false) throws {
        relay = try LocalRelay()
        addresses = OSAllocatedUnfairLock(initialState: Resolver.ask(ipv6 ? "::1" : "127.0.0.1", relay.plain.port!))
        let resolver = Resolver { [addresses] _, _ in addresses.withLock { $0 } }
        let address = Connection.Address(url: relay.plain, lane: "main", region: nil, pass: String(repeating: "a", count: 64))
        connection = Connection(address, clock: time.clock, resolver: resolver, log: { _ in }) { [events] event in
            events.withLock { if case .up = event { $0.ups += 1 } else if event == .down { $0.downs += 1 } }
            return true
        }
        connection.start()
    }
    deinit { connection.stop() }

    /// A quarter of an hour of sleep, then the wake begins.
    func sleep() async throws { try await time.sleep(900, connection.poke) }
    func awake(_ seconds: Double = 2.5) async throws { try await time.pass(seconds, connection.poke) }
    func isUp(_ count: Int = 1) async throws { try await until("up \(ups) times") { ups >= count } }
    func pinged(_ count: Int) async throws { try await until("\(relay.pings) pings") { relay.pings >= count } }
}

@Suite(.serialized, .timeLimit(.minutes(5))) struct ShortWakeTests {
    /// It died silently while the Mac slept, as when the router restarts. No wake is long enough to wait for the answer.
    @Test(arguments: [false, true]) func aDeadConnectionIsReplaced(ipv6: Bool) async throws {
        let mac = try Napping(ipv6: ipv6)
        try await mac.isUp()
        mac.relay.freeze()
        try await mac.sleep()
        try await mac.pinged(1)
        try await mac.awake(ipv6 ? 1.6 : 2.5)
        #expect(mac.ups == 1, "the answer may still come")
        try await mac.sleep()
        if ipv6 { try await mac.awake(Connection.ipv4HeadStart + 0.1) }     // IPv4 goes first, if there is one
        try await mac.isUp(2)
        try await mac.sleep()
        try await until("the new one answers") { mac.relay.pongsSent == 1 }
        #expect(mac.ups == 2 && mac.downs == 1)
    }

    /// It is only slow, and no new one can be made. The old one must not be given up for that.
    @Test func aSlowOneStaysUntilTheNewOneIsUp() async throws {
        let mac = try Napping(), nowhere = try SilentPort()
        try await mac.isUp()
        defer { nowhere.shut() }
        let good = mac.addresses.withLock { $0 }, silent = Resolver.ask("127.0.0.1", nowhere.port)
        mac.relay.stall()
        try await mac.sleep()
        try await mac.pinged(1)
        try await mac.awake()
        mac.addresses.withLock { $0 = silent }
        try await mac.sleep()
        try await mac.pinged(2)
        try await mac.awake()
        mac.addresses.withLock { $0 = good }
        mac.relay.unstall()
        try await until("the answers") { mac.relay.pongsSent == 2 }
        try await mac.time.settle(grace: true, mac.connection.poke)
        try await mac.sleep()
        try await until("an answered ping") { mac.relay.pongsSent == 3 }
        #expect(mac.ups == 1 && mac.downs == 0 && mac.relay.visits == 1)
    }

    /// Every try is cut off by the next sleep. Each wake begins a new one at once, so the first that can work does.
    @Test func triesCutOffBySleepDoNotAddUp() async throws {
        let mac = try Napping(), nowhere = try SilentPort()
        try await mac.isUp()
        defer { nowhere.shut() }
        let good = mac.addresses.withLock { $0 }, silent = Resolver.ask("127.0.0.1", nowhere.port)
        mac.relay.freeze()
        mac.addresses.withLock { $0 = silent }
        for _ in 1...5 { try await mac.sleep(); try await mac.awake() }
        #expect(mac.ups == 1 && mac.downs == 0)
        mac.addresses.withLock { $0 = good }
        try await mac.sleep()
        try await mac.isUp(2)       // no time passes in this wake
    }
}
