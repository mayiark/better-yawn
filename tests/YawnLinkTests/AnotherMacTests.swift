import Foundation
import os
import Testing
@testable import YawnLink

private final class MemoryStore: SecretStore {
    private let secrets = OSAllocatedUnfairLock<Secrets?>(initialState: nil)
    func load() -> Secrets? { secrets.withLock { $0 } }
    func save(_ new: Secrets) { secrets.withLock { $0 = new } }
    func delete() { secrets.withLock { $0 = nil } }
}

/// Another Mac may take over the iPhone after this one was paired. Only ever in a temporary folder.
@Suite struct AnotherMacTests {
    private let folder: URL, store = MemoryStore(), next = MemoryStore(), link: PhoneLink
    private var file: URL { folder.appending(path: PairingFile.name) }

    init() throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "yawn-pair-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        link = try mac(folder, store, next)
    }

    private func cleanUp() { try? FileManager.default.removeItem(at: folder) }

    @Test func noticesTheOtherMacAndItsEnd() async throws {
        defer { cleanUp() }
        try await link.pair()
        #expect(await link.owner() == .thisMac)
        try await link.pair(replacing: true)
        #expect(await link.owner() == .thisMac, "a new key of its own")
        let ours = store.load()
        try await mac(folder, MemoryStore(), MemoryStore()).pair(takingOver: true)
        let theirs = try Data(contentsOf: file)
        #expect(await link.owner() == .anotherMac)
        #expect(try Data(contentsOf: file) == theirs && store.load() == ours && link.isPaired, "it only looks")
        try await link.pair(takingOver: true)
        #expect(await link.owner() == .thisMac)
    }

    @Test func aMacWithoutAnIPhoneLeavesICloudDriveAlone() async throws {
        defer { cleanUp() }
        try await mac(folder, MemoryStore(), MemoryStore()).pair()
        let looks = OSAllocatedUnfairLock(initialState: 0)
        #expect(await link.owner { _ in looks.withLock { $0 += 1 }; return .here } == .unknown)
        #expect(looks.withLock { $0 } == 0)
    }

    enum Change: CaseIterable { case noFile, noFolder, damaged, half, notAllowed, folderNotAllowed, notDownloaded, ownNewKeyWaits }

    @Test(arguments: Change.allCases) func saysNothingItDoesNotKnow(_ change: Change) async throws {
        defer { cleanUp() }
        let files = FileManager.default
        try await link.pair()
        try await mac(folder, MemoryStore(), MemoryStore()).pair(takingOver: true)
        var presence: @Sendable (URL) -> PairingFile.Presence = PairingFile.presence
        #expect(await link.owner(presence: presence) == .anotherMac)
        switch change {
        case .noFile: try files.removeItem(at: file)
        case .noFolder: try files.removeItem(at: folder)
        case .damaged: try Data("{}".utf8).write(to: file)
        case .half: try Data(contentsOf: file).dropLast(20).write(to: file)
        case .notAllowed: try files.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        case .folderNotAllowed: try files.setAttributes([.posixPermissions: 0], ofItemAtPath: folder.path)
        case .notDownloaded: presence = { _ in .notDownloaded }
        case .ownNewKeyWaits: next.save(try .random())
        }
        let now = await link.owner(presence: presence)
        if change == .folderNotAllowed { try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
        switch change {
        case .noFile, .noFolder, .damaged, .half: #expect(now == .missing)
        case .notAllowed, .folderNotAllowed, .notDownloaded, .ownNewKeyWaits: #expect(now == .unknown)
        }
        #expect(link.isPaired)
    }

    /// The other Mac took over and then removed Yawn.
    @Test func theOtherMacRemovedYawn() async throws {
        defer { cleanUp() }
        let other = try mac(folder, MemoryStore(), MemoryStore())
        try await link.pair()
        try await other.pair(takingOver: true)
        try await other.unpair()
        #expect(await link.owner() == .missing)
        try await link.pair()       // needs nobody's leave
        #expect(await link.owner() == .thisMac)
    }
}

/// A Mac that uses this folder in iCloud Drive. It never connects, because nobody starts it.
private func mac(_ folder: URL, _ store: MemoryStore, _ next: MemoryStore) throws -> PhoneLink {
    try PhoneLink(relay: URL(string: "http://127.0.0.1:9")!, pairingFolder: folder, supportFolder: folder, store: store, next: next, log: { _ in })
}
