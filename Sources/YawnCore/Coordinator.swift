import Foundation
import Observation

/// The time, and a way to wait. Tests use a fake one.
public protocol TimeKeeping: Sendable {
    /// What the clock says. It can be corrected at any moment, so nothing here measures time with it.
    var now: Date { get }
    /// Seconds that ignore such corrections. Time asleep counts, as in the helper: a limit may come early, never late.
    var steady: Double { get }
    /// Seconds this Mac has spent asleep since it started up. Growing means it really slept.
    var timeAsleep: Double { get }
    func sleep(_ seconds: Double) async throws
}

public struct SystemClock: TimeKeeping {
    public init() {}
    public var now: Date { Date() }
    public var steady: Double { Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1e9 }
    /// The first clock keeps counting during sleep, the second doesn't.
    public var timeAsleep: Double { steady - Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9 }
    /// The continuous clock also counts time spent asleep, so an overdue wait ends as soon as the Mac wakes.
    public func sleep(_ seconds: Double) async throws {
        try await Task.sleep(for: .seconds(seconds), tolerance: .seconds(0.5), clock: .continuous)
    }
}

/// Ties the app together: listens to the agents, the iPhone and the Mac, asks `decide`, and acts on the answer.
///
/// It runs on the main actor on purpose. If the app hangs, the renewals stop and the blocker restores normal sleep.
@MainActor @Observable public final class Coordinator {
    public private(set) var status = YawnStatus()
    /// Runs after every change of `status`.
    @ObservationIgnored public var statusChanged: () -> Void = {}

    /// Whether a genuine message from the iPhone has ever arrived.
    public var heardFromPhone: Bool { saved.heardFromPhone }

    /// After pairing with new keys, only a new message counts.
    public func forgetPhone() { saved.heardFromPhone = false }
    /// When a press last arrived since Yawn was opened.
    public private(set) var lastPress: Date?
    /// When the iPhone last did that without a press, as far as it says.
    public private(set) var lastAutomation: Date?

    /// A new Wake Mac was made. The next press by hand that setup waits for is its first one, and opens the list of automations on
    /// the iPhone.
    public func madeWakeMac() { saved.awaitsFirstPress = true }
    /// Anybody else only wants to hear that the Mac is awake.
    @ObservationIgnored public var setupWaitsForPress: () -> Bool = { true }
    @ObservationIgnored private var firstPress: Date?
    /// Wake Mac may be on another iPhone from now on, which perhaps doesn't say when somebody taps it.
    public func addedWakeMac() { saved.saysTaps = false }
    /// Whether opening an app on the iPhone can wake this Mac. Before macOS 27, the Wake Mac it makes can't do that.
    @ObservationIgnored public var appsWakeIt = true
    /// Whether the last press by hand was such a first one.
    public private(set) var lastWasFirst = false

    /// Whether setup made the iPhone's first keys. Until a press arrives, they are only good for setting it up.
    public var madePhoneKeys: Bool {
        get { saved.madePhoneKeys }
        set { saved.madePhoneKeys = newValue }
    }

    /// Whether opening at login was already turned on once. After that it is the user's choice, so Yawn leaves it alone.
    public var loginItemWasSet: Bool {
        get { saved.loginItemWasSet }
        set { saved.loginItemWasSet = newValue }
    }

    /// The Mac on which Yawn last saw itself open at login. Nil if it was switched off since.
    public var loginItemMac: String? {
        get { saved.loginItemMac }
        set { saved.loginItemMac = newValue }
    }

    /// Whether the user pressed the button on setup's first screen while that said what Yawn sends. Nothing is sent before.
    public var setupWasBegun: Bool {
        get { saved.setupWasBegun }
        set { saved.setupWasBegun = newValue }
    }

    /// Whether the user has read that something other than Yawn turned sleep off.
    public var knowsSleepIsOff: Bool {
        get { saved.knowsSleepIsOff }
        set { saved.knowsSleepIsOff = newValue }
    }

    /// The day this Mac was last counted, in days since 1970 in UTC. Only nil if it surely never was.
    public var lastCounted: Int? {
        get { saved.lastCounted }
        set { saved.lastCounted = newValue }
    }

    /// Whether the last change reached the disk.
    public var isSaved: Bool { problems[.saving] == nil }

    /// Whether the user reached the end of setup, perhaps after skipping steps.
    public var setupWasFinished: Bool {
        get { saved.setupWasFinished }
        set { saved.setupWasFinished = newValue }
    }

    /// The setup steps that were done at some time, by name. If one of these stops working the user wants to know.
    public var stepsThatWorked: Set<String> {
        get { saved.stepsThatWorked }
        set { saved.stepsThatWorked = newValue }
    }

    public var settings: YawnSettings {
        get { saved.settings }
        set {
            let old = saved.settings
            saved.settings = newValue
            if old.wakesFromPhone != newValue.wakesFromPhone { switchPhone() }
            recheck()
        }
    }

    /// A helper before version 6 stops at `serious` whatever the user chose.
    public var helperStopsAtHot = false { didSet { if helperStopsAtHot != oldValue { recheck() } } }
    private var limits: YawnSettings {
        var limits = settings
        if helperStopsAtHot { limits.stopsAtHot = true }
        // Whoever woke the closed Mac reads the answer on the iPhone too, and nothing arrives here meanwhile.
        if let used = phoneSeen.values.max(), clock.steady - used < Self.longestAway {
            limits.graceMinutes = saved.wokenBy.reduce(limits.graceMinutes) { max($0, settings.minutes(after: $1)) }
        }
        return limits
    }

    // Everything it listens to and controls.
    @ObservationIgnored private let agents: any AgentMonitoring
    @ObservationIgnored private let phone: any PhoneLinking
    @ObservationIgnored private let sensors: any MacSensing
    @ObservationIgnored private let blocker: any SleepBlocking
    @ObservationIgnored private let clock: any TimeKeeping
    @ObservationIgnored private let file: URL
    @ObservationIgnored private let log: @Sendable (String) -> Void

