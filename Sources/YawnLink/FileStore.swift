import Foundation
import IOKit

/// The secrets in a file that only this user can read.
///
/// Not in the keychain: an app without a paid signature counts as a new app after every update, so macOS could ask for a
/// password then. Little is lost, because the shortcut or the pairing file holds the same key, and
/// nobody can open or run anything with it.
struct FileStore: SecretStore {
    private struct Saved: Codable {
        let key, pass, mac: String
        /// False if there is no pairing file. Nil means true: older versions always wrote one and didn't save this.
        var file: Bool?
    }
    static let name = "iphone.json"
    static let nextName = "iphone-next.json"

    let folder: URL
    var name = Self.name
    var hardwareID: @Sendable () throws -> String = Self.thisMac

    func load() throws -> Secrets? {
        guard let folder = try openFolder() else { return nil }
        defer { close(folder) }
        let file = openat(folder, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard file >= 0 else {
            if errno == ENOENT || errno == ELOOP { return nil }  // missing, or a link, which Yawn never makes
            throw PhoneLinkError.cannotSave(errno)
        }
        let data = try FileHandle(fileDescriptor: file, closeOnDealloc: true).readToEnd() ?? Data()
        guard let saved = try? JSONDecoder().decode(Saved.self, from: data), saved.mac == (try mark(saved.key)) else { return nil }
        return Secrets(key: saved.key, pass: saved.pass, hasFile: saved.file ?? true)
    }

    func save(_ secrets: Secrets) throws {
        let data = try JSONEncoder().encode(Saved(key: secrets.key, pass: secrets.pass, mac: mark(secrets.key), file: secrets.hasFile ? nil : false))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard let folder = try openFolder() else { throw PhoneLinkError.cannotSave(ENOENT) }
        defer { close(folder) }
        try worked(fchmod(folder, 0o700))
        try PrivateFile.write(data, to: name, in: folder)
    }

    func delete() throws {
        guard let folder = try openFolder() else { return }
        defer { close(folder) }
        for name in [PrivateFile.unfinished(name), name] where unlinkat(folder, name, 0) != 0 && errno != ENOENT { throw PhoneLinkError.cannotSave(errno) }
    }

    /// Nil if there is none. Refuses a link.
    private func openFolder() throws -> Int32? {
        let folder = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if folder < 0, errno == ENOENT { return nil }
        try worked(folder)
        return folder
    }

    /// Ties the file to this Mac, because Migration Assistant and backups can bring it to another one. Hashed, so the file
    /// doesn't give away which Mac it was.
    private func mark(_ key: String) throws -> String { Proof.make(key, "yawn-mac\n" + (try hardwareID())) }

    static let thisMac: @Sendable () throws -> String = {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        defer { IOObjectRelease(service) }
        let id = IORegistryEntryCreateCFProperty(service, kIOPlatformUUIDKey as CFString, nil, 0)?.takeRetainedValue() as? String
        guard let id else { throw PhoneLinkError.cannotSave(ENXIO) }
        return id
    }
}

/// Lets Yawn notice that its files came from another Mac. The mark is a hash, so it doesn't show which Mac it is.
public enum ThisMac {
    /// Nil if macOS doesn't give this Mac's hardware ID.
    public static func mark(for purpose: String) -> String? { (try? FileStore.thisMac()).map { Proof.make(purpose, "yawn-mac\n" + $0) } }
}

/// Files with secrets. Other users of this Mac can't read them, not even while they are being written.
enum PrivateFile {
    static func unfinished(_ name: String) -> String { name + ".new" }

    /// Writes a second file and then swaps it in, so that the file is never half written. `folder` is the
    /// descriptor of an open folder.
    static func write(_ data: Data, to name: String, in folder: Int32) throws {
        let unfinished = unfinished(name)
        unlinkat(folder, unfinished, 0)
        let file = openat(folder, unfinished, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        try worked(file)
        do {
            let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try worked(renameat(folder, unfinished, folder, name))
        } catch {
            unlinkat(folder, unfinished, 0)
            throw error
        }
    }
}

private func worked(_ result: Int32) throws { if result < 0 { throw PhoneLinkError.cannotSave(errno) } }
