import SwiftUI
import Testing
import YawnCore
@testable import YawnUI

@MainActor struct SettingsTests {
    /// Another Mac took over the iPhone that was set up here.
    @Test(arguments: [true, false]) func saysWhenTheIPhoneWakesAnotherMac(wasOurs: Bool) {
        let fake = FakeController()
        fake.phoneIsPaired = wasOurs
        func read() -> [String] { Accessible.elements(SettingsView(controller: fake)).map(\.label) }
        let wakes = "Let my iPhone wake this Mac", again = "Set up iPhone again", first = "Set up iPhone"
        #expect(read().contains(wakes) == wasOurs && read().contains(wasOurs ? again : first) && !read().contains(SettingsView.taken))
        fake.phoneIsTaken = true
        #expect(read().contains(SettingsView.taken) == wasOurs, "without that it may also be an earlier Yawn on this Mac")
        #expect(!read().contains(wakes) && read().contains(first) && !read().contains(again))
        fake.settings.enabled = false
        #expect(!SettingsView(controller: fake).limitsCount)
    }

    @Test func theIPhoneSwitchShowsOnlyOncePaired() throws {
        let fake = FakeController()
        let without = try Shots.render(SettingsView(controller: fake), .light).height
        fake.phoneIsPaired = true
        #expect(try Shots.render(SettingsView(controller: fake), .light).height > without)
    }

    @Test func theIPhoneRowIsHiddenWithoutAnIPhonePart() throws {
        let fake = FakeController(steps: [.phone: .notNeeded])
        let without = try Shots.render(SettingsView(controller: fake), .light).height
        for state in [StepState.waiting, .needsYou(""), .done] {
            fake.steps[.phone] = state
            #expect(try Shots.render(SettingsView(controller: fake), .light).height > without)
        }
    }

    @Test func theUpdateSwitchIsHiddenIfYawnCannotUpdateItself() throws {
        let fake = FakeController()
        let without = try Shots.render(SettingsView(controller: fake), .light).height
        for state in [true, false] {
            fake.updatesItself = state
            #expect(try Shots.render(SettingsView(controller: fake), .light).height > without)
        }
        fake.updatesItself = nil
        fake.accountCannotUpdate = true
        #expect(try Shots.render(SettingsView(controller: fake), .light).height > without, "says why instead")
    }

    @Test func theTelemetrySwitchIsHiddenIfNothingIsEverSent() throws {
        let fake = FakeController()
        #expect(!Accessible.elements(SettingsView(controller: fake)).contains { $0.label == SettingsView.counting })
        for state in [true, false] {
            fake.countsThisMac = state
            #expect(Accessible.elements(SettingsView(controller: fake)).contains { $0.label == SettingsView.counting })
        }
    }

    @Test func aSmallScreenScrollsInsteadOfCuttingOff() throws {
        let view = SettingsView(controller: FakeController(), tallest: 500).environment(\.textScale, 1.3)
        #expect((440...500).contains(NSHostingView(rootView: view).fittingSize.height))
    }

    static func full(_ trouble: Bool) -> FakeController {
        let fake = FakeController(steps: [.phone: .done])
        (fake.phoneIsPaired, fake.updatesItself, fake.countsThisMac, fake.ownServer) = (true, true, true, "")
        fake.phoneTrouble = trouble ? .vpnOrCable : nil
        return fake
    }

