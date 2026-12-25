import Foundation

// How Yawn's pieces talk to each other. Every other target depends on this file, so change it first.

public enum AgentKind: String, Codable, CaseIterable, Sendable { case claude, codex }

/// One Claude Code or Codex conversation on this Mac.
public struct AgentSession: Codable, Equatable, Sendable, Identifiable {
    public enum State: String, Codable, Sendable { case working, waitingForUser }
    public var id: String
    public var agent: AgentKind
    public var state: State
    /// When it entered this state. For `waitingForUser` the grace period counts from here.
    public var since: Date
    /// Commands it started that are still running. More than zero counts as working.
    public var runningCommands: Int
    /// Set while it can't go on without an answer.
    public var question: AgentQuestion?
    /// Its program or chat is gone, and only the usual wait after it is left. Nobody can answer it any more.
    public var hasEnded: Bool
    /// When it goes on by itself, for example with `/loop` or after a used-up limit. Only Claude says.
    public var runs: [Date]
    public init(id: String, agent: AgentKind, state: State, since: Date, runningCommands: Int = 0, question: AgentQuestion? = nil,
                hasEnded: Bool = false, runs: [Date] = []) {
        self.id = id; self.agent = agent; self.state = state; self.since = since; self.runningCommands = runningCommands
        self.question = question; self.hasEnded = hasEnded; self.runs = runs
    }
}

/// Watches both agents. Ended or dead sessions disappear from the list.
public protocol AgentMonitoring: Sendable {
    /// While an agent is working, repeats the list at least once a minute, as a sign of life.
    func sessions() -> AsyncStream<[AgentSession]>
    /// Looks now, from the beginning. Nil if there is nothing to add to `sessions`.
    func look() async -> [AgentSession]?
}

extension AgentMonitoring {
    public func look() async -> [AgentSession]? { nil }
}

extension AgentSession {
    /// The id for all of an agent's programs that send no events, judged by how busy they are.
    public static func guess(_ agent: AgentKind) -> String { "\(agent.rawValue)-processes" }
    var isGuessed: Bool { id == Self.guess(agent) }
    /// It works, or a command it started still runs.
    public var isBusy: Bool { state == .working || runningCommands > 0 }
}

public enum HookStatus: Equatable, Sendable {
    case agentMissing, notInstalled, outdated, installed
    /// Codex asks the user to review and trust new hooks once.
    case needsTrust
    /// Everything is in place, but the agent works without ever telling Yawn.
    case silent
}

/// Adds Yawn's hooks to an agent's settings without touching anything else in them.
public protocol HookInstalling: Sendable {
    func status(of agent: AgentKind) -> HookStatus
    func install(for agent: AgentKind) throws
    func uninstall(for agent: AgentKind) throws
    /// Call once at launch. Brings hooks from an older Yawn up to date, and adds none. It may run Codex for a moment,
    /// like `install` and `uninstall`, so never call these on the main thread.
    func refresh()
}

public enum BlockerStatus: Equatable, Sendable {
    case ready
    case notInstalled
    /// From an earlier Yawn. It still works, and `prepare` replaces it.
    case outdated
    case unavailable(String)
}

public enum BlockerError: Error, Equatable {
    /// The blocker works, but its own safety limits forbid holding the Mac awake now.
    case refused
    /// The blocker only listens to the user on screen, and someone switched to another user or the login window.
    case notOnScreen
    /// The user said no when macOS asked for permission. That means "not now" and isn't a failure.
    case cancelled
}

/// Keeps the Mac awake with the lid closed. Normal sleep must come back within 30 s if Yawn dies or hangs.
public protocol SleepBlocking: Sendable {
    func status() async -> BlockerStatus
    /// Asks for whatever approval is needed. Safe to call again.
    func prepare() async throws
    /// Call again at least every 10 s while true: that is also the "still here" signal.
    /// Throws `BlockerError.refused` if it won't hold for safety, and `notOnScreen` if another user is on screen.
    func setBlocked(_ blocked: Bool) async throws
    /// `setBlocked(true)`, but it refuses from this heat on. Only `serious` and `critical` count, and at `critical` it always refuses.
    func hold(until heat: Heat) async throws
    /// Real Apple sleep, for when the lid is already closed and the block was released.
    func sleepNow() async throws
    /// Wakes the Mac once at this time, or no more. Say it again now and then, because it ends with this Yawn and with the
    /// blocker. Fails if the time is more than 8 days away.
    func setWake(_ date: Date?) async throws
}

