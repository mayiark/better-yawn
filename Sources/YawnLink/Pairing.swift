import Foundation
import Security

/// The two secrets this Mac shares with the iPhone. See docs/relay-protocol.md.
struct Secrets: Codable, Equatable, Sendable {
    /// K, the wake key. The relay never sees it.
    let key: String
    /// R, the relay pass.
    let pass: String

    static func random() throws -> Secrets {
        Secrets(key: try randomBytes(32).hex, pass: try randomBytes(32).hex)
    }
}

/// What the iPhone shortcut reads from the Shortcuts folder in iCloud Drive.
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

    func write(to folder: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let file = folder.appending(path: Self.name)
        try encoder.encode(self).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        // On the disk before anything counts on it.
        let written = try FileHandle(forWritingTo: file)
        try written.synchronize()
        try written.close()
    }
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