    // What it knows. Times are `clock.steady`, except where they come from outside or are compared with such a date.
    private var saved: Saved { didSet { if saved != oldValue { save() } } }
    @ObservationIgnored private var sessions: [AgentSession] = []
    @ObservationIgnored private var agentsHeard = 0.0       // in `awake` time
    @ObservationIgnored private var clockThen = 0.0         // `clockIs` when the dates in `sessions` were right
    @ObservationIgnored private var mac: MacState?          // nil until the first reading, or if readings stop
    @ObservationIgnored private var phoneSeen: [PhoneWay: Double] = [:]
    @ObservationIgnored private var wasOnline = false       // stays false if the iPhone part isn't set up
    @ObservationIgnored private var offlineSince: Double?
    @ObservationIgnored private var problems: [Part: String] = [:]

    // What it is doing.
    @ObservationIgnored private var held = false            // a block may be in place
    @ObservationIgnored private var midHold = false         // so sleeping now would be in the middle of one
    /// When it last began to hold a Mac that nobody sat at, in `awake` time. macOS may already have been falling asleep.
    @ObservationIgnored private var heldAlone: Double?
    /// The last check before the Mac slept in the middle of a hold. That ends the hold: a Mac that was put to sleep must
    /// not stay awake in a bag because an agent never finished. It holds again once someone is back at the Mac, or
    /// uses the iPhone.
    @ObservationIgnored private var sleptAnyway: Double?
    /// When macOS was last asked to sleep, until something holds the Mac awake again.
    @ObservationIgnored private var askedToSleep: (at: Double, asleep: Double)?
    /// Before this, the Mac may still fall asleep although it is held awake.
    @ObservationIgnored private var sureAt = -Double.infinity
    @ObservationIgnored private var lastCheck = -Double.infinity
    /// The last check before the Mac last slept, if it did since Yawn was opened.
    @ObservationIgnored private var lastSlept: Double?
    @ObservationIgnored private var screenOn: Double?       // since when
    @ObservationIgnored private var asleepAtLastCheck = 0.0
    @ObservationIgnored private var lidWasOpen = false      // at the last check
    @ObservationIgnored private var releasedAt: Double?
    @ObservationIgnored private var releaseConfirmed = true
    @ObservationIgnored private var failingSince: Double?   // holding
    @ObservationIgnored private var releaseFailures = 0
    /// Holding doesn't work, so the Mac may sleep. It is tried again once a minute, and as soon as the lid, the charger,
    /// the iPhone or the user changes something. If the Mac did sleep, only such a change starts it again.
    @ObservationIgnored private var gaveUp = false
    /// Since when the blocker says no to holding because of its own limits. Nil if it gave another answer since.
    @ObservationIgnored private var refusedSince: Double?
    @ObservationIgnored private var refusedFor: SleepReason?        // nil if nobody knows
    @ObservationIgnored private var lastTry = -Double.infinity
    @ObservationIgnored private var asleepAtLastTry = 0.0
    @ObservationIgnored private var tryAgain = false
    /// How often in a row the blocker answered after a problem, while nothing needs it. Once may be luck.
    @ObservationIgnored private var goodAnswers = 0
    @ObservationIgnored private var nextLook = -Double.infinity
    /// The safety limit that let the Mac sleep. It sticks while the lid stays closed. Otherwise a Mac that cooled
    /// down, or gained 1% while asleep, would start again by itself and go round in circles.
    @ObservationIgnored private var stopped: SleepReason?
    @ObservationIgnored private var quitting = false
    /// What Claude Code has planned, as far as the Mac should be awake for it.
    @ObservationIgnored private var plans = Plans()
    @ObservationIgnored private lazy var timedWake = TimedWakeKeeper(blocker: blocker, clock: clock)
    @ObservationIgnored private var mayAskForSleep = true

    /// The latest start or stop of the iPhone part. Each one waits for the one before.
    @ObservationIgnored private var phoneSwitch: Task<Void, Never>?
    @ObservationIgnored private var listeners: [Task<Void, Never>] = []
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var changed = false
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var sleeper: Task<Void, Never>?
    /// The wait before the release, while the connection is tested.
    @ObservationIgnored private var phoneCheck: Task<Void, Never>?
    /// While the Mac is being sent to sleep: how long it had slept until then, and why the sleep before.
    @ObservationIgnored private var leaving: (asleep: Double, lastSleep: SleepReason?, cutOff: Saved.CutOff?)?
    @ObservationIgnored private var activity: (any NSObjectProtocol)?

    /// The blocker needs a renewal every 10 s.
    private static let renewal = 8.0
    /// macOS restarts a crashed helper after about 10 s, so a shorter gap is no reason to let the Mac sleep.
    private static let longestOutage = 30.0
    private static let retry = 60.0
    /// Longer than macOS needs to restart a helper that keeps crashing.
    private static let secondLook = 10.0
    /// How long the battery and heat known here may be behind what the blocker reads.
    private static let newsIsLate = 90.0
    /// The blocker refuses at this many percent.
    private static let empty = 10
    /// Time awake without a sign of life from whatever watches the agents. Then its last news counts no more, or a stuck
    /// "working" would keep a closed Mac awake for good.
    private static let longestSilence = 600.0
    private static let blind = "Yawn can't see your agents any more. Reopen Yawn."
    /// macOS may take up to 30 s to fall asleep, because it waits for slow apps.
    private static let timeToFallAsleep = 40.0
    /// Once macOS has begun to fall asleep, a new hold may come too late to stop it. After this long it usually did.
    private static let timeToBeSure = 5.0
    /// On battery with the lid closed, there is no point in waiting longer for an iPhone that can't get through.
    private static let longestOffline = 300.0
    /// After this long without the iPhone, nobody is reading there any more. An agent that starts again by itself every few minutes
    /// would otherwise keep the closed Mac awake for good.
    private static let longestAway = 3 * 3600.0
    /// A dead connection is found after 4 s, and usually repaired in the next one. Not longer, because the last renewal may
    /// be 8 s ago, and the blocker's own limit is 15 s.
    private static let timeToCheckPhone = 5.0
    /// Someone who chose 0 minutes still wants the work done. An agent may stop and go on by itself, for example because of a
    /// Stop hook of the user's own, and that only shows after its next step. The menu doesn't count this short time.
    private static let timeToGoOn = 30.0

