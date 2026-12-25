import AppKit
import Testing
import YawnCore
@testable import YawnMac

private func app(_ pid: pid_t, _ name: String) -> HostApp { HostApp(pid: pid, name: name, url: URL(fileURLWithPath: "/\(name).app")) }

/// Process number: the one that started it, and its name. All are in a terminal but those in `outside`.
private func table(_ processes: [pid_t: (pid_t, String)], outside: Set<pid_t> = []) -> ProcessTable {
    ProcessTable(entries: Dictionary(uniqueKeysWithValues: processes.map { pid, one in
        (pid, .init(parent: one.0, started: 5, name: one.1, inTerminal: !outside.contains(pid)))
    }))
}
private func find(_ apps: [pid_t: (HostApp, Bool)]) -> (pid_t) -> (app: HostApp, isNormal: Bool)? { { apps[$0].map { (app: $0.0, isNormal: $0.1) } } }

@Test func findsTheTerminalBehindAShell() {
    let processes = table([10: (1, "Terminal"), 11: (10, "login"), 12: (11, "zsh"), 13: (12, "claude")])
    let apps = find([10: (app(10, "Terminal"), true)])
    #expect(processes.app(of: 13, started: 5, find: apps) == app(10, "Terminal"))
    #expect(processes.app(of: 13, started: 6, find: apps) == nil, "another process with an old number")
    #expect(processes.app(of: 14, started: nil, find: apps) == nil)
}

@Test func helpersInsideAnAppAreNotTheApp() {
    let processes = table([20: (1, "Code"), 21: (20, "Code Helper"), 22: (21, "zsh"), 23: (22, "codex")])
    #expect(processes.app(of: 23, started: 5, find: find([20: (app(20, "Code"), true), 21: (app(21, "Helper"), false)]))?.name == "Code")
    #expect(processes.app(of: 23, started: 5, find: find([20: (app(20, "Code"), false)]))?.name == "Code", "a terminal without a Dock icon")
}

@Test func sessionsKeptByTmux() {
    var processes: [pid_t: (pid_t, String)] = [10: (1, "Terminal"), 12: (10, "tmux"), 30: (1, "tmux"), 31: (30, "zsh"), 32: (31, "claude"), 40: (1, "iTerm2")]
    let apps = find([10: (app(10, "Terminal"), true), 40: (app(40, "iTerm2"), true)])
    #expect(table(processes).app(of: 32, started: 5, find: apps)?.name == "Terminal")
    processes[41] = (40, "tmux")
    #expect(table(processes).app(of: 32, started: 5, find: apps) == nil, "it could be in either")
    processes[12] = nil; processes[41] = nil
    #expect(table(processes).app(of: 32, started: 5, find: apps) == nil, "no window shows it")
}

@Test func chatsInCodexsServerInTheBackground() {
    var processes: [pid_t: (pid_t, String)] = [10: (1, "Terminal"), 11: (10, "zsh"), 12: (11, "codex"), 30: (1, "codex"), 40: (1, "ChatGPT"), 41: (40, "codex")]
    let apps = find([10: (app(10, "Terminal"), true), 40: (app(40, "ChatGPT"), true), 50: (app(50, "iTerm2"), true)])
    #expect(table(processes, outside: [30, 40, 41]).app(of: 30, started: 5, find: apps)?.name == "Terminal")
    #expect(table(processes, outside: [30, 40, 41]).app(of: 41, started: 5, find: apps)?.name == "ChatGPT")
    processes[50] = (1, "iTerm2"); processes[51] = (50, "codex")
    #expect(table(processes, outside: [30, 40, 41]).app(of: 30, started: 5, find: apps) == nil, "it could be in either")
    processes[12] = nil; processes[51] = nil
    #expect(table(processes, outside: [30, 40, 41]).app(of: 30, started: 5, find: apps) == nil, "no window shows it")
}