    /// The room on a MacBook's screen between the menu bar and the Dock: 1024 x 640, 1280 x 800 and 1440 x 900. The last value says if it scrolls.
    @Test(arguments: [(530.0, true, 1.0, true), (530, false, 1.3, true), (686, true, 1, true), (686, false, 1, true), (786, true, 1, true), (786, false, 1, false), (786, true, 1.3, true)])
    func showsThatThereIsMore(room: Double, trouble: Bool, scale: Double, scrolls: Bool) throws {
        let host = NSHostingView(rootView: SettingsView(controller: Self.full(trouble), tallest: room).environment(\.textScale, scale))
        let window = NSWindow(contentRect: .init(origin: .zero, size: host.fittingSize), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        Shots.settle()
        func find(_ view: NSView) -> NSScrollView? { (view as? NSScrollView) ?? view.subviews.lazy.compactMap(find).first }
        guard let scroll = find(host) else { #expect(!scrolls && host.frame.height <= room); return }
        #expect(scrolls && host.frame.height <= room && host.frame.height > room - 60)
        let bar = try #require(scroll.verticalScroller), page = try #require(scroll.documentView)
        for _ in 0..<40 where page.frame.width != scroll.contentView.frame.width { RunLoop.main.run(until: .now + 0.05) }     // macOS 15 may need a moment
        #expect(!bar.isHidden && bar.knobProportion > 0.3 && bar.knobProportion < 1 && bar.frame.height > 300)
        #expect(!type(of: bar).isCompatibleWithOverlayScrollers, "one that is would fade away")
        #expect(page.frame.width == scroll.contentView.frame.width && page.frame.height > scroll.contentView.frame.height, "only up and down: \(page.frame.size) in \(scroll.contentView.frame.size)")
    }

    @Test func neverEndsBetweenTwoRows() {
        let words = [100.0...105, 140...145, 180...185]
        for (tallest, end) in [(200.0, 200.0), (190, 185), (143, 143), (130, 105), (146, 145), (90, 90)] { #expect(Rows.cut(tallest, words, 198) == end, "\(tallest)") }
    }

    @Test func anUnusualValueCanStillBeChosen() {
        #expect(SettingsView.offered([10, 15, 20], 12) == [10, 12, 15, 20])
        #expect(SettingsView.offered([10, 15, 20], 15) == [10, 15, 20])
    }

    @Test func offersTheMinutesFromBeforeTheUserChanges() {
        for wait in Wait.allCases {
            #expect(wait.choices.contains(YawnSettings()[keyPath: wait.setting]) && wait.choices == wait.choices.sorted() && wait.choices.last == 30)
        }
    }

    /// The iPhone's page was open, but no press has arrived.
    @Test func aSkippedIPhoneIsNotSetUp() {
        let fake = FakeController(steps: [.phone: .needsYou("")])
        fake.phoneTrouble = .noServer
        let said = Accessible.elements(SettingsView(controller: fake)).map(\.label)
        #expect(said.contains("Set up iPhone") && !said.contains("Let my iPhone wake this Mac") && !said.contains(PhoneTrouble.noServer.text))
    }

    /// Only for an iPhone that can wake this Mac, and the second only where opening an app can do that.
    @Test func theIPhoneHasItsOwnWaits() throws {
        let fake = FakeController(steps: [.phone: .done]), tap = Wait.tap.title, open = Wait.open.title
        func row(_ name: String) -> Accessible.Element? { Accessible.elements(SettingsView(controller: fake)).first { $0.label == name } }
        #expect(row(tap) == nil && row(open) == nil)
        fake.phoneIsPaired = true
        #expect(row(tap)?.isOn == true && row(open)?.isOn == true)
        #expect(row(tap)?.value == "15 minutes" && row(open)?.value == "5 minutes")
        fake.settings.wakesFromPhone = false
        #expect(row(tap)?.isOn == false && row(open)?.isOn == false)
        fake.sendsAutomation = false
        #expect(row(tap) != nil && row(open) == nil)
        fake.phoneIsTaken = true
        #expect(row(tap) == nil)
    }

    /// Its end would be missing, and with it what the minutes are for.
    @Test(arguments: [1, 1.3]) func aLongRowGoesOnInASecondLine(scale: Double) {
        func height(_ words: String) -> Double { NSHostingView(rootView: RowTitle(words).environment(\.textScale, scale).frame(width: 270 * scale)).fittingSize.height }
        #expect(height(Wait.open.title) > 1.8 * height("iPhone") && height("Keep my Mac awake while agents work") == height("iPhone"))
    }

    /// Set up on the Mac before this one. The menu asks for setup, so there has to be a way to say no.
    @Test func aLostIPhoneCanBeSetUpOrGivenUp() {
        let fake = FakeController(steps: [.keepAwake: .done, .claude: .done, .codex: .done])
        #expect(!fake.needsSetup, "it is optional")
        fake.phoneIsLost = true
        #expect(fake.needsSetup)
        func said() -> [String] { Accessible.elements(SettingsView(controller: fake)).map(\.label) }
        #expect(said().contains("Set up iPhone") && said().contains("Let my iPhone wake this Mac"))
        fake.settings.wakesFromPhone = false
        #expect(!fake.needsSetup && said().contains("Let my iPhone wake this Mac"), "the switch doesn't go away under the pointer")
    }

    /// They hold back the iPhone too, so they stay useful without the agents.
    @Test func theLimitsCountForAnyoneWhoKeepsTheMacAwake() {
        let fake = FakeController()
        func count() -> Bool? { Accessible.elements(SettingsView(controller: fake)).first { $0.label == "Battery drops to" }?.isOn }
        #expect(count() == true)
        fake.settings.enabled = false
        #expect(count() == false)
        fake.phoneIsPaired = true
        #expect(count() == true)
        fake.settings.wakesFromPhone = false
        #expect(count() == false)
    }

    @Test(arguments: [PhoneTrouble.noServer, .network, .vpnOrCable, .helper, .macOS, .noKey]) func saysWhyAnIPhoneCannotWakeTheMac(trouble: PhoneTrouble) throws {
        let fake = FakeController(steps: [.phone: .done])
        fake.phoneIsPaired = true
        let without = NSHostingView(rootView: SettingsView(controller: fake)).fittingSize
        fake.phoneTrouble = trouble
        let view = NSHostingView(rootView: SettingsView(controller: fake))
        #expect(view.fittingSize.width == without.width && (20...70).contains(view.fittingSize.height - without.height), "at most three lines")
        #expect(Accessible.elements(SettingsView(controller: fake)).contains { $0.label == trouble.text })
        #expect(trouble.text.hasPrefix(trouble == .noKey ? "Your iPhone might not wake " : "Your iPhone can’t wake "))
    }

    /// Both do something, and there is nothing else to choose.
    @Test func theHeatIsHotOrVeryHot() {
        let fake = FakeController()
        func row() -> [String] { Accessible.elements(SettingsView(controller: fake)).filter { $0.label == "The Mac gets" }.compactMap(\.value) }
        #expect(row() == ["Very hot"])
        fake.settings.heatLimit = .serious
        #expect(row() == ["Hot"])
        #expect(SettingsView.limits.contains("as soon as it gets this hot"))
        func says() -> Bool { Accessible.elements(SettingsView(controller: fake)).contains { $0.label == SettingsView.oldHelper } }
        #expect(!says())
        fake.helperIsOutdated = true
        #expect(!says(), "that is what the old one does")
        fake.settings.heatLimit = .critical
        #expect(says())
    }

    @Test func thePillowShowsWhatChanged() {
        let stage = SettingsStage(), old = YawnSettings()
        var new = old
        new.batteryFloor = 40
        stage.changed(from: old, to: new)
        #expect(stage.prop == .battery(0.4))
        new = old
        new.heatLimit = .serious
        stage.changed(from: old, to: new)
        #expect(stage.prop == .heat(drops: 2))
        new = old
        new.graceMinutes = 30
        stage.changed(from: old, to: new)
        #expect(stage.prop == .clock(0.5))
        new = old
        new.tapMinutes = 10
        stage.changed(from: old, to: new)
        #expect(stage.prop == .clock(10.0 / 60))
        new.openMinutes = 15
        stage.changed(from: old, to: new)
        #expect(stage.prop == .clock(0.25))
        var without = old
        without.wakesFromPhone = false
        stage.changed(from: old, to: without)
        #expect(stage.prop == nil)
        stage.changed(from: without, to: old)
        #expect(stage.prop == .phone)
        stage.mood = .sad
        #expect(stage.prop == nil)
    }

    @Test(arguments: StageTests.moments) func neverJumpsWhenItFallsAsleepOrWakesUp(moment: Int) {
        for (old, new) in [(SettingsStage.Mood.awake, SettingsStage.Mood.off), (.awake, .sad), (.off, .awake)] {
            let stage = SettingsStage()
            stage.mood = old
            stage.settle()
            for _ in 0..<moment { stage.advance(by: 1 / 60) }
            var pillows = [stage.pillow]
            stage.mood = new
            for _ in 0..<30 { stage.advance(by: 1 / 60); pillows.append(stage.pillow) }
            #expect(StageTests.isSmooth(pillows.map { ($0.left, $0.right) }, asleep: new != .awake), "\(old) \(new)")
            #expect(abs(pillows[1].starTurn - pillows[0].starTurn) < 0.2, "it breathes on from where it was")
            #expect(zip(pillows, pillows.dropFirst()).allSatisfy { abs($1.squash - $0.squash) < 0.04 }, "\(old) \(new)")
        }
    }

    /// Nobody should see it peek while macOS asks for the password.
    @Test func lookingAwayIsOverBeforeMacOSAsks() {
        let stage = SettingsStage()
        stage.mood = .sad
        for _ in 0..<120 { stage.advance(by: 1 / 60) }
        stage.mood = .asking
        #expect(stage.looksAway < 0.1)
        for _ in 0..<18 { stage.advance(by: 1 / 60) }   // 0.3 s, a little less than Motion.lookAway
        #expect(stage.looksAway > 0.97)
    }
}

/// The pillow while Yawn is being removed.
@MainActor struct CryingTests {
    private func run(_ stage: SettingsStage, _ seconds: Double) { for _ in 0..<Int((seconds * 60).rounded()) { stage.advance(by: 1 / 60) } }

    /// At the question for so long, and then so long after the click.
    private func crying(for question: Double, then removing: Double = 0) -> SettingsStage {
        let stage = SettingsStage()
        run(stage, 1)
        stage.mood = .sad
        run(stage, question)
        if removing > 0 { stage.mood = .crying; run(stage, removing) }
        return stage
    }

    @Test func dropsOnlySingleTearsAtTheQuestion() {
        let stage = crying(for: 1)
        #expect(!stage.isInTheAir, "it doesn't start at once")
        var fell = 0.0
        for _ in 0..<600 {
            run(stage, 1 / 20)
            #expect(!stage.isStreaming)
            if stage.isInTheAir { fell += 1 / 20 }
        }
        #expect(fell > 3 && fell < 20, "it takes breaks")
    }

    @Test func streamsOnlyAfterAWhile() {
        let stage = crying(for: 2, then: 1.5)
        #expect(!stage.isStreaming)
        run(stage, 2)
        #expect(stage.isStreaming)
    }

    /// It sits beside text that somebody reads.
    @Test(arguments: [0, 6.0]) func movesOnlyALittle(removing: Double) {
        let stage = crying(for: 1, then: removing)
        var tops: [Double] = []
        for _ in 0..<600 { run(stage, 1 / 60); tops.append(CGPoint(x: 200, y: 140).applying(stage.pillow.placement).y) }
        #expect(tops.max()! - tops.min()! < 16)
        #expect(zip(tops, tops.dropFirst()).allSatisfy { abs($1 - $0) * 60 < 40 })
    }

    /// Whatever the tears are doing, none hangs in the air when macOS asks. The pillow looks away by then.
    @Test(arguments: 0..<36, [0, 0.9, 1.9, 5]) func nothingHangsInTheAirWhenMacOSAsks(moment: Int, removing: Double) {
        let stage = crying(for: Double(moment) * 0.17, then: removing)
        stage.mood = .asking
        run(stage, 0.3)     // a little less than Motion.lookAway
        #expect(!stage.isInTheAir && !stage.isDry && stage.looksAway > 0.97)
    }

    @Test func criesOnWhileMacOSAsks() {
        let stage = crying(for: 2)
        stage.mood = .asking
        run(stage, 0.4)
        var fell = false
        for _ in 0..<600 {     // somebody types slowly
            run(stage, 0.1)
            fell = fell || stage.isInTheAir
            #expect(stage.looksAway > 0.97 && !stage.isStreaming)
        }
        #expect(fell)
    }

    @Test func streamsAfterThePassword() {
        let stage = crying(for: 2)
        stage.mood = .asking
        run(stage, 0.4)
        stage.mood = .crying
        run(stage, 4)
        #expect(stage.looksAway < 0.05 && stage.isStreaming)
    }

    /// Removing goes on after the password, and the pillow doesn't look away for that part.
    @Test func looksBackOnceMacOSHasItsAnswer() {
        let before = PasswordAnswers.shared.count
        #expect(SettingsView.moodWhileRemoving(true, before) == .asking && SettingsView.moodWhileRemoving(false, before) == .crying)
        let after = AroundPassword.begin([])
        #expect(SettingsView.moodWhileRemoving(true, before) == .asking)
        after()
        #expect(SettingsView.moodWhileRemoving(true, before) == .crying && SettingsView.moodWhileRemoving(true, before + 1) == .asking)
    }

    /// Cancel at the question, or no password.
    @Test(arguments: [true, false], [SettingsStage.Mood.awake, .off]) func calmsDown(isAsked: Bool, after: SettingsStage.Mood) {
        let stage = crying(for: 4, then: isAsked ? 5 : 0)
        if isAsked { stage.mood = .asking; run(stage, 0.4) }
        stage.mood = after
        run(stage, 4)
        #expect(stage.isDry && stage.looksAway < 0.01)
        let usual = SettingsStage()
        usual.mood = after
        run(usual, 5)
        for eye in [true, false] { #expect(abs((eye ? stage.pillow.left : stage.pillow.right) - (eye ? usual.pillow.left : usual.pillow.right)) < 0.02) }
        #expect(abs(stage.pillow.cry) < 0.01)
    }

    /// Removing can fail while the streams are still narrow.
    @Test(arguments: [2.0, 2.4, 2.9, 5]) func theStreamsStayAsWideAsTheyAre(removing: Double) {
        let stage = crying(for: 4, then: removing), before = stage.streamWidth
        #expect(before > 0 && (removing > 4 || before < 0.9))
        stage.mood = .awake
        for _ in 0..<12 { run(stage, 1 / 60); #expect(stage.streamWidth == before) }
    }

    @Test func aStillPictureHasTears() {
        let stage = SettingsStage()
        stage.still = true
        stage.mood = .sad
        #expect(!stage.isDry && !stage.isStreaming && stage.pillow.cry == 1 && stage.pillow.shut == 1 && stage.looksAway == 0)
        stage.mood = .asking
        #expect(stage.isStreaming && !stage.isInTheAir && stage.looksAway == 1)
        stage.mood = .crying
        #expect(stage.isStreaming && stage.looksAway == 0)
        stage.mood = .awake
        #expect(stage.isDry && stage.pillow.cry == 0)
    }

    /// The drops jump out of the picture on that side.
    @Test(arguments: [1, 1.3]) func theQuestionStaysDry(scale: Double) {
        let ends = [Removal.left(["Delete the Wake Mac shortcut on your iPhone."]), .done("Now delete the Wake Mac shortcut on your iPhone."),
                    .done("If your iPhone doesn’t wake another Mac, delete its Wake Mac shortcut, and “yawn-pairing.json” from Shortcuts in iCloud Drive.")]
        for removal in [.no] + ends {
            let fake = FakeController()
            fake.removal = removal
            let view = SettingsView(controller: fake, asking: true).environment(\.textScale, scale)
            let picture = 44 + 430 * scale, words = Accessible.elements(view).filter { !$0.label.isEmpty }
            #expect(words.count > 2 && words.allSatisfy { $0.frame.maxX < picture - SettingsStage.spill }, "\(words)")
        }
    }

    @Test func voiceOverHearsOnlyTheQuestion() {
        let said = Accessible.elements(SettingsView(controller: FakeController(), asking: true)).map(\.label).filter { !$0.isEmpty }
        #expect(said.count == 4 && said.first == "Remove Yawn from this Mac?" && said.suffix(2) == ["Remove Yawn", "Cancel"], "\(said)")
    }

    @Test func theLastPageSaysWhetherItWorked() {
        func page(_ removal: Removal) -> [String] {
            let fake = FakeController()
            fake.removal = removal
            return Accessible.elements(SettingsView(controller: fake, asking: true)).map(\.label).filter { !$0.isEmpty }
        }
        #expect(page(.done("One.")) == ["Yawn is removed", "One.", "Done"])
        #expect(page(.left(["One.", "Two."])) == ["Almost done", "One.", "Two.", "Done"])
    }

    /// Done, and closing the window.
    @Test(arguments: [Removal.done("One."), .left(["One."])]) func nothingButQuittingComesAfterTheLastPage(removal: Removal) {
        let fake = FakeController()
        for early in [Removal.no, .running] {
            fake.removal = early
            YawnWindows.settingsClosed(fake)
        }
        #expect(fake.quits == 0, "Yawn goes on, or still has to be removed")
        fake.removal = removal
        #expect(Accessible.press("Done", in: SettingsView(controller: fake, asking: true)) && fake.quits == 1)
        YawnWindows.settingsClosed(fake)
        #expect(fake.quits == 2)
    }
}

@MainActor struct ServerRowTests {
    private static let link = "Use your own server…", field = "Your own server", mine = "https://yawn.example.invalid"

    private func read(_ fake: FakeController, opened: Bool = true, _ typed: String? = nil, _ problem: ServerProblem? = nil) -> [String] {
        Accessible.elements(SettingsView(controller: fake, opensServer: opened, newServer: typed, serverProblem: problem)).map(\.label)
    }

    @Test func thereIsOnlyALinkUntilSomeoneAsks() throws {
        let fake = FakeController(), without = try Shots.render(SettingsView(controller: fake), .light).height
        #expect(!read(fake).contains(Self.link) && !read(fake).contains(Self.field), "this copy can't choose")
        fake.ownServer = ""
        #expect(read(fake, opened: false).contains(Self.link) && !read(fake, opened: false).contains(Self.field))
        #expect(try Shots.render(SettingsView(controller: fake), .light).height == without)
        #expect(!read(fake).contains(Self.link) && read(fake).contains(Self.field) && read(fake).contains("How to make one"))
        #expect(read(fake).filter { $0 == Self.field }.count == 2, "VoiceOver has a name for the field too, not only for the heading")
        fake.steps[.phone] = .notNeeded
        #expect(!read(fake, opened: false).contains(Self.link) && !read(fake).contains(Self.field))
    }

    @Test func aServerInUseAlwaysShows() {
        let fake = FakeController()
        fake.ownServer = Self.mine
        #expect(read(fake, opened: false).contains(Self.field) && !read(fake, opened: false).contains(Self.link))
        #expect(!read(fake, opened: false).contains("Use it") && !read(fake, opened: false).contains("Use Yawn’s"))
        #expect(read(fake, opened: false, "").contains("Use Yawn’s"))
    }

    @Test func saysWhatHappensToTheIPhone() {
        let fake = FakeController()
        fake.ownServer = ""
        #expect(read(fake, Self.mine).contains("Use it") && !read(fake, Self.mine).contains(SettingsView.addAgain), "there is nothing on the iPhone yet")
        fake.phoneIsPaired = true
        #expect(read(fake, Self.mine).contains(SettingsView.addAgain))
    }

    @Test(arguments: [ServerProblem.notAnAddress, .noAnswer, .offline, .setupIsOpen, .notSaved, .diskFull]) func saysWhyNot(problem: ServerProblem) {
        let fake = FakeController(steps: [.phone: .done])
        fake.ownServer = ""
        fake.phoneIsPaired = true
        #expect(read(fake, Self.mine, problem).contains(problem.text))
        func size(_ typed: String?, _ problem: ServerProblem?) -> CGSize {
            NSHostingView(rootView: SettingsView(controller: fake, opensServer: true, newServer: typed, serverProblem: problem)).fittingSize
        }
        let empty = size(nil, nil)
        #expect(size(Self.mine, nil) == empty, "or the field could lose the keyboard on a small screen")
        #expect(size(Self.mine, problem).width == empty.width && abs(size(Self.mine, problem).height - empty.height) <= 20, "at most one line more or less")
    }
}
