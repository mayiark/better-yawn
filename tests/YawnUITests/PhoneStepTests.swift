import AppKit
import SwiftUI
import Testing
import YawnCore
@testable import YawnUI

/// The iPhone page of setup: three things to do on the iPhone, one at a time.
@MainActor struct PhoneStepTests {
    private let quick = SetupFlow.Pace(lookAway: .zero, look: .zero, done: .milliseconds(20), search: .milliseconds(10), listen: .milliseconds(60))

    private func start(_ pace: SetupFlow.Pace) async throws -> (SetupFlow, FakeController) {
        let fake = FakeController(steps: [.keepAwake: .done, .claude: .done, .codex: .done])
        fake.delay = .zero
        fake.results[.phone] = [.needsYou("")]
        let flow = SetupFlow(controller: fake, pace: pace)
        flow.start()
        try await wait { flow.page == .phone && fake.steps[.phone] == .needsYou("") }
        return (flow, fake)
    }

    private func wait(_ until: () -> Bool) async throws {
        for _ in 0..<300 where !until() { try await Task.sleep(for: .milliseconds(5)) }
        #expect(until())
    }

    @Test func aPressEndsThePageWhateverItShows() async throws {
        for part in SetupFlow.PhonePart.allCases {
            let (flow, fake) = try await start(quick)
            #expect(flow.phonePart == .add)
            flow.show(part)
            fake.steps[.phone] = .done
            try await wait { flow.page == .finish }
            #expect(flow.stars.contains(.phone) && !flow.hearsNothing)
            flow.close()
        }
    }

    @Test func helpsWhenNothingArrives() async throws {
        let (flow, fake) = try await start(quick)
        var said: [String] = []
        flow.announce = { said.append($0) }
        flow.show(.automate)
        try await Task.sleep(for: .milliseconds(120))
        #expect(!flow.hearsNothing, "it only waits for the press")
        flow.show(.press)
        try await wait { flow.hearsNothing }
        #expect(said == [PhoneWords.nothing])
        let before = fake.ran.count
        flow.scanAgain()
        #expect(flow.phonePart == .add && !flow.hearsNothing)
        try await wait { fake.ran.count == before + 1 }     // pairs again, as the shortcut's own messages say
        flow.show(.press)
        try await wait { flow.hearsNothing }
        flow.skip()
        #expect(flow.page == .finish && !flow.hearsNothing)
    }

    @Test func goingBackStopsTheClock() async throws {
        let (flow, _) = try await start(quick)
        flow.show(.press)
        flow.show(.add)
        try await Task.sleep(for: .milliseconds(120))
        #expect(!flow.hearsNothing && flow.phonePart == .add)
        flow.close()
    }

    /// Set YAWN_PHONE_FILM to a folder to see the page move. No window is shown.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["YAWN_PHONE_FILM"] != nil)) func film() async throws {
        let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["YAWN_PHONE_FILM"]!)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var pace = SetupFlow.Pace()
        pace.listen = .seconds(1.6)
        let (flow, fake) = try await start(pace)
        let host = NSHostingView(rootView: SetupView(flow: flow) {}.environment(\.moving, true).environment(\.colorScheme, .light))
        let window = NSWindow(contentRect: .init(origin: .zero, size: SetupView.size), styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = host
        try await Task.sleep(for: .seconds(1.5))
        let begin = ContinuousClock.now
        for i in 0..<70 {
            try await Task.sleep(until: begin + .milliseconds(80 * i))
            switch i {
            case 2: flow.show(.automate)
            case 12: flow.show(.press)
            case 45: fake.steps[.phone] = .done
            default: break
            }
            let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])?.write(to: folder.appending(path: String(format: "%03d.png", i)))
        }
        flow.close()
    }

    static func view(_ part: SetupFlow.PhonePart, works: Bool = false, hearsNothing: Bool = false, taken: Bool = false,
                     failed: String? = nil, scale: Double = 1) -> some View {
        let state: StepState = works ? .done : failed.map { .failed($0) } ?? .needsYou("")
        let fake = FakeController(steps: [.keepAwake: .done, .claude: .done, .codex: .done, .phone: state], phoneLink: FakeController.link)
        fake.phoneIsTaken = taken
        let flow = SetupFlow(controller: fake, page: .phone)
        flow.showForPicture(movesOn: works, stars: works ? [.password, .agents, .phone] : [.password, .agents], part: part, hearsNothing: hearsNothing)
        return SetupView(flow: flow, settled: true) {}.environment(\.textScale, scale)
    }

    /// Set YAWN_PHONE_SHOTS to a folder to save every state as a picture. No window is shown.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["YAWN_PHONE_SHOTS"] != nil)) func savePictures() throws {
        let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["YAWN_PHONE_SHOTS"]!)
        for (end, scheme, scale) in [("light", ColorScheme.light, 1.0), ("dark", .dark, 1), ("large", .light, 1.3)] {
            for (name, view) in [
                ("1 add", Self.view(.add, scale: scale)), ("2 automation", Self.view(.automate, scale: scale)),
                ("3 press", Self.view(.press, scale: scale)), ("4 nothing arrives", Self.view(.press, hearsNothing: true, scale: scale)),
                ("5 works", Self.view(.press, works: true, scale: scale)), ("6 another Mac", Self.view(.add, taken: true, scale: scale)),
                ("7 failed", Self.view(.add, failed: "Turn on iCloud Drive in System Settings, open the Shortcuts app once, then try again.", scale: scale)),
            ] { try Shots.write(Shots.render(view, scheme), "\(name) \(end)", to: folder) }
        }
    }
}
