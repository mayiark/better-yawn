import SwiftUI
import YawnCore

struct SettingsView: View {
    let controller: any YawnControlling

    static let counting = "Once a day, Yawn sends its version, so we know how many people use it."
    /// The helper stops at 10% and at the chosen heat whatever the charger does.
    static let limits = "The battery limit counts when unplugged. At 10%, or as soon as it gets this hot, your Mac may sleep even on the charger."

    /// Only true for a helper before version 6. A test says when this can go.
    static let oldHelper = "\(MenuWords.update). Until then, your Mac sleeps when it gets hot."

    static let taken = "Your iPhone already wakes another Mac."

    /// The question before removing Yawn is open. From then on `controller.removal` says how far it is.
    @State var asking = false
    /// From the click on, so the pillow has looked away before macOS asks for the password.
    @State private var isRemoving = false
    /// Looked up once, when the question opens. Otherwise the sentence about the password would
    /// vanish during the removal.
    @State private var needsPassword = true
    /// `PasswordAnswers.count` when the removal began.
    @State private var answersBefore = 0
    /// The tallest the window can be. Only a small screen or large text needs to scroll.
    var tallest = (NSScreen.main?.visibleFrame.height ?? 900) - 10
    /// The user asked for the field.
    @State var opensServer = false
    /// What is in the field, if that isn't the server in use.
    @State var newServer: String?
    @State var serverProblem: ServerProblem?
    @State private var triesServer = false
    @State private var stage = SettingsStage()
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var still
    @Environment(\.textScale) private var u
    @Environment(\.moving) private var seen
    @AccessibilityFocusState private var titleFocused: Bool

    private static let picture = 344.0
    private var column: Double { 430 * u }
    private var on: Bool { controller.settings.enabled }
    /// The limits also count while a wake request from the iPhone keeps the Mac awake.
    var limitsCount: Bool { on || phoneIsOurs && controller.settings.wakesFromPhone }
    private var phoneIsOurs: Bool { controller.phoneIsPaired && !controller.phoneIsTaken }

    var body: some View {
        HStack(spacing: 0) {
            ZStack(alignment: .leading) {
                // The settings stay in place, so the window keeps its size.
                fitting(settings)
                    .opacity(page == .settings ? 1 : 0)
                    .offset(x: page == .settings || still ? 0 : -34)
                    .disabled(page != .settings)
                    .accessibilityHidden(page != .settings)
                if page != .settings {
                    question.transition(still ? .opacity : .offset(x: 34).combined(with: .opacity))
                }
            }
            .frame(width: column)
            .padding(.leading, 44)
            Color.clear.frame(width: Self.picture)
        }
        .background(alignment: .trailing) {
            SettingsScene(stage: stage, mood: mood, settings: controller.settings).frame(width: Self.picture)
        }
        .overlay(alignment: .bottomTrailing) {
            VStack(alignment: .trailing, spacing: 0) {
                if offersServer, !showsServer { Button("Use your own server…") { opensServer = true } }
                Button("Remove Yawn…") { needsPassword = controller.removingNeedsPassword; asking = true }
            }
            .buttonStyle(QuietButton(size: 14))
            .padding(EdgeInsets(top: 0, leading: 0, bottom: 20, trailing: 30))
            .opacity(page == .settings ? 1 : 0)
            .disabled(page != .settings)
            .accessibilityHidden(page != .settings)
        }
        .background(Sky(scheme).back)
        .foregroundStyle(Sky(scheme).text)
        .animation(still ? .easeOut(duration: 0.2) : .spring(response: 0.4, dampingFraction: 0.8), value: page)
    }

    private enum Page: Equatable { case settings, question, removing, over(String, [String]) }
    private var page: Page {
        switch controller.removal {
        case .no: isRemoving ? .removing : asking ? .question : .settings
        case .running: .removing
        case .done(let sentence): .over("Yawn is removed", [sentence])
        case .left(let left): .over("Almost done", left)
        }
    }

    private var mood: SettingsStage.Mood {
        switch page {
        case .settings: on ? .awake : .off
        case .question: .sad
        case .removing: Self.moodWhileRemoving(needsPassword, answersBefore)
        case .over: .crying
        }
    }

    /// If the password is needed, the pillow looks away until macOS has its answer. If macOS never asks, it does so
    /// until the removal has ended.
    static func moodWhileRemoving(_ needsPassword: Bool, _ answersBefore: Int) -> SettingsStage.Mood {
        needsPassword && PasswordAnswers.shared.count == answersBefore ? .asking : .crying
    }

    // MARK: - Settings

