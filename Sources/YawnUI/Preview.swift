#if DEBUG
import SwiftUI
import YawnCore

/// A pretend app for previews and tests. It touches nothing on the Mac.
@MainActor @Observable final class FakeController: YawnControlling {
    var status: YawnStatus
    var settings = YawnSettings()
    var opensAtLogin = true
    var updatesItself: Bool?
    var accountCannotUpdate = false
    var sharesModel: Bool?
    var steps: [SetupStep: StepState]
    var helperIsOutdated = false
    var phoneLink: URL?
    var phoneIsPaired = false
    var phoneTrouble: PhoneTrouble?
    var phoneIsTaken = false
    var codexIsInTerminal = false
    var sleepIsOffElsewhere = false
    var knowsSleepIsOff = false { didSet { sleepTrouble = nil } }
    var sleepTrouble: SleepTrouble?
    private(set) var sleepTurnedOn = 0
    /// Why it stays off.
    var sleepEnds: SleepTrouble?
    func turnSleepBackOn() async {
        sleepTurnedOn += 1
        sleepTrouble = sleepEnds
        if sleepEnds == nil { sleepIsOffElsewhere = false }
    }
    /// What each `run` ends with, one after another. The last one repeats.
    var results: [SetupStep: [StepState]] = [:]
    var delay = Duration.seconds(1)
    private(set) var ran: [SetupStep] = []
    private(set) var helped: [SetupStep] = []
    private(set) var begun = false
    private(set) var finished = false

    static let link = URL(string: "https://www.icloud.com/shortcuts/0123456789abcdef0123456789abcdef")!

    init(status: YawnStatus = .init(), steps: [SetupStep: StepState] = [:], phoneLink: URL? = nil) {
        self.status = status
        self.steps = Dictionary(uniqueKeysWithValues: SetupStep.allCases.map { ($0, .waiting) }).merging(steps) { $1 }
        self.phoneLink = phoneLink
    }

    func run(_ step: SetupStep) async {
        ran.append(step)
        steps[step] = .working
        if delay > .zero { try? await Task.sleep(for: delay) }
        guard !Task.isCancelled else { return }
        var queue = results[step] ?? [.done]
        steps[step] = queue[0]
        if queue.count > 1 { queue.removeFirst(); results[step] = queue }
        if step == .phone { phoneLink = Self.link }
    }

    func openHelp(for step: SetupStep) { helped.append(step) }
    var removal = Removal.no
    var removingNeedsPassword = true
    func remove() async { removal = .left(["Delete the Wake Mac shortcut on your iPhone."]) }
    func finishRemoving() {}
    func beginSetup() { begun = true }
    func finishSetup() { finished = true }
    func replaceOtherMac() { phoneIsTaken = false }
    private(set) var newKeys: [Bool] = []
    func setUpPhoneAgain(newKey: Bool) { newKeys.append(newKey); steps[.phone] = .waiting }
    private(set) var phoneStepsClosed = 0
    func closePhoneStep() { phoneStepsClosed += 1 }
    func quit() {}
}

#Preview("Setup") {
    let fake = FakeController()
    fake.results = [.phone: [.needsYou("")]]
    return SetupView(flow: SetupFlow(controller: fake)) {}.environment(\.moving, true)
}

#Preview("Settings") { SettingsView(controller: FakeController()) }
#endif
