import Foundation
import os
import YawnCore

public enum PhoneLinkError: LocalizedError, Equatable {
    /// The relay must use https, except on this Mac itself.
    case badRelay
    /// The secrets can't be read or saved, with the reason macOS gave.
    case cannotSave(Int32)
    /// The pairing file in iCloud Drive holds another Mac's key. Only `pair(takingOver: true)` replaces it.
    case pairedWithAnotherMac
    /// There is no Shortcuts folder in iCloud Drive.
    case noShortcutsFolder
    /// macOS or the user keeps Yawn out of iCloud Drive.
    case folderNotAllowed

    /// Shown to the user as it is.
    public var errorDescription: String? {
        switch self {
        case .badRelay: "This copy of Yawn isn't complete. Download it again."
        case .cannotSave: "macOS didn't let Yawn save the pairing. Restart your Mac, then try again."
        case .pairedWithAnotherMac: "Your iPhone already wakes another Mac. Use this Mac instead, or keep the other one."
        case .noShortcutsFolder: "Turn on iCloud Drive in System Settings, open the Shortcuts app once, then try again."
        case .folderNotAllowed: "Allow Yawn to use iCloud Drive in System Settings, under Privacy & Security, then try again."
        }
    }
}

/// The Mac's side of "Wake from iPhone": pairing, the connection to the relay and the checks on what arrives.
public final class PhoneLink: PhoneLinking {
    /// A message that was accepted, and what was answered once that is known.
    private struct Answered {
        let message: Data, at: Double
        var answer: String?
    }

    private struct State {
        var connection: Connection?
        /// The key of that connection.
        var key: String?
        var answer: (@Sendable (PhoneEvent) async -> PhoneReply)?
        /// Nil until it was read from disk.
        var check: MessageCheck?
        var answered: [Answered] = []
        /// Nil while disconnected.
        var live: LiveConnection?
        var isPaired: Bool?
        /// Goes up with every `connect`, so an older plan to try again does nothing.
        var turn = 0
        var listeners: [UUID: AsyncStream<PhoneEvent>.Continuation] = [:]
        var liveListeners: [UUID: AsyncStream<LiveConnection?>.Continuation] = [:]

        func tell(_ event: PhoneEvent) { listeners.values.forEach { $0.yield(event) } }
        mutating func set(_ new: LiveConnection?) {
            live = new
            tell(.connected(new != nil))
            liveListeners.values.forEach { $0.yield(new) }
        }
    }

    /// Yawn's server. The user may have chosen another one.
    let usual: URL
    private let own: OSAllocatedUnfairLock<URL?>
    /// Missing or empty for Yawn's.
    private let ownFile: URL
    private var relay: URL { ownServer ?? usual }
    private let region: String?, folder: URL, history: URL
    /// `next` holds new secrets until the pairing file has them. See `current`.
    private let store: any SecretStore, next: any SecretStore, clock: Clock, anchors: [SecCertificate]?, readAgain: Double
    private let log: @Sendable (String) -> Void
    private let state = OSAllocatedUnfairLock(initialState: State())
    /// Pairing, starting and stopping, one after the other.
    private let queue = DispatchQueue(label: "Yawn iPhone link", qos: .userInitiated)
    private static let lane = "main"
    /// For how long, and how many. The relay asks again within 20 s and passes on 6 messages a minute.
    private static let keepAnswers = (seconds: 60.0, count: 10)

    /// Without a `region`, the relay settles near whoever connects first, which is this Mac.
    /// `pairingFolder` is the Shortcuts folder in iCloud Drive. It must already exist.
    /// `supportFolder` is Yawn's own, for the secrets and for which messages it has had.
    public convenience init(relay: URL, region: String? = nil, pairingFolder: URL,
                            supportFolder: URL = .applicationSupportDirectory.appending(path: "Yawn")) throws {
        try self.init(relay: relay, region: region, pairingFolder: pairingFolder, supportFolder: supportFolder,
                      store: FileStore(folder: supportFolder), next: FileStore(folder: supportFolder, name: FileStore.nextName))
    }

