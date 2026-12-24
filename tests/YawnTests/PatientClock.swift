import Foundation
import os
import YawnCore

/// Time that waits for everybody. It goes on in small steps, and only after the main thread, Swift's tasks and the queues all
/// had a turn. A clock that runs on the real one goes on while a busy Mac doesn't let Yawn do anything, and then limits run out
/// that never would.
final class PatientClock: TimeKeeping, @unchecked Sendable {
    private struct State {
        var steady = 0.0, asleep = 0.0, isGoing = false
        var waits: [UUID: (until: Double, go: CheckedContinuation<Void, any Error>)] = [:]
    }
    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    private let step: Double, began: Date?

    /// The longest step in seconds. One takes a little over a millisecond. `now` is the real time, unless it has a beginning.
    init(step: Double, from began: Date? = nil) { self.step = step; self.began = began }

    var steady: Double { state.withLock { $0.steady } }
    var now: Date { began.map { $0 + steady } ?? Date() }
    var timeAsleep: Double { state.withLock { $0.asleep } }

    /// The Mac sleeps, then wakes.
    func nap(_ seconds: Double) { state.withLock { $0.steady += seconds; $0.asleep += seconds } }

    func sleep(_ seconds: Double) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { go in
                let isFirst = state.withLockUnchecked { state in
                    state.waits[id] = (state.steady + seconds, go)
                    defer { state.isGoing = true }
                    return !state.isGoing
                }
                if Task.isCancelled { cancel(id) }
                if isFirst { Task.detached { await self.goOn() } }
            }
        } onCancel: { cancel(id) }
    }

    /// For the tests themselves.
    func pass(_ seconds: Double) async { try? await sleep(seconds) }

    /// Whether this happens within so many seconds. A test may wait long, because the seconds are short.
    @MainActor func until(within seconds: Double, _ done: () async -> Bool) async -> Bool {
        let end = steady + seconds
        while await !done() {
            if steady >= end { return false }
            await pass(step)
        }
        return true
    }

    private func cancel(_ id: UUID) {
        state.withLockUnchecked { $0.waits.removeValue(forKey: id)?.go }?.resume(throwing: CancellationError())
    }

    /// Stands still while nobody waits.
    private func goOn() async {
        while true {
            try? await Task.sleep(for: .milliseconds(1))
            await Self.everybodyHadATurn()
            let over: [CheckedContinuation<Void, any Error>]? = state.withLockUnchecked { state in
                guard let next = state.waits.values.map(\.until).min() else { state.isGoing = false; return nil }
                state.steady = max(state.steady, min(state.steady + step, next))
                let over = state.waits.filter { $0.value.until <= state.steady }
                over.keys.forEach { state.waits[$0] = nil }
                return over.values.map(\.go)
            }
            guard let over else { return }
            over.forEach { $0.resume() }
        }
    }

    private static func everybodyHadATurn() async {
        await withCheckedContinuation { go in DispatchQueue.global(qos: .utility).async { go.resume() } }
        await withCheckedContinuation { go in _ = Task.detached(priority: .utility) { go.resume() } }
        await MainActor.run {}
    }
}
