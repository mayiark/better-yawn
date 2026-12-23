import SwiftUI
import YawnCore

/// The setup window's content: the words and buttons on the left. `SetupScene` draws everything else.
struct SetupView: View {
    let flow: SetupFlow
    /// Shows every movement at its end, for pictures.
    var settled = false
    let onClose: () -> Void

    static let size = CGSize(width: 760, height: 500)
    static let column = 318.0
    static let sharing = "Yawn shares your MacBook model and the Yawn version once a day. You can turn this off in Settings."
    static let approve = "Approve Yawn in Codex so it can tell when Codex is working."

    @Environment(\.accessibilityReduceMotion) private var still
    @Environment(\.textScale) private var textScale
    @Environment(\.colorScheme) private var scheme
    @State private var peek = false
    @AccessibilityFocusState private var titleFocused: Bool

    var body: some View {
        ZStack(alignment: .topLeading) {
            SetupScene(picture: picture, step: step, done: Set(flow.pages.indices.filter { flow.stars.contains(flow.pages[$0]) }),
                       steps: flow.pages.count, link: flow.controller.phoneLink, peek: peek, settled: settled)
            if flow.page == .finish, flow.ending == .ready {
                ready.id(screen).transition(leaving).environment(\.settled, settled)
            } else {
                ZStack(alignment: .leading) {
                    words
                        .id(screen)
                        .transition(leaving)
                        .environment(\.settled, settled)
                }
                .frame(width: Self.column, height: 452, alignment: .leading)
                .padding(.leading, 44)
            }
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .background(Sky(scheme).back)
        .foregroundStyle(Sky(scheme).text)
        .clipped()
        .animation(.easeIn(duration: 0.16), value: screen)
        .onAppear {
            flow.announce = { AccessibilityNotification.Announcement($0).post() }
            titleFocused = true
        }
        .onChange(of: screen) { peek = false; titleFocused = true }
    }

    /// Old words leave to the left. The new ones arrive line by line, see `Arriving`.
    private var leaving: AnyTransition {
        .asymmetric(insertion: .identity, removal: still ? .opacity : .offset(x: -34).combined(with: .opacity))
    }

    // MARK: - What to show

    private var hasClaude: Bool { flow.agents.contains(.claude) }
    private var hasCodex: Bool { flow.agents.contains(.codex) }

    private var picture: SetupPicture {
        if flow.looksAway { return .asking }
        switch flow.page {
        case .welcome: return .welcome
        case .password: return flow.movesOn ? .allowed : flow.problem == nil ? .password : .wrongPassword
        case .sleep: return .noSleep
        case .agents: return flow.agents.isEmpty ? .noAgents : .agents(claude: hasClaude, codex: hasCodex, approved: flow.agentsAreDone)
        case .phone: return flow.movesOn ? .phoneDone : flow.controller.phoneIsTaken ? .phoneTaken : .phone
        case .finish:
            switch flow.ending {
            case .notAllowed: return .notAllowed
            case .notConnected: return .notConnected
            case .ready: return .ready(phone: flow.phone.map { $0 == .works })
            }
        }
    }

    private var step: Int? { flow.pages.firstIndex(of: flow.page) }

    /// Changes when the words do, so new ones arrive.
    private var screen: String {
        switch flow.page {
        case .agents: "agents \(flow.agents) \(flow.problem != nil)"
        case .phone: "phone \(flow.controller.phoneIsTaken) \(flow.problem != nil) \(flow.asksAboutNewKey)"
        // While Yawn looks away its old words stay.
        case .password: "password \(flow.problem != nil && !flow.movesOn)"
        case .sleep: "sleep \(flow.controller.sleepTrouble as Any)"
        case .finish: "finish \(flow.ending)"
        case .welcome: "welcome"
        }
    }

    @ViewBuilder private var words: some View {
        switch flow.page {
        case .welcome: welcome
        case .password: password
        case .sleep: sleep
        case .agents: agents
        case .phone: phone
        case .finish: if flow.ending == .notAllowed { notAllowed } else { notConnected }
        }
    }

    // MARK: - Screens

    private var welcome: some View {
        Screen {
            title("Vibe code anywhere, anytime", 50, line: 49, tracking: -1)
            // The pillow is bigger here than on the other pages, and a fourth line would push the last one out of the window.
            text("Yawn keeps your Mac awake with the lid closed while Claude Code or Codex is working.", most: 1.2)
            buttons {
                main("Set up Yawn") { flow.begin() }.onHover { peek = $0 }
            }
        }
        .overlay(alignment: .bottomLeading) {
            if flow.controller.sharesModel == true {
                Lines(Self.sharing, 13, 600, line: 17, width: 290).fixedSize().offset(y: 92).modifier(Arriving(3))
            }
        }
    }

    @ViewBuilder private var password: some View {
        if let problem = flow.problem, !flow.movesOn {
            failure(problem)
        } else {
            Screen {
                title(flow.isUpdate ? MenuWords.update : "Let Yawn keep your Mac awake")
                text(Account.setup(isAdmin: flow.isAdmin))
                buttons {
                    main("Enter password") { flow.enterPassword() }
                    notNow
                }
            }
        }
    }

    private var sleep: some View {
        let words = MenuWords.sleepIsOff(flow.controller.sleepTrouble)
        return Screen {
            title(words.title)
            text(words.text)
            buttons(gap: 8) {
                main(MenuCard.sleepOn) { flow.turnSleepBackOn() }
                Button(MenuCard.leaveIt) { flow.leaveSleepOff() }.buttonStyle(QuietButton()).fixedSize()
            }
        }
    }

    @ViewBuilder private var agents: some View {
        if let problem = flow.problem {
            failure(problem)
        } else if flow.agents.isEmpty {
            Screen {
                title("Install Claude Code or Codex")
                text("Yawn works with either one. Setup continues as soon as it’s installed.")
                buttons(gap: 10) {
                    get("Get Claude Code", "https://claude.com/product/claude-code")
                    get("Get Codex", "https://openai.com/codex")
                }
                notNow.modifier(Arriving(3)).padding(EdgeInsets(top: 10, leading: -4, bottom: 0, trailing: 0))
            }
        } else {
            Screen {
                title("Yawn found \(flow.agents.map(\.agent.name).joined(separator: " and "))")
                if let request = flow.request {
                    text(Self.approve)
                    text(request)
                    buttons {
                        main(flow.controller.codexIsInTerminal ? "Open Terminal" : "Open ChatGPT") { flow.controller.openHelp(for: .codex) }
                        notNow
                    }
                } else if flow.agentsAreDone {
                    text(hasClaude && hasCodex ? "It can now tell when they’re working." : "It can now tell when \(flow.agents[0].agent.name) is working.")
                }
            }
        }
    }

    @ViewBuilder private var phone: some View {
        if let problem = flow.problem {
            failure(problem)
        } else if flow.controller.phoneIsTaken {
            Screen {
                title("Use your iPhone with this Mac?")
                text("It already wakes another Mac, or was set up with an earlier Yawn on this one. It can only wake one.")
                buttons {
                    main("Use this Mac") { flow.useThisMac() }
                    notNow
                }
            }
        } else if flow.asksAboutNewKey {
            Screen {
                title("Make a new key?")
                text(PhoneWords.newKey)
                buttons {
                    main("Make a new key") { flow.makeNewKey() }
                    Button("Back") { flow.askAboutNewKey(false) }.buttonStyle(QuietButton())
                }
                .disabled(flow.newKey == .wanted)
            }
        } else {
            Screen {
                title("Wake your Mac from your iPhone")
                VStack(alignment: .leading, spacing: phonePart == .automate ? 8 : 14) {     // it has the most to say
                    ForEach(SetupFlow.PhonePart.allCases, id: \.self) { part in
                        PhonePartRow(part: part, now: phonePart, works: flow.movesOn, silence: flow.hearsNothing ? flow.silence : nil) { flow.show(part) }
                    }
                }
                .padding(.top, 16)
                .modifier(Arriving(1))
                HStack(spacing: 16) {
                    if flow.hearsNothing {
                        main("Scan again") { flow.scanAgain() }
                    } else if phonePart != .press {
                        main("Next") { flow.show(phonePart == .add ? .automate : .press) }
                    }
                    notNow
                }
                .environment(\.textScale, min(textScale, 1.12))
                .opacity(flow.movesOn ? 0 : 1)
                .accessibilityHidden(flow.movesOn)
                .frame(height: 50, alignment: .leading)
                .padding(.top, 14)
                .modifier(Arriving(2))
            }
            // Always as tall as its tallest part, so the title stays where it is.
            .frame(height: 402, alignment: .top)
            .padding(.bottom, flow.mayMakeNewKey ? 30 : 0)
            .overlay(alignment: .bottomLeading) { if flow.mayMakeNewKey { newKey.offset(y: 12) } }
            .animation(still ? .easeInOut(duration: 0.2) : .spring(duration: 0.45, bounce: 0.25), value: phonePart)
            .animation(still ? .easeInOut(duration: 0.2) : .spring(duration: 0.45, bounce: 0.25), value: flow.hearsNothing)
            .animation(still ? .easeInOut(duration: 0.2) : .spring(duration: 0.45, bounce: 0.25), value: flow.movesOn)
        }
    }

    @ViewBuilder private var newKey: some View {
        Group {
            if flow.newKey == .made {
                Lines(PhoneWords.newKeyMade, 13, 600, line: 17, width: 330, most: 1.06).fixedSize()
            } else {
                Button("Make a new key") { flow.askAboutNewKey() }.buttonStyle(QuietButton(size: 14)).fixedSize()
                    .environment(\.textScale, min(textScale, 1.12))
                    .padding(.leading, -4)
            }
        }
        .opacity(flow.movesOn ? 0 : 1)
        .accessibilityHidden(flow.movesOn)
        .disabled(flow.movesOn)
        .modifier(Arriving(3))
    }

    /// When the press arrives early, the row about it is the one that shows it.
    private var phonePart: SetupFlow.PhonePart { flow.movesOn ? .press : flow.phonePart }

    private var notAllowed: some View {
        // In another folder the password doesn't help.
        let place = flow.problem.flatMap { $0.contains("Applications folder") ? $0 : nil }
        return Screen {
            title(flow.isUpdate ? MenuWords.update : "Yawn can’t keep your Mac awake yet")
            text(place ?? (flow.isUpdate ? flow.controller.settings.enabled ? "Until then, the old one keeps your Mac awake while an agent is working."
                : "Staying awake while agents work is off."
                : "Your Mac will sleep when you close the lid, even if an agent is working."))
            buttons {
                if place == nil { main("Enter password") { flow.enterPassword() } }
                Button("Done", action: onClose).buttonStyle(QuietButton())
            }
        }
    }

    /// The agents were skipped, or Codex still has to approve Yawn. Yawn may still notice that one works, but not always.
    private var notConnected: some View {
        Screen {
            title("Yawn isn’t connected to Claude Code or Codex yet")
            text(flow.phone == .works ? "Your iPhone can wake your Mac, but it might not stay awake for an agent."
                 : "Your Mac might sleep when you close the lid, even if an agent is working.")
            buttons {
                main("Go back") { flow.connectAgents() }
                Button("Done", action: onClose).buttonStyle(QuietButton())
            }
        }
    }

    /// `Stage` draws the picture in front of each line.
    private var ready: some View {
        let rows = LastPage.rows(phone: flow.phone != nil)
        return VStack(alignment: .leading, spacing: 0) {
            title("Yawn is ready", LastPage.title.size, line: LastPage.title.line, tracking: -1, width: 500).padding(.bottom, LastPage.title.gap)
            ForEach(Array(rows.enumerated()), id: \.element) { i, row in
                HStack(spacing: 10) {
                    Lines(words(row), LastPage.text.size, 800, line: LastPage.text.line, width: 600)
                    if row == .phone, flow.phone == .notYet || flow.phone == .unsure {
                        Button("Set up") { flow.setUpPhone() }.buttonStyle(QuietButton()).fixedSize()
                            .environment(\.textScale, min(textScale, 1.12))
                            .accessibilityLabel("Set up your iPhone")
                    }
                }
                .frame(height: LastPage.height(row, textScale))
                .padding(.leading, LastPage.indent)
                .modifier(Arriving(at: LastPage.start(i)))
                .padding(.bottom, LastPage.gap)
            }
            main("Done", onClose).environment(\.textScale, min(textScale, 1.12))
                .padding(.top, 10)
                .modifier(Arriving(1))
        }
        .padding(EdgeInsets(top: LastPage.top, leading: LastPage.left, bottom: 0, trailing: 0))
    }

    /// “It” is the Mac in the line above, unless that line is about something else.
    private var mac: String { flow.controller.settings.enabled ? "it" : "your Mac" }

    private func words(_ row: LastPage.Row) -> String {
        switch row {
        case .mac where !flow.controller.settings.enabled: "Staying awake while\nagents work is off"
        case .mac: "Your closed Mac stays awake while\n\(flow.connected.map(\.name).joined(separator: " or ")) is working"
        case .phone:
            switch flow.phone {
            case .works: "Your iPhone can wake \(mac)"
            case .unsure: "Your iPhone might not wake \(mac)"
            case .later: "Your iPhone can’t wake \(mac) right now"
            case .notYet, nil: "Your iPhone can’t wake \(mac) yet"
            }
        case .menuBar: "Yawn is in your menu bar"
        }
    }

    private func failure(_ problem: String) -> some View {
        Screen {
            title(SetupFlow.failed)
            if !problem.isEmpty { text(problem) }
            buttons {
                // Yawn has to be opened again from there.
                if !problem.contains("Applications folder") { main("Try again") { flow.retry() } }
                notNow
            }
        }
    }

    // MARK: - Their parts

    private func title(_ words: String, _ size: Double = 34, line: Double = 36.04, tracking: Double = -0.4, width: Double = column) -> some View {
        Lines(words, size, 900, line: line, tracking: tracking, width: width, most: size > 40 ? LastPage.title.most : 1.15)
            .accessibilityAddTraits(.isHeader)
            .accessibilityFocused($titleFocused)
            .modifier(Arriving(0))
    }

    private func text(_ words: String, most: Double = 1.3) -> some View {
        Lines(words, 17, 600, line: 23.1, width: Self.column, most: most)
            .padding(.top, 14)
            .modifier(Arriving(1))
    }

    /// They stay where they are when they're no longer needed, so the words above don't move.
    private func buttons(gap: Double = 16, @ViewBuilder _ content: () -> some View) -> some View {
        HStack(spacing: gap) { content() }
            .padding(.top, 24)
            .opacity(flow.movesOn ? 0 : 1)
            .environment(\.textScale, min(textScale, 1.12))      // two of them have to fit next to the picture
            .disabled(flow.looksAway || flow.movesOn)
            .accessibilityHidden(flow.movesOn)
            .modifier(Arriving(2))
    }

    private func main(_ label: String, _ action: @escaping () -> Void) -> some View {
        Button(label, action: action).buttonStyle(FatButton()).keyboardShortcut(.defaultAction).fixedSize()
    }

    private func get(_ label: String, _ address: String) -> some View {
        Link(label, destination: URL(string: address)!).buttonStyle(FatButton(side: 19, size: 17)).fixedSize()
            .environment(\.textScale, 1)       // the two are already as wide as the words
    }

    private var notNow: some View {
        Button(flow.isPhoneAgain ? "Close" : "Not now") { flow.skip() }
            .buttonStyle(QuietButton())
            .fixedSize()
            .opacity(flow.movesOn ? 0 : 1)
            .disabled(flow.looksAway || flow.movesOn)
    }
}

private struct Screen<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View { VStack(alignment: .leading, spacing: 0) { content } }
}

