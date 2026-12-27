import Foundation
import os
import Testing
import YawnCore
@testable import YawnLink

/// Stands in for macOS's `shortcuts` and for the app Shortcuts. Neither is ever started here.
private final class Mac: @unchecked Sendable {
    var list: String? = "Other (AAAA)\n", signs = true, opens = true
    var calls: [[String]] = [], opened: [URL] = []
    /// What the unsigned file held, and who could read it and its folder.
    var unsigned = "", rights: [Int] = []

    func run(_ arguments: [String], _ seconds: Double) async -> Data? {
        calls.append(arguments)
        guard arguments[0] == "sign" else { return list.map { Data($0.utf8) } }
        let input = arguments[4], output = arguments[6]
        unsigned = (try? String(contentsOfFile: input, encoding: .utf8)) ?? ""
        for path in [input, (input as NSString).deletingLastPathComponent] {
            rights.append((try? FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int) ?? 0)
        }
        guard signs else { return nil }
        try? Data("signed".utf8).write(to: URL(filePath: output))
        return Data()
    }
    func open(_ file: URL) async -> Bool {
        opened.append(file)
        return opens
    }
}

private let template = [OwnShortcut.Place.address + "/send?region=", OwnShortcut.Place.key, OwnShortcut.Place.pass].joined(separator: "\n")

@Suite final class OwnShortcutTests {
    private let folder: URL, temporary: URL, mac = Mac(), store = MemoryStore(), link: PhoneLink, own: OwnShortcut
    private var pairing: URL { folder.appending(path: PairingFile.name) }
    private var left: [String] { (try? FileManager.default.contentsOfDirectory(atPath: temporary.path)) ?? ["?"] }

