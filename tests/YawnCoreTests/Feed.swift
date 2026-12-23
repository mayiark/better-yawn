import os
import Testing

/// A stream for the app to read, and the end that feeds it. The app reads on the main thread, but every value takes a trip
/// over another one. On a busy Mac that trip can take longer than hours of pretend time, so the test has to know when it
/// is over. A pretend clock needs no trip as long as its `sleep` stays on the main thread.
final class Feed<Value: Sendable>: Sendable {
    private struct State { var values: [Value] = [], reader: CheckedContinuation<Value?, Never>?, begun = false, ended = false }
    private let state = OSAllocatedUnfairLock(initialState: State())

    /// Can be read once.
    var stream: AsyncStream<Value> {
        state.withLock { $0.begun = true }
        return AsyncStream { await self.next() } onCancel: { self.finish() }
    }
    func yield(_ value: Value) {
        state.withLock { state in
            if let reader = state.reader { reader.resume(returning: value) } else { state.values.append(value) }
            state.reader = nil
        }
    }
    func finish() { state.withLock { $0.ended = true; $0.reader?.resume(returning: nil); $0.reader = nil } }

    /// The app has dealt with every value and waits for the next, or doesn't listen.
    var isRead: Bool { state.withLock { !$0.begun || $0.ended || $0.reader != nil } }

    private func next() async -> Value? {
        await withCheckedContinuation { reader in
            state.withLock { state in
                if !state.values.isEmpty { reader.resume(returning: state.values.removeFirst()) }
                else if state.ended { reader.resume(returning: nil) }
                else { state.reader = reader }
            }
        }
    }
}

/// Lets everything that is ready run, until nothing was left to read for this many turns.
@MainActor func settle(_ turns: Int, _ isRead: () -> Bool) async {
    let began = ContinuousClock.now
    var quiet = 0
    while quiet < turns {
        await Task.yield()
        quiet = isRead() ? quiet + 1 : 0
        if quiet == 0, ContinuousClock.now - began > .seconds(30) { return _ = Issue.record("the app stopped listening") }
    }
}
