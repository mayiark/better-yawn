import Foundation
import Testing
@testable import YawnLink

/// Only ever in a temporary folder.
@Suite struct FileStoreTests {
    private let root: URL, folder: URL, secrets = try! Secrets.random()
    private var file: URL { folder.appending(path: FileStore.name) }

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "yawn-pair-\(UUID().uuidString)")
        folder = root.appending(path: "Yawn")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    private func store(_ mac: String = "MAC-ONE") -> FileStore { FileStore(folder: folder) { mac } }
    private func mode(_ url: URL) throws -> Int? { try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int }
    private func cleanUp() { try? FileManager.default.removeItem(at: root) }

    @Test func keepsThemPrivately() throws {
        defer { cleanUp() }
        #expect(try store().load() == nil)
        try store().save(.random())
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        try store().save(secrets)
        #expect(try store().load() == secrets)
        #expect(try mode(file) == 0o600 && mode(folder) == 0o700)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == [FileStore.name])
        try Data("half".utf8).write(to: folder.appending(path: PrivateFile.unfinished(FileStore.name)))     // stopped while saving
        try store().delete()
        try store().delete()
        #expect(try store().load() == nil && FileManager.default.contentsOfDirectory(atPath: folder.path) == [])
    }

    /// Otherwise Yawn would look for a file in iCloud Drive after a restart, and say that Wake Mac is gone.
    @Test func remembersThatThereIsNoPairingFile() throws {
        defer { cleanUp() }
        var inside = secrets
        inside.hasFile = false
        try store().save(inside)
        #expect(try store().load() == inside)
        try store().save(secrets)
        #expect(try store().load() == secrets)
    }

    @Test func theNextOnesAreKeptBesideThem() throws {
        defer { cleanUp() }
        let next = FileStore(folder: folder, name: FileStore.nextName) { "MAC-ONE" }, new = try Secrets.random()
        try store().save(secrets)
        try next.save(new)
        #expect(try store().load() == secrets && next.load() == new)
        #expect(try mode(folder.appending(path: FileStore.nextName)) == 0o600)
        try next.delete()
        #expect(try store().load() == secrets && next.load() == nil)
    }

    @Test func neverWritesThroughALink() throws {
        defer { cleanUp() }
        let other = root.appending(path: "other"), elsewhere = root.appending(path: "elsewhere")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: elsewhere)
        #expect(throws: PhoneLinkError.self) { try store().save(secrets) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: elsewhere.path) == [])

        try FileManager.default.removeItem(at: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("theirs".utf8).write(to: other)
        for name in [FileStore.name, FileStore.name + ".new"] {
            try FileManager.default.createSymbolicLink(at: folder.appending(path: name), withDestinationURL: other)
        }
        #expect(try store().load() == nil)
        try store().save(secrets)
        #expect(try store().load() == secrets && String(contentsOf: other, encoding: .utf8) == "theirs")

        // Not even to a file that would do.
        try FileManager.default.moveItem(at: file, to: elsewhere.appending(path: "moved"))
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: elsewhere.appending(path: "moved"))
        #expect(try store().load() == nil)
    }

    @Test func aFailedSaveKeepsTheOldOnes() throws {
        defer { cleanUp() }
        try store().save(secrets)
        // Something that can't be replaced stands in the way.
        try FileManager.default.createDirectory(at: folder.appending(path: FileStore.name + ".new/x"), withIntermediateDirectories: true)
        #expect(throws: PhoneLinkError.self) { try store().save(.random()) }
        #expect(try store().load() == secrets)
    }

    private var iPhoneFile: URL { root.appending(path: PairingFile.name) }
    private func pairing(url: String = "https://relay.invalid") -> PairingFile {
        PairingFile(url: url, key: secrets.key, pass: secrets.pass, region: "", lane: "main")
    }

    /// The disk seems full halfway, and nothing in the folder can be deleted. So the unfinished copy stays as it was while
    /// it was being written, and must not have been readable for other users of this Mac even then.
    ///
    /// In a process of its own, because the limit is for all of its files.
    @Test func theIPhonesFileIsPrivateWhileItIsWritten() async {
        await #expect(processExitsWith: .exitCode(7)) {
            try FileStoreTests().leavesAnUnfinishedCopy()
            exit(7)
        }
    }

    private func leavesAnUnfinishedCopy() throws {
        defer { cleanUp() }
        let half = 1 << 16
        try pairing().write(to: root)
        var limit = rlimit()
        getrlimit(RLIMIT_FSIZE, &limit)
        let usual = limit, action = signal(SIGXFSZ, SIG_IGN)
        limit.rlim_cur = rlim_t(half)
        #expect(chflags(root.path, UInt32(UF_APPEND)) == 0 && setrlimit(RLIMIT_FSIZE, &limit) == 0)
        #expect(throws: (any Error).self) { try pairing(url: String(repeating: "x", count: 2 * half)).write(to: root) }
        limit = usual
        setrlimit(RLIMIT_FSIZE, &limit)
        signal(SIGXFSZ, action)
        chflags(root.path, 0)

        #expect(try PairingFile.key(in: root) == secrets.key)
        let copy = root.appending(path: PrivateFile.unfinished(PairingFile.name))
        #expect(try mode(copy) == 0o600 && FileManager.default.attributesOfItem(atPath: copy.path)[.size] as? Int == half)
        // The next try cleans it up.
        try pairing().write(to: root)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == [PairingFile.name])
    }

    /// Swapped in as a new file, never changed in place, or iCloud could send half of one.
    @Test func theIPhonesFileIsReplacedAsAWhole() throws {
        defer { cleanUp() }
        func number() throws -> Int? { try FileManager.default.attributesOfItem(atPath: iPhoneFile.path)[.systemFileNumber] as? Int }
        try Data("from before".utf8).write(to: iPhoneFile)      // readable for everyone
        let before = try number()
        try pairing().write(to: root)
        #expect(try number() != before && mode(iPhoneFile) == 0o600)
        #expect(try JSONDecoder().decode(PairingFile.self, from: Data(contentsOf: iPhoneFile)) == pairing())
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == [PairingFile.name])
    }

    @Test func aFolderThatCantBeUsedSaysWhy() throws {
        defer { cleanUp() }
        #expect(throws: PhoneLinkError.noShortcutsFolder) { try pairing().write(to: folder) }
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: root.path)
        #expect(throws: PhoneLinkError.folderNotAllowed) { try pairing().write(to: root) }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
    }

    /// Migration Assistant copies the whole folder.
    @Test func anotherMacStartsWithoutThem() throws {
        defer { cleanUp() }
        try store().save(secrets)
        #expect(try store("MAC-TWO").load() == nil)
        #expect(!(try String(contentsOf: file, encoding: .utf8)).contains("MAC-ONE"))
        #expect(UUID(uuidString: try FileStore.thisMac()) != nil)
    }

    /// What the app uses.
    @Test func pairingUsesTheFile() async throws {
        defer { cleanUp() }
        let link = try PhoneLink(relay: URL(string: "https://relay.invalid")!, pairingFolder: root, supportFolder: folder)
        #expect(!link.isPaired)
        try await link.pair()
        let saved = try #require(try FileStore(folder: folder).load())
        #expect(try PairingFile.key(in: root) == saved.key)
        let pairing = try String(contentsOf: root.appending(path: PairingFile.name), encoding: .utf8), id = try FileStore.thisMac()
        #expect(try !pairing.contains(id) && !String(contentsOf: file, encoding: .utf8).contains(id))
        try await link.unpair()
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func theMarkOfThisMacDoesNotGiveItAway() throws {
        let id = try FileStore.thisMac(), mark = try #require(ThisMac.mark(for: "a"))
        #expect(mark == ThisMac.mark(for: "a") && mark != ThisMac.mark(for: "b") && !mark.lowercased().contains(id.lowercased()))
    }
}
