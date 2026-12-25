import Foundation
import Security
import Testing
import YawnCore
import dnssd
import os
@preconcurrency import XPC
@testable import YawnPower

// The other files here, except the tests, are links to the real helper's files, because an executable's
// code can't be imported without adding it to Package.swift. No test touches this Mac's sleep.

/// Stands in for macOS. `disabled` outlives any one `Lease`, like the real setting outlives the helper.
private final class FakeMac: PowerControl, @unchecked Sendable {
    private let lock = NSLock()
    private var _disabled = false, _broken = false, _changes = 0, _sleeps: [Bool] = [], _time = 1000.0
    private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }

    var disabled: Bool { get { locked { _disabled } } set { locked { _disabled = newValue } } }
    /// Changes fail while this is true.
    var broken: Bool { get { locked { _broken } } set { locked { _broken = newValue } } }
    var changes: Int { locked { _changes } }
    /// For each sleep, whether normal sleep was off at that moment.
    var sleeps: [Bool] { locked { _sleeps } }
    var time: Double { get { locked { _time } } set { locked { _time = newValue } } }

    private var _marker = false, _markerFails = false
    /// Outlives the helper too, like the real file.
    var marker: Bool { get { locked { _marker } } set { locked { _marker = newValue } } }
    var markerFails: Bool { get { locked { _markerFails } } set { locked { _markerFails = newValue } } }
    func hasMarker() -> Bool { marker }
    func setMarker(_ present: Bool) -> Bool { locked { if !_markerFails { _marker = present }; return !_markerFails } }
    private var _danger = Danger(battery: .none, heat: .fine)
    var now: Danger { get { locked { _danger } } set { locked { _danger = newValue } } }
    func danger() -> Danger { now }
    func isSleepDisabled() -> Bool? { disabled }
    func setSleepDisabled(_ value: Bool) -> Bool {
        slow?.wait()
        return locked {
            _changes += 1
            _alwaysGuarded = _alwaysGuarded && _alarm
            _alwaysMarked = _alwaysMarked && _marker
            if !_broken { _disabled = value }
            return !_broken
        }
    }
    /// The helper's own hang alarm: whether it was running during every change, and whether it runs now.
    private var _alarm = false, _alarms = 0, _alwaysGuarded = true, _alwaysMarked = true
    var alarm: Bool { get { locked { _alarm } } set { locked { _alarm = newValue; if newValue { _alarms += 1 } } } }
    /// How often it was started. The helper does that before and after everything it does.
    var alarms: Int { locked { _alarms } }
    var alwaysGuarded: Bool { locked { _alwaysGuarded } }
    /// Whether the marker was there during every change.
    var alwaysMarked: Bool { locked { _alwaysMarked } }
    func sleepNow() -> Bool { locked { _sleeps.append(_disabled); return !_disabled } }
    private var _lid = false, _slow: DispatchSemaphore?
    /// Closed.
    var lid: Bool { get { locked { _lid } } set { locked { _lid = newValue } } }
    func shouldSleepWithLid() -> Bool { lid && !display }
    private var _display = false
    var display: Bool { get { locked { _display } } set { locked { _display = newValue } } }
    func lidIsClosed() -> Bool? { lid }
    /// While this is set, each change takes until somebody signals.
    var slow: DispatchSemaphore? { get { locked { _slow } } set { locked { _slow = newValue } } }
    func lease<H>(_: H.Type) -> Lease<H> { Lease(power: self, now: { self.time }) }
}

/// In a test everybody is the same user of the Mac, so this tells them apart by their connections.
private final class People: @unchecked Sendable {
    let numbers: Range<Int>
    private let lock = NSLock()
    private var known: [ObjectIdentifier] = [], speaking = 0, _onScreen: Int? = 0
    init(count: Int) { numbers = 0..<count }
    var onScreen: Int? { get { lock.withLock { _onScreen } } set { lock.withLock { _onScreen = newValue } } }

    /// The helper calls this for each message, just before it asks who is on screen.
    func isHeard(_ message: xpc_object_t) -> Bool {
        guard let from = xpc_dictionary_get_remote_connection(message).map(ObjectIdentifier.init) else { return false }
        return lock.withLock {
            if !known.contains(from) { known.append(from) }
            speaking = known.firstIndex(of: from)!
            return numbers.contains(speaking)
        }
    }
    func userOnScreen() -> uid_t? { lock.withLock { _onScreen.map { $0 == speaking ? getuid() : getuid() + 1 } } }
}