enum PhoneWords {
    static let works = "Your iPhone just reached your Mac."
    static let nothing = "Nothing has arrived yet. If your iPhone asks, tap Allow. It needs this Mac’s Apple Account and iCloud Drive on."

    static let newKey = "Do this if someone else could have your key. The old one stops working right away. Your iPhone gets the new one through iCloud, so remove a lost iPhone from your Apple Account first."
    static let newKeyMade = "The old key stopped working. Your iPhone gets the new one through iCloud, which can take a minute."

    static func short(_ part: SetupFlow.PhonePart) -> String {
        switch part {
        case .add: "Add Wake Mac"
        case .automate: "Turn on Automation"
        case .press: "Press it once"
        }
    }

    static func long(_ part: SetupFlow.PhonePart) -> String {
        switch part {
        case .add: "Scan this with your iPhone to add Wake Mac."
        case .automate: "Turn on its Automation switch. Then opening Claude or ChatGPT wakes your Mac too."
        case .press: "Put Wake Mac on your Home Screen and press it once."
        }
    }

    static func details(_ part: SetupFlow.PhonePart) -> [String] {
        part == .automate ? ["Don’t want that for a while? Turn the same switch off. Wake Mac still works.",
                             "No switch? It needs iOS 27. Wake Mac works without it."] : []
    }
}

