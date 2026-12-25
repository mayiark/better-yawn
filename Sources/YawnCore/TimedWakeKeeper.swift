import Foundation

/// Keeps the helper's one timed wake as it should be. Repeats it about once a minute, because the helper forgets it if
/// it was restarted. If that fails, it doesn't try more often either.
@MainActor final class TimedWakeKeeper {
    private let blocker: any SleepBlocking
    private let clock: any TimeKeeping
    /// The wake that the helper has confirmed.
    private(set) var date: Date?
    private var wanted: Date?
    private var said = -Double.infinity
    private var failed = false
    /// How long the Mac had slept when the wake was last requested.
    private var asleep = 0.0

    private static let again = 60.0

    init(blocker: any SleepBlocking, clock: any TimeKeeping) { self.blocker = blocker; self.clock = clock }

    /// True once after the time of the wake, if the Mac has slept since the last request. Something else may have woken
    /// it first.
    func wokeTheMac() -> Bool {
        guard let date, clock.now >= date else { return false }
        (self.date, wanted) = (nil, nil)
        return clock.timeAsleep - asleep >= 1
    }

    /// Returns whether it had to ask the helper. If no run was ever planned, this never asks.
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
