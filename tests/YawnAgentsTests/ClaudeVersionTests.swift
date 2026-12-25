import Foundation
import os
import Testing
import YawnCore
@testable import YawnAgents

/// Nothing here touches the real home folder.
private struct Place {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: "yawn-tests-\(UUID())")
    var paths: AgentPaths { AgentPaths(claude: root.appending(path: "claude"), codex: root.appending(path: "codex"), yawn: root.appending(path: "yawn")) }
    var finder: AgentFinder { AgentFinder(home: root.appending(path: "home"), root: root, path: "", apps: { _ in [] }) }
    var oldest: AgentVersion? { finder.oldestClaudeCode() }

    func add(_ path: String, _ text: String = "") throws {
        let file = root.appending(path: path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
    }
    func link(_ path: String, to target: String) throws {
        let file = root.appending(path: path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: root.appending(path: target))
    }
    func addNative(_ version: String) throws {
        try add("home/.local/share/claude/versions/\(version)")
        try link("home/.local/bin/claude", to: "home/.local/share/claude/versions/\(version)")
    }

    func installer(_ version: AgentVersion?) throws -> HookInstaller {
        try FileManager.default.createDirectory(at: paths.claude, withIntermediateDirectories: true)
        try add("YawnHook", "program")
        var installer = HookInstaller(paths: paths, program: root.appending(path: "YawnHook"))
        installer.claudeCode = { version }
        return installer
    }
    var settings: String { (try? String(contentsOf: paths.settings(.claude), encoding: .utf8)) ?? "" }
    var events: Set<String> {
        let all = (try? JSONSerialization.jsonObject(with: Data(settings.utf8))) as? [String: Any]
        return Set((all?["hooks"] as? [String: Any] ?? [:]).keys)
    }
    func remove() { try? FileManager.default.removeItem(at: root) }
}

/// Minutes after the last event until the turn counts as over, looking every 10 s for 90 minutes. Nil if it never does.
private func minutesUntilOver(_ names: [String], silent: Set<AgentKind> = [.claude], cpu: (Double) -> Double = { _ in 0 },
                              commands: [AgentProcess.Command] = [], from: Int = 0) -> Int? {
    var tracker = SessionTracker()
    tracker.silentAboutInterrupts = silent
    let events = names.enumerated().map { i, name in
        AgentEvent(agent: .claude, session: "s", event: name, time: 1_000_000 + Double(i), total: 7000 + Double(i), awake: 5000 + Double(i), boot: "b", pid: 7, started: 1)
    }
    for t in stride(from: from * 60, through: 5400, by: 10) {
        let time = Double(t + names.count), clock = Clock(now: Moment(time: 1_000_000 + time, total: 7000 + time, awake: 5000 + time), boot: "b")
        let list = tracker.sessions(events: events, processes: [AgentProcess(agent: .claude, pid: 7, started: 1, cpu: cpu(time), commands: commands)],
                                    hooked: [.claude], clock: clock)
        if list.first?.state != .working { return t / 60 }
    }
    return nil
}

private let always: Set = ["UserPromptSubmit", "Notification", "Stop", "SubagentStop", "SessionEnd"]
private let all = always.union(["PostToolBatch", "PermissionRequest", "SubagentStart", "StopFailure", "Interrupt", "PreCompact"])

