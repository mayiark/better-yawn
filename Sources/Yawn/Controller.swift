import Foundation
import Observation
import YawnAgents
import YawnCore

/// Everything the app is made of. The real pieces are in Real.swift, the pretend ones in Demo.swift.
struct Pieces {
    var agents: any AgentMonitoring
    var hooks: any HookInstalling
    var installedAgents: @MainActor () -> [AgentKind: AgentForm]
    var sensors: any MacSensing
    var blocker: any RemovableBlocking
    /// Nil until there is a server and a shortcut to use.
    var phone: (link: any PhonePairing, shortcut: URL)?
    /// Without it, there is only Yawn's server.
    var servers: (any ServerChoosing)?
    /// Without it, the iPhone gets Wake Mac with the code.
    var ownShortcut: (any ShortcutMaking)?
    /// Sends a file with AirDrop, and waits until macOS's window for that is closed.
    var airDrop: (@MainActor (URL) async -> PhoneSending)?
    var login: any LoginItem
    /// The version of macOS, without what comes after the point.
    var macOS = Self.macOS
    /// The same every time, and different on every Mac. Nil if nobody knows.
    var thisMac: String?
    /// Nil if this copy can't update itself.
    var updates: (any Updating)?
    /// Sends Yawn's version, and whether that is the first time. False if it surely never left the Mac. Nil if there is
    /// no server for it.
    var sendCount: (@Sendable (_ isFirst: Bool) async -> Bool)?
    /// Whether one of Yawn's windows, its menu or the password window is open.
    var isInUse: @MainActor () -> Bool = { false }
    var clock: any TimeKeeping = SystemClock()
    /// Where it says why the Mac may sleep or not.
    var log: @Sendable (String) -> Void = { _ in }
    /// Holds everything Yawn saves.
    var folder: URL
    var sleepIsOff: @MainActor () -> Bool?
    /// Whether sleep is off because of Yawn, for any user of this Mac. True as well if nobody knows.
    var sleepIsOffForYawn: @MainActor () -> Bool = { true }
    /// Has the helper turn sleep back on, whoever turned it off.
    var allowSleep: @MainActor () async throws -> Void = { throw CancellationError() }
    var open: @MainActor (AgentKind) -> Void
    var openRemoteControl: @MainActor (AgentKind) -> Void = { _ in }
    /// Whether another Yawn is in this one's place now.
    var wasReplaced: @MainActor () -> Bool = { false }
    /// Quits, and opens the Yawn that is in this one's place.
    var reopen: @MainActor () -> Void = {}
    var forgetPreferences: @MainActor () -> Void
    /// Moves Yawn itself to the Trash. Throws if it can't.
    var trashYawn: @MainActor () throws -> Void
    var quit: @MainActor () -> Void
    var surroundings: (any Surroundings)?
    /// Has the helper keep the iPhone link's connection alive during sleep, until the task is cancelled. Says whenever it
    /// knows whether that works.
    typealias KeepReachable = @Sendable (_ tell: @escaping @Sendable (PhoneTrouble?) async -> Void) async -> Void
    var keepPhoneReachable: KeepReachable?
    /// Whether this Mac has a network that leads to the internet.
    var isOnline: @MainActor () -> Bool = { true }

    /// From the system itself, because macOS may tell a program that was built with an older Xcode another number.
    static let macOS: Int = {
        var text = [UInt8](repeating: 0, count: 32), size = text.count
        guard sysctlbyname("kern.osproductversion", &text, &size, nil, 0) == 0 else { return 0 }
        return Int(String(decoding: text.prefix { $0 != UInt8(ascii: ".") && $0 != 0 }, as: UTF8.self)) ?? 0
    }()
}

/// An agent someone only has in the Terminal is approved with other words.
enum AgentForm { case app, command }

/// `prepare` and `uninstall` may show macOS's password window, so they only run after the user pressed a button.
/// Both throw `BlockerError.cancelled` if the user says no there.
protocol RemovableBlocking: SleepBlocking {
    /// Whether `uninstall` would show the password window now.
    var asksBeforeUninstall: Bool { get }
    func uninstall() async throws
}

protocol PhonePairing: PhoneLinking {
    var isPaired: Bool { get }
    /// Throws `PhoneIsTaken` if the iPhone button uses other keys than this Mac's, unless `replacing`.
    func pairIfNeeded(replacing: Bool, newKey: Bool) async throws
    /// Makes the keys for Yawn's own shortcut, without touching iCloud Drive. Answers whether the iPhone also reads them
    /// from there, because the code was used once.
    func makeKeys(new: Bool) async throws -> Bool
    /// Answers whether the iPhone button was this Mac's until now, or nil if nobody knows.
    func unpair() async throws -> Bool?
    /// Answers whether the keys are gone. They stay if a press has arrived.
    func unpairIfUnused() async throws -> Bool
    func owner() async -> ButtonOwner
}

struct PhoneIsTaken: Error {}

/// Which server passes the presses on. In both, nil is Yawn's.
protocol ServerChoosing: Sendable {
    var ownServer: URL? { get }
    /// Throws a `ServerProblem` if no Yawn server answers at that address. Changes nothing.
    func server(at typed: String) async throws -> URL?
    /// The iPhone's keys go too.
    func use(_ server: URL?) async throws
}

/// Makes Wake Mac with this Mac's keys inside. It becomes a file for a moment, and `clean` deletes that.
protocol ShortcutMaking: Sendable {
    /// Opens it in Shortcuts. Answers whether there may be one already, and then `wasAdded` may not notice the new one.
    func add() async throws -> Bool
    func wasAdded() async -> Bool
    /// The same Wake Mac as a new file, for AirDrop. It stays until `delete`.
    func file() async throws -> URL
    func delete(_ file: URL)
    /// Whether the user has any Wake Mac, or nobody knows.
    func isThere() async -> Bool
    func clean()
}

enum LoginItemState { case on, off, turnedOffInSystemSettings }

@MainActor protocol LoginItem {
    var state: LoginItemState { get }
    func turnOn() throws
    func turnOff() throws
    /// Once it was turned off in System Settings, only the user can turn it on, there.
    func openSystemSettings()
}

struct NoPhone: PhoneLinking {
    func events() -> AsyncStream<PhoneEvent> { AsyncStream { $0.finish() } }
    func start(answer: @escaping @Sendable (PhoneEvent) async -> PhoneReply) async {}
    func stop() async {}
    func check() {}
}

