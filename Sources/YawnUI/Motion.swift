import AppKit
import SwiftUI

enum Motion {
    /// How long Yawn needs to shut its eyes and turn away. Only ask for the password after this: nobody should see it peek.
    static let lookAway = Duration.milliseconds(320)
}

/// A value that moves like something with weight. It can get a new target at any time and never jumps.
/// SwiftUI's words for the same: response = 2π / √stiffness, damping fraction = damping / (2 √stiffness).
struct Spring {
    var x: Double
    var speed = 0.0
    var target: Double
    var stiffness = 150.0
    var damping = 17.0

    init(_ x: Double, _ stiffness: Double = 150, _ damping: Double = 17) {
        self.x = x; target = x; self.stiffness = stiffness; self.damping = damping
    }

    mutating func step(_ time: Double) {
        speed += (stiffness * (target - x) - damping * speed) * time
        x += speed * time
    }

    mutating func settle() { x = target; speed = 0 }

    /// Too close to its target to see a difference.
    func isDone(within distance: Double) -> Bool { abs(x - target) < distance && abs(speed) < distance * 10 }
}

/// Steps short enough to stay smooth, however long a frame took.
func inSteps(_ time: Double, _ step: (Double) -> Void) {
    var left = time
    while left > 1e-6 {
        let part = min(left, 1 / 120)
        left -= part
        step(part)
    }
}

/// The eyes shut for a moment every few seconds, but only while the pillow is awake.
struct Blink {
    let every: Double
    /// The first 0.2 seconds of each round shut and open the eyes.
    private var time: Double
    /// Whether this round has a blink. It has none if the pillow was asleep when the round began,
    /// so no blink starts halfway.
    private var isOn = false

    init(every: Double, from time: Double = 0) { self.every = every; self.time = time }

    /// From 0 to 1.
    var open: Double { isOn && time < 0.2 ? abs(time - 0.1) / 0.1 : 1 }

    /// Falling asleep ends a blink. Returns how open it had left the eyes, so they shut from there and don't open once more.
    mutating func step(_ seconds: Double, isAwake: Bool) -> Double {
        let left = isAwake ? 1 : open
        if !isAwake || time >= 0.2 { isOn = isAwake }
        time = (time + seconds).truncatingRemainder(dividingBy: every)
        return left
    }
}

/// Things to do a moment later, on a clock that only runs while something is on screen.
struct Later {
    private(set) var now = 0.0
    private var jobs: [(at: Double, job: () -> Void)] = []

    mutating func after(_ seconds: Double, _ job: @escaping () -> Void) { jobs.append((now + seconds, job)) }
    mutating func cancel() { jobs = [] }
    var isEmpty: Bool { jobs.isEmpty }

    /// Returns what is due. The caller runs it, because a job may plan the next one.
    mutating func pass(_ time: Double) -> [() -> Void] {
        now += time
        let due = jobs.filter { $0.at <= now }
        jobs.removeAll { $0.at <= now }
        return due.map(\.job)
    }
}

func mix(_ a: Double, _ b: Double, _ t: Double) -> Double { a + (b - a) * t }
func clamp(_ x: Double, _ low: Double = 0, _ high: Double = 1) -> Double { min(high, max(low, x)) }
/// From 0 to 1, slow at both ends.
func eased(_ t: Double) -> Double { t * t * (3 - 2 * t) }

/// Where the mouse is, also outside the window. Only the frame loop asks, so nothing is read while nothing moves.
@MainActor final class Pointer {
    fileprivate weak var view: NSView?

    /// From the top left corner of the view that has `.tracked(by:)`.
    var place: CGPoint? {
        guard let view, let window = view.window, window.isVisible else { return nil }
        return view.convert(window.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil)
    }
}

extension View {
    func tracked(by pointer: Pointer) -> some View { background(PointerView(pointer: pointer).accessibilityHidden(true)) }
}

private struct PointerView: NSViewRepresentable {
    let pointer: Pointer

    final class Flipped: NSView {
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> Flipped {
        let view = Flipped()
        pointer.view = view
        return view
    }
    func updateNSView(_ view: Flipped, context: Context) { pointer.view = view }
}
