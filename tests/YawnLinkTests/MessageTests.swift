import Foundation
import Testing
import YawnCore
@testable import YawnLink

private let key = "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f"
private let now = 1_800_000_000

@Suite struct MessageTests {
    var check = MessageCheck(now: Double(now))

    mutating func passes(_ text: String, now: Int = now) -> Bool { check.accept(text, key: key, now: Double(now)) != nil }

    @Test mutating func testVector() {
        let nonce = "00112233445566778899aabbccddeeff", proof = "f94de39d212a14ab187a54c6024e4ce9b77298f277519ca025c53ba6564b220d"
        #expect(Proof.make(key, "yawn1\nwake\n1800000000\n\(nonce)\nmain") == proof)
        let good = passes(relayed(["type": "wake", "ts": now, "nonce": nonce, "lane": "main", "proof": proof]))
        #expect(good)
    }

    /// The same nonce as in docs/relay-protocol.md. Anything else counts as not by hand.
    @Test mutating func tellsAPressByHand() throws {
        let marked = "001122334455667719f78713f088aa88"
        for (nonce, byHand) in [(marked, true), ("00112233445566778899aabbccddeeff", false), (newNonce(), false), ("1" + marked.dropFirst(), false)] {
            let accepted = check.accept(relayed(message("wake", key: key, ts: now, nonce: nonce)), key: key, now: Double(now))
            let request = try #require(accepted)
            #expect(request.isByHand(key: key) == byHand, "\(nonce)")
            #expect(!request.isByHand(key: String(repeating: "0", count: 64)), "nobody can tell without the key")
        }
        // Taking the mark away needs a new proof, and a marked one works only once too.
        var changed = message("wake", key: key, ts: now, nonce: "0011223344556678" + marked.suffix(16))
        changed["nonce"] = newNonce()
        let unmarked = passes(relayed(changed)), again = passes(relayed(message("wake", key: key, ts: now, nonce: marked)))
        #expect(!unmarked && !again)
    }

    @Test mutating func onlyAWake() {
        // The others are correctly signed, but not something Yawn does.
        for (type, known) in [("wake", true), ("sleep", false), ("presence", false), ("status", false), ("run", false), ("WAKE", false), ("", false), ("wake\n", false)] {
            let passed = passes(relayed(message(type, key: key, ts: now)))
            #expect(passed == known, "\(type)")
        }
    }

    @Test mutating func forged() {
        let otherKey = passes(relayed(message("wake", key: String(repeating: "0", count: 64), ts: now)))
        #expect(!otherKey)
        for (field, value) in [("type", "sleep"), ("ts", now + 1), ("nonce", newNonce()), ("lane", "other"), ("proof", ""), ("proof", "é")] as [(String, Any)] {
            var changed = message("wake", key: key, ts: now)
            changed[field] = value
            let passed = passes(relayed(changed))
            #expect(!passed, "changed \(field)")
        }
    }

    @Test(arguments: [(-61, false), (-60, true), (60, true), (61, false)]) mutating func old(offset: Int, allowed: Bool) {
        let passed = passes(relayed(message("wake", key: key, ts: now + offset)))
        #expect(passed == allowed)
    }

    @Test mutating func wrongClockAfterAWake() {
        let good = message("wake", key: key, ts: now)
        let alone = passes(relayed(good), now: now - 7200)
        let bothWrong = passes(relayed(good, forwarded: now + 90), now: now - 7200)
        let relayRight = passes(relayed(good, forwarded: now + 1), now: now - 7200)
        #expect(!alone && !bothWrong && relayRight)
    }

    @Test mutating func repeated() throws {
        let once = relayed(message("wake", key: key, ts: now))
        let first = passes(once), second = passes(once)
        #expect(first && !second)
        check = MessageCheck(saved: try JSONEncoder().encode(check), now: Double(now))
        let afterRestart = passes(once)
        #expect(!afterRestart)
    }

    /// The relay says an old message was sent just now.
    @Test mutating func lyingRelay() {
        let old = message("wake", key: key, ts: now), edge = message("wake", key: key, ts: now + 1)
        let newer = passes(relayed(message("wake", key: key, ts: now + 60)), now: now + 60)
        let oldAgain = passes(relayed(old, forwarded: now), now: now + 9000)
        let withinAMinute = passes(relayed(edge, forwarded: now + 1), now: now + 9000)
        let edgeAgain = passes(relayed(edge, forwarded: now + 1), now: now + 9000)
        #expect(newer && !oldAgain && withinAMinute && !edgeAgain)
        // Once a nonce is forgotten, its message is too old to be used again.
        let muchNewer = passes(relayed(message("wake", key: key, ts: now + 61)), now: now + 61)
        let forgotten = passes(relayed(edge, forwarded: now + 1), now: now + 61)
        #expect(muchNewer && !forgotten)
    }