private func eventually(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<300 {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}

@Suite struct LeaseTests {
    private let mac = FakeMac()

    @Test func limitsFitInsideThirtySeconds() {
        // App hangs just after renewing: lease + one tick + slowest change.
        #expect(Lease<Int>.seconds + 1 + Lease<Int>.slowestChange < 30)
        // The same, until a closed Mac is asked to sleep.
        #expect(Lease<Int>.seconds + 1 + Lease<Int>.beforeSleep < 30)
        // And a renewal every 10 s, as the contract asks, never leaves a gap.
        #expect(Lease<Int>.seconds > 10)
    }

    @Test func hangRestoresSleepWhenTheLeaseRunsOut() {
        let lease = mac.lease(Int.self)
        lease.recover()
        #expect(lease.hold(1))
        mac.time += 14
        lease.tick()
        #expect(mac.disabled)
        mac.time += 1
        lease.tick()
        #expect(!mac.disabled)
        mac.time += 20
        lease.tick()
        #expect(!lease.needsTicks)
    }

    @Test func renewingKeepsHoldingWithoutChangingTheSettingAgain() {
        let lease = mac.lease(Int.self)
        lease.recover()
        for _ in 0..<20 {
            #expect(lease.hold(1))
            mac.time += 10
            lease.tick()
            #expect(mac.disabled)
        }
        #expect(mac.changes == 1)
    }

    @Test func helperCrashRestoresSleepOnRestart() {
        let crashed = mac.lease(Int.self)
        crashed.recover()
        #expect(crashed.hold(1))
        let restarted = mac.lease(Int.self)
        restarted.recover()
        #expect(!mac.disabled)
    }

    @Test func everyChangeIsMarkedBeforeItHappens() {
        let lease = mac.lease(Int.self)
        mac.markerFails = true
        #expect(!lease.hold(1))
        #expect(!mac.disabled)             // no marker, no block
        mac.markerFails = false
        #expect(lease.hold(1) && mac.marker)
        #expect(lease.release(1) && !mac.marker)
    }

    @Test func anotherAppsBlockIsLeftAlone() {
        mac.disabled = true
        let lease = mac.lease(Int.self)
        lease.recover()
        #expect(lease.hold(1))
        #expect(!mac.marker)
        #expect(lease.release(1))
        mac.lease(Int.self).recover()      // a crash or restart doesn't touch it either
        #expect(mac.disabled && mac.changes == 0)
    }

    @Test func yawnTakesOverIfTheOtherAppStops() {
        mac.disabled = true
        let lease = mac.lease(Int.self)
        #expect(lease.hold(1))
        mac.disabled = false
        #expect(lease.hold(1) && mac.disabled && mac.marker)
        #expect(lease.release(1) && !mac.disabled)
    }

    @Test func aMarkedBlockIsClearedEvenIfItLooksOff() {
        mac.marker = true                  // crashed between the marker and the change taking effect
        mac.lease(Int.self).recover()
        #expect(mac.changes == 1 && !mac.marker)
    }

    @Test func normalStartChangesNothing() {
        let lease = mac.lease(Int.self)
        lease.recover()
        #expect(mac.changes == 0)
        #expect(!lease.needsTicks)
    }

    @Test func failedRestoreIsTriedAgainUntilItWorks() {
        let lease = mac.lease(Int.self)
        lease.recover()
        #expect(lease.hold(1))
        mac.broken = true
        #expect(!lease.release(1))
        lease.tick()
        #expect(lease.needsTicks)
        mac.broken = false
        lease.tick()
        #expect(!mac.disabled)
        #expect(!lease.needsTicks)
    }

    @Test func failedHoldIsReportedAndCleanedUp() {
        let lease = mac.lease(Int.self)
        lease.recover()
        mac.broken = true
        #expect(!lease.hold(1))
        #expect(lease.needsTicks)          // it may have half worked, so it still gets turned off
        mac.broken = false
        lease.tick()
        #expect(!mac.disabled)
        #expect(!lease.needsTicks)
    }

    @Test func holdIsPutBackIfSomethingElseClearedIt() {
        let lease = mac.lease(Int.self)
        lease.recover()
        #expect(lease.hold(1))
        mac.disabled = false
        #expect(lease.hold(1))
        #expect(mac.disabled)
    }

    @Test func onlyTheNewestConnectionCanEndTheHold() {
        mac.lid = true
        let lease = mac.lease(Int.self)
        #expect(lease.hold(1))
        #expect(lease.hold(2))
        #expect(lease.release(1))
        #expect(!lease.sleepNow(1))
        lease.lost(1)
        mac.time += 14
        lease.tick()
        #expect(mac.disabled && mac.sleeps.isEmpty)
        #expect(lease.release(2) && !mac.disabled)
    }

    // MARK: The user wants sleep back

    @Test func theUserCanEndAnotherAppsBlock() {
        mac.disabled = true
        let lease = mac.lease(Int.self)
        lease.recover()
        #expect(lease.allowSleep() && !mac.disabled && !mac.marker && !lease.needsTicks)
        #expect(lease.allowSleep() && mac.changes == 1, "a second click has nothing to do")
        #expect(mac.sleeps.isEmpty)
        // Another app does it again, and then only another click helps.
        mac.disabled = true
        lease.tick()
        #expect(mac.disabled && lease.release(1) && mac.disabled)
        #expect(lease.allowSleep() && !mac.disabled)
    }

    /// Yawn never turned anything off itself here, because the other app's block did the job.
    @Test func workGoesOnAndSleepComesBackAfterIt() {
        mac.disabled = true
        let lease = mac.lease(Int.self)
        #expect(lease.hold(1) && !mac.marker)
        #expect(lease.allowSleep() && lease.allowSleep())
        #expect(mac.disabled && mac.marker && mac.changes == 0)
        for _ in 0..<5 { mac.time += 8; lease.tick(); #expect(lease.hold(1) && mac.disabled) }
        #expect(lease.release(1) && !mac.disabled && !mac.marker && mac.changes == 1)
    }

    /// Yawn's own block, with the other app's setting under it or not.
    @Test func aHoldOfYawnsOwnIsLeftAlone() {
        let lease = mac.lease(Int.self)
        #expect(lease.hold(1) && lease.allowSleep() && mac.disabled && mac.changes == 1)
        #expect(lease.release(1) && !mac.disabled)
    }

    /// One user's agent works, and another one asks. Also just after the first one's Yawn is gone.
    @Test(arguments: [true, false]) func anotherUsersWorkGoesOnToo(isGone: Bool) {
        mac.disabled = true
        let lease = mac.lease(Int.self)
        #expect(lease.hold(1))
        if isGone { lease.lost(1) }
        #expect(lease.allowSleep() && mac.disabled)
        #expect(lease.release(2) || isGone)         // the asking Yawn's usual look at the helper
        #expect(lease.hold(1) && mac.disabled)
        mac.time += 16
        lease.tick()
        #expect(!mac.disabled && !mac.marker)
    }

    /// The other app may end its block first. Then the next renewal makes one of Yawn's own.
    @Test func theOtherAppMayEndItMeanwhile() {
        mac.disabled = true
        let lease = mac.lease(Int.self)
        #expect(lease.hold(1))
        mac.disabled = false
        #expect(lease.allowSleep() && !mac.marker && mac.changes == 0)
        #expect(lease.hold(1) && mac.disabled && mac.marker)
        #expect(lease.release(1) && !mac.disabled)
    }

    @Test func aCrashDoesNotForgetWhatTheUserWants() {
        mac.disabled = true
        let crashed = mac.lease(Int.self)
        #expect(crashed.hold(1) && crashed.allowSleep())
        let next = mac.lease(Int.self)
        next.recover()
        #expect(!mac.disabled && !mac.marker)
    }

    @Test func saysIfSleepDoesNotComeBack() {
        mac.disabled = true
        let lease = mac.lease(Int.self)
        mac.broken = true
        #expect(!lease.allowSleep() && mac.disabled && !lease.needsTicks, "it isn't Yawn's, so it isn't tried again and again")
        mac.broken = false
        #expect(lease.hold(1))
        mac.markerFails = true
        #expect(!lease.allowSleep() && mac.disabled)
        #expect(lease.release(1) && mac.disabled, "without the note nothing was promised")
        // A block of Yawn's own that couldn't be cleared.
        mac.disabled = false; mac.markerFails = false
        #expect(lease.hold(1))
        mac.broken = true
        #expect(!lease.release(1) && !lease.allowSleep() && lease.needsTicks)
        mac.broken = false
        #expect(lease.allowSleep() && !mac.disabled && !mac.marker)
    }

    /// Whatever comes in whatever order: asking for sleep never turns it off, and never ends work.
    @Test func askingForSleepNeverTurnsItOffAndNeverEndsWork() {
        for number in 0..<4096 {
            let mac = FakeMac(), lease = mac.lease(Int.self)
            var left = number, holding = false
            mac.disabled = number % 2 == 0
            for _ in 0..<6 {
                switch left % 4 {
                case 0: holding = lease.hold(1)
                case 1: _ = lease.release(1); holding = false
                case 2: mac.disabled = true          // another app
                default:
                    let before = mac.disabled
                    #expect(lease.allowSleep())
                    #expect(before || !mac.disabled)
                    #expect(mac.disabled == (holding && before))
                }
                left /= 4
                lease.tick()
            }
            _ = lease.release(1)
            #expect(lease.allowSleep() && !mac.disabled && !mac.marker && mac.sleeps.isEmpty)
        }
    }

    /// Runs the clock in real steps and returns how long until the Mac was put to sleep.
    private func secondsUntilSleep(_ lease: Lease<Int>, upTo limit: Double = 60) -> Double? {
        let start = mac.time
        while mac.time - start < limit {
            if !mac.sleeps.isEmpty { return mac.time - start }
            mac.time += 1
            lease.tick()
        }
        return nil
    }

    @Test func aClosedMacSleepsIfYawnDies() {
        mac.lid = true
        let lease = mac.lease(Int.self)
        #expect(lease.hold(1))
        lease.lost(1)
        #expect(secondsUntilSleep(lease) == 15)
        #expect(mac.sleeps == [false] && !lease.needsTicks)     // once, and only after normal sleep was back
    }

    @Test func aClosedMacSleepsIfYawnHangs() throws {
        mac.lid = true
        let lease = mac.lease(Int.self)
        #expect(lease.hold(1))
        #expect(try #require(secondsUntilSleep(lease)) < 30)
    }

    @Test func aClosedMacSleepsIfALimitEndsTheHold() {
        mac.lid = true
        let lease = mac.lease(Int.self)
        #expect(lease.hold(1))
        mac.now = Danger(battery: .percent(5), heat: .fine)
        lease.tick()
        #expect(!lease.hold(1) && lease.release(1))             // Yawn hears it, tidies up, and may then crash
        #expect(secondsUntilSleep(lease) == 10)
    }

    @Test func aClosedMacSleepsIfTheHelperCrashedAndYawnIsGone() {
        mac.lid = true
        #expect(mac.lease(Int.self).hold(1))
        let restarted = mac.lease(Int.self)
        restarted.recover()
        #expect(!mac.disabled)
        #expect(secondsUntilSleep(restarted) == 10)
    }

    @Test(arguments: [true, false])
    func neverSleepsAnOpenMacOrAfterADeliberateRelease(open: Bool) {
        mac.lid = !open
        let lease = mac.lease(Int.self)
        #expect(lease.hold(1))
        if !open { #expect(lease.release(1)) }
        lease.lost(1)
        #expect(secondsUntilSleep(lease) == nil)
        #expect(!mac.disabled && !lease.needsTicks)
    }

    /// An update, a restart or a dropped connection. The new Yawn first asks if the helper works, then holds.
    /// With Yawn's own block, that alone would stop the planned sleep. Behind another app's block only the new hold does.
    @Test(arguments: [false, true]) func aReturningYawnIsNotPutToSleep(anotherAppsBlock: Bool) {
        mac.lid = true
        mac.disabled = anotherAppsBlock
        let lease = mac.lease(Int.self)
        #expect(lease.hold(1))
        lease.lost(1)
        for _ in 0..<8 { mac.time += 1; lease.tick() }
        #expect(lease.release(2) && lease.hold(2))
        for _ in 0..<14 { mac.time += 1; lease.tick() }
        #expect(mac.sleeps.isEmpty && mac.disabled)
    }

    @Test func aReturningYawnWithNothingToDoLetsTheMacSleep() {
        mac.lid = true
        let lease = mac.lease(Int.self)
        #expect(lease.hold(1))
        lease.lost(1)
        #expect(lease.release(2))
        #expect(secondsUntilSleep(lease) == 10)
    }

    @Test func aWakeLongAfterwardsIsNotUndone() {
        mac.lid = true
        let lease = mac.lease(Int.self)
        #expect(lease.hold(1))
        lease.lost(1)
        mac.time += 6
        lease.tick()
        mac.time += 3600                                        // the Mac slept by itself, and an iPhone wakes it
        lease.tick()
        #expect(mac.sleeps.isEmpty && !lease.needsTicks)
    }

    @Test func sleepWaitsUntilNormalSleepIsBack() {
        mac.lid = true
        let lease = mac.lease(Int.self)
        #expect(lease.hold(1))
        mac.broken = true
        lease.lost(1)
        for _ in 0..<16 { mac.time += 1; lease.tick() }
        #expect(mac.sleeps.isEmpty)
        mac.broken = false
        mac.time += 1
        lease.tick()
        #expect(mac.sleeps == [false])
    }

    @Test func theKernelDecidesAboutLidAndDisplay() {
        #expect(SystemPower.shouldSleep(lidIsClosed: true, lidCausesSleep: true))
        #expect(!SystemPower.shouldSleep(lidIsClosed: true, lidCausesSleep: false))    // external display
        #expect(!SystemPower.shouldSleep(lidIsClosed: false, lidCausesSleep: true))
        #expect(!SystemPower.shouldSleep(lidIsClosed: nil, lidCausesSleep: true) && !SystemPower.shouldSleep(lidIsClosed: true, lidCausesSleep: nil))
    }

    @Test(arguments: [Danger(battery: .percent(10), heat: .fine), Danger(battery: .percent(0), heat: .fine),
                      Danger(battery: .percent(80), heat: .hot)])
    func dangerDropsAndRefusesTheHoldHoweverOftenItIsRenewed(danger: Danger) {
        let lease = mac.lease(Int.self)
        lease.recover()
        mac.now = Danger(battery: .percent(11), heat: .fine)
        #expect(lease.hold(1))
        mac.now = danger
        lease.tick()                       // the next second, with a fresh lease
        #expect(!mac.disabled)
        #expect(!lease.hold(1))
        #expect(!mac.disabled)
        mac.now = Danger(battery: .none, heat: .fine)
        #expect(lease.hold(1))
    }

    @Test func theUsersChoiceOfHeatEndsWithTheHold() {
        let lease = mac.lease(Int.self), hot = Danger(battery: .none, heat: .hot), fine = mac.now
        #expect(lease.hold(1, until: .veryHot))
        mac.now = hot
        lease.tick()
        #expect(mac.disabled && lease.hold(1, until: .veryHot))
        #expect(!lease.hold(1) && !mac.disabled, "changed back in Settings")
        // Nobody inherits it, not even the same Yawn.
        for end in [{ _ = lease.release(1) }, { self.mac.time += Lease<Int>.seconds; lease.tick() }, { _ = lease.dropAll() }] {
            #expect(lease.hold(1, until: .veryHot))
            end()
            #expect(!mac.disabled && !lease.hold(1))
            mac.now = fine
            #expect(lease.hold(1))
            mac.now = hot
            lease.tick()
            #expect(!mac.disabled)
        }
    }

    /// While Yawn connects again its hold goes on as it was, but never longer than that.
    @Test func aLostConnectionKeepsItsChoiceOfHeatForAMoment() {
        let lease = mac.lease(Int.self)
        #expect(lease.hold(1, until: .veryHot))
        mac.now = Danger(battery: .none, heat: .hot)
        lease.lost(1)
        lease.tick()
        #expect(mac.disabled)
        #expect(!lease.hold(2) && !mac.disabled, "the next one says for itself")
    }

    @Test(arguments: [Danger.Heat.hot, .veryHot]) func veryHotAlwaysEndsTheHold(limit: Danger.Heat) {
        let lease = mac.lease(Int.self)
        #expect(lease.hold(1, until: limit))
        mac.now = Danger(battery: .percent(80), heat: .veryHot)
        lease.tick()
        #expect(!mac.disabled && !lease.hold(1, until: limit) && !mac.disabled)
        mac.now = Danger(battery: .percent(10), heat: .fine)
        #expect(!lease.hold(1, until: limit), "the battery always counts")
    }

    @Test(arguments: [Danger(battery: .unreadable, heat: .fine), Danger(battery: .percent(80), heat: nil)])
    func missingReadingsBecomeDangerAfterAShortTime(missing: Danger) {
        let lease = mac.lease(Int.self)
        #expect(lease.hold(1))
        mac.now = missing
        lease.tick()
        #expect(lease.hold(1) && mac.disabled)      // a short gap is fine
        mac.time += 5
        mac.now = Danger(battery: .percent(80), heat: .fine)
        lease.tick()                                // one good reading starts the count again
        mac.now = missing
        lease.tick()
        mac.time += 9
        lease.tick()
        #expect(mac.disabled)
        mac.time += 1
        lease.tick()
        #expect(!mac.disabled)
        #expect(!lease.hold(1))                     // renewing or releasing doesn't restart the count
        #expect(lease.release(1) && !lease.hold(1))
    }

    @Test func readingsNeverMistakeAProblemForNoBattery() {
        let battery: [String: Any] = ["Type": "InternalBattery", "Power Source State": "AC Power",
                                      "Current Capacity": 7, "Max Capacity": 100]
        #expect(SystemPower.battery(in: [battery], hasLid: true) == .percent(7))     // the charger makes no difference
        #expect(SystemPower.battery(in: [["Type": "InternalBattery"]], hasLid: true) == .unreadable)
        #expect(SystemPower.battery(in: [], hasLid: true) == .unreadable)
        #expect(SystemPower.battery(in: [[:]], hasLid: false) == .unreadable)
        #expect(SystemPower.battery(in: [], hasLid: false) == .none)
        #expect([0, 1, 2, 3, 4, 5, .max].map(SystemPower.heat(level:)) == [.fine, .fine, .fine, .hot, .veryHot, .veryHot, .veryHot])
    }

    /// macOS lists one that is connected with a USB cable beside the battery, or alone on a desktop Mac.
    @Test func aUPSIsNoBatteryOfTheMac() {
        let ups: [String: Any] = ["Type": "UPS", "Transport Type": "USB", "Power Source State": "AC Power", "Current Capacity": 5, "Max Capacity": 100]
        let battery: [String: Any] = ["Type": "InternalBattery", "Current Capacity": 80, "Max Capacity": 100]
        #expect(SystemPower.battery(in: [ups], hasLid: false) == .none)
        #expect(SystemPower.battery(in: [ups, ups], hasLid: false) == .none)
        // In a MacBook its own battery decides, and has to be there.
        #expect(SystemPower.battery(in: [ups, battery], hasLid: true) == .percent(80))
        #expect(SystemPower.battery(in: [battery, ups], hasLid: true) == .percent(80))
        #expect(SystemPower.battery(in: [ups, ["Type": "InternalBattery"]], hasLid: true) == .unreadable)
        #expect(SystemPower.battery(in: [ups], hasLid: true) == .unreadable)
        // Something that can't be read stays a reason to be careful.
        #expect(SystemPower.battery(in: [ups, [:]], hasLid: false) == .unreadable)
        #expect(SystemPower.battery(in: [["Type": "Something new"]], hasLid: false) == .unreadable)
    }

    /// Renews every 10 s with a tick every 5. False as soon as a hold is refused or normal sleep is back for a moment.
    private func holds(_ lease: Lease<Int>, hours: Double) -> Bool {
        let end = mac.time + hours * 3600
        while mac.time < end {
            guard lease.hold(1), mac.disabled else { return false }
            for _ in 0..<2 {
                mac.time += 5
                lease.tick()
                guard mac.disabled else { return false }
            }
        }
        return true
    }

    /// An agent may work for days. Only a missing renewal, the battery or heat ends a hold.
    @Test func aHoldLastsAsLongAsItIsRenewed() {
        mac.lid = true
        let lease = mac.lease(Int.self)
        #expect(holds(lease, hours: 80) && mac.changes == 1)        // normal sleep was never back, not even for a moment
        mac.now = Danger(battery: .percent(10), heat: .fine)
        #expect(!lease.hold(1) && !mac.disabled)
        mac.now = Danger(battery: .percent(80), heat: .fine)
        #expect(holds(lease, hours: 80))
        mac.time += 16
        lease.tick()
        #expect(!mac.disabled)
    }

    @Test func neverSleepsALidThatWasJustOpened() {
        mac.lid = true
        let lease = mac.lease(Int.self)
        #expect(lease.hold(1))
        mac.lid = false
        #expect(!lease.sleepNow(1) && !mac.disabled && mac.sleeps.isEmpty)
        mac.lid = true
        #expect(lease.sleepNow(1) && mac.sleeps == [false])
    }

    @Test func sleepNowReleasesFirstAndNeverSleepsWhileBlocked() {
        mac.lid = true
        let lease = mac.lease(Int.self)
        lease.recover()
        #expect(lease.hold(1))
        #expect(lease.sleepNow(1))
        #expect(mac.sleeps == [false])
        #expect(lease.hold(1))
        mac.broken = true
        #expect(!lease.sleepNow(1))
        #expect(mac.sleeps == [false])
    }
}

/// The real app side talking to the real helper side over a real XPC connection, inside this process.
@Suite(.timeLimit(.minutes(5))) struct ConnectionTests {
    private let mac = FakeMac(), keeping = FakeKeeping(), wakes = FakeWakes()

    /// The code hash of the process running these tests.
    private static let ownRequirement: String = {
        var me: SecCode?, file: SecStaticCode?, info: CFDictionary?
        SecCodeCopySelf([], &me)
        SecCodeCopyStaticCode(me!, [], &file)
        SecCodeCopySigningInformation(file!, [], &info)
        let hash = (info as! [String: Any])[kSecCodeInfoUnique as String] as! Data
        return "cdhash H\"" + hash.map { String(format: "%02x", $0) }.joined() + "\""
    }()

    private func start(requirement: String? = ownRequirement, user: uid_t? = getuid(),
                       allows: @escaping @Sendable (xpc_object_t) -> Bool = { _ in true }) -> (HelperServer, XPCHelperLink) {
        let (server, endpoint) = startServer(requirement: requirement, user: user, allows: allows)
        return (server, XPCHelperLink(timeout: 1) { _ in xpc_connection_create_from_endpoint(endpoint.value) })
    }

    /// The Yawns of several people, numbered in the order they first said something. `onScreen` is the one at the Mac.
    private func start(people: Int) -> (HelperServer, [XPCHelperLink], onScreen: @Sendable (Int?) -> Void) {
        let people = People(count: people)
        let (server, endpoint) = startServer(user: { people.userOnScreen() }, allows: { people.isHeard($0) })
        let links = people.numbers.map { _ in XPCHelperLink(timeout: 3, holdTimeout: 3) { _ in xpc_connection_create_from_endpoint(endpoint.value) } }
        return (server, links, { people.onScreen = $0 })
    }

    /// Waits until the helper has looked at the Mac again, from beginning to end, or has nothing left to look for.
    private func pass(_ seconds: Double) async throws {
        mac.time += seconds
        let before = mac.alarms
        while mac.alarm, mac.alarms < before + 4 { try await Task.sleep(for: .milliseconds(1)) }
    }

    private func startServer(requirement: String? = ownRequirement, user: uid_t?, leaving: Leaving? = nil,
                             allows: @escaping @Sendable (xpc_object_t) -> Bool = { _ in true }) -> (HelperServer, Endpoint) {
        startServer(requirement: requirement, user: { user }, leaving: leaving, allows: allows)
    }

    private func startServer(requirement: String? = ownRequirement, user: @escaping @Sendable () -> uid_t? = { getuid() }, leaving: Leaving? = nil,
                             listening: Bool = true, allows: @escaping @Sendable (xpc_object_t) -> Bool = { _ in true }) -> (HelperServer, Endpoint) {
        let mac = mac, keeping = keeping, wakes = wakes
        let queue = DispatchQueue(label: "test.helper")
        let listener = xpc_connection_create(nil, queue)
        let keeper = ConnectionKeeper(isReal: { keeping.isReal($0, $1) }, request: { keeping.request($0, $2) })
        let server = HelperServer(listener: listener, queue: queue, lease: mac.lease(ObjectIdentifier.self), keeper: keeper,
                                  wake: TimedWake(list: wakes, now: { FakeWakes.now }), leaving: leaving,
                                  rules: CallerRules(requirement: { requirement }, consoleUser: user, allows: allows),
                                  tickEvery: 0.02, watchdog: { mac.alarm = $0 })
        server.start(listening: listening)
        return (server, Endpoint(xpc_endpoint_create(listener)))
    }

    @Test func holdAndRelease() async throws {
        let (server, link) = start()
        try await link.send(.hold)
        #expect(mac.disabled)
        try await link.send(.release)
        #expect(!mac.disabled)
        withExtendedLifetime(server) {}
    }

    /// From Settings to the helper and back.
    @Test func theChoiceOfHeatReachesTheHelper() async throws {
        let (server, link) = start()
        let blocker = HelperSleepBlocker(installer: FakeInstaller(.ready), link: link)
        mac.now = Danger(battery: .none, heat: .hot)
        for heat in [Heat.normal, .warm, .serious] { await #expect(throws: BlockerError.refused) { try await blocker.hold(until: heat) } }
        await #expect(throws: BlockerError.refused) { try await blocker.setBlocked(true) }
        try await blocker.hold(until: .critical)
        try await pass(1)
        #expect(mac.disabled)
        mac.now = Danger(battery: .none, heat: .veryHot)
        try await pass(1)
        #expect(!mac.disabled)
        await #expect(throws: BlockerError.refused) { try await blocker.hold(until: .critical) }
        withExtendedLifetime(server) {}
    }

    /// macOS's own sleep for heat is off during a hold, so nothing else would let go. Yawn hangs, or is gone. Until its hold
    /// runs out anyway, the Mac is watched every second.
    @Test(arguments: [Heat.serious, .critical], [true, false]) func veryHotEndsTheHoldOfAYawnThatHangsOrIsGone(limit: Heat, isGone: Bool) async throws {
        mac.lid = true
        let (server, first) = start()
        var link: XPCHelperLink? = first
        _ = try await link?.hold(until: limit == .critical ? .veryHot : .hot)
        _ = consume first
        if isGone { link = nil }
        mac.now = Danger(battery: .none, heat: .veryHot)
        try await pass(1)
        #expect(!mac.disabled)
        try await pass(11)
        #expect(mac.sleeps == [false], "and then the closed Mac sleeps")
        withExtendedLifetime((server, link)) {}
    }

    /// Whatever else a message says, or if it says nothing, the lower limit counts.
    @Test func anUnknownChoiceOfHeatCountsAsHot() throws {
        let (server, endpoint) = startServer(user: getuid())
        mac.now = Danger(battery: .none, heat: .hot)
        let raw = xpc_connection_create_from_endpoint(endpoint.value)
        xpc_connection_set_event_handler(raw) { _ in }
        xpc_connection_activate(raw)
        func holds(_ fill: (xpc_object_t) -> Void) -> Bool {
            let message = xpc_dictionary_create_empty()
            xpc_dictionary_set_uint64(message, "op", 1)
            fill(message)
            return xpc_dictionary_get_bool(xpc_connection_send_message_with_reply_sync(raw, message), "ok")
        }
        for fill in [{ _ in }, { xpc_dictionary_set_uint64($0, "heat", 0) }, { xpc_dictionary_set_uint64($0, "heat", 2) }, { xpc_dictionary_set_uint64($0, "heat", .max) },
                     { xpc_dictionary_set_int64($0, "heat", 1) }, { xpc_dictionary_set_bool($0, "heat", true) }, { xpc_dictionary_set_string($0, "heat", "1") }] as [(xpc_object_t) -> Void] {
            #expect(!holds(fill) && !mac.disabled)
        }
        #expect(holds { xpc_dictionary_set_uint64($0, "heat", 1) } && mac.disabled)
        xpc_connection_cancel(raw)
        withExtendedLifetime(server) {}
    }

    @Test func hungAppLosesItsHoldWhileStillConnected() async throws {
        let (server, link) = start()
        try await link.send(.hold)
        mac.time += 16
        #expect(await eventually { !mac.disabled })
        withExtendedLifetime((server, link)) {}
    }

    @Test func lostConnectionRestoresSleepSoon() async throws {
        let (server, first) = start()
        var link: XPCHelperLink? = first
        try await link?.send(.hold)
        #expect(mac.disabled)
        _ = consume first
        link = nil
        #expect(await eventually { server.queue.sync { mac.time += 0.05 }; return !mac.disabled })
        #expect(mac.time < 1000 + 14)    // before the lease itself ran out, so the closed connection ended it
        withExtendedLifetime(server) {}
    }

    /// The change takes until Yawn gave up on the first try and connects again. The late success is taken over, not undone and made again.
    @Test func aSlowFirstTryEndsInTheRightState() async throws {
        mac.lid = true
        let slow = DispatchSemaphore(value: 0), used = Counter()
        mac.slow = slow
        let (server, endpoint) = startServer(requirement: Self.ownRequirement, user: getuid())
        let link = XPCHelperLink(timeout: 60, holdTimeout: 1) { _ in
            if used.next() == 2 { mac.slow = nil; slow.signal() }
            return xpc_connection_create_from_endpoint(endpoint.value)
        }
        let blocker = HelperSleepBlocker(installer: FakeInstaller(.ready), link: link)
        try await blocker.setBlocked(true)
        #expect(mac.disabled && mac.changes == 1)
        try await pass(1)
        try await pass(7)                                       // the first connection's end was long ago
        #expect(mac.disabled && mac.changes == 1)
        try await blocker.setBlocked(false)
        #expect(!mac.disabled && mac.changes == 2 && !mac.marker)
        try await pass(11)
        #expect(mac.sleeps.isEmpty)                             // Yawn released on purpose, so Yawn decides
        withExtendedLifetime(server) {}
    }

    /// The first connection never answers. The next one gets two full tries, all within 4 s.
    @Test func aStalledFirstTryStillHoldsInTime() async throws {
        #expect(Double(HelperSleepBlocker.holdTries) * XPCHelperLink.holdTimeout * 1.1 < 4 && HelperSleepBlocker.holdTries >= 3)
        let (server, endpoint) = startServer(requirement: Self.ownRequirement, user: getuid())
        let silent = xpc_connection_create(nil, nil), deafOnes = Kept()
        xpc_connection_set_event_handler(silent) { peer in
            guard xpc_get_type(peer) == XPC_TYPE_CONNECTION else { return }
            // macOS answers for whoever throws the question away, and that is no stall.
            deafOnes.keep(peer)
            xpc_connection_set_event_handler(peer) { deafOnes.keep($0) }
            xpc_connection_activate(peer)
        }
        xpc_connection_activate(silent)
        let deaf = Endpoint(xpc_endpoint_create(silent)), used = Counter()
        // With the time that everything else gets, this would take hours.
        let link = XPCHelperLink(timeout: 9999) { _ in xpc_connection_create_from_endpoint(used.next() == 1 ? deaf.value : endpoint.value) }
        try await HelperSleepBlocker(installer: FakeInstaller(.ready), link: link).setBlocked(true)
        #expect(mac.disabled)
        withExtendedLifetime((server, link, deafOnes)) {}
        xpc_connection_cancel(silent)
    }

    @Test func stoppingTheHelperRestoresSleep() async throws {
        let (server, link) = start()
        try await link.send(.hold)
        #expect(server.queue.sync { server.stop() })
        #expect(!mac.disabled)
        withExtendedLifetime(link) {}
    }

    /// If the helper itself hangs, the alarm kills it, and the restart restores sleep (tested below).
    @Test func hangAlarmRunsWheneverTheMacMayBeHeld() async throws {
        let (server, link) = start()
        #expect(!mac.alarm)
        try await link.send(.hold)
        #expect(mac.alarm)
        try await link.send(.release)
        #expect(await eventually { !mac.alarm })
        #expect(mac.changes == 2 && mac.alwaysGuarded)
        withExtendedLifetime(server) {}
    }

    @Test func startingAfterACrashRestoresSleepBeforeListening() {
        mac.disabled = true
        mac.marker = true
        let (server, link) = start()
        #expect(!mac.disabled)
        withExtendedLifetime((server, link)) {}
    }

    /// How the helper starts if others could have changed its files.
    @Test func aHelperThatMayNotListenOnlyRestoresSleep() async {
        mac.disabled = true
        mac.marker = true
        let (server, endpoint) = startServer(listening: false)
        #expect(!mac.disabled && !mac.marker)
        await #expect(throws: HelperError.noAnswer) {
            try await XPCHelperLink(timeout: 1, holdTimeout: 0.3) { _ in xpc_connection_create_from_endpoint(endpoint.value) }.send(.hold)
        }
        #expect(!mac.disabled && mac.changes == 1)
        _ = Unmanaged.passRetained(server)      // XPC doesn't allow letting go of a listener that never started
    }

    @Test(arguments: ["cdhash H\"0000000000000000000000000000000000000000\"", "not a requirement", nil])
    func otherCodeIsIgnored(requirement: String?) async {
        let (server, link) = start(requirement: requirement)
        await #expect(throws: HelperError.noAnswer) { try await link.send(.hold) }
        #expect(mac.changes == 0)
        withExtendedLifetime(server) {}
    }

    @Test func senderInTheWrongPlaceIsIgnored() async {
        let (server, link) = start(allows: { _ in false })
        await #expect(throws: HelperError.noAnswer) { try await link.send(.hold) }
        #expect(mac.changes == 0)
        withExtendedLifetime(server) {}
    }

    /// The rules of the installed helper. Each of the two alone has to keep out a program like this one, which isn't Yawn.
    @Test(arguments: ["name", "place"]) func theRealRulesKeepOtherProgramsOut(rule: String) async throws {
        let real = CallerRules.real, own = CommandLine.arguments[0]
        let (server, link) = rule == "name" ? start(requirement: real.requirement()) : start(allows: real.allows)
        await #expect(throws: HelperError.noAnswer) { try await link.send(.hold) }
        #expect(mac.changes == 0)
        // It does know who sent a message, so this isn't a no to everybody.
        let (other, welcome) = start(allows: { isSender(of: $0, at: URL(filePath: own).resolvingSymlinksInPath().path) })
        try await welcome.send(.hold)
        withExtendedLifetime((server, other)) {}
    }

    @Test func answerCarriesTheVersion() async throws {
        let (server, link) = start()
        #expect(try await link.send(.release) == HelperWire.version)
        withExtendedLifetime(server) {}
    }

    @Test(arguments: [nil, 0, getuid() + 1])
    func onlyTheUserAtTheMacCanHoldOrSleep(user: uid_t?) async throws {
        let (server, link) = start(user: user)
        await #expect(throws: HelperError.notOnScreen) { try await link.send(.hold) }
        await #expect(throws: HelperError.notOnScreen) { try await link.send(.sleepNow) }
        #expect(mac.changes == 0 && mac.sleeps.isEmpty)
        try await link.send(.release)
        withExtendedLifetime(server) {}
    }

    // MARK: Somebody else comes on screen

    /// The lid closes before or after Yawn hears that it may no longer hold the Mac.
    @Test(arguments: [true, false]) func aClosedMacSleepsAfterSomebodyElseCameOnScreen(closedFirst: Bool) async throws {
        let (server, links, onScreen) = start(people: 1), link = links[0]
        try await link.send(.hold)
        if closedFirst { mac.lid = true }
        onScreen(nil)
        if !closedFirst { mac.lid = true }
        await #expect(throws: HelperError.notOnScreen) { try await link.send(.hold) }
        try await link.send(.release)
        await #expect(throws: HelperError.notOnScreen) { try await link.send(.sleepNow) }
        #expect(!mac.disabled && mac.sleeps.isEmpty)
        try await pass(11)
        #expect(mac.sleeps == [false])
        try await pass(60)
        #expect(mac.sleeps.count == 1)
        withExtendedLifetime(server) {}
    }

    /// The agent finished before the next renewal, so the first thing the helper hears is the release.
    @Test func aClosedMacSleepsIfTheWorkEndsAfterTheSwitch() async throws {
        let (server, links, onScreen) = start(people: 1), link = links[0]
        try await link.send(.hold)
        onScreen(nil)
        mac.lid = true
        try await link.send(.release)
        await #expect(throws: HelperError.notOnScreen) { try await link.send(.sleepNow) }
        #expect(!mac.disabled)
        try await pass(11)
        #expect(mac.sleeps == [false])
        withExtendedLifetime(server) {}
    }

    /// The other person works with the lid open, or closed at a desk.
    @Test(arguments: [true, false]) func aMacInUseStaysAwakeAfterTheSwitch(atADesk: Bool) async throws {
        let (server, links, onScreen) = start(people: 1), link = links[0]
        mac.lid = atADesk; mac.display = atADesk
        try await link.send(.hold)
        onScreen(nil)
        await #expect(throws: HelperError.notOnScreen) { try await link.send(.hold) }
        try await link.send(.release)
        for _ in 0..<4 { try await pass(6) }
        #expect(!mac.disabled && mac.sleeps.isEmpty)
        withExtendedLifetime(server) {}
    }

    /// The user is back, a moment after a refused renewal or only after the release.
    @Test(arguments: [true, false]) func switchingBackKeepsTheMacAwake(released: Bool) async throws {
        let (server, links, onScreen) = start(people: 1), link = links[0]
        try await link.send(.hold)
        onScreen(nil)
        await #expect(throws: HelperError.notOnScreen) { try await link.send(.hold) }
        if released { try await link.send(.release) }
        try await pass(3)
        onScreen(0)
        try await link.send(.hold)
        mac.lid = true
        for _ in 0..<4 { try await pass(8); try await link.send(.hold) }
        #expect(mac.disabled && mac.sleeps.isEmpty)
        withExtendedLifetime(server) {}
    }

    /// Two people have Yawn, and both of their agents work.
    @Test func whoComesOnScreenTakesOver() async throws {
        let (server, links, onScreen) = start(people: 2), (first, second) = (links[0], links[1])
        try await first.send(.hold)
        await #expect(throws: HelperError.notOnScreen) { try await second.send(.hold) }
        onScreen(1)
        try await second.send(.hold)
        mac.lid = true
        await #expect(throws: HelperError.notOnScreen) { try await first.send(.hold) }
        try await first.send(.release)
        await #expect(throws: HelperError.notOnScreen) { try await first.send(.sleepNow) }
        try await pass(8)
        try await second.send(.hold)
        try await pass(8)
        #expect(mac.disabled && mac.changes == 1 && mac.sleeps.isEmpty)
        try await second.send(.sleepNow)
        #expect(!mac.disabled && mac.sleeps == [false])
        withExtendedLifetime(server) {}
    }

    /// Whatever a Yawn says whose user isn't on screen, also after it held the Mac itself.
    @Test func nobodyElseCanPutAWorkingMacToSleep() async throws {
        let (server, links, onScreen) = start(people: 2), (other, mine) = (links[0], links[1])
        try await other.send(.hold)
        onScreen(1)
        try await mine.send(.hold)
        mac.lid = true
        // Every order of three requests.
        for number in 0..<27 {
            for place in [1, 3, 9] {
                switch number / place % 3 {
                case 0: _ = try? await other.send(.release)
                case 1: _ = try? await other.send(.hold)
                default: _ = try? await other.send(.sleepNow)
                }
                try await pass(2)
                #expect(mac.disabled)
            }
            try await mine.send(.hold)
        }
        #expect(mac.disabled && mac.changes == 1 && mac.sleeps.isEmpty)
        withExtendedLifetime(server) {}
    }

    // MARK: The user wants sleep back

    @Test func theUserOnScreenGetsSleepBack() async throws {
        mac.disabled = true
        let (server, link) = start()
        try await link.send(.allowSleep)
        try await link.send(.allowSleep)
        #expect(!mac.disabled && mac.changes == 1 && mac.sleeps.isEmpty)
        withExtendedLifetime(server) {}
    }

    /// Two Yawns, or one with two connections. The work goes on, and its end brings sleep back.
    @Test func askingForSleepEndsNobodysWork() async throws {
        mac.disabled = true
        let (server, endpoint) = startServer()
        let working = XPCHelperLink(timeout: 1) { _ in xpc_connection_create_from_endpoint(endpoint.value) }
        var asking: XPCHelperLink? = XPCHelperLink(timeout: 1) { _ in xpc_connection_create_from_endpoint(endpoint.value) }
        try await working.send(.hold)
        try await asking?.send(.allowSleep)
        asking = nil
        try await Task.sleep(for: .milliseconds(60))
        #expect(mac.disabled && mac.changes == 0)
        try await working.send(.hold)
        try await working.send(.release)
        #expect(!mac.disabled && !mac.marker)
        withExtendedLifetime(server) {}
    }

    @Test(arguments: [nil, getuid() + 1]) func nobodyElseGetsSleepBack(onScreen: uid_t?) async {
        mac.disabled = true
        let (server, link) = start(user: onScreen)
        await #expect(throws: HelperError.notOnScreen) { try await link.send(.allowSleep) }
        let (strict, stranger) = start(requirement: "cdhash H\"0000000000000000000000000000000000000000\"")
        await #expect(throws: HelperError.noAnswer) { try await stranger.send(.allowSleep) }
        #expect(mac.disabled && mac.changes == 0)
        withExtendedLifetime((server, strict)) {}
    }

    /// An older or newer Yawn may say something this helper doesn't know. That ends the hold, like any lost connection.
    @Test func anUnknownNumberEndsTheHold() async throws {
        let (server, endpoint) = startServer(requirement: Self.ownRequirement, user: getuid())
        let raw = xpc_connection_create_from_endpoint(endpoint.value)
        xpc_connection_set_event_handler(raw) { _ in }
        xpc_connection_activate(raw)
        func send(_ op: UInt64) -> xpc_object_t {
            let message = xpc_dictionary_create_empty()
            xpc_dictionary_set_uint64(message, "op", op)
            return xpc_connection_send_message_with_reply_sync(raw, message)
        }
        #expect(xpc_dictionary_get_bool(send(1), "ok") && mac.disabled)
        #expect(xpc_get_type(send(9)) == XPC_TYPE_ERROR)
        #expect(await eventually { server.queue.sync { mac.time += 0.05 }; return !mac.disabled })
        #expect(mac.time < 1000 + 14)
        withExtendedLifetime((server, raw)) {}
    }

    /// The user on screen hears "refused" when a safety limit says no.
    @Test func aSafetyLimitIsNotMistakenForAnotherUser() async {
        let (server, link) = start()
        mac.now = Danger(battery: .percent(5), heat: .fine)
        await #expect(throws: HelperError.refused) { try await link.send(.hold) }
        withExtendedLifetime(server) {}
    }

    @Test func anythingButTheKnownNumbersIsDropped() {
        let (server, endpoint) = startServer(requirement: Self.ownRequirement, user: getuid())
        for fill in [{ xpc_dictionary_set_uint64($0, "op", 6) }, { xpc_dictionary_set_string($0, "op", "1") },
                     { xpc_dictionary_set_int64($0, "op", 1) }, { _ in }] as [(xpc_object_t) -> Void] {
            let raw = xpc_connection_create_from_endpoint(endpoint.value)
            xpc_connection_set_event_handler(raw) { _ in }
            xpc_connection_activate(raw)
            let message = xpc_dictionary_create_empty()
            fill(message)
            let reply = xpc_connection_send_message_with_reply_sync(raw, message)
            #expect(xpc_get_type(reply) == XPC_TYPE_ERROR)
            xpc_connection_cancel(raw)
        }
        #expect(mac.changes == 0)
        withExtendedLifetime(server) {}
    }

    // MARK: Keeping a connection alive during sleep

    private static let ends = YawnPower.ConnectionEnds(mac: 0xC0A8_0114, macPort: 50_123, server: 0x6812_0001)
    private static var other: YawnPower.ConnectionEnds { var new = ends; new.macPort += 1; return new }

    @Test func oneConnectionIsKeptUntilYawnLetsGo() async throws {
        let (server, link) = start()
        try await link.send(.keepConnection, Self.ends)
        #expect(keeping.asked == ["192.168.1.20:50123 104.18.0.1 for \(getpid())"] && keeping.running == 1)
        try await link.send(.keepConnection, Self.ends)                 // the reminder every minute
        #expect(keeping.asked.count == 1 && keeping.running == 1)
        try await link.send(.keepConnection, Self.other)
        #expect(keeping.asked.count == 2 && keeping.running == 1 && keeping.most == 1)
        try await link.send(.keepConnection)
        #expect(keeping.running == 0)
        #expect(mac.changes == 0 && !mac.alarm)
        withExtendedLifetime(server) {}
    }

    @Test func itEndsWithYawn() async throws {
        let (server, first) = start()
        var link: XPCHelperLink? = first
        try await link?.send(.keepConnection, Self.ends)
        _ = consume first
        link = nil
        #expect(await eventually { keeping.running == 0 })
        withExtendedLifetime(server) {}
    }

    @Test func theNewestYawnWinsAndTheOldOneCannotEndIt() async throws {
        let (server, endpoint) = startServer()
        let new = XPCHelperLink(timeout: 1) { _ in xpc_connection_create_from_endpoint(endpoint.value) }
        var old: XPCHelperLink? = XPCHelperLink(timeout: 1) { _ in xpc_connection_create_from_endpoint(endpoint.value) }
        try await old?.send(.keepConnection, Self.ends)
        try await new.send(.keepConnection, Self.other)
        #expect(keeping.running == 1 && keeping.most == 1)
        try await old?.send(.keepConnection)
        #expect(keeping.running == 1)
        old = nil
        #expect(await eventually { server.queue.sync { server.yawns.count == 1 } })
        try await new.send(.keepConnection, Self.other)     // answered after the helper is done with the lost one
        #expect(keeping.asked.count == 2 && keeping.running == 1, "not even by quitting")
        withExtendedLifetime((server, new)) {}
    }

    @Test func aConnectionThatIsNotYawnsIsRefusedAndTheOldOneEnds() async throws {
        let (server, link) = start()
        try await link.send(.keepConnection, Self.ends)
        keeping.real = false
        await #expect(throws: HelperError.refused) { try await link.send(.keepConnection, Self.other) }
        #expect(keeping.asked.count == 1 && keeping.running == 0)
        withExtendedLifetime(server) {}
    }

    @Test(arguments: [nil, 0, getuid() + 1])
    func onlyTheUserAtTheMacCanAskForIt(user: uid_t?) async throws {
        let (server, link) = start(user: user)
        await #expect(throws: HelperError.notOnScreen) { try await link.send(.keepConnection, Self.ends) }
        #expect(keeping.asked.isEmpty)
        try await link.send(.keepConnection)
        withExtendedLifetime(server) {}
    }

    @Test func otherCodeCannotAskForIt() async {
        for (server, link) in [start(requirement: nil), start(allows: { _ in false })] {
            await #expect(throws: HelperError.noAnswer) { try await link.send(.keepConnection, Self.ends) }
            withExtendedLifetime(server) {}
        }
        #expect(keeping.asked.isEmpty)
    }

    /// Whatever macOS does with the request, holding the Mac awake goes on as before.
    @Test func aRefusalNeverTouchesTheHold() async throws {
        let (server, link) = start()
        keeping.refuses = true
        try await link.send(.hold)
        await #expect(throws: HelperError.refused) { try await link.send(.keepConnection, Self.ends) }
        try await link.send(.hold)
        #expect(mac.disabled && mac.changes == 1)
        withExtendedLifetime(server) {}
    }

    @Test func aStuckRequestNeverDelaysTheHold() async throws {
        let (server, endpoint) = startServer()
        let hold = XPCHelperLink(timeout: 60, holdTimeout: 60) { _ in xpc_connection_create_from_endpoint(endpoint.value) }
        let keep = XPCHelperLink(timeout: 0.1) { _ in xpc_connection_create_from_endpoint(endpoint.value) }
        let stuck = DispatchSemaphore(value: 0)
        keeping.stuck = stuck
        await #expect(throws: HelperError.noAnswer) { try await keep.send(.keepConnection, Self.ends) }
        // These would throw if they had to wait for it, because it stays stuck until the end.
        try await hold.send(.hold)
        try await hold.send(.release)
        #expect(!mac.disabled)
        #expect(await eventually { !mac.alarm })
        stuck.signal()
        #expect(await eventually { keeping.asked.count == 1 && keeping.running == 0 }, "its Yawn had already hung up")
        withExtendedLifetime(server) {}
    }

    @Test func yawnCanAskAgainAfterMacOSDroppedIt() async throws {
        let (server, link) = start()
        try await link.send(.keepConnection, Self.ends)
        keeping.dropAll()
        #expect(keeping.running == 0)
        try await link.send(.keepConnection, Self.ends)
        #expect(keeping.asked.count == 2 && keeping.running == 1)
        withExtendedLifetime(server) {}
    }

    @Test func onlyThreeNumbersInRangeNameAConnection() {
        let (server, endpoint) = startServer()
        func send(_ fill: (xpc_object_t) -> Void) -> xpc_object_t {
            let raw = xpc_connection_create_from_endpoint(endpoint.value)
            xpc_connection_set_event_handler(raw) { _ in }
            xpc_connection_activate(raw)
            defer { xpc_connection_cancel(raw) }
            let message = xpc_dictionary_create_empty()
            xpc_dictionary_set_uint64(message, "op", 3)
            for (key, value) in [("mac", 0xC0A8_0114), ("port", 50_123), ("server", 0x6812_0001)] as [(String, UInt64)] {
                xpc_dictionary_set_uint64(message, key, value)
            }
            fill(message)
            return xpc_connection_send_message_with_reply_sync(raw, message)
        }
        #expect(xpc_dictionary_get_bool(send { _ in }, "ok"))
        for fill in [{ xpc_dictionary_set_value($0, "server", nil) }, { xpc_dictionary_set_value($0, "mac", nil) },
                     { xpc_dictionary_set_string($0, "server", "example.com") }, { xpc_dictionary_set_int64($0, "port", 50_123) },
                     { xpc_dictionary_set_uint64($0, "port", 65_536) }, { xpc_dictionary_set_uint64($0, "mac", 1 << 32) },
                     { xpc_dictionary_set_uint64($0, "server", .max) }] as [(xpc_object_t) -> Void] {
            #expect(xpc_get_type(send(fill)) == XPC_TYPE_ERROR)
        }
        #expect(keeping.asked.count == 1)
        withExtendedLifetime(server) {}
    }

    // MARK: Waking at a set time

    private static func after(_ hours: UInt64) -> UInt64 { UInt64(FakeWakes.now.timeIntervalSince1970) + hours * 3600 }

    @Test func thereIsOneWakeAndTheNewestTimeCounts() async throws {
        let (server, link) = start()
        try await link.setWake(at: Self.after(1))
        try await link.setWake(at: Self.after(1))       // the reminder every minute
        #expect(wakes.yawns == [Self.after(1)] && wakes.changes == ["add 1"])
        try await link.setWake(at: Self.after(3))
        #expect(wakes.yawns == [Self.after(3)] && wakes.most == 1)
        try await link.setWake(at: nil)
        try await link.setWake(at: nil)
        #expect(wakes.yawns.isEmpty && wakes.changes == ["add 1", "remove 1", "add 3", "remove 3"])
        #expect(wakes.othersAreThere && mac.changes == 0 && !mac.alarm)
        withExtendedLifetime(server) {}
    }

    @Test func theWakeGoesWithYawn() async throws {
        let (server, first) = start()
        var link: XPCHelperLink? = first
        try await link?.setWake(at: Self.after(1))
        _ = consume first
        link = nil
        #expect(await eventually { wakes.yawns.isEmpty } && wakes.othersAreThere)
        withExtendedLifetime(server) {}
    }

    /// An update replaces the helper, removing Yawn stops it, and a crash leaves the wake to the next helper.
    @Test func theWakeGoesWithTheHelper() async throws {
        let (server, link) = start()
        try await link.setWake(at: Self.after(1))
        #expect(server.queue.sync { server.stop() } && wakes.yawns.isEmpty)
        _ = wakes.add(Date(timeIntervalSince1970: Double(Self.after(2))))
        let (next, nextLink) = start()
        #expect(await eventually { wakes.yawns.isEmpty } && wakes.othersAreThere)
        withExtendedLifetime((server, next, link, nextLink)) {}
    }

    /// The user enters the password for a new helper and closes the lid. Until then the old one had both, so Yawn has no reason to
    /// ask again yet.
    @Test func aNewHelperGetsTheConnectionAndTheWakeAtOnce() async throws {
        let isIn = OSAllocatedUnfairLock(initialState: false)
        let (old, before) = startServer(allows: { _ in !isIn.withLock { $0 } }), (new, after) = startServer()
        func link() -> XPCHelperLink { XPCHelperLink(timeout: 1) { _ in xpc_connection_create_from_endpoint(isIn.withLock { $0 } ? after.value : before.value) } }
        let installer = FakeInstaller(.ready)
        let isOld = FakeLink()
        await isOld.set(version: HelperWire.version - 1)
        let blocker = HelperSleepBlocker(installer: installer, link: isOld, keepLink: link(), wakeLink: link())
        try await blocker.keep(try #require(KeptConnection(mac: "192.168.1.20", port: 50_123, server: "104.18.0.1", serverPort: 443)))
        try await blocker.setWake(Date(timeIntervalSince1970: Double(Self.after(1))))
        #expect(keeping.running == 1 && wakes.yawns == [Self.after(1)])
        installer.whileInstalling = {
            _ = old.queue.sync { old.stop() }
            keeping.dropAll()
            isIn.withLock { $0 = true }
        }
        try await blocker.prepare()
        #expect(await eventually { keeping.asked.count == 2 && keeping.running == 1 && wakes.yawns == [Self.after(1)] })
        // What Yawn no longer wants doesn't come back.
        try await blocker.keep(nil)
        try await blocker.setWake(nil)
        await isOld.set(version: HelperWire.version - 1)
        installer.whileInstalling = {}
        try await blocker.prepare()
        try await Task.sleep(for: .milliseconds(50))
        #expect(keeping.running == 0 && wakes.yawns.isEmpty && keeping.asked.count == 2)
        withExtendedLifetime((old, new)) {}
    }

    @Test func aNewYawnTakesOverTheWakeAndTheOldOneCannotEndIt() async throws {
        let (server, endpoint) = startServer()
        let new = XPCHelperLink(timeout: 1) { _ in xpc_connection_create_from_endpoint(endpoint.value) }
        var old: XPCHelperLink? = XPCHelperLink(timeout: 1) { _ in xpc_connection_create_from_endpoint(endpoint.value) }
        try await old?.setWake(at: Self.after(1))
        try await new.setWake(at: Self.after(1))
        try await old?.setWake(at: nil)
        #expect(wakes.yawns == [Self.after(1)])
        old = nil
        try await Task.sleep(for: .milliseconds(50))
        #expect(wakes.yawns == [Self.after(1)])
        withExtendedLifetime((server, new)) {}
    }

    @Test(arguments: [0, 1, after(0) - 1, after(0), after(8 * 24) + 1, .max])
    func onlyTheNextEightDaysCount(time: UInt64) async throws {
        let (server, link) = start()
        try await link.setWake(at: Self.after(8 * 24))
        #expect(wakes.yawns == [Self.after(8 * 24)])
        await #expect(throws: HelperError.refused) { try await link.setWake(at: time) }
        #expect(wakes.yawns.isEmpty && wakes.othersAreThere)
        withExtendedLifetime(server) {}
    }

    @Test(arguments: [nil, 0, getuid() + 1])
    func onlyTheUserAtTheMacCanSetAWake(user: uid_t?) async throws {
        let (server, link) = start(user: user)
        await #expect(throws: HelperError.notOnScreen) { try await link.setWake(at: Self.after(1)) }
        try await link.setWake(at: nil)
        #expect(wakes.changes.isEmpty)
        withExtendedLifetime(server) {}
    }

    @Test func aWakeEndsIfSomebodyElseIsAtTheMac() async throws {
        let (server, links, onScreen) = start(people: 2)
        onScreen(0)
        try await links[0].setWake(at: Self.after(1))
        #expect(wakes.yawns == [Self.after(1)])
        onScreen(1)
        await #expect(throws: HelperError.notOnScreen) { try await links[0].setWake(at: Self.after(1)) }
        #expect(wakes.yawns.isEmpty && wakes.othersAreThere)
        withExtendedLifetime((server, links)) {}
    }

    @Test func otherCodeCannotSetAWake() async {
        for (server, link) in [start(requirement: nil), start(allows: { _ in false })] {
            await #expect(throws: HelperError.noAnswer) { try await link.setWake(at: Self.after(1)) }
            withExtendedLifetime(server) {}
        }
        #expect(wakes.changes.isEmpty)
    }

    @Test func aWakeIsOneNumber() {
        let (server, endpoint) = startServer()
        for fill in [{ xpc_dictionary_set_string($0, "at", "tomorrow") }, { xpc_dictionary_set_int64($0, "at", 1) }, { xpc_dictionary_set_double($0, "at", 1) },
                     { xpc_dictionary_set_date($0, "at", 1) }] as [(xpc_object_t) -> Void] {
            let raw = xpc_connection_create_from_endpoint(endpoint.value), message = xpc_dictionary_create_empty()
            xpc_connection_set_event_handler(raw) { _ in }
            xpc_connection_activate(raw)
            xpc_dictionary_set_uint64(message, "op", 4)
            fill(message)
            #expect(xpc_get_type(xpc_connection_send_message_with_reply_sync(raw, message)) == XPC_TYPE_ERROR)
            xpc_connection_cancel(raw)
        }
        #expect(wakes.changes.isEmpty)
        withExtendedLifetime(server) {}
    }

    /// If the old one stays, a second one must not come on top.
    @Test func aWakeThatCannotBeRemovedIsNotReplaced() async throws {
        let (server, link) = start()
        try await link.setWake(at: Self.after(1))
        wakes.stuckList = true
        await #expect(throws: HelperError.refused) { try await link.setWake(at: Self.after(2)) }
        await #expect(throws: HelperError.refused) { try await link.setWake(at: nil) }
        #expect(wakes.yawns == [Self.after(1)])
        wakes.stuckList = false
        try await link.setWake(at: Self.after(2))
        #expect(wakes.yawns == [Self.after(2)])
        withExtendedLifetime(server) {}
    }

    @Test func aMacOSThatHangsOnlyDelaysTheWake() async throws {
        let (server, endpoint) = startServer()
        let link = XPCHelperLink(timeout: 1) { _ in xpc_connection_create_from_endpoint(endpoint.value) }
        let wake = XPCHelperLink(timeout: 1, holdTimeout: 0.1) { _ in xpc_connection_create_from_endpoint(endpoint.value) }
        let hang = DispatchSemaphore(value: 0)
        wakes.hang = hang
        await #expect(throws: HelperError.noAnswer) { try await wake.setWake(at: Self.after(1)) }
        let began = ContinuousClock.now
        try await link.send(.hold)
        try await link.send(.release)
        #expect(ContinuousClock.now - began < .seconds(0.5) && !mac.disabled)
        #expect(server.queue.sync { server.stop() } && ContinuousClock.now - began < .seconds(3))
        wakes.hang = nil
        hang.signal()
        #expect(await eventually { wakes.changes == ["add 1", "remove 1"] }, "it came through after all, and goes again")
    }

    // MARK: Yawn in the Trash

    @Test func theHelperLeavesWhenYawnIsMissingTwiceInARow() async throws {
        #expect(Leaving.real.lookEvery == 600)
        let app = FakeApp([false, false, true, true, true])
        let (server, _) = startServer(leaving: app.leaving)
        #expect(await eventually { app.left == 1 })
        try await Task.sleep(for: .milliseconds(50))
        #expect(app.left == 1 && app.looks == 4, "and then it stops looking")
        withExtendedLifetime(server) {}
    }

    @Test func anUpdateNeverMakesItLeave() async {
        let app = FakeApp([true, false, true, false, false, true, false])   // it always looks in the middle of one
        let (server, _) = startServer(leaving: app.leaving)
        #expect(await eventually { app.looks > 10 } && app.left == 0)
        withExtendedLifetime(server) {}
    }

    @Test func itStaysWhileAYawnIsConnected() async throws {
        let app = FakeApp([false])
        let (server, endpoint) = startServer(leaving: app.leaving)
        var link: XPCHelperLink? = XPCHelperLink(timeout: 1) { _ in xpc_connection_create_from_endpoint(endpoint.value) }
        try await link?.send(.release)
        app.missing = [true]
        try await Task.sleep(for: .milliseconds(50))
        #expect(app.left == 0)
        link = nil
        #expect(await eventually { app.left == 1 })
        withExtendedLifetime(server) {}
    }

    @Test func aYawnThatWasThereInBetweenStartsItOver() async throws {
        let app = FakeApp([true], every: 1000)
        let (server, endpoint) = startServer(leaving: app.leaving)
        #expect(await eventually { app.looks == 1 })
        try await XPCHelperLink { _ in xpc_connection_create_from_endpoint(endpoint.value) }.send(.release)
        #expect(await eventually { server.queue.sync { server.yawns.isEmpty } })
        server.queue.sync { server.lookForApp() }
        #expect(app.looks == 2 && app.left == 0)
        server.queue.sync { server.lookForApp() }
        #expect(app.left == 1)
        withExtendedLifetime(server) {}
    }

    @Test func itNeverLeavesBeforeNormalSleepIsBack() async {
        mac.disabled = true; mac.marker = true; mac.broken = true       // an earlier helper crashed
        let app = FakeApp([true])
        let (server, _) = startServer(leaving: app.leaving)
        #expect(await eventually { app.looks > 5 } && app.left == 0)
        mac.broken = false
        #expect(await eventually { app.left == 1 } && !mac.disabled && !mac.marker && mac.alwaysGuarded)
        withExtendedLifetime(server) {}
    }

    /// The folders were unsafe, or a file couldn't be deleted.
    @Test func leavingIsTriedAgain() async {
        let app = FakeApp([true], refusals: 2)
        let (server, _) = startServer(leaving: app.leaving)
        #expect(await eventually { app.left == 3 })
        withExtendedLifetime(server) {}
    }
}

/// Stands in for macOS and the kernel's list of connections.
private final class FakeKeeping: @unchecked Sendable {
    private let lock = NSLock()
    private var _asked: [String] = [], _running: [Int: () -> Void] = [:], _most = 0, _real = true, _refuses = false, _stuck: DispatchSemaphore?
    private var process: pid_t = 0
    var asked: [String] { lock.withLock { _asked } }
    var running: Int { lock.withLock { _running.count } }
    /// The most at the same time.
    var most: Int { lock.withLock { _most } }
    var real: Bool { get { lock.withLock { _real } } set { lock.withLock { _real = newValue } } }
    var refuses: Bool { get { lock.withLock { _refuses } } set { lock.withLock { _refuses = newValue } } }
    var stuck: DispatchSemaphore? { get { lock.withLock { _stuck } } set { lock.withLock { _stuck = newValue } } }

    func isReal(_ ends: ConnectionEnds, _ process: pid_t) -> Bool { lock.withLock { self.process = process; return _real } }
    func request(_ ends: ConnectionEnds, _ gone: @escaping () -> Void) -> (() -> Void)? {
        stuck?.wait()
        func text(_ address: UInt32) -> String { [24, 16, 8, 0].map { String(address >> $0 & 255) }.joined(separator: ".") }
        return lock.withLock {
            _asked.append("\(text(ends.mac)):\(ends.macPort) \(text(ends.server)) for \(process)")
            if _refuses { return nil }
            let id = _asked.count
            _running[id] = gone
            _most = max(_most, _running.count)
            return { self.lock.withLock { self._running[id] = nil } }
        }
    }
    func dropAll() { lock.withLock { Array(_running.values) }.forEach { $0() } }
}

/// macOS's list of wakes, with those of other apps in it. One of them is at the same moment as one of Yawn's.
private final class FakeWakes: WakeList, @unchecked Sendable {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    private struct Wake: Equatable { var date: Date, app: String }
    private static let others = [Wake(date: now + 3600, app: "com.example.other"), Wake(date: now + 7200, app: "com.example.other")]
    private let lock = NSLock()
    private var all = others, _changes: [String] = [], _most = 0, _stuckList = false, _hang: DispatchSemaphore?
    var stuckList: Bool { get { lock.withLock { _stuckList } } set { lock.withLock { _stuckList = newValue } } }
    var hang: DispatchSemaphore? { get { lock.withLock { _hang } } set { lock.withLock { _hang = newValue } } }
    var changes: [String] { lock.withLock { _changes } }
    var most: Int { lock.withLock { _most } }
    var yawns: [UInt64] { own().map { UInt64($0.timeIntervalSince1970) } }
    var othersAreThere: Bool { lock.withLock { all.filter { $0.app != "yawn" } == Self.others } }

    private static func hours(_ date: Date) -> Int { Int(date.timeIntervalSince(now) / 3600) }
    func own() -> [Date] { lock.withLock { all.filter { $0.app == "yawn" }.map(\.date) } }
    func add(_ date: Date) -> Bool {
        hang?.wait()
        return lock.withLock {
            all.append(Wake(date: date, app: "yawn"))
            _most = max(_most, all.count - Self.others.count)
            _changes.append("add \(Self.hours(date))")
            return true
        }
    }
    func remove(_ date: Date) -> Bool {
        lock.withLock {
            guard !_stuckList, let at = all.firstIndex(of: Wake(date: date, app: "yawn")) else { return false }
            all.remove(at: at)
            _changes.append("remove \(Self.hours(date))")
            return true
        }
    }
}

/// Never asks macOS for anything.
@Test func onlyYawnsOwnWakesAreFound() {
    let date = Date(timeIntervalSince1970: 1_800_000_000), yawn = "sh.starlit.yawn.roothelper"
    func wake(_ app: Any?, _ type: Any?, _ time: Any?) -> [String: Any] { ["scheduledby": app, "eventtype": type, "time": time].compactMapValues { $0 } }
    #expect(SystemWakeList.own(in: [wake("com.example.other", "wake", date), wake(yawn, "wake", date + 1), wake(nil, "wake", date), wake(yawn, "sleep", date),
                                    wake(yawn, "wakepoweron", date), wake("sh.starlit.yawn", "wake", date), wake(yawn, "wake", "soon"), wake(7, 7, 7), [:]]) == [date + 1])
}

/// Stands in for /Applications/Yawn.app and the helper's own files.
private final class FakeApp: @unchecked Sendable {
    private let lock = NSLock()
    private var _missing: [Bool], _left = 0, _looks = 0, refusals: Int
    var missing: [Bool] { get { lock.withLock { _missing } } set { lock.withLock { _missing = newValue } } }
    /// What each look finds. The last one repeats.
    init(_ missing: [Bool], refusals: Int = 0, every: Double = 0.005) { _missing = missing; self.refusals = refusals; self.every = every }
    private let every: Double
    var left: Int { lock.withLock { _left } }
    var looks: Int { lock.withLock { _looks } }
    var leaving: Leaving {
        Leaving(lookEvery: every,
                appIsMissing: { self.lock.withLock { self._looks += 1; return self._missing[min(self._looks, self._missing.count) - 1] } },
                leave: { self.lock.withLock { self._left += 1; self.refusals -= 1; return self.refusals < 0 } })
    }
}

/// The real checks, on real connections inside this process.
@Suite struct RealConnectionTests {
    /// A connection from this process to itself, and its two ports.
    private func connect() throws -> (near: Int32, far: Int32, nearPort: UInt16, farPort: UInt16) {
        func port(_ socket: Int32) -> UInt16 {
            var address = sockaddr_in(), size = socklen_t(MemoryLayout<sockaddr_in>.size)
            withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = getsockname(socket, $0, &size) } }
            return UInt16(bigEndian: address.sin_port)
        }
        let listener = socket(AF_INET, SOCK_STREAM, 0), near = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(listener) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET); address.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
        let size = socklen_t(MemoryLayout<sockaddr_in>.size)
        try withUnsafeMutablePointer(to: &address) { address in
            try address.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                try #require(bind(listener, $0, size) == 0 && listen(listener, 1) == 0)
                address.pointee.sin_port = port(listener).bigEndian
                try #require(Darwin.connect(near, $0, size) == 0)
            }
        }
        return (near, accept(listener, nil, nil), port(near), port(listener))
    }

    @Test func onlyAnOpenConnectionOfThatProcessCounts() throws {
        let (near, far, nearPort, farPort) = try connect()
        defer { close(far) }
        let home: UInt32 = 0x7F00_0001, ends = ConnectionEnds(mac: home, macPort: nearPort, server: home)
        #expect(ends.belongs(to: getpid(), serverPort: farPort))
        #expect(!ends.belongs(to: getppid(), serverPort: farPort) && !ends.belongs(to: 0, serverPort: farPort))
        #expect(!ends.belongs(to: getpid()), "not port 443")
        for wrong in [ConnectionEnds(mac: home, macPort: nearPort &+ 1, server: home), ConnectionEnds(mac: home + 1, macPort: nearPort, server: home),
                      ConnectionEnds(mac: home, macPort: nearPort, server: home + 1)] {
            #expect(!wrong.belongs(to: getpid(), serverPort: farPort))
        }
        close(near)
        #expect(!ends.belongs(to: getpid(), serverPort: farPort))

        // The server hung up, and this process hasn't closed its own end yet.
        let left = try connect(), half = ConnectionEnds(mac: home, macPort: left.nearPort, server: home)
        defer { close(left.near) }
        #expect(half.belongs(to: getpid(), serverPort: left.farPort))
        close(left.far)
        var byte: UInt8 = 0
        #expect(read(left.near, &byte, 1) == 0 && !half.belongs(to: getpid(), serverPort: left.farPort))
    }

    /// Without a pretend check, so this is the one the installed helper has.
    @Test func theHelperOnlyKeepsWhatTheAskingProcessHasOpen() async {
        let asked = Counter(), keeper = ConnectionKeeper(request: { _, _, _ in _ = asked.next(); return {} })
        let ends = ConnectionEnds(mac: 0xC0A8_0114, macPort: 50_123, server: 0x6812_0001), me = NSObject()
        #expect(ends.isOrdinary)
        let kept = await withCheckedContinuation { done in keeper.keep(ends, for: ObjectIdentifier(me), process: getpid()) { done.resume(returning: $0) } }
        #expect(!kept && asked.next() == 1, "macOS was never asked")
    }

    @Test func oddAddressesAreNeverOrdinary() {
        func ordinary(_ mac: UInt32, _ port: UInt16, _ server: UInt32) -> Bool { ConnectionEnds(mac: mac, macPort: port, server: server).isOrdinary }
        #expect(ordinary(0xC0A8_0114, 50_000, 0x6812_0001))
        #expect(!ordinary(0xC0A8_0114, 0, 0x6812_0001))
        for odd: UInt32 in [0, 0x7F00_0001, 0xE000_00FB, 0xFFFF_FFFF] {
            #expect(!ordinary(odd, 50_000, 0x6812_0001) && !ordinary(0xC0A8_0114, 50_000, odd))
        }
    }

    /// Refusals come every minute. If each one left a socket open, the helper couldn't even start pmset after a while.
    /// This refusal is pretend, but the socket is real. It goes to macOS's Bonjour service and asks for nothing.
    @Test func aRefusalLeavesNothingOpen() {
        let ends = ConnectionEnds(mac: 0xC0A8_0114, macPort: 50_123, server: 0x6812_0001)
        func sockets() -> Int {
            (0..<Int32(1024)).filter { file in
                var address = sockaddr_un(), size = socklen_t(MemoryLayout<sockaddr_un>.size)
                let found = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getpeername(file, $0, &size) } }
                guard found == 0, address.sun_family == sa_family_t(AF_UNIX) else { return false }
                return withUnsafeBytes(of: address.sun_path) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }.hasSuffix("mDNSResponder")
            }.count
        }
        var control: DNSServiceRef?
        #expect(DNSServiceCreateConnection(&control) == kDNSServiceErr_NoError && sockets() == 1, "this can see them")
        for _ in 0..<5 {
            let letGo = SleepKeepalive.request(ends, on: .main, gone: {}) { ref, _, _, _, _, _, _ in
                DNSServiceCreateConnection(ref)
                return DNSServiceErrorType(kDNSServiceErr_Refused)
            }
            #expect(letGo == nil)
        }
        #expect(sockets() == 1)
        DNSServiceRefDeallocate(control)
    }

    /// The pretend call notes what it was asked for. It can't take a list along, so that one is outside.
    @Test func macOSHearsTheRightNumbers() {
        let ends = ConnectionEnds(mac: 0xC0A8_0114, macPort: 50_123, server: 0x6812_0001)
        let letGo = SleepKeepalive.request(ends, on: .main, gone: {}) { _, _, mac, server, seconds, _, _ in
            func text(_ end: UnsafePointer<sockaddr>) -> String {
                end.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { end in
                    "\(end.pointee.sin_family == AF_INET ? "" : "not ")IPv4 \(String(cString: inet_ntoa(end.pointee.sin_addr))):\(UInt16(bigEndian: end.pointee.sin_port))"
                }
            }
            let words = "\(text(mac)) to \(text(server)) every \(seconds) s"
            heardByMacOS.withLock { $0.append(words) }
            return DNSServiceErrorType(kDNSServiceErr_Refused)
        }
        #expect(letGo == nil)
        #expect(heardByMacOS.withLock { $0 } == ["IPv4 192.168.1.20:50123 to IPv4 104.18.0.1:443 every 180 s"])
    }

    /// Only looks the call up, and never makes it.
    @Test func aMacOSWithoutTheCallOnlyMeansNo() {
        #expect(SleepKeepalive.find("DNSServiceSomethingThatIsGone") == nil)
        let ends = ConnectionEnds(mac: 0xC0A8_0114, macPort: 50_123, server: 0x6812_0001)
        #expect(SleepKeepalive.request(ends, on: .main, gone: {}, call: nil) == nil)
        #expect(SleepKeepalive.find() != nil, "this macOS has it")
        #expect(180...240 ~= SleepKeepalive.seconds)
    }
}

