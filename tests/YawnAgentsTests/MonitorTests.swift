import Foundation
import Testing
import YawnCore
@testable import YawnAgents

/// Everything that `AgentMonitor` hands on to the installer, and would silently not do otherwise.
@Test func theMonitorAsksTheInstaller() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "yawn-tests-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let paths = AgentPaths(claude: root.appending(path: "claude"), codex: root.appending(path: "codex"), yawn: root.appending(path: "yawn"))
    for folder in [paths.claude, paths.events] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    try Data("program".utf8).write(to: root.appending(path: "YawnHook"))
    let version = Version()
    var hooks = HookInstaller(paths: paths, program: root.appending(path: "YawnHook"))
    hooks.claudeCode = { version.now }
    let update = Date(timeIntervalSince1970: 1_800_000_000)
    hooks.codexUpdated = { update }
    try hooks.install(for: .claude)
    let monitor = AgentMonitor(hooks: hooks)

    #expect(monitor.installed(.claude) != nil, "installed")
    #expect(!monitor.tellsInterrupts(.claude), "tellsInterrupts: this Claude Code is too old")
    #expect(monitor.updated(.codex) == update, "updated")
    #expect(monitor.note(.claude, false, nil) && hooks.status(of: .claude) == .silent, "note")
    let before = try Data(contentsOf: paths.settings(.claude))
    version.now = AgentVersion(3, 0, 0)
    monitor.hourly()
    #expect(try Data(contentsOf: paths.settings(.claude)) != before, "hourly: Claude Code was updated")
}

private final class Version: @unchecked Sendable { var now = AgentVersion(2, 1, 300) }