/// Answers the screens. It knows nothing about how they look.
@MainActor @Observable final class Controller: YawnControlling {
    private(set) var steps: [SetupStep: StepState] { didSet { stepsChanged(from: oldValue) } }
    @ObservationIgnored let popUps: PopUpKeeper?
    private(set) var helperIsOutdated = false
    private(set) var phoneLink: URL?
    private(set) var phoneShortcut: PhoneShortcut?
    private(set) var sawShortcut = false
    var lastPhoneAutomation: Date? { coordinator.lastAutomation }
    var phoneShowsList: Bool { coordinator.lastWasFirst }
    var sendsAutomation: Bool { pieces.macOS >= 27 }
    private(set) var ownServer: String?
    private(set) var phoneIsPaired = false
    var phoneIsLost: Bool {
        steps[.phone] != .notNeeded && !phoneIsPaired && coordinator.stepsThatWorked.contains(SetupStep.phone.rawValue)
    }
    /// Also before the first press.
    private var hasPhoneKeys = false
    private var keyIsMissing = false
    private(set) var phoneIsTaken = false
    var phoneTrouble: PhoneTrouble? { hasPhoneKeys && !phoneIsTaken && settings.wakesFromPhone ? lastingTrouble ?? (keyIsMissing ? .noKey : nil) : nil }
    private var lastingTrouble: PhoneTrouble?
    var steadyPhoneTrouble: PhoneTrouble? { phoneTrouble == nil ? nil : steadyTrouble }
    private var steadyTrouble: PhoneTrouble?
    var status: YawnStatus { coordinator.status }
    var settings: YawnSettings {
        get { coordinator.settings }
        set {
            if removed { return }       // or the deleted folder would come back
            let phoneSwitched = newValue.wakesFromPhone != settings.wakesFromPhone
            coordinator.settings = newValue
            if phoneSwitched { waitForPhone() }
            updatePopUp()
        }
    }
    var opensAtLogin: Bool {
        get { loginIsOn }
        set {
            if removed { return }
            coordinator.loginItemWasSet = true
            coordinator.loginItemMac = nil
            do { if newValue { try pieces.login.turnOn() } else { try pieces.login.turnOff() } } catch {}
            readLoginItem()     // if macOS said no, the switch goes back
            if newValue, pieces.login.state == .turnedOffInSystemSettings { pieces.login.openSystemSettings() }
        }
    }
    private var loginIsOn = false
    var updatesItself: Bool? {
        get { updatesAreOn }
        set {
            guard !removed, let newValue, let updates = pieces.updates, updates.canInstall else { return }
            updates.isOn = newValue
            updatesAreOn = updates.isOn
        }
    }
    private var updatesAreOn: Bool?
    var countsThisMac: Bool? {
        get { pieces.sendCount == nil ? nil : settings.countsThisMac }
        set { if let newValue, pieces.sendCount != nil { settings.countsThisMac = newValue } }
    }
    let accountCannotUpdate: Bool
    private(set) var removal = Removal.no
    var removingNeedsPassword: Bool { pieces.blocker.asksBeforeUninstall }
    /// Someone who did a step once doesn't need the welcome again, even if something stopped working.
    var hasBegunSetup: Bool { !coordinator.stepsThatWorked.isEmpty }
    /// Yawn could never keep this Mac awake, because nobody gave the password. An older helper had it.
    var neverHadPassword: Bool { !coordinator.stepsThatWorked.contains(SetupStep.keepAwake.rawValue) && !helperIsOutdated }

    /// Whether opening Yawn opens setup too. Call once, after `start`. Someone whose helper is gone may think that everything
    /// still works: Yawn was in the Trash for a while, or came to a new Mac without it. They see setup once, also after
    /// logging in, and not again until a helper has worked in between. One that is old or slow to answer isn't gone.
    func opensSetup(quietly: Bool) -> Bool {
        if neverHadPassword { return !quietly }
        guard helperIsGone, removal == .no, !coordinator.stepsThatWorked.contains(Self.told(.keepAwake)) else { return false }
        coordinator.stepsThatWorked.insert(Self.told(.keepAwake))
        guard coordinator.isSaved || !quietly else { return false }     // or it would come after every login
        setupSaidIt = true
        return true
    }

    var isSetUp: Bool { steps.values.allSatisfy { $0 == .done || $0 == .notNeeded } }

    @ObservationIgnored private let pieces: Pieces
    @ObservationIgnored private let coordinator: Coordinator
    /// How many times each step is running now. A step the user left may still be finishing.
    @ObservationIgnored private var running: [SetupStep: Int] = [:]
    @ObservationIgnored private var settingUpBlocker: Task<Void, any Error>?
    @ObservationIgnored private var checker: Task<Void, Never>?
    @ObservationIgnored private var helperCheck: Task<Void, Never>?
    /// The helper worked before, and still didn't answer after a while.
    @ObservationIgnored private var helperIsLost = false
    /// It isn't on this Mac at all.
    @ObservationIgnored private var helperIsGone = false
    /// Setup opened because of that, so no pop-up has to say it again.
    @ObservationIgnored private var setupSaidIt = false
    /// The pop-up about it was seen since Yawn was opened.
    @ObservationIgnored private var helperWasTold = false
    @ObservationIgnored private var reachable: Task<Void, Never>?
    /// Nil if the iPhone can wake this Mac, or nobody knows yet.
    @ObservationIgnored private var trouble: PhoneTrouble?
    @ObservationIgnored private var troubleLasts: Task<Void, Never>?
    @ObservationIgnored private var phoneCheck: Task<Void, Never>?
    @ObservationIgnored private var forgetting: Task<Void, Never>?
    @ObservationIgnored private var afterWake: Task<Void, Never>?
    /// Brings the agents' settings up to date after an update of Yawn. Nothing else may change them before it's done.
    @ObservationIgnored private var refreshing: Task<Void, Never>?
    @ObservationIgnored private var refreshed = false
    @ObservationIgnored private var watching: Task<Void, Never>?
    /// The agents Yawn is no longer connected to, although nobody uninstalled them, and the user doesn't know yet.
    @ObservationIgnored private var lost: Set<SetupStep> = []
    @ObservationIgnored private var updating: Task<Void, Never>?
    @ObservationIgnored private var counting: Task<Void, Never>?
    /// Yawn was just asked to quit for a new version.
    @ObservationIgnored private var quitsForUpdate = false
    /// Yawn is quitting for the one in its place.
    @ObservationIgnored private var isReopening = false
    private(set) var sleepTrouble: SleepTrouble?
    @ObservationIgnored private var isTurningSleepOn = false
    @ObservationIgnored private var sleepWatch: Task<Void, Never>?
    @ObservationIgnored private var sleepLook: Task<Void, Never>?
    /// It was already off ten minutes ago.
    @ObservationIgnored private var sleepStaysOff = false
    @ObservationIgnored private var removing: Task<Void, Never>?
    /// The user can't change their mind any more.
    @ObservationIgnored private var removed = false
    /// The user agreed, for the next try only.
    @ObservationIgnored private var mayReplacePhone = false
    /// Wake Mac was opened in Shortcuts with the key that counts now. Its window there may still be open, also after a later try
    /// that ended before it opened another one.
    @ObservationIgnored private var mayStillBeAdded = false
    /// For the next try only: the user asked for the code.
    @ObservationIgnored private var usesPhoneCode = false
    /// For the next try only: Wake Mac opens in Shortcuts, also if there seems to be one.
    @ObservationIgnored private var addsShortcut = false
    /// The iPhone step is open again although it may be done already, so it isn't put back to done in the meantime.
    @ObservationIgnored private var phoneStepIsOpen = false
    /// When that page switched waking from the iPhone back on. Without a press since, it goes off again.
    @ObservationIgnored private var turnedPhoneOn: Date?
    /// For the next try only.
    @ObservationIgnored private var makesNewKey = false

