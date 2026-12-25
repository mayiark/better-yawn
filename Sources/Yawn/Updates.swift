import Foundation
#if UPDATES
import Sparkle
#endif

/// New versions of Yawn.
@MainActor protocol Updating: AnyObject {
    /// Off means Yawn doesn't even look for new versions. One that was already downloaded is thrown away.
    var isOn: Bool { get set }
    /// Whether this account may replace Yawn.
    var canInstall: Bool { get }
    /// `ready` is called when a new version was downloaded and checked. It gets a closure that installs that version:
    /// it quits Yawn and opens the new one. If Yawn didn't quit, the closure can be called again. If it is never
    /// called, the new version is installed when Yawn quits.
    func start(ready: @escaping (_ install: @escaping () -> Void) -> Void)
    /// Deletes what was downloaded, and what macOS saved about the servers.
    func forget()
}

/// Nil if Yawn was built without Sparkle, or without a public key in Info.plist. Then there are no
/// updates, and no switch for them.
@MainActor func realUpdates() -> (any Updating)? {
    #if UPDATES
    SparkleUpdates(.main)
    #else
    nil
    #endif
}

/// Whether this account can replace the app. Sparkle puts a new app in the place of the old one, so the folder has to
/// be writable too. Otherwise every update would need an administrator's password.
func canReplace(_ app: URL) -> Bool {
    [app, app.deletingLastPathComponent()].allSatisfy { FileManager.default.isWritableFile(atPath: $0.path) }
}

#if UPDATES
/// Sparkle finds, checks and installs the new versions. The feed's address and the key are in
/// Info.plist, see scripts/make-app.sh.
@MainActor final class SparkleUpdates: NSObject, Updating, SPUUpdaterDelegate {
    private let bundle: Bundle
    private lazy var screens = NoScreens(keeps: { [unowned self] in isOn })
    private lazy var updater = SPUUpdater(hostBundle: bundle, applicationBundle: bundle, userDriver: screens, delegate: self)
    private var ready: (@escaping () -> Void) -> Void = { _ in }
    /// Installs the new version that was downloaded. Nil if there is none.
    private var waiting: (() -> Void)?
    /// The downloaded version should be thrown away, because updates are off.
    private var isUnwanted = false
    private var again: Task<Void, Never>?
    var lookAgainAfter = Duration.seconds(600)

    init?(_ bundle: Bundle) {
        guard let key = bundle.object(forInfoDictionaryKey: "SUPublicEDKey") as? String, !key.isEmpty else { return nil }
        self.bundle = bundle
    }

    var isOn: Bool {
        get { updater.automaticallyChecksForUpdates }
        set {
            updater.automaticallyChecksForUpdates = newValue
            guard !newValue, let install = waiting else { return }
            waiting = nil
            isUnwanted = true
            install()       // only ends Sparkle's work: `updaterShouldRelaunchApplication` returns false, so nothing is installed now
        }
    }

    var canInstall: Bool { canReplace(bundle.bundleURL) }

    func start(ready: @escaping (@escaping () -> Void) -> Void) {
        self.ready = ready
        updater.httpHeaders = ["Accept-Language": "*"]     // macOS would fill in the user's languages
        do { try updater.start() } catch { NSLog("Yawn can't update itself: %@", error.localizedDescription) }
    }

    func forget() {
        guard let id = bundle.bundleIdentifier, !id.isEmpty else { return }
        // In the second, macOS notes things about the servers Sparkle talked to.
        for folder in [URL.cachesDirectory, .libraryDirectory.appending(path: "HTTPStorages")] {
            try? FileManager.default.removeItem(at: folder.appending(path: id))
        }
    }