    public init(agents: any AgentMonitoring, phone: any PhoneLinking, sensors: any MacSensing, blocker: any SleepBlocking,
                clock: any TimeKeeping = SystemClock(), file: URL = Coordinator.defaultFile, log: @escaping @Sendable (String) -> Void = { _ in }) {
        self.agents = agents; self.phone = phone; self.sensors = sensors; self.blocker = blocker
        self.clock = clock; self.file = file; self.log = log
        // A file that is there but can't be read counts as damaged.
        let data = try? Data(contentsOf: file)
        var saved = data == nil && !FileManager.default.fileExists(atPath: file.path) ? Saved() : Saved(data ?? Data())
        // The Mac slept or restarted while Yawn wasn't there. Why it slept the time before is old news.
        if abs(clock.timeAsleep - saved.asleep) > 1 { saved.lastSleep = nil; saved.cutOff = nil; saved.wokenBy = [] }
        self.saved = saved
        status.lastSleep = saved.lastSleep
    }

    /// Call once.
    public func start() async {
        log("opened")
        noted.at = clock.steady; noted.asleep = clock.timeAsleep
        listeners = [
            Task { [agents] in
                for await new in agents.sessions() { agentsChanged(to: new) }
                lost(.agents, Self.blind)
            },
            Task { [sensors] in
                for await new in sensors.states() { macChanged(to: new) }
                lost(.sensors, "Yawn can't read the lid and battery any more. Reopen Yawn.")
            },
            Task { [phone] in
                for await event in phone.events() { heard(event) }
            },
        ]
        if settings.wakesFromPhone {
            // Quitting right after a press must not cut off whoever is about to connect. A turned back clock says nothing.
            phoneSeen = [PhoneWay.tap: saved.pressed, .open: saved.opened].compactMapValues { $0 }.filter { $1 <= clock.now }
                .mapValues { clock.steady - clock.now.timeIntervalSince($0) }
            switchPhone()
        }
        await phoneSwitch?.value
    }

    /// Follows the setting. Off closes the connection and forgets what the iPhone asked for.
    private func switchPhone() {
        guard !listeners.isEmpty, !quitting else { return }
        let isOn = settings.wakesFromPhone
        if !isOn { phoneSeen = [:]; saved.pressed = nil; saved.opened = nil; saved.wokenBy = []; wasOnline = false; offlineSince = nil }
        let answer: @Sendable (PhoneEvent) async -> PhoneReply = { [weak self] event in
            await self?.reply(to: event) ?? PhoneReply(battery: 0, charging: false, agents: [], lastSleep: nil)
        }
        phoneSwitch = Task { [phone, before = phoneSwitch] in
            await before?.value
            if isOn { await phone.start(answer: answer) } else { await phone.stop() }
        }
    }

    /// Checks everything again, for example after the user approved the helper. `blockerWorks` if it was just set up and
    /// answered. While something needs it, only holding the Mac proves that.
    public func recheck(blockerWorks: Bool = false) {
        gaveUp = false
        if blockerWorks { refusedSince = nil }      // it was the one before that said no
        if blockerWorks, holdProblemMayBeOver { problems[.hold] = nil }
        act()
    }

    /// Whatever is planned later counts again.
    public func skipPlannedRuns() {
        saved.skipped = Set(sessions.flatMap(\.runs))
        act()
    }

    /// The user turned on again what kept the closed Mac awake.
    public func sleepIsBack() {
        problems[.sleep] = nil
        refresh()
    }

    /// Call before quitting and wait for it. Gives sleep back to macOS.
    /// False means the blocker never confirmed it, so its own 15 s limit has to do it.
    /// With the lid closed it also asks for sleep, except while the Mac is shutting down.
    @discardableResult public func stop(macIsShuttingDown: Bool = false) async -> Bool {
        quitting = true
        log(macIsShuttingDown ? "quits, macOS wanted that" : "quits")
        mayAskForSleep = !macIsShuttingDown
        listeners.forEach { $0.cancel() }
        timer?.cancel()
        sleeper?.cancel()
        releaseFailures = 0
        if !releaseConfirmed { held = true }    // an earlier release may have failed, so try again
        phoneCheck?.cancel()
        act()
        await worker?.value
        await sleeper?.value
        await phoneSwitch?.value
        await phone.stop()
        return releaseConfirmed
    }

    // MARK: - Something changed

    private func agentsChanged(to new: [AgentSession]) {
        agentsHeard = awake
        // Something planned comes closer, and the blocker hears of its wake again.
        guard new != sessions || problems[.agents] != nil || !plans.isEmpty else { return }
        sessions = new; problems[.agents] = nil
        clockThen = clockIs
        act()
    }

    private func macChanged(to new: MacState) {
        let old = mac
        if new.screenOnSince != old?.screenOnSince { screenOn = new.screenOnSince.map { clock.steady - clock.now.timeIntervalSince($0) } }
        mac = new
        // Somebody is back at the Mac, or the limit is over. The next time is news again, also if nobody used the iPhone meanwhile.
        if new.lidClosedSince == nil, old == nil || old?.lidClosedSince != nil { saved.saidNoStay = false }
        if let old, isAtLimit(old), !isAtLimit(new) { saved.saidNoStay = false }
        if new.lidClosedSince == nil {
            saved.wokenBy = []
            stopSleeper()
            if old?.lidClosedSince != nil { sleptAnyway = nil }
        }
        if (old?.lidClosedSince == nil) != (new.lidClosedSince == nil) || old?.onBattery != new.onBattery
            || old?.screenOnSince != new.screenOnSince { gaveUp = false }
        // The blocker takes this again, and that the battery got too low is no longer true.
        if let old, old.batteryPercent <= Self.empty, new.batteryPercent > Self.empty { gaveUp = false; problems[.hold] = nil }
        if let old, old.lidClosedSince == nil, new.lidClosedSince != nil, !held, case .allowSleep(let reason) = refresh() {
            // macOS sleeps by itself when the lid closes, unless the lid closed just before the block was gone.
            sleeps(because: reason, at: clock.now)
            if let releasedAt, clock.steady - releasedAt < 5 { fallAsleep() }
        }
        act()
    }

    /// Whether the iPhone couldn't keep it awake.
    private func isAtLimit(_ mac: MacState) -> Bool {
        let now = clock.now
        return [.allowSleep(.batteryFloor), .allowSleep(.heat)].contains(decide(sessions: [], phoneSeen: [.tap: now], mac: mac, settings: limits, now: now))
    }

    private func heard(_ event: PhoneEvent) {
        guard settings.wakesFromPhone else { return }   // the last news of a connection that is closing
        switch event {
        case .wake(let date, let byHand):
            if byHand { saved.saysTaps = true }
            phoneUsed(at: date, by: byHand || !saved.saysTaps || !appsWakeIt ? .tap : .open)
            if !byHand { lastAutomation = date; return }
            if saved.awaitsFirstPress, setupWaitsForPress() { saved.awaitsFirstPress = false; firstPress = date }
            lastWasFirst = date == firstPress       // the same press may come twice, see `phoneUsed`
        case .connected(let online): connectionChanged(online)
        }
    }