    init(_ pieces: Pieces) {
        self.pieces = pieces
        popUps = pieces.surroundings.map { PopUpKeeper(mac: $0, clock: pieces.clock) }
        steps = Dictionary(uniqueKeysWithValues: SetupStep.allCases.map { ($0, .waiting) })
        accountCannotUpdate = pieces.updates?.canInstall == false
        updatesAreOn = accountCannotUpdate ? nil : pieces.updates?.isOn
        ownServer = pieces.servers.map { $0.ownServer?.absoluteString ?? "" }
        coordinator = Coordinator(agents: pieces.agents, phone: pieces.phone?.link ?? NoPhone(), sensors: pieces.sensors,
                                  blocker: pieces.blocker, clock: pieces.clock, file: pieces.folder.appending(path: "state.json"), log: pieces.log)
        coordinator.appsWakeIt = sendsAutomation
    }

    func start() async {
        // First, so that a new version can still come if a mistake in this one stops what follows.
        if !accountCannotUpdate { pieces.updates?.start { [weak self] in self?.update($0) } }
        // Codex may take a while, and holding the Mac awake shouldn't wait for it.
        refreshing = Task {
            await Task.detached { [hooks = pieces.hooks] in hooks.refresh() }.value
            refreshed = true
            if !removed { await checkSteps() }
            updatePopUp()
        }
        watching = Task { await watchAgents() }
        sleepLook = Task { await watchSleep() }
        popUps?.needWasSeen = { [weak self] in self?.wasSeen($0) }
        readLoginItem()
        pieces.ownShortcut?.clean()     // Yawn may have crashed
        forgetUnusedKeys()
        await checkSteps()
        coordinator.statusChanged = { [weak self] in
            self?.updatePopUp()
            self?.missHelper()
        }
        coordinator.setupWaitsForPress = { [weak self] in self?.running[.phone, default: 0] ?? 0 > 0 }
        popUps?.start()
        reachable = pieces.keepPhoneReachable.map { keep in Task { await keep { await self.phoneHas($0) } } }
        counting = pieces.sendCount.map { send in Task { await countDaily(send) } }
        await coordinator.start()
    }

    private func updatePopUp() {
        if !settings.popsUp, status.cutOff != nil { coordinator.cutOffWasSeen() }      // or it would come up much later
        popUps?.update(questions: status.questions, need: need, lidClosed: status.mac.lidClosedSince != nil,
                       turnedOn: settings.popsUp)
    }

    private func stepsChanged(from old: [SetupStep: StepState]) {
        // The iPhone link only asks the new helper again in a moment. Until then the old answer says nothing.
        if old[.keepAwake] != .done, steps[.keepAwake] == .done, lastingTrouble == .helper { waitForPhone() }
        if !removed {
            let done = steps.filter { $0.value == .done }.keys
            let worked = coordinator.stepsThatWorked.union(done.map(\.rawValue)).subtracting(done.map(Self.told))
            if worked != coordinator.stepsThatWorked { coordinator.stepsThatWorked = worked }
        }
        if steps[.keepAwake] == .done { (helperIsLost, setupSaidIt) = (false, false) }
        updatePopUp()
    }

    /// Only what worked before. Steps the user skipped are their choice.
    private var need: YawnNeed? {
        let password: YawnNeed? = helperIsLost && steps[.keepAwake] == .waiting ? .password : nil
        if password != nil, !helperIsOutdated { return setupSaidIt ? nil : password }
        if let reason = status.cutOff { return .cutOff(reason) }
        // The old helper still works, so what Yawn no longer hears goes first. Once is enough for the update.
        let update = helperWasTold ? nil : password
        guard refreshed else { return update }
        if stoppedWorking(.claude, .claude) || stoppedWorking(.codex, .codex) { return .setup }
        let gone = Self.agents.filter { steps[$0] == .waiting && lost.contains($0) && isLost($0, $1) }.map(\.1)
        if !gone.isEmpty { return .connection(gone) }
        if case .allowSleep = status.decision, status.isFineBesidesSleep, sleepStaysOff, sleepIsOffElsewhere, !knowsSleepIsOff { return update ?? .sleep }
        return update
    }

    /// An agent that was uninstalled is `.notNeeded`.
    private func stoppedWorking(_ step: SetupStep, _ agent: AgentKind) -> Bool {
        steps[step] == .waiting && coordinator.stepsThatWorked.contains(step.rawValue)
            && ([.outdated, .needsTrust].contains(pieces.hooks.status(of: agent)) || isSilent(agent) && !coordinator.stepsThatWorked.contains(Self.silent(step)))
    }

    private func isSilent(_ agent: AgentKind) -> Bool { pieces.hooks.status(of: agent) == .silent }

    /// Saved like `told`, but for good: trying again looks as if it worked, until the agent works without a word once more.
    private static func silent(_ step: SetupStep) -> String { "\(step.rawValue) is silent" }

    // MARK: - An agent's settings without Yawn

    private static let agents = [(SetupStep.claude, AgentKind.claude), (.codex, .codex)]

    /// Saved with the steps that worked, for an agent or a helper whose loss the user has heard of. It goes once that works again.
    private static func told(_ step: SetupStep) -> String { "\(step.rawValue) is gone" }

    /// Yawn's entries are gone, or the file can't be read or turns them off. The agent may have been reset, or its settings
    /// come from an older copy. But someone may also have done it on purpose, so Yawn says it once and changes nothing.
    private func isLost(_ step: SetupStep, _ agent: AgentKind) -> Bool {
        refreshed && removal == .no && running[step, default: 0] == 0 && !coordinator.stepsThatWorked.contains(Self.told(step))
            && coordinator.stepsThatWorked.contains(step.rawValue)
            && pieces.hooks.status(of: agent) == .notInstalled && pieces.installedAgents()[agent] != nil
    }

    /// Looks now and then, because nothing tells Yawn. Twice in a row, because somebody may just be writing the file.
    private func watchAgents() async {
        await refreshing?.value
        var before: Set<SetupStep> = []
        while !Task.isCancelled {
            let now = Set(Self.agents.filter(isLost).map(\.0))
            let sure = now.intersection(before)
            before = now
            if lost != sure || Self.agents.contains(where: { steps[$0] == .done && isSilent($1) }) {
                lost = sure
                await checkSteps()
                updatePopUp()
            }
            do { try await pieces.clock.sleep(now == sure ? 600 : 60) } catch { return }
        }
    }

    /// Looks now and then, because macOS tells nobody. Twice in a row, because an app may only do it for a moment.
    private func watchSleep() async {
        var before = false
        while !Task.isCancelled {
            let now = sleepIsOffElsewhere
            sleepStaysOff = now && before
            before = now
            if sleepStaysOff { updatePopUp() }
            do { try await pieces.clock.sleep(600) } catch { return }
        }
    }

