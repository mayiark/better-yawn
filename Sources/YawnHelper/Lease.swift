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
    /// The marker file, which says that Yawn itself turned normal sleep off. It survives a crash and a restart of the
    /// Mac.
    func hasMarker() -> Bool
    func setMarker(_ present: Bool) -> Bool
}

/// Battery and heat, measured by the helper itself. It never takes these values from the app.
struct Danger {
    enum Battery: Equatable { case percent(Int), unreadable, none }
    /// Also checked on the charger, because a weak charger can't always keep up with a busy Mac.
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
    /// After this many seconds without a battery or heat reading, the Mac counts as unsafe to keep awake.
    static let longestUnreadable = 10.0
}

/// Decides when normal sleep is off. One connection at a time holds the lease, and it runs out by itself unless Yawn
/// renews it. There is no limit for the total time, because an agent may work for days. Yawn has to notice when the
/// work is done.
///
/// The setting is stored in macOS and stays on if this process dies. The marker file tells the next start whether Yawn
/// had turned normal sleep off. If another app had already turned it off before Yawn did, it stays off unless the user
/// asks for normal sleep.
///
/// Turning normal sleep back on doesn't put a closed Mac to sleep. After a release, that is up to Yawn. If a hold ends
/// without Yawn, the helper gives Yawn time to come back and then puts a closed Mac to sleep itself.
///
/// Not thread-safe: the server only uses it on its own queue.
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
    /// The connection that holds the lease. Nil if there is no hold, or if the connection was lost and Yawn may still
    /// reconnect.
    private var holder: Holder?
    private var sleepAt: Double?
    /// The heat limit of the current hold. Reset when the hold ends.
    private var heatLimit = Danger.Heat.hot
    /// Yawn itself may have turned normal sleep off. True from just before the setting is changed until normal sleep is
    /// confirmed to be back on.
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
        // If normal sleep is off already, this is a renewal, or another app turned it off. In the second case the
        // setting stays the other app's.
        if power.isSleepDisabled() != true {
            // The marker is written first, so a crash can never leave normal sleep off without a marker.
            isOurs = true
            guard power.setMarker(true), power.setSleepDisabled(true) else {
                // The next tick turns normal sleep back on, so one call never makes two slow changes.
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

    /// True if Yawn itself no longer keeps normal sleep off, or if a newer connection holds the lease.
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

    /// The connection was lost. The hold goes on for a few seconds, so Yawn can reconnect without a gap.
    func lost(_ old: Holder) {
        guard holder == old, let end else { return }
        holder = nil
        self.end = min(end, now() + Self.reconnect)
    }

    /// Ends the hold, no matter which connection has it. For when the helper is stopped or about to remove itself.
    /// True if Yawn itself no longer keeps normal sleep off.
    func dropAll() -> Bool {
        forget()
        return restoreIfUnused()
    }

    /// The user wants normal sleep back on, no matter which app turned it off. True if it is on again, or will be when
    /// the current hold ends.
    func allowSleep() -> Bool {
        if end == nil, !isOurs { return power.isSleepDisabled() == false || power.setSleepDisabled(false) }
        if end != nil, !isOurs, power.isSleepDisabled() != false {
            // Yawn is holding the Mac awake while another app keeps normal sleep off. From now on the setting counts as
            // Yawn's own, so normal sleep comes back when the hold ends, even after a crash.
            guard power.setMarker(true) else { return false }
            isOurs = true
        }
        return end != nil || restoreIfUnused()
    }

    /// Refuses if the lid is open, because the user may just have opened it and Yawn may not know yet.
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
        // Give up after this long, for example because the Mac slept in the meantime or something else prevented sleep.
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
            // Always sent, even if normal sleep already looks on: an earlier change may still be on its way.
            isOurs = !(power.setSleepDisabled(false) && power.setMarker(false))
        }
        return !isOurs
    }
}
