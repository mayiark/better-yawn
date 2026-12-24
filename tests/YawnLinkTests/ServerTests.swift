import Foundation
import os
import Testing
import YawnCore
@testable import YawnLink

@Suite(.serialized, .timeLimit(.minutes(2))) struct ServerTests {
    @Test(arguments: ["https://yawn-relay.example.workers.dev", "https://yawn-relay.example.workers.dev/", " yawn-relay.example.workers.dev\n",
                      "HTTPS://Yawn-Relay.Example.Workers.dev"])
    func takesAnAddressAsPeopleCopyIt(typed: String) {
        #expect(Server.address(typed)?.absoluteString == "https://yawn-relay.example.workers.dev")
    }

    @Test(arguments: ["", "http://yawn.example.com", "wss://yawn.example.com", "https://yawn.example.com/send", "https://yawn.example.com/?a=b",
                      "https://yawn.example.com#a", "https://me@yawn.example.com", "https://yawn.example.com:8443", "https://localhost", "https://192.0.2.1",
                      "https://[2001:db8::1]", "yawn", "https://", "https://yawn..com", "https://yawn.example.com https://yawn.example.com",
                      "https://yawn.example.com\"<string>", "https://y\u{430}wn.example.com", "https://" + String(repeating: "a.", count: 100) + "com"])
    func refusesEverythingElse(typed: String) { #expect(Server.address(typed) == nil) }

    /// Many people have Node from nvm or fnm, not from Homebrew.
    @Test func theTestsTakeNodeFromPATH() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "yawn-link-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let node = folder.appending(path: "node").path
        try FileManager.default.createSymbolicLink(atPath: node, withDestinationPath: "/usr/bin/true")
        #expect(LocalRelay.node(path: "/nowhere:\(folder.path):/usr/bin") == node)
    }

    @Test func everyAddressItTakesFitsIntoTheShortcut() throws {
        let place = OwnShortcut.Place.self, secret = String(repeating: "a", count: 64)
        let template = [place.address, place.key, place.pass].joined(separator: "\n")
        let address = try #require(Server.address("yawn-relay.example.workers.dev/")).absoluteString
        #expect(try OwnShortcut.fill(template, with: (address, secret, secret)).hasPrefix(address + "\n"))
    }

    @Test func onlyAYawnServerCounts() async throws {
        let relay = try LocalRelay()
        try await Server.check(relay.plain)
        await #expect(throws: ServerProblem.noAnswer, "nobody there") { try await Server.check(URL(string: "http://127.0.0.1:9")!) }
        let somewhere = URL(string: "https://server.invalid")!
        // This Mac's clock is wrong, or the server has had too many questions.
        for error in ["stale", "rate_limited"] { try await Server.check(somewhere) { _ in Data(#"{"ok":false,"error":"\#(error)"}"#.utf8) } }
        for page in ["<html>Not found</html>", "{}", #"{"ok":true,"error":"mac_not_connected"}"#, #"{"ok":false,"error":"not_found"}"#, ""] {
            await #expect(throws: ServerProblem.noAnswer, "\(page)") { try await Server.check(somewhere) { _ in Data(page.utf8) } }
        }
        await #expect(throws: ServerProblem.offline) { try await Server.check(somewhere) { _ in throw URLError(.notConnectedToInternet) } }
    }

    @Test func neitherFollowsAServerElsewhereNorListensForever() async throws {
        let right = #"{"ok":false,"error":"mac_not_connected"}"#
        let real = try Canned("HTTP/1.1 503 Service Unavailable\r\nContent-Length: \(right.utf8.count)\r\n\r\n\(right)")
        try await Server.check(real.url)
        let elsewhere = try Canned("HTTP/1.1 307 Temporary Redirect\r\nLocation: \(real.url.absoluteString)/send\r\nContent-Length: 0\r\n\r\n")
        await #expect(throws: ServerProblem.noAnswer) { try await Server.check(elsewhere.url) }
        let endless = try Canned("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n", endless: true), began = ContinuousClock.now
        await #expect(throws: ServerProblem.noAnswer) { try await Server.check(endless.url) }
        #expect(ContinuousClock.now - began < .seconds(8), "it stops reading long before the time is up")
    }

    /// Two servers, and a Mac that moves from one to the other and back.
    @Test func movesTheConnectionAndForgetsTheKeys() async throws {
        let first = try LocalRelay(), second = try LocalRelay()
        let folder = FileManager.default.temporaryDirectory.appending(path: "yawn-server-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func link() throws -> PhoneLink { try PhoneLink(relay: first.plain, pairingFolder: folder, supportFolder: folder) }
        let mac = try link()
        try await mac.makeKeys()
        let old = try await mac.inside()
        #expect(old.address == first.plain.absoluteString && mac.ownServer == nil)

        try await mac.use(second.plain)
        #expect(!mac.isPaired && mac.ownServer == second.plain)
        try await mac.makeKeys()
        let new = try await mac.inside()
        #expect(new.address == second.plain.absoluteString && new.key != old.key && new.pass != old.pass)
        await mac.start { _ in PhoneReply(battery: 50, charging: false, agents: [], lastSleep: nil) }
        var live = mac.liveConnections().makeAsyncIterator()
        while let now = await live.next(), now?.server.port != second.plain.port.map(UInt16.init) {}      // it got through
        await mac.stop()

        try await mac.use(nil)
        #expect(!mac.isPaired && mac.ownServer == nil)
        #expect(try link().ownServer == nil)
    }

    @Test func staysAfterARestartUnlessTheFileIsDamaged() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "yawn-server-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        func link() throws -> PhoneLink { try PhoneLink(relay: URL(string: "https://relay.invalid")!, pairingFolder: folder, supportFolder: folder) }
        let own = try #require(Server.address("yawn.example.invalid"))
        try await link().use(own)
        #expect(try link().ownServer == own)
        try Data("http://elsewhere.invalid".utf8).write(to: folder.appending(path: "server.txt"))
        #expect(try link().ownServer == nil)
    }

    /// Restarting the Mac wouldn't help then.
    @Test func saysThatTheDiskIsFull() async throws {
        struct Full: SecretStore {
            let error: any Error
            func load() throws -> Secrets? { nil }
            func save(_ secrets: Secrets) throws { throw error }
            func delete() throws { throw error }
        }
        let folder = FileManager.default.temporaryDirectory.appending(path: "yawn-server-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        for error in [PhoneLinkError.cannotSave(ENOSPC), PhoneLinkError.cannotSave(EDQUOT), CocoaError(.fileWriteOutOfSpace), POSIXError(.ENOSPC)] as [any Error] {
            let mac = try PhoneLink(relay: URL(string: "https://relay.invalid")!, pairingFolder: folder, supportFolder: folder, store: Full(error: error), next: Full(error: error))
            await #expect(throws: DiskIsFull()) { try await mac.makeKeys() }
            await #expect(throws: DiskIsFull()) { try await mac.use(Server.address("yawn.example.invalid")) }
        }
        let mac = try PhoneLink(relay: URL(string: "https://relay.invalid")!, pairingFolder: folder, supportFolder: folder,
                                store: Full(error: PhoneLinkError.cannotSave(EIO)), next: Full(error: PhoneLinkError.cannotSave(EIO)))
        await #expect(throws: PhoneLinkError.cannotSave(EIO)) { try await mac.makeKeys() }
    }

    /// The disk is full, or something is in the way.
    @Test func keepsServerAndKeysIfItCannotBeSaved() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "yawn-server-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        let mac = try PhoneLink(relay: URL(string: "https://relay.invalid")!, pairingFolder: folder, supportFolder: folder)
        try await mac.makeKeys()
        let key = try await mac.inside().key
        try FileManager.default.createDirectory(at: folder.appending(path: "server.txt.new/full"), withIntermediateDirectories: true)
        await #expect(throws: (any Error).self) { try await mac.use(Server.address("yawn.example.invalid")) }
        #expect(try await mac.inside().key == key && mac.ownServer == nil && mac.isPaired)
    }

    /// Otherwise it would come back to the new server with keys only the old one gets.
    @Test func hasTheOldServerIfItIsStoppedInTheMiddle() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "yawn-server-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        let relay = URL(string: "https://relay.invalid")!, seen = OSAllocatedUnfairLock<[URL?]>(initialState: [])
        let store = Watched(store: FileStore(folder: folder)) {
            seen.withLock { $0.append(try? PhoneLink(relay: relay, pairingFolder: folder, supportFolder: folder).ownServer) }
        }
        let mac = try PhoneLink(relay: relay, pairingFolder: folder, supportFolder: folder, store: store, next: FileStore(folder: folder, name: FileStore.nextName))
        try await mac.makeKeys()
        let own = try #require(Server.address("yawn.example.invalid"))
        try await mac.use(own)
        #expect(seen.withLock { $0 } == [nil] && mac.ownServer == own)
        try await mac.makeKeys()
        try await mac.use(nil)
        #expect(seen.withLock { $0 } == [nil, own] && mac.ownServer == nil)
    }
}

/// Calls `look` just before the keys go.
private struct Watched: SecretStore {
    let store: FileStore, look: @Sendable () -> Void
    func load() throws -> Secrets? { try store.load() }
    func save(_ secrets: Secrets) throws { try store.save(secrets) }
    func delete() throws { look(); try store.delete() }
}

/// Gives everybody the same answer, whatever they ask.
private final class Canned: @unchecked Sendable {
    let url: URL
    private let listener: Int32

    init(_ answer: String, endless: Bool = false) throws {
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        self.listener = listener
        var place = sockaddr_in(), size = socklen_t(MemoryLayout<sockaddr_in>.size)
        place.sin_family = sa_family_t(AF_INET)
        place.sin_addr.s_addr = inet_addr("127.0.0.1")
        let works = withUnsafeMutablePointer(to: &place) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, size) == 0 && listen(listener, 5) == 0 && getsockname(listener, $0, &size) == 0 }
        }
        guard works else { throw CocoaError(.featureUnsupported) }
        url = URL(string: "http://127.0.0.1:\(UInt16(bigEndian: place.sin_port))")!
        Thread.detachNewThread {
            while case let client = accept(listener, nil, nil), client >= 0 {
                var on: Int32 = 1, question = [UInt8](repeating: 0, count: 4096)
                setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, 4)
                _ = read(client, &question, question.count)
                let answer = Array(answer.utf8), more = [UInt8](repeating: 32, count: 4096)
                var sent = write(client, answer, answer.count)
                while endless, sent > 0 { sent = write(client, more, more.count); usleep(1000) }
                shutdown(client, SHUT_WR)
                while read(client, &question, question.count) > 0 {}        // or the answer could get lost
                close(client)
            }
        }
    }
    deinit { close(listener) }
}
