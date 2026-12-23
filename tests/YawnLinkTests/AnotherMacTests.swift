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
        #expect(await link.owner { _ in looks.withLock { $0 += 1 }; return true } == .unknown)
        #expect(looks.withLock { $0 } == 0)
    }

    enum Unknown: CaseIterable { case noFile, noFolder, damaged, half, notAllowed, notDownloaded, ownNewKeyWaits }

    @Test(arguments: Unknown.allCases) func saysNothingItDoesNotKnow(_ unknown: Unknown) async throws {
        defer { cleanUp() }
        try await link.pair()
        try await mac(folder, MemoryStore(), MemoryStore()).pair(takingOver: true)
        var isLoaded: @Sendable (URL) -> Bool = PairingFile.isLoaded
        #expect(await link.owner(isLoaded: isLoaded) == .anotherMac)
        switch unknown {
        case .noFile: try FileManager.default.removeItem(at: file)
        case .noFolder: try FileManager.default.removeItem(at: folder)
        case .damaged: try Data("{}".utf8).write(to: file)
        case .half: try Data(contentsOf: file).dropLast(20).write(to: file)
        case .notAllowed: try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        case .notDownloaded: isLoaded = { _ in false }
        case .ownNewKeyWaits: next.save(try .random())
        }
        #expect(await link.owner(isLoaded: isLoaded) == .unknown)
        #expect(link.isPaired)
    }
}

/// A Mac that uses this folder in iCloud Drive. It never connects, because nobody starts it.
private func mac(_ folder: URL, _ store: MemoryStore, _ next: MemoryStore) throws -> PhoneLink {
    try PhoneLink(relay: URL(string: "http://127.0.0.1:9")!, pairingFolder: folder, supportFolder: folder, store: store, next: next, log: { _ in })
}
