import Foundation
import YawnCore

/// Installs the helper and removes it. Tests use a fake.
protocol HelperInstalling: Sendable {
    /// `ready` means that the helper is installed and only root could have changed it. It
    /// doesn't mean that the helper works.
    func status() -> BlockerStatus
    func install() async throws
    /// Throws if Yawn's helper might still keep normal sleep off afterwards.
    func remove() async throws
    /// Anything of the helper still on this Mac, working or not.
    func leftovers() -> Bool
    /// The user turned it off in System Settings. Then macOS doesn't start it, and only the user can change that, there.
    func isSwitchedOff() -> Bool
}

extension HelperInstalling { func isSwitchedOff() -> Bool { false } }

/// Whether there is anything at this path. A broken link counts too.
func isPresent(_ path: String) -> Bool {
    var info = stat()
    return lstat(path, &info) == 0
}

/// Keeps the Mac awake through Yawn's root helper, which is installed once the user has given an admin password. Renew
/// holds from the main actor: if the app hangs, the renewals stop and the helper restores normal sleep.
public actor HelperSleepBlocker: SleepBlocking {
    private let installer: any HelperInstalling
    private let link: any HelperLinking
    /// A separate connection to the helper for `keep`. If something goes wrong with it, that can't end a hold.
    private let keepLink: any HelperLinking
    /// Two more for `allowSleep` and `setWake`, for the same reason.
    private let allowLink: any HelperLinking, wakeLink: any HelperLinking
    static let holdTries = 3

    private var wantsHold = false
    /// Counts what was asked for, so an old hold is never tried again after a release.
    private var request = 0
    private var helperAnswered = true, helperIsOld = false
    /// The connection and the wake that Yawn last asked the helper for, so that a newly
    /// installed helper can get them too.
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

    /// Whether the marker file exists, with which the helper notes that it turned normal sleep
    /// off. Also true if Yawn can't check that.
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
        // A helper that is old or silent, usually after an app update, is replaced.
        if status == .ready {
            let found = await check()
            if found == .works { return }
            // A new one wouldn't be started either.
            if found == .silent, installer.isSwitchedOff() { throw HelperError.switchedOff }
        }
        try await installer.install()
        helperIsOld = false     // during a hold, only its next renewal asks the helper again
        Task { await tellNewHelper() }      // not awaited: if the new helper doesn't start, the user hears that sooner
    }

    /// Gives the new helper the connection to keep alive and the planned wake, which ended with the old
    /// one. Yawn would repeat both within a minute. But the user may close the lid right after the
    /// password, and then nothing could wake the Mac.
    private func tellNewHelper() async {
        for _ in 0..<2 {        // the first try may fail, see `setWake`
            guard let kept else { break }
            do { try await keep(kept); break } catch {}
        }
        if let wake { try? await setWake(wake) }
    }

    /// Throws `BlockerError.refused` if one of the helper's safety limits is reached: battery at 10% or less, even
    /// on the charger, this `heat`, or battery or heat unreadable for 10 s. Also if the helper couldn't turn normal
    /// sleep off. Yawn should then release, and ask for sleep if the lid is closed. Throws
    /// `BlockerError.notOnScreen` if Yawn's user isn't on screen now.
    public func hold(until heat: Heat) async throws { try await setBlocked(true, heat >= .critical ? .veryHot : .hot) }

    public func setBlocked(_ blocked: Bool) async throws { try await setBlocked(blocked, .hot) }

    private func setBlocked(_ blocked: Bool, _ heat: HeatLimit) async throws {
        wantsHold = blocked
        request += 1
        guard blocked else {
            // Without an installed helper there is no hold to end. A helper that is
            // stopped restores normal sleep first.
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

    /// After a try without an answer, the next one uses a new connection, and the helper keeps the hold of a lost
    /// connection for a few seconds. So if a try worked but its answer came too late, the next one simply takes the
    /// hold over. Release and sleep are never tried twice here, because a late sleep could undo a wake.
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

    /// Has the helper keep this connection alive while the Mac sleeps, in place of the one before. Nil ends that.
    /// Repeat this now and then, because the helper may have been restarted. It ends by itself if Yawn quits or dies.
    /// If this fails, the iPhone may not be able to wake this Mac, but nothing else is affected.
    public func keep(_ connection: KeptConnection?) async throws {
        kept = connection
        if isInstalled { try await keepLink.send(.keepConnection, connection?.ends) } else if connection != nil { throw HelperError.noAnswer }
    }

    /// Turns normal sleep back on, no matter which app turned it off. Only call this if the user asked for exactly
    /// that. If Yawn is holding the Mac awake, normal sleep comes back when that ends.
    public func allowSleep() async throws {
        guard isInstalled else { throw HelperError.noAnswer }
        // If the helper was replaced since the last time, the first try may fail, and the second one then reaches the
        // new helper. Asking twice does no harm.
        do { try await allowLink.send(.allowSleep) } catch HelperError.noAnswer { try await allowLink.send(.allowSleep) }
    }

    /// If the helper was replaced or restarted, the first try may fail, and the second one then reaches the new helper.
    public func setWake(_ date: Date?) async throws {
        wake = date
        guard isInstalled else {
            if date != nil { throw HelperError.noAnswer }
            return
        }
        let time = date.map { UInt64(max(0, $0.timeIntervalSince1970)) }
        do { try await wakeLink.setWake(at: time) } catch HelperError.noAnswer { try await wakeLink.setWake(at: time) }
    }

    /// Removes the helper, for removing Yawn. Ends the hold first. Throws if normal sleep might still be off because of
    /// Yawn, or if something is left behind. Asks for the password again, so say that beside the button. If nothing of
    /// the helper is on this Mac, nothing is removed.
    public func uninstall() async throws {
        try? await setBlocked(false)
        try? await setWake(nil)
        guard installer.leftovers() else { return }
        try await installer.remove()
        if installer.leftovers() { throw HelperError.leftBehind }
    }

    private enum Check { case works, old, silent }

    /// Asking for a release is a harmless way to check the helper, but only while Yawn doesn't want a hold. During a
    /// hold, the helper's last answer counts.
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

/// A connection that the helper can keep alive during sleep. It has to be IPv4 to port 443,
/// because nothing else was ever seen to work.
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