extension SleepBlocking {
    public func hold(until heat: Heat) async throws { try await setBlocked(true) }
    public func setWake(_ date: Date?) async throws {}
}

public enum Heat: Int, Codable, Comparable, Sendable {
    case normal, warm, serious, critical
    public static func < (a: Heat, b: Heat) -> Bool { a.rawValue < b.rawValue }
}

public struct MacState: Equatable, Sendable {
    /// Nil too at a desk with an external display, whatever the lid does.
    public var lidClosedSince: Date?
    /// There is a lid, and closing it now puts this Mac to sleep as usual. With an external display it goes on.
    public var lidIsOpen: Bool
    public var onBattery: Bool
    public var batteryPercent: Int
    public var heat: Heat
    /// When the screen last turned on, which means someone is at the Mac. It stays off when the Mac wakes by itself.
    public var screenOnSince: Date?
    public init(lidClosedSince: Date? = nil, lidIsOpen: Bool = true, onBattery: Bool = false, batteryPercent: Int = 100, heat: Heat = .normal,
                screenOnSince: Date? = nil) {
        self.lidClosedSince = lidClosedSince; self.lidIsOpen = lidIsOpen; self.onBattery = onBattery; self.batteryPercent = batteryPercent
        self.heat = heat; self.screenOnSince = screenOnSince
    }
}

public struct YawnSettings: Codable, Equatable, Sendable {
    /// Whether agents keep the Mac awake. The iPhone does either way.
    public var enabled = true
    public var batteryFloor = 20
    /// More careful than usual. At `critical` the Mac is always let go.
    public var stopsAtHot = false
    /// `serious` or `critical`.
    public var heatLimit: Heat {
        get { stopsAtHot ? .serious : .critical }
        set { stopsAtHot = newValue < .critical }
    }
    public var graceMinutes = 5.0
    /// How long a tap on Wake Mac keeps the Mac awake by itself. Somebody may read or write on the iPhone the whole time, and
    /// nothing tells Yawn.
    public var tapMinutes = 15.0
    /// The same after opening Claude or ChatGPT there. People also do that for something else.
    public var openMinutes = 5.0
    /// Whether Yawn pops up when an agent needs an answer.
    public var popsUp = true
    /// Whether the iPhone may wake this Mac. Off means there is no connection at all.
    public var wakesFromPhone = true
    /// Whether Yawn sends its version once a day, so that this Mac is counted. See Telemetry.swift.
    public var countsThisMac = true
    public init() {}
}

extension YawnSettings {
    /// What `countsThisMac` was called before.
    private enum OldKeys: CodingKey { case sharesModel }

    /// Keeps every setting it can read. A missing, broken or impossible one gets its usual value.
    public init(from decoder: any Decoder) throws {
        self.init()
        let saved = try decoder.container(keyedBy: CodingKeys.self)
        func read<Value: Decodable & Comparable>(_ key: CodingKeys, _ allowed: ClosedRange<Value>, or usual: Value) -> Value {
            guard let value = try? saved.decode(Value.self, forKey: key), allowed.contains(value) else { return usual }
            return value
        }
        // If the switch is there but can't be read, off is the safe guess: the Mac then sleeps as usual.
        if saved.contains(.enabled) { enabled = (try? saved.decode(Bool.self, forKey: .enabled)) ?? false }
        // Never connect to a server against someone's wish.
        if saved.contains(.wakesFromPhone) { wakesFromPhone = (try? saved.decode(Bool.self, forKey: .wakesFromPhone)) ?? false }
        if saved.contains(.countsThisMac) { countsThisMac = (try? saved.decode(Bool.self, forKey: .countsThisMac)) ?? false }
        else if let old = try? decoder.container(keyedBy: OldKeys.self), old.contains(.sharesModel) {
            countsThisMac = (try? old.decode(Bool.self, forKey: .sharesModel)) ?? false
        }
        if saved.contains(.popsUp) { popsUp = (try? saved.decode(Bool.self, forKey: .popsUp)) ?? false }
        batteryFloor = read(.batteryFloor, 1...100, or: batteryFloor)
        if saved.contains(.stopsAtHot) { stopsAtHot = (try? saved.decode(Bool.self, forKey: .stopsAtHot)) ?? true }
        graceMinutes = read(.graceMinutes, 0...120, or: graceMinutes)
        tapMinutes = read(.tapMinutes, 0...120, or: tapMinutes)         // `phoneMinutes` from before was nobody's choice
        openMinutes = read(.openMinutes, 0...120, or: openMinutes)
    }
}

