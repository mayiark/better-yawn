import Foundation
import Testing
import YawnCore
@testable import YawnAgents

/// A made-up home folder with a Claude Code folder for each account. Nothing here touches the real one.
private struct Home {
    let root = FileManager.default.temporaryDirectory.appending(path: "yawn-tests-\(UUID())")
    var usual = ".claude"
    var paths: AgentPaths {
        AgentPaths(claude: folder(usual), codex: folder(".codex"), yawn: folder("Library/Application Support/Yawn"), home: root)
    }
    let installer: HookInstaller

    init(usual: String = ".claude", _ names: String...) throws {
        self.usual = usual
        let root = root
        let paths = AgentPaths(claude: root.appending(path: usual), codex: root.appending(path: ".codex"),
                               yawn: root.appending(path: "Library/Application Support/Yawn"), home: root)
        installer = Self.installer(paths)
        for name in ["Library", "Documents"] + names { try make(name) }
        try Data("program".utf8).write(to: root.appending(path: "YawnHook"))
        try Data("{}".utf8).write(to: root.appending(path: ".claude.json"))
    }
    static func installer(_ paths: AgentPaths, _ version: AgentVersion = AgentVersion(3, 0, 0)) -> HookInstaller {
        var installer = HookInstaller(paths: paths, program: paths.home!.appending(path: "YawnHook")) { _ in Issue.record("Codex isn't needed here") }
        installer.claudeCode = { version }
        return installer
    }

    func folder(_ name: String) -> URL { root.appending(path: name) }
    func file(_ name: String) -> URL { folder(name).appending(path: "settings.json") }
    /// Claude Code has been started with it.
    func make(_ name: String, _ settings: String? = nil) throws {
        try FileManager.default.createDirectory(at: folder(name), withIntermediateDirectories: true)
        if name.contains("claude") {
            try Data("{}".utf8).write(to: folder(name).appending(path: ".claude.json"))
            try FileManager.default.createDirectory(at: folder(name).appending(path: "projects"), withIntermediateDirectories: true)
        }
        if let settings { try Data(settings.utf8).write(to: file(name)) }
    }
    func text(_ name: String) -> String? { try? String(contentsOf: file(name), encoding: .utf8) }
    func has(_ name: String) -> Bool { text(name)?.contains("yawn-hook") == true }
    func link(_ name: String, to target: String) throws {
        try FileManager.default.createSymbolicLink(atPath: folder(name).path, withDestinationPath: target)
    }
    func names(_ name: String) throws -> Set<String> { Set(try FileManager.default.contentsOfDirectory(atPath: folder(name).path)) }
    /// Everything of Yawn's own but empty folders.
    var leftovers: Set<String> { get throws { try names("Library/Application Support/Yawn").subtracting(["bin"]) } }
    func remove() {
        for name in [".claude-work", ".claude-work/settings.json"] {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder(name).path)
        }
        try? FileManager.default.removeItem(at: root)
    }
}

private let own = "{\n  // kept\n}\n", mine = "{\n    \"model\": \"opus\",\n    \"hooks\": { \"Stop\": [{ \"hooks\": [{ \"type\": \"command\", \"command\": \"say hi\" }] }] }\n}\n"