    /// "Finish setup" is about every loss. The other pop-up names the agents, and one lost since then still gets its own.
    private func wasSeen(_ need: YawnNeed) {
        var told: Set<SetupStep> = [], silent: [SetupStep] = []
        switch need {
        case .password: helperWasTold = true
        case .sleep: knowsSleepIsOff = true     // the menu still says so
        case .cutOff: coordinator.cutOffWasSeen()
        case .setup: (told, silent) = (lost, Self.agents.filter { isSilent($1) }.map(\.0))
        case .connection(let agents): told = lost.intersection(Self.agents.filter { agents.contains($0.1) }.map(\.0))
        }
        guard !removed, !told.isEmpty || !silent.isEmpty else { return }
        coordinator.stepsThatWorked.formUnion(told.map(Self.told) + silent.map(Self.silent))
        lost.subtract(told)
        updatePopUp()
    }

    /// Nothing tells Yawn when somebody turns the helper off or takes it away, but then the Mac can't be kept awake.
    private func missHelper() {
        // At the first failure, because the helper lets a closed Mac sleep after 15 s.
        if status.problem != nil { reopenIfReplaced() }
        if status.decision == .allowSleep(.yawnFailed), steps[.keepAwake] == .done { Task { await checkSteps() } }
    }

    /// The helper may only be slow, for example just after the Mac started. So look for 30 s before asking for the
    /// password again, and then for a while longer, to take that back if the helper does answer.
    private func checkHelper() {
        guard helperCheck == nil, !helperIsLost, !removed, steps[.keepAwake] == .waiting,
              coordinator.stepsThatWorked.contains(SetupStep.keepAwake.rawValue) else { return }
        helperCheck = Task {
            defer { helperCheck = nil }
            for _ in 0..<6 where steps[.keepAwake] == .waiting {
                do { try await pieces.clock.sleep(5) } catch { return }
                await checkSteps()
            }
            guard !Task.isCancelled, steps[.keepAwake] == .waiting else { return }
            helperIsLost = true
            updatePopUp()
            checkForAWhile()
        }
    }

    /// Call when one of Yawn's windows comes to the front, the menu included. Nothing tells Yawn when the user changes
    /// something in System Settings or in an agent, so this looks.
    func cameToFront() {
        readLoginItem()
        if sleepTrouble != nil, !sleepIsOffElsewhere { sleepTrouble = nil }
        if removal == .no { Task { await checkSteps() } }     // also finds an agent that was installed later
        checkPhone()
        Task { await checkShortcut() }      // the user may be back from Shortcuts, after a break too
    }

    /// Looks whether the user has added Wake Mac.
    private func checkShortcut() async {
        guard running[.phone, default: 0] > 0 else { return }
        switch phoneShortcut {
        case .open: break
        case .added where !sawShortcut: break       // so far only the user said so
        default: return
        }
        if await pieces.ownShortcut?.wasAdded() == true { sawShortcut = true; shortcutWasAdded() }
    }

    /// A window may have been open all along. iCloud Drive needs a moment for what changed meanwhile.
    func wokeUp() {
        afterWake?.cancel()
        afterWake = Task {
            do { try await pieces.clock.sleep(60) } catch { return }
            checkPhone()
        }
    }

    /// Looks whether another Mac took over the iPhone. Never for someone who hasn't set one up, because macOS may ask the
    /// user about iCloud Drive then.
    private func checkPhone() {
        guard let link = pieces.phone?.link, link.isPaired, phoneCheck == nil, removal == .no,
              running[.phone, default: 0] == 0, !phoneStepIsOpen else { return }
        phoneCheck = Task {
            let owner = await link.owner()
            if Task.isCancelled { return }      // the user is setting it up now
            phoneCheck = nil
            if phoneIsTaken, case .needsYou = steps[.phone] { return }      // the question about the other Mac is open
            if owner != .unknown { phoneIsTaken = owner == .anotherMac; keyIsMissing = owner == .missing }
        }
    }

    /// Notices what the user finishes just after leaving a step. It gives up after ten minutes, so a skipped step
    /// doesn't keep Yawn busy for good.
    private func checkForAWhile() {
        checker?.cancel()
        checker = Task {
            for _ in 0..<20 where !isSetUp {
                do { try await pieces.clock.sleep(30) } catch { return }
                await checkSteps()
            }
        }
    }

    func stop(macIsShuttingDown: Bool = false) async {
        await removing?.value       // half removed is worse than a moment later
        forgetting?.cancel()
        pieces.ownShortcut?.clean()
        stopWatching()
        updating?.cancel()
        popUps?.stop()
        if macIsShuttingDown, worksAlready { finishSetup() }
        if !macIsShuttingDown { readLoginItem() }       // it may have been switched off meanwhile
        await coordinator.stop(macIsShuttingDown: macIsShuttingDown)
    }

    func skipPlannedRuns() { coordinator.skipPlannedRuns() }

    func quit() {
        if removal != .running { pieces.quit() }
    }

    private func stopWatching() {
        checker?.cancel()
        watching?.cancel()
        helperCheck?.cancel()
        sleepWatch?.cancel()
        sleepLook?.cancel()
        reachable?.cancel()
        troubleLasts?.cancel()
        afterWake?.cancel()
        counting?.cancel()
    }

    // MARK: - Sleep turned off by something else

    /// The helper leaves a note before it turns sleep off, and takes it away after sleep is back. So sleep that is off
    /// before and after looking for that note, without one, is somebody else's. For example another app's, or an old Mac's
    /// whose settings were moved to this one.
    var sleepIsOffElsewhere: Bool {
        access(keyPath: \.sleepIsOffElsewhere)      // macOS tells nobody, but Yawn may have changed it. See `lookAtSleep`.
        return removal == .no && !quitsForUpdate && pieces.sleepIsOff() == true && !pieces.sleepIsOffForYawn() && pieces.sleepIsOff() == true
    }

    var knowsSleepIsOff: Bool {
        get { coordinator.knowsSleepIsOff }
        set {
            sleepTrouble = nil
            if !removed { coordinator.knowsSleepIsOff = newValue }
        }
    }

    func turnSleepBackOn() async {
        guard removal == .no, !isTurningSleepOn else { return }
        isTurningSleepOn = true
        defer { isTurningSleepOn = false; lookAtSleep() }
        sleepWatch?.cancel()
        sleepTrouble = nil
        if steps[.keepAwake] != .done {
            let before = steps[.keepAwake]
            await run(.keepAwake)
            // The user only said no to this, so nothing else is missing now.
            if before == .waiting, steps[.keepAwake] == .needsYou("") { show(.waiting, for: .keepAwake) }
            guard steps[.keepAwake] == .done, removal == .no else { return }
        }
        var worked = true
        do { try await pieces.allowSleep() } catch { worked = false }
        guard removal == .no else { return }
        // What macOS says counts, not what the helper says.
        if sleepIsOffElsewhere { return sleepTrouble = worked ? .offAgain : .failed }
        knowsSleepIsOff = false      // if it's ever off again, that is news
        coordinator.sleepIsBack()
        // An app that wants it off may do that again right away.
        sleepWatch = Task {
            for _ in 0..<5 {
                do { try await pieces.clock.sleep(1) } catch { return }
                if sleepIsOffElsewhere {
                    sleepTrouble = .offAgain
                    return lookAtSleep()
                }
            }
        }
    }