/// How the iPhone woke this Mac: somebody tapped Wake Mac, or opened Claude or ChatGPT.
public enum PhoneWay: String, Codable, CaseIterable, Sendable { case tap, open }

extension YawnSettings {
    public func minutes(after way: PhoneWay) -> Double { way == .tap ? tapMinutes : openMinutes }
}

public enum HoldReason: String, Codable, Sendable {
    case agentsWorking, waitingForYou, phoneInUse
    /// The same wait as `waitingForYou`, after an agent that is gone.
    case agentEnded
    /// Claude Code goes on within minutes, for example with `/loop` or because a used-up limit ends.
    case plannedRun
}
public enum SleepReason: String, Codable, Sendable {
    case agentsDone, batteryFloor, heat
    /// Agents don't keep this Mac awake, because the user doesn't want that. Also while Yawn quits.
    case turnedOff
    /// Yawn couldn't hold the Mac awake.
    case yawnFailed
    /// The Mac slept while Yawn was holding it, usually because the user chose Sleep.
    case choseSleep
}

public enum Decision: Equatable, Sendable {
    case hold(HoldReason)
    case allowSleep(SleepReason)
}

/// Everything the menu bar shows.
public struct YawnStatus: Equatable, Sendable {
    public var decision: Decision
    public var workingAgents: [AgentKind]
    public var mac: MacState
    /// Why the Mac last went to sleep, if known.
    public var lastSleep: SleepReason?
    /// `batteryFloor` or `heat`, if that sent the Mac to sleep in the middle of an agent's work and nobody has read it yet. Also
    /// while the agent already goes on.
    public var cutOff: SleepReason?
    /// A short problem the user should know about, or nil.
    public var problem: String?
    /// What agents are waiting for.
    public var questions: [AgentQuestion] = []
    /// When Claude Code goes on by itself. Only if the Mac stays awake or surely wakes for that.
    public var nextRun: Date?
    /// What the iPhone did that keeps the Mac awake for longest. Only with `phoneInUse`.
    public var phoneWay: PhoneWay?
    /// How long the Mac waits after an agent stops, in minutes. Only while it does, and longer than usual if the iPhone woke it.
    public var wait: Double?
    public init(decision: Decision = .allowSleep(.agentsDone), workingAgents: [AgentKind] = [], mac: MacState = .init(),
                lastSleep: SleepReason? = nil, problem: String? = nil) {
        self.decision = decision; self.workingAgents = workingAgents; self.mac = mac
        self.lastSleep = lastSleep; self.problem = problem
    }
}

public enum SetupStep: String, Codable, CaseIterable, Sendable, Identifiable {
    case keepAwake, claude, codex, phone
    public var id: String { rawValue }
}

public enum StepState: Equatable, Sendable {
    case waiting, working, done
    /// Something only the user can do, in one short sentence.
    case needsYou(String)
    /// This Mac doesn't have it, so the step is skipped.
    case notNeeded
    case failed(String)
}

public enum Removal: Equatable, Sendable {
    case no, running
    /// Yawn is off this Mac, and the app is in the Trash. One sentence to read: what is left to do on the iPhone, or else
    /// what is true now.
    case done(String)
    /// The same, but something didn't work. What is left for the user to do or to know, one short sentence each.
    case left([String])

