import Foundation
import os
import Testing
@testable import YawnLink

// What more than one test of the connection pretends.

/// The keychain's place, without the keychain.
final class MemoryStore: SecretStore {
    private let secrets = OSAllocatedUnfairLock<Secrets?>(initialState: nil)
    /// Hold up the next `load` after reading, as a busy disk might, the next `save`, or every `delete`.
    let slowLoad = OSAllocatedUnfairLock<Gate?>(initialState: nil), slowSave = OSAllocatedUnfairLock<Gate?>(initialState: nil)
    let slowDelete = OSAllocatedUnfairLock<Gate?>(initialState: nil)
    /// How many times `load` still fails.
    let failures = OSAllocatedUnfairLock(initialState: 0)
    var saved: Secrets? { secrets.withLock { $0 } }
    func load() throws -> Secrets? {
        if failures.withLock({ left in defer { left = max(0, left - 1) }; return left > 0 }) { throw PhoneLinkError.cannotSave(EIO) }
        let found = saved
        slowLoad.withLock { gate in defer { gate = nil }; return gate }?.block()
        return found
    }
    func save(_ new: Secrets) {
        slowSave.withLock { gate in defer { gate = nil }; return gate }?.block()
        secrets.withLock { $0 = new }
    }
    func delete() {
        slowDelete.withLock { $0 }?.block()
        secrets.withLock { $0 = nil }
    }
}

/// A port on this Mac that is taken but not listened on. macOS gives no answer there at first, but refuses after about 8 real seconds,
/// and once it is closed. If it `listens`, it takes connections and never says a word, however long that takes.
final class SilentPort {
    private let door = socket(AF_INET, SOCK_STREAM, 0)
    let port: Int
    init(listens: Bool = false) throws {
        var name = sockaddr_in(), size = socklen_t(MemoryLayout<sockaddr_in>.size)
        name.sin_family = sa_family_t(AF_INET)
        name.sin_addr.s_addr = inet_addr("127.0.0.1")
        let door = door
        let bound = withUnsafeMutablePointer(to: &name) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(door, $0, size) == 0 && (!listens || listen(door, 5) == 0) && getsockname(door, $0, &size) == 0 }
        }
        try #require(bound)
        port = Int(UInt16(bigEndian: name.sin_port))
    }
    private var isOpen = true
    func shut() { if isOpen { close(door); isOpen = false } }
    deinit { shut() }
}

/// One connection on a closed Mac that wakes by itself now and then, but only briefly.
final class Napping: Sendable {
    let relay: LocalRelay, connection: Connection, time = TestClock()
    let addresses: OSAllocatedUnfairLock<[Data]>
    /// The Mac has joined another network, so it no longer has the address that its connection was made from.
    let moved = OSAllocatedUnfairLock(initialState: false)
    /// Holds up every lookup.
    let slowLookup = OSAllocatedUnfairLock<Gate?>(initialState: nil)
    private let events = OSAllocatedUnfairLock(initialState: (ups: 0, downs: 0, messages: 0))
    private let lookups = OSAllocatedUnfairLock(initialState: 0)
    /// How often it tried to connect.
    var tries: Int { lookups.withLock { $0 } }
    var ups: Int { events.withLock { $0.ups } }
    var downs: Int { events.withLock { $0.downs } }
    var messages: Int { events.withLock { $0.messages } }

    init(ipv6: Bool = false, hidesAddress: Bool = false, connects: Bool = true) throws {
        relay = try LocalRelay()
        addresses = OSAllocatedUnfairLock(initialState: Resolver.ask(ipv6 ? "::1" : "127.0.0.1", relay.plain.port!))
        let resolver = Resolver { [addresses, lookups, slowLookup] _, _ in
            lookups.withLock { $0 += 1 }
            slowLookup.withLock { $0 }?.block()
            return addresses.withLock { $0 }
        }
        let address = Connection.Address(url: relay.plain, lane: "main", region: nil, pass: String(repeating: "a", count: 64))
        connection = Connection(address, clock: time.clock, resolver: resolver, log: { _ in },
                                hasAddress: { [moved] _ in !hidesAddress && !moved.withLock { $0 } }) { [events, moved] event in
            if case .up = event { moved.withLock { $0 = false } }
            events.withLock { if case .up = event { $0.ups += 1 } else if event == .down { $0.downs += 1 } else { $0.messages += 1 } }
            return true
        }
        if connects { connection.start() }
    }
    deinit { connection.stop() }

    /// Where the next connection goes.
    func goes(to port: Int) { addresses.withLock { $0 = Resolver.ask("127.0.0.1", port) } }
    /// A quarter of an hour of sleep, then the wake begins.
    func sleep() async throws { try await time.sleep(900, connection.poke) }
    /// The same, but the server hangs up, which wakes the Mac.
    func sleepUntilCut() async throws { try await time.sleep(900, until: relay.cut, connection.poke) }
    func awake(_ seconds: Double = 2.5) async throws { try await time.pass(seconds, connection.poke) }
    func isUp(_ count: Int = 1) async throws { try await until("up \(ups) times") { ups >= count } }
    func pinged(_ count: Int) async throws { try await until("\(relay.pings) pings") { relay.pings >= count } }
}
