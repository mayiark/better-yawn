import SwiftUI

/// As tall as what's inside, or as the screen has room for. A `ViewThatFits` in here chooses by that too. The size is in whole
/// points like a window's, or a thin line of the window behind it would show at the edge.
struct Room: Layout {
    let tallest: Double

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let size = subviews[0].sizeThatFits(.init(width: proposal.width, height: tallest))
        return .init(width: size.width.rounded(.up), height: size.height.rounded(.up))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews[0].place(at: bounds.origin, proposal: .init(width: bounds.width, height: tallest))
    }
}

/// macOS's own scroll bar, but it doesn't fade away. It goes into the ScrollView that this is in.
struct SteadyBar: NSViewRepresentable {
    static let width = 17.0

    func makeNSView(context: Context) -> NSView { Finder() }
    func updateNSView(_ view: NSView, context: Context) { (view as? Finder)?.put() }

    private final class Finder: NSView {
        override func viewDidMoveToWindow() { put() }
        override func layout() { super.layout(); put() }

        func put() {
            guard let scroll = enclosingScrollView else { return }
            if !(scroll.verticalScroller is Bar) {
                scroll.verticalScroller = Bar()
                (scroll.hasVerticalScroller, scroll.autohidesScrollers, scroll.scrollerStyle) = (true, true, .legacy)
                // SwiftUI makes the page narrower for it, but only after a change of size. Until then the page could be moved sideways.
                let size = scroll.frame.size
                for width in [size.width - 1, size.width] { scroll.setFrameSize(.init(width: width, height: size.height)) }
            }
            scroll.reflectScrolledClipView(scroll.contentView)
        }
    }

    final class Bar: NSScroller {
        /// So macOS keeps it on the screen, whatever System Settings says about scroll bars.
        override class var isCompatibleWithOverlayScrollers: Bool { false }
        /// Only the part to drag, on the page's own color.
        override func drawKnobSlot(in slotRect: NSRect, highlight flag: Bool) {}
    }
}
