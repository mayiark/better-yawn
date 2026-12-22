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
        try store().delete()
        try store().delete()
        #expect(try store().load() == nil && FileManager.default.contentsOfDirectory(atPath: folder.path) == [])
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
}
