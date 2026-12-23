import AppKit
import Testing
import YawnCore
@testable import YawnUI

/// Small things about how the words sit.
@MainActor struct LookTests {
    /// The cable shows which agent didn't work.
    @Test func onlyWhatFailedIsUnplugged() {
        func agents(_ claude: StepState, _ codex: StepState) -> SetupPicture {
            SetupView(flow: SetupFlow(controller: FakeController(steps: [.claude: claude, .codex: codex]), page: .agents)) {}.picture
        }
        #expect(agents(.failed("No."), .done) == .agents(claude: false, codex: true))
        #expect(agents(.done, .failed("No.")) == .agents(claude: true, codex: false))
        #expect(agents(.working, .needsYou("")) == .agents(claude: true, codex: false))
        #expect(agents(.failed("No."), .notNeeded) == .agents(claude: false, codex: nil))
        #expect(agents(.done, .done) == .agents(claude: true, codex: true) && agents(.notNeeded, .notNeeded) == .noAgents)
    }
}
