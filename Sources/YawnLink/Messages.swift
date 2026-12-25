import CryptoKit
import Foundation
import YawnCore

/// Proofs and the Mac's checks, exactly as in docs/relay-protocol.md.
enum Proof {
    static func make(_ key: String, _ text: String) -> String { sha256(key + sha256(key + text)) }

    /// Takes the same time wherever the first difference is.
    static func same(_ a: String, _ b: String) -> Bool {
        let a = Array(a.utf8), b = Array(b.utf8)
        return a.count == b.count && zip(a, b).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0
    }

    private static func sha256(_ text: String) -> String { SHA256.hash(data: Data(text.utf8)).hex }
}

struct Request: Decodable, Equatable {
    /// A message of any other type is refused.
    enum Kind: String, Decodable { case wake }
    let t: String
    let type: Kind
    let ts: Int
    let nonce, lane, proof: String
    let forwarded: Double?

    var text: String { "yawn1\n\(type.rawValue)\n\(ts)\n\(nonce)\n\(lane)" }

    /// True if Wake Mac says that the user tapped it. Then the second half of the nonce is made from the first
    /// half and the key, so nobody can add this without the key.
    func isByHand(key: String) -> Bool { Proof.same(String(nonce.suffix(16)), String(Proof.make(key, "yawn1-by-hand\n\(nonce.prefix(16))").prefix(16))) }
}

/// Lets each genuine, recent message through once. Saved after every message, so a restart forgets nothing.
struct MessageCheck: Codable, Equatable {
    private static let window = 60
    /// The newest `ts` accepted so far. The server could send a false `forwarded` to make an old message look
    /// recent, and `newest` stops that.
    private var newest: Int
    /// True until the first message is accepted. Until then, `newest` is only this Mac's own time from when the check
    /// started without a saved state.
    private var guessed = true
    /// Whether any message was accepted since the check started without a saved state.
    var hasAccepted: Bool { !guessed }
    /// The accepted nonces with their `ts`. Those that are a minute or more older than `newest` are removed.
    private var seen: [String: Int] = [:]

    /// `now` is Unix time by this Mac's own clock.
    init(now: Double) { newest = Int(now) }

    /// Continues with the saved state, or starts anew if that is missing or can't be right. A saved time in the future
    /// is kept, because it is more likely that this Mac's clock is behind.
    init(saved: Data?, now: Double) {
        self.init(now: now)
        guard let saved = saved.flatMap({ try? JSONDecoder().decode(Self.self, from: $0) }),
              saved.newest > 1_700_000_000 else { return }  // older than Yawn itself
        self = saved
    }

    /// True if `newest` is more than an hour ahead of this Mac's clock. No iPhone's clock is that far ahead, so either
    /// `newest` is wrong or this Mac's clock is behind.
    private func isTooNew(at now: Double) -> Bool { Double(newest) > now + 3600 }

    mutating func accept(_ message: String, key: String, now: Double) -> Request? {
        guard let m = try? JSONDecoder().decode(Request.self, from: Data(message.utf8)), m.t == "msg",
              // Check the format of the nonce and the lane. Otherwise text could be moved from one to the other, and a
              // used proof would be valid with a new nonce.
              m.nonce.wholeMatch(of: /[0-9a-f]{32}/) != nil, m.lane.wholeMatch(of: /[a-z0-9\-]{1,32}/) != nil,
              Proof.same(m.proof, Proof.make(key, m.text)) else { return nil }
        let near = { (time: Double) in abs(time - Double(m.ts)) <= Double(Self.window) }
        guard near(now) || m.forwarded.map({ near($0 / 1000) }) == true, seen[m.nonce] == nil else { return nil }
        if m.ts > newest - Self.window {
            newest = max(newest, m.ts)
        } else if near(now), guessed || isTooNew(at: now) {
            newest = m.ts  // this Mac's clock was wrong when `newest` was set, and agrees with the iPhone now
        } else {
            return nil
        }
        guessed = false
        seen[m.nonce] = m.ts
        seen = seen.filter { $0.value > newest - Self.window }
        return m
    }
}

private struct Answer: Encodable {
    var t = "reply"
    let nonce, body, proof: String
}

func answer(to nonce: String, with reply: PhoneReply, key: String) -> String? {
    var reply = reply
    reply.battery = min(100, max(0, reply.battery))
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    guard let data = try? encoder.encode(reply) else { return nil }
    let body = String(decoding: data, as: UTF8.self)
    let proof = Proof.make(key, "yawn1-reply\n\(nonce)\n\(body)")
    return (try? encoder.encode(Answer(nonce: nonce, body: body, proof: proof))).map { String(decoding: $0, as: UTF8.self) }
}
