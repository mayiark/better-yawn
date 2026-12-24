import AppKit
import SwiftUI
import YawnCore

// What the app uses from this module: `YawnKeys` in its `App` body, `YawnMenu` for the icon, and `YawnWindows`.
//
// The controller must be `@Observable`, or the screens won't notice changes. It should also:
// - mark steps this Mac doesn't need as `.notNeeded` before setup opens, so they never show
// - keep checking a step while it's `.needsYou`, and set `.done` only once that's confirmed
// - stop waiting when `run` is cancelled, which happens when the user leaves the step

@MainActor public enum YawnMenu {
    /// Call once, when the app is ready. Puts the icon in the menu bar.
    public static func start(_ controller: any YawnControlling, _ popUps: PopUpKeeper?) {
        YawnMenuBar.start(controller, popUps, openSetup: { YawnWindows.showSetup(controller) },
                          openSettings: { YawnWindows.showSettings(controller) })
    }
}

/// The app's body. SwiftUI wants a scene, and with one it also makes the menus at the top of the screen, so Copy, Close
/// and Quit work in Yawn's windows. macOS's own settings window is never opened.
public struct YawnKeys: Scene {
    private let controller: any YawnControlling

    public init(controller: any YawnControlling) { self.controller = controller }

    public var body: some Scene {
        // An app needs a scene. This one shows nothing: `Settings` would open an empty window at launch.
        MenuBarExtra("Yawn", isInserted: .constant(false)) { EmptyView() }
            .commands {
                CommandGroup(replacing: .appSettings) {
                    Button("Settings…") { YawnWindows.showSettings(controller) }.keyboardShortcut(",")
                }
                // SwiftUI's own would end the app without asking the controller.
                CommandGroup(replacing: .appTermination) {
                    Button("Quit Yawn") { controller.quit() }.keyboardShortcut("q")
                }
                CommandGroup(replacing: .saveItem) {
                    Button("Close") { NSApp.keyWindow?.performClose(nil) }.keyboardShortcut("w")
                }
            }
    }
}

@MainActor public enum YawnWindows {
    private static var setup: HostWindow?
    private static weak var flow: SetupFlow?
    private static var settings: HostWindow?
    private static var mover: BesideMover?

    /// Call this right before macOS asks for the password, and what it returns right after.
    public static func aroundPassword() -> () -> Void { AroundPassword.begin([setup, settings].compactMap { $0 }) }

    /// Yawn has no icon in the Dock, and Command-Tab leaves it out. So if another window covers setup, the menu and opening
    /// Yawn again bring it back. On its last page nothing is left to do.
    public static var setupIsOpen: Bool { setup != nil && flow.map(isUnfinished) ?? false }
    static func isUnfinished(_ flow: SetupFlow) -> Bool { flow.page != .finish || flow.ending != .ready }

    /// `only` leaves the other agents as they are. `again` is for someone who was through setup before.
    public static func showSetup(_ controller: any YawnControlling, only: [AgentKind]? = nil, again: Bool = false) {
        showSetup(controller, phoneAgain: false, only: only, again: again)
    }

    /// For the pretend version. Everybody else gets there through setup.
    public static func showLastPage(_ controller: any YawnControlling) { showSetup(controller, phoneAgain: false, lastPage: true) }

    /// The last page may still be open when the user goes to Settings and sets up the iPhone there. And the iPhone's page when they
    /// want to connect an agent again.
    static func isInTheWay(_ flow: SetupFlow?, phoneAgain: Bool, only: [AgentKind]? = nil) -> Bool {
        guard let flow else { return false }
        return flow.page == .finish ? phoneAgain || !isUnfinished(flow) : only.map { !flow.connects($0) } ?? false
    }

    /// `phoneAgain` opens only the iPhone's page. One setup window is enough, so the one that is already open stays, unless it
    /// `isInTheWay`.
    static func showSetup(_ controller: any YawnControlling, phoneAgain: Bool, lastPage: Bool = false, only: [AgentKind]? = nil, again: Bool = false) {
        if isInTheWay(flow, phoneAgain: phoneAgain, only: only) { setup?.window.close() }
        if setup == nil {
            let flow = SetupFlow(controller: controller, phoneAgain: phoneAgain, only: only)
            // Coming back to finish: the welcome was already read.
            if lastPage { flow.start(at: .finish) } else if phoneAgain || again || controller.steps.values.contains(.done) { flow.start() }
            let window = HostWindow(title: "Set up Yawn", resizes: true) { close in
                SetupWindow(flow: flow, fit: { mover?.fit($0) }, onClose: { flyOut(flow, close) })
            }
            mover = BesideMover(window, flow)
            // Steps happen in other windows, macOS's own or ChatGPT's. After each one, setup is in front again.
            window.window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
            flow.cameBack = { [weak window] in window?.show() }
            flow.whileLookingAway = { await YawnPopUp.whileLookingAway(inWindow: $0, for: $1, worked: { $0 }, $2) }
            flow.end = { [weak window] in window?.window.close() }
            window.onClose = { mover?.stop(); mover = nil; flow.close(); setup = nil }
            setup = window
            self.flow = flow
        }
        setup?.show()
    }

