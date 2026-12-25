import AppKit
import Foundation
import IOKit.ps
import IOKit.pwr_mgt
import YawnCore
import notify
import os

/// Reads the lid, displays, screen, battery, charger and heat. macOS says when something
/// has changed, so nothing runs in between.
public struct MacSensor: MacSensing {
    public init() {}
    private let watching = OSAllocatedUnfairLock<Watcher?>(initialState: nil)

    /// Sends the current state at once, then again after every change. Changes of the displays only
    /// arrive if the app's main run loop runs.
    public func states() -> AsyncStream<MacState> {
        AsyncStream { continuation in
            let watcher = Watcher { continuation.yield($0) }
            watching.withLock { $0 = watcher }
            continuation.onTermination = { _ in watcher.stop() }
            watcher.start()
        }
    }

    /// Takes less than a millisecond. If something has changed, `states` sends it too. Nil before
    /// `states` was called and after it ended.
    public func look() async -> MacState? { await watching.withLock { $0 }?.look() }

    public func lidIsClosed() async -> Bool {
        Reading.lid() == true && !Reading.hasExternalDisplay()
    }

    /// Whether something, usually Yawn's helper, has turned sleep off for the whole Mac. Nil if macOS doesn't say.
    public static func sleepIsOff() -> Bool? { Reading.sleepIsOff() }
}

/// Everything here happens on `queue`.
private final class Watcher: @unchecked Sendable {
    private let queue = DispatchQueue(label: "sh.starlit.yawn.sensors", qos: .userInitiated)
    private let send: @Sendable (MacState) -> Void
    private var last: MacState?
    private var stopped = false

    private let powerRoot = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
    private var lidPort: IONotificationPortRef?
    private var lidNotice: io_object_t = 0
    private var batteryNotices: [Int32] = []
    private var heatNotice: (any NSObjectProtocol)?
    private var screenNotice: (any NSObjectProtocol)?
    private var screenOnSince: Date?

    init(send: @escaping @Sendable (MacState) -> Void) { self.send = send }

    func start() { queue.async { self.watch(); self.check() } }

    private func watch() {
        guard !stopped else { return }
        // Kept alive for the callbacks until `stop`.
        let me = Unmanaged.passRetained(self).toOpaque()

        // macOS sends this when the lid moves, and for a few rare power changes.
        lidPort = IONotificationPortCreate(kIOMainPortDefault)
        IONotificationPortSetDispatchQueue(lidPort, queue)
        IOServiceAddInterestNotification(lidPort, powerRoot, kIOGeneralInterest, { me, _, _, _ in
            Watcher.from(me)?.check()
        }, me, &lidNotice)

        // The first is the charger, at once. The second is the battery level, about once a minute.
        for name in [kIOPSNotifyPowerSource, kIOPSNotifyTimeRemaining] {
            var token: Int32 = 0
            let result = notify_register_dispatch(name, &token, queue) { [weak self] _ in self?.check() }
            if result == UInt32(NOTIFY_STATUS_OK) { batteryNotices.append(token) }
        }

        // Heat changes are only announced to apps that have read it once, which `check` does.
        heatNotice = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: nil
        ) { [weak self] _ in self?.checkSoon() }

        // Not sent when macOS wakes the Mac for a moment in the background, because the screen stays off then. A planned
        // wake on the charger does turn it on, even under a closed lid.
        screenNotice = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: nil
        ) { [weak self] _ in
            self?.screenTurnedOn()
        }

        CGDisplayRegisterReconfigurationCallback(displaysChanged, me)
    }

    func stop() {
        queue.async { [self] in
            guard !stopped else { return }
            stopped = true
            guard let lidPort else { return }
            IOObjectRelease(lidNotice)
            IONotificationPortDestroy(lidPort)
            IOObjectRelease(powerRoot)
            batteryNotices.forEach { notify_cancel($0) }
            if let heatNotice { NotificationCenter.default.removeObserver(heatNotice) }
            if let screenNotice { NSWorkspace.shared.notificationCenter.removeObserver(screenNotice) }
            // Display callbacks arrive on the main thread, so they are ended there.
            DispatchQueue.main.async {
                let me = Unmanaged.passUnretained(self)
                CGDisplayRemoveReconfigurationCallback(displaysChanged, me.toOpaque())
                me.release()
            }
        }
    }

    private func screenTurnedOn() {
        let now = Date()
        queue.async { self.screenOnSince = now; self.check() }
    }

    func look() async -> MacState? {
        await withCheckedContinuation { done in queue.async { self.check(); done.resume(returning: self.stopped ? nil : self.last) } }
    }

    func checkSoon() { queue.async { self.check() } }

    private func check() {
        guard !stopped else { return }
        let state = Reading.state(lid: Reading.lid(), externalDisplay: Reading.hasExternalDisplay(), power: Reading.power(),
                                  heat: Heat(ProcessInfo.processInfo.thermalState), screenOnSince: screenOnSince, before: last, now: Date())
        guard state != last else { return }
        last = state
        send(state)
    }

    static func from(_ pointer: UnsafeMutableRawPointer?) -> Watcher? {
        pointer.map { Unmanaged<Watcher>.fromOpaque($0).takeUnretainedValue() }
    }
}

