import AppKit
import SwiftUI
import YawnCore
import YawnPower
import YawnUI

// This is the only file that knows about the screens.

/// How this copy was started. Anything unexpected, like a test or `swift run`, never gets near the real Mac.
enum Launch: Equatable {
    case real, demo, refused
    /// The pretend version, with everything set up and the last page of setup open.
    case lastPage(iPhone: Bool)

    static let bundleID = "sh.starlit.yawn"

    init(environment: [String: String], bundleID: String?, bundlePath: String) {
        if environment["YAWN_DEMO"] == "1" { self = .demo }
        else if environment["YAWN_DEMO"] == "last-page" { self = .lastPage(iPhone: false) }
        else if environment["YAWN_DEMO"] == "last-page-iphone" { self = .lastPage(iPhone: true) }
        else if bundleID == Self.bundleID, bundlePath.hasSuffix(".app") { self = .real }
        else { self = .refused }
    }

    static let current = Launch(environment: ProcessInfo.processInfo.environment, bundleID: Bundle.main.bundleIdentifier,
                                bundlePath: Bundle.main.bundlePath)
}

@main enum Main {
    static func main() {
        PasswordChild.runIfAsked()
        guard Launch.current != .refused else {
            fputs("Open Yawn.app, or set YAWN_DEMO=1 for a pretend version that changes nothing.\n", stderr)
            exit(1)
        }
        YawnApp.main()
    }
}

struct YawnApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    var body: some Scene { YawnKeys(controller: delegate.controller) }
}

/// Runs `work` when something asks this process to stop. Not from the main queue: `terminate` waits inside the call for
/// tasks that need that queue, and it would never get to them.
@MainActor func onTerminateSignal(_ work: @escaping @MainActor () -> Void) -> any DispatchSourceSignal {
    signal(SIGTERM, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global(qos: .userInitiated))
    source.setEventHandler { @Sendable in outsideMainQueue(work) }
    source.activate()
    return source
}

/// Runs `work` soon, on the main thread but not as part of the main queue.
func outsideMainQueue(_ work: @escaping @MainActor () -> Void) {
    RunLoop.main.perform(inModes: [.common]) { MainActor.assumeIsolated(work) }
    CFRunLoopWakeUp(CFRunLoopGetMain())
}

