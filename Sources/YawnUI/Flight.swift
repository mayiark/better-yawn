import AppKit
import SwiftUI

/// The end of setup: the pillow flies out of the window and up to its place in the menu bar, turning once on the way.
@MainActor enum Flight {
    static let time = 0.78
    private static var panel: NSPanel?

    /// `pillow` is the one on the last page. `start` is its middle and `end` the middle of the icon, both on the screen.
    static func fly(_ pillow: Pillow, from start: CGPoint, to end: CGPoint, then done: @escaping () -> Void) {
        let area = area(pillow.size, start, end)
        let panel = NSPanel(contentRect: area, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        func place(_ p: CGPoint) -> CGPoint { .init(x: p.x - area.minX, y: area.maxY - p.y) }
        panel.contentView = NSHostingView(rootView: Pictures(pillow: pillow, start: place(start), end: place(end)))
        panel.contentView?.setAccessibilityHidden(true)
        panel.orderFrontRegardless()
        self.panel = panel
        Task {
            try? await Task.sleep(for: .seconds(time))
            self.panel?.close()
            self.panel = nil
            done()
        }
    }

    /// Room for the whole way. The pillow first swings down a little, and turns.
    static func area(_ size: Double, _ start: CGPoint, _ end: CGPoint) -> CGRect {
        CGRect(x: min(start.x, end.x), y: min(start.y, end.y), width: abs(end.x - start.x), height: abs(end.y - start.y))
            .insetBy(dx: -size * 0.65, dy: -size * 0.65 - 110)
    }

    /// The pillow at a moment from 0 to 1. `y` counts down from the top. If it was asleep, it wakes up at once.
    static func pillow(_ first: Pillow, at t: Double, from start: CGPoint, to end: CGPoint) -> Pillow {
        let e = eased(clamp(t)), open = clamp(t * 5)
        return Pillow(x: mix(start.x, end.x, e), y: mix(start.y, end.y, e) + 180 * sin(clamp(t) * .pi) * (1 - clamp(t)),
                      size: mix(first.size, 22, e), tilt: mix(first.tilt, 360, e), left: mix(first.left, 1, open), right: mix(first.right, 1, open),
                      squash: first.squash * (1 - e), star: first.star, starTurn: first.starTurn * (1 - e), look: .init(x: first.look.x * (1 - e), y: first.look.y * (1 - e)))
    }

    private struct Pictures: View {
        let pillow: Pillow, start: CGPoint, end: CGPoint
        @State private var began = Date.now
        var body: some View {
            TimelineView(.animation) { time in
                Canvas { context, _ in
                    Flight.pillow(pillow, at: time.date.timeIntervalSince(began) / Flight.time, from: start, to: end).draw(in: context)
                }
            }
        }
    }
}
