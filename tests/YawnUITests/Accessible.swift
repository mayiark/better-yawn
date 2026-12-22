import AppKit
import SwiftUI

/// What VoiceOver gets from a view, read in memory. The window is never shown.
@MainActor enum Accessible {
    struct Element { var label: String, isSelected: Bool, frame: CGRect }

    private final class Key: NSWindow { override var isKeyWindow: Bool { true } }

    /// What VoiceOver does to an app when it starts. Only for the tests' own process.
    private static func turnOn() {
        let set = NSSelectorFromString("accessibilitySetValue:forAttribute:")
        if NSApplication.shared.responds(to: set) { _ = NSApp.perform(set, with: true as NSNumber, with: "AXEnhancedUserInterface" as NSString) }
    }

    static func elements(_ view: some View) -> [Element] {
        let host = NSHostingView(rootView: view.environment(\.accessibilityEnabled, true))
        turnOn()
        let window = Key(contentRect: .init(origin: .zero, size: host.fittingSize), styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: .now + 0.1)
        var found: [Element] = []
        // SwiftUI's own elements answer these questions without saying that they conform to NSAccessibility.
        func look(_ any: Any) {
            guard let part = any as? NSObject else { return }
            if flag(part, "isAccessibilityElement") {
                // From the top left, like in SwiftUI.
                var frame = frame(part)
                frame.origin = .init(x: frame.minX - window.frame.minX, y: window.frame.maxY - frame.maxY)
                found.append(.init(label: name(part), isSelected: flag(part, "isAccessibilitySelected"), frame: frame))
            }
            (object(part, "accessibilityChildren") as? [Any])?.forEach(look)
        }
        look(host)
        return found
    }

    /// Plain text is its own value.
    private static func name(_ part: NSObject) -> String {
        let label = object(part, "accessibilityLabel") as? String ?? ""
        return label.isEmpty ? object(part, "accessibilityValue") as? String ?? "" : label
    }

    private static func object(_ part: NSObject, _ question: String) -> Any? {
        let question = NSSelectorFromString(question)
        return part.responds(to: question) ? part.perform(question)?.takeUnretainedValue() : nil
    }

    private static func flag(_ part: NSObject, _ question: String) -> Bool {
        let question = NSSelectorFromString(question)
        guard part.responds(to: question) else { return false }
        return unsafeBitCast(part.method(for: question), to: (@convention(c) (NSObject, Selector) -> Bool).self)(part, question)
    }

    private static func frame(_ part: NSObject) -> CGRect {
        let question = NSSelectorFromString("accessibilityFrame")
        guard part.responds(to: question) else { return .zero }
        return unsafeBitCast(part.method(for: question), to: (@convention(c) (NSObject, Selector) -> CGRect).self)(part, question)
    }
}
