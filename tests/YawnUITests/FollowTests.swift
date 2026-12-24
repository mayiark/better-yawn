import Foundation
import os
import Testing
import YawnCore
@testable import YawnUI

/// The place in the menu bar without its window.
@MainActor final class Place {
    private final class Time: TimeKeeping {
        private let passed = OSAllocatedUnfairLock(initialState: 1000.0)
        var now: Date { Date(timeIntervalSince1970: 1_800_000_000 + steady) }
        var steady: Double { passed.withLock { $0 } }
        var timeAsleep: Double { 0 }
        func sleep(_ seconds: Double) async throws { try await Task.sleep(for: .seconds(3600)) }
        func pass(_ seconds: Double) { passed.withLock { $0 += seconds } }
    }
    private struct Desk: Surroundings {
        func frontApps() -> AsyncStream<pid_t?> { AsyncStream { $0.yield(50) } }
        func screenVisible() -> AsyncStream<Bool> { AsyncStream { $0.yield(true) } }
        func app(of question: AgentQuestion) -> HostApp? { nil }
        func open(_ app: HostApp) {}
    }

    private let time = Time(), need: YawnNeed?
    let keeper: PopUpKeeper
    var hasScreen = true, isAsking = false, menu: String?, session = "a"
    private(set) var shown: PopUp?, seen: [YawnNeed] = []

    /// With a pop-up about this, or about an agent's question.
    init(_ need: YawnNeed?) async throws {
        self.need = need
        keeper = PopUpKeeper(mac: Desk(), clock: time, yawn: 1)
        keeper.needWasSeen = { [weak self] in self?.seen.append($0) }
        keeper.start()
        for _ in 0..<1000 where keeper.popUp == nil { try await Task.sleep(for: .milliseconds(1)); pass(1) }
        try #require(keeper.popUp != nil)
    }
    func pass(_ seconds: Double) {
        time.pass(seconds)
        keeper.update(questions: need == nil ? [AgentQuestion(session: session, agent: .claude, asked: 1001)] : [], need: need, lidClosed: false, turnedOn: true)
    }
    func follow() {
        keeper.follow(isAsking: isAsking, menu: menu, waiting: "Claude Code is waiting for you",
                      show: { if hasScreen { shown = $0 }; return hasScreen }, hide: { shown = nil })
    }
    /// Half a minute later, with nothing in the way any more.
    func comesBack() -> Bool {
        (isAsking, hasScreen, menu) = (false, true, nil)
        pass(31); follow()
        return shown != nil
    }
}

@MainActor struct FollowTests {
    nonisolated private static let needs: [YawnNeed] = [.password, .setup, .connection([.claude]), .sleep, .cutOff(.heat)]

    @Test(arguments: needs) func showsItAndTakesItAway(need: YawnNeed) async throws {
        let place = try await Place(need)
        place.follow()
        #expect(place.shown == .yawn(need))
        place.pass(10); place.follow()
        #expect(place.shown == nil && place.seen == [need] && !place.comesBack())
    }

    @Test(arguments: needs) func whatTheScreenOrThePasswordWindowHidIsNotSeen(need: YawnNeed) async throws {
        for asks in [false, true] {
            let place = try await Place(need)
            (place.hasScreen, place.isAsking) = (asks, asks)
            place.follow()
            #expect(place.shown == nil && place.keeper.popUp == nil && place.seen.isEmpty)
            #expect(place.comesBack())
        }
    }

    /// The menu says that a password or a step is missing, but not which agent was lost.
    @Test(arguments: needs) func theOpenMenuOnlyStandsInForWhatItSays(need: YawnNeed) async throws {
        let place = try await Place(need)
        place.menu = "No agents are working"
        place.follow()
        #expect(place.shown == nil && place.keeper.popUp == nil && place.seen.isEmpty)
        #expect(place.comesBack() == [.connection([.claude]), .cutOff(.heat)].contains(need))
    }

    /// The menu has the same words, as long as no agent works again.
    @Test func whyTheMacSleptIsReadInTheMenu() async throws {
        let place = try await Place(.cutOff(.batteryFloor))
        place.menu = YawnStatus(lastSleep: .batteryFloor).menuWords(.init()).title
        place.follow()
        #expect(place.shown == nil && place.seen == [.cutOff(.batteryFloor)] && !place.comesBack())
    }

    @Test func anAgentsQuestionWaitsUnlessTheMenuSaysIt() async throws {
        for (menu, asks) in [("The battery is low", false), (nil, true)] {
            let place = try await Place(nil)
            (place.menu, place.isAsking) = (menu, asks)
            place.follow()
            #expect(place.shown == nil && place.keeper.popUp != nil, "it is still there for afterwards")
        }
        let place = try await Place(nil)
        place.menu = "Claude Code is waiting for you"
        place.follow()
        #expect(place.keeper.popUp == nil && !place.comesBack())
    }
}
