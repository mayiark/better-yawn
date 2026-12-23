import Foundation
import os
import Testing
@testable import YawnLink

/// The server is gone for a moment, as when Cloudflare restarts it, and all Macs lose their connection at once. A closed Mac
/// has to come back by itself, though it is only awake for 2 or 3 s at a time.
@Suite(.serialized, .timeLimit(.minutes(5))) struct ServerRestartTests {
    private final class ClosedMac: Sendable {
        let relay: LocalRelay, connection: Connection, time = TestClock()
        /// Where the next connection goes.
        private let addresses: OSAllocatedUnfairLock<[Data]>
        private let events = OSAllocatedUnfairLock(initialState: (ups: 0, downs: 0))
        var ups: Int { events.withLock { $0.ups } }
        var downs: Int { events.withLock { $0.downs } }

        init() throws {
            relay = try LocalRelay()
            addresses = OSAllocatedUnfairLock(initialState: Resolver.ask("127.0.0.1", relay.plain.port!))
            let resolver = Resolver { [addresses] _, _ in addresses.withLock { $0 } }
            let address = Connection.Address(url: relay.plain, lane: "main", region: nil, pass: String(repeating: "a", count: 64))
            connection = Connection(address, clock: time.clock, resolver: resolver, log: { _ in }) { [events] event in
                events.withLock { if case .up = event { $0.ups += 1 } else if event == .down { $0.downs += 1 } }
                return true
            }
            connection.start()
        }
        deinit { connection.stop() }

        func goes(to port: Int) { addresses.withLock { $0 = Resolver.ask("127.0.0.1", port) } }
        func isUp(_ count: Int = 1) async throws { try await until("up \(ups) times") { ups >= count } }
        /// Asleep for a quarter of an hour, until the server hangs up, which wakes the Mac.
        func sleepUntilCut() async throws { try await time.sleep(900, until: relay.cut, connection.poke) }
        func nap() async throws { try await time.sleep(900, connection.poke) }
        func awake(_ seconds: Double) async throws { try await time.pass(seconds, connection.poke) }
    }

    @Test func aSleepingMacIsBackInTheSameWake() async throws {
        let mac = try ClosedMac()
        try await mac.isUp()
        for round in 1...5 {
            try await mac.sleepUntilCut()
            try await mac.isUp(round + 1)      // no time passes in this wake
        }
        #expect(mac.downs == 5)
    }

    enum Trouble: CaseIterable { case nobodyThere, errorPage, noAnswer }

    /// The server isn't back yet when the Mac looks. However many wakes that takes, the first one after it is back is enough.
    @Test(arguments: Trouble.allCases, [1, 12]) func aSleepingMacIsBackInTheFirstWakeAfterALongOutage(trouble: Trouble, wakes: Int) async throws {
        let mac = try ClosedMac(), nowhere = try SilentPort(), broken = try LocalRelay()
        defer { nowhere.shut() }
        try await mac.isUp()
        broken.refuse()
        switch trouble {
        case .nobodyThere: mac.goes(to: 9)
        case .errorPage: mac.goes(to: broken.plain.port!)
        case .noAnswer: mac.goes(to: nowhere.port)
        }
        try await mac.sleepUntilCut()
        try await mac.awake(2.5)
        for _ in 1..<wakes { try await mac.nap(); try await mac.awake(2.5) }
        #expect(mac.ups == 1 && mac.downs == 1)
        mac.goes(to: mac.relay.plain.port!)
        try await mac.nap()
        try await mac.isUp(2)       // no time passes in this wake
    }

    /// An open Mac tries again after 1 s, 2 s, 4 s and so on, but never waits longer than 6 minutes.
    @Test func anOpenMacIsBackWithinSixMinutes() async throws {
        let mac = try ClosedMac(), broken = try LocalRelay()
        try await mac.isUp()
        broken.refuse()
        mac.goes(to: broken.plain.port!)
        mac.relay.cut()
        try await until("a refusal") { broken.refusals >= 1 }
        for _ in 1...40 { try await mac.awake(90) }     // an hour
        let tries = broken.refusals
        #expect((15...35).contains(tries), "\(tries) tries in an hour")
        mac.goes(to: mac.relay.plain.port!)
        try await mac.awake(361)
        try await mac.isUp(2)
    }
}