    /// Yawn is only still there for its last page.
    public var isOver: Bool { self != .no && self != .running }
}

/// Which Mac the iPhone button wakes, as far as this one can see.
public enum ButtonOwner: Sendable {
    case thisMac, anotherMac
    /// There is no key where the iPhone looks for it: another Mac had the button and removed Yawn, or iCloud Drive is off
    /// here. Only in the second case the iPhone may still find its key.
    case missing
    case unknown
}

/// How far Wake Mac is on its way to the iPhone. Yawn makes it with the key inside, and iCloud brings it to the iPhone.
public enum PhoneShortcut: Equatable, Sendable {
    case making
    /// It is open in Shortcuts on this Mac, and the user has to click Add Shortcut. With `mayReplace`, Yawn may not notice that.
    case open(mayReplace: Bool)
    case added
    /// The other way: the user scans a code, and the iPhone reads the key from iCloud Drive.
    case code
}

/// How sending Wake Mac to the iPhone with AirDrop ended.
public enum PhoneSending: Sendable {
    case sent
    /// The user closed macOS's window, or it didn't work, and macOS has said why.
    case closed
    /// This Mac can't sign the shortcut, or has no AirDrop.
    case notPossible
}

/// Why Yawn stays with the server it has.
public enum ServerProblem: Error, Sendable {
    case notAnAddress
    /// Or something else does.
    case noAnswer
    case offline
    /// Setup shows the iPhone page, which is about the server used now.
    case setupIsOpen
    /// macOS didn't let Yawn save it, or take the old keys away.
    case notSaved
    case diskFull
}

/// Why sleep is still off after the user turned it back on.
public enum SleepTrouble: Sendable {
    /// It worked, but a moment later sleep was off again, and not because of Yawn.
    case offAgain
    case failed
}

/// Why the iPhone couldn't wake this Mac if it slept now.
public enum PhoneTrouble: Sendable {
    case noServer
    /// Connected, but not over IPv4 to port 443. macOS only keeps such a connection during sleep.
    case network
    /// Connected, but through a VPN or a cable. macOS usually only keeps one over Wi-Fi.
    case vpnOrCable
    /// Missing, too old or silent.
    case helper
    /// macOS doesn't keep the connection.
    case macOS
    /// The iPhone's key isn't in iCloud Drive, as far as this Mac can see. The iPhone may still have it.
    case noKey
}

