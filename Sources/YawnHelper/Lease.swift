/// What the helper reads and changes on the Mac. Tests use a fake.
protocol PowerControl {
    func danger() -> Danger
    /// Nil if it can't be read.
    func isSleepDisabled() -> Bool?
    /// True only if the change really happened. Must return within `Lease.slowestChange` seconds.
    func setSleepDisabled(_ disabled: Bool) -> Bool
    /// Nil if it can't be read, or if this Mac has no lid.
    func lidIsClosed() -> Bool?
    /// The lid is closed and macOS would normally sleep because of it, so no external display is in use.
    func shouldSleepWithLid() -> Bool
    func sleepNow() -> Bool
    /// Yawn's note to itself that the block is its own. It outlives a crash and a restart of the Mac.
    func hasMarker() -> Bool
    func setMarker(_ present: Bool) -> Bool
}

/// The helper's own readings, never the app's.
struct Danger {
    enum Battery: Equatable { case percent(Int), unreadable, none }
    /// The same on the charger, because a weak one can still lose to a busy Mac.
    var battery: Battery
    enum Heat: Int, Comparable {
        case fine, hot, veryHot
        static func < (a: Heat, b: Heat) -> Bool { a.rawValue < b.rawValue }
    }
    /// Nil if it can't be read.
    var heat: Heat?
}

/// Fixed limits. The app can't change them, except that the user may choose one of two levels of heat. While sleep is off,
/// macOS also ignores its own low battery and overheating sleep (checkSystemSleepAllowed in Apple's IOPMrootDomain.cpp), so
/// these must hold even if Yawn's checks fail.
enum SafetyLimit {
    static let batteryPercent = 10
    /// How long a reading may be missing before that counts as danger.
    static let longestUnreadable = 10.0
}

/// Decides when normal sleep is off. One connection at a time holds the lease, and it runs out by itself unless Yawn
/// renews it. There is no longest time, because an agent may work for days. Yawn has to notice when nothing works any more.
/// The setting lives in macOS and outlives this process, so the marker says whether a crash left Yawn's block on.
/// A block that another app set first is never cleared, unless the user asks for that.
///
/// Turning normal sleep back on doesn't make a closed Mac sleep. When Yawn releases, Yawn decides. When a hold ends
/// without Yawn, this puts a closed Mac to sleep itself, after giving Yawn time to come back.
/// Not thread safe: the server only uses it on its own queue.
final class Lease<Holder: Equatable> {
    static var seconds: Double { 15 }
    static var slowestChange: Double { 5 }
    /// After a lost connection, how long the hold waits for Yawn to connect again.
    static var reconnect: Double { 5 }
    /// Longer than the 8 s between Yawn's renewals, so a working Yawn is always heard first.
    static var beforeSleep: Double { 10 }

    private let power: any PowerControl
    private let now: () -> Double
    private var end: Double?
    /// Nil during `reconnect`.
    private var holder: Holder?
    private var sleepAt: Double?
    /// Belongs to the hold and ends with it.
    private var heatLimit = Danger.Heat.hot
    /// Yawn's own block may be on. True from before the setting is turned on until it is known to be off again.
    private var isOurs: Bool
    private var unreadableSince: Double?

    /// `now` must keep counting while the Mac sleeps and must not follow clock changes.
    init(power: any PowerControl, now: @escaping () -> Double) {
        self.power = power
        self.now = now
        isOurs = power.hasMarker()
    }

    /// While this is true, `tick` has to be called every second.
    var needsTicks: Bool { isOurs || end != nil || sleepAt != nil }

    /// Call once at launch.
    func recover() {
        if isOurs { endWithoutYawn() }
        tick()
    }

    func hold(_ new: Holder, until heat: Danger.Heat = .hot) -> Bool {
        guard isSafe(until: heat) else {
            if end != nil { endWithoutYawn() }
            _ = restoreIfUnused()
            return false
        }
        // Already on: either this is a renewal, or another app's block is doing the job and stays theirs.
        if power.isSleepDisabled() != true {
            // The marker comes first, so there is no moment when a crash could leave an unmarked block.
            isOurs = true
            guard power.setMarker(true), power.setSleepDisabled(true) else {
                // Restored by the next tick, so one call never makes two slow changes.
                forget()
                return false
            }
        }
        holder = new
        end = now() + Self.seconds
        heatLimit = heat
        sleepAt = nil
        return true
    }

    /// True if Yawn's block is confirmed gone, or if a newer connection holds it.
    func release(_ old: Holder) -> Bool {
        if let holder, holder != old { return true }
        if holder == old {
            forget()
            sleepAt = nil
        } else if end != nil {
            endWithoutYawn()   // left by a lost connection, and this may only be a new Yawn asking if the helper works
        }
        return restoreIfUnused()
    }

    /// The connection is gone. A quick reconnect keeps the hold without a gap.
    func lost(_ old: Holder) {
        guard holder == old, let end else { return }
        holder = nil
        self.end = min(end, now() + Self.reconnect)
    }

    /// For when the helper itself is stopped.
    func dropAll() -> Bool {
        forget()
        return restoreIfUnused()
    }

    /// The user wants normal sleep back, whoever turned it off. True if it is back, or comes back when the hold ends.
    func allowSleep() -> Bool {
        if end == nil, !isOurs { return power.isSleepDisabled() == false || power.setSleepDisabled(false) }
        if end != nil, !isOurs, power.isSleepDisabled() != false {
            // Somebody's agent works behind another app's block. From now on the block counts as Yawn's own, so the end of the
            // hold clears it, also after a crash.
            guard power.setMarker(true) else { return false }
            isOurs = true
        }
        return end != nil || restoreIfUnused()
    }

    /// Refuses if the lid was just opened, because Yawn may not have heard of that yet.
    func sleepNow(_ asker: Holder) -> Bool {
        guard release(asker), end == nil, power.lidIsClosed() != false else { return false }
        sleepAt = nil
        return power.sleepNow()
    }

    /// Ends a hold that ran out or became unsafe, and tries again if an earlier restore failed.
    func tick() {
        if let end, now() >= end || !isSafe(until: heatLimit) { endWithoutYawn() }
        let isRestored = restoreIfUnused()
        guard let sleepAt, now() >= sleepAt else { return }
        // If the Mac slept or something else stops it for this long, the moment has passed.
        let tooLate = now() >= sleepAt + Self.beforeSleep
        if tooLate || isRestored && power.shouldSleepWithLid() && power.sleepNow() { self.sleepAt = nil }
    }

    private func forget() {
        end = nil
        holder = nil
        heatLimit = .hot
    }

    private func endWithoutYawn() {
        forget()
        sleepAt = now() + Self.beforeSleep
    }

    private func isSafe(until limit: Danger.Heat) -> Bool {
        let danger = power.danger()
        if let heat = danger.heat, heat >= limit { return false }
        var unreadable = danger.heat == nil
        switch danger.battery {
        case .percent(let percent): if percent <= SafetyLimit.batteryPercent { return false }
        case .unreadable: unreadable = true
        case .none: break
        }
        guard unreadable else { unreadableSince = nil; return true }
        let since = unreadableSince ?? now()
        unreadableSince = since
        return now() - since < SafetyLimit.longestUnreadable
    }

    private func restoreIfUnused() -> Bool {
        if end == nil, isOurs {
            // Always sent, even if it already looks off: an earlier change may still be on its way.
            isOurs = !(power.setSleepDisabled(false) && power.setMarker(false))
        }
        return !isOurs
    }
}