    /// The same press may come twice: once by itself and once with the question for an answer.
    /// Not every Wake Mac says whether it was tapped, see `PhoneEvent`. Until one has, each wake counts as a tap, or that would
    /// hold for too short.
    private func phoneUsed(at date: Date, by way: PhoneWay) {
        // The iPhone's clock may be a little ahead.
        let age = max(0, clock.now.timeIntervalSince(date)), seen = clock.steady - age
        phoneSeen[way] = max(seen, phoneSeen[way] ?? seen)
        saved.heardFromPhone = true
        if way == .tap { saved.pressed = min(date, clock.now) } else { saved.opened = min(date, clock.now) }
        lastPress = date
        noticeSleep()
        // Once the Mac was let go, using the iPhone may start a new hold, even after a limit.
        if age < settings.minutes(after: way) * 60 {
            if mac == nil || mac?.lidClosedSince != nil { saved.wokenBy.insert(way) }
            sleptAnyway = nil
            if !held { stopped = nil; gaveUp = false }
        }
        if !held, mac?.lidClosedSince != nil, case .allowSleep(let reason) = refresh() {
            // It was asleep, so what sent it there still counts, unless an agent is cut off now.
            let why = whySleep(reason, at: clock.now)
            if why != .agentsDone { saved.lastSleep = why }
            // The iPhone woke the Mac but a limit forbids holding it. macOS should fall asleep again by itself, after
            // the answer went out. If it doesn't, ask.
            if sleeper == nil, reason != .turnedOff { fallAsleep(after: Self.timeToFallAsleep) }
        }
        act()
    }

    /// The lid is open, and the screen turned on since the Mac last slept, if it did since Yawn was opened.
    private var isInUse: Bool { mac != nil && mac?.lidClosedSince == nil && lastSlept.map { (screenOn ?? -.infinity) > $0 } ?? true }

    private func connectionChanged(_ online: Bool) {
        if online { wasOnline = true; offlineSince = nil }
        else if wasOnline { offlineSince = offlineSince ?? clock.steady }
        act()
    }

    private func lost(_ part: Part, _ problem: String) {
        guard !quitting else { return }
        if part == .agents { sessions = [] } else { mac = nil }
        problems[part] = problem
        act()
    }

    private func reply(to event: PhoneEvent) async -> PhoneReply {
        // Right after a wake the news of the battery may still be on its way. Before the press, because a limit that is over
        // would refuse it.
        if !quitting, let new = await sensors.look(), new != mac, !quitting { macChanged(to: new) }
        if !quitting { heard(event) }
        while let worker { await worker.value }     // so it never promises a hold that then fails
        if clock.steady < sureAt, mac?.lidClosedSince != nil {
            let before = clock.timeAsleep, wokenBy = saved.wokenBy
            try? await clock.sleep(sureAt - clock.steady)
            // It did fall asleep, but nobody chose that during the hold. If it is back in time, the press still counts.
            if clock.timeAsleep - before >= 1 {
                noticeSleep(); sleptAnyway = nil
                if mac?.lidClosedSince != nil { saved.wokenBy = wokenBy }
                act()
            }
            while let worker { await worker.value }
        }
        let decision = refresh()
        var reply = PhoneReply(battery: status.mac.batteryPercent, charging: !status.mac.onBattery,
                               agents: status.workingAgents, lastSleep: saved.lastSleep)
        // A press may wake an open Mac for a few seconds only. One in use stays awake by itself.
        reply.awake = isInUse || (decision.isHold && held && failingSince == nil)
        if case .wake(let date, byHand: true) = event, date == firstPress { reply.first = true }
        if reply.awake { saved.saidNoStay = false } else if saved.saidNoStay { reply.again = true } else { saved.saidNoStay = true }
        return reply
    }

    // MARK: - Deciding

    private func noticeSleep() {
        if clock.timeAsleep - asleepAtLastCheck > 1 {
            problems[.sleep] = nil
            if lastCheck > -.infinity { lastSlept = lastCheck; saved.wokenBy = [] }     // not at the first look after opening
            if midHold {
                // At the blocker's own limit it had let go already, and nobody chose that sleep.
                if let limit = whyHoldingFailed() { sleeps(because: limit, at: clock.now + lastCheck - clock.steady, asleep: asleepAtLastCheck) }
                // Nobody chose a sleep that the hold came too late for, so it goes on.
                else if heldAlone.map({ awake - $0 >= Self.timeToBeSure }) ?? true { sleptAnyway = lastCheck }
                midHold = false
            }
            // With the lid open nothing else notes it. The menu would still blame the sleep before this one.
            else if lidWasOpen, !held, case .allowSleep(let reason) = status.decision {
                sleeps(because: reason, at: clock.now + lastCheck - clock.steady, asleep: asleepAtLastCheck)
            }
        }
        lidWasOpen = mac != nil && mac?.lidClosedSince == nil
        asleepAtLastCheck = clock.timeAsleep
        if abs(asleepAtLastCheck - saved.asleep) > 1 { saved.asleep = asleepAtLastCheck }
        lastCheck = clock.steady
    }

