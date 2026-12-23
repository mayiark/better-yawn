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

    /// iPhones before iOS 27 have no Automation switch. Their owners must not get stuck here.
    @Test(arguments: [1, 1.3]) func withoutTheSwitchThePageGoesOn(scale: Double) async throws {
        let (flow, _) = try await start(quick)
        flow.show(.automate)
        let page = Accessible.elements(SetupView(flow: flow, settled: true) {}.environment(\.textScale, scale))
        let row = try #require(page.first { $0.label.hasPrefix("2.") }), next = try #require(page.first { $0.label == "Next" })
        #expect(row.label.hasSuffix("No switch? It needs iOS 27. Wake Mac works without it."))
        let press = try #require(page.first { $0.label.hasPrefix("3.") })
        #expect(row.frame.maxY <= press.frame.minY && press.frame.maxY <= next.frame.minY && next.frame.maxY < SetupView.size.height - 40)
        flow.close()
        let again = Accessible.elements(Self.view(.automate, again: true, scale: scale)), key = try #require(again.first { $0.label == "Make a new key" })
        let nextAgain = try #require(again.first { $0.label == "Next" })
        #expect(nextAgain.frame.maxY + 2 <= key.frame.minY && key.frame.maxY < SetupView.size.height - 10)
    }

    /// Yawn isn't connected itself, so the iPhone's Apple Account isn't to blame. Whatever only counts during sleep doesn't explain it.
    @Test(arguments: [PhoneTrouble.noServer, .network, .vpnOrCable, .helper, .macOS, .noKey, nil]) func doesNotBlameTheIPhoneForYawnsConnection(trouble: PhoneTrouble?) async throws {
        let (flow, fake) = try await start(quick), said = trouble == .noServer ? PhoneTrouble.noServer.text : PhoneWords.nothing
        fake.phoneTrouble = trouble
        var heard: [String] = []
        flow.announce = { heard.append($0) }
        func shows(_ words: String) -> Bool { Accessible.elements(SetupView(flow: flow, settled: true) {}).contains { $0.label.contains(words) } }
        flow.show(.press)
        try await wait { flow.hearsNothing }
        #expect(heard.last == said)
        #expect(shows(said))
        fake.phoneTrouble = nil
        #expect(shows(PhoneWords.nothing) && !shows(PhoneTrouble.noServer.text))
        flow.close()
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
        let parts = [SetupFlow.PhonePart.automate, .press].map { part in
            ([PhoneWords.long(part)] + PhoneWords.details(part)).joined(separator: " ")
        }
        #expect(said == parts + [PhoneWords.nothing], "VoiceOver hears every step")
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

    /// Opened from Settings.
    private func startAgain(paired: Bool = true) async throws -> (SetupFlow, FakeController, ended: () -> Int) {
        let fake = FakeController(steps: [.keepAwake: .done, .claude: .waiting, .codex: .done, .phone: .done])
        fake.phoneIsPaired = paired
        fake.delay = .zero
        fake.results[.phone] = [.needsYou("")]
        let flow = SetupFlow(controller: fake, pace: quick, phoneAgain: true)
        var ended = 0
        flow.end = { [weak flow] in ended += 1; flow?.close() }
        flow.start()
        try await wait { flow.page == .phone && fake.steps[.phone] == .needsYou("") }
        return (flow, fake, { ended })
    }

    @Test func openedAgainItIsTheOnlyPage() async throws {
        let (flow, fake, ended) = try await startAgain()
        #expect(flow.phonePart == .add && flow.pages.isEmpty && !flow.movesOn)
        fake.steps[.phone] = .done
        try await wait { ended() == 1 }
        #expect(fake.ran == [.phone] && fake.newKeys == [false] && fake.phoneStepsClosed == 1 && !fake.finished)
    }

    @Test(arguments: [true, false]) func openedAgainItAsksForAMissingPasswordFirst(enters: Bool) async throws {
        let fake = FakeController(steps: [.phone: .done])
        fake.phoneIsPaired = true
        fake.delay = .zero
        fake.results = [.keepAwake: [enters ? .done : .needsYou("")], .phone: [.needsYou("")]]
        let flow = SetupFlow(controller: fake, pace: quick, phoneAgain: true)
        var ended = 0
        flow.end = { [weak flow] in ended += 1; flow?.close() }
        flow.start()
        #expect(flow.page == .password && fake.ran.isEmpty)
        flow.enterPassword()
        if enters {
            try await wait { flow.page == .phone && fake.steps[.phone] == .needsYou("") }
            #expect(ended == 0 && fake.ran == [.keepAwake, .phone] && flow.mayMakeNewKey)
            flow.skip()
        }
        try await wait { ended == 1 }
        #expect(!fake.finished && (enters || fake.ran == [.keepAwake]))
    }

    @Test func aNewKeyIsMadeOnlyWhenAsked() async throws {
        let (flow, fake, ended) = try await startAgain()
        var said: [String] = []
        flow.announce = { said.append($0) }
        flow.scanAgain()
        try await wait { fake.ran.count == 2 }
        #expect(fake.newKeys == [false, false] && flow.newKey == .none)
        flow.makeNewKey()
        flow.askAboutNewKey()
        flow.askAboutNewKey(false)
        #expect(fake.newKeys == [false, false] && !flow.asksAboutNewKey, "Yawn asks first")
        flow.askAboutNewKey()
        flow.makeNewKey()
        #expect(flow.newKey == .wanted && flow.asksAboutNewKey)
        flow.makeNewKey()       // a second click
        try await wait { flow.newKey == .made }
        #expect(fake.newKeys == [false, false, true] && flow.phonePart == .press)
        #expect(said.count == 2 && said[1].hasPrefix(PhoneWords.newKeyMade + " " + PhoneWords.long(.press)), "in one go, so neither cuts off the other")
        flow.scanAgain()
        #expect(fake.newKeys.last == false && flow.newKey == .made)
        flow.skip()
        #expect(ended() == 1 && fake.phoneStepsClosed == 1)
    }

    @Test func aFailedNewKeyIsTriedAgain() async throws {
        let (flow, fake, _) = try await startAgain()
        fake.results[.phone] = [.failed("No."), .needsYou("")]
        flow.askAboutNewKey()
        flow.makeNewKey()
        try await wait { flow.problem == "No." }
        #expect(flow.newKey == .wanted)
        flow.retry()
        try await wait { flow.newKey == .made }
        #expect(fake.newKeys == [false, true, true])
        flow.close()
    }

    @Test func withoutAKeyThereIsNoneToReplace() async throws {
        let (flow, fake, _) = try await startAgain(paired: false)
        flow.askAboutNewKey()
        flow.makeNewKey()
        #expect(fake.newKeys == [false] && flow.newKey == .none)
        flow.close()
        let (setup, other) = try await start(quick)
        setup.askAboutNewKey()
        setup.makeNewKey()
        #expect(other.newKeys.isEmpty)
        setup.close()
        #expect(other.phoneStepsClosed == 0)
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
                     failed: String? = nil, trouble: PhoneTrouble? = nil, again: Bool = false, newKey: SetupFlow.NewKey = .none, scale: Double = 1) -> some View {
        let state: StepState = works ? .done : failed.map { .failed($0) } ?? .needsYou("")
        let fake = FakeController(steps: [.keepAwake: .done, .claude: .done, .codex: .done, .phone: state], phoneLink: FakeController.link)
        fake.phoneIsTaken = taken
        fake.phoneIsPaired = again
        fake.phoneTrouble = trouble
        let flow = SetupFlow(controller: fake, page: .phone, phoneAgain: again)
        flow.showForPicture(movesOn: works, stars: works ? [.password, .agents, .phone] : [.password, .agents], part: part, hearsNothing: hearsNothing, newKey: newKey)
        return SetupView(flow: flow, settled: true) {}.environment(\.textScale, scale)
    }

    /// Set YAWN_PHONE_SHOTS to a folder to save every state as a picture. No window is shown.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["YAWN_PHONE_SHOTS"] != nil)) func savePictures() throws {
        let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["YAWN_PHONE_SHOTS"]!)
        for (end, scheme, scale) in [("light", ColorScheme.light, 1.0), ("dark", .dark, 1), ("large", .light, 1.3)] {
            for (name, view) in [
                ("1 add", Self.view(.add, scale: scale)), ("2 automation", Self.view(.automate, scale: scale)),
                ("3 press", Self.view(.press, scale: scale)), ("4 nothing arrives", Self.view(.press, hearsNothing: true, scale: scale)),
                ("4b no server", Self.view(.press, hearsNothing: true, trouble: .noServer, scale: scale)),
                ("5 works", Self.view(.press, works: true, scale: scale)), ("6 another Mac", Self.view(.add, taken: true, scale: scale)),
                ("7 failed", Self.view(.add, failed: "Turn on iCloud Drive in System Settings, open the Shortcuts app once, then try again.", scale: scale)),
                ("8 again", Self.view(.add, again: true, scale: scale)), ("9 again, automation", Self.view(.automate, again: true, scale: scale)),
                ("10 again, nothing arrives", Self.view(.press, hearsNothing: true, again: true, scale: scale)),
                ("10b new key", Self.view(.add, again: true, newKey: .asking, scale: scale)),
                ("11 new key", Self.view(.press, again: true, newKey: .made, scale: scale)),
                ("12 new key, nothing arrives", Self.view(.press, hearsNothing: true, again: true, newKey: .made, scale: scale)),
            ] { try Shots.write(Shots.render(view, scheme), "\(name) \(end)", to: folder) }
        }
    }
}