private let heardByMacOS = OSAllocatedUnfairLock<[String]>(initialState: [])

private final class Kept: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [xpc_object_t] = []
    func keep(_ one: xpc_object_t) { lock.withLock { all.append(one) } }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func next() -> Int { lock.withLock { count += 1; return count } }
}

private struct Endpoint: @unchecked Sendable {
    let value: xpc_endpoint_t
    init(_ value: xpc_endpoint_t) { self.value = value }
}

private final class FakeInstaller: HelperInstalling, @unchecked Sendable {
    var current: BlockerStatus
    var afterInstall: BlockerStatus
    var installError: (any Error)?
    var removeWorks = true, switchedOff = false
    var calls: [String] = [], whileInstalling: () -> Void = {}
    init(_ status: BlockerStatus, after: BlockerStatus = .ready) { current = status; afterInstall = after }
    func status() -> BlockerStatus { current }
    func leftovers() -> Bool { current != .notInstalled }
    func isSwitchedOff() -> Bool { switchedOff }
    func install() async throws {
        calls.append("install")
        whileInstalling()
        current = afterInstall
        if let installError { throw installError }
    }
    func remove() async throws { calls.append("remove"); if removeWorks { current = .notInstalled } }
}

private actor FakeLink: HelperLinking {
    var sent: [HelperOp] = []
    private var error: HelperError?
    private var silentTries = 0
    private var onSend: (@Sendable () async -> Void)?
    func set(silentTries: Int, onSend: (@Sendable () async -> Void)? = nil) { self.silentTries = silentTries; self.onSend = onSend }
    private var version = HelperWire.version
    func set(error: HelperError?) { self.error = error }
    func set(version: UInt64) { self.version = version }
    var kept: [YawnPower.ConnectionEnds?] = []
    func send(_ op: YawnPower.HelperOp, _ connection: YawnPower.ConnectionEnds?) async throws -> UInt64 {
        if op == .keepConnection { kept.append(connection) }
        sent.append(HelperOp(rawValue: op.rawValue)!)
        if let error { throw error }
        if op == .hold, silentTries > 0 {
            silentTries -= 1
            await onSend?()
            throw HelperError.noAnswer
        }
        return version
    }
    private(set) var wakes: [UInt64?] = []
    func setWake(at time: UInt64?) async throws {
        wakes.append(time)
        if let error { throw error }
        if wakes.count <= silentTries { throw HelperError.noAnswer }
    }
}

