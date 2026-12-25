import Foundation
import IOKit.pwr_mgt

/// macOS's list of planned wakes, which every app on the Mac shares. Tests use a fake.
protocol WakeList {
    /// Only the ones with Yawn's name.
    func own() -> [Date]
    func add(_ date: Date) -> Bool
    /// Only ever removes one with Yawn's name.
    func remove(_ date: Date) -> Bool
}

/// Has macOS wake the Mac once, shortly before Claude Code continues by itself. There is never more than one such wake,
/// it is cancelled when Yawn disconnects, and it can't turn on a Mac that is shut down. macOS keeps its list even if
/// this process dies, so a new helper first removes what an earlier one left.
///
/// This runs on its own queue, and `Lease` never waits for it. If macOS is slow or refuses, only this wake is missing.
final class TimedWake: @unchecked Sendable {
    /// A wake can be planned at most this many seconds ahead: 8 days, enough for something that runs weekly.
    static let furthest = 8 * 24 * 3600.0

    private let queue = DispatchQueue(label: "sh.starlit.yawn.wake")
    private let list: any WakeList
    private let now: () -> Date
    /// The Yawn that asked for the wake.
    private var holder: ObjectIdentifier?

    init(list: any WakeList = SystemWakeList(), now: @escaping () -> Date = { Date() }) { self.list = list; self.now = now }

    /// Call once at launch.
    func recover() { queue.async(execute: DispatchWorkItem { [self] in _ = clear() }) }

    /// `time` is in seconds since 1970, or nil for no wake. A new request replaces the previous one. `answer` gets true
    /// if macOS's list is now as requested.
    func set(_ time: UInt64?, for asker: ObjectIdentifier, answer: @escaping @Sendable (Bool) -> Void) {
        queue.async { [self] in
            guard let time else { return answer(holder == nil || holder == asker ? clear() : true) }
            let date = Date(timeIntervalSince1970: Double(time)), away = date.timeIntervalSince(now())
            guard away > 0, away <= Self.furthest else {
                if holder == asker { _ = clear() }
                return answer(false)
            }
            guard clear(except: date) else { return answer(false) }
            guard list.own().contains(date) || list.add(date) else { return answer(false) }
            holder = asker
            answer(true)
        }
    }

    /// Yawn's connection was lost, so its wake is cancelled.
    func lost(_ old: ObjectIdentifier) {
        queue.async { [self] in if holder == old { _ = clear() } }
    }

    /// For when the helper itself is stopped. Waits at most `limit` seconds, in case macOS hangs.
    func stop(limit: Double = 2) {
        let done = DispatchSemaphore(value: 0)
        queue.async(execute: DispatchWorkItem { [self] in _ = clear(); done.signal() })
        _ = done.wait(timeout: .now() + limit)
    }

    /// Removes Yawn's planned wakes except `kept`. True if none of the others can still wake the Mac: one in the past
    /// does nothing, even if it couldn't be removed.
    private func clear(except kept: Date? = nil) -> Bool {
        if kept == nil { holder = nil }
        return list.own().filter { $0 != kept }.map { list.remove($0) || $0 <= now() }.allSatisfy { $0 }
    }
}

/// The real list. "wake" only wakes a sleeping Mac: one that is switched off, or whose battery is empty, stays off.
struct SystemWakeList: WakeList {
    private static var name: CFString { HelperWire.installedLabel as CFString }
    private static var type: CFString { kIOPMAutoWake as CFString }

    func own() -> [Date] {
        Self.own(in: IOPMCopyScheduledPowerEvents()?.takeRetainedValue() as? [[String: Any]] ?? [])
    }
    static func own(in all: [[String: Any]]) -> [Date] {
        all.filter { $0[kIOPMPowerEventAppNameKey] as? String == name as String && $0[kIOPMPowerEventTypeKey] as? String == type as String }
            .compactMap { $0[kIOPMPowerEventTimeKey] as? Date }
    }
    // macOS only removes what has exactly this time, name and type.
    func add(_ date: Date) -> Bool { IOPMSchedulePowerEvent(date as CFDate, Self.name, Self.type) == kIOReturnSuccess }
    func remove(_ date: Date) -> Bool { IOPMCancelScheduledPowerEvent(date as CFDate, Self.name, Self.type) == kIOReturnSuccess }
}