/// The window in Terminal isn't the end of the way: tmux or screen may keep that one too.
@Test func codexsServerWithItsWindowInTmux() {
    var processes: [pid_t: (pid_t, String)] = [10: (1, "Terminal"), 12: (10, "tmux"), 20: (1, "tmux"), 21: (20, "zsh"), 22: (21, "codex"), 30: (1, "codex"), 50: (1, "Ghostty")]
    let apps = find([10: (app(10, "Terminal"), true), 50: (app(50, "Ghostty"), true)])
    #expect(table(processes, outside: [20, 30]).app(of: 30, started: 5, find: apps)?.name == "Terminal")
    processes[51] = (50, "codex")
    #expect(table(processes, outside: [20, 30]).app(of: 30, started: 5, find: apps) == nil, "it could be in either")
    processes[51] = nil; processes[12] = nil
    #expect(table(processes, outside: [20, 30]).app(of: 30, started: 5, find: apps) == nil, "no window shows it")
}

/// iTerm2 lets a program of its own keep the shells, so that they outlive an update or a crash of iTerm2. After that macOS counts
/// it as nobody's, and iTerm2 goes on using it, also for new windows.
@Test func chatsInITermAfterItWasOpenedAgain() {
    var processes: [pid_t: (pid_t, String)] = [10: (1, "iTerm2"), 11: (1, "iTermServer-3.6."), 12: (11, "login"), 13: (12, "zsh"), 14: (13, "claude"),
                                               15: (13, "tmux"), 20: (1, "tmux"), 21: (20, "claude")]
    let apps = find([10: (app(10, "iTerm2"), true)])
    #expect(table(processes).app(of: 14, started: 5, find: apps)?.name == "iTerm2")
    #expect(table(processes, outside: [20]).app(of: 21, started: 5, find: apps)?.name == "iTerm2", "and in tmux")
    processes[10] = nil
    #expect(table(processes).app(of: 14, started: 5, find: apps) == nil, "iTerm2 isn't open")
}

@Test func sessionsWithoutAnApp() {
    #expect(table([50: (1, "sshd"), 51: (50, "zsh"), 52: (51, "claude")]).app(of: 52, started: 5, find: { _ in nil }) == nil)
    #expect(table([60: (61, "a"), 61: (60, "b")]).app(of: 60, started: 5, find: { _ in nil }) == nil, "a loop ends")
}

@Test func whetherTheScreenCanBeSeen() {
    #expect(Screen(session: nil, isOn: true).isVisible)
    #expect(!Screen(session: ["CGSSessionScreenIsLocked": true], isOn: true).isVisible)
    #expect(!Screen(session: [kCGSessionOnConsoleKey: false], isOn: true).isVisible)
    var screen = Screen(session: [:], isOn: true)
    for (center, off, on) in [(Listener.Center.everyone, Screen.locked, Screen.unlocked),
                              (.workspace, NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification),
                              (.workspace, NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.sessionDidBecomeActiveNotification)] {
        for name in [off, on] { #expect(Screen.news.contains { $0 == (center, name) }, "nobody tells Yawn about \(name.rawValue)") }
        screen.heard(off); #expect(!screen.isVisible)
        screen.heard(on); #expect(screen.isVisible)
    }
    screen.heard(NSWorkspace.screensDidSleepNotification); screen.heard(Screen.locked); screen.heard(NSWorkspace.screensDidWakeNotification)
    #expect(!screen.isVisible, "on, but locked")
}

/// Only reads. Nothing here can open or show anything.
@Test(.timeLimit(.minutes(1))) @MainActor func theRealMacAnswersAtOnce() async {
    let entry = ProcessTable.now().entries[getpid()]
    #expect(entry?.parent == getppid())
    #expect(MacSurroundings().app(of: AgentQuestion(session: "s", agent: .claude, asked: 0)) == nil)
    for await _ in MacSurroundings().screenVisible() { break }
    for await _ in MacSurroundings().frontApps() { break }
}