    init(relay: URL, region: String? = nil, pairingFolder: URL, supportFolder: URL, store: any SecretStore, next: any SecretStore, clock: Clock = Clock(),
         anchors: [SecCertificate]? = nil, readAgain: Double = 60, log: @escaping @Sendable (String) -> Void = macOSLog) throws {
        guard relay.scheme == "https" && relay.host() != nil || relay.scheme == "http" && relay.host() == "127.0.0.1" else {
            throw PhoneLinkError.badRelay
        }
        usual = relay; self.region = region; folder = pairingFolder
        ownFile = supportFolder.appending(path: "server.txt")
        own = .init(initialState: (try? String(contentsOf: ownFile, encoding: .utf8)).flatMap(Server.address))
        self.store = store; self.next = next; self.clock = clock; self.anchors = anchors; self.readAgain = readAgain; self.log = log
        history = supportFolder.appending(path: "messages.json")
    }

    deinit { state.withLock { $0.connection?.stop() } }

    // MARK: Pairing

    /// Reads the file only the first time.
    public var isPaired: Bool {
        if let known = state.withLock({ $0.isPaired }) { return known }
        guard let found = try? store.load() != nil else { return false }
        return state.withLock { state in
            let answer = state.isPaired ?? found
            state.isPaired = answer
            return answer
        }
    }

    /// Writes the file the iPhone shortcut reads, making the secrets first if there are none.
    /// `replacing` makes new ones. The shortcut reads the file each time it runs, so the user's own iPhone goes on working,
    /// while a copy of the old ones is refused from the moment this starts.
    /// Throws `pairedWithAnotherMac` if the file belongs to another Mac, unless `takingOver`.
    public func pair(replacing: Bool = false, takingOver: Bool = false) async throws {
        try await inOrder { [self] in
            let old = try current()
            if !takingOver, let key = try PairingFile.key(in: folder), key != old?.key { throw PhoneLinkError.pairedWithAnotherMac }
            var secrets = try replacing ? .random() : old ?? .random()
            let isNew = secrets.key != old?.key
            secrets.hasFile = true
            let base = relay.absoluteString.trimmingCharacters(in: ["/"])
            let file = PairingFile(url: base, key: secrets.key, pass: secrets.pass, region: region ?? "", lane: Self.lane)
            if isNew { state.withLock { disconnect(&$0) } }
            do {
                if isNew { try next.save(secrets) } else if secrets != old { try store.save(secrets) }
                try file.write(to: folder)
                if isNew { _ = try current() }
            } catch {
                if !isNew, let old, secrets != old { try? store.save(old) }     // there still is no file
                if isNew { connect() }      // with whichever secrets the file has now
                throw error
            }
            // `current` may just have found that newer secrets count than the ones it connected with.
            connect(for: secrets)
        }
    }

    /// Makes the secrets if there are none, for a shortcut that has them inside. It writes no pairing file.
    /// `replacing` makes new ones. If this Mac has written a file before, that gets them too. Answers whether there is one.
    @discardableResult public func makeKeys(replacing: Bool = false) async throws -> Bool {
        let hasFile = try await inOrder { [self] in
            guard let old = try current(), old.hasFile else { return false }
            return switch PairingFile.presence(in: folder) {
            case .here: (try? PairingFile.key(in: folder)) == old.key       // or another Mac took it over
            case .missing: false
            case .notDownloaded, .unknown: true
            }
        }
        if hasFile, replacing {
            try await pair(replacing: true)
            return true
        }
        try await inOrder { [self] in
            let old = try current()
            var secrets = try replacing ? .random() : old ?? .random()
            let isNew = secrets.key != old?.key
            secrets.hasFile = hasFile
            if isNew { state.withLock { disconnect(&$0) } }
            if secrets != old {
                do { try store.save(secrets) } catch {
                    if isNew { connect() }
                    throw error
                }
                try next.delete()
            }
            if isNew { forgetMessages() }
            connect(for: secrets)
        }
        return hasFile
    }

