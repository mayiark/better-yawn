import Foundation
import IOKit.ps
import Testing
import YawnCore
@testable import YawnMac

private let now = Date(timeIntervalSince1970: 1_800_000_000)

@Test func lidKeepsTheTimeItClosed() {
    let earlier = now.addingTimeInterval(-600)
    #expect(Reading.lidClosedSince(closed: true, externalDisplay: false, before: nil, now: now) == now)
    #expect(Reading.lidClosedSince(closed: true, externalDisplay: false, before: earlier, now: now) == earlier)
    #expect(Reading.lidClosedSince(closed: false, externalDisplay: false, before: earlier, now: now) == nil)
}

@Test func aClosedLidAtADeskCountsAsOpen() {
    #expect(Reading.lidClosedSince(closed: true, externalDisplay: true, before: nil, now: now) == nil)
    #expect(Reading.isExternal(builtIn: false, vendor: 1552))
    #expect(!Reading.isExternal(builtIn: true, vendor: 1552))
    #expect(!Reading.isExternal(builtIn: false, vendor: 0x756E_6B6E))   // "unkn"
}

/// The menu only mentions the lid if there is one, it's open, and closing it matters.
@Test(arguments: [(false, true), (true, false), (nil, false)]) func onlyALidThatIsOpenIsOpen(lid: Bool?, isOpen: Bool) {
    for externalDisplay in [false, true] {
        let earlier = MacState(lidClosedSince: now.addingTimeInterval(-600)), screenOn = now.addingTimeInterval(-60)
        let state = Reading.state(lid: lid, externalDisplay: externalDisplay, power: (true, 40), heat: .warm, screenOnSince: screenOn, before: earlier, now: now)
        #expect(state == MacState(lidClosedSince: lid == true && !externalDisplay ? earlier.lidClosedSince : nil, lidIsOpen: isOpen && !externalDisplay, onBattery: true,
                                  batteryPercent: 40, heat: .warm, screenOnSince: screenOn))
    }
}

@Test func batteryReadings() {
    func power(_ state: String, _ current: Int?, of full: Int = 100) -> (onBattery: Bool, percent: Int) {
        var battery: [String: Any] = [kIOPSTypeKey: kIOPSInternalBatteryType, kIOPSPowerSourceStateKey: state, kIOPSMaxCapacityKey: full]
        battery[kIOPSCurrentCapacityKey] = current
        return Reading.power(from: [battery])
    }
    #expect(power(kIOPSBatteryPowerValue, 15) == (true, 15))
    #expect(power(kIOPSACPowerValue, 40, of: 80) == (false, 50))
    #expect(power(kIOPSBatteryPowerValue, nil) == (true, 0))
    #expect(Reading.power(from: []) == (false, 100))
}

@Test func heatReadings() {
    #expect([ProcessInfo.ThermalState.nominal, .fair, .serious, .critical].map(Heat.init) == [.normal, .warm, .serious, .critical])
}

@Test(.timeLimit(.minutes(1))) func realSensorsAnswerAtOnce() async {
    for await state in MacSensor().states() {
        #expect((0...100).contains(state.batteryPercent))
        break
    }
}

@Test(.timeLimit(.minutes(1))) func aLookIsOnlyForSomebodyWhoListens() async {
    let sensor = MacSensor()
    #expect(await sensor.look() == nil)
    var states = sensor.states().makeAsyncIterator()
    _ = await states.next()
    #expect(await sensor.look() != nil)
}
