import Foundation

// When Yawn comes out of its menu bar icon to say that someone is waiting, and what it says. How it looks is up to
// the screens. Every time here is in seconds the Mac has been awake since it started up, so sleep and a changed clock
// move nothing.

/// Something an agent can't go on without. A finished turn isn't one. Holds nothing about what it asked.
public struct AgentQuestion: Codable, Equatable, Sendable {
    public var session: String
    public var agent: AgentKind
    /// Also tells a session's next question from this one.
    public var asked: Double
    /// The agent's process, to find the app it runs in.
    public var pid: pid_t?
    public var started: Double?
    public init(session: String, agent: AgentKind, asked: Double, pid: pid_t? = nil, started: Double? = nil) {
        self.session = session; self.agent = agent; self.asked = asked; self.pid = pid; self.started = started
    }
}

/// The app a session runs in: Claude, ChatGPT, or a terminal.
public struct HostApp: Equatable, Sendable {
    public var pid: pid_t
    public var name: String
    public var url: URL
    public init(pid: pid_t, name: String, url: URL) { self.pid = pid; self.name = name; self.url = url }
}

/// What Yawn itself may need after it once worked.
public enum YawnNeed: Equatable, Sendable {
    case password, setup
    /// Yawn's entries are gone from the settings of these agents.
    case connection([AgentKind])
    /// Something else turned sleep off, and it stayed off.
    case sleep
    /// Nothing to do, only news: a limit sent the Mac to sleep in the middle of an agent's work.
    case cutOff(SleepReason)

    /// Whether Yawn's own windows say it too.
    var isInWindows: Bool { if case .cutOff = self { false } else { true } }
}

public enum PopUp: Equatable, Sendable {
    /// Everyone who is waiting. The button opens the first, and stays on it when others join.
    case agents([Asker])
    case yawn(YawnNeed)

    public struct Asker: Equatable, Sendable {
        public var session: String
        public var agent: AgentKind
        /// Nil if macOS can't tell, for example for a session started from another computer.
        public var app: HostApp?
        public init(session: String, agent: AgentKind, app: HostApp?) { self.session = session; self.agent = agent; self.app = app }
    }
}

/// Decides when the pop-up shows, changes and hides. Tell it what happened and when, then read `popUp`, and come back
/// at `nextCheck` if nothing else happens first.
///
/// - A question held back by a locked screen or a closed lid is shown when the person returns, if it is still waiting.
///   They couldn't have seen it, and the agent is still stuck. All of them share one pop-up.
/// - Agents go before Yawn: an agent is stuck now, while Yawn's own problem only matters once the lid closes.
/// - Questions from before Yawn was opened never pop up. That way a restart repeats nothing, and nothing is saved.
public struct PopUpRules: Sendable {
    public enum Event: Sendable {
        /// Everyone who is waiting now, and the app each runs in.
        case questions([AgentQuestion], apps: [String: HostApp])
        case need(YawnNeed?)
        case front(pid_t?)
        case lid(closed: Bool)
        /// Whether the screen is on and unlocked. Counts as no until the first news.
        case screen(visible: Bool)
        case setting(on: Bool)
        case pointer(inside: Bool)
        /// It doesn't go away by itself, for people who need longer to get to it.
        case staysOpen(Bool)
        /// The person closed it, or pressed the button about Yawn itself.
        case closed
        /// There was no room for the one about Yawn itself, so nobody saw it. It comes back later.
        case putOff
        /// The person pressed the button for this app. Whoever waits in another one stays on screen.
        case opened(HostApp)
        case timePassed
    }

    static let stays = 8.0
    /// It doesn't vanish the moment the pointer slips off.
    static let staysAfterPointer = 2.0
    /// Agents ask several things at once, and some get answered by a rule right away. Neither should flicker.
    static let settles = 1.0
    static let sameQuestion = 2.0
    /// Time to look up, and for the app that was in front to come back.
    static let pauseAfterReturn = 2.0
    /// Two pop-ups in a row would feel like nagging, so Yawn's own waits.
    static let pauseBeforeNeed = 30.0

    public private(set) var popUp: PopUp?
    public private(set) var nextCheck: Double?

    private let opened: Double
    private let yawn: pid_t

    // What it knows.
    private var questions: [AgentQuestion] = []
    private var apps: [String: HostApp] = [:]
    private var need: YawnNeed?
    private var front: pid_t?
    private var lidClosed = false, screenVisible = false, turnedOn = true, pointerInside = false, staysOpen = false

    // What it did.
    private var showing: [AgentQuestion] = []
    private var showingNeed = false
    private var until = 0.0, notBefore = 0.0, needNotBefore = 0.0
    /// The last question of each session that needs no pop-up any more.
    private var handled: [String: Double] = [:]
    private var needHandled = false
    var needIsHandled: Bool { needHandled }

    /// `yawn` is Yawn's own process.
    public init(opened: Double, yawn: pid_t) { self.opened = opened; self.yawn = yawn }

