import Foundation
import os
import Testing
@testable import YawnLink

/// The server is gone for a moment, as when Cloudflare restarts it, and all Macs lose their connection at once. A closed Mac
/// has to come back by itself, though it is only awake for 2 or 3 s at a time.
@Suite(.serialized, .timeLimit(.minutes(5))) struct ServerRestartTests {
    @Test func aSleepingMacIsBackInTheSameWake() async throws {
        let mac = try Napping()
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
        let mac = try Napping(), nowhere = try SilentPort(), broken = try LocalRelay()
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
        for _ in 1..<wakes { try await mac.sleep(); try await mac.awake(2.5) }
        #expect(mac.ups == 1 && mac.downs == 1)
        mac.goes(to: mac.relay.plain.port!)
        try await mac.sleep()
        try await mac.isUp(2)       // no time passes in this wake
    }

    /// An open Mac tries again after 1 s, 2 s, 4 s and so on, but never waits longer than 6 minutes.
    @Test func anOpenMacIsBackWithinSixMinutes() async throws {
        let mac = try Napping(), broken = try LocalRelay()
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