    /// Works out what should happen now and updates the screens. Changes nothing on the Mac.
    @discardableResult private func refresh() -> Decision {
        defer { note() }
        let now = clock.now, steady = clock.steady
        func date(_ time: Double) -> Date { now.addingTimeInterval(time - steady) }
        var decision = Decision.allowSleep(quitting ? .turnedOff : .agentsDone)
        plans = Plans()
        if let mac, !quitting {
            noticeSleep()
            if !sessions.isEmpty, awake - agentsHeard >= Self.longestSilence { sessions = []; problems[.agents] = Self.blind }
            // If the clock was set, the dates move with it. Otherwise a wait would end early or start again.
            let moved = clockIs - clockThen
            if abs(moved) > 1 { for i in sessions.indices { sessions[i].since += moved }; clockThen += moved }
            plans = settings.enabled ? Plans(sessions.flatMap(\.runs).filter { !saved.skipped.contains($0) }) : Plans()
            if let slept = sleptAnyway, let screenOn, screenOn > slept { sleptAnyway = nil }
            if mac.lidClosedSince == nil { stopped = nil }
            if !mac.onBattery, stopped == .batteryFloor { stopped = nil }
            if let told = saved.cutOffTold, isOver(told, for: mac) { saved.cutOffTold = nil }

            decision = decide(sessions: sessions, phoneSeen: phoneSeen.mapValues(date), mac: mac, settings: limits, runIsNear: plans.needMac(at: now), now: now)

            if [.hold(.phoneInUse), .hold(.waitingForYou), .hold(.agentEnded)].contains(decision), mac.lidClosedSince != nil, mac.onBattery,
               let offlineSince, steady - max(offlineSince, waitingSince(now)) >= Self.longestOffline {
                decision = .allowSleep(settings.enabled ? .agentsDone : .turnedOff)
            }

            if mac.lidClosedSince != nil {
                switch decision {
                case .allowSleep(let reason) where [.batteryFloor, .heat].contains(reason): stopped = reason
                case .hold: if let stopped { decision = .allowSleep(stopped) }
                case .allowSleep: break
                }
            }
            if decision == .allowSleep(.agentsDone) { sleptAnyway = nil }
            if decision.isHold {
                if sleptAnyway != nil { decision = .allowSleep(.choseSleep) }
                else if gaveUp { decision = .allowSleep(.yawnFailed) }
                else { midHold = true }
            }
        }
        let working = AgentKind.allCases.filter { kind in
            sessions.contains { $0.agent == kind && $0.isBusy }
        }
        var new = YawnStatus(decision: decision, workingAgents: working, mac: mac ?? status.mac, lastSleep: saved.lastSleep,
                             problem: Part.allCases.lazy.compactMap { self.problems[$0] }.first)
        new.questions = sessions.compactMap(\.question)
        // With the lid still closed somebody may use the iPhone, and the work may even be done before anyone is back.
        if let cut = saved.cutOff, mac != nil, mac?.lidClosedSince == nil, clock.timeAsleep - cut.asleep > 1 { new.cutOff = cut.reason }
        if decision == .hold(.phoneInUse) {
            new.phoneWay = phoneSeen.max { $0.value + settings.minutes(after: $0.key) * 60 < $1.value + settings.minutes(after: $1.key) * 60 }?.key
        }
        if [.hold(.waitingForYou), .hold(.agentEnded)].contains(decision) { new.wait = limits.graceMinutes }
        if decision == .hold(.plannedRun) { new.nextRun = plans.next(at: now) }
        else if decision == .allowSleep(.agentsDone), let wake = plans.nextWake(after: now), wake == timedWake.date { new.nextRun = wake + Plans.ahead }
        if new != status { status = new; statusChanged() }
        return decision
    }

    // MARK: - Acting

    /// One change to the block at a time. News that arrives meanwhile is handled right after.
    private func act() {
        if problems[.saving] != nil, !quitting { save() }       // the disk may have room again
        // Nobody who needs the Mac waits for the end of the test, above all not a press.
        if refresh().isHold { phoneCheck?.cancel() }
        changed = true
        guard worker == nil else { return }
        worker = Task {
            while changed {
                changed = false
                let decision = refresh()
                let again = tryAgain && decision == .allowSleep(.yawnFailed)
                tryAgain = false
                // Before the Mac may sleep. That can take a moment, and something may need the Mac by then.
                if !decision.isHold, await setWake(for: decision), refresh().isHold { changed = true; continue }
                if decision.isHold || again { await hold() } else if held { await letGo() }
                if decision.isHold { _ = await setWake(for: decision) }
                if case .allowSleep(let reason) = decision, reason != .yawnFailed, !held { gaveUp = false }
                if shouldLook, clock.steady >= nextLook { await look() }
                refresh()
            }
            worker = nil
            setTimer()
        }
    }

    /// Only runs while there is something to renew or retry. Otherwise nothing ticks.
    private func setTimer() {
        timer?.cancel()
        guard !quitting else { return }
        let retrying = !held && status.decision == .allowSleep(.yawnFailed)
        let usual: Double? = if shouldLook { max(0, nextLook - clock.steady) }
            else if retrying { min(Self.retry, max(0, Self.retry - (clock.steady - lastTry))) }
            else if failingSince != nil && status.decision.isHold { 1.0 }
            else { held ? Self.renewal : isSaved ? nil : Self.retry }
        // It also runs out during sleep, so it is the first thing after a timed wake.
        guard let wait = [usual, plans.nextWake(after: clock.now)?.timeIntervalSince(clock.now)].compactMap({ $0 }).min() else { return }
        let due = clock.steady + wait       // the Mac may fall asleep before the task begins
        timer = Task {
            do { try await clock.sleep(max(0, due - clock.steady)) } catch { return }
            guard !Task.isCancelled else { return }
            if retrying {
                guard clock.timeAsleep - asleepAtLastTry < 1 else { return }
                tryAgain = true
            }
            act()
        }
    }

    /// Whether it had to ask the blocker. A limit or the user's own choice is a reason not to wake the Mac, also a limit that is
    /// over but still sticks: the Mac would only wake to fall asleep again.
    private func setWake(for decision: Decision) async -> Bool {
        if timedWake.wokeTheMac(), !decision.isHold, sleeper == nil { fallAsleep() }     // the lid is checked there
        let isWanted = decision.isHold || decision == .allowSleep(.agentsDone) && stopped == nil
        return await timedWake.set(isWanted ? plans.nextWake(after: clock.now) : nil)
    }

    private var isNeeded: Bool { held || status.decision.isHold || status.decision == .allowSleep(.yawnFailed) }
    /// Nothing needs the blocker, and what went wrong with it isn't known to go on.
    private var holdProblemMayBeOver: Bool { problems[.hold] != nil && !isNeeded && whyHoldingFailed() == nil && !refusedForNoKnownReason }
    /// That the blocker answers says nothing about whether it would hold.
    private var refusedForNoKnownReason: Bool { refusedSince != nil && refusedFor == nil }
    /// A problem is only news while it lasts. Nobody reads it with the lid closed.
    private var shouldLook: Bool {
        !quitting && !isNeeded && mac != nil && mac?.lidClosedSince == nil && (problems[.release] != nil || holdProblemMayBeOver)
    }