private extension HelperSleepBlocker {
    init(installer: any HelperInstalling, link: any HelperLinking, wakeLink: any HelperLinking = FakeLink()) {
        self.init(installer: installer, link: link, keepLink: FakeLink(), wakeLink: wakeLink)
    }
}

@Suite struct BlockerTests {
    private let link = FakeLink()

    /// An older helper hangs up on this too. One that was replaced hangs up once.
    @Test func askingForSleepNeverUsesTheHoldsOwn() async throws {
        let allow = FakeLink(), keep = FakeLink(), installer = FakeInstaller(.ready)
        let blocker = HelperSleepBlocker(installer: installer, link: link, keepLink: keep, allowLink: allow)
        try await blocker.setBlocked(true)
        try await blocker.allowSleep()
        #expect(await allow.sent == [.allowSleep])
        await allow.set(error: .noAnswer)
        await #expect(throws: HelperError.noAnswer) { try await blocker.allowSleep() }
        #expect(await allow.sent.count == 3)
        for error in [HelperError.refused, .notOnScreen] {
            await allow.set(error: error)
            await #expect(throws: error) { try await blocker.allowSleep() }
        }
        #expect(await blocker.status() == .ready)
        try await blocker.setBlocked(true)
        #expect(await link.sent == [.hold, .hold])
        #expect(await keep.sent.isEmpty)
        installer.current = .notInstalled
        await #expect(throws: HelperError.noAnswer) { try await blocker.allowSleep() }
        #expect(await allow.sent.count == 5)
    }

