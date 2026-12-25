import CryptoKit
import Foundation
import YawnCore

/// For Codex, Yawn's hooks are in a plugin of their own. ChatGPT lists them apart from the user's hooks, so "Trust all"
/// there approves only Yawn's. Codex's own program installs the plugin.
///
/// Codex wants a new approval when anything in the plugin changes, even its version number. So it has to stay as it is,
/// unless the hooks themselves must change. Then it needs a new version number as well: with the same one, an open ChatGPT
/// goes on with the old hooks, and an approval given there doesn't count (seen with 0.180.0).
struct CodexPlugin: Sendable {
    struct Hook: Sendable { var event: String, matcher: String?, command: String, timeout: Int }

    private static let id = "yawn@yawn", version = "1.0.0"
    /// The first with PreModelRequest and PostModelRequest. An older one skips them without a word and never lists them for
    /// approval. Without them Yawn wouldn't notice that Codex goes on after an answer, and the Mac might sleep.
    static let oldest = AgentVersion(0, 164, 0)

    let paths: AgentPaths
    let hooks: [Hook]
    /// Runs Codex's program with these arguments.
    let codex: @Sendable ([String]) throws -> Void
    let codexVersion: @Sendable () -> AgentVersion?
    let save: @Sendable (_ new: Data, _ file: URL, _ old: Data) throws -> Void

