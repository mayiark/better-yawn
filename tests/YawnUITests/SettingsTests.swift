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
        #expect(!Accessible.elements(SettingsView(controller: fake)).contains { $0.label == SettingsView.sharing })
        for state in [true, false] {
            fake.sharesModel = state
            #expect(Accessible.elements(SettingsView(controller: fake)).contains { $0.label == SettingsView.sharing })
        }
    }

    @Test func aSmallScreenScrollsInsteadOfCuttingOff() throws {
        let view = SettingsView(controller: FakeController(), tallest: 500).environment(\.textScale, 1.3)
        #expect(NSHostingView(rootView: view).fittingSize.height == 500)
    }

    @Test func anUnusualValueCanStillBeChosen() {
        #expect(SettingsView.offered([10, 15, 20], 12) == [10, 12, 15, 20])
        #expect(SettingsView.offered([10, 15, 20], 15) == [10, 15, 20])
    }

    /// The iPhone's page was open, but no press has arrived.
    @Test func aSkippedIPhoneIsNotSetUp() {
        let fake = FakeController(steps: [.phone: .needsYou("")])
        fake.phoneTrouble = .noServer
        let said = Accessible.elements(SettingsView(controller: fake)).map(\.label)
        #expect(said.contains("Set up iPhone") && !said.contains("Let my iPhone wake this Mac") && !said.contains(PhoneTrouble.noServer.text))
    }

    /// They hold back the iPhone too, so they stay useful without the agents.
    @Test func theLimitsCountForAnyoneWhoKeepsTheMacAwake() {
        let fake = FakeController()
        #expect(SettingsView(controller: fake).limitsCount)
        fake.settings.enabled = false
        #expect(!SettingsView(controller: fake).limitsCount)
        fake.phoneIsPaired = true
        #expect(SettingsView(controller: fake).limitsCount)
        fake.settings.wakesFromPhone = false
        #expect(!SettingsView(controller: fake).limitsCount)
    }

    @Test(arguments: [PhoneTrouble.noServer, .network, .vpnOrCable, .helper, .macOS, .noKey]) func saysWhyAnIPhoneCannotWakeTheMac(trouble: PhoneTrouble) throws {
        let fake = FakeController(steps: [.phone: .done])
        fake.phoneIsPaired = true
        let without = NSHostingView(rootView: SettingsView(controller: fake)).fittingSize
        fake.phoneTrouble = trouble
        let view = NSHostingView(rootView: SettingsView(controller: fake))
        #expect(view.fittingSize.width == without.width && (20...70).contains(view.fittingSize.height - without.height), "at most three lines")
        #expect(trouble.text.hasPrefix(trouble == .noKey ? "Your iPhone might not wake " : "Your iPhone can’t wake "))
    }

    @Test func thePillowShowsWhatChanged() {
        let stage = SettingsStage(), old = YawnSettings()
        var new = old
        new.batteryFloor = 40
        stage.changed(from: old, to: new)
        #expect(stage.prop == .battery(0.4))
        new = old
        new.heatLimit = .critical
        stage.changed(from: old, to: new)
        #expect(stage.prop == .heat(drops: 3))
        stage.mood = .worried
        #expect(stage.prop == nil)
    }

    /// macOS freezes Yawn's windows once it asks for the password.
    @Test func lookingAwayIsOverBeforeMacOSAsks() {
        let stage = SettingsStage()
        stage.mood = .worried
        for _ in 0..<120 { stage.advance(by: 1 / 60) }
        stage.mood = .asking
        #expect(stage.looksAway < 0.1)
        for _ in 0..<18 { stage.advance(by: 1 / 60) }   // 0.3 s, a little less than Motion.lookAway
        #expect(stage.looksAway > 0.97)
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

    @Test(arguments: [ServerProblem.notAnAddress, .noAnswer, .offline, .setupIsOpen, .notSaved]) func saysWhyNot(problem: ServerProblem) {
        let fake = FakeController(steps: [.phone: .done])
        fake.ownServer = ""
        fake.phoneIsPaired = true
        #expect(read(fake, Self.mine, problem).contains(problem.text))
        func size(_ typed: String?, _ problem: ServerProblem?) -> CGSize {
            NSHostingView(rootView: SettingsView(controller: fake, opensServer: true, newServer: typed, serverProblem: problem)).fittingSize
        }
        let empty = size(nil, nil)
        #expect(size(Self.mine, nil) == empty, "or the field could lose the keyboard on a small screen")
        #expect(size(Self.mine, problem).width == empty.width && (0...20).contains(size(Self.mine, problem).height - empty.height), "at most three lines")
    }
}