    /// Has the open menu look again.
    private func lookAtSleep() { withMutation(keyPath: \.sleepIsOffElsewhere) {} }

    // MARK: - Opening at login

    func readLoginItem() {
        let state = pieces.login.state, on = state == .on
        if loginIsOn != on { loginIsOn = on }
        guard removal == .no, let thisMac = pieces.thisMac else { return }
        // On another Mac than before, off only means that macOS doesn't know Yawn there yet.
        let mac = on ? thisMac : state == .off && isOnNewMac ? coordinator.loginItemMac : nil
        if coordinator.loginItemMac != mac { coordinator.loginItemMac = mac }
    }

    /// Yawn's files came from another Mac, where it opened at login until the end.
    private var isOnNewMac: Bool {
        guard let before = coordinator.loginItemMac, let thisMac = pieces.thisMac else { return false }
        return before != thisMac
    }

    func finishSetup() {
        if removed { return }       // or the deleted folder would come back
        coordinator.setupWasFinished = true
        openAtLoginOnce()
    }

    /// Restarting the Mac with setup still open ends setup like closing its window. Otherwise Yawn wouldn't open again, and
    /// the user might count on it.
    private var worksAlready: Bool {
        steps[.keepAwake] == .done && [.claude, .codex, .phone].contains { steps[$0] == .done }
    }

    /// Turns opening at login on, once ever on each Mac, and only if Yawn can really do something. Setup counts as finished on its
    /// last page, or when every step is done, because people close the window before that. The password may also come
    /// later, so this runs whenever a step may have changed.
    private func openAtLoginOnce() {
        guard !removed, coordinator.setupWasFinished || isSetUp, !coordinator.loginItemWasSet || isOnNewMac, steps[.keepAwake] == .done else { return }
        if pieces.login.state == .off { try? pieces.login.turnOn() }
        if pieces.login.state != .off { coordinator.loginItemWasSet = true }
        readLoginItem()
    }

    // MARK: - Updating

    /// Installs a new version once three looks in a row found nothing going on. If Yawn didn't quit, it tries again.
    /// Looks only count while the Mac stays awake. A sleeping Mac with an open lid wakes for a few seconds now and then, and could
    /// be asleep again before the new Yawn has its connection. Then the iPhone couldn't wake it.
    private func update(_ install: @escaping () -> Void) {
        updating?.cancel()
        updating = Task {
            var quiet = 0
            while true {
                let asleep = pieces.clock.timeAsleep
                do { try await pieces.clock.sleep(20) } catch { return }
                quitsForUpdate = false
                quiet = mayUpdate && pieces.clock.timeAsleep - asleep < 1 ? quiet + 1 : 0
                guard quiet == 3 else { continue }
                quiet = 0
                quitsForUpdate = true
                install()
            }
        }
    }

    /// Nothing is going on that a restart of Yawn would disturb. Without the password, the new version would open setup
    /// by itself. `hold` includes the minutes after an agent stopped or the iPhone woke the Mac.
    private var mayUpdate: Bool {
        pieces.updates?.isOn == true && removal == .no && refreshed && !neverHadPassword
            && running.values.allSatisfy { $0 == 0 } && !isTurningSleepOn && !pieces.isInUse()
            && [.allowSleep(.agentsDone), .allowSleep(.turnedOff)].contains(status.decision)
            && status.questions.isEmpty && status.mac.lidClosedSince == nil
    }

    /// Yawn is asked to quit for a new version, but something began a moment ago. Logging out is never held up.
    func updateCameTooLate(macOSAsked: Bool = false) -> Bool { !macOSAsked && quitsForUpdate && !mayUpdate }

    /// The helper only listens to the app in Applications. Another user of this Mac can put a new Yawn there without this one
    /// being asked to quit. Then the helper ignores this one, and entering the password again wouldn't change that.
    private func reopenIfReplaced() {
        guard !isReopening, removal == .no, !pieces.isInUse(), pieces.wasReplaced() else { return }
        (isReopening, quitsForUpdate) = (true, false)
        pieces.reopen()
    }

    // MARK: - Telemetry

    /// Looks once an hour, and first an hour after Yawn was opened, so there is time to turn it off. After sleep an overdue
    /// wait ends at once, so the last minute is one of its own: until then the Mac has better things to do.
    private func countDaily(_ send: @Sendable (Bool) async -> Bool) async {
        while true {
            do { try await pieces.clock.sleep(3540); try await pieces.clock.sleep(60) } catch { return }
            let today = Int(pieces.clock.now.timeIntervalSince1970 / 86_400), before = coordinator.lastCounted
            guard mayCount, today != before else { continue }
            // Noted first. If the answer gets lost, this day or this Mac may be missing, but it never counts twice.
            coordinator.lastCounted = today
            let mayHaveLeft = coordinator.isSaved ? await send(before == nil) : false
            if !mayHaveLeft, !removed { coordinator.lastCounted = before }
        }
    }

    /// Only while the Mac is awake anyway. A closed one may just be awake for a moment on its own.
    private var mayCount: Bool {
        guard settings.countsThisMac, coordinator.setupWasBegun, removal == .no else { return false }
        if case .hold = status.decision { return true }
        return status.mac.lidClosedSince == nil
    }

    // MARK: - Setup

    /// Without a counter the first screen doesn't mention it, so a later version with one must not take this for a yes.
    func beginSetup() { if pieces.sendCount != nil { coordinator.setupWasBegun = true } }

    /// Looks at what is really in place, without changing anything or asking for anything.
    private func checkSteps() async {
        // A helper that is just being replaced would look broken.
        for step in SetupStep.allCases where step != .keepAwake || settingUpBlocker == nil {
            let found = await state(of: step)
            guard running[step, default: 0] == 0, steps[step] != found, step != .phone || !phoneStepIsOpen else { continue }
            if found == .waiting {
                // Keep telling the user what is missing.
                switch steps[step] {
                case .needsYou, .failed: continue
                default: break
                }
            }
            steps[step] = found
            if step == .keepAwake, found == .done { coordinator.recheck() }
        }
        readPairing()
        openAtLoginOnce()
        checkHelper()
    }

    private func readPairing() {
        let hasKeys = pieces.phone?.link.isPaired == true, paired = hasKeys && coordinator.heardFromPhone
        if hasPhoneKeys != hasKeys { hasPhoneKeys = hasKeys; waitForPhone() }
        if phoneIsPaired != paired { phoneIsPaired = paired }
        if phoneShortcut == nil, running[.phone, default: 0] == 0, lacksOnlyPress { phoneShortcut = .added }
    }

    /// Opening the iPhone's page makes keys. If the user leaves it before the first press, they go again, and Wake Mac on
    /// the iPhone says to finish setup. If Yawn quit on that page, they go when it opens again. After taking over from
    /// another Mac they stay: the iPhone has the shortcut already. So do the ones inside Yawn's own shortcut, once that was added
    /// or may have been: without its key it would never work, and nobody would know why.
    private func forgetUnusedKeys() {
        guard coordinator.madePhoneKeys, !coordinator.heardFromPhone, forgetting == nil, let link = pieces.phone?.link, removal == .no,
              running[.phone, default: 0] == 0, !phoneStepIsOpen else { return }
        forgetting = Task {
            await forget(link, wasOpened: mayStillBeAdded)
            forgetting = nil
            readPairing()
        }
    }