@Suite struct SetupsTests {
    @Test(arguments: [2, 5]) func connectsAndUndoesEach(count: Int) throws {
        let home = try Home(".claude"); defer { home.remove() }
        let more = (2...count).map { ".claude-\($0)" }
        for (i, name) in more.enumerated() { try home.make(name, i % 2 == 0 ? mine : nil) }
        home.installer.connectNew()
        #expect(more.allSatisfy { !home.has($0) }, "nobody has connected Claude Code yet")
        try home.installer.install(for: .claude)
        #expect(([".claude"] + more).allSatisfy(home.has) && home.installer.status(of: .claude) == .installed)
        #expect(home.text(more[0])?.contains("say hi") == true)
        let connected = more.map(home.text)
        home.installer.connectNew(); home.installer.refresh()
        #expect(more.map(home.text) == connected)
        // Yawn was opened anew.
        try Home.installer(home.paths).uninstall(for: .claude)
        #expect(home.text(".claude") == nil)
        for (i, name) in more.enumerated() { #expect(home.text(name) == (i % 2 == 0 ? mine : nil)) }
        #expect(try home.leftovers.isEmpty)
    }

    @Test func oneThatAppearsLater() throws {
        let home = try Home(".claude"); defer { home.remove() }
        try home.installer.install(for: .claude)
        // Nothing or too little says that it is Claude Code's: an empty folder, one with only one of the two, and a file.
        for name in [".claude-work", ".claude-a/projects", ".claude-b"] {
            try FileManager.default.createDirectory(at: home.folder(name), withIntermediateDirectories: true)
        }
        for name in [".claude-b/.claude.json", ".claude-c"] { try Data("{}".utf8).write(to: home.folder(name)) }
        home.installer.connectNew()
        for name in [".claude-work", ".claude-a", ".claude-b", ".claude-c"] { #expect(!home.has(name)) }
        try home.make(".claude-work")
        home.installer.connectNew()
        #expect(home.has(".claude-work"))
        // It disappears, and comes back as a new one.
        try FileManager.default.removeItem(at: home.folder(".claude-work"))
        home.installer.connectNew()
        home.installer.refresh()
        #expect(home.installer.status(of: .claude) == .installed && home.installer.works(.claude))
        #expect(!FileManager.default.fileExists(atPath: home.folder(".claude-work").path))
        try home.make(".claude-work", mine)
        home.installer.connectNew()
        #expect(home.has(".claude-work"))
    }

    /// Somebody keeps the settings in a place that several Macs share, and Yawn is new on this one.
    @Test(arguments: [[], [".claude-work"]]) func entriesFromAnotherMacAreNotEnough(more: [String]) throws {
        let home = try Home(".claude"); defer { home.remove() }
        try home.make(".claude", mine)
        for name in more { try home.make(name, mine) }
        try home.installer.install(for: .claude)
        try FileManager.default.removeItem(at: home.paths.yawn)
        let before = ([".claude"] + more).map(home.text)
        let newer = Home.installer(home.paths, AgentVersion(2, 1, 100))
        newer.connectNew()
        #expect(!FileManager.default.fileExists(atPath: home.paths.yawn.path))
        newer.refresh(); newer.connectNew()
        #expect(([".claude"] + more).map(home.text) == before)
    }

    @Test func staysOutWhereTheUserTookItOut() throws {
        let home = try Home(".claude", ".claude-work"); defer { home.remove() }
        try home.installer.install(for: .claude)
        home.installer.connectNew()
        try home.make(".claude-work", mine)
        for _ in 0..<3 { home.installer.connectNew(); home.installer.refresh(); home.installer.followClaudeCode() }
        #expect(home.text(".claude-work") == mine && home.has(".claude"))
        // Only out of the usual one: the user hears of it as before, and the other still counts.
        try home.make(".claude-home")
        home.installer.connectNew()
        try home.make(".claude", "{}")
        #expect(home.installer.status(of: .claude) == .notInstalled && home.installer.works(.claude) && home.has(".claude-home"))
        try home.make(".claude-home", "{}")
        // And everywhere: a new one isn't connected either.
        try home.make(".claude-new")
        home.installer.connectNew()
        #expect(!home.has(".claude-new") && home.installer.status(of: .claude) == .notInstalled)
    }

    @Test(arguments: ["{ broken", "{ \"disableAllHooks\": true }"]) func oneThatCantBeConnected(settings: String) throws {
        let home = try Home(".claude", ".claude-home"); defer { home.remove() }
        try home.make(".claude-work", settings)
        try home.installer.install(for: .claude)
        home.installer.connectNew()
        #expect(home.text(".claude-work") == settings && home.has(".claude-home"))
        #expect(home.installer.status(of: .claude) == .installed)
        #expect(try home.names(".claude-work") == [".claude.json", "projects", "settings.json"])
        try home.installer.uninstall(for: .claude)
        #expect(home.text(".claude-work") == settings && !home.has(".claude-home") && !home.has(".claude"))
        // Repaired later.
        try home.installer.install(for: .claude)
        try home.make(".claude-work", mine)
        home.installer.connectNew()
        #expect(home.has(".claude-work"))
    }

    @Test func readOnlyOnes() throws {
        let home = try Home(".claude", ".claude-home"), files = FileManager.default; defer { home.remove() }
        try home.make(".claude-work", mine)
        func lock(_ mode: Int) throws { try files.setAttributes([.posixPermissions: mode], ofItemAtPath: home.file(".claude-work").path) }
        try lock(0o400)
        try home.installer.install(for: .claude)
        home.installer.connectNew()
        #expect(home.text(".claude-work") == mine && home.has(".claude-home"))
        try lock(0o600)
        home.installer.connectNew()
        #expect(home.has(".claude-work"))
        // Locked since. The others are still cleaned, and it says that something is left.
        try lock(0o400)
        #expect(throws: HookError.readOnly("settings.json")) { try home.installer.uninstall(for: .claude) }
        #expect(home.has(".claude-work") && !home.has(".claude") && !home.has(".claude-home"))
        try lock(0o600)
        try home.installer.uninstall(for: .claude)
        #expect(home.text(".claude-work") == mine)
    }

    /// The same settings for two accounts: a link to the other folder, or only to its settings.
    @Test(arguments: [".claude-work", ".claude-work/settings.json"], [mine, nil]) func sharedSettings(link: String, settings: String?) throws {
        let home = try Home(), files = FileManager.default; defer { home.remove() }
        try home.make(".claude", settings)
        try home.installer.install(for: .claude)
        if link.hasSuffix(".json") { try home.make(".claude-work") }
        try home.link(link, to: link.hasSuffix(".json") ? "../.claude/settings.json" : ".claude")
        let text = home.text(".claude")
        home.installer.connectNew(); home.installer.refresh()
        #expect(home.text(".claude") == text && home.text(".claude-work") == text)
        #expect(throws: Never.self) { try files.destinationOfSymbolicLink(atPath: home.folder(link).path) }
        // A newer Claude Code needs other entries.
        let newer = Home.installer(home.paths, AgentVersion(2, 1, 100))
        for _ in 0..<2 { newer.followClaudeCode() }
        #expect(home.text(".claude") != text && home.text(".claude")?.components(separatedBy: "\"Stop\"").count == 2)
        try home.installer.uninstall(for: .claude)
        #expect(home.text(".claude") == settings)
        #expect(throws: Never.self) { try files.destinationOfSymbolicLink(atPath: home.folder(link).path) }
    }

    @Test func removingWithOneGone() throws {
        let home = try Home(".claude", ".claude-work", ".claude-home"); defer { home.remove() }
        try home.make(".claude-home", mine)
        try home.installer.install(for: .claude)
        home.installer.connectNew()
        try FileManager.default.removeItem(at: home.folder(".claude-work"))
        try home.installer.uninstall(for: .claude)
        #expect(!home.has(".claude") && home.text(".claude-home") == mine)
        #expect(try home.leftovers.isEmpty)
    }

    /// Only what is directly in the home folder and called `.claude…`. A link could lead to Documents, where macOS would ask the user.
    @Test func leavesOtherPlacesAlone() throws {
        let places = ["Documents/.claude-a", "Library/.claude-a", "work/.claude-a", ".config/.claude-a", "claude-a", ".codex-claude", "..claude"]
        let home = try Home(".claude"); defer { home.remove() }
        for name in places { try home.make(name, mine) }
        try home.link(".claude-link", to: "Documents/.claude-a")
        try home.make(".claude-work")
        try home.link(".claude-work/settings.json", to: "../Documents/.claude-a/settings.json")
        try home.installer.install(for: .claude)
        home.installer.connectNew(); home.installer.refresh()
        #expect(home.has(".claude"))
        for name in places { #expect(home.text(name) == mine) }
        #expect(try home.names("Library/Application Support/Yawn").filter { $0.hasPrefix("hooks-") } == ["hooks-claude.json"])
    }

    /// One is locked when Yawn is taken out, so its entries stay. The others must not be connected again because of that.
    @Test(arguments: [".claude", ".claude-work"]) func staysOutIfOneCantBeCleaned(locked: String) throws {
        let home = try Home(".claude", ".claude-work", ".claude-home"), files = FileManager.default; defer { home.remove() }
        try home.make(locked, mine)
        try home.installer.install(for: .claude)
        try files.setAttributes([.posixPermissions: 0o400], ofItemAtPath: home.file(locked).path)
        #expect(throws: HookError.readOnly("settings.json")) { try home.installer.uninstall(for: .claude) }
        for _ in 0..<2 { home.installer.connectNew(); home.installer.refresh(); home.installer.followClaudeCode() }
        for name in [".claude", ".claude-work", ".claude-home"] { #expect(home.has(name) == (name == locked)) }
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: home.file(locked).path)
        try home.installer.uninstall(for: .claude)
        #expect(try home.text(locked) == mine && home.leftovers.isEmpty)
    }

    /// Somebody copies `~/.claude`, and removes Yawn before it looked again.
    @Test func removesFromACopyToo() throws {
        let home = try Home(".claude"); defer { home.remove() }
        try home.make(".claude", mine)
        try home.installer.install(for: .claude)
        try FileManager.default.copyItem(at: home.folder(".claude"), to: home.folder(".claude-copy"))
        try home.installer.uninstall(for: .claude)
        #expect(try home.text(".claude") == mine && home.text(".claude-copy") == mine && home.leftovers.isEmpty)
    }

    /// `~/.claude` can be a link to one of the others. Then they are the same, and undoing is still exact.
    @Test func usualOneIsALink() throws {
        let home = try Home(".claude-work"); defer { home.remove() }
        try home.link(".claude", to: ".claude-work")
        try home.installer.install(for: .claude)
        home.installer.connectNew()
        #expect(home.has(".claude-work"))
        try home.installer.uninstall(for: .claude)
        #expect(try home.text(".claude-work") == nil && home.leftovers.isEmpty)
    }

    /// Yawn sees the variable if it was opened from Terminal, and not the next time, when macOS opens it at login.
    @Test(arguments: [true, false]) func openedFromTerminalFirst(alsoUsual: Bool) throws {
        let home = try Home(usual: ".claude-work", ".claude-work"); defer { home.remove() }
        if alsoUsual { try home.make(".claude", mine) }
        try home.installer.install(for: .claude)
        var paths = home.paths; paths.claude = home.folder(".claude")
        let next = Home.installer(paths)
        next.refresh()
        #expect(next.status(of: .claude) == .installed && next.works(.claude))
        next.connectNew()
        #expect(home.has(".claude") == alsoUsual)
        #expect(next.status(of: .claude) == .installed)
        try next.uninstall(for: .claude)
        #expect(home.text(".claude-work") == nil && home.text(".claude") == (alsoUsual ? mine : nil))
    }

    /// Someone may never use `~/.claude`.
    @Test func withoutTheUsualFolder() throws {
        let home = try Home(".claude-a", ".claude-b"); defer { home.remove() }
        home.installer.connectNew()
        #expect(home.installer.status(of: .claude) == .notInstalled && !home.has(".claude-a"))
        try home.installer.install(for: .claude)
        #expect(home.has(".claude-a") && home.has(".claude-b") && home.installer.status(of: .claude) == .installed)
    }

    /// Everything as in the app: the first look connects the second one, whose first event is sent with the command from its own
    /// settings, and the Mac has to stay awake.
    @Test func workInTheSecondHoldsTheMac() async throws {
        let home = try Home(".claude", ".claude-work"); defer { home.remove() }
        let hook = Bundle(for: Marker.self).bundleURL.deletingLastPathComponent().appending(path: "YawnHook")
        try FileManager.default.removeItem(at: home.folder("YawnHook"))
        try FileManager.default.copyItem(at: hook, to: home.folder("YawnHook"))
        try FileManager.default.removeItem(at: home.folder(".claude-work"))
        try home.installer.install(for: .claude)
        try home.make(".claude-work")
        let began = ContinuousClock.now
        var fired: ContinuousClock.Instant?
        for await list in AgentMonitor(hooks: home.installer).sessions() {
            if fired == nil {
                #expect(home.has(".claude-work"), "connected at the first look")
                let json = try JSONSerialization.jsonObject(with: Data(contentsOf: home.file(".claude-work"))) as? [String: [String: [[String: Any]]]]
                let handler = (json?["hooks"]?["UserPromptSubmit"]?.first?["hooks"] as? [[String: Any]])?.first
                let shell = Process(), text = Pipe()
                shell.executableURL = URL(filePath: "/bin/sh"); shell.arguments = ["-c", try #require(handler?["command"] as? String)]; shell.standardInput = text
                fired = .now
                try home.make("Library/Application Support/Yawn/events")
                try "\(Bundle.main.executablePath ?? "/bin/sh")".write(to: home.paths.app, atomically: true, encoding: .utf8)
                try shell.run()
                text.fileHandleForWriting.write(Data(#"{"session_id":"second","hook_event_name":"UserPromptSubmit"}"#.utf8))
                try text.fileHandleForWriting.close()
            }
            if let one = list.first(where: { $0.id == "claude-second" }) {
                let closed = MacState(lidClosedSince: Date(), lidIsOpen: false, onBattery: true, batteryPercent: 80)
                #expect(one.state == .working)
                #expect(decide(sessions: [one], phoneSeen: nil, mac: closed, settings: YawnSettings(), now: Date()) == .hold(.agentsWorking))
                break
            }
            if ContinuousClock.now - began > .seconds(20) { Issue.record("never noticed"); break }
        }
        #expect(fired.map { ContinuousClock.now - $0 < .seconds(5) } == true)
    }
    private final class Marker {}
}
