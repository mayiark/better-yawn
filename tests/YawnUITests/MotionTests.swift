import AppKit
import SwiftUI
import Testing
import YawnCore
@testable import YawnUI

/// Plays setup in a window that is never put on screen.
@MainActor struct MotionTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["YAWN_FILM"] != nil)) func film() async throws {
        let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["YAWN_FILM"]!)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // The way the user goes: cancel nothing, approve Codex, press Wake Mac.
        let fake = FakeController()
        fake.delay = .milliseconds(300)
        fake.results = [.codex: [.needsYou("Run codex in Terminal and choose “Trust all and continue”.")], .phone: [.needsYou("")]]
        let flow = SetupFlow(controller: fake)
        let host = NSHostingView(rootView: SetupView(flow: flow) {}.environment(\.moving, true).environment(\.colorScheme, .light))
        let window = NSWindow(contentRect: .init(origin: .zero, size: SetupView.size), styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = host
        try await Task.sleep(for: .milliseconds(200))
        let start = ContinuousClock.now
        let steps: [(Int, () -> Void)] = [
            (3, { flow.start() }), (25, { flow.enterPassword() }), (65, { fake.steps[.codex] = .done }), (105, { fake.steps[.phone] = .done }),
        ]
        for i in 0..<170 {
            try await Task.sleep(until: start + .milliseconds(80 * i))
            steps.first { $0.0 == i }?.1()
            let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])?.write(to: folder.appending(path: String(format: "%03d.png", i)))
        }
        flow.close()
    }

    @Test func thePillowFliesToTheIcon() {
        let start = CGPoint(x: 100, y: 500), end = CGPoint(x: 900, y: 12)
        let first = Flight.pillow(at: 0, from: start, to: end), last = Flight.pillow(at: 1, from: start, to: end)
        #expect(abs(first.x - 100) < 0.01 && abs(first.y - 500) < 0.01 && first.size == Stage.lastSize && first.tilt == 0)
        #expect(abs(last.x - 900) < 0.01 && abs(last.y - 12) < 0.01 && last.size == 22 && last.tilt == 360)
    }

    @Test func aWindowStartsStillAndHasTheRightSize() {
        let window = HostWindow(title: "Test") { close in
            SetupView(flow: SetupFlow(controller: FakeController()), onClose: close)
        }
        #expect(!window.sight.visible)
        #expect(window.window.contentLayoutRect.width == SetupView.size.width)
        #expect(window.window.contentView?.frame.size == SetupView.size)
        #expect(window.window.level == .normal)
    }
}