    private func forget(_ link: any PhonePairing, wasOpened: Bool) async {
        // Its window in Shortcuts stays open when the user leaves the page here, and they may still add it for ten minutes.
        for look in 0...20 {
            if await pieces.ownShortcut?.isThere() == true {
                if wasOpened, await pieces.ownShortcut?.wasAdded() == true { sawShortcut = true; keepAddedShortcut() }
                return
            }
            guard wasOpened, look < 20 else { break }
            do { try await pieces.clock.sleep(30) } catch { return }        // the user is back on that page, or removes Yawn
        }
        // If a press came first after all, `checkForAWhile` notices it once the coordinator has heard of it.
        guard !Task.isCancelled, (try? await link.unpairIfUnused()) == true else { return }
        coordinator.madePhoneKeys = false
        phoneShortcut = nil
        mayStillBeAdded = false
    }

    private func phoneHas(_ new: PhoneTrouble?) {
        let old = trouble
        trouble = new
        if new == .helper { reopenIfReplaced() }
        if lastingTrouble != nil, new != nil {
            guard new != lastingTrouble else { return }
            lastingTrouble = new
            troubleLasts?.cancel()
            if steadyTrouble == .noServer { steadyTrouble = nil }       // any other reason means that it's connected again
            if new != steadyTrouble { waitUntilItLasts() }
        } else if (old == nil) != (new == nil) { waitForPhone() }
    }

    /// Wi-Fi drops now and then, and after a wake it's gone for a moment. So a trouble only counts after 45 s awake.
    private func waitForPhone() {
        troubleLasts?.cancel()
        if lastingTrouble != nil { lastingTrouble = nil }
        if steadyTrouble != nil { steadyTrouble = nil }
        if trouble != nil { waitUntilItLasts() }
    }

    private func waitUntilItLasts() {
        troubleLasts = Task { [clock = pieces.clock] in
            var waits = 0
            while waits < 3 {
                let asleep = clock.timeAsleep
                do { try await clock.sleep(15) } catch { return }
                waits = clock.timeAsleep - asleep > 1 ? 0 : waits + 1
            }
            guard !Task.isCancelled else { return }
            lastingTrouble = trouble
            steadyTrouble = trouble == .noServer ? nil : trouble
            if trouble == .noServer { await waitForServer(clock) }
        }
    }

    /// The server mostly comes back by itself, and macOS already shows when the Mac has no network. So the menu only
    /// mentions the server after ten more minutes in a row, awake and with a network. Without an iPhone that may wake this
    /// Mac there is nothing to wait for, and `waitForPhone` runs again when that changes.
    private func waitForServer(_ clock: any TimeKeeping) async {
        guard hasPhoneKeys, settings.wakesFromPhone else { return }
        var minutes = 0
        while true {
            let asleep = clock.timeAsleep
            do { try await clock.sleep(60) } catch { return }
            guard !Task.isCancelled else { return }
            if !pieces.isOnline() { minutes = 0 } else if minutes < 10 { minutes = clock.timeAsleep - asleep > 1 ? 0 : minutes + 1 }
            let new: PhoneTrouble? = minutes < 10 ? nil : .noServer
            if steadyTrouble != new { steadyTrouble = new }
        }
    }

    private func state(of step: SetupStep) async -> StepState {
        switch step {
        case .keepAwake:
            let found = await lookAtHelper()
            // Nothing works from another folder, the password included, so this doesn't wait until someone enters it.
            if case .unavailable(let why) = found, why.contains("Applications folder") { return .failed(why) }
            return found == .ready ? .done : .waiting
        case .claude: return hookState(.claude)
        case .codex: return hookState(.codex)
        case .phone:
            guard let phone = pieces.phone else { return .notNeeded }
            return phone.link.isPaired && coordinator.heardFromPhone ? .done : .waiting
        }
    }

    private func lookAtHelper() async -> BlockerStatus {
        let found = await pieces.blocker.status()
        helperIsGone = found == .notInstalled
        if helperIsOutdated != (found == .outdated) { helperIsOutdated.toggle() }
        coordinator.helperStopsAtHot = helperIsOutdated
        if case .unavailable = found { reopenIfReplaced() }
        return found
    }

    /// Connected since Yawn was opened, before anybody used them.
    private var neverOpened: Set<AgentKind> = []

    private func hookState(_ agent: AgentKind) -> StepState {
        switch pieces.hooks.status(of: agent) {
        case .installed: .done
        case .notInstalled, .outdated, .needsTrust, .silent: pieces.installedAgents()[agent] == nil ? .notNeeded : .waiting
        case .agentMissing: pieces.installedAgents()[agent] == nil || otherAgentIsUsed(than: agent) ? .notNeeded : .waiting
        }
    }

    /// Many people only chat in ChatGPT or Claude. The agent inside makes its folder when it's first used, and until then
    /// it's left out if the other one is used, or was installed for the Terminal, where nobody only chats. If nothing tells
    /// them apart, both are connected before their first start.
    private func otherAgentIsUsed(than agent: AgentKind) -> Bool {
        let installed = pieces.installedAgents()
        return AgentKind.allCases.contains { other in
            guard other != agent, installed[other] != nil else { return false }
            let isUsed = !neverOpened.contains(other) && pieces.hooks.status(of: other) != .agentMissing
            return isUsed || installed[agent] == .app && installed[other] == .command
        }
    }

    /// What opening Yawn again shows. Without the password it can't do its job, so then it is setup.
    var opensSettings: Bool {
        if removal != .no { return true }
        let lacksPassword = switch steps[.keepAwake] {
        case .waiting, .needsYou, .failed: true
        case .working, .done, .notNeeded, nil: false
        }
        return hasBegunSetup && !lacksPassword
    }

    func run(_ step: SetupStep) async {
        guard removal == .no else { return }
        running[step, default: 0] += 1
        defer {
            running[step, default: 1] -= 1
            openAtLoginOnce()
            if step == .phone, Task.isCancelled { Task { forgetUnusedKeys(); await checkSteps() } }
            if !isSetUp { checkForAWhile() }
        }
        show(.working, for: step)
        do {
            switch step {
            case .keepAwake: try await setUpBlockerOnce()
            case .claude: try await setUpHooks(.claude, step)
            case .codex: try await setUpHooks(.codex, step)
            case .phone: try await setUpPhone()
            }
        } catch BlockerError.cancelled {
            show(.needsYou(""), for: step)
        } catch {
            if Task.isCancelled { return }      // the user left the step
            show(.failed(message(error) ?? ""), for: step)
        }
    }

    private func message(_ error: any Error) -> String? { (error as? any LocalizedError)?.errorDescription }

    private func show(_ state: StepState, for step: SetupStep) {
        if steps[step] != state { steps[step] = state }
    }

