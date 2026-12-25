import Foundation
import YawnCore

/// Every folder this module writes in. Tests point all three at a temporary folder. `AgentFinder` also looks in the places where
/// programs are installed.
public struct AgentPaths: Sendable, Equatable {
    public var claude, codex, yawn: URL
    /// Where Claude Code may have more folders like `claude`. Nil if only that one counts.
    var home: URL?

    public init(claude: URL, codex: URL, yawn: URL, home: URL? = nil) {
        self.claude = claude; self.codex = codex; self.yawn = yawn; self.home = home
    }

    /// Follows the folders set in CLAUDE_CONFIG_DIR and CODEX_HOME. An app opened from Finder doesn't see variables
    /// that are only set in a shell profile, so those folders have to be passed in instead.
    public static func standard(environment: [String: String] = ProcessInfo.processInfo.environment) -> AgentPaths {
        let home = FileManager.default.homeDirectoryForCurrentUser
        func folder(_ variable: String, _ usual: String) -> URL {
            guard let custom = environment[variable], custom.hasPrefix("/") else { return home.appending(path: usual) }
            return URL(fileURLWithPath: custom, isDirectory: true)
        }
        return AgentPaths(claude: folder("CLAUDE_CONFIG_DIR", ".claude"), codex: folder("CODEX_HOME", ".codex"), yawn: usualYawn, home: home)
    }

    /// Where YawnHook writes unless told otherwise.
    static let usualYawn = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Application Support/Yawn")

    var events: URL { yawn.appending(path: "events") }
    /// A copy outside the app, so moving or updating Yawn doesn't change the command Codex users trusted.
    var hook: URL { yawn.appending(path: "bin/yawn-hook") }
    /// Holds the path of Yawn's program. Once that is gone, YawnHook does nothing.
    var app: URL { yawn.appending(path: "app") }
    /// What Yawn added to an agent's settings. Holds only Yawn's own entries.
    /// One for `~/.claude-work` is called hooks-claude.claude-work.json.
    func record(_ agent: AgentKind) -> URL {
        let name = folder(agent).lastPathComponent, isAnother = agent == .claude && name.hasPrefix(".claude") && name != ".claude"
        return yawn.appending(path: "hooks-\(agent.rawValue)\(isAnother ? name : "").json")
    }

    /// Whether an agent's events arrive: "yes" once one did, "no" if it works without any.
    func heard(_ agent: AgentKind) -> URL { yawn.appending(path: "heard-\(agent.rawValue)") }

    /// The oldest version of Claude Code that was used in Terminal in the last days, by its own word.
    var claudeVersion: URL { yawn.appending(path: "claude-version") }

    func noteApp(_ program: URL) {
        try? FileManager.default.createDirectory(at: yawn, withIntermediateDirectories: true)
        try? Data(program.path.utf8).write(to: app, options: .atomic)
    }

    func folder(_ agent: AgentKind) -> URL { agent == .claude ? claude : codex }
    func settings(_ agent: AgentKind) -> URL {
        folder(agent).appending(path: agent == .claude ? "settings.json" : "hooks.json")
    }
}