    /// An older helper hangs up on the new request. That must not end a hold.
    @Test func keepingAConnectionNeverUsesTheHoldsOwn() async throws {
        let keep = FakeLink(), installer = FakeInstaller(.ready)
        let blocker = HelperSleepBlocker(installer: installer, link: link, keepLink: keep)
        let connection = try #require(KeptConnection(mac: "192.168.1.20", port: 50_123, server: "104.18.0.1", serverPort: 443))
        try await blocker.setBlocked(true)
        try await blocker.keep(connection)
        try await blocker.keep(nil)
        #expect(await keep.kept == [YawnPower.ConnectionEnds(mac: 0xC0A8_0114, macPort: 50_123, server: 0x6812_0001), nil])
        #expect(await link.sent == [.hold])
        await keep.set(error: .noAnswer)
        await #expect(throws: HelperError.noAnswer) { try await blocker.keep(connection) }
        try await blocker.setBlocked(true)
        #expect(await blocker.status() == .ready)
        installer.current = .notInstalled
        await #expect(throws: HelperError.noAnswer) { try await blocker.keep(connection) }
        try await blocker.keep(nil)         // nobody to ask, and that's fine
        #expect(await keep.sent.count == 3)
    }

    @Test func aTimedWakeNeverUsesTheHoldsOwnConnection() async throws {
        let wake = FakeLink(), installer = FakeInstaller(.ready), date = Date(timeIntervalSince1970: 1_800_000_000.4)
        let blocker = HelperSleepBlocker(installer: installer, link: link, wakeLink: wake)
        await wake.set(silentTries: 1)      // the helper was replaced
        try await blocker.setWake(date)
        #expect(await wake.wakes == [1_800_000_000, 1_800_000_000])
        try await blocker.setWake(nil)
        #expect(await wake.wakes == [1_800_000_000, 1_800_000_000, nil])
        await wake.set(error: .noAnswer)    // an old helper
        await #expect(throws: HelperError.noAnswer) { try await blocker.setWake(date) }
        #expect(await wake.wakes.count == 5)
        try await blocker.setBlocked(true)
        #expect(await blocker.status() == .ready)
        #expect(await link.sent == [.hold])
        installer.current = .notInstalled
        await #expect(throws: HelperError.noAnswer) { try await blocker.setWake(date) }
        try await blocker.setWake(nil)
        #expect(await wake.wakes.count == 5)
    }