/// One of the three things to do on the iPhone. Only the one to do now says more than its name. A click goes back or ahead.
private struct PhonePartRow: View {
    let part: SetupFlow.PhonePart
    let now: SetupFlow.PhonePart
    let works: Bool
    /// Shown once nothing has arrived for a while.
    let silence: String?
    let show: () -> Void

    @Environment(\.colorScheme) private var scheme

    private var isNow: Bool { part == now }
    private var done: Bool { isNow && works }
    private var text: String {
        guard isNow else { return PhoneWords.short(part) }
        return done ? PhoneWords.works : PhoneWords.long(part)
    }
    private var details: [String] {
        guard isNow, !works else { return [] }
        return part == .press ? [silence].compactMap { $0 } : PhoneWords.details(part)
    }

    var body: some View {
        let sky = Sky(scheme), width = 262.0        // the open laptop is close
        Button(action: show) {
            HStack(alignment: .top, spacing: 12) {
                ZStack {
                    Circle().fill(done ? Brand.pink : sky.text)
                    Circle().stroke(.black, lineWidth: 4).padding(-2).opacity(done ? 1 : 0)
                    Path(svg: "M3 9.5L7.4 14L15 4.5").stroke(.black, style: .init(lineWidth: 3.6, lineCap: .round, lineJoin: .round))
                        .frame(width: 18, height: 18).opacity(done ? 1 : 0)
                    Text("\(part.rawValue + 1)").font(.fat(18, 900)).foregroundStyle(sky.back).opacity(done ? 0 : 1)
                }
                .frame(width: 34, height: 34)
                VStack(alignment: .leading, spacing: 5) {
                    Lines(text, 17, 700, line: 21.4, width: width, most: 1.06)
                    ForEach(details, id: \.self) { Lines($0, 14, 600, line: 18, width: width, most: details.count > 1 ? 1.06 : 1.12) }
                }
                .id([text] + details)
                .transition(.opacity)
                .fixedSize()
                .frame(minHeight: 34)
            }
            .opacity(isNow ? 1 : 0.6)
            .contentShape(Rectangle())
        }
        .buttonStyle(Bare())
        .disabled(isNow || works)       // `focusable` would make every row two stops for Tab
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(part.rawValue + 1). \(([text] + details).joined(separator: " "))")
        .accessibilityAddTraits(isNow ? .isSelected : .isButton)
        .accessibilityAction { if !isNow, !works { show() } }
    }
}

/// Only the label. macOS's plain style dims it whenever nothing can be pressed.
private struct Bare: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { configuration.label }
}

/// New words slide in from the right, one line after the other.
private struct Arriving: ViewModifier {
    /// The old words are gone after 0.16 seconds.
    private let wait: Double, motion: Animation
    init(_ place: Int) { wait = 0.27 + 0.07 * Double(place); motion = .timingCurve(0.2, 1.25, 0.4, 1, duration: 0.5) }
    /// The lines of the last page, each with its picture.
    init(at wait: Double) { self.wait = wait; motion = LastPage.spring }

    @Environment(\.accessibilityReduceMotion) private var still
    @Environment(\.settled) private var settled
    @State private var here = false

    func body(content: Content) -> some View {
        content
            .offset(x: here || settled || still ? 0 : 34)
            .opacity(here || settled ? 1 : 0)
            .onAppear {
                withAnimation(still ? .easeInOut(duration: 0.2).delay(0.15) : motion.delay(wait)) { here = true }
            }
    }
}

private struct SettledKey: EnvironmentKey { static let defaultValue = false }
private extension EnvironmentValues {
    var settled: Bool { get { self[SettledKey.self] } set { self[SettledKey.self] = newValue } }
}
