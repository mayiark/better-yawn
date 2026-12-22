import AppKit
import SwiftUI

/// The end of setup: the pillow flies out of the window and up to its place in the menu bar, turning once on the way.
@MainActor enum Flight {
    static let time = 0.78
    /// The middle of the pillow on the last screen, from the window's top left corner.
    static let start = Stage.lastPlace
    private static var panel: NSPanel?

    /// `start` is the middle of the pillow and `end` the middle of the icon, both on the screen.
    static func fly(from start: CGPoint, to end: CGPoint, then done: @escaping () -> Void) {
        let area = CGRect(x: min(start.x, end.x), y: min(start.y, end.y), width: abs(end.x - start.x), height: abs(end.y - start.y))
            .insetBy(dx: -140, dy: -140)
        let panel = NSPanel(contentRect: area, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        func place(_ p: CGPoint) -> CGPoint { .init(x: p.x - area.minX, y: area.maxY - p.y) }
        panel.contentView = NSHostingView(rootView: Pictures(start: place(start), end: place(end)))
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

    /// The pillow at a moment from 0 to 1. `y` counts down from the top.
    static func pillow(at t: Double, from start: CGPoint, to end: CGPoint) -> Pillow {
        let e = eased(clamp(t))
        return Pillow(x: mix(start.x, end.x, e), y: mix(start.y, end.y, e) + 180 * sin(clamp(t) * .pi) * (1 - clamp(t)),
                      size: mix(Stage.lastSize, 22, e), tilt: 360 * e, left: 1, right: 1, star: Brand.pink)
    }

    private struct Pictures: View {
        let start: CGPoint, end: CGPoint
        @State private var began = Date.now
        var body: some View {
            TimelineView(.animation) { time in
                Canvas { context, _ in
                    Flight.pillow(at: time.date.timeIntervalSince(began) / Flight.time, from: start, to: end).draw(in: context)
                }
            }
        }
    }
}
