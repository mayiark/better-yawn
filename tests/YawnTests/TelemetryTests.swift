import Foundation
import Testing
import YawnCore
@testable import Yawn

// What Yawn says about its use, and when. The server is a pretend one on this Mac.

@MainActor private final class Around: AgentMonitoring, MacSensing {
    var working: [AgentSession] = [], mac = MacState()
    nonisolated func sessions() -> AsyncStream<[AgentSession]> { again { await self.working } }
    nonisolated func states() -> AsyncStream<MacState> { again { await self.mac } }
    nonisolated func lidIsClosed() async -> Bool { false }
    private nonisolated func again<Value: Sendable>(_ value: @escaping @Sendable () async -> Value) -> AsyncStream<Value> {
        AsyncStream { continuation in
            let task = Task { while !Task.isCancelled { continuation.yield(await value()); try? await Task.sleep(for: .milliseconds(3)) } }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

private struct Helper: RemovableBlocking {
    func status() -> BlockerStatus { .ready }
    func prepare() {}
    func uninstall() {}
    func setBlocked(_ blocked: Bool) {}
    func sleepNow() {}
    var asksBeforeUninstall: Bool { false }
}

private struct Hooks: HookInstalling {
    func status(of agent: AgentKind) -> HookStatus { .installed }
    func install(for agent: AgentKind) {}
    func uninstall(for agent: AgentKind) {}
    func refresh() {}
}

private struct Login: LoginItem {
    var state: LoginItemState { .on }
    func turnOn() {}
    func turnOff() {}
    func openSystemSettings() {}
}

@MainActor private final class World {
    let around = Around()
    /// From noon in UTC, so there are twelve hours left of the first day.
    let clock = PatientClock(step: 600, from: Date(timeIntervalSince1970: 20_000 * 86_400 + 43_200))
    let folder: URL
    /// When each message went out, in days since 1970.
    var sent: [Double] = []
    /// Which of them said that they were this Mac's first.
    private(set) var firsts: [Bool] = []
    /// What sending says: whether the message may have left.
    var leaves = true
    var slow: Task<Void, Never>?
    /// Whether the day was on the disk before each message went out, in case Yawn ends in the middle of it.
    private(set) var noted: [Bool] = []
    private(set) var app: Controller!

    init(folder: URL = FileManager.default.temporaryDirectory.appending(path: "yawn-telemetry-\(UUID())"), shares: Bool = true, sender: UsageSender? = nil) {
        self.folder = folder
        let share: (@Sendable (Bool) async -> Bool)? = if shares { { [weak self] in await self?.share(isFirst: $0) ?? true } } else { nil }
        app = Controller(Pieces(
            agents: around, hooks: Hooks(), installedAgents: { [.claude: .app] }, sensors: around, blocker: Helper(), login: Login(),
            sendCount: sender?.send ?? share, clock: clock, folder: folder,
            sleepIsOff: { false }, open: { _ in }, forgetPreferences: {}, trashYawn: {}, quit: {}))
    }

    private func share(isFirst: Bool) async -> Bool {
        firsts.append(isFirst)
        let file = (try? String(contentsOf: folder.appending(path: "state.json"), encoding: .utf8)) ?? ""
        noted.append(file.contains("\"lastCounted\":\(Int(clock.now.timeIntervalSince1970 / 86_400))"))
        sent.append(clock.now.timeIntervalSince1970 / 86_400)
        await slow?.value
        return leaves
    }

    func hours(_ hours: Double) async { try? await clock.sleep(hours * 3600) }
    func sends(_ count: Int = 1) async -> Bool {
        for _ in 0..<2000 { if sent.count >= count { return true }; try? await Task.sleep(for: .milliseconds(2)) }
        return false
    }
    func end() async { await app.stop(); try? FileManager.default.removeItem(at: folder) }
}

@MainActor @Suite(.serialized) struct TelemetryTests {
    @Test func onceADayAndFirstAfterAnHour() async {
        let w = World()
        w.app.beginSetup()
        await w.app.start()
        #expect(await w.sends(4))
        #expect(w.sent[0] - 20_000.5 >= 1 / 24.0)
        #expect(Set(w.sent.map { Int($0) }).count == w.sent.count, "never twice in a day: \(w.sent)")
        #expect(w.noted.allSatisfy { $0 })
        #expect(w.firsts.prefix(4) == [true, false, false, false])
        await w.end()
    }

    @Test func nothingBeforeSetUpYawnIsPressed() async {
        let w = World()
        await w.app.start()
        w.app.finishSetup()
        await w.hours(30)
        #expect(w.app.hasBegunSetup, "everything already works")
        #expect(w.sent.isEmpty)
        w.app.beginSetup()
        #expect(await w.sends())
        await w.end()
    }

    @Test func theSwitchTurnsItOff() async {
        let w = World()
        w.app.beginSetup()
        w.app.countsThisMac = false
        #expect(w.app.countsThisMac == false && !w.app.settings.countsThisMac)
        await w.app.start()
        await w.hours(30)
        #expect(w.sent.isEmpty)
        w.app.countsThisMac = true
        #expect(await w.sends())
        await w.end()
    }

    /// The whole way to a server, so nothing else in Yawn can go there either.
    @Test func withTheSwitchOffTheServerHearsNothing() async throws {
        let server = try PretendServer { _ in "HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n" }
        let sender = try #require(UsageSender(to: server.url, version: "0.1.0"))
        func hears(_ count: Int) async -> Bool {
            for _ in 0..<1000 { if server.requests.count >= count { return true }; try? await Task.sleep(for: .milliseconds(2)) }
            return false
        }
        var w = World(sender: sender)
        w.app.beginSetup()
        w.app.countsThisMac = false
        await w.app.start()
        await w.hours(30)
        #expect(server.requests.isEmpty, "off from the start")
        w.app.countsThisMac = true
        #expect(await hears(1))
        w.app.countsThisMac = false
        let before = server.requests.count
        await w.hours(50)
        #expect(server.requests.count == before, "off right after a message")
        await w.app.stop()
        w = World(folder: w.folder, sender: sender)
        await w.app.start()
        await w.hours(50)
        #expect(w.app.countsThisMac == false && server.requests.count == before, "still off after opening it again")
        w.app.countsThisMac = true
        #expect(await hears(before + 1))
        await w.end()
    }

    @Test func withoutAServerThereIsNoSwitch() {
        let w = World(shares: false)
        w.app.countsThisMac = true
        #expect(w.app.countsThisMac == nil)
    }

    /// Without a network it tries again within the same day.
    @Test func aMessageThatNeverLeftIsTriedAgain() async {
        let w = World()
        w.leaves = false
        w.app.beginSetup()
        await w.app.start()
        #expect(await w.sends(3))
        #expect(Int(w.sent[0]) == Int(w.sent[1]), "\(w.sent)")
        w.leaves = true
        let tries = w.sent.count
        #expect(await w.sends(tries + 2))
        #expect(w.firsts[..<tries].allSatisfy { $0 } && w.firsts[tries...].filter { $0 }.count <= 1 && w.firsts.last == false, "\(w.firsts)")
        await w.end()
    }

    @Test func aRestartDoesNotCountTwice() async {
        let first = World()
        first.app.beginSetup()
        await first.app.start()
        #expect(await first.sends())
        await first.app.stop()
        // Its clock starts at the same noon again.
        let second = World(folder: first.folder)
        await second.app.start()
        await second.hours(6)
        #expect(second.sent.allSatisfy { Int($0) != Int(first.sent[0]) }, "\(second.sent)")
        #expect(await second.sends())
        #expect(first.firsts == [true] && second.firsts.first == false)
        await second.end()
    }

    /// Rather one too few than one too many.
    @Test(arguments: [#"{"settings":{},"setupWasBegun":true"#, #"{"setupWasBegun":true,"lastCounted":"?"}"#, #"{"setupWasBegun":true,"lastSha"#, ""])
    func aDamagedFileIsNoNewMac(text: String) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "yawn-telemetry-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: folder.appending(path: "state.json"))
        let w = World(folder: folder)
        w.app.beginSetup()
        w.app.countsThisMac = true
        await w.app.start()
        #expect(await w.sends())
        #expect(w.firsts.first == false)
        await w.end()
    }

    /// Otherwise it would be new again every time it is opened.
    @Test func aMacThatCanNotRememberSendsNothing() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "yawn-telemetry-\(UUID())")
        try Data().write(to: folder)        // a file where the folder should be
        let w = World(folder: folder)
        w.app.beginSetup()
        await w.app.start()
        await w.hours(30)
        #expect(w.sent.isEmpty)
        await w.end()
    }

    /// Someone who read what Yawn sends and had the switch off until now.
    @Test func whoNeverSentIsStillNew() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "yawn-telemetry-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(#"{"settings":{"countsThisMac":false},"setupWasBegun":true}"#.utf8).write(to: folder.appending(path: "state.json"))
        let w = World(folder: folder)
        w.app.countsThisMac = true
        await w.app.start()
        #expect(await w.sends())
        #expect(w.firsts.first == true)
        await w.end()
    }

    /// Its first screen said nothing about sending, so the newer copy must not start with it.
    @Test func whoSetUpACopyWithoutACounterIsNeverCounted() async throws {
        let old = World(shares: false)
        old.app.beginSetup()
        await old.app.start()
        old.app.finishSetup()
        await old.app.stop()
        #expect(FileManager.default.fileExists(atPath: old.folder.appending(path: "state.json").path))
        let new = World(folder: old.folder)
        await new.app.start()
        await new.hours(50)
        #expect(new.app.hasBegunSetup && new.app.countsThisMac == true)
        #expect(new.sent.isEmpty)
        await new.end()
    }

    @Test func aClosedMacOnlySendsWhileYawnHoldsItAwake() async {
        let w = World()
        w.app.beginSetup()
        w.around.mac = MacState(lidClosedSince: w.clock.now)
        await w.app.start()
        await w.hours(30)
        #expect(w.sent.isEmpty)
        w.around.working = [AgentSession(id: "a", agent: .claude, state: .working, since: w.clock.now)]
        #expect(await w.sends())
        await w.end()
    }

    @Test func removingYawnEndsIt() async {
        let w = World()
        w.leaves = false
        w.slow = Task { try? await Task.sleep(for: .milliseconds(300)) }
        w.app.beginSetup()
        await w.app.start()
        #expect(await w.sends())
        await w.app.remove()        // while the message is on its way
        await w.slow?.value
        await w.hours(30)
        #expect(w.sent.count == 1)
        #expect(!FileManager.default.fileExists(atPath: w.folder.path), "nothing comes back")
        await w.end()
    }

    // MARK: - What is sent

    @Test func onlyRealVersions() throws {
        for version in ["0.1.0", "10.10.10"] { #expect(UsageMessage(version: version) != nil) }
        for version in ["", "0.1", "0.1.0\"", "0.1.0-mine", "0.1.100", "٠.١.٠"] { #expect(UsageMessage(version: version) == nil) }
        #expect(UsageSender(to: nil, version: "0.1.0") == nil)
        #expect([nil, "https://count.getyawn.dev"].contains(Config.counter?.absoluteString))
    }

    /// The app and the server must agree to the letter.
    @Test func theServerTakesExactlyThis() throws {
        let worker = try String(contentsOf: URL(filePath: #filePath).appending(path: "../../../counter/src/worker.js").standardizedFileURL, encoding: .utf8)
        let rule = try #require(worker.firstMatch(of: /const MESSAGE = \/(.+)\/;/)?.1)
        let longest = try #require(worker.firstMatch(of: /const LONGEST = ([0-9]+);/).flatMap { Int($0.1) })
        for (version, isFirst) in [("0.1.0", false), ("0.1.0", true), ("10.10.10", true)] {
            var message = try #require(UsageMessage(version: version))
            message.isFirst = isFirst
            let body = message.body
            #expect(try String(decoding: body, as: UTF8.self).wholeMatch(of: Regex(String(rule))) != nil)
            #expect(body.count <= longest)
        }
    }

    @Test func nothingElseIsInTheMessage() async throws {
        let server = try PretendServer { _ in "HTTP/1.1 204 No Content\r\nSet-Cookie: id=1; Max-Age=99999\r\nConnection: close\r\n\r\n" }
        let sender = try #require(UsageSender(to: server.url, version: "0.1.0"))
        #expect(await sender.send(isFirst: true))
        #expect(await sender.send(isFirst: false))
        #expect(server.requests.count == 2)
        for (request, body) in zip(server.requests, [#"{"version":"0.1.0","first":true}"#, #"{"version":"0.1.0"}"#]) {
            let parts = request.components(separatedBy: "\r\n\r\n"), lines = parts[0].components(separatedBy: "\r\n")
            #expect(parts[1] == body)
            #expect(lines[0] == "POST / HTTP/1.1")
            #expect(Set(lines.dropFirst()) == ["Host: 127.0.0.1:\(server.port)", "Content-Type: application/json", "Content-Length: \(body.count)", "User-Agent: Yawn",
                                               "Accept: */*", "Accept-Language: *", "Accept-Encoding: gzip, deflate", "Connection: keep-alive"])
        }
    }

    @Test func onlyASurelyUnsentMessageMayGoAgain() async throws {
        let answers = ["HTTP/1.1 500 Oh\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", ""]     // an error, and a connection that just ends
        for answer in answers {
            let server = try PretendServer { _ in answer }
            #expect(await UsageSender(to: server.url, version: "0.1.0")!.send(isFirst: true), "it may have been counted")
            #expect(server.requests.count == 1, "macOS doesn't try again by itself")
            server.stop()
            #expect(await !UsageSender(to: server.url, version: "0.1.0")!.send(isFirst: true), "nobody was there")
        }
    }

    /// A hotel's sign-in page may answer in the counter's place, or the Mac's clock is years off. The message only leaves the Mac after the
    /// certificate was accepted.
    @Test func whoeverHasAWrongCertificateGetsNothing() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "yawn-telemetry-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let place = try PretendServer { _ in "" }, port = place.port     // one that is free
        place.stop()
        func openssl(_ words: String) throws -> Process {
            let program = Process()
            (program.executableURL, program.currentDirectoryURL) = (URL(filePath: "/usr/bin/openssl"), folder)
            program.arguments = words.components(separatedBy: " ")
            (program.standardInput, program.standardOutput, program.standardError) = (FileHandle.nullDevice, FileHandle.nullDevice, FileHandle.nullDevice)
            try program.run()
            return program
        }
        try openssl("req -x509 -newkey rsa:2048 -nodes -keyout key.pem -out certificate.pem -days 2 -subj /CN=localhost").waitUntilExit()
        let server = try openssl("s_server -accept \(port) -key key.pem -cert certificate.pem -www")
        defer { server.terminate() }
        let url = try #require(URL(string: "https://localhost:\(port)/"))
        var answer: URLError.Code?
        for _ in 0..<500 where answer != .serverCertificateUntrusted {      // until it listens
            do { _ = try await URLSession.shared.data(from: url) } catch { answer = (error as? URLError)?.code }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(answer == .serverCertificateUntrusted)
        #expect(await !UsageSender(to: url, version: "0.1.0")!.send(isFirst: true), "so it goes again in an hour")
    }

    /// Otherwise a new Mac would be missing in the total for good, because it says only once that it is new.
    @Test func aMessageTheCounterRefusedIsTriedAgain() async throws {
        let server = try PretendServer { _ in "HTTP/1.1 429 Too Many Requests\r\nContent-Length: 0\r\nConnection: close\r\n\r\n" }
        let w = World(sender: UsageSender(to: server.url, version: "0.1.0"))
        w.app.beginSetup()
        await w.app.start()
        for _ in 0..<1000 where server.requests.count < 3 { try? await Task.sleep(for: .milliseconds(2)) }
        #expect(server.requests.count >= 3 && server.requests.allSatisfy { $0.contains("first") }, "\(server.requests)")
        await w.end()
    }

    @Test func itIsNeverSentOnToAnotherServer() async throws {
        let other = try PretendServer { _ in "HTTP/1.1 204 No Content\r\n\r\n" }
        let server = try PretendServer { _ in "HTTP/1.1 307 Over There\r\nLocation: \(other.url)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n" }
        #expect(await UsageSender(to: server.url, version: "0.1.0")!.send(isFirst: true))
        #expect(server.requests.count == 1 && other.requests.isEmpty)
    }
}

/// Writes down every request it gets, gives one answer and hangs up.
private final class PretendServer: @unchecked Sendable {
    let port: UInt16
    var url: URL { URL(string: "http://127.0.0.1:\(port)/")! }
    var requests: [String] { lock.withLock { got } }
    private let lock = NSLock(), listener: Int32
    private var got: [String] = [], isOpen = true

    init(answer: @escaping @Sendable (String) -> String) throws {
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        self.listener = listener
        var address = sockaddr_in(), size = socklen_t(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listener, $0, size) == 0 && listen(listener, 8) == 0 && getsockname(listener, $0, &size) == 0
            }
        }
        port = address.sin_port.bigEndian
        guard bound else { throw POSIXError(.EADDRNOTAVAIL) }
        Thread.detachNewThread { [weak self] in
            while case let client = accept(listener, nil, nil), client >= 0 {
                var text = "", buffer = [UInt8](repeating: 0, count: 4096)
                while !text.contains("}") {
                    let count = read(client, &buffer, buffer.count)
                    guard count > 0 else { break }
                    text += String(decoding: buffer[..<count], as: UTF8.self)
                }
                self?.lock.withLock { self?.got.append(text) }
                let reply = Array(answer(text).utf8)
                _ = write(client, reply, reply.count)
                close(client)
            }
        }
    }
    /// Only once. The same number may belong to somebody else by then.
    func stop() {
        guard lock.withLock({ defer { isOpen = false }; return isOpen }) else { return }
        shutdown(listener, SHUT_RDWR); close(listener)
    }
    deinit { stop() }
}
