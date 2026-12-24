import Foundation
import YawnCore

/// Gets the helper onto the Mac and off it again. Tests use a fake.
protocol HelperInstalling: Sendable {
    /// `ready` means macOS has it and may run it, not that it works.
    func status() -> BlockerStatus
    func install() async throws
    /// Throws if Yawn's block might still be on afterwards.
    func remove() async throws
    /// Anything of the helper still on this Mac, working or not.
    func leftovers() -> Bool
    /// The user turned it off in System Settings. Then macOS doesn't start it, and only the user can change that, there.
    func isSwitchedOff() -> Bool
}

extension HelperInstalling { func isSwitchedOff() -> Bool { false } }

/// Sees broken links too.
func isPresent(_ path: String) -> Bool {
    var info = stat()
    return lstat(path, &info) == 0
}

/// Keeps the Mac awake through the root helper, which macOS installs after the user gave their password once.
/// Renew holds from the main actor: if the app hangs, renewals stop and the helper restores normal sleep.
public actor HelperSleepBlocker: SleepBlocking {
    private let installer: any HelperInstalling
    private let link: any HelperLinking
    /// Its own connection to the helper, so nothing that goes wrong with this can end a hold.
    private let keepLink: any HelperLinking
    /// Two more, for the same reason.
    private let allowLink: any HelperLinking, wakeLink: any HelperLinking
    static let holdTries = 3

    private var wantsHold = false
    /// Counts what was asked for, so an old hold is never tried again after a release.
    private var request = 0
    private var helperAnswered = true, helperIsOld = false
    /// What the helper was last asked for besides holding, for the next helper.
    private var kept: KeptConnection?, wake: Date?

    public init() {
        self.init(installer: AdminInstaller(), link: XPCHelperLink(service: HelperWire.installedLabel),
                  keepLink: XPCHelperLink(service: HelperWire.installedLabel), allowLink: XPCHelperLink(service: HelperWire.installedLabel),
                  wakeLink: XPCHelperLink(service: HelperWire.installedLabel))
    }

    init(installer: any HelperInstalling, link: any HelperLinking, keepLink: any HelperLinking, allowLink: (any HelperLinking)? = nil,
         wakeLink: (any HelperLinking)? = nil) {
        self.installer = installer
        self.link = link
        self.keepLink = keepLink
        self.allowLink = allowLink ?? keepLink
        self.wakeLink = wakeLink ?? keepLink
    }

    /// Whether the helper's note is there that it turned sleep off, or can't be looked for.
    public static func mayHaveTurnedSleepOff() -> Bool { mayHaveTurnedSleepOff(RootFiles()) }
    static func mayHaveTurnedSleepOff(_ files: RootFiles) -> Bool {
        var info = stat()
        return lstat(files.marker, &info) == 0 || errno != ENOENT
    }

    /// Only if there is something to remove.
    public nonisolated var removingNeedsPassword: Bool { installer.leftovers() }
    nonisolated var isInstalled: Bool { installer.status() == .ready }

    /// "Installed" doesn't prove macOS can start the helper, so this only says ready if the helper answered.
    public func status() async -> BlockerStatus {
        let status = installer.status()
        guard status == .ready else { return status }
        switch await check() {
        case .works: return .ready
        case .old: return .outdated
        case .silent: return .unavailable("Yawn's helper is installed but isn't answering.")
        }
    }

    public func prepare() async throws {
        let status = installer.status()
        if case .unavailable(let reason) = status { throw HelperUnavailable(reason: reason) }
        // One that is old or silent, usually after an app update, is replaced.
        if status == .ready {
            let found = await check()
            if found == .works { return }
            // A new one wouldn't be started either.
            if found == .silent, installer.isSwitchedOff() { throw HelperError.switchedOff }
        }
        try await installer.install()
        helperIsOld = false     // during a hold, only the next one asks again
        Task { await tellNewHelper() }      // if it doesn't start, the user hears that sooner
    }

    /// The old one took the iPhone's connection and the planned wake with it. Yawn would repeat both within a minute, but the user
    /// may close the lid right after the password, and then nothing could wake the Mac.
    private func tellNewHelper() async {
        for _ in 0..<2 {        // it may hang up once, see `setWake`
            guard let kept else { break }
            do { try await keep(kept); break } catch {}
        }
        if let wake { try? await setWake(wake) }
    }

    /// Throws `BlockerError.refused` if the helper's own limits forbid it: battery at 10% or less, even on
    /// the charger, `heat`, or battery or heat unreadable for 10 s. The app should then release, and sleep if the
    /// lid is closed.
    /// Throws `BlockerError.notOnScreen` if another user is on screen now.
    public func hold(until heat: Heat) async throws { try await setBlocked(true, heat >= .critical ? .veryHot : .hot) }

    public func setBlocked(_ blocked: Bool) async throws { try await setBlocked(blocked, .hot) }

    private func setBlocked(_ blocked: Bool, _ heat: HeatLimit) async throws {
        wantsHold = blocked
        request += 1
        guard blocked else {
            // Without a running helper nothing is held. It restores normal sleep when it is stopped.
            if isInstalled { try await link.send(.release) }
            return
        }
        do {
            try await hold(request, heat)
            helperAnswered = true
        } catch HelperError.refused {
            helperAnswered = true
            throw BlockerError.refused
        } catch HelperError.notOnScreen {
            helperAnswered = true
            throw BlockerError.notOnScreen
        } catch {
            helperAnswered = false
            throw error
        }
    }

    /// Every try gets a new connection, and the helper keeps a lost connection's hold for a few seconds. So a try that
    /// worked but answered too late is simply taken over by the next one. Release and sleep are never tried twice:
    /// a late sleep could undo a wake.
    private func hold(_ mine: Int, _ heat: HeatLimit) async throws {
        for left in (0..<Self.holdTries).reversed() {
            do {
                helperIsOld = try await link.hold(until: heat) < HelperWire.version
                return
            } catch HelperError.noAnswer where left > 0 && request == mine {}
        }
    }

    /// Releases first. Only call this with the lid closed.
    public func sleepNow() async throws {
        wantsHold = false
        request += 1
        try await link.send(.sleepNow)
    }

    /// Has the helper keep this connection alive while the Mac sleeps, in place of the one before, or let go. Ask again
    /// now and then, because the helper may have been restarted. It ends by itself if Yawn does. A failure means the
    /// iPhone may not wake this Mac, and nothing else.
    public func keep(_ connection: KeptConnection?) async throws {
        kept = connection
        if isInstalled { try await keepLink.send(.keepConnection, connection?.ends) } else if connection != nil { throw HelperError.noAnswer }
    }

    /// Turns normal sleep back on, whoever turned it off. Only for a user who asked for that. While somebody's agent works, the
    /// Mac stays awake until that ends.
    public func allowSleep() async throws {
        guard isInstalled else { throw HelperError.noAnswer }
        // The helper may have been replaced since the last time, which only shows when it is asked. Asking twice does no harm.
        do { try await allowLink.send(.allowSleep) } catch HelperError.noAnswer { try await allowLink.send(.allowSleep) }
    }

    /// A helper that was replaced or restarted hangs up once, and then the second try reaches the new one.
    public func setWake(_ date: Date?) async throws {
        wake = date
        guard isInstalled else {
            if date != nil { throw HelperError.noAnswer }
            return
        }
        let time = date.map { UInt64(max(0, $0.timeIntervalSince1970)) }
        do { try await wakeLink.setWake(at: time) } catch HelperError.noAnswer { try await wakeLink.setWake(at: time) }
    }

    /// For removing Yawn. Releases first, and throws if Yawn's block might still be on or anything is left behind.
    /// Asks for the password again, so say that beside the button. Does nothing if there is nothing to remove.
    public func uninstall() async throws {
        try? await setBlocked(false)
        try? await setWake(nil)
        guard installer.leftovers() else { return }
        try await installer.remove()
        if installer.leftovers() { throw HelperError.leftBehind }
    }

    private enum Check { case works, old, silent }

    /// Asking for a release is a harmless way to check, but only while nothing is meant to be held.
    private func check() async -> Check {
        if wantsHold { return !helperAnswered ? .silent : helperIsOld ? .old : .works }
        do {
            helperIsOld = try await link.send(.release) < HelperWire.version
            return helperIsOld ? .old : .works
        } catch {
            return error as? HelperError == .refused ? .works : .silent
        }
    }
}

/// A connection the helper can keep alive during sleep: IPv4, to port 443. That is all that was ever seen to work.
public struct KeptConnection: Equatable, Sendable {
    let ends: ConnectionEnds

    public init?(mac: String, port: UInt16, server: String, serverPort: UInt16) {
        guard serverPort == ConnectionEnds.serverPort, let from = Self.number(mac), let to = Self.number(server) else { return nil }
        ends = ConnectionEnds(mac: from, macPort: port, server: to)
        if !ends.isOrdinary { return nil }
    }

    private static func number(_ text: String) -> UInt32? {
        var address = in_addr()
        return inet_pton(AF_INET, text, &address) == 1 ? UInt32(bigEndian: address.s_addr) : nil
    }
}

struct HelperUnavailable: LocalizedError {
    var reason: String
    var errorDescription: String? { reason }
}