    private func look() async {
        if problems[.release] != nil, (try? await blocker.setBlocked(false)) != nil { releaseConfirmed = true; problems[.release] = nil }
        if holdProblemMayBeOver {
            goodAnswers = await [.ready, .outdated].contains(blocker.status()) ? goodAnswers + 1 : 0
            // Meanwhile something may need it again, and then only holding counts.
            if goodAnswers > 1, holdProblemMayBeOver { problems[.hold] = nil }
        }
        nextLook = clock.steady + (goodAnswers == 1 ? Self.secondLook : Self.retry)
    }

    private func hold() async {
        stopSleeper()
        let isNew = !held
        if isNew { heldAlone = isInUse ? nil : awake }
        held = true; releaseConfirmed = false
        // Without this, macOS slows down the timers of an app with no windows, and renewals could come too late.
        activity = activity ?? ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                                     reason: "Keeping the Mac awake")
        do {
            try await blocker.hold(until: limits.heatLimit)
            if let asked = askedToSleep, clock.steady - asked.at < Self.timeToFallAsleep, clock.timeAsleep - asked.asleep < 1 {
                sureAt = clock.steady + Self.timeToBeSure
            }
            askedToSleep = nil
            if gaveUp { gaveUp = false; changed = true }
            // Someone is back and the work goes on, so why the Mac slept is old news. It may have gone on before the lid was opened.
            if isNew || status.decision == .hold(.agentsWorking), mac != nil, mac?.lidClosedSince == nil { saved.lastSleep = nil }
            failingSince = nil; releaseFailures = 0; refusedSince = nil
            problems[.hold] = nil; problems[.release] = nil; problems[.sleep] = nil
        } catch {
            let since = failingSince ?? clock.steady
            failingSince = since
            goodAnswers = 0; nextLook = -.infinity
            let refusedBefore = clock.timeAsleep == asleepAtLastTry ? refusedSince : nil
            refusedSince = nil
            if error as? BlockerError == .refused {
                let since = refusedBefore ?? clock.steady
                gaveUp = true; refusedSince = since
                refusedFor = whyHoldingFailed(near: clock.steady - since < Self.newsIsLate)
                problems[.hold] = switch refusedFor {
                case .heat: "Yawn stopped keeping your Mac awake because it got too hot."
                case .batteryFloor: "Yawn stopped keeping your Mac awake because the battery got too low."
                default: "Yawn stopped keeping your Mac awake because it can't check the battery or heat."
                }
            } else if error as? BlockerError == .notOnScreen {
                gaveUp = true
                problems[.hold] = "Yawn only keeps your Mac awake while your account is the one on screen."
            } else {
                problems[.hold] = "Yawn can't keep your Mac awake, so it sleeps as usual."
                if clock.steady - since >= Self.longestOutage { gaveUp = true }
            }
            guard gaveUp else { return }
            midHold = false     // the Mac may sleep from here on
            lastTry = clock.steady; asleepAtLastTry = clock.timeAsleep
            await letGo()
        }
    }

    private func letGo() async {
        // A Mac that falls asleep on a dead connection can't be woken, so it is tested while the Mac still can't sleep.
        // Meanwhile an agent may go on: sometimes one thing has ended, and the next only begins a moment later.
        if wasOnline || status.decision == .allowSleep(.agentsDone), mac?.lidClosedSince != nil, releaseFailures == 0, !quitting {
            if wasOnline { phone.check() }
            let check = Task {
                _ = try? await clock.sleep(Self.timeToCheckPhone)
                while !Task.isCancelled, status.decision == .allowSleep(.agentsDone), sinceAnAgentStopped < Self.timeToGoOn {
                    try? await blocker.hold(until: limits.heatLimit)
                    _ = try? await clock.sleep(1)
                }
                if !Task.isCancelled { await lookAgain() }
            }
            phoneCheck = check
            await check.value
            phoneCheck = nil
            if refresh().isHold { changed = true; return }
            if check.isCancelled, !quitting {
                // Something needed the Mac and is over already. So the whole wait begins again, with a renewal, as always for a hold.
                try? await blocker.hold(until: limits.heatLimit)
                changed = true
                return
            }
        }
        do {
            try await blocker.setBlocked(false)
            releaseConfirmed = true
            problems[.release] = nil
            // The blocker is back after an outage, so try it once more instead of sleeping in the middle of the work.
            if gaveUp, releaseFailures > 0 { releaseFailures = 0; tryAgain = true; changed = true; return }
        } catch {
            problems[.release] = "Yawn couldn't let your Mac sleep. It should be able to again in about 15 seconds."
            releaseFailures += 1
            if quitting {
                if releaseFailures < 3 { try? await clock.sleep(1); changed = true; return }
            } else if releaseFailures < 5 {
                return  // tried again at the next renewal. After four, the blocker's own 15 s limit has restored sleep.
            }
        }
        let failure = gaveUp ? (refusedSince == nil ? whyHoldingFailed() : refusedFor) : nil
        held = false; midHold = false; failingSince = nil; releaseFailures = 0
        releasedAt = clock.steady
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        // The iPhone or an agent may have asked for the Mac during the release.
        if refresh().isHold { changed = true; return }
        fallAsleep(failure: failure)
        saved.wokenBy = []
    }

    private var sinceAnAgentStopped: Double { sessions.map { abs(clock.now.timeIntervalSince($0.since)) }.min() ?? .infinity }

    /// Waits until somebody has looked at the agents once more. On a busy Mac the news can be many seconds late, so time
    /// alone says nothing. A look that hangs must not keep a Mac awake in a bag, and a limit doesn't wait for it.
    private func lookAgain() async {
        let wait = Task {
            for _ in 1...60 where status.decision == .allowSleep(.agentsDone) {
                try? await blocker.hold(until: limits.heatLimit)
                try await clock.sleep(1)
            }
        }
        Task { if let new = await agents.look() { agentsChanged(to: new) }; wait.cancel() }
        await withTaskCancellationHandler { _ = try? await wait.value } onCancel: { wait.cancel() }
    }

    private var awake: Double { clock.steady - clock.timeAsleep }
    /// Only changes when the clock is set.
    private var clockIs: Double { clock.now.timeIntervalSinceReferenceDate - clock.steady }

    /// A limit is only the reason if it cut off an agent: one that worked, or that Yawn still stayed awake for because
    /// it needed an answer. Otherwise the Mac would have slept soon anyway.
    private func whySleep(_ reason: SleepReason, at time: Date) -> SleepReason {
        guard reason == .batteryFloor || reason == .heat else { return reason }
        let busy = sessions.filter { $0.isBusy || $0.question != nil }
        return decide(sessions: busy, phoneSeen: nil, mac: MacState(), settings: limits, now: time).isHold ? reason : .agentsDone
    }

    /// Notes why the Mac falls asleep now, or did after it had slept for `asleep`.
    private func sleeps(because reason: SleepReason, at time: Date, asleep: Double? = nil) {
        let why = whySleep(reason, at: time)
        saved.lastSleep = why
        let isCutOff = [.batteryFloor, .heat].contains(why) && sessions.contains(where: \.isBusy)
        saved.cutOff = isCutOff && why != saved.cutOffTold ? .init(reason: why, asleep: asleep ?? clock.timeAsleep) : nil
    }

    /// Somebody has read why the Mac slept in the middle of an agent's work.
    public func cutOffWasSeen() {
        if let cut = saved.cutOff { saved.cutOffTold = cut.reason }
        saved.cutOff = nil
        refresh()
    }

    /// Whether the Mac could stay awake again as far as this limit goes.
    private func isOver(_ limit: SleepReason, for mac: MacState) -> Bool {
        limit == .heat ? mac.heat < limits.heatLimit : mac.batteryPercent > (mac.onBattery ? limits.batteryFloor : Self.empty)
    }

    /// Since when an agent has been waiting, in `steady` time. Without internet it still gets its time after a command has
    /// ended, or when only Yawn's server is out of reach, because it may be about to go on by itself.
    private func waitingSince(_ now: Date) -> Double {
        guard settings.enabled, let last = sessions.map(\.since).max() else { return -.infinity }
        return clock.steady - max(0, now.timeIntervalSince(last))
    }

    /// The blocker only says no, so this works out which of its limits it was, if any. It reads the Mac itself and may
    /// have been first to see a change, so at first the limit only has to be `near`.
    private func whyHoldingFailed(near: Bool = false) -> SleepReason? {
        if status.mac.heat >= limits.heatLimit { return .heat }
        if status.mac.batteryPercent <= Self.empty + (near ? 1 : 0) { return .batteryFloor }    // on the charger too
        return near && status.mac.heat.rawValue == limits.heatLimit.rawValue - 1 ? .heat : nil
    }

    /// A Mac whose lid is already closed stays awake after the release until it is asked to sleep. Asking works even
    /// if another app blocks idle sleep. It asks again only if the Mac didn't sleep at all, so it can't put a Mac that
    /// has just woken back to sleep. Stops when the lid opens or a new hold starts. News of the lid can come late, above
    /// all when the lid woke the Mac, so it looks before every try.
    private func fallAsleep(after delay: Double = 0, failure: SleepReason? = nil) {
        stopSleeper()
        guard mac?.lidClosedSince != nil, mayAskForSleep else { return }
        leaving = (clock.timeAsleep, saved.lastSleep, saved.cutOff)
        // A press that a limit refused is as good a reason as an agent it cut off.
        let pressed = phoneSeen.contains { clock.steady - $1 < settings.minutes(after: $0) * 60 }
        if let failure {
            sleeps(because: failure, at: clock.now)
            if pressed { saved.lastSleep = failure }
        } else if delay == 0, case .allowSleep(let reason) = refresh() { sleeps(because: reason, at: clock.now) }
        let before = clock.timeAsleep
        sleeper = Task {
            func stillAwake() -> Bool { !Task.isCancelled && clock.timeAsleep - before < 1 }
            if delay > 0 { try? await clock.sleep(delay) }
            var tries = 0
            while stillAwake() {
                if await sensors.lidIsClosed(), !Task.isCancelled {
                    askedToSleep = (clock.steady, clock.timeAsleep)
                    log("asks for sleep")
                    do { try await blocker.sleepNow() } catch { log("asking for sleep failed") }
                }
                if quitting { return }
                tries += 1
                if gaveUp, !Task.isCancelled { sleeper = nil; return }  // holding is tried again first
                if stillAwake() { try? await clock.sleep(tries < 3 ? Self.timeToFallAsleep : 600) }
                if stillAwake() {
                    problems[.sleep] = YawnStatus.stayedAwake
                    refresh()
                }
            }
            guard !Task.isCancelled else { return }
            problems[.sleep] = nil
            sleeper = nil
            if refresh().isHold { act() }       // macOS woke the Mac, perhaps minutes before a planned run
        }
    }

    private func stopSleeper() {
        sleeper?.cancel()
        sleeper = nil
        // It never slept, for example because the charger was only out for a moment.
        if let leaving, clock.timeAsleep - leaving.asleep < 1 { (saved.lastSleep, saved.cutOff) = (leaving.lastSleep, leaving.cutOff) }
        leaving = nil
    }

    // MARK: - For a report

    /// What the log said last, and when.
    @ObservationIgnored private var noted = (line: "", problem: String?.none, at: 0.0, asleep: 0.0)

    /// One line in the Mac's log whenever something changes that decides about sleep. Afterwards nobody could say otherwise
    /// why a Mac slept or didn't. People may post these lines in an issue, so only words from this file and numbers go in: no
    /// chat, no folder, no name.
    private func note() {
        guard !quitting, mac != nil || status.problem != nil else { return }
        let agents = AgentKind.allCases.compactMap { kind -> String? in
            let busy = sessions.filter { $0.agent == kind && $0.isBusy }
            if busy.isEmpty { return nil }
            // The weakest reason only counts if there is no better one.
            return busy.contains { $0.state == .working && !$0.isGuessed } ? "\(kind.rawValue) works"
                : busy.contains { !$0.isGuessed } ? "\(kind.rawValue) left a command running" : "\(kind.rawValue) seems busy, but says nothing"
        }
        let why = switch status.decision {
        case .hold(let reason): "stays awake (\(reason.rawValue))"
        case .allowSleep(let reason): "may sleep (\(reason.rawValue))"
        }
        let lid = mac.map { $0.lidClosedSince != nil ? "lid closed" : $0.lidIsOpen ? "lid open" : "at a display" } ?? "lid unknown"
        let heat = mac.map { $0.heat >= .serious ? ["hot"] : [] } ?? []
        let line = ([why] + agents + [lid] + heat).joined(separator: ", ")
        guard line != noted.line || status.problem != noted.problem else { return }

        let passed = clock.steady - noted.at, slept = clock.timeAsleep - noted.asleep
        if slept > 1 { log("slept \(Self.minutes(slept)) of the last \(Self.minutes(passed)) minutes") }
        if line != noted.line { log(line + (mac.map { ", \($0.batteryPercent)% \($0.onBattery ? "on battery" : "plugged in")" } ?? "")) }
        if status.problem != noted.problem { log("problem: \(status.problem ?? "none any more")") }
        noted = (line, status.problem, clock.steady, clock.timeAsleep)
    }

    private static func minutes(_ seconds: Double) -> Int { Int((seconds / 60).rounded(.up)) }

    // MARK: - Remembering

    private struct Saved: Codable, Equatable {
        var settings = YawnSettings()
        var lastSleep: SleepReason?
        /// `timeAsleep` when Yawn last looked. It starts again at 0 with the Mac.
        var asleep = 0.0
        /// A limit cut off an agent that worked, and nobody has read that yet. With how long the Mac had slept until then.
        struct CutOff: Codable, Equatable { var reason: SleepReason, asleep: Double }
        var cutOff: CutOff?
        /// The limit somebody has read about. The Mac may fall asleep because of it again and again until it is over, and that is no news.
        var cutOffTold: SleepReason?
        var heardFromPhone = false
        var madePhoneKeys = false
        var awaitsFirstPress = false
        /// The iPhone was told that this Mac can't stay awake, and it hasn't been able to since.
        var saidNoStay = false
        /// When Wake Mac was last tapped, and when Claude or ChatGPT was last opened on the iPhone.
        var pressed: Date?, opened: Date?
        /// What the iPhone did since the closed Mac was last let go or slept.
        var wokenBy: Set<PhoneWay> = []
        /// The Wake Mac in use says when somebody taps it. Then every other wake came from opening an app.
        var saysTaps = false
        /// What the user doesn't want the Mac awake for. An update may restart Yawn before that time comes.
        var skipped: Set<Date> = []
        var loginItemWasSet = false
        var loginItemMac: String?
        var setupWasBegun = false
        var setupWasFinished = false
        var lastCounted: Int?
        var stepsThatWorked: Set<String> = []
        var knowsSleepIsOff = false
        private static let unknownDay = 0

        init() {}

        init(from decoder: any Decoder) throws {
            let saved = try decoder.container(keyedBy: CodingKeys.self)
            settings = try saved.decode(YawnSettings.self, forKey: .settings)       // always there, or the file is damaged
            lastSleep = try? saved.decode(SleepReason.self, forKey: .lastSleep)
            cutOff = try? saved.decode(CutOff.self, forKey: .cutOff)
            cutOffTold = try? saved.decode(SleepReason.self, forKey: .cutOffTold)
            knowsSleepIsOff = (try? saved.decode(Bool.self, forKey: .knowsSleepIsOff)) ?? false
            asleep = (try? saved.decode(Double.self, forKey: .asleep)) ?? 0
            heardFromPhone = (try? saved.decode(Bool.self, forKey: .heardFromPhone)) ?? false
            madePhoneKeys = (try? saved.decode(Bool.self, forKey: .madePhoneKeys)) ?? false
            awaitsFirstPress = (try? saved.decode(Bool.self, forKey: .awaitsFirstPress)) ?? false
            saidNoStay = (try? saved.decode(Bool.self, forKey: .saidNoStay)) ?? false
            pressed = try? saved.decode(Date.self, forKey: .pressed)
            opened = try? saved.decode(Date.self, forKey: .opened)
            wokenBy = (try? saved.decode(Set<PhoneWay>.self, forKey: .wokenBy)) ?? []
            saysTaps = (try? saved.decode(Bool.self, forKey: .saysTaps)) ?? false
            skipped = (try? saved.decode(Set<Date>.self, forKey: .skipped)) ?? []
            setupWasBegun = (try? saved.decode(Bool.self, forKey: .setupWasBegun)) ?? false
            if saved.contains(.lastCounted) { lastCounted = (try? saved.decode(Int.self, forKey: .lastCounted)) ?? Self.unknownDay }
            setupWasFinished = (try? saved.decode(Bool.self, forKey: .setupWasFinished)) ?? false
            stepsThatWorked = (try? saved.decode(Set<String>.self, forKey: .stepsThatWorked)) ?? []
            loginItemWasSet = (try? saved.decode(Bool.self, forKey: .loginItemWasSet)) ?? false
            loginItemMac = try? saved.decode(String.self, forKey: .loginItemMac)
        }

        init(_ data: Data) {
            if let saved = try? JSONDecoder().decode(Saved.self, from: data) { self = saved; return }
            // The file is damaged. Pick out every simple `"name": value` that is still whole.
            let text = String(decoding: data, as: UTF8.self)
            // A switch that can't be read may have been off.
            var whole = Dictionary(uniqueKeysWithValues: ["enabled", "wakesFromPhone", "popsUp", "countsThisMac"].map { ($0, "\"\($0)\":false") })
            whole["stopsAtHot"] = "\"stopsAtHot\":true"      // the careful choice
            for match in text.matches(of: /"(\w+)"\s*:\s*(true|false|-?[0-9]+(?:\.[0-9]+)?|"\w*")\s*[,}]/) {
                whole[String(match.1)] = "\"\(match.1)\":\(match.2)"
            }
            let found = whole.values.joined(separator: ",")
            if let saved = try? JSONDecoder().decode(Saved.self, from: Data("{\(found),\"settings\":{\(found)}}".utf8)) { self = saved }
            if lastCounted == nil { lastCounted = Self.unknownDay }               // or this Mac might count as new again
        }
    }

    public nonisolated static var defaultFile: URL {
        URL.applicationSupportDirectory.appending(path: "Yawn/state.json")
    }

    private func save() {
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(saved).write(to: file, options: .atomic)
            problems[.saving] = nil
        } catch {
            problems[.saving] = "Yawn couldn't save your settings."
        }
    }

    /// What can go wrong, most important first.
    private enum Part: CaseIterable { case sensors, release, hold, sleep, agents, saving }
}

extension YawnStatus {
    static let stayedAwake = "Your Mac stayed awake with the lid closed. Another app may be keeping it awake."
    /// Nothing went wrong, except perhaps that the closed Mac didn't go to sleep.
    public var isFineBesidesSleep: Bool { problem == nil || problem == Self.stayedAwake }
}

private extension Decision {
    var isHold: Bool { if case .hold = self { true } else { false } }
}