    @Test func uninstallEndsTheTimedWake() async throws {
        let wake = FakeLink()
        try await HelperSleepBlocker(installer: FakeInstaller(.ready), link: link, wakeLink: wake).uninstall()
        #expect(await wake.wakes == [nil])
    }

    @Test func onlyIPv4ToPort443CanBeKept() {
        #expect(KeptConnection(mac: "10.0.0.2", port: 1, server: "104.18.0.1", serverPort: 443) != nil)
        for (mac, port, server, serverPort) in [("::1", 1, "104.18.0.1", 443), ("10.0.0.2", 1, "2606:4700::1", 443), ("10.0.0.2", 1, "example.com", 443),
                                                ("10.0.0.2", 1, "104.18.0.1", 80), ("10.0.0.2", 0, "104.18.0.1", 443), ("127.0.0.1", 1, "127.0.0.1", 443),
                                                ("", 1, "", 443)] as [(String, UInt16, String, UInt16)] {
            #expect(KeptConnection(mac: mac, port: port, server: server, serverPort: serverPort) == nil)
        }
    }

    @Test func readyNeedsARealAnswer() async {
        let blocker = HelperSleepBlocker(installer: FakeInstaller(.ready), link: link)
        #expect(await blocker.status() == .ready)
        await link.set(error: .noAnswer)
        #expect(await blocker.status() == .unavailable("Yawn's helper is installed but isn't answering."))
    }

