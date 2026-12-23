import Foundation
import os
import Testing
@testable import YawnLink

/// One connection on a closed Mac that wakes by itself now and then, but only briefly.
private final class Napping: Sendable {
    let relay: LocalRelay, connection: Connection, time = TestClock()
    /// Where the next connection goes.
    let addresses: OSAllocatedUnfairLock<[Data]>
    /// The Mac has joined another network, so it no longer has the address that its connection was made from.
    let moved = OSAllocatedUnfairLock(initialState: false)
    private let events = OSAllocatedUnfairLock(initialState: (ups: 0, downs: 0, messages: 0))
    private let lookups = OSAllocatedUnfairLock(initialState: 0)
    /// How often it tried to connect.
    var tries: Int { lookups.withLock { $0 } }
    var ups: Int { events.withLock { $0.ups } }
    var downs: Int { events.withLock { $0.downs } }
    var messages: Int { events.withLock { $0.messages } }

    init(ipv6: Bool = false, hidesAddress: Bool = false) throws {
        relay = try LocalRelay()
        addresses = OSAllocatedUnfairLock(initialState: Resolver.ask(ipv6 ? "::1" : "127.0.0.1", relay.plain.port!))
        let resolver = Resolver { [addresses, lookups] _, _ in lookups.withLock { $0 += 1 }; return addresses.withLock { $0 } }
        let address = Connection.Address(url: relay.plain, lane: "main", region: nil, pass: String(repeating: "a", count: 64))
        connection = Connection(address, clock: time.clock, resolver: resolver, log: { _ in },
                                hasAddress: { [moved] _ in !hidesAddress && !moved.withLock { $0 } }) { [events, moved] event in
            if case .up = event { moved.withLock { $0 = false } }
            events.withLock { if case .up = event { $0.ups += 1 } else if event == .down { $0.downs += 1 } else { $0.messages += 1 } }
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

    /// The closed Mac was carried from one Wi-Fi to another. Every wake may be too short to wait for an answer, and the next one
    /// may be a quarter of an hour away.
    @Test func anotherNetworkIsNoticedInTheFirstWake() async throws {
        let mac = try Napping()
        try await mac.isUp()
        mac.relay.freeze()
        mac.moved.withLock { $0 = true }
        try await mac.sleep()
        try await mac.isUp(2)       // no time passes in this wake
        #expect(mac.downs == 1)
    }

    /// The internet was gone for a while behind a Wi-Fi that stayed, so macOS says nothing when it is back.
    @Test func aLongOutageEndsSoonAfterwards() async throws {
        let mac = try Napping(), nowhere = try SilentPort()
        try await mac.isUp()
        let good = mac.addresses.withLock { $0 }, refused = Resolver.ask("127.0.0.1", nowhere.port)
        nowhere.shut()
        mac.addresses.withLock { $0 = refused }
        mac.relay.cut()
        try await until("down") { mac.downs == 1 }
        for _ in 1...12 { try await mac.awake(75) }
        for round in 1...4 {
            let before = mac.tries
            try await mac.awake(75)
            #expect(mac.tries > before, "round \(round)")
        }
        #expect(mac.ups == 1)
        mac.addresses.withLock { $0 = good }
        try await mac.awake(75)
        try await mac.isUp(2)
    }

    /// After a short drop of the Wi-Fi, IPv6 is often back before IPv4. macOS doesn't keep a connection over IPv6 alive in sleep, so
    /// the old one, which works again in a moment, must not be given up for that.
    @Test func aShortWiFiDropDoesNotMoveItToIPv6() async throws {
        let mac = try Napping()
        try await mac.isUp()
        let good = mac.addresses.withLock { $0 }, port = mac.relay.plain.port!
        mac.addresses.withLock { $0 = Resolver.ask("::1", port) }
        mac.moved.withLock { $0 = true }
        try await mac.sleep()
        try await until("an answered ping") { mac.relay.pongsSent == 1 }
        try await mac.time.settle(grace: true, mac.connection.poke)
        #expect(mac.ups == 1 && mac.relay.visits == 1)
        mac.moved.withLock { $0 = false }
        mac.addresses.withLock { $0 = good }
        try await mac.sleep()
        try await until("an answered ping") { mac.relay.pongsSent >= 2 }
        #expect(mac.ups == 1 && mac.downs == 0 && mac.relay.visits == 1)
    }

    /// Another network, and it only has IPv6. That is better than nothing while the Mac is awake.
    @Test func aNetworkWithoutIPv4IsUsedToo() async throws {
        let mac = try Napping()
        try await mac.isUp()
        mac.relay.freeze()
        mac.addresses.withLock { [port = mac.relay.plain.port!] in $0 = Resolver.ask("::1", port) }
        mac.moved.withLock { $0 = true }
        try await mac.sleep()
        try await mac.pinged(1)
        try await mac.awake(Connection.pingLimit + 0.1)
        try await mac.isUp(2)
    }

    /// A VPN or filter may show programs an address that no network of the Mac has. Then a missing address says nothing.
    @Test func anAddressThatWasNeverThereIsNoReason() async throws {
        let mac = try Napping(hidesAddress: true)
        try await mac.isUp()
        for count in 1...3 {
            try await mac.sleep()
            try await until("an answered ping") { mac.relay.pongsSent == count }
        }
        #expect(mac.ups == 1 && mac.downs == 0 && mac.relay.visits == 1)
    }

    /// The iPhone still waits for a press that was sent to the old address.
    @Test func aPressDuringTheChangeStillArrives() async throws {
        let mac = try Napping(), relay = mac.relay
        try await mac.isUp()
        relay.stall()
        let press = Task { try? await relay.send("wake", Secrets(key: String(repeating: "b", count: 64), pass: String(repeating: "a", count: 64))) }
        defer { press.cancel() }
        try await Task.sleep(for: .milliseconds(300))
        mac.moved.withLock { $0 = true }
        try await mac.sleep()
        try await mac.isUp(2)
        #expect(relay.macs == 1)
        relay.resend()
        try await until("the press") { mac.messages >= 1 }
        try await mac.time.settle(grace: true, mac.connection.poke)
        #expect(mac.messages == 1 && mac.ups == 2 && mac.downs == 1)
    }

    @Test func knowsItsOwnAddresses() {
        #expect(LiveConnection.isOnThisMac("127.0.0.1") && LiveConnection.isOnThisMac("::1"))
        #expect(!LiveConnection.isOnThisMac("192.0.2.1") && !LiveConnection.isOnThisMac("2001:db8::1"))
    }

    /// It has no network at all for a moment, and gets the same address back.
    @Test func aShortWiFiDropCostsNothing() async throws {
        let mac = try Napping(), nowhere = try SilentPort()
        try await mac.isUp()
        let good = mac.addresses.withLock { $0 }
        let refused = Resolver.ask("127.0.0.1", nowhere.port)
        nowhere.shut()
        mac.addresses.withLock { $0 = refused }
        mac.moved.withLock { $0 = true }
        try await mac.sleep()
        try await until("an answered ping") { mac.relay.pongsSent == 1 }
        mac.moved.withLock { $0 = false }
        mac.addresses.withLock { $0 = good }
        try await mac.sleep()
        try await until("an answered ping") { mac.relay.pongsSent >= 2 }
        #expect(mac.ups == 1 && mac.downs == 0 && mac.relay.visits == 1)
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

    /// A relay that keeps every answer until the Mac sleeps would wake it each time, and each wake asks again.
    @Test func answersThatWakeTheMacAreNotEndless() async throws {
        let mac = try Napping()
        try await mac.isUp()
        mac.relay.mute()
        try await mac.sleep()
        let pong = [0x81, 9] + Array("yawn-pong".utf8)
        for _ in 1...Connection.junkPerHour { try await mac.time.sleep(30, until: { mac.relay.push(raw: pong) }, mac.connection.poke) }
        #expect(mac.downs == 0)
        // One more is enough, unless the connection noticed one of the wakes before its answer was there. That one doesn't count.
        for _ in 1...15 where mac.downs == 0 { try await mac.time.sleep(30, until: { mac.relay.push(raw: pong) }, mac.connection.poke) }
        try await until("left alone for a while") { mac.downs == 1 }
        try await mac.time.settle(grace: true, mac.connection.poke)
        #expect(mac.ups == 1)
    }

    /// All of these wakes together last less than a minute, but the limit on what the Mac says is about real minutes.
    @Test func everyWakeAsks() async throws {
        let mac = try Napping()
        try await mac.isUp()
        for count in 1...22 {
            try await mac.sleep()
            try await until("an answered ping") { mac.relay.pongsSent == count }
            try await mac.awake()
        }
        #expect(mac.relay.pings == 22 && mac.ups == 1)
    }
}
