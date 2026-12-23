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
}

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
    static let holdTries = 3

    private var wantsHold = false
    /// Counts what was asked for, so an old hold is never tried again after a release.
    private var request = 0
    private var helperAnswered = true, helperIsOld = false

    public init() {
        self.init(installer: AdminInstaller(), link: XPCHelperLink(service: HelperWire.installedLabel))
    }

    init(installer: any HelperInstalling, link: any HelperLinking) {
        self.installer = installer
        self.link = link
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
        case .old: return .notInstalled
        case .silent: return .unavailable("Yawn's helper is installed but isn't answering.")
        }
    }

    public func prepare() async throws {
        let status = installer.status()
        if case .unavailable(let reason) = status { throw HelperUnavailable(reason: reason) }
        // One that is old or silent, usually after an app update, is replaced.
        if status == .ready, await check() == .works { return }
        try await installer.install()
        helperIsOld = false     // during a hold, only the next one asks again
    }

    /// Throws `BlockerError.refused` if the helper's own limits forbid it: battery at 10% or less, even on
    /// the charger, critical heat, or battery or heat unreadable for 10 s. The app should then release, and sleep if the
    /// lid is closed.
    /// Throws `BlockerError.notOnScreen` if another user is on screen now.
    public func setBlocked(_ blocked: Bool) async throws {
        wantsHold = blocked
        request += 1
        guard blocked else {
            // Without a running helper nothing is held. It restores normal sleep when it is stopped.
            if isInstalled { try await link.send(.release) }
            return
        }
        do {
            try await hold(request)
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
    private func hold(_ mine: Int) async throws {
        for left in (0..<Self.holdTries).reversed() {
            do {
                helperIsOld = try await link.send(.hold) < HelperWire.version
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

    /// For removing Yawn. Releases first, and throws if Yawn's block might still be on or anything is left behind.
    /// Asks for the password again, so say that beside the button. Does nothing if there is nothing to remove.
    public func uninstall() async throws {
        try? await setBlocked(false)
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

struct HelperUnavailable: LocalizedError {
    var reason: String
    var errorDescription: String? { reason }
}