    private func setUpBlocker() async throws {
        do { try await pieces.blocker.prepare() } catch { _ = await lookAtHelper(); throw error }
        var silent = 0
        while true {
            switch await lookAtHelper() {
            case .ready:
                show(.done, for: .keepAwake)
                return coordinator.recheck(blockerWorks: true)
            case .notInstalled, .outdated, .unavailable:
                // A new helper may need a moment to start. Trying again could ask for the password, so the user decides.
                silent += 1
                if silent > 8 { throw SetupProblem.helperSilent }
            }
            try await pieces.clock.sleep(1)
        }
    }

    /// Two password windows must never be open at once. A window that was closed and opened again waits for the same answer, and
    /// leaving it doesn't end what the user has already said yes to.
    private func setUpBlockerOnce() async throws {
        let task = settingUpBlocker ?? Task { defer { settingUpBlocker = nil }; try await setUpBlocker() }
        settingUpBlocker = task
        try await task.value
    }

    private func setUpHooks(_ agent: AgentKind, _ step: SetupStep) async throws {
        if hookState(agent) == .notNeeded { return show(.notNeeded, for: step) }
        if pieces.hooks.status(of: agent) == .agentMissing { neverOpened.insert(agent) }
        await refreshing?.value
        try await Task.detached { [hooks = pieces.hooks] in try hooks.install(for: agent) }.value     // runs Codex for a moment
        while true {
            switch pieces.hooks.status(of: agent) {
            case .installed: return show(.done, for: step)
            case .needsTrust: show(.needsYou(approval), for: step)
            case .agentMissing, .notInstalled, .outdated, .silent: throw SetupProblem.hookGone(agent)
            }
            try await pieces.clock.sleep(2)
        }
    }

    /// Codex runs nothing new until the user approves it. The words are the ones on its buttons. ChatGPT also has
    /// a button next to the message box, but not for everyone.
    private var approval: String {
        codexIsInTerminal
            ? "Run codex in Terminal and choose “Trust all and continue”. If it counts more than \(HookInstaller.codexCount), some aren’t from Yawn."
            : "In ChatGPT’s settings, choose Hooks, then Yawn, and click “Trust all”."
    }

    var codexIsInTerminal: Bool { pieces.installedAgents()[.codex] == .command }

    private func setUpPhone() async throws {
        guard let phone = pieces.phone else { return show(.notNeeded, for: .phone) }
        try Task.checkCancellation()        // what the user asked for is meant for the next one
        phoneCheck?.cancel()
        phoneCheck = nil
        forgetting?.cancel()
        await forgetting?.value
        phoneShortcut = nil
        defer { if running[.phone] == 1 { pieces.ownShortcut?.clean() } }     // a newer try has a file of its own
        let replacing = mayReplacePhone, usesCode = usesPhoneCode || replacing, isFirst = !phone.link.isPaired
        let addsShortcut = addsShortcut
        var newKey = makesNewKey
        (mayReplacePhone, usesPhoneCode, makesNewKey, self.addsShortcut) = (false, false, false, false)
        // Another shortcut would only be in the way. But "Next" was maybe pressed without adding it, or it was deleted since.
        let isAdded = lacksOnlyPress && !addsShortcut && !newKey && !usesCode ? await pieces.ownShortcut?.isThere() == true : false
        try Task.checkCancellation()
        var since: Date?        // only a press after this counts

        /// Only presses with these keys count. A new Mac may have got the old one's settings, with a press in them.
        func hasKeys(areNew: Bool) {
            if areNew { coordinator.forgetPhone(); coordinator.madePhoneKeys = !replacing }
            if areNew || newKey { mayStillBeAdded = false }
            if phoneStepIsOpen { since = pieces.clock.now }
            phoneIsTaken = false
            keyIsMissing = false
            readPairing()
            if !settings.wakesFromPhone {
                settings.wakesFromPhone = true
                if phoneStepIsOpen, !replacing { turnedPhoneOn = pieces.clock.now }
            }
        }

        if let own = pieces.ownShortcut, !usesCode {
            phoneShortcut = isAdded ? .added : .making
            do {
                let hasFile = try await phone.link.makeKeys(new: newKey)
                // The iPhone gets a new key by itself only through the file.
                hasKeys(areNew: isFirst || newKey && !hasFile)
                newKey = false
                if !isAdded {
                    sawShortcut = false
                    phoneShortcut = .open(mayReplace: try await own.add())
                    mayStillBeAdded = true
                    if sendsAutomation { coordinator.madeWakeMac() }       // otherwise the iPhone's list would be empty
                }
            } catch {
                try Task.checkCancellation()
                phoneShortcut = nil         // then the code has to do. What went wrong here helps nobody
            }
        }
        if phoneShortcut == nil {
            phoneShortcut = .code
            do {
                try await phone.link.pairIfNeeded(replacing: replacing, newKey: newKey)
                hasKeys(areNew: replacing || isFirst)
            } catch is PhoneIsTaken {
                phoneIsTaken = true
                return show(.needsYou(""), for: .phone)
            }
            phoneLink = phone.shortcut
        }
        if phoneShortcut != .added { coordinator.addedWakeMac() }
        try Task.checkCancellation()        // a slow pairing the user has moved on from says nothing about the one after it
        var seconds = 0
        while since.map({ (coordinator.lastPress ?? .distantPast) < $0 }) ?? !coordinator.heardFromPhone {
            show(.needsYou(""), for: .phone)
            seconds += 1        // looking starts a program, and the window may stay open all day
            if seconds % (seconds < 300 ? 2 : 30) == 0 { await checkShortcut() }
            try await pieces.clock.sleep(1)
        }
        readPairing()
        show(.done, for: .phone)
    }

    func useServer(_ address: String) async -> ServerProblem? {
        guard let servers = pieces.servers else { return nil }
        let server: URL?
        do { server = try await servers.server(at: address) } catch { return error as? ServerProblem ?? .noAnswer }
        guard removal == .no, server != servers.ownServer else { return nil }
        forgetting?.cancel()        // it can take minutes, and all keys go now
        await forgetting?.value
        guard removal == .no else { return nil }
        guard running[.phone, default: 0] == 0, !phoneStepIsOpen, forgetting == nil else { return .setupIsOpen }
        phoneCheck?.cancel()
        phoneCheck = nil
        let moving = Task { () -> ServerProblem? in
            do { try await servers.use(server); return nil } catch { return DiskIsFull.caused(error) ? .diskFull : .notSaved }
        }
        forgetting = Task { _ = await moving.value }        // the iPhone step waits for this
        let problem = await moving.value
        forgetting = nil
        if problem == nil {
            coordinator.forgetPhone()
            coordinator.madePhoneKeys = false
            (phoneShortcut, phoneIsTaken, keyIsMissing) = (nil, false, false)
            ownServer = server?.absoluteString ?? ""
        }
        readPairing()
        await checkSteps()
        return problem
    }

    /// Wake Mac was added in an earlier visit, and never pressed.
    private var lacksOnlyPress: Bool {
        pieces.ownShortcut != nil && pieces.phone?.link.isPaired == true && !coordinator.madePhoneKeys && !coordinator.heardFromPhone
    }

    /// It has its key inside, so that key has to stay, also if the user presses it another day.
    func shortcutWasAdded() {
        guard case .open = phoneShortcut else { return }
        keepAddedShortcut()
    }

