import Foundation

/// Keeps the blocker's one timed wake as it should be. Says it again once a minute, because the blocker forgets it if it
/// was restarted, and doesn't try more often if that fails.
@MainActor final class TimedWakeKeeper {
    private let blocker: any SleepBlocking
    private let clock: any TimeKeeping
    /// What the blocker confirmed.
    private(set) var date: Date?
    private var wanted: Date?
    private var said = -Double.infinity
    private var failed = false
    /// How long the Mac had slept when the wake was last confirmed.
    private var asleep = 0.0

    private static let again = 60.0

    init(blocker: any SleepBlocking, clock: any TimeKeeping) { self.blocker = blocker; self.clock = clock }

    /// True once after a wake came. The Mac slept until then, unless something else woke it first.
    func wokeTheMac() -> Bool {
        guard let date, clock.now >= date else { return false }
        (self.date, wanted) = (nil, nil)
        return clock.timeAsleep - asleep >= 1
    }

    /// Whether it had to ask. Someone without plans never needs the blocker for this.
    func set(_ new: Date?) async -> Bool {
        let isOld = clock.steady - said >= Self.again
        guard new != wanted || (failed || new != nil) && isOld else { return false }
        (wanted, said, asleep) = (new, clock.steady, clock.timeAsleep)
        do {
            try await blocker.setWake(new)
            (date, failed) = (new, false)
        } catch {
            (date, failed) = (nil, true)
        }
        return true
    }
}
