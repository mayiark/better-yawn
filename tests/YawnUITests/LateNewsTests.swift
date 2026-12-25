import AppKit
import Testing
import YawnCore
@testable import YawnUI

/// The user clicks beside the open menu and then on the icon. Finder comes to the front because of the first click, but macOS may
/// only say so when the menu is open again.
@MainActor @Suite(.enabled(if: !NSScreen.screens.isEmpty)) final class LateNewsTests {
    enum News: Sendable { case anotherApp, keyboardLost }
    nonisolated static let orders: [[News]] = [
        [.anotherApp], [.keyboardLost], [.anotherApp, .keyboardLost], [.keyboardLost, .anotherApp],
        [.anotherApp, .anotherApp], [.keyboardLost, .keyboardLost], [.keyboardLost, .anotherApp, .keyboardLost, .anotherApp],
    ]

    private let top = Hanger()
    private var time = 1000.0, lastPress = 0.0
    private var keyboard = Hanger.Keyboard.elsewhere, getsItBack = true
    /// The menu waits here until the time goes on.
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init() {
        top.staysHidden = true
        top.controller = FakeController()
        top.now = { [weak self] in self?.time ?? .infinity }
        top.pressed = { [weak self] in (self?.lastPress ?? 0) > $0 }
        top.keyboard = { [weak self] in self?.keyboard ?? .elsewhere }
        top.takeKeyboard = { [weak self] in if self?.getsItBack == true { self?.keyboard = .menu } }
        top.pause = { [weak self] _ in if let self { await withCheckedContinuation { self.waiting.append($0) } } }
    }

    private func turn() async { for _ in 0..<20 { await Task.yield() } }

    private func pass(_ seconds: Double) async {
        for _ in 0..<Int((seconds * 10).rounded()) {
            time += 0.1
            PopUpTests.run(top.stage, 0.1)
            let due = waiting
            waiting = []
            due.forEach { $0.resume() }
            await turn()
        }
    }

    private func hear(_ news: News, _ taker: Hanger.Keyboard = .elsewhere) {
        if news == .keyboardLost { keyboard = taker }
        top.outsideChanged(.init(name: news == .anotherApp ? NSWorkspace.didActivateApplicationNotification : NSWindow.didResignKeyNotification))
    }

    private func pressIcon() {
        lastPress = time - 0.01
        top.openMenu(fromIcon: true)
        #expect(top.stage.isMenu && keyboard == .menu)
    }

    @Test(arguments: orders, [0, 0.1, 0.4, 0.8]) func lateNewsKeepsTheNewMenuOpen(order: [News], later: Double) async {
        pressIcon()
        await pass(later)
        for news in order {
            hear(news)
            #expect(top.stage.isMenu)
            await turn()
            #expect(top.stage.isMenu && keyboard == .menu, "typing still reaches it")
        }
        await pass(3)
        #expect(top.stage.isMenu && waiting.isEmpty, "it no longer watches")
        hear(order[0])
        #expect(!top.stage.isMenu, "and now any app closes it")
    }

    /// With a click or a key, the user goes there on purpose.
    @Test(arguments: orders, [0, 0.1, 0.4, 0.8]) func aRealSwitchStillClosesIt(order: [News], later: Double) async {
        pressIcon()
        await pass(later)
        time += 0.02
        lastPress = time - 0.01
        hear(order[0])
        #expect(!top.stage.isMenu)
        order.dropFirst().forEach { hear($0) }
        await pass(1)
        #expect(!top.hangs && keyboard != .window)
    }

    /// First the late news, then the user switches with ⌘ and Tab.
    @Test(arguments: orders) func aRealSwitchAfterLateNewsClosesIt(order: [News]) async {
        pressIcon()
        await pass(0.2)
        hear(.anotherApp)
        await pass(0.2)
        #expect(top.stage.isMenu)
        lastPress = time
        hear(order[0])
        #expect(!top.stage.isMenu)
    }

    /// An open menu that Escape can't reach would only close with a click.
    @Test(arguments: orders) func neverStaysOpenWithoutTheKeyboard(order: [News]) async {
        pressIcon()
        getsItBack = false
        order.forEach { hear($0) }
        keyboard = .elsewhere
        await pass(0.8)
        #expect(top.stage.isMenu)
        await pass(0.4)
        #expect(!top.stage.isMenu)
    }

    @Test func aWindowOfYawnClosesIt() async {
        pressIcon()
        hear(.keyboardLost, .window)
        await turn()
        #expect(!top.stage.isMenu && keyboard == .window)
    }

    @Test(arguments: [NSWorkspace.activeSpaceDidChangeNotification, NSApplication.didChangeScreenParametersNotification])
    func anotherSpaceOrScreenClosesItAtOnce(name: Notification.Name) {
        pressIcon()
        top.outsideChanged(.init(name: name))
        #expect(!top.stage.isMenu)
    }

    /// Nobody pressed the icon, so there was no click before it.
    @Test(arguments: [News.anotherApp, .keyboardLost]) func oneThatOpenedByItselfClosesAtOnce(news: News) {
        top.openMenu()
        hear(news)
        #expect(!top.stage.isMenu)
    }

    /// Closed and opened again while the first one still watched.
    @Test func theNextMenuStartsAfresh() async {
        pressIcon()
        hear(.anotherApp)
        await turn()
        time += 0.5
        lastPress = time
        hear(.anotherApp)
        #expect(!top.stage.isMenu)
        pressIcon()
        await pass(0.8)
        hear(.keyboardLost)
        await turn()
        #expect(top.stage.isMenu && keyboard == .menu)
        await pass(1)
        hear(.keyboardLost)
        #expect(!top.stage.isMenu)
    }
}