    init() throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "yawn-own-\(UUID().uuidString)")
        temporary = folder.appending(path: "tmp")
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        let file = folder.appending(path: "template.xml")
        try Data(template.utf8).write(to: file)
        link = try PhoneLink(relay: URL(string: "https://relay.example")!, pairingFolder: folder, supportFolder: folder, store: store, next: MemoryStore())
        own = OwnShortcut(link, template: file, parent: temporary,
                          run: { [mac] in await mac.run($0, $1) }, open: { [mac] in await mac.open($0) })
    }
    deinit { try? FileManager.default.removeItem(at: folder) }

    /// Codex lets the commands of any project write in macOS's temporary folder. They could put another shortcut in its place.
    @Test func itIsNeverInTheTemporaryFolder() async throws {
        #expect(OwnShortcut.usualParent == URL.applicationSupportDirectory.appending(path: "Yawn"))
        let missing = folder.appending(path: "support/Yawn")
        let own = OwnShortcut(link, template: folder.appending(path: "template.xml"), parent: missing,
                              run: { [mac] in await mac.run($0, $1) }, open: { [mac] in await mac.open($0) })
        try await link.makeKeys()
        #expect(try await own.file().path.hasPrefix(missing.path + "/"))
        #expect(try FileManager.default.attributesOfItem(atPath: missing.path)[.posixPermissions] as? Int == 0o700)
    }

    @Test func itSignsOnThisMacAndOpensIt() async throws {
        try await link.makeKeys()
        let secrets = try #require(store.saved)
        #expect(try await !own.add())
        #expect(mac.unsigned == "https://relay.example/send?region=\n\(secrets.key)\n\(secrets.pass)")
        #expect(mac.rights == [0o600, 0o700])
        let sign = try #require(mac.calls.first { $0[0] == "sign" })
        #expect(Array(sign[1...2]) == ["--mode", "people-who-know-me"], "anyone would send the key to Apple")
        #expect(!mac.calls.joined().contains { $0.contains(secrets.key) || $0.contains(secrets.pass) })
        let file = try #require(mac.opened.first)
        #expect(file.lastPathComponent == "Wake Mac.shortcut")
        #expect(try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path) == ["Wake Mac.shortcut"], "the unsigned one is gone")
        own.clean()
        #expect(left == [])
    }

    @Test(arguments: ["sign", "open"]) func whateverFailsNoFileStays(what: String) async throws {
        try await link.makeKeys()
        if what == "sign" { mac.signs = false } else { mac.opens = false }
        let problem = await #expect(throws: OwnShortcut.Problem.self) { try await own.add() }
        #expect(problem?.errorDescription?.contains(what == "sign" ? "Apple Account" : "Shortcuts app") == true)
        #expect(left == [])
    }

    /// The one for AirDrop. Shortcuts on this Mac has nothing to do with it.
    @Test func itMakesAFileWithoutOpeningIt() async throws {
        try await link.makeKeys()
        let secrets = try #require(store.saved)
        let file = try await own.file()
        #expect(mac.opened.isEmpty && mac.calls.map { $0[0] } == ["sign"])
        #expect(file.lastPathComponent == "Wake Mac.shortcut", "that is its name on the iPhone")
        #expect(mac.unsigned.contains(secrets.key))
        let rights = { try FileManager.default.attributesOfItem(atPath: $0)[.posixPermissions] as? Int }
        #expect(try rights(file.path) == 0o600 && rights(file.deletingLastPathComponent().path) == 0o700)
        #expect(!mac.calls.joined().contains { $0.contains(secrets.key) || $0.contains(secrets.pass) })
        let newer = try await own.file()
        #expect(left == [newer.deletingLastPathComponent().lastPathComponent], "there is never more than one")
        own.delete(file)
        #expect(FileManager.default.fileExists(atPath: newer.path))
        own.delete(newer)
        #expect(left == [])
        own.delete(folder.appending(path: "template.xml"))
        #expect(FileManager.default.fileExists(atPath: folder.appending(path: "template.xml").path), "only its own")
    }

    @Test func withoutSigningThereIsNoFile() async throws {
        try await link.makeKeys()
        mac.signs = false
        await #expect(throws: OwnShortcut.Problem.self) { try await own.file() }
        mac.signs = true
        let left = Task { [own] in try await own.file() }        // the user leaves the page at once
        left.cancel()
        await #expect(throws: CancellationError.self) { try await left.value }
        #expect(self.left == [])
    }

    @Test func filesFromACrashGoAndNothingElse() async throws {
        let old = temporary.appending(path: OwnShortcut.prefix + "crashed")
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        try Data("signed".utf8).write(to: old.appending(path: "Wake Mac.shortcut"))
        try Data().write(to: temporary.appending(path: "someone else's"))
        own.clean()
        #expect(left == ["someone else's"])
    }

    @Test func itNoticesTheNewOne() async throws {
        try await link.makeKeys()
        #expect(await !own.wasAdded(), "nothing was opened yet")
        #expect(await !own.isThere())
        #expect(try await !own.add())
        #expect(await !own.wasAdded())
        mac.list = "Other (AAAA)\nNew one (CCCC)\n"
        #expect(await !own.wasAdded(), "only Wake Mac counts")
        mac.list = nil
        #expect(await !own.wasAdded())
        mac.list = "Other (AAAA)\nWake Mac (BBBB)\n"
        #expect(await own.wasAdded())

        // There is one already.
        #expect(try await own.add())
        #expect(await !own.wasAdded())
        #expect(await own.isThere())
        mac.list = "Wake Mac (BBBB)\nWake Mac 1 (DDDD)\n"
        #expect(await own.wasAdded())
        mac.list = nil
        #expect(try await own.add(), "nobody knows")
        #expect(await own.isThere())
        #expect(await !own.wasAdded())
    }

    @Test func onlyAPlainAddressGetsIn() throws {
        let key = String(repeating: "a", count: 64), pass = String(repeating: "b", count: 64)
        func fill(_ address: String, key: String, template text: String = template) throws -> String {
            try OwnShortcut.fill(text, with: (address, key, pass))
        }
        for good in ["https://a.example", "https://a.example:8443", "https://localhost", "https://a-much-longer-name.of-ones-own.server.example"] {
            #expect(try fill(good, key: key).hasPrefix(good + "/send?region=\n\(key)\n\(pass)"))
        }
        for bad in ["http://a.example", "https://", "https://a.example/", "https://a.example/x", "https://a.example?x", "https://me@a.example",
                    "https://a..example", "https://a.example</string>", "https://a.example&amp;", "https://a.example\n", " https://a.example",
                    "https://ä.example", "https://a.example:", "https://a.example:123456", "https://" + String(repeating: "a", count: 200)] {
            #expect(throws: OwnShortcut.Problem.self, "\(bad)") { try fill(bad, key: key) }
        }
        for bad in [String(repeating: "a", count: 63), String(repeating: "A", count: 64), String(repeating: "<", count: 64)] {
            #expect(throws: OwnShortcut.Problem.self) { try fill("https://a.example", key: bad) }
        }
        for place in [OwnShortcut.Place.key, OwnShortcut.Place.pass, OwnShortcut.Place.address] {
            #expect(throws: OwnShortcut.Problem.self) { try fill("https://a.example", key: key, template: template.replacing(place, with: "")) }
        }
    }

    /// The real template, and what make-shortcuts.py makes by itself with the same values.
    @Test func theTemplateFitsTheScript() throws {
        let script = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../iphone/make-shortcuts.py").standardizedFileURL
        let made = folder.appending(path: "made.xml"), wanted = folder.appending(path: "wanted.xml")
        let key = String(repeating: "0123456789abcdef", count: 4), pass = String(repeating: "fedcba9876543210", count: 4)
        func python(_ arguments: [String]) throws {
            let process = Process()
            process.executableURL = URL(filePath: "/usr/bin/env")
            process.arguments = ["python3", "-I", "-B"] + arguments
            try process.run()
            process.waitUntilExit()
            try #require(process.terminationStatus == 0)
        }
        try python([script.path, "--template", made.path])
        for address in ["https://a.example", "https://a-much-longer-name.of-ones-own.server.example:8443"] {
            try python(["-c", """
                import importlib.util, plistlib, sys
                spec = importlib.util.spec_from_file_location("make", sys.argv[1])
                make = importlib.util.module_from_spec(spec)
                spec.loader.exec_module(make)
                inside = {"url": sys.argv[3], "key": sys.argv[4], "pass": sys.argv[5]}
                open(sys.argv[2], "wb").write(plistlib.dumps(make.wake_mac("Wake Mac", inside)))
                """, script.path, wanted.path, address, key, pass])
            let filled = try OwnShortcut.fill(String(contentsOf: made, encoding: .utf8), with: (address, key, pass))
            let ours = try PropertyListSerialization.propertyList(from: Data(filled.utf8), format: nil) as? NSDictionary
            let theirs = try PropertyListSerialization.propertyList(from: Data(contentsOf: wanted), format: nil) as? NSDictionary
            #expect(ours != nil && ours == theirs)
        }
    }

    /// With programs that have nothing to do with shortcuts.
    @Test func aProgramThatFailsOrHangsAnswersNothing() async {
        #expect(await OwnShortcut.program("/bin/echo")(["hello"], 5) == Data("hello\n".utf8))
        #expect(await OwnShortcut.program("/usr/bin/false")([], 5) == nil)
        #expect(await OwnShortcut.program("/nothing/here")([], 5) == nil)
        #expect(await OwnShortcut.program("/bin/sleep")(["200"], 0.2) == nil, "left alone it would end well, only much later")
    }

    // MARK: Its keys

    @Test func itsKeysNeverTouchICloudDrive() async throws {
        #expect(try await !link.makeKeys())
        let first = try #require(store.saved)
        #expect(link.isPaired && !first.hasFile && !FileManager.default.fileExists(atPath: pairing.path))
        #expect(try await !link.makeKeys())
        #expect(store.saved == first, "asking again changes nothing")
        #expect(try await !link.makeKeys(replacing: true))
        #expect(store.saved?.key != first.key && store.saved?.hasFile == false)
        #expect(await link.owner() == .thisMac)

        // Someone else's file is none of its business.
        try Data("another Mac's".utf8).write(to: pairing)
        #expect(try await link.unpair() == true)
        #expect(!link.isPaired && store.saved == nil)
        #expect(try String(contentsOf: pairing, encoding: .utf8) == "another Mac's")
    }

    @Test func theCodeUsesTheSameKey() async throws {
        try await link.makeKeys()
        let key = try #require(store.saved).key
        try await link.pair()
        #expect(store.saved?.key == key && store.saved?.hasFile == true)
        #expect(try PairingFile.key(in: folder) == key)

        // From now on both have to agree, also with a new key.
        #expect(try await link.makeKeys())
        #expect(store.saved?.key == key)
        #expect(try await link.makeKeys(replacing: true))
        #expect(store.saved?.key != key)
        #expect(try PairingFile.key(in: folder) == store.saved?.key)

        try await link.unpair()
        #expect(!FileManager.default.fileExists(atPath: pairing.path))
    }

    @Test func aFileThatIsGoneIsNotWrittenAgain() async throws {
        try await link.pair()
        try FileManager.default.removeItem(at: pairing)
        #expect(try await !link.makeKeys())
        #expect(store.saved?.hasFile == false && !FileManager.default.fileExists(atPath: pairing.path))
    }
}
