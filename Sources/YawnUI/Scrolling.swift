import SwiftUI

extension VerticalAlignment {
    private enum Cut: AlignmentID { static func defaultValue(in size: ViewDimensions) -> CGFloat { size.height } }
    /// Where the window can end if not everything fits.
    static let cut = VerticalAlignment(Cut.self)
}

/// A VStack that also knows where the window can end. `tallest` counts from its own top.
struct Rows: Layout {
    let spacing: Double, u: Double, tallest: Double
    private var stack: AnyLayout { .init(VStackLayout(alignment: .leading, spacing: spacing)) }

    func makeCache(subviews: Subviews) -> AnyLayout.Cache { stack.makeCache(subviews: subviews) }
    func updateCache(_ cache: inout AnyLayout.Cache, subviews: Subviews) { stack.updateCache(&cache, subviews: subviews) }
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout AnyLayout.Cache) -> CGSize {
        stack.sizeThatFits(proposal: proposal, subviews: subviews, cache: &cache)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout AnyLayout.Cache) {
        stack.placeSubviews(in: bounds, proposal: proposal, subviews: subviews, cache: &cache)
    }

    func explicitAlignment(of guide: VerticalAlignment, in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout AnyLayout.Cache) -> CGFloat? {
        guard guide == .cut else { return stack.explicitAlignment(of: guide, in: bounds, proposal: proposal, subviews: subviews, cache: &cache) }
        var y = 0.0, letters: [ClosedRange<Double>] = [], end = 0.0
        for row in subviews {
            let size = row.dimensions(in: .init(width: proposal.width, height: nil))
            for line in [size[explicit: .firstTextBaseline], size[explicit: .lastTextBaseline]].compactMap({ $0 }) { letters.append(y + line - 9 * u...y + line - 4 * u) }
            end = y + size.height
            y = end + spacing
        }
        return bounds.minY + Self.cut(tallest, letters, end).rounded(.down)
    }

    /// A page that ends neatly between two rows looks as if that were all. So it ends in the middle of some words.
    static func cut(_ tallest: Double, _ letters: [ClosedRange<Double>], _ end: Double) -> Double {
        if tallest >= end || letters.contains(where: { $0.contains(tallest) }) { return tallest }
        return letters.map(\.upperBound).filter { $0 < tallest }.max() ?? tallest
    }
}

/// As tall as what's inside, or as the screen has room for.
struct Room: Layout {
    let tallest: Double

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let all = subviews[0].dimensions(in: .init(width: proposal.width, height: nil))
        return .init(width: all.width, height: all.height <= tallest ? all.height : all[.cut])
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews[0].place(at: bounds.origin, proposal: .init(bounds.size))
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