/// What the screens may ask the app to do. The app and the previews each provide one.
@MainActor public protocol YawnControlling: AnyObject {
    var status: YawnStatus { get }
    var settings: YawnSettings { get set }
    /// Whether macOS opens Yawn at login. Always what macOS says, because people can change it in System Settings too.
    var opensAtLogin: Bool { get set }
    /// Whether Yawn installs new versions of itself. Nil if this copy can't.
    var updatesItself: Bool? { get set }
    /// Yawn would install new versions of itself, but this account may not change the app.
    var accountCannotUpdate: Bool { get }
    /// Whether Yawn sends its version once a day, so that this Mac is counted. Nil if this copy never does.
    var countsThisMac: Bool? { get set }
    var steps: [SetupStep: StepState] { get }
    /// Yawn was updated, and its helper needs the password for that too. Until then the old one does the work.
    var helperIsOutdated: Bool { get }
    /// The link behind the iPhone QR code, once there is one.
    var phoneLink: URL? { get }
    /// Nil until the iPhone step has run, unless it was added earlier and only the first press is missing.
    var phoneShortcut: PhoneShortcut? { get }
    /// The user says so. Yawn can't always notice it.
    func shortcutWasAdded()
    /// Whether Yawn itself noticed that, since it was opened. If not, there may only be an older one.
    var sawShortcut: Bool { get }
    /// The next run of the iPhone step opens it in Shortcuts, also if there seems to be one.
    func openShortcutAgain()
    /// If iCloud doesn't bring it: opens macOS's AirDrop window with the same Wake Mac, and waits until that is closed. The
    /// iPhone step goes on meanwhile, and its press counts.
    func sendShortcut() async -> PhoneSending
    /// The next run of the iPhone step uses the code.
    func useCodeForPhone()
    /// Whether the Wake Mac from this Mac still has its automation on the iPhone. An older macOS leaves it out. The shared one
    /// from the code never was on this Mac.
    var sendsAutomation: Bool { get }
    /// When the iPhone's automation last woke this Mac, since Yawn was opened. The Wake Mac that comes with the code and
    /// iPhones before iOS 27 never say that they were pressed instead, so there every press counts.
    var lastPhoneAutomation: Date? { get }
    /// The last press by hand opened the list of automations on the iPhone. Only the first one after Wake Mac was made does.
    var phoneShowsList: Bool { get }
    /// The user's own server, or empty for Yawn's. Nil if this copy can't choose.
    var ownServer: String? { get }
    /// Moves to the server at this address, or with nothing in it back to Yawn's, but only if one answers there. The iPhone
    /// has to be set up again then. Otherwise nothing changes, and this says why.
    func useServer(_ address: String) async -> ServerProblem?
    /// Whether an iPhone is set up: this Mac has its keys, and a press has arrived.
    var phoneIsPaired: Bool { get }
    /// An iPhone was set up and can't wake this Mac any more, because its keys are gone or only count on the Mac before this one.
    var phoneIsLost: Bool { get }
    /// Only while the iPhone may wake this Mac, and only once it has lasted a while. Also before the first press.
    var phoneTrouble: PhoneTrouble? { get }
    /// The same for the menu, where it is large. Another reason only replaces the old one after a while, or the words would
    /// change back and forth while the Mac changes its network. A missing server only counts after ten minutes with a network.
    var steadyPhoneTrouble: PhoneTrouble? { get }
    /// The iPhone button belongs to another Mac, or to an earlier setup of this one. The phone step stops there until
    /// the user agrees to replace that. With `phoneIsPaired`, it was this Mac's before.
    var phoneIsTaken: Bool { get }
    /// The user agreed. Run the phone step again after this.
    func replaceOtherMac()
    /// The next run of the phone step waits for a new press, even if one arrived before. With a `newKey`, the old one stops
    /// working at once.
    func setUpPhoneAgain(newKey: Bool)
    /// For after `setUpPhoneAgain`, when the step is no longer shown.
    func closePhoneStep()
    /// The user pressed "Set up Yawn" on the first screen, which says what Yawn sends.
    func beginSetup()
    func run(_ step: SetupStep) async
    /// The user reached the end of setup, perhaps after skipping steps.
    func finishSetup()
    func openHelp(for step: SetupStep)
    /// Codex is only there as a Terminal command, without the ChatGPT app.
    var codexIsInTerminal: Bool { get }
    /// Claude Code is only there as a Terminal command, without the Claude app.
    var claudeIsInTerminal: Bool { get }
    /// Opens where an agent's app lets the iPhone start work. Yawn can't see whether that is on already.
    func openRemoteControl(for agent: AgentKind)
    /// Sleep is turned off on this Mac, and Yawn didn't do that. Looked up each time.
    var sleepIsOffElsewhere: Bool { get }
    /// The user has read that and wants to leave it like that.
    var knowsSleepIsOff: Bool { get set }
    /// Why sleep is still off after the last `turnSleepBackOn`.
    var sleepTrouble: SleepTrouble? { get }
    /// Asks for the password first if there is no helper yet, or an old one.
    func turnSleepBackOn() async
    var removal: Removal { get }
    /// Whether macOS will ask for the password when Yawn is removed.
    var removingNeedsPassword: Bool { get }
    /// Takes Yawn off this Mac and moves it to the Trash. If the user changes their mind at the password, `removal` goes back
    /// to `no`. Otherwise it ends with one page to read, and then only `quit` is left. A second call only waits for the first.
    func remove() async
    /// The Mac doesn't stay awake or wake for what Claude Code has planned until now.
    func skipPlannedRuns()
    /// Does nothing while Yawn is being removed, because that ends with something to read.
    func quit()
}
