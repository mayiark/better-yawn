import Foundation
import Security

/// The two secrets this Mac shares with the iPhone. See docs/relay-protocol.md.
struct Secrets: Codable, Equatable, Sendable {
    /// K, the wake key. The relay never sees it.
    let key: String
    /// R, the relay pass.
    let pass: String
    /// Whether the iPhone reads them from the pairing file in iCloud Drive. If not, its shortcut has them inside, and Yawn
    /// leaves iCloud Drive alone.
    var hasFile = true

    static func random() throws -> Secrets {
        Secrets(key: try randomBytes(32).hex, pass: try randomBytes(32).hex)
    }
}

/// What the shared Wake Mac reads from the Shortcuts folder in iCloud Drive. The one that Yawn makes doesn't need it.
struct PairingFile: Codable, Equatable {
    static let name = "yawn-pairing.json"
    var v = 1
    let url, key, pass, region, lane: String

    /// The key in the file that is there now, or nil if there is no file or it is damaged.
    static func key(in folder: URL) throws -> String? {
        struct KeyOnly: Decodable { let key: String }
        do {
            let data = try Data(contentsOf: folder.appending(path: name))
            return (try? JSONDecoder().decode(KeyOnly.self, from: data))?.key
        } catch CocoaError.fileReadNoSuchFile { return nil } catch CocoaError.fileReadNoPermission { throw PhoneLinkError.folderNotAllowed }
    }

    enum Presence { case here, missing, notDownloaded, unknown }

    /// iCloud Drive may only know the file's name so far, and reading it would wait for the download.
    static func presence(in folder: URL) -> Presence {
        var info = stat()
        guard stat(folder.appending(path: name).path, &info) == 0 else { return errno == ENOENT ? .missing : .unknown }
        return info.st_flags & UInt32(SF_DATALESS) == 0 ? .here : .notDownloaded
    }

    func write(to folder: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(self)
        do {
            let folder = open(folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard folder >= 0 else { throw PhoneLinkError.cannotSave(errno) }
            defer { close(folder) }
            try PrivateFile.write(data, to: Self.name, in: folder)
        } catch PhoneLinkError.cannotSave(ENOENT) { throw PhoneLinkError.noShortcutsFolder
        } catch PhoneLinkError.cannotSave(EACCES), PhoneLinkError.cannotSave(EPERM) { throw PhoneLinkError.folderNotAllowed }
    }

    /// What is left if Yawn was stopped while it wrote the file.
    static func removeUnfinished(in folder: URL) { unlink(folder.appending(path: PrivateFile.unfinished(name)).path) }
}

/// Where the secrets are kept. Tests use one in memory.
protocol SecretStore: Sendable {
    func load() throws -> Secrets?
    func save(_ secrets: Secrets) throws
    /// Does nothing if there are none.
    func delete() throws
}

func randomBytes(_ count: Int) throws -> [UInt8] {
    var bytes = [UInt8](repeating: 0, count: count)
    let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
    guard status == errSecSuccess else { throw PhoneLinkError.cannotSave(status) }
    return bytes
}

extension Sequence where Element == UInt8 {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}