    private var isAway: Bool { lidClosed || !screenVisible }

    public mutating func handle(_ event: Event, now: Double) {
        let wasAway = isAway
        switch event {
        case .questions(let new, let apps): questions = new; self.apps = apps
        case .need(let new) where new != need:
            need = new; needHandled = false
            if showingNeed { until = now + Self.stays }     // it says something else now, and that is only said once
        case .need: break
        case .front(let pid): front = pid
        case .lid(let closed): lidClosed = closed
        case .screen(let visible): screenVisible = visible
        case .setting(let on): turnedOn = on
        case .pointer(let inside):
            if pointerInside, !inside { until = max(until, now + Self.staysAfterPointer) }
            pointerInside = inside
        case .staysOpen(let stays):
            if staysOpen, !stays { until = max(until, now + Self.staysAfterPointer) }
            staysOpen = stays
        case .closed:
            finish(now)
            notBefore = max(notBefore, now + Self.settles)      // so the next one doesn't look like the same one again
        case .opened(let app):
            for question in questions where apps[question.session]?.pid == app.pid { markHandled(question) }
            notBefore = max(notBefore, now + Self.settles)
        case .putOff:
            guard showingNeed else { break }
            showingNeed = false
            needNotBefore = now + Self.pauseBeforeNeed
        case .timePassed: break
        }
        if wasAway, !isAway { notBefore = now + Self.pauseAfterReturn }
        update(now)
        popUp = if !showing.isEmpty { .agents(showing.map { .init(session: $0.session, agent: $0.agent, app: apps[$0.session]) }) }
            else if showingNeed, let need { .yawn(need) }
            else { nil }
        if popUp == nil { pointerInside = false }   // it is gone, so the pointer can't leave it any more
        nextCheck = checks().filter { $0 > now }.min()
    }

    private mutating func update(_ now: Double) {
        // Turning the setting on later is no reason to bring up old questions.
        if !turnedOn { questions.forEach { markHandled($0) }; needHandled = true }
        if isAway { showing = []; showingNeed = false; return }
        // The person is already looking at it.
        for question in questions where front != nil && apps[question.session]?.pid == front { markHandled(question) }
        if front == yawn, need?.isInWindows != false { needHandled = true }

        let new = self.new
        if !showing.isEmpty {
            let gone = showing.filter { old in !new.contains { $0.session == old.session } }
            if !gone.isEmpty {
                // An answered question may come back for a moment, when the command it was about has ended.
                gone.forEach { markHandled($0) }
                showing.removeAll { old in gone.contains { $0.session == old.session } }
                until = now + Self.stays    // the others get their full time
            }
            if showing.isEmpty { needNotBefore = now + Self.pauseBeforeNeed }
        }
        // Nothing may change under the pointer, or a click would open the wrong thing.
        if now >= notBefore, !(showingNeed && pointerInside) {
            for question in new where now >= question.asked + Self.settles || showing.contains(where: { $0.session == question.session }) {
                if let i = showing.firstIndex(where: { $0.session == question.session }) {
                    guard question.asked > showing[i].asked + Self.sameQuestion else { continue }
                    showing[i] = question
                } else { showing.append(question) }
                until = now + Self.stays
                showingNeed = false     // comes back later
            }
        }
        if showingNeed, need == nil || needHandled { showingNeed = false }
        if !showing.isEmpty || showingNeed, now >= until, !pointerInside, !staysOpen { finish(now) }
        if canShowNeed, now >= max(notBefore, needNotBefore) { showingNeed = true; until = now + Self.stays }
    }

    /// Whatever is on screen has been seen.
    private mutating func finish(_ now: Double) {
        let sessions = Set(showing.map(\.session))
        for question in questions where sessions.contains(question.session) { markHandled(question) }
        if !showing.isEmpty { needNotBefore = now + Self.pauseBeforeNeed }
        if showingNeed { needHandled = true; needNotBefore = now + Self.pauseBeforeNeed }
        showing = []; showingNeed = false
    }

    private mutating func markHandled(_ question: AgentQuestion) {
        handled[question.session] = max(question.asked, handled[question.session] ?? 0)
    }

    /// The questions that still deserve a pop-up, longest waiting first.
    private var new: [AgentQuestion] {
        questions.filter { question in
            question.asked > opened && handled[question.session].map { question.asked > $0 + Self.sameQuestion } ?? true
        }.sorted { ($0.asked, $0.session) < ($1.asked, $1.session) }
    }

    private var canShowNeed: Bool { !isAway && need != nil && !needHandled && !showingNeed && showing.isEmpty && new.isEmpty }

    /// When time alone may change something.
    private func checks() -> [Double] {
        if isAway { return [] }
        var checks = new.flatMap { [$0.asked + Self.settles, notBefore] }
        if popUp != nil, !pointerInside, !staysOpen { checks.append(until) }
        if canShowNeed { checks.append(max(notBefore, needNotBefore)) }
        return checks
    }
}