private func displaysChanged(_: CGDirectDisplayID, flags: CGDisplayChangeSummaryFlags, me: UnsafeMutableRawPointer?) {
    if !flags.contains(.beginConfigurationFlag) { Watcher.from(me)?.checkSoon() }
}

/// Single readings, and what they mean.
enum Reading {
    static func state(lid: Bool?, externalDisplay: Bool, power: (onBattery: Bool, percent: Int), heat: Heat, screenOnSince: Date?,
                      before: MacState?, now: Date) -> MacState {
        MacState(lidClosedSince: lidClosedSince(closed: lid == true, externalDisplay: externalDisplay, before: before?.lidClosedSince, now: now),
                 lidIsOpen: lid == false && !externalDisplay, onBattery: power.onBattery, batteryPercent: power.percent, heat: heat, screenOnSince: screenOnSince)
    }

    /// With an external display the lid being closed means "used at a desk", and macOS wouldn't sleep either.
    /// So that counts as open, or Yawn would put the Mac to sleep while someone is using it.
    static func lidClosedSince(closed: Bool, externalDisplay: Bool, before: Date?, now: Date) -> Date? {
        closed && !externalDisplay ? before ?? now : nil
    }

    /// True if it is closed. Nil if it can't be read, or if this Mac has no lid.
    static func lid() -> Bool? { rootDomain(kAppleClamshellStateKey) }

    static func sleepIsOff() -> Bool? { rootDomain("SleepDisabled") }

    private static func rootDomain(_ key: String) -> Bool? {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != 0 else { return nil }
        defer { IOObjectRelease(root) }
        return IORegistryEntryCreateCFProperty(root, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Bool
    }

    /// Counts every connected display, even one that is asleep. macOS's list of "active" displays leaves those out.
    static func hasExternalDisplay() -> Bool {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(UInt32(ids.count), &ids, &count) == .success else { return false }
        return ids.prefix(Int(count)).contains {
            isExternal(builtIn: CGDisplayIsBuiltin($0) != 0, vendor: CGDisplayVendorNumber($0))
        }
    }

    /// With no real display left, macOS may show a stand-in that has no known maker.
    static func isExternal(builtIn: Bool, vendor: UInt32) -> Bool {
        !builtIn && ![0, UInt32.max, UInt32(kDisplayVendorIDUnknown)].contains(vendor)
    }

    static func power() -> (onBattery: Bool, percent: Int) {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return (true, 0) }
        let sources = list.compactMap {
            IOPSGetPowerSourceDescription(info, $0)?.takeUnretainedValue() as? [String: Any]
        }
        return power(from: sources)
    }

    /// A Mac without a battery counts as full and plugged in. A battery whose level can't be read counts as empty, so
    /// on battery Yawn lets the Mac sleep instead of draining it.
    static func power(from sources: [[String: Any]]) -> (onBattery: Bool, percent: Int) {
        guard let battery = sources.first(where: { $0[kIOPSTypeKey] as? String == kIOPSInternalBatteryType }) else {
            return (false, 100)
        }
        let onBattery = battery[kIOPSPowerSourceStateKey] as? String != kIOPSACPowerValue
        guard let current = battery[kIOPSCurrentCapacityKey] as? Int, let full = battery[kIOPSMaxCapacityKey] as? Int, full > 0
        else { return (onBattery, 0) }
        return (onBattery, min(100, max(0, current * 100 / full)))
    }
}

extension Heat {
    init(_ state: ProcessInfo.ThermalState) {
        self = switch state {
        case .nominal: .normal
        case .fair: .warm
        case .serious: .serious
        case .critical: .critical
        @unknown default: .critical
        }
    }
}