/// Removing Yawn ends inside a task, where `terminate` alone would wait forever. See `onTerminateSignal`.
@MainActor func quitYawn() { outsideMainQueue { NSApp.terminate(nil) } }

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    lazy var controller = Controller(Self.pieces(Launch.current))
    private var lock: InstanceLock?
    private var terminateSignal: (any DispatchSourceSignal)?
    var started = false
    private var quitting = false, answered = false
    /// The installer asked Yawn to quit, and opens the new one in a moment.
    private var isBeingReplaced = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)   // no Dock icon, also outside an app bundle
        // The installer asks an old copy to quit this way. It must let go of the Mac first, like any other quit.
        // Before that there is nothing to let go of, and a question may be open that would hold everything up.
        terminateSignal = onTerminateSignal { [self] in quitForInstaller() }
        // Only known while this method runs.
        let quietly = Self.isLoginLaunch(NSAppleEventManager.shared().currentAppleEvent)
        listen(to: .default, NSWorkspace.shared.notificationCenter)
        Task { await start(quietly: quietly) }
    }

    /// The second one tells about the Mac.
    func listen(to center: NotificationCenter, _ workspace: NotificationCenter) {
        for name in [NSApplication.didBecomeActiveNotification, NSWindow.didBecomeKeyNotification] {
            center.addObserver(self, selector: #selector(cameToFront), name: name, object: nil)
        }
        workspace.addObserver(self, selector: #selector(wokeUp), name: NSWorkspace.didWakeNotification, object: nil)
    }

    func quitForInstaller() {
        guard started else { exit(0) }
        isBeingReplaced = true
        NSApp.terminate(nil)
        isBeingReplaced = false     // Yawn is still here, because the password window is open
    }

    private static func pieces(_ launch: Launch) -> Pieces {
        switch launch {
        case .demo: .demo()
        case .lastPage(let iPhone): .demo(lastPage: true, iPhone: iPhone)
        case .real, .refused: .real()
        }
    }

    @objc private func cameToFront() { if started { controller.cameToFront() } }
    @objc private func wokeUp() { if started { controller.wokeUp() } }

    /// macOS marks the "open" event it sends to login items.
    static func isLoginLaunch(_ event: NSAppleEventDescriptor?) -> Bool {
        event?.eventID == AEEventID(kAEOpenApplication)
            && event?.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue == OSType(keyAELaunchedAsLogInItem)
    }

    /// Quietly means no windows, even if setup isn't finished. Only a lost helper opens setup then too, once.
    private func start(quietly: Bool) async {
        if Launch.current == .real {
            if quietly, MoveToApplications.isNeeded(bundlePath: Bundle.main.bundlePath) { return NSApp.terminate(nil) }
            if await MoveToApplications.offer() { return NSApp.terminate(nil) }
            do { lock = try InstanceLock(folder: SavedFiles.folder) } catch {
                if error == .noLock { InstanceLock.showProblem(folder: SavedFiles.folder) }
                return NSApp.terminate(nil)
            }
            if !MoveToApplications.isNeeded(bundlePath: Bundle.main.bundlePath) { Task { await OpenAgain().start() } }
        }
        started = true
        HelperSleepBlocker.aroundPassword { YawnWindows.aroundPassword() }
        controller.popUps?.showSetup = { [controller] in YawnWindows.showSetup(controller, only: $0) }
        YawnMenu.start(controller, controller.popUps)
        await controller.start()
        if case .lastPage = Launch.current {
            try? await Task.sleep(for: .seconds(0.5))       // the pretend iPhone needs a moment
            return YawnWindows.showLastPage(controller)
        }
        // Without the password Yawn can't do its job, and perhaps it was only moved to Applications, as setup says. Setup
        // asks for nothing before a click. If something else stops working later, the menu and a pop-up say so.
        if controller.opensSetup(quietly: quietly) { YawnWindows.showSetup(controller, again: !controller.neverHadPassword) }
    }

    /// Opening Yawn again while it runs, for people who can't find the menu bar icon.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        guard started, !hasVisibleWindows || YawnWindows.setupIsOpen else { return false }
        if controller.opensSettings, !YawnWindows.setupIsOpen { YawnWindows.showSettings(controller) } else { YawnWindows.showSetup(controller) }
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Usually macOS's password window just goes away with Yawn. But if Yawn stands still while it asks, quitting would wait
        // for tasks that can't run, for good. Logging out stops here too then, until the user has answered.
        if HelperSleepBlocker.standsStill { return .terminateCancel }
        guard started else { return .terminateNow }
        guard !quitting else { return .terminateLater }
        // macOS gives a reason only when it is logging out, restarting or shutting down.
        let quitReason: AEKeyword = 0x7768_793F     // "why?"
        let macOSAsked = NSAppleEventManager.shared().currentAppleEvent?.attributeDescriptor(forKeyword: quitReason) != nil
        if controller.updateCameTooLate(macOSAsked: macOSAsked) { return .terminateCancel }
        quitting = true
        OpenAgain.stop()
        // Asking a closed Mac to sleep would cut off the installer, and perhaps the agent that runs it.
        let mayNotSleep = macOSAsked || isBeingReplaced
        Task { await controller.stop(macIsShuttingDown: mayNotSleep); answer() }
        // The helper lets go by itself as soon as Yawn is gone, so a stuck release must not block quitting.
        // The installer waits 10 seconds.
        Task { try? await Task.sleep(for: .seconds(6)); answer() }
        return .terminateLater
    }

    private func answer() {
        guard !answered else { return }
        answered = true
        NSApp.reply(toApplicationShouldTerminate: true)
    }
}