    /// Stuck in a sleeping connection for ten minutes, but the server really sent it when the button was pressed.
    @Test mutating func stuckWake() {
        let stuck = relayed(message("wake", key: key, ts: now), forwarded: now + 1), pressedAgain = relayed(message("wake", key: key, ts: now + 30), forwarded: now + 31)
        check = MessageCheck(saved: Data(#"{"newest":\#(now - 9000),"guessed":false,"seen":{}}"#.utf8), now: Double(now - 60))
        let first = passes(stuck, now: now + 600), second = passes(pressedAgain, now: now + 600), replayed = passes(stuck, now: now + 600)
        #expect(first && second && !replayed)
        // Without the server's word for when it was sent, or once something newer came, it stays out.
        let unexplained = passes(relayed(message("wake", key: key, ts: now + 40)), now: now + 600)
        let newer = passes(relayed(message("wake", key: key, ts: now + 600)), now: now + 600)
        let overtaken = passes(relayed(message("wake", key: key, ts: now + 50), forwarded: now + 50), now: now + 600)
        #expect(!unexplained && newer && !overtaken)
    }

    /// The saved memory is gone or damaged, and the relay lies about when an old wake was sent.
    @Test(arguments: [nil, "", "{}", #"{"newest":0,"guessed":false,"seen":{}}"#, #"{"newest":-9223372036854775808,"guessed":false,"seen":{}}"#,
                      #"{"newest":9223372036854775807,"guessed":false,"seen":{}}"#, #"{"newest":1800090000,"guessed":false,"seen":{}}"#])
    mutating func lostMemory(saved: String?) {
        check = MessageCheck(saved: saved.map { Data($0.utf8) }, now: Double(now))
        let old = passes(relayed(message("wake", key: key, ts: now - 3600), forwarded: now - 3600))
        let genuine = passes(relayed(message("wake", key: key, ts: now + 5), forwarded: now + 5), now: now + 5)
        #expect(!old && genuine)
    }

    /// Yawn restarts while this Mac's clock is far behind, and a lying relay brings back used messages.
    @Test(arguments: [0, 1800, 4000, 86_400]) mutating func usedMessagesAndASlowClock(behind: Int) throws {
        let old = message("wake", key: key, ts: now - 3000), last = message("wake", key: key, ts: now)
        check = MessageCheck(now: Double(now - 100_000))
        let both = passes(relayed(old), now: now - 3000) && passes(relayed(last))
        check = MessageCheck(saved: try JSONEncoder().encode(check), now: Double(now + 10 - behind))
        let oldAgain = passes(relayed(old, forwarded: now - 3000), now: now + 20 - behind)
        let lastAgain = passes(relayed(last, forwarded: now), now: now + 20 - behind)
        let genuine = passes(relayed(message("wake", key: key, ts: now + 20), forwarded: now + 20), now: now + 20 - behind)
        #expect(both && !oldAgain && !lastAgain && genuine)
    }

    /// The memory is lost just when the clock is wrong. A genuine wake still gets through.
    @Test(arguments: [-7200, 1800, 7200]) mutating func lostMemoryAndWrongClock(error: Int) {
        check = MessageCheck(saved: nil, now: Double(now + error))
        let early = passes(relayed(message("wake", key: key, ts: now), forwarded: now), now: now + min(error, 0))
        let later = passes(relayed(message("wake", key: key, ts: now + 300), forwarded: now + 300), now: now + 300)
        #expect(early && later)
    }

    /// Moving the line break between nonce and lane keeps the proof valid, so the shape of both must be checked.
    @Test mutating func usedProofWithAnotherNonce() {
        let nonce = newNonce()
        var again = message("wake", key: key, ts: now, nonce: nonce, lane: "a\nb")
        let one = passes(relayed(again))
        again["nonce"] = nonce + "\na"; again["lane"] = "b"
        let two = passes(relayed(again))
        #expect(!one && !two)
    }

    @Test mutating func junk() {
        var poke = message("wake", key: key, ts: now)
        poke["t"] = "poke"
        for text in ["", "{}", "[]", "null", "yawn-ping", relayed(poke), String(repeating: "[", count: 9000)] {
            let passed = passes(text)
            #expect(!passed)
        }
    }

    @Test func answers() throws {
        let nonce = newNonce()
        func made(_ reply: PhoneReply) throws -> [String: String] {
            let text = try #require(answer(to: nonce, with: reply, key: key))
            return try JSONDecoder().decode([String: String].self, from: Data(text.utf8))
        }
        let full = try made(PhoneReply(battery: 140, charging: true, agents: [.claude, .codex], lastSleep: .batteryFloor))
        let body = #"{"agents":["claude","codex"],"awake":true,"battery":100,"charging":true,"lastSleep":"batteryFloor"}"#
        #expect(full == ["t": "reply", "nonce": nonce, "body": body, "proof": Proof.make(key, "yawn1-reply\n\(nonce)\n\(body)")])
        let bare = try made(PhoneReply(battery: 7, charging: false, agents: [], lastSleep: nil))
        #expect(bare["body"] == #"{"agents":[],"awake":true,"battery":7,"charging":false}"#)
        var first = PhoneReply(battery: 7, charging: false, agents: [], lastSleep: nil)
        first.first = true
        #expect(try made(first)["body"]?.contains(#""first":true"#) == true, "the shortcut looks for exactly this")
    }
}

@Suite struct WebSocketTests {
    /// A server's frame: like ours, without the mask.
    func frame(_ first: UInt8, _ text: String) -> [UInt8] {
        let data = Array(text.utf8)
        return [first] + (data.count < 126 ? [UInt8(data.count)] : [126, UInt8(data.count >> 8), UInt8(data.count & 255)]) + data
    }

    @Test func framesInPieces() throws {
        let long = String(repeating: "é", count: 900)
        var reader = WebSocket.Reader(), found: [WebSocket.Frame] = []
        for byte in frame(0x81, "hi") + frame(0x81, long) + frame(0x01, "one ") + frame(0x89, "p") + frame(0x80, "two") + frame(0x88, "\u{3}x") {
            reader.buffer.append(byte)
            while let next = try reader.next() { found.append(next) }
        }
        #expect(found == [.text("hi"), .text(long), .other, .ping([0x70]), .text("one two"), .close(0x378)])
    }

    @Test func refusesBadFrames() {
        for bytes: [UInt8] in [[0x81, 0x82, 0, 0, 0, 0, 1, 1], [0xc1, 1, 1], [0x81, 127, 0, 0], [0x81, 126, 0xff, 0xff]] {
            var reader = WebSocket.Reader()
            reader.buffer = bytes
            #expect(throws: LinkFailure.badData) { try reader.next() }
        }
    }

    @Test func uselessFramesAreNotHidden() throws {
        var reader = WebSocket.Reader()
        reader.buffer = frame(0x8a, "") + frame(0x01, "half") + frame(0x81, "x")
        #expect(try [reader.next(), reader.next(), reader.next(), reader.next()] == [.other, .other, .text("x"), nil])
    }

    @Test func masksWhatItSends() throws {
        let bytes = try WebSocket.frame(.text, Array("hello".utf8))
        #expect(bytes[0] == 0x81 && bytes[1] == 0x85)
        #expect(bytes[6...].enumerated().map { $1 ^ bytes[2 + $0 % 4] } == Array("hello".utf8))
    }

    @Test func regionIsOnlySentWhenChosen() {
        func firstLine(_ region: String?) -> String? {
            let request = WebSocket.upgradeRequest(url: URL(string: "https://relay.example")!, lane: "main", region: region, pass: "p", key: "k")
            return String(decoding: request, as: UTF8.self).components(separatedBy: "\r\n").first
        }
        #expect(firstLine(nil) == "GET /mac?lane=main HTTP/1.1")
        #expect(firstLine("weur") == "GET /mac?lane=main&region=weur HTTP/1.1")
    }

    /// The example in RFC 6455.
    @Test func upgradeAnswer() {
        let key = "dGhlIHNhbXBsZSBub25jZQ==", good = "Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo="
        #expect(WebSocket.isUpgraded("HTTP/1.1 101 Switching Protocols\r\n\(good)", key: key))
        #expect(!WebSocket.isUpgraded("HTTP/1.1 200 OK\r\n\(good)", key: key))
        #expect(!WebSocket.isUpgraded("HTTP/1.1 101 Switching Protocols\r\nSec-WebSocket-Accept: no", key: key))
    }

    @Test func backOff() {
        #expect((0...10).map { Connection.delay(after: $0) } == [0, 1, 2, 4, 8, 16, 32, 64, 128, 256, 300])
        #expect(Connection.delay(after: 5000) == 300)
        #expect((5...9).map { Connection.delay(after: $0, reachedServer: false) } == [16, 32, 60, 60, 60])
    }
}