    enum Goodbye { case close, menu, flight }
    /// The end of setup shows where Yawn is from now on.
    static func goodbye(_ ending: SetupFlow.Ending, still: Bool) -> Goodbye { ending == .notAllowed ? .close : still ? .menu : .flight }

    /// The pillow goes to its place in the menu bar. The little pop-up comes down there and turns into the menu. With Reduce
    /// Motion only the menu opens. Without an icon to fly to, the window just closes.
    private static func flyOut(_ flow: SetupFlow, _ close: @escaping () -> Void) {
        // On the screen setup is on: with two, macOS shows a window on only one of them, so the pillow would vanish on the way.
        let screen = setup?.window.screen, still = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        guard let window = setup?.window, let icon = YawnPopUp.iconMiddle(on: screen) else { return close() }
        switch goodbye(flow.ending, still: still) {
        case .close: close()
        case .menu:
            close()
            // The menu closes when another window or app comes to the front, and that happens as this window goes.
            Task {
                try? await Task.sleep(for: .seconds(0.3))
                YawnPopUp.openMenu()
            }
        case .flight:
            let dark = window.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            let pillow = Stage.inWindow?.pillow ?? Stage.pillow(in: flow.ending == .ready ? .ready(phone: nil) : .notConnected, textScale: EnvironmentValues().textScale, dark: dark)
            let start = CGPoint(x: window.frame.minX + pillow.x, y: window.frame.maxY - pillow.y)
            Flight.fly(pillow, from: start, to: icon) { YawnPopUp.hello(on: screen) }
            close()
        }
    }

    static var settingsAreOpen: Bool { settings != nil }

    /// Closing the last page is the same as Done.
    static func settingsClosed(_ controller: any YawnControlling) { if controller.removal.isOver { controller.quit() } }

    public static func showSettings(_ controller: any YawnControlling) {
        if settings == nil {
            let window = HostWindow(title: "Yawn Settings") { _ in SettingsView(controller: controller) }
            window.onClose = { settings = nil; settingsClosed(controller) }
            settings = window
        }
        settings?.show()
    }
}

/// A window that is all screen, without a title bar of its own. It tells the screen when it can't be seen, so animations stop.
@MainActor final class HostWindow: NSObject, NSWindowDelegate {
    @MainActor @Observable final class Sight { var visible = false }

    let window: NSWindow
    let sight = Sight()
    let front: InFront
    var onClose: () -> Void = {}
    /// The screen it is on, without the menu bar and the Dock. Tests have their own.
    lazy var room: () -> CGRect? = { [window] in window.isVisible ? window.screen?.visibleFrame : nil }
    private let resizes: Bool
    static let style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .fullSizeContentView]

    /// A window that `resizes` only follows the size of what's inside when it opens. After that, someone else sets it.
    init<Content: View>(title: String, resizes: Bool = false, window: NSWindow? = nil, @ViewBuilder content: (@escaping () -> Void) -> Content) {
        let window = window ?? NSWindow(contentRect: .zero, styleMask: Self.style, backing: .buffered, defer: true)
        self.window = window
        self.resizes = resizes
        front = InFront(window)
        super.init()
        window.title = title
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        let view = content { [weak window] in window?.close() }
        let seen = Seen(sight: sight, content: view.ignoresSafeArea())
        if resizes {
            // A controller would pull the window back to the size it had.
            let host = NSHostingView(rootView: seen), size = host.fittingSize
            host.sizingOptions = []
            host.safeAreaRegions = []
            window.contentView = host
            window.setContentSize(size)
            return
        }
        let host = NSHostingController(rootView: seen)
        host.sizingOptions = .preferredContentSize
        // Once the window is up, room for the title bar would make it 28 taller than the screen inside.
        host.safeAreaRegions = []
        window.contentViewController = host
        window.setContentSize(host.view.fittingSize)
    }

    func show() {
        if !window.isVisible, !window.isMiniaturized { center() }
        front.bring()
    }

    /// In the very middle. `NSWindow.center` puts it higher.
    private func center() {
        guard let room = NSScreen.main?.visibleFrame else { return window.center() }
        window.setFrame(Beside.middle(window.frame.size, of: room), display: false)
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        sight.visible = window.occlusionState.contains(.visible)
    }

    /// Settings grows downwards, for example when someone asks for the server's field. That must not end up under the Dock.
    func windowDidResize(_ notification: Notification) {
        guard !resizes, let room = room(), window.frame.minY < room.minY else { return }
        window.setFrameOrigin(.init(x: window.frame.minX, y: min(room.minY, room.maxY - window.frame.height)))
    }

    func windowWillClose(_ notification: Notification) {
        sight.visible = false
        onClose()
    }

    private struct Seen<Content: View>: View {
        let sight: Sight
        let content: Content
        var body: some View { content.environment(\.moving, sight.visible) }
    }
}
