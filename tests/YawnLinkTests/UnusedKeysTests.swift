import Foundation
import os
import Testing
import YawnCore
@testable import YawnLink

/// Keys go again if the user leaves the iPhone's page. A press may arrive at that very moment.
@Suite final class UnusedKeysTests {
    private let relay: LocalRelay, folder: URL, store = MemoryStore(), link: PhoneLink
    private let events = OSAllocatedUnfairLock<[PhoneEvent]>(initialState: []), lines = OSAllocatedUnfairLock<[String]>(initialState: [])
    private var hearing: Task<Void, Never>?
    private var file: URL { folder.appending(path: PairingFile.name) }
    private var presses: Int { lines.withLock { $0.count { $0 == "press" } } }

    init() throws {
        relay = try LocalRelay()
        folder = FileManager.default.temporaryDirectory.appending(path: "yawn-pair-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        link = try PhoneLink(relay: relay.plain, pairingFolder: folder, supportFolder: folder, store: store, next: MemoryStore(),
                             log: { [lines] line in lines.withLock { $0.append(line) } })
        let stream = link.events()
        hearing = Task { [events] in for await event in stream { events.withLock { $0.append(event) } } }
    }
    deinit {
        hearing?.cancel()
        try? FileManager.default.removeItem(at: folder)
    }

    /// Returns with new keys, and connected.
    private func pair() async throws -> Secrets {
        events.withLock { $0 = [] }
        try await link.pair()
        await link.start { _ in PhoneReply(battery: 81, charging: true, agents: [], lastSleep: nil) }
        try await until("connected") { events.withLock { $0.last } == .connected(true) }
        return try #require(store.saved)
    }

    private func press(_ secrets: Secrets) { relay.push(relayed(message("wake", key: secrets.key, ts: Int(Date().timeIntervalSince1970)))) }

    @Test func onlyAPressKeepsThem() async throws {
        _ = try await pair()
        #expect(try await link.unpairIfUnused())
        #expect(!link.isPaired && store.saved == nil && !FileManager.default.fileExists(atPath: file.path))

        let secrets = try await pair()
        press(secrets)
        try await until("a press") { presses == 1 }
        #expect(try await !link.unpairIfUnused())
        #expect(link.isPaired && store.saved == secrets && FileManager.default.fileExists(atPath: file.path))
        press(secrets)
        try await until("another press") { presses == 2 }
        await link.stop()
    }

    /// The new key was never used, so it goes when the user leaves the page.
    @Test(arguments: [true, false]) func aPressWithTheOldKeySaysNothingAboutTheNewOne(withFile: Bool) async throws {
        if withFile { _ = try await pair() } else {
            try await link.makeKeys()
            await link.start { _ in PhoneReply(battery: 81, charging: true, agents: [], lastSleep: nil) }
            try await until("connected") { events.withLock { $0.last } == .connected(true) }
        }
        press(try #require(store.saved))
        try await until("a press") { presses == 1 }
        #expect(try await !link.unpairIfUnused())
        #expect(try await link.makeKeys(replacing: true) == withFile)
        #expect(try await link.unpairIfUnused())
        #expect(!link.isPaired && store.saved == nil)
        await link.stop()
    }

    /// In setup Yawn runs already, so the first press only arrives if it connects as soon as there are keys. The same with new ones.
    @Test func itConnectsAsSoonAsThereAreKeys() async throws {
        await link.start { _ in PhoneReply(battery: 81, charging: true, agents: [], lastSleep: nil) }
        try await link.makeKeys()
        try await until("connected") { events.withLock { $0.last } == .connected(true) }
        let old = try #require(store.saved)
        press(old)
        // The answer too: Yawn doesn't send it any more once there are new keys.
        try await until("an answer") { relay.answers == 1 }

        events.withLock { $0 = [] }
        try await link.makeKeys(replacing: true)
        try await until("connected again") { events.withLock { $0.last } == .connected(true) }
        press(old)
        press(try #require(store.saved))
        try await until("an answer to the new key") { relay.answers == 2 }
        #expect(presses == 2, "nothing for the old key")
        await link.stop()
    }

    /// Yawn quit in between, and hasn't connected again yet.
    @Test(arguments: [true, false]) func aPressBeforeYawnWasOpenedAgainKeepsThemToo(pressed: Bool) async throws {
        let secrets = try await pair()
        if pressed {
            press(secrets)
            try await until("a press") { presses == 1 }
        }
        await link.stop()
        let next = try PhoneLink(relay: relay.plain, pairingFolder: folder, supportFolder: folder, store: store, next: MemoryStore())
        #expect(try await next.unpairIfUnused() == !pressed)
        #expect(FileManager.default.fileExists(atPath: file.path) == pressed && store.saved == (pressed ? secrets : nil))
    }

    /// The iPhone must not hear that it worked when its keys are on their way out.
    @Test func aPressWhileTheyGoGetsNoAnswer() async throws {
        let secrets = try await pair(), gate = Gate()
        defer { gate.open() }
        store.slowDelete.withLock { $0 = gate }
        let going = Task { [link] in try await link.unpairIfUnused() }
        try await until("deleting") { gate.isReached }
        press(secrets)
        try await until("the press") { lines.withLock { $0.contains("ignored something") } }
        gate.open()
        #expect(try await going.value)
        #expect(presses == 0 && relay.answers == 0 && !link.isPaired)
        await link.stop()
    }

    @Test func pressesStillCountIfTheyCannotGo() async throws {
        let secrets = try await pair()
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        await #expect(throws: (any Error).self) { try await self.link.unpairIfUnused() }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        press(secrets)
        try await until("a press") { presses == 1 }
        #expect(try await !link.unpairIfUnused())
        await link.stop()
    }

    /// Whichever comes first: the press counts and the keys stay, or neither.
    @Test func neverLosesThemAfterAPress() async throws {
        for round in 0..<20 {
            let secrets = try await pair(), before = presses
            let going = Task { [link] in
                try await Task.sleep(for: .microseconds(10 * round))     // about as long as a press is on its way
                return try await link.unpairIfUnused()
            }
            press(secrets)
            let areGone = try await going.value
            if areGone { #expect(presses == before && !link.isPaired) } else {
                #expect(presses == before + 1 && link.isPaired && store.saved == secrets)
                try await link.unpair()
            }
        }
        await link.stop()
    }
}
