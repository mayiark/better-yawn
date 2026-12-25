import Foundation
import os

/// A version such as 2.1.335.
struct AgentVersion: Comparable, Sendable {
    private let parts: [Int]

    init(_ major: Int, _ minor: Int, _ patch: Int) { parts = [major, minor, patch] }

    /// The start of the text, so "2.1.335-darwin-arm64" works too.
    init?(_ text: some StringProtocol) {
        parts = text.prefix { $0.isASCII && ($0.isNumber || $0 == ".") }.split(separator: ".").compactMap { Int($0) }
        if parts.count != 3 { return nil }
    }

    var text: String { parts.map(String.init).joined(separator: ".") }

    static func < (a: Self, b: Self) -> Bool { a.parts.lexicographicallyPrecedes(b.parts) }
}

extension AgentFinder {
    /// Editors keep their extensions in a folder inside these.
    private static let editors = ["~/.vscode", "~/.vscode-insiders", "~/.vscode-oss", "~/.cursor", "~/.windsurf"]

    /// The oldest Claude Code on this Mac: in Terminal, inside the Claude app or in an editor. All of them read the same
    /// settings. Some don't show their version in their files: scripts that users write themselves, and what pnpm, Volta, mise
    /// and asdf put in the program's place. Then `used`, the version that was used in Terminal, counts as well. If that is
    /// unknown too, the result is nil.
    func oldestClaudeCode(used: AgentVersion? = nil) -> AgentVersion? {
        let commands = Set(folders().map { $0.appending(path: "claude") }.filter(isProgram).map { $0.resolvingSymlinksInPath() }).map(version(of:))
        // The Claude app downloads its own Claude Code, with one folder for each version.
        let inApp = expand("~/Library/Application Support/Claude/claude-code/*").compactMap { AgentVersion($0.lastPathComponent) }
        // An editor keeps the previous version of an extension for a while, so only the newest one in each editor counts.
        // The names of other extensions can contain a version in the same way, such as "someone.switcher-for-claude-code-0.5.0".
        let inEditors = Self.editors.compactMap { editor in
            expand("\(editor)/extensions/*").map(\.lastPathComponent).filter { $0.lowercased().hasPrefix("anthropic.claude-code-") }.compactMap(Self.named).max()
        }
        let known = commands.compactMap { $0 } + inApp + inEditors
        if commands.contains(nil) || known.isEmpty { return used.flatMap { (known + [$0]).min() } }
        return known.min()
    }

    private func version(of program: URL) -> AgentVersion? {
        // npm installs a package.json that contains the version. Claude Code's older installer puts a script next to the
        // package's folder.
        var folder = program.deletingLastPathComponent(), package = version(in: folder.appending(path: "node_modules/@anthropic-ai/claude-code"))
        for _ in 0..<3 where package == nil { package = version(in: folder); folder.deleteLastPathComponent() }
        if let package { return package }
        // Claude Code's own installer makes claude/versions/2.1.335, and Homebrew makes claude-code/2.1.335/claude.
        let path = program.pathComponents
        return path.indices.dropFirst(2).lazy.compactMap { i in
            path[i - 1].hasPrefix("claude") || path[i - 1] == "versions" && path[i - 2] == "claude" ? AgentVersion(path[i]) : Self.named(path[i])
        }.first
    }

    private func version(in folder: URL) -> AgentVersion? {
        struct Package: Decodable { var name, version: String }
        guard let data = try? Data(contentsOf: folder.appending(path: "package.json")), let package = try? JSONDecoder().decode(Package.self, from: data),
              package.name.hasPrefix("@anthropic-ai/claude-code") else { return nil }
        return AgentVersion(package.version)
    }

    /// The version in a folder's name, such as anthropic.claude-code-2.1.335-darwin-arm64.
    private static func named(_ name: String) -> AgentVersion? {
        name.range(of: "claude-code-").flatMap { AgentVersion(name[$0.upperBound...]) }
    }
}

extension AgentFinder {
    /// The Codex that installs Yawn's plugin: the first one that is new enough, beginning with the one inside ChatGPT. If there
    /// is none, the first one. There can be several, for example from Homebrew and npm, and nvm keeps one for each older Node.
    /// All of them read the same settings.
    /// Installing the plugin calls this several times. `chosen` keeps the one that was new enough, so the others aren't asked for
    /// their version again.
    func codex(_ chosen: OSAllocatedUnfairLock<URL?> = .init(initialState: nil)) -> URL? {
        let programs = [app(of: .codex).flatMap(CodexPlugin.program(in:))].compactMap { $0 } + folders().map { $0.appending(path: "codex") }.filter(isProgram)
        var seen: Set<URL> = []
        let different = programs.filter { seen.insert($0.resolvingSymlinksInPath()).inserted }
        guard different.count > 1 else { return different.first }
        if let before = chosen.withLock({ $0 }), different.contains(before) { return before }
        let new = different.first { CodexPlugin.version(of: $0).map { $0 >= CodexPlugin.oldest } ?? false }
        chosen.withLock { $0 = new }
        return new ?? different.first
    }

    /// When a Codex on this Mac was last installed or updated. The files tell that without running each Codex to ask for its
    /// version.
    func codexUpdated() -> Date? {
        let commands = folders().map { $0.appending(path: "codex") }.filter(isProgram)
        let programs = commands + commands.map { $0.resolvingSymlinksInPath() } + [app(of: .codex).flatMap(CodexPlugin.program(in:))].compactMap { $0 }
        return programs.compactMap { program in
            var info = stat()       // of the link itself, because an update may change nothing else
            // The time of the last change to the file or its attributes. Unlike the modification date, it can't be an older date
            // that came with the download.
            return lstat(program.path, &info) == 0 ? Date(timeIntervalSince1970: Double(info.st_ctimespec.tv_sec)) : nil
        }.max()
    }
}
