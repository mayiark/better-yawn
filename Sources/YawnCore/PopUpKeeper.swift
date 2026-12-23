import Foundation
import Observation

/// What is on this Mac's screen, and the apps behind it. None of it may ask for a permission.
public protocol Surroundings: Sendable {
    /// The process of the app in front, at once and after every change.
    func frontApps() -> AsyncStream<pid_t?>
    /// Whether someone could see a pop-up: the screen is on, unlocked, and shows this user. At once and after every change.
    func screenVisible() -> AsyncStream<Bool>
    /// The app a session runs in, or nil if macOS can't tell.
    @MainActor func app(of question: AgentQuestion) -> HostApp?
    /// Brings an app to the front. It can't pick a window or tab.
    @MainActor func open(_ app: HostApp)
}

/// Runs `PopUpRules` with the real time, and does what the button says. A screen shows `popUp` and calls the rest.
@MainActor @Observable public final class PopUpKeeper {
    public private(set) var popUp: PopUp?
    /// Opens Yawn's setup, for when Yawn itself needs something. If the pop-up named agents, only for those.
    @ObservationIgnored public var showSetup: ([AgentKind]?) -> Void = { _ in }
    /// The pop-up about Yawn itself was on screen for its full time, or the person closed it or pressed its button.
    @ObservationIgnored public var needWasSeen: (YawnNeed) -> Void = { _ in }

    @ObservationIgnored private let mac: any Surroundings
    @ObservationIgnored private let clock: any TimeKeeping
    @ObservationIgnored private var rules: PopUpRules
    /// Looked up once per question, because it means going through every process.
    @ObservationIgnored private var apps: [String: (question: AgentQuestion, app: HostApp?)] = [:]
    @ObservationIgnored private var listeners: [Task<Void, Never>] = []
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var stopped = false
    @ObservationIgnored private var isUnseen = false

    public init(mac: any Surroundings, clock: any TimeKeeping = SystemClock(), yawn: pid_t = getpid()) {
        self.mac = mac; self.clock = clock
        rules = PopUpRules(opened: clock.awake, yawn: yawn)
    }

    /// Call once.
    public func start() {
        listeners = [
            Task { [weak self, mac] in for await pid in mac.frontApps() { self?.tell(.front(pid)) } },
            Task { [weak self, mac] in for await visible in mac.screenVisible() { self?.tell(.screen(visible: visible)) } },
        ]
    }

    /// For good. Takes away what is on screen, and later news changes nothing.
    public func stop() {
        stopped = true
        listeners.forEach { $0.cancel() }
        timer?.cancel()
        popUp = nil
    }

    /// Call whenever one of these may have changed. The same values again do nothing.
    public func update(questions: [AgentQuestion], need: YawnNeed?, lidClosed: Bool, turnedOn: Bool) {
        apps = Dictionary(questions.map { question in
            if let known = apps[question.session], known.question == question { return (question.session, known) }
            return (question.session, (question, mac.app(of: question)))
        }, uniquingKeysWith: { $1 })
        tell(.lid(closed: lidClosed), .setting(on: turnedOn), .questions(questions, apps: apps.compactMapValues(\.app)), .need(need))
    }

    public func pointer(inside: Bool) { tell(.pointer(inside: inside)) }

    /// Whether it waits until it is closed or answered.
    public func staysOpen(_ stays: Bool) { tell(.staysOpen(stays)) }

    /// Say if nobody saw the pop-up, because something else already told them about it.
    public func close(unseen: Bool = false) {
        isUnseen = unseen
        tell(.closed)
        isUnseen = false
    }

    /// If the one about Yawn itself can't be on screen now.
    public func putOff() { tell(.putOff) }

    /// The button. With one button for each agent, say whose it is. Otherwise it opens the first one's app.
    public func open(_ asker: PopUp.Asker? = nil) {
        switch popUp {
        case .agents(let askers):
            guard let app = (asker ?? askers.first)?.app else { return close() }
            tell(.opened(app))
            mac.open(app)
        case .yawn(let need):
            close()
            if case .connection(let agents) = need { showSetup(agents) } else { showSetup(nil) }
        case nil: break
        }
    }

    private func tell(_ events: PopUpRules.Event...) {
        if stopped { return }
        let before = popUp
        for event in events { rules.handle(event, now: clock.awake) }
        if popUp != rules.popUp { popUp = rules.popUp }
        timer?.cancel()
        // Last, because the answer may be more news.
        defer { if case .yawn(let need) = before, popUp != before, rules.needIsHandled, !isUnseen { needWasSeen(need) } }
        guard let next = rules.nextCheck else { return }
        // If the Mac sleeps meanwhile this ends too early, and then simply waits again.
        timer = Task { [weak self, clock, wait = max(0.05, next - clock.awake)] in
            do { try await clock.sleep(wait) } catch { return }
            if !Task.isCancelled { self?.tell(.timePassed) }
        }
    }
}

private extension TimeKeeping {
    /// Seconds awake since this Mac started up. YawnHook notes the time of a question the same way.
    var awake: Double { steady - timeAsleep }
}