    private var settings: some View {
        Rows(spacing: 9 * u, u: u, tallest: tallest - 44) {
            heading("Settings", 34).padding(.bottom, 6)
            switched("Keep my Mac awake while agents work", bind(\.enabled))
            wait(.agent)
                .modifier(Off(!on))
            switched("Show when an agent needs you", bind(\.popsUp))
            // If the iPhone can't wake this Mac any more, the user can give it up here. Otherwise the menu would
            // never stop asking to finish setup.
            if phoneIsOurs || controller.phoneIsLost { switched("Let my iPhone wake this Mac", bind(\.wakesFromPhone)) }
            if phoneIsOurs, let trouble = controller.phoneTrouble { Lines(trouble.text, 13, 600, line: 17, width: column) }
            if phoneIsOurs {
                Group {
                    wait(.tap)
                    if controller.sendsAutomation { wait(.open) }
                }
                .modifier(Off(!controller.settings.wakesFromPhone))
            }
            if controller.phoneIsPaired, controller.phoneIsTaken { Lines(Self.taken, 13, 600, line: 17, width: column) }
            if controller.steps[.phone] != .notNeeded {
                HStack(spacing: 10) {
                    RowTitle("iPhone").frame(maxWidth: .infinity, alignment: .leading).accessibilityHidden(true)
                    PillButton(words: phoneIsOurs ? "Set up again" : "Set up") { YawnWindows.showSetup(controller, phoneAgain: true) }
                        .accessibilityLabel(phoneIsOurs ? "Set up iPhone again" : "Set up iPhone")
                }
            }
            switched("Open Yawn when your Mac starts", Binding { controller.opensAtLogin } set: { controller.opensAtLogin = $0 })
            if let updates = controller.updatesItself {
                switched("Update Yawn automatically", Binding { updates } set: { controller.updatesItself = $0 })
            } else if controller.accountCannotUpdate {
                Lines("Yawn can’t update itself from this account.", 13, 600, line: 17, width: column)
            }
            if let counts = controller.countsThisMac {
                switched("Count this Mac", Binding { counts } set: { controller.countsThisMac = $0 })
                Lines(Self.counting, 13, 600, line: 17, width: column).padding(.top, 1)
            }
            Group {
                heading("Let it sleep anyway when", 22).padding(EdgeInsets(top: 15, leading: 0, bottom: 2, trailing: 0))
                choice("Battery drops to", \.batteryFloor, [10, 15, 20, 30, 40, 50]) { "\($0)%" }
                choice("The Mac gets", \.heatLimit, [.serious, .critical]) { $0 == .critical ? "Very hot" : "Hot" }
                if controller.helperIsOutdated, controller.settings.heatLimit == .critical {
                    Lines(Self.oldHelper, 13, 600, line: 17, width: column).padding(.top, 3)
                }
                Lines(Self.limits, 13, 600, line: 17, width: column).padding(.top, 3)
            }
            .modifier(Off(!limitsCount))
            if showsServer, let server = controller.ownServer { serverRows(server) }
        }
        .padding(EdgeInsets(top: 44, leading: 0, bottom: 34, trailing: 0))
    }

    // MARK: - The server

    /// Nearly nobody needs it, so there is only a link until they ask or have one.
    private var showsServer: Bool { offersServer && (opensServer || controller.ownServer?.isEmpty == false) }
    private var offersServer: Bool { controller.ownServer != nil && controller.steps[.phone] != .notNeeded }