    @Test func aHoldIsTriedThreeTimes() async throws {
        let blocker = HelperSleepBlocker(installer: FakeInstaller(.ready), link: link)
        await link.set(silentTries: 2)
        try await blocker.setBlocked(true)
        #expect(await link.sent == [.hold, .hold, .hold])
        await link.set(silentTries: 3)
        await #expect(throws: HelperError.noAnswer) { try await blocker.setBlocked(true) }
        #expect(await link.sent.count == 6)
    }

    @Test func aHoldIsNeverTriedAgainAfterARelease() async {
        let blocker = HelperSleepBlocker(installer: FakeInstaller(.ready), link: link)
        await link.set(silentTries: 1) { try? await blocker.setBlocked(false) }
        await #expect(throws: HelperError.noAnswer) { try await blocker.setBlocked(true) }
        #expect(await link.sent == [.hold, .release])
    }

    @Test func aRefusalOrSleepIsNeverRepeated() async {
        let blocker = HelperSleepBlocker(installer: FakeInstaller(.ready), link: link)
        await link.set(error: .refused)
        await #expect(throws: BlockerError.refused) { try await blocker.setBlocked(true) }
        await link.set(error: .noAnswer)
        await #expect(throws: HelperError.noAnswer) { try await blocker.sleepNow() }
        #expect(await link.sent == [.hold, .sleepNow])
    }