    private func keepAddedShortcut() {
        phoneShortcut = .added
        coordinator.madePhoneKeys = false
        pieces.ownShortcut?.clean()
    }

    func openShortcutAgain() {
        addsShortcut = true
        phoneShortcut = .making
    }

    /// The file has the key inside, so it goes as soon as macOS's window is closed or the user leaves the page. Only one that
    /// was sent stays a little: macOS can say so before it has read the file. The iPhone's step ending or Yawn quitting deletes it too.
    func sendShortcut() async -> PhoneSending {
        guard let own = pieces.ownShortcut, let airDrop = pieces.airDrop, pieces.phone?.link.isPaired == true, removal == .no else { return .notPossible }
        guard let file = try? await own.file() else { return Task.isCancelled ? .closed : .notPossible }
        let end = Task.isCancelled ? .closed : await airDrop(file)
        if end == .sent {
            Task { [clock = pieces.clock] in
                try? await clock.sleep(90)
                own.delete(file)
            }
        } else { own.delete(file) }
        return end
    }

    func useCodeForPhone() { usesPhoneCode = true }

    func replaceOtherMac() { mayReplacePhone = true }

    func setUpPhoneAgain(newKey: Bool) {
        guard pieces.phone != nil, removal == .no else { return }
        phoneStepIsOpen = true
        phoneShortcut = lacksOnlyPress && !newKey ? .added : nil
        makesNewKey = newKey
        show(.waiting, for: .phone)
    }

    /// Someone who only looked at the code is still set up, or still has it off.
    func closePhoneStep() {
        guard phoneStepIsOpen else { return }
        phoneStepIsOpen = false
        makesNewKey = false
        if let turnedPhoneOn, (coordinator.lastPress ?? .distantPast) < turnedPhoneOn { settings.wakesFromPhone = false }
        turnedPhoneOn = nil
        Task { forgetUnusedKeys(); await checkSteps() }
    }

    func openHelp(for step: SetupStep) {
        switch step {
        case .keepAwake, .phone: break      // macOS's own password window or the iPhone's page is all there is
        case .claude: pieces.open(.claude)
        case .codex: pieces.open(.codex)
        }
    }

    var claudeIsInTerminal: Bool { pieces.installedAgents()[.claude] == .command }
    func openRemoteControl(for agent: AgentKind) { pieces.openRemoteControl(agent) }

    // MARK: - Removing

    func remove() async {
        // The helper would come after Yawn is gone.
        if settingUpBlocker != nil { return }
        if removing == nil, removal == .no {
            removal = .running
            removing = Task {
                let end = await takeAway()
                (removing, removal) = (nil, end)
            }
        }
        await removing?.value
    }

    /// Returns how it ended. That is `no` if the user said no to macOS and nothing changed.
    private func takeAway() async -> Removal {
        var left: [String] = []
        // First, because the user can still change their mind at the password window. It gives sleep back too.
        var helperGone = true
        do { try await pieces.blocker.uninstall() } catch BlockerError.cancelled { return .no } catch {
            helperGone = false
            left.append("Yawn's helper is still on this Mac. It does nothing without Yawn.")
        }
        removed = true
        popUps?.stop()
        stopWatching()
        pieces.updates?.forget()
        do { if pieces.login.state != .off { try pieces.login.turnOff() } } catch {
            left.append("Remove Yawn in System Settings, under General > Login Items.")
        }
        let released = await coordinator.stop()
        // Ask macOS itself rather than trusting the helper's word. It may need a few seconds.
        for _ in 0..<10 where pieces.sleepIsOff() == true { try? await pieces.clock.sleep(1) }
        let off = pieces.sleepIsOff()
        if off == true || off == nil && !(released && helperGone) {
            left.insert("Sleep may still be turned off. If no other app does that, run this in Terminal: sudo pmset -a disablesleep 0", at: 0)
        }

        await refreshing?.value
        var hooksGone = true
        for agent in AgentKind.allCases {
            do { try await Task.detached { [hooks = pieces.hooks] in try hooks.uninstall(for: agent) }.value } catch {
                hooksGone = false
                left.append("Yawn is still in \(agent == .claude ? "Claude Code" : "Codex")'s settings. That does nothing once the app is gone.")
            }
        }

        forgetting?.cancel()
        await forgetting?.value
        pieces.ownShortcut?.clean()
        let usedPhone = pieces.phone?.link.isPaired == true || coordinator.heardFromPhone
        // Opened in Shortcuts, but never added. The one with the code comes another way, so nobody knows about that one.
        let hasNoShortcut = coordinator.madePhoneKeys && !coordinator.heardFromPhone && phoneShortcut != .code
            ? await pieces.ownShortcut?.isThere() == false : false
        // The iPhone may wake another Mac by now, and then it still needs the shortcut.
        let deleteShortcut = "Delete the Wake Mac shortcut on your iPhone."
        var shortcut: String?
        do {
            switch try await pieces.phone?.link.unpair() {
            case true?: if !hasNoShortcut { shortcut = deleteShortcut }
            case false?: break
            case nil: if usedPhone { shortcut = "If your iPhone doesn’t wake another Mac, delete its Wake Mac shortcut." }
            }
        } catch {
            shortcut = "If your iPhone doesn’t wake another Mac, delete its Wake Mac shortcut, and “yawn-pairing.json” from Shortcuts in iCloud Drive."
        }

        // Which entries in the agents' settings are Yawn's is only worth keeping if some are left there.
        // Yawn's own go either way, above all the iPhone's keys.
        let own = ["state.json", "events", "iphone.json", "iphone-next.json", "messages.json", "server.txt"]
        let saved = hooksGone ? [pieces.folder] : own.map { pieces.folder.appending(path: $0) }
        saved.forEach { try? FileManager.default.removeItem(at: $0) }
        if FileManager.default.fileExists(atPath: pieces.folder.path) {
            left.append("Some of Yawn's files are left in \(pieces.folder.path).")
        }
        pieces.forgetPreferences()
        readPairing()

        // Before the user reads anything. They may close the window, restart the Mac or leave it open for days, and a new Yawn
        // may be in the same place by then. This one runs on from the Trash.
        var inTrash = true
        do { try pieces.trashYawn() } catch { inTrash = false }
        if left.isEmpty, inTrash {
            if shortcut == deleteShortcut { return .done("Now delete the Wake Mac shortcut on your iPhone.") }
            // If macOS didn't say anything about sleep, neither does Yawn.
            return .done(shortcut ?? (off == false ? "Your Mac goes to sleep as usual again." : "The app is in the Trash."))
        }
        if let shortcut { left.append(shortcut) }
        if !inTrash { left.append("Click Done, then drag Yawn to the Trash.") }
        return .left(left)
    }
}

enum SetupProblem: LocalizedError {
    case helperSilent, hookGone(AgentKind)
    var errorDescription: String? {
        switch self {
        case .helperSilent: "macOS didn't start Yawn's helper. Try again, or restart your Mac first."
        case .hookGone(let agent): "Something removed Yawn from \(agent == .claude ? "Claude Code" : "Codex")'s settings again. Try again."
        }
    }
}