    @ViewBuilder private func serverRows(_ server: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            heading("Your own server", 22).frame(maxWidth: .infinity, alignment: .leading)
            Link("How to make one", destination: Self.howTo).buttonStyle(QuietButton(size: 14))
        }
        .padding(.top, 9)
        LineField(label: "Your own server", prompt: "https://", startsHere: opensServer, text: Binding { newServer ?? server } set: {
            guard !triesServer, $0 != newServer ?? server else { return }
            (newServer, serverProblem) = ($0 == server ? nil : $0, nil)
        }, submit: useServer)
        // Without a server of the user's own, this is there from the start, or the window would grow with the first letter.
        if newServer != nil || server.isEmpty {
            HStack(spacing: 10) {
                Lines(serverProblem?.text ?? (phoneIsOurs ? Self.addAgain : ""), 13, 600, line: 17, width: column - 152 * u)
                    .frame(maxWidth: .infinity, alignment: .leading)
                PillButton(words: triesServer ? "Trying…" : newServer?.isEmpty == true ? "Use Yawn’s" : "Use it", action: useServer)
                    .modifier(Off(newServer == nil))
                    .disabled(triesServer)
            }
            .padding(.top, 5)       // room for the line around the field
        }
    }

    /// The part of the README about it.
    static let howTo = URL(string: "https://github.com/starlit-sh/yawn#your-own-server")!
    static let addAgain = "You’ll have to add Wake Mac to your iPhone again."

    private func useServer() {
        guard let address = newServer, !triesServer else { return }
        triesServer = true
        serverProblem = nil
        Task {
            let before = controller.ownServer
            serverProblem = await controller.useServer(address)
            triesServer = false
            if let serverProblem { return VoiceOver.say(serverProblem.text) }
            (newServer, opensServer) = (nil, false)
            if controller.ownServer != before { YawnWindows.showSetup(controller, phoneAgain: true) }
        }
    }

    private func fitting(_ content: some View) -> some View {
        Room(tallest: tallest) {
            ViewThatFits(in: .vertical) {
                content
                ScrollView {
                    content.frame(width: column).frame(maxWidth: .infinity, alignment: .leading).background(SteadyBar())
                }
                .contentMargins(.vertical, EdgeInsets(top: 44, leading: 0, bottom: 14, trailing: 0), for: .scrollIndicators)
                .defaultScrollAnchor(opensServer ? .bottom : .top)
                .frame(width: column + 7 + SteadyBar.width)        // room for the line around a control, then the bar, then the pillow
                .padding(.trailing, -7 - SteadyBar.width)
            }
        }
    }

    private struct Off: ViewModifier {
        let off: Bool
        init(_ off: Bool) { self.off = off }
        func body(content: Content) -> some View { content.disabled(off).compositingGroup().opacity(off ? 0.35 : 1).animation(.easeOut(duration: 0.2), value: off) }
    }

    private func heading(_ words: String, _ size: Double) -> some View {
        Text(words).font(.fat(size * u)).tracking(NSFont.fatTracking(size) - 0.3).accessibilityAddTraits(.isHeader)
    }

    private func bind<Value>(_ path: WritableKeyPath<YawnSettings, Value>) -> Binding<Value> {
        Binding { controller.settings[keyPath: path] } set: { controller.settings[keyPath: path] = $0 }
    }

    private func switched(_ title: String, _ isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) { RowTitle(title) }.toggleStyle(StarSwitch())
    }

    private func choice<Value: Hashable & Comparable>(_ title: String, _ path: WritableKeyPath<YawnSettings, Value>,
                                                      _ values: [Value], _ name: @escaping (Value) -> String) -> some View {
        Choice(title: title, value: bind(path), values: Self.offered(values, controller.settings[keyPath: path]), name: name)
    }

    private func wait(_ wait: Wait) -> some View { choice(wait.title, wait.setting, wait.choices, minutes) }

    /// A value set some other way still has its place between the others.
    static func offered<Value: Hashable & Comparable>(_ values: [Value], _ current: Value) -> [Value] {
        Set(values).union([current]).sorted()
    }

    // MARK: - Removing

    @ViewBuilder private var question: some View {
        VStack(alignment: .leading, spacing: 0) {
            if case .over(let title, let sentences) = page {
                asked(title, sentences.map(\.curly))
                Button("Done", action: controller.quit).buttonStyle(FatButton()).keyboardShortcut(.defaultAction).padding(.top, 24)
            } else {
                asked("Remove Yawn from this Mac?", ["Your Mac goes to sleep as usual again. Yawn’s settings are deleted, "
                    + "it’s taken out of your agents’ settings, and the app moves to the Trash."
                    + (needsPassword ? Account.isAdmin ? " macOS asks for your password." : " An administrator has to enter their password." : "")])
                HStack(spacing: 16) {
                    Button(page == .removing ? "Removing…" : "Remove Yawn", action: remove)
                        .buttonStyle(FatButton(fill: Brand.pink, text: .black))
                        .disabled(controller.steps[.keepAwake] == .working)       // one password at a time
                    Button("Cancel") { asking = false }.buttonStyle(QuietButton()).keyboardShortcut(.cancelAction)
                        .opacity(page == .removing ? 0 : 1)
                }
                .disabled(page == .removing)
                .padding(.top, 24)
            }
        }
        .fixedSize()
        .onAppear { titleFocused = true }
        .onChange(of: page) {       // another title, so VoiceOver has to be sent there again
            titleFocused = false
            Task { titleFocused = true }
        }
    }

    @ViewBuilder private func asked(_ title: String, _ texts: [String]) -> some View {
        let width = 340.0
        Lines(title, 34, 900, line: 36, tracking: -0.4, width: width * u).accessibilityAddTraits(.isHeader).accessibilityFocused($titleFocused)
        ForEach(texts, id: \.self) { Lines($0, 17, 600, line: 23, width: width * u).padding(.top, 14) }
    }

    private func remove() {
        isRemoving = true
        answersBefore = PasswordAnswers.shared.count
        Task {
            await YawnPopUp.whileLookingAway(inWindow: seen, worked: { $0 }) { await controller.remove(); return controller.removal != .no }
            (asking, isRemoving) = (false, false)
            // The window may have been closed meanwhile.
            if controller.removal.isOver, !YawnWindows.settingsAreOpen { YawnWindows.showSettings(controller) }
        }
    }
}