    @Test(arguments: [(HelperError.refused, BlockerError.refused), (.notOnScreen, .notOnScreen)])
    func aRefusalStillMeansTheHelperWorks(answer: HelperError, meaning: BlockerError) async {
        let blocker = HelperSleepBlocker(installer: FakeInstaller(.ready), link: link)
        await link.set(error: answer)
        await #expect(throws: meaning) { try await blocker.setBlocked(true) }
        #expect(await blocker.status() == .ready)
    }

    @Test func checkingStatusNeverEndsAHold() async throws {
        let blocker = HelperSleepBlocker(installer: FakeInstaller(.ready), link: link)
        try await blocker.setBlocked(true)
        #expect(await blocker.status() == .ready)
        #expect(await link.sent == [.hold])
    }

    /// The hold itself says which version answers it. It goes on while the user is asked for the password.
    @Test func anOldHelperIsNoticedDuringAHold() async throws {
        let installer = FakeInstaller(.ready), blocker = HelperSleepBlocker(installer: installer, link: link)
        await link.set(version: HelperWire.version - 1)
        try await blocker.setBlocked(true)
        #expect(await blocker.status() == .outdated)
        try await blocker.prepare()
        #expect(installer.calls == ["install"])
        #expect(await blocker.status() == .ready, "the new one is in, even before the next hold")
        #expect(await link.sent == [.hold])
        await link.set(version: HelperWire.version)
        try await blocker.setBlocked(true)
        #expect(await blocker.status() == .ready)
    }

    @Test func anOldHelperStaysOldIfTheUserSaysNotNow() async throws {
        let installer = FakeInstaller(.ready), blocker = HelperSleepBlocker(installer: installer, link: link)
        installer.installError = HelperError.cancelled
        await link.set(version: HelperWire.version - 1)
        try await blocker.setBlocked(true)
        await #expect(throws: HelperError.cancelled) { try await blocker.prepare() }
        #expect(await blocker.status() == .outdated)
        #expect(await link.sent == [.hold])
    }

    @Test func realInstallFailuresAreReported() async {
        let installer = FakeInstaller(.notInstalled, after: .notInstalled)
        installer.installError = HelperError.cancelled
        await #expect(throws: HelperError.cancelled) { try await HelperSleepBlocker(installer: installer, link: link).prepare() }
    }

    @Test func aDeadHelperIsInstalledAgain() async throws {
        let installer = FakeInstaller(.ready)
        await link.set(error: .noAnswer)
        try await HelperSleepBlocker(installer: installer, link: link).prepare()
        #expect(installer.calls == ["install"])
    }

    /// The password would change nothing. One that answers is fine, whatever macOS says about it.
    @Test func aHelperTurnedOffInSystemSettingsIsNotInstalledAgain() async throws {
        let installer = FakeInstaller(.ready), blocker = HelperSleepBlocker(installer: installer, link: link)
        installer.switchedOff = true
        try await blocker.prepare()
        await link.set(error: .noAnswer)
        await #expect(throws: HelperError.switchedOff) { try await blocker.prepare() }
        #expect(installer.calls.isEmpty)
        #expect(HelperError.switchedOff.errorDescription?.contains("System Settings") == true)
        installer.switchedOff = false
        try await blocker.prepare()
        #expect(installer.calls == ["install"])
    }

    @Test func inTheWrongPlaceNothingIsInstalled() async {
        let installer = FakeInstaller(.unavailable("Move Yawn"))
        await #expect(throws: HelperUnavailable.self) { try await HelperSleepBlocker(installer: installer, link: link).prepare() }
        #expect(installer.calls.isEmpty)
    }

    /// An app update with the same helper version asks for nothing. An older helper costs one password, not two.
    @Test func onlyAnOlderHelperIsReplaced() async throws {
        let installer = FakeInstaller(.ready)
        let blocker = HelperSleepBlocker(installer: installer, link: link)
        try await blocker.prepare()
        await link.set(version: HelperWire.version + 1)
        try await blocker.prepare()
        #expect(installer.calls.isEmpty)
        await link.set(version: HelperWire.version - 1)
        #expect(await blocker.status() == .outdated)
        try await blocker.prepare()
        #expect(installer.calls == ["install"])
    }

    @Test func releasingWithoutAHelperIsFine() async throws {
        try await HelperSleepBlocker(installer: FakeInstaller(.notInstalled), link: link).setBlocked(false)
        #expect(await link.sent.isEmpty)
    }

    @Test func uninstallReleasesFirst() async throws {
        let installer = FakeInstaller(.ready)
        let blocker = HelperSleepBlocker(installer: installer, link: link)
        try await blocker.setBlocked(true)
        try await blocker.uninstall()
        #expect(await link.sent == [.hold, .release])
        #expect(installer.calls == ["remove"])
        try await blocker.uninstall()          // nothing left, so nothing to ask for
        #expect(installer.calls == ["remove"])
    }

    /// The one somebody most wants to be rid of.
    @Test func aSilentHelperCanBeRemovedToo() async throws {
        let installer = FakeInstaller(.ready), wake = FakeLink()
        await link.set(error: .noAnswer)
        await wake.set(error: .noAnswer)
        try await HelperSleepBlocker(installer: installer, link: link, wakeLink: wake).uninstall()
        #expect(installer.calls == ["remove"])
    }

    @Test func uninstallSaysIfAnythingIsLeft() async {
        let installer = FakeInstaller(.ready)
        installer.removeWorks = false
        await #expect(throws: HelperError.leftBehind) { try await HelperSleepBlocker(installer: installer, link: link).uninstall() }
    }
}

/// `FakeMac` stands in for all of this elsewhere. Without the real note, a crash would leave sleep off for good.
@Test func theHelpersNoteIsARealFile() throws {
    let folder = NSTemporaryDirectory() + "yawn-test-" + UUID().uuidString, mac = SystemPower(marker: folder + "/holding")
    defer { chmod(folder, 0o700); try? FileManager.default.removeItem(atPath: folder) }
    #expect(!mac.hasMarker() && !mac.setMarker(true), "there is no folder")
    mkdir(folder, 0o700)
    for _ in 0..<2 { #expect(mac.setMarker(true) && mac.hasMarker() && isPresent(mac.marker)) }
    for _ in 0..<2 { #expect(mac.setMarker(false) && !mac.hasMarker() && !isPresent(mac.marker)) }
    #expect(mac.setMarker(true))
    chmod(folder, 0)
    #expect(mac.hasMarker() && !mac.setMarker(false), "it can't look, so it may be there")
}

/// The helper changes sleep with one of macOS's tools. These have nothing to do with sleep.
@Test func aToolThatFailsOrHangsIsNoSuccess() {
    #expect(runTool("/usr/bin/true", [], limit: 60) && !runTool("/usr/bin/false", [], limit: 60) && !runTool("/nothing/here", [], limit: 60))
    #expect(runTool("/bin/sh", ["-c", "[ \"$0$1\" = ab ] && [ -z \"$HOME\" ]", "a", "b"], limit: 60), "with its arguments, and no environment")
    let began = ContinuousClock.now
    #expect(!runTool("/bin/sleep", ["200"], limit: 0.1) && ContinuousClock.now - began < .seconds(60))
}

/// The helper's note is there the whole time that sleep is off because of it. If it can't be looked for, it may be there.
@Test func knowsWhetherTheHelperTurnedSleepOff() throws {
    let top = NSTemporaryDirectory() + "yawn-test-" + UUID().uuidString
    defer { chmod(top + "/private/var/db", 0o700); try? FileManager.default.removeItem(atPath: top) }
    let files = YawnPower.RootFiles(top: top, owner: getuid()), folder = top + "/private/var/db"
    #expect(!HelperSleepBlocker.mayHaveTurnedSleepOff(files))
    try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    #expect(!HelperSleepBlocker.mayHaveTurnedSleepOff(files))
    FileManager.default.createFile(atPath: files.marker, contents: nil)
    #expect(HelperSleepBlocker.mayHaveTurnedSleepOff(files))
    try FileManager.default.removeItem(atPath: files.marker)
    chmod(folder, 0)
    #expect(HelperSleepBlocker.mayHaveTurnedSleepOff(files))
}

/// The menu may look in the middle of a change, so the note comes first and goes last.
@Test func theNoteIsThereWheneverTheHelperTurnedSleepOff() {
    let mac = FakeMac(), lease = mac.lease(Int.self)
    #expect(lease.hold(1) && mac.disabled && mac.marker)
    mac.broken = true
    #expect(!lease.release(1) && mac.disabled && mac.marker, "sleep isn't back yet")
    mac.broken = false
    lease.recover()
    #expect(!mac.disabled && !mac.marker && mac.alwaysMarked)
}

/// Any of its three files, also alone, or nothing could take the rest away.
@Test func removingOnlyAsksForThePasswordIfTheHelperIsThere() throws {
    let top = NSTemporaryDirectory() + "yawn-test-" + UUID().uuidString
    defer { try? FileManager.default.removeItem(atPath: top) }
    let files = YawnPower.RootFiles(top: top, owner: getuid())
    let blocker = HelperSleepBlocker(installer: AdminInstaller(files: files), link: FakeLink())
    #expect(!blocker.removingNeedsPassword)
    for path in [files.helper, files.plist, files.marker] {
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: path, contents: nil)
        #expect(blocker.removingNeedsPassword, "\(path)")
        unlink(path)
        #expect(!blocker.removingNeedsPassword)
    }
}