    /// Nil while this Mac uses Yawn's server.
    public var ownServer: URL? { own.withLock { $0 } }

    /// Moves to another server, or with nil back to Yawn's. See `server(at:)`. Wake Mac has the old address inside, so the keys
    /// go too, and the iPhone has to be set up again. If this fails, the server stays as it was.
    public func use(_ server: URL?) async throws {
        try await inOrder { [self] in
            // On the disk before anything goes, but in place only after the keys are gone. Otherwise, if Yawn was stopped in
            // between, it would wait at the new server for an iPhone that still asks the old one.
            let new = ownFile.appendingPathExtension("new")
            do {
                try FileManager.default.createDirectory(at: ownFile.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try Data((server?.absoluteString ?? "").utf8).write(to: new)
                try removePairing()
                guard rename(new.path, ownFile.path) == 0 else { throw PhoneLinkError.cannotSave(errno) }
            } catch {
                try? FileManager.default.removeItem(at: new)
                throw error
            }
            own.withLock { $0 = server }
        }
    }

    /// Only used inside `inOrder`.
    private func connect(for secrets: Secrets) {
        let isConnecting = state.withLock { $0.isPaired = true; return $0.connection != nil && $0.key == secrets.key }
        if !isConnecting { connect() }
    }

    /// What goes into a shortcut that needs no pairing file.
    func inside() async throws -> (address: String, key: String, pass: String) {
        try await inOrder { [self] in
            guard let secrets = try current() else { throw PhoneLinkError.cannotSave(ENOENT) }
            return (relay.absoluteString.trimmingCharacters(in: ["/"]), secrets.key, secrets.pass)
        }
    }

    /// What was accepted with other secrets says nothing about these.
    private func forgetMessages() {
        state.withLock { state in
            state.check = MessageCheck(now: clock.now())
            state.answered = []
            save(state.check)
        }
    }

    /// The secrets that count. If Yawn was stopped while it made new ones, the pairing file decides: the iPhone has what
    /// is in there. Without a file, for example while iCloud Drive is off, the new ones are kept until there is one again.
    /// Only used inside `inOrder`.
    private func current() throws -> Secrets? {
        if let new = try next.load() {
            PairingFile.removeUnfinished(in: folder)
            guard let key = try PairingFile.key(in: folder) else { return try store.load() }
            if key == new.key {
                try store.save(new)
                forgetMessages()
            }
            try next.delete()
        }
        return try store.load()
    }

    /// Disconnects and removes everything `pair` made, but never another Mac's file. Safe to call again. Answers whether
    /// the iPhone button was this Mac's until now, or nil if there is no telling, for example because iCloud Drive is off.
    @discardableResult public func unpair() async throws -> Bool? { try await inOrder { [self] in try removePairing() } }

    /// Like `unpair`, unless a press has arrived since the keys were made. Answers whether they are gone.
    public func unpairIfUnused() async throws -> Bool {
        try await inOrder { [self] in
            // Decided together with `handle`: a press either came first and keeps the keys, or gets no answer.
            let (isUsed, check) = state.withLock { state in
                // Not read yet if Yawn was only just opened.
                let check = state.check ?? MessageCheck(saved: try? Data(contentsOf: history), now: clock.now())
                guard !check.hasAccepted else { return (true, check) }
                state.check = nil
                return (false, check)
            }
            if isUsed { return false }
            do { try removePairing() } catch {
                state.withLock { if $0.isPaired != false { $0.check = check } }
                throw error
            }
            return true
        }
    }

    /// Only used inside `inOrder`.
    @discardableResult private func removePairing() throws -> Bool? {
        // The file goes first: without the key there is no telling whose it is. Without one, iCloud Drive is left alone,
        // because macOS may ask the user about that.
        let secrets = try current(), ours = secrets?.key, hasFile = secrets?.hasFile == true
        let now = try hasFile ? PairingFile.key(in: folder) : ours
        if hasFile, let now, now == ours {
            try FileManager.default.removeItem(at: folder.appending(path: PairingFile.name))
            PairingFile.removeUnfinished(in: folder)
        }
        try next.delete()
        try store.delete()
        state.withLock { $0.isPaired = false; $0.check = nil; $0.answered = [] }
        connect()
        do { try FileManager.default.removeItem(at: history) } catch CocoaError.fileNoSuchFile {}
        return now.map { $0 == ours }
    }

    /// Another Mac may have taken over the iPhone button since this one was paired. `missing` also counts a damaged file.
    /// `unknown` if it isn't downloaded yet, or this Mac's own new secrets still wait for it. Changes nothing.
    public func owner() async -> ButtonOwner { await owner(presence: PairingFile.presence) }

    func owner(presence: @escaping @Sendable (URL) -> PairingFile.Presence) async -> ButtonOwner {
        (try? await inOrder { [self] in
            // Without secrets of its own, this Mac leaves iCloud Drive alone. See `unpair`.
            guard let secrets = try store.load(), try next.load() == nil else { return .unknown }
            guard secrets.hasFile else { return .thisMac }
            let ours = secrets.key
            switch presence(folder) {
            case .here: return try PairingFile.key(in: folder).map { $0 == ours ? .thisMac : .anotherMac } ?? .missing
            case .missing: return .missing
            case .notDownloaded:
                try? FileManager.default.startDownloadingUbiquitousItem(at: folder.appending(path: PairingFile.name))   // for the next look
                return .unknown
            case .unknown: return .unknown
            }
        }) ?? .unknown
    }

    /// Runs one change at a time, away from the caller's thread: iCloud Drive can be slow.
    private func inOrder<Answer: Sendable>(_ work: @escaping @Sendable () throws -> Answer) async throws -> Answer {
        try await withCheckedThrowingContinuation { done in
            queue.async {
                done.resume(with: Result(catching: work).mapError { error in
                    if case PhoneLinkError.cannotSave(let reason) = error, DiskIsFull.isReason(reason) { return DiskIsFull() }
                    return DiskIsFull.caused(error) ? DiskIsFull() : error
                })
            }
        }
    }

    // MARK: PhoneLinking

    public func events() -> AsyncStream<PhoneEvent> {
        AsyncStream { continuation in
            let id = UUID()
            continuation.onTermination = { [weak self] _ in self?.state.withLock { $0.listeners[id] = nil } }
            state.withLock {
                $0.listeners[id] = continuation
                continuation.yield(.connected($0.live != nil))
            }
        }
    }

    /// The connection that is up, now and whenever it changes, or nil while there is none.
    public func liveConnections() -> AsyncStream<LiveConnection?> {
        AsyncStream { continuation in
            let id = UUID()
            continuation.onTermination = { [weak self] _ in self?.state.withLock { $0.liveListeners[id] = nil } }
            state.withLock {
                $0.liveListeners[id] = continuation
                continuation.yield($0.live)
            }
        }
    }

    /// Before pairing this waits, and connects as soon as `pair` is called.
    public func start(answer: @escaping @Sendable (PhoneEvent) async -> PhoneReply) async {
        try? await inOrder { [self] in
            state.withLock { $0.answer = answer }
            connect()
        }
    }

    public func stop() async {
        try? await inOrder { [self] in
            state.withLock { $0.answer = nil }
            connect()
        }
    }

    /// Makes sure the connection still works, for right before the Mac is allowed to sleep.
    public func check() { state.withLock { $0.connection?.check() } }

    /// For tests: looks at the clock now instead of at the next tick.
    func poke() { state.withLock { $0.connection?.poke() } }

    private func save(_ check: MessageCheck?) {
        try? FileManager.default.createDirectory(at: history.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(check).write(to: history, options: .atomic)
    }

    /// Replaces the current connection with one for the current secrets, or with none when stopped. Only used inside `inOrder`.
    private func connect(failures: Int = 0) {
        let secrets: Secrets?, failed: Bool
        do { (secrets, failed) = (try current(), false) } catch { (secrets, failed) = (nil, true) }
        let relay = relay, turn = state.withLock { state in
            state.turn += 1
            return state.turn
        }
        // Not being able to read them is not the same as not being paired. And with new ones still waiting for the pairing
        // file, the old ones may be what the iPhone no longer has.
        if failed || (try? next.load()) != nil {
            // Wall time, so a wake after a long sleep tries at once.
            queue.asyncAfter(wallDeadline: .now() + min(3600, readAgain * pow(2, Double(failures)))) { [weak self] in
                guard let self, self.state.withLock({ $0.turn == turn && $0.answer != nil }) else { return }
                connect(failures: failures + 1)
            }
        }
        state.withLock { state in
            disconnect(&state)
            if !failed { state.isPaired = secrets != nil }
            guard state.answer != nil, let secrets else { return }
            if state.check == nil {
                state.check = MessageCheck(saved: try? Data(contentsOf: history), now: clock.now())
                save(state.check)
            }
            let address = Connection.Address(url: relay, lane: Self.lane, region: region, pass: secrets.pass, anchors: anchors)
            let id = Box()
            let connection = Connection(address, clock: clock, log: log) { [weak self] in self?.handle($0, from: id, key: secrets.key) ?? false }
            id.connection = connection
            (state.connection, state.key) = (connection, secrets.key)
            connection.start()
        }
    }

    /// From here on, nothing that is still on its way over the old connection counts, and no answer to it goes out.
    private func disconnect(_ state: inout State) {
        state.connection?.stop()
        state.connection = nil
        if state.live != nil { state.set(nil) }
    }

    /// Returns whether a message was a genuine new one.
    private func handle(_ event: Connection.Event, from id: Box, key: String) -> Bool {
        state.withLock { state in
            // A connection that was just replaced has nothing more to say.
            guard let connection = state.connection, connection === id.connection else { return true }
            switch event {
            case .up(let live): state.set(live)
            case .down: state.set(nil)
            case .message(let text):
                let now = clock.now(), uptime = clock.uptime, message = Data(text.utf8)
                state.answered.removeAll { uptime - $0.at > Self.keepAnswers.seconds }
                if let repeated = state.answered.first(where: { $0.message == message }) {
                    // After a reconnect the relay asks again, because the first answer may be lost. That is no new wake.
                    log("the same press again")
                    if let text = repeated.answer { connection.send(text) }  // otherwise it is still being made
                    return false
                }
                guard let request = state.check?.accept(text, key: key, now: now) else {
                    log("ignored something")
                    return false
                }
                log("press")
                save(state.check)
                guard let ask = state.answer else { return true }
                // Told first, so the app can hold the Mac awake while the answer is made.
                let wake = PhoneEvent.wake(Date(timeIntervalSince1970: now), byHand: request.isByHand(key: key))
                state.tell(wake)
                state.answered = (state.answered + [Answered(message: message, at: uptime)]).suffix(Self.keepAnswers.count)
                Task { [weak self, log] in
                    guard let text = answer(to: request.nonce, with: await ask(wake), key: key) else { return }
                    self?.state.withLock { state in
                        guard state.key == key else { return }      // there is a new one since
                        if let index = state.answered.firstIndex(where: { $0.message == message }) { state.answered[index].answer = text }
                        state.connection?.send(text)
                        log("answered")
                    }
                }
            }
            return true
        }
    }
}

/// Lets a connection's own callback know which connection it belongs to.
private final class Box: @unchecked Sendable { weak var connection: Connection? }
