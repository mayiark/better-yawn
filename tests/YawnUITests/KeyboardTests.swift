import AppKit
import SwiftUI
import Testing
import YawnCore
@testable import YawnUI

/// For people who go from button to button with Tab.
@MainActor @Suite(.serialized) struct KeyboardTests {
    private final class Key: NSWindow {
        override var isKeyWindow: Bool { true }
        override var canBecomeKey: Bool { true }
    }

    private static func wait(_ seconds: Double) { RunLoop.main.run(until: .now + seconds) }

    /// System Settings > Keyboard > Keyboard navigation, only pretended, and only in the tests' own process.
    private static func withKeyboardNavigation(_ work: () throws -> Void) rethrows {
        let method = class_getInstanceMethod(NSApplication.self, #selector(getter: NSApplication.isFullKeyboardAccessEnabled))!
        let yes: @convention(block) (NSObject) -> Bool = { _ in true }
        let usual = method_setImplementation(method, imp_implementationWithBlock(yes))
        defer { method_setImplementation(method, usual) }
        try work()
    }

    private static func stops(_ view: NSView) -> [NSView] { ("\(type(of: view))".contains("KeyViewProxy") ? [view] : []) + view.subviews.flatMap(stops) }

    private static func picture(_ host: NSView) throws -> CFData {
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        return try #require(rep.cgImage?.dataProvider?.data)
    }

    /// macOS 15 gives the keyboard to no button in a window that is never on the screen. On the screen it does, and the line shows.
    @Test(.enabled(if: ProcessInfo.processInfo.isOperatingSystemAtLeast(.init(majorVersion: 26, minorVersion: 0, patchVersion: 0))),
          arguments: ["welcome", "password", "none", "phonecode", "readyskipped", "Settings: removing", "Settings: everything"]) func everyButtonShowsThatItHasTheKeyboard(name: String) throws {
        _ = NSApplication.shared
        try Self.withKeyboardNavigation {
            let view = try #require(Shots.moments().first { $0.picture == name }?.view ?? Shots.smallShots.first { $0.name == name }?.view)
            let host = NSHostingView(rootView: view.environment(\.controlActiveState, .key))
            let window = Key(contentRect: .init(origin: .zero, size: host.fittingSize), styleMask: [.borderless], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
            window.recalculateKeyViewLoop()
            Self.wait(0.2)
            window.makeFirstResponder(host)
            Self.wait(0.2)
            let without = try Self.picture(host), stops = Self.stops(host)
            #expect(!stops.isEmpty)
            for stop in stops {
                window.makeFirstResponder(stop)
                Self.wait(0.3)
                #expect(try Self.picture(host) != without, "the button at \(stop.frame)")
            }
        }
    }
}