@Suite struct ClaudeVersionTests {
    @Test func comparesNumbers() {
        #expect(AgentVersion("2.1.99")! < AgentVersion("2.1.101")!)
        #expect(AgentVersion("2.1.335-darwin-arm64") == AgentVersion(2, 1, 335))
        for text in ["", "2.1", "latest", "2.1.3.4", "v2.1.3"] { #expect(AgentVersion(text) == nil) }
    }

    private static let package = #"{ "name": "@anthropic-ai/claude-code", "version": "2.1.90" }"#

    @Test func findsTheVersionOfEveryInstallation() throws {
        func oldest(_ make: (Place) throws -> Void) throws -> AgentVersion? {
            let place = Place(); defer { place.remove() }
            try make(place)
            return place.oldest
        }
        let known = AgentVersion(2, 1, 90)
        #expect(try oldest { _ in } == nil)
        #expect(try oldest { try $0.addNative("2.1.90") } == known)
        #expect(try oldest {        // npm with nvm, whose folder has a version too
            let node = "home/.nvm/versions/node/v24.1.0"
            try $0.add("\(node)/lib/node_modules/@anthropic-ai/claude-code/package.json", Self.package)
            try $0.add("\(node)/lib/node_modules/@anthropic-ai/claude-code/bin/claude.exe")
            try $0.link("\(node)/bin/claude", to: "\(node)/lib/node_modules/@anthropic-ai/claude-code/bin/claude.exe")
        } == known)
        #expect(try oldest {        // Claude's older installer
            try $0.add("home/.claude/local/claude", "#!/bin/sh")
            try $0.add("home/.claude/local/node_modules/@anthropic-ai/claude-code/package.json", Self.package)
        } == known)
        for cask in ["claude-code", "claude-code@latest"] {
            #expect(try oldest {
                try $0.add("opt/homebrew/Caskroom/\(cask)/2.1.90/claude")
                try $0.link("opt/homebrew/bin/claude", to: "opt/homebrew/Caskroom/\(cask)/2.1.90/claude")
            } == known)
        }
        #expect(try oldest {
            try $0.add("nix/store/abc-claude-code-2.1.90/bin/claude")
            try $0.link("home/.nix-profile/bin/claude", to: "nix/store/abc-claude-code-2.1.90/bin/claude")
        } == known)
        #expect(try oldest { try $0.add("home/Library/Application Support/Claude/claude-code/2.1.90/a/claude.app/Contents/Info.plist") } == known)
        #expect(try oldest { try $0.add("home/.vscode/extensions/anthropic.claude-code-2.1.90-darwin-arm64/package.json") } == known)
    }

    @Test func theOldestDecides() throws {
        let place = Place(); defer { place.remove() }
        try place.addNative("2.1.350")
        try place.add("home/Library/Application Support/Claude/claude-code/2.1.340/a/claude")
        try place.add("home/Library/Application Support/Claude/claude-code/next", "2.1.360")
        #expect(place.oldest == AgentVersion(2, 1, 340))
        // What an update leaves behind isn't used any more.
        for version in ["2.1.90", "2.1.339"] { try place.add("home/.cursor/extensions/anthropic.claude-code-\(version)-darwin-arm64/package.json") }
        try place.add("home/.local/share/claude/versions/2.1.80")
        #expect(place.oldest == AgentVersion(2, 1, 339))
        // Extensions of others that only have it in their name.
        for other in ["someone.switcher-for-claude-code-0.5.0", "someone.claude-code-usage-1.0.3"] { try place.add("home/.vscode/extensions/\(other)/package.json") }
        #expect(place.oldest == AgentVersion(2, 1, 339))
        try place.add("home/bin/claude", "#!/bin/sh\nexec claude-from-elsewhere")
        #expect(place.oldest == nil, "nobody knows what this one runs")
    }

    /// What starts Claude Code here doesn't show its version: a script, or a program that all commands share.
    @Test(arguments: ["pnpm", "pnpm 11", "Volta", "mise", "mise with npm", "asdf", "nodenv", "own script", "own script in place of Claude's link"])
    func whatHidesTheVersion(kind: String) throws {
        let place = Place(); defer { place.remove() }
        let node = "lib/node_modules/@anthropic-ai/claude-code", script = "#!/bin/sh\nexec something \"$@\"\n"
        func npm(_ folder: String) throws {
            try place.add("\(folder)/\(node)/package.json", Self.package); try place.add("\(folder)/\(node)/bin/claude.exe")
            try place.link("\(folder)/bin/claude", to: "\(folder)/\(node)/bin/claude.exe")
        }
        switch kind {
        case "pnpm": try place.add("home/Library/pnpm/claude", script)
        case "pnpm 11": try place.add("home/Library/pnpm/bin/claude", script)
        case "Volta": try place.add("home/.volta/bin/volta-shim"); try place.link("home/.volta/bin/claude", to: "home/.volta/bin/volta-shim")
        case "mise":
            try place.add("home/.local/share/mise/installs/claude/2.1.90/claude")
            try place.add("opt/homebrew/bin/mise"); try place.link("home/.local/share/mise/shims/claude", to: "opt/homebrew/bin/mise")
        case "mise with npm":
            try npm("home/.local/share/mise/installs/node/24.1.0")
            try place.add("opt/homebrew/bin/mise"); try place.link("home/.local/share/mise/shims/claude", to: "opt/homebrew/bin/mise")
        case "asdf": try npm("home/.asdf/installs/nodejs/24.1.0"); try place.add("home/.asdf/shims/claude", script)
        case "nodenv": try npm("home/.nodenv/versions/24.1.0"); try place.add("home/.nodenv/shims/claude", script)
        case "own script": try place.addNative("2.1.90"); try place.add("home/bin/claude", script)
        default: try place.add("home/.local/share/claude/versions/2.1.90"); try place.add("home/.local/bin/claude", script)
        }
        #expect(place.oldest == nil)
        #expect(place.finder.oldestClaudeCode(used: AgentVersion(2, 1, 90)) == AgentVersion(2, 1, 90))
        // The one inside the Claude app reads the same settings, so an older one still decides.
        try place.add("home/Library/Application Support/Claude/claude-code/2.1.80/a/claude")
        #expect(place.oldest == nil, "nobody knows whether the other one is older still")
        #expect(place.finder.oldestClaudeCode(used: AgentVersion(2, 1, 90)) == AgentVersion(2, 1, 80))
    }

    @Test func whereTheVersionShowsNobodyIsAsked() throws {
        let place = Place(); defer { place.remove() }
        try place.addNative("2.1.350")
        #expect(place.finder.oldestClaudeCode(used: AgentVersion(2, 1, 90)) == AgentVersion(2, 1, 350))
    }

    /// The first prompt tells the version, and the rest of Yawn's entries follow. Taking Yawn out takes this along.
    @Test func aClaudeCodeThatHidesItsVersionTellsIt() async throws {
        let place = Place(); defer { place.remove() }
        try place.add("home/Library/pnpm/claude", "#!/bin/sh")
        var hooks = try place.installer(nil)
        let paths = place.paths, finder = place.finder
        hooks.claudeCode = { finder.oldestClaudeCode(used: HookInstaller.used(paths)) }
        try hooks.install(for: .claude)
        #expect(place.events == always.union(["PostToolUse"]))

        let clock = Clock.read(), now = clock.now, installer = hooks
        func event(_ session: String, _ version: String?) throws {
            let event = AgentEvent(agent: .claude, session: session, event: "Stop", time: now.time, total: now.total, awake: now.awake, boot: clock.boot, version: version)
            try FileManager.default.createDirectory(at: paths.events, withIntermediateDirectories: true)
            try JSONEncoder().encode(event).write(to: paths.events.appending(path: "claude_\(session)_Stop.json"))
        }
        func look() async {
            var monitor = AgentMonitor(paths: paths, pace: .init(idle: 0.02), hooksWork: { _ in true }, processes: { [] })
            monitor.noteVersion = { installer.note($0) }
            var updates = monitor.sessions().makeAsyncIterator(); _ = await updates.next()
        }
        try event("a", nil); await look()
        #expect(place.events == always.union(["PostToolUse"]), "an older one that says nothing")
        try event("b", "2.1.355"); await look()
        #expect(place.events == all)
        try event("c", "2.1.334"); await look()
        #expect(place.events == all.subtracting(["Interrupt"]), "a window from before the update is still open")
        try event("d", "unknown"); await look()
        #expect(place.events == always.union(["PostToolUse"]), "an old one that doesn't say its version")

        // The old one may be used again tomorrow, so its last word counts for a week.
        func pass(_ days: Double) throws {
            try FileManager.default.setAttributes([.modificationDate: Date.now - days * 86_400], ofItemAtPath: paths.claudeVersion.path)
        }
        for session in ["c", "d"] { try FileManager.default.removeItem(at: paths.events.appending(path: "claude_\(session)_Stop.json")) }
        try pass(6); await look()
        #expect(place.events == always.union(["PostToolUse"]))
        try event("d", "unknown"); await look()
        try FileManager.default.removeItem(at: paths.events.appending(path: "claude_d_Stop.json"))
        let noted = try FileManager.default.attributesOfItem(atPath: paths.claudeVersion.path)[.modificationDate] as? Date
        #expect(try Date.now.timeIntervalSince(#require(noted)) < 3600, "heard again, so the week starts again")
        try pass(8); await look()
        #expect(place.events == all)

        try hooks.uninstall(for: .claude)
        await look()
        #expect(!FileManager.default.fileExists(atPath: paths.claudeVersion.path))
        #expect(!place.settings.contains("yawn-hook"))
    }

    @Test(arguments: [("claude-code_2-1-355_harness", "2.1.355"), ("claude-code_2-1-355_agent", "unknown"), ("claude-code_2-1-355", "unknown"), ("mine", "unknown"), ("", "unknown"), (nil, "unknown"),
                      ("claude-code_2-1-355_harness SECRET", "unknown"), ("claude-code_../../1_harness", "unknown")] as [(String?, String?)])
    func yawnHookNotesWhatClaudeCodeSaysItIs(said: String?, version: String?) throws {
        let place = Place(); defer { place.remove() }
        try place.add("app"); try place.add("yawn/app", place.root.appending(path: "app").path)
        try place.add("in.json", #"{"session_id":"s","hook_event_name":"UserPromptSubmit","prompt":"SECRET"}"#)
        // Left alone by the shell that starts it. If the tests run inside the Claude app, the hook would find that one.
        let run = Process(), file = place.paths.events.appending(path: "claude_s_UserPromptSubmit.json")
        run.executableURL = URL(filePath: "/bin/sh")
        run.arguments = ["-c", #"(sleep 0.3; "$0" claude "$1" < "$2") > /dev/null 2>&1 &"#, HookTests.hook.path, place.paths.events.path, place.root.appending(path: "in.json").path]
        run.environment = ["PATH": "/usr/bin:/bin"].merging(said.map { ["AI_AGENT": $0] } ?? [:]) { $1 }
        try run.run(); run.waitUntilExit()
        for _ in 0..<500 where !FileManager.default.fileExists(atPath: file.path) { usleep(10_000) }
        let text = try String(contentsOf: file, encoding: .utf8), event = try JSONDecoder().decode(AgentEvent.self, from: Data(text.utf8))
        #expect(event.pid == nil && event.version == version)
        #expect(!text.contains("SECRET") && !text.contains("mine"))
    }

    @Test(arguments: [
        (AgentVersion(2, 1, 335), all),
        (AgentVersion(2, 1, 334), all.subtracting(["Interrupt"])),
        (AgentVersion(2, 1, 101), always.union(["PermissionRequest", "SubagentStart", "StopFailure", "PostToolUse", "PreCompact"])),
        (AgentVersion(2, 1, 77), always.union(["PermissionRequest", "SubagentStart", "PostToolUse", "PreCompact"])),
        (nil, always.union(["PostToolUse"])),
    ] as [(AgentVersion?, Set<String>)]) func writesOnlyWhatClaudeCodeKnows(version: AgentVersion?, expected: Set<String>) throws {
        let place = Place(); defer { place.remove() }
        let hooks = try place.installer(version)
        try place.add("claude/settings.json", #"{"permissions":{"deny":["Read(./.env)"]}}"#)
        try hooks.install(for: .claude)
        #expect(place.events == expected)
        #expect(hooks.status(of: .claude) == .installed)
        try hooks.uninstall(for: .claude)
        #expect(place.settings.contains("Read(./.env)") && !place.settings.contains("yawn-hook"))
    }

    /// Someone who has Yawn since before it looked at the version, then updates Claude Code.
    @Test func putsRightWhatIsThereAndAddsTheRestLater() throws {
        let place = Place(); defer { place.remove() }
        try place.installer(AgentVersion(3, 0, 0)).install(for: .claude)
        #expect(place.events == all)
        let old = try place.installer(AgentVersion(2, 1, 334))
        old.refresh()
        #expect(place.events == all.subtracting(["Interrupt"]))
        let updated = try place.installer(AgentVersion(2, 1, 357))
        #expect(updated.status(of: .claude) == .installed, "it works all the same until then")
        updated.refresh()
        #expect(place.events == all)
        let text = place.settings
        updated.refresh()
        #expect(place.settings == text)
    }

    /// Claude Code updates itself while Yawn runs.
    @Test func theMonitorLooksForUpdates() async throws {
        let place = Place(); defer { place.remove() }
        try place.installer(AgentVersion(2, 1, 334)).install(for: .claude)
        let updated = try place.installer(AgentVersion(2, 1, 357))
        let atFirst = OSAllocatedUnfairLock<Set<String>?>(initialState: nil)
        var monitor = AgentMonitor(paths: place.paths, pace: .init(idle: 0.02, report: 0.05, hour: 0.3), hooksWork: { _ in true },
                                   processes: { atFirst.withLock { $0 = $0 ?? place.events }; return [] })
        monitor.hourly = updated.followClaudeCode
        var updates = monitor.sessions().makeAsyncIterator()
        for _ in 0..<500 where !place.events.contains("Interrupt") { _ = await updates.next() }
        #expect(place.events == all)
        #expect(atFirst.withLock { $0 }?.contains("Interrupt") == false, "not at once: the app already does that when it starts")
    }

    /// Without `Interrupt` nothing says that the user pressed Esc. The Mac shouldn't stay awake for an hour then.
    @Test func aTurnThatWasStoppedDoesNotHoldForLong() {
        #expect(minutesUntilOver(["UserPromptSubmit"]) == 15)
        #expect(minutesUntilOver(["UserPromptSubmit", "PostToolBatch"]) == 15)
        #expect(minutesUntilOver(["UserPromptSubmit", "IdleReminder"]) == 0, "Claude Code says that it waits")
        #expect(minutesUntilOver(["UserPromptSubmit"], silent: []) == 60, "a Claude Code that has Interrupt")
        #expect(minutesUntilOver(["UserPromptSubmit"], from: 40) == 45, "Yawn was opened later, and 5 minutes show enough")
    }

    @Test func workIsNotTakenForStopped() {
        #expect(minutesUntilOver(["UserPromptSubmit"], cpu: { $0 * 0.0025 }) == nil, "an answer streams in")
        #expect(minutesUntilOver(["UserPromptSubmit"], cpu: { max(0, $0 - 600) * 0.0025 }) == nil, "the model took 10 minutes to begin")
        #expect(minutesUntilOver(["UserPromptSubmit"], commands: [.init(pid: 9, started: 5002, cpu: 0, listens: false)]) == nil, "a command runs")
        #expect(minutesUntilOver(["UserPromptSubmit", "ToolRequest"]) == 60, "an MCP tool may run")
    }

    @Test(arguments: [AgentVersion(2, 1, 334), AgentVersion(2, 1, 335)]) func knowsWhetherItHearsOfInterrupts(version: AgentVersion) throws {
        let place = Place(); defer { place.remove() }
        let hooks = try place.installer(version)
        try hooks.install(for: .claude)
        #expect(hooks.tellsInterrupts(.claude) == (version == AgentVersion(2, 1, 335)))
        #expect(hooks.tellsInterrupts(.codex))
    }

    @Test func nothingIsAddedToSettingsWithoutYawn() throws {
        let place = Place(); defer { place.remove() }
        let hooks = try place.installer(AgentVersion(2, 1, 357))
        try place.add("claude/settings.json", "{}")
        hooks.followClaudeCode()
        #expect(place.settings == "{}")
        try hooks.install(for: .claude)
        try place.add("claude/settings.json", "{}")
        try place.installer(nil).followClaudeCode()
        #expect(place.settings == "{}")
    }

    @Test func anUpdatePutsNothingBackThatTheUserRemoved() throws {
        let place = Place(); defer { place.remove() }
        try place.installer(AgentVersion(2, 1, 334)).install(for: .claude)
        var all = try JSONSerialization.jsonObject(with: Data(place.settings.utf8)) as! [String: Any], hooks = all["hooks"] as! [String: Any]
        hooks["Stop"] = nil; all["hooks"] = hooks
        try JSONSerialization.data(withJSONObject: all).write(to: place.paths.settings(.claude))
        let text = place.settings
        try place.installer(AgentVersion(2, 1, 357)).refresh()
        #expect(place.settings == text)
    }
}
