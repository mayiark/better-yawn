import Foundation
import os
import Testing
@testable import YawnLink

/// Time that only passes when a test says so. However slow or busy the Mac is, no limit runs out too early or too late.
final class TestClock: Sendable {
    private struct State { var awake = 1000.0, asleep = 0.0, looks = 0 }
    private let state = OSAllocatedUnfairLock(initialState: State())

    /// Unix time only leaves the real one during a pretended sleep, because the messages' times are real ones.
    var clock: Clock {
        var clock = Clock()
        clock.hearsNetwork = false
        clock.now = { [state, real = clock.now] in state.withLock { $0.asleep } + real() }
        clock.awake = { [state] in state.withLock { $0.awake } }
        clock.asleep = { [state] in
            // The connection's thread asks after every wait.
            state.withLock { if Thread.current.name == "Yawn iPhone link" { $0.looks += 1 }; return $0.asleep }
        }
        return clock
    }

    /// Waits until the connection has noticed everything that is there now, and waits again. It may ask for the time a few
    /// more times on the way, so one look isn't enough.
    func settle(looks: Int = 6, grace: Bool = false, _ poke: () -> Void) async throws {
        for _ in 0..<looks {
            let before = state.withLock { $0.looks }
            poke()
            try await until("the connection looks at the time") { state.withLock { $0.looks } > before }
        }
        // What it does next may need others. If this is too short, a test may miss a mistake, but it can't fail without one.
        if grace { try await Task.sleep(for: .milliseconds(20)) }
    }

    func pass(_ seconds: Double, _ poke: () -> Void) async throws {
        try await settle(poke)      // or it could start to wait only now
        state.withLock { $0.awake += seconds }
        try await settle(grace: true, poke)
    }

    /// The Mac sleeps until something arrives.
    func sleep(_ seconds: Double, until arrival: () -> Void, _ poke: () -> Void) async throws {
        try await settle(poke)
        state.withLock { $0.asleep += seconds }
        arrival()
        try await settle(poke)
    }

    func sleep(_ seconds: Double, looks: Int = 6, grace: Bool = true, _ poke: () -> Void) async throws {
        try await settle(looks: looks, poke)
        state.withLock { $0.asleep += seconds }
        try await settle(looks: looks, grace: grace, poke)
    }
}

/// Waits for something that has to happen. The limit is only there for when it never does.
func until(_ what: @autoclosure () -> Comment, at location: SourceLocation = #_sourceLocation, isolation: isolated (any Actor)? = #isolation,
           _ done: () async throws -> Bool) async throws {
    let began = ContinuousClock.now
    while try await !done() {
        try #require(ContinuousClock.now - began < .seconds(60), what(), sourceLocation: location)
        try await Task.sleep(for: .microseconds(100))
    }
}

/// Holds up whoever waits here until the test opens it.
final class Gate: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: (isOpen: false, isReached: false))
    private var isOpen: Bool { state.withLock { $0.isReached = true; return $0.isOpen } }
    /// Whether someone waits here, or did.
    var isReached: Bool { state.withLock { $0.isReached } }
    func open() { state.withLock { $0.isOpen = true } }
    func wait() async { while !isOpen { try? await Task.sleep(for: .milliseconds(1)) } }
    func block() { while !isOpen { usleep(1000) } }
}
