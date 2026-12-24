import AppKit
import YawnCore

/// An agent this person has, and where. At least one of the two is set.
public struct InstalledAgent: Equatable, Sendable {
    public var agent: AgentKind
    /// The Terminal command, such as ~/.local/bin/claude.
    public var command: URL?
    /// The desktop app that has the agent inside.
    public var app: URL?

    public init(agent: AgentKind, command: URL? = nil, app: URL? = nil) {
        self.agent = agent; self.command = command; self.app = app
    }
}

/// Finds installed agents by looking for files, without running anything.
public struct AgentFinder: Sendable {
    /// To support another agent, add it to AgentKind and here.
    private static let known: [AgentKind: (command: String, bundleID: String)] = [
        .claude: ("claude", "com.anthropic.claudefordesktop"),
        .codex: ("codex", "com.openai.codex"),   // the ID of the ChatGPT app that has Codex inside
    ]

    /// Where installers and package managers put commands. A menu bar app doesn't get the Terminal's PATH.
    private static let places = [
        "~/.local/bin", "~/bin", "~/.claude/local",                                  // native installers, and Claude's older one
        "/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin",                     // Homebrew, npm, MacPorts
        "~/.npm-global/bin", "~/.npm-packages/bin", "~/.npm/bin", "~/n/bin",         // npm with its own folder
        "~/.bun/bin", "~/.cache/.bun/bin", "~/Library/pnpm", "~/Library/pnpm/bin", "~/.local/share/pnpm",
        "~/.yarn/bin", "~/.config/yarn/global/node_modules/.bin", "~/.deno/bin", "~/.cargo/bin",
        "~/.volta/bin", "~/.nvm/versions/node/*/bin", "~/.config/nvm/versions/node/*/bin", "~/.nodenv/shims",
        "~/.local/share/fnm/node-versions/*/installation/bin", "~/.fnm/node-versions/*/installation/bin",
        "~/Library/Application Support/fnm/node-versions/*/installation/bin",
        "~/.local/share/mise/shims", "~/.local/share/mise/installs/*/*/bin", "~/.asdf/shims", "~/.asdf/installs/nodejs/*/bin",
        "~/.proto/bin", "~/.proto/shims",
        "~/.nix-profile/bin", "~/.local/state/nix/profile/bin", "/run/current-system/sw/bin", "/nix/var/nix/profiles/default/bin",
    ]

    private let home: URL, root: URL, path: String
    private let apps: @Sendable (_ bundleID: String) -> [URL]

    public init() {
        self.init(home: FileManager.default.homeDirectoryForCurrentUser, root: URL(fileURLWithPath: "/"),
                  path: ProcessInfo.processInfo.environment["PATH"] ?? "",
                  apps: { NSWorkspace.shared.urlsForApplications(withBundleIdentifier: $0) })
    }

    init(home: URL, root: URL, path: String, apps: @escaping @Sendable (String) -> [URL]) {
        self.home = home; self.root = root; self.path = path; self.apps = apps
    }

    /// The agents this person has, in a fixed order. Empty means they need to install one.
    /// Takes a few milliseconds, so call it again whenever the answer is about to be shown.
    public func installed() -> [InstalledAgent] {
        let folders = folders()
        return AgentKind.allCases.compactMap { agent in
            guard let command = Self.known[agent]?.command else { return nil }
            let found = InstalledAgent(agent: agent, command: folders.lazy.map { $0.appending(path: command) }.first(where: isProgram),
                                       app: app(of: agent))
            return found.command == nil && found.app == nil ? nil : found
        }
    }

    /// The desktop app, if it is in an Applications folder.
    public func app(of agent: AgentKind) -> URL? {
        Self.known[agent].flatMap { apps($0.bundleID).first(where: isUsable) }
    }

    /// Every folder that may hold commands.
    func folders() -> [URL] {
        // macOS lets people and installers add folders to everyone's PATH here.
        let lists = [root.appending(path: "etc/paths")] + contents(root.appending(path: "etc/paths.d"))
        let shared = lists.flatMap { ((try? String(contentsOf: $0, encoding: .utf8)) ?? "").split(whereSeparator: \.isNewline).map(String.init) }
        // npm's own settings can say that its programs are elsewhere. They may also hold keys for npm, so only the lines with
        // `prefix` are looked at, and nothing of the file is kept.
        let npm = ((try? String(contentsOf: home.appending(path: ".npmrc"), encoding: .utf8)) ?? "").split(whereSeparator: \.isNewline)
            .map { $0.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) } }
            .filter { $0.count == 2 && $0[0] == "prefix" }
            .map { $0[1].trimmingCharacters(in: ["\"", "'"]).replacing("${HOME}", with: "~") + "/bin" }
        return path.split(separator: ":").map { URL(fileURLWithPath: String($0)) } + (Self.places + npm + shared).flatMap(expand)
    }

    /// Fills in `~` and each `*`.
    func expand(_ place: String) -> [URL] {
        let inHome = place.hasPrefix("~")
        return place.dropFirst(inHome ? 1 : 0).split(separator: "/").reduce([inHome ? home : root]) { found, part in
            part == "*" ? found.flatMap(contents) : found.map { $0.appending(path: String(part)) }
        }
    }

    private func contents(_ folder: URL) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
    }

    /// Follows links, so what an uninstaller left behind doesn't count.
    func isProgram(_ file: URL) -> Bool {
        var isFolder: ObjCBool = false
        return FileManager.default.fileExists(atPath: file.path, isDirectory: &isFolder) && !isFolder.boolValue
            && FileManager.default.isExecutableFile(atPath: file.path)
    }

    /// macOS also knows apps in downloads, projects, the Trash and on installer disks. Any of them can call itself ChatGPT, and
    /// Yawn runs the Codex inside without anybody opening it. So only an app that somebody has put in its place counts.
    private func isUsable(_ app: URL) -> Bool {
        FileManager.default.fileExists(atPath: app.path)
            && [root, home].contains { app.path.hasPrefix($0.appending(path: "Applications").path + "/") }
    }
}
