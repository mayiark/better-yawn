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
    /// Editors keep their extensions in folders of their own.
    private static let editors = ["~/.vscode", "~/.vscode-insiders", "~/.vscode-oss", "~/.cursor", "~/.windsurf"]

    /// The oldest Claude Code here, as they all read the same settings: in Terminal, inside the Claude app and in editors.
    /// Only looks at files, like the rest of this. Some don't show the version: scripts that people write themselves, and what pnpm,
    /// Volta, mise and asdf put in the program's place. Then it is the one that was `used` in Terminal, or nil if that isn't known.
    func oldestClaudeCode(used: AgentVersion? = nil) -> AgentVersion? {
        let commands = Set(folders().map { $0.appending(path: "claude") }.filter(isProgram).map { $0.resolvingSymlinksInPath() }).map(version(of:))
        // The app downloads its own, one folder for each version.
        let inApp = expand("~/Library/Application Support/Claude/claude-code/*").compactMap { AgentVersion($0.lastPathComponent) }
        // An editor leaves the last version of an extension there for a while.
        let inEditors = Self.editors.compactMap { expand("\($0)/extensions/*").compactMap { Self.named($0.lastPathComponent) }.max() }
        let known = commands.compactMap { $0 } + inApp + inEditors
        if commands.contains(nil) || known.isEmpty { return used.flatMap { (known + [$0]).min() } }
        return known.min()
    }

    private func version(of program: URL) -> AgentVersion? {
        // npm's says so in its package. Claude's older installer puts a script next to the package's folder.
        var folder = program.deletingLastPathComponent(), package = version(in: folder.appending(path: "node_modules/@anthropic-ai/claude-code"))
        for _ in 0..<3 where package == nil { package = version(in: folder); folder.deleteLastPathComponent() }
        if let package { return package }
        // Claude's installer makes claude/versions/2.1.335, Homebrew claude-code/2.1.335/claude.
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
    /// The one inside ChatGPT, or else the Terminal command. nvm keeps the Codex of each older Node, and Homebrew's and npm's can be
    /// there together. All of them read the same settings, so one that is too old for Yawn is only asked if there is no other.
    /// Adding Yawn takes several steps. `chosen` keeps the one that was new enough, so that the others don't run again for each.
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

    /// When one of the Codex programs here was last put in place. Their versions would only be known by running them.
    func codexUpdated() -> Date? {
        let commands = folders().map { $0.appending(path: "codex") }.filter(isProgram)
        let programs = commands + commands.map { $0.resolvingSymlinksInPath() } + [app(of: .codex).flatMap(CodexPlugin.program(in:))].compactMap { $0 }
        return programs.compactMap { program in
            var info = stat()       // of a link itself, which may be all that changes
            // Unlike the date of its content, this one can't come from the download.
            return lstat(program.path, &info) == 0 ? Date(timeIntervalSince1970: Double(info.st_ctimespec.tv_sec)) : nil
        }.max()
    }
}