    private var source: URL { paths.yawn.appending(path: "codex-plugin") }
    /// Codex runs its own copy. This is where it keeps that, in a folder named after the version (seen until 0.180.0).
    private var cache: URL { paths.codex.appending(path: "plugins/cache/yawn/yawn") }
    /// Nil if there is none, or if a newer Codex keeps it somewhere else.
    private var copy: URL? {
        let folders = (try? FileManager.default.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil)) ?? []
        let copies = folders.filter { FileManager.default.fileExists(atPath: $0.appending(path: Self.hooksFile).path) }
        return copies.first(where: isOurs) ?? copies.first
    }
    private static let hooksFile = "hooks/hooks.json"
    var installedHooks: URL { (copy ?? source.appending(path: "yawn")).appending(path: Self.hooksFile) }
    private var config: URL { paths.codex.appending(path: "config.toml") }

    /// Written out, so that every macOS makes the same bytes.
    private var plugin: [String: String] {
        let events = hooks.sorted { $0.event < $1.event }.map { hook in
            let command = hook.command.replacing("\\", with: "\\\\").replacing("\"", with: "\\\"")
            let matcher = hook.matcher.map { ",\n        \"matcher\" : \"\($0)\"" } ?? ""
            return """
                "\(hook.event)" : [
                  {
                    "hooks" : [
                      {
                        "command" : "\(command)",
                        "timeout" : \(hook.timeout),
                        "type" : "command"
                      }
                    ]\(matcher)
                  }
                ]
            """
        }
        return [
            ".codex-plugin/plugin.json": """
            {
              "description" : "Tells Yawn when Codex is working.",
              "interface" : {
                "displayName" : "Yawn"
              },
              "name" : "yawn",
              "version" : "\(Self.version)"
            }
            """,
            "hooks/hooks.json": "{\n  \"hooks\" : {\n\(events.joined(separator: ",\n"))\n  }\n}",
        ]
    }
    /// The list of plugins Codex finds it in.
    private let list = """
    { "name": "yawn", "interface": { "displayName": "Yawn" }, "plugins": [{
      "name": "yawn", "source": { "source": "local", "path": "./yawn" }, "category": "Productivity",
      "policy": { "installation": "AVAILABLE", "authentication": "ON_INSTALL" } }] }
    """

    // MARK: Status

    var isInstalled: Bool { settings[["plugins", Self.id, "enabled"]] == "true" }

    /// If the copy isn't found, what Codex was given counts. Taking an approval back for that would end a connection that works.
    var isCurrent: Bool { isOurs(copy ?? source.appending(path: "yawn")) }

    private func isOurs(_ folder: URL) -> Bool { plugin.allSatisfy { (try? Data(contentsOf: folder.appending(path: $0.key))) == Data($0.value.utf8) } }

    var isTurnedOff: Bool {
        let settings = settings
        return (settings[["features", "hooks"]] ?? settings[["features", "codex_hooks"]]) == "false" || settings[["features", "plugins"]] == "false"
    }

    /// Whether Codex will really run the hooks. It keeps a hash of each hook the user trusted in config.toml.
    /// That format isn't documented (checked with codex-cli 0.179.0). If nothing there makes sense any more,
    /// an event that arrived counts as proof.
    var isTrusted: Bool {
        let settings = settings
        var trusted = 0
        for hook in hooks {
            let name = hook.event.replacing(/([a-z])([A-Z])/) { "\($0.1)_\($0.2)" }.lowercased()
            let state = ["hooks", "state", "\(Self.id):hooks/hooks.json:\(name):0:0"]
            if settings[state + ["enabled"]] == "false" { return false }
            if settings[state + ["trusted_hash"]] == hash(of: hook, name) { trusted += 1 }
        }
        if trusted > 0 { return trusted == hooks.count }
        guard let installed = try? FileManager.default.attributesOfItem(atPath: installedHooks.path)[.modificationDate] as? Date else { return false }
        return AgentEvent.read(from: paths.events).contains { $0.event.agent == .codex && $0.event.time > installed.timeIntervalSince1970 }
    }

    private func hash(of hook: Hook, _ name: String) -> String? {
        var identity: [String: Any] = ["event_name": name, "hooks": [
            ["async": false, "command": hook.command, "timeout": hook.timeout, "type": "command"] as [String: Any]]]
        identity["matcher"] = hook.matcher
        let json = try? JSONSerialization.data(withJSONObject: identity, options: [.sortedKeys, .withoutEscapingSlashes])
        return json.map { "sha256:" + SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined() }
    }

    // MARK: Codex's config.toml

    /// The path is the table, and for a `key = value` line also the key. It's empty for anything else.
    private typealias Line = (bytes: Data, path: [String], value: String?)

    /// Understands headers and values on one line, which is how Codex writes everything Yawn looks for.
    private static func lines(of toml: Data) -> [Line] {
        // The quote marks of the text being read: one, or three if it may go on over several lines.
        var table: [String] = [], quote: [Unicode.Scalar] = []
        return toml.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false).map { bytes -> Line in
            var path: [String] = [], word = "", isHeader = false, isValue = false, isOther = !quote.isEmpty
            var rest = String(decoding: bytes, as: UTF8.self).unicodeScalars[...]
            while let next = rest.popFirst() {
                if let mark = quote.first {
                    if next == "\\", mark == "\"" { _ = rest.popFirst(); continue }
                    if next == mark, rest.starts(with: quote.dropFirst()) { rest = rest.dropFirst(quote.count - 1); quote = []; continue }
                    word.unicodeScalars.append(next)
                    continue
                }
                switch next {
                case "\"", "'":
                    quote = rest.starts(with: [next, next]) ? [next, next, next] : [next]
                    rest = rest.dropFirst(quote.count - 1)
                case "#": rest = rest.suffix(0)
                case " ", "\t", "\r": break
                case "[" where !isValue: isHeader = true
                case "]" where !isValue: break
                case "," where !isValue: isOther = true     // inside a list
                case "." where !isValue, "=" where !isValue:
                    path.append(word)
                    word = ""
                    isValue = next == "="
                default: word.unicodeScalars.append(next)
                }
            }
            if quote.count == 1 { quote = [] }
            if isOther { return (bytes, [], nil) }
            if isValue { return (bytes, table + path, word) }
            if isHeader { table = path + [word] }
            return (bytes, isHeader ? table : [], nil)
        }
    }

    private var settings: [[String]: String] {
        let lines = Self.lines(of: (try? Data(contentsOf: config)) ?? Data())
        return Dictionary(lines.compactMap { line in line.value.map { (line.path, $0) } }) { $1 }
    }

    /// Takes out these tables, and leaves every other byte as it is.
    private func remove(_ ours: ([String]) -> Bool) throws {
        guard let old = try? Data(contentsOf: config) else { return }
        let lines = Self.lines(of: old)
        var kept: [Data] = []
        for line in lines {
            if !ours(line.path) { kept.append(line.bytes); continue }
            // Codex puts an empty line above each table.
            if line.value == nil, let last = kept.last, last.allSatisfy({ $0 == UInt8(ascii: "\r") }) { kept.removeLast() }
        }
        if kept.count == lines.count { return }
        if kept.last?.last == UInt8(ascii: "\r") { kept.append(Data()) }     // Codex can't read a file that ends in half a line break
        try save(Data(kept.joined(separator: [UInt8(ascii: "\n")])), config, old)
    }

    private static func isApproval(_ path: [String]) -> Bool {
        path.count > 2 && path.starts(with: ["hooks", "state"]) && path[2].hasPrefix(id + ":")
    }

    // MARK: Install and uninstall

    /// Codex works without running the hooks, although the approval is still in its settings. A new version may count it in
    /// another way. So the user is asked again, or trying again would only look as if it helped.
    func forgetApproval() throws {
        try remove(Self.isApproval)
        for name in (try? FileManager.default.contentsOfDirectory(atPath: paths.events.path)) ?? [] where name.hasPrefix("codex_") {
            try? FileManager.default.removeItem(at: paths.events.appending(path: name))     // from before, so they prove nothing
        }
    }

    func install() throws {
        // Cleaning up after an app takes this folder too. Yawn's entries go on working, but Codex can't list any plugins then.
        if isInstalled, isCurrent, !FileManager.default.fileExists(atPath: source.path) { try writeSource() }
        if isInstalled, isCurrent, copy == nil { try? codex(["plugin", "add", Self.id]) }       // somebody may have cleaned up there
        if isInstalled, isCurrent, isTrusted { return }
        if let version = codexVersion(), version < Self.oldest { throw HookError.codexTooOld }
        if isInstalled, isCurrent { return }
        let files = FileManager.default
        if files.fileExists(atPath: config.path), !files.isWritableFile(atPath: config.path) { throw HookError.readOnly(config.lastPathComponent) }
        guard files.isWritableFile(atPath: paths.codex.path) else { throw HookError.notAllowed(paths.codex.path) }
        // Codex won't run a changed plugin until it's approved again, but keeps the old approvals.
        if copy != nil, !isCurrent { try remove(Self.isApproval) }
        try? files.removeItem(at: source)
        try writeSource()
        try? codex(["plugin", "marketplace", "remove", "yawn"])     // one from another place would be in the way
        do {
            try codex(["plugin", "marketplace", "add", source.path])
            try codex(["plugin", "add", Self.id])
        } catch {
            // Codex does nothing at all with a mistake in its settings, and a newer one wouldn't either.
            if files.fileExists(atPath: config.path), (try? codex(["features", "list"])) == nil { throw HookError.unreadable(config.lastPathComponent) }
            throw error
        }
        guard isInstalled, isCurrent else { throw HookError.codexTooOld }
    }

    func uninstall() throws {
        if settings.keys.contains(where: Self.isPlugin) {
            do {
                try codex(["plugin", "remove", Self.id])
                try codex(["plugin", "marketplace", "remove", "yawn"])
            } catch {}      // Codex may be gone, or the user removed one of them. The rest goes here.
        }
        try remove { Self.isPlugin($0) || Self.isApproval($0) }
        for left in [cache, source] + notes { try? FileManager.default.removeItem(at: left) }
        rmdir(cache.deletingLastPathComponent().path)       // only if it's empty
    }

    /// When Codex runs an approved plugin, it notes what is in it, and never deletes that. It follows links only if CODEX_HOME is set.
    private var notes: [URL] {
        let folder = paths.codex.path, real = realpath(folder, nil)
        defer { free(real) }
        return Set([folder] + [real.map { String(cString: $0) }].compactMap { $0 }).map {
            paths.codex.appending(path: ".hook-trust/" + Self.note(for: $0 + "/config.toml"))
        }
    }

    /// The name of that file: a hash of the settings file's path and the plugin's name, each after its length. So no other
    /// plugin has the same (codex-rs/hooks/src/engine/plugin_trust.rs, checked with 0.180.0).
    static func note(for config: String) -> String {
        var hash = SHA256()
        for part in [config, id] {
            withUnsafeBytes(of: UInt64(part.utf8.count).littleEndian) { hash.update(bufferPointer: $0) }
            hash.update(data: Data(part.utf8))
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func isPlugin(_ path: [String]) -> Bool {
        path.starts(with: ["plugins", id]) || path.starts(with: ["marketplaces", "yawn"])
    }

    private func writeSource() throws {
        for (path, content) in plugin { try write(content, to: "yawn/" + path) }
        try write(list, to: ".agents/plugins/marketplace.json")
    }

    private func write(_ content: String, to path: String) throws {
        let file = source.appending(path: path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(content.utf8).write(to: file)
    }

    // MARK: Codex's program

    static func program(in app: URL) -> URL? {
        ["codex-cli/bin/codex", "codex"].map { app.appending(path: "Contents/Resources/" + $0) }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    /// It prints "codex-cli 0.179.0". Runs in an empty folder, because Codex may leave files in its own even for this.
    static func version(of program: URL) -> AgentVersion? {
        let output = Pipe(), home = FileManager.default.temporaryDirectory.appending(path: "yawn-codex-\(UUID())")
        defer { try? FileManager.default.removeItem(at: home) }
        guard (try? FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)) != nil,
              (try? run(program, ["--version"], home: home, patience: 5, output: output)) != nil else { return nil }
        // Never waits for more: another program called codex may have left one of its own running, with this still open.
        var said = [UInt8](repeating: 0, count: 4096)
        let reading = output.fileHandleForReading.fileDescriptor
        guard fcntl(reading, F_SETFL, O_NONBLOCK) == 0 else { return nil }
        let count = read(reading, &said, said.count)
        return String(decoding: said.prefix(max(0, count)), as: UTF8.self).split(whereSeparator: \.isWhitespace)
            .lazy.compactMap { AgentVersion($0) }.first
    }

    /// `folders` is where to look for the node that a Codex from npm needs.
    static func run(_ program: URL, _ arguments: [String], home: URL, folders: [URL] = AgentFinder().folders(), patience: TimeInterval = 20,
                    output: Pipe? = nil) throws {
        let process = Process()
        process.executableURL = program
        process.arguments = arguments
        let path = ([program.deletingLastPathComponent()] + folders).map(\.path).joined(separator: ":") + ":/usr/bin:/bin"
        process.environment = ProcessInfo.processInfo.environment.merging(["CODEX_HOME": home.path, "PATH": path]) { $1 }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output ?? FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        for (wait, signal) in [(patience, SIGTERM), (patience + 2, SIGKILL)] {
            DispatchQueue.global().asyncAfter(deadline: .now() + wait) { if process.isRunning { kill(process.processIdentifier, signal) } }
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw HookError.codexTooOld }
    }
}