    /// True means Yawn chooses the moment.
    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
                 immediateInstallationBlock install: @escaping () -> Void) -> Bool {
        guard isOn else { isUnwanted = true; return false }
        waiting = install
        ready { [weak self] in self?.lookAfterwards(); install() }
        return true
    }

    /// If false, Sparkle doesn't install now, but still would when Yawn quits.
    func updaterShouldRelaunchApplication(_ updater: SPUUpdater) -> Bool { isOn }

    /// Sparkle only opens Yawn again if the new version was installed. That fails if the download was deleted in the
    /// meantime. So a small shell, which goes on after Yawn has quit, opens Yawn if it isn't running ten seconds later.
    /// The shell gives up if Yawn doesn't quit.
    private func lookAfterwards() {
        let look = Process()
        look.executableURL = URL(filePath: "/bin/sh")
        look.arguments = ["-c", """
            tries=0
            while kill -0 "$1"; do tries=$((tries + 1)); [ $tries -lt 10 ] || exit; sleep 1; done
            sleep 10
            ps -xo comm= | grep -qxF "$2" || open -g "$0"
            """, bundle.bundlePath, "\(getpid())", bundle.executablePath ?? bundle.bundlePath]
        look.standardError = FileHandle.nullDevice
        try? look.run()
    }

    /// Sparkle only throws a version away if `NoScreens` answers "skip" when asked about it. So look for updates once
    /// more: with a version already downloaded, Sparkle doesn't ask the server, only `NoScreens`. Sparkle also
    /// remembers the skipped version. That has to be removed, so that the version counts again once updates are on.
    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor check: SPUUpdateCheck, error: (any Error)?) {
        waiting = nil
        if isUnwanted {
            isUnwanted = false
            updater.checkForUpdatesInBackground()
        } else {
            UserDefaults.standard.removeObject(forKey: "SUSkippedVersion")
            if let error, Self.hadNoInternet(error) { lookAgain() }
        }
    }

    /// Sparkle would wait another day. It often looks for updates right when the Mac wakes, before the Wi-Fi is back.
    /// So Yawn looks again after ten minutes. Only time awake counts, or that would also come right at the next wake.
    private func lookAgain() {
        again?.cancel()
        again = Task { [weak self, wait = lookAgainAfter] in
            guard (try? await Task.sleep(for: wait, clock: .suspending)) != nil, let self, isOn, !updater.sessionInProgress else { return }
            updater.checkForUpdatesInBackground()
        }
    }

    /// GitHub wasn't reached, or the connection broke. If it said no, or the disk is full, tomorrow is soon enough.
    private static func hadNoInternet(_ error: any Error) -> Bool {
        sequence(first: error as NSError) { $0.userInfo[NSUnderlyingErrorKey] as? NSError }.contains {
            $0.domain == NSURLErrorDomain && [NSURLErrorNotConnectedToInternet, NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed,
                                              NSURLErrorCannotConnectToHost, NSURLErrorNetworkConnectionLost, NSURLErrorTimedOut].contains($0.code)
        }
    }
}

/// Stands in for Sparkle's windows, because Yawn shows none of them. What Sparkle can't do without asking is left for later.
private final class NoScreens: NSObject, SPUUserDriver {
    private let keeps: () -> Bool
    init(keeps: @escaping () -> Bool) { self.keeps = keeps }

    func show(_ request: SPUUpdatePermissionRequest, reply: @escaping (SUUpdatePermissionResponse) -> Void) {
        reply(.init(automaticUpdateChecks: false, sendSystemProfile: false))
    }
    func showUpdateFound(with item: SUAppcastItem, state: SPUUserUpdateState, reply: @escaping (SPUUserUpdateChoice) -> Void) {
        reply(keeps() ? .dismiss : .skip)
    }
    func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) { reply(.dismiss) }
    func showUpdateNotFoundWithError(_ error: any Error, acknowledgement: @escaping () -> Void) { acknowledgement() }
    func showUpdaterError(_ error: any Error, acknowledgement: @escaping () -> Void) { acknowledgement() }
    func showUpdateInstalledAndRelaunched(_ relaunched: Bool, acknowledgement: @escaping () -> Void) { acknowledgement() }
    func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) {}
    func showUpdateReleaseNotes(with downloadData: SPUDownloadData) {}
    func showUpdateReleaseNotesFailedToDownloadWithError(_ error: any Error) {}
    func showDownloadInitiated(cancellation: @escaping () -> Void) {}
    func showDownloadDidReceiveExpectedContentLength(_ expectedContentLength: UInt64) {}
    func showDownloadDidReceiveData(ofLength length: UInt64) {}
    func showDownloadDidStartExtractingUpdate() {}
    func showExtractionReceivedProgress(_ progress: Double) {}
    func showInstallingUpdate(withApplicationTerminated applicationTerminated: Bool, retryTerminatingApplication: @escaping () -> Void) {}
    func dismissUpdateInstallation() {}
}
#endif
