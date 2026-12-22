import CryptoKit
import Foundation

/// The small part of WebSocket (RFC 6455) that Yawn needs: short messages, pings and closing.
enum WebSocket {
    /// `other` is one that Yawn has no use for, or a part of a longer message.
    enum Frame: Equatable { case text(String), ping([UInt8]), close(Int?), other }
    enum Opcode: UInt8 { case text = 1, close = 8, pong = 10 }
    static let maxSize = 16_384

    /// Everything a client sends is masked, as the standard demands.
    static func frame(_ opcode: Opcode, _ payload: [UInt8]) throws -> [UInt8] {
        guard payload.count <= 65_535 else { throw LinkFailure.badData }
        let size: [UInt8] = payload.count < 126 ? [0x80 | UInt8(payload.count)]
            : [0x80 | 126, UInt8(payload.count >> 8), UInt8(payload.count & 0xff)]
        let mask = try randomBytes(4)
        return [0x80 | opcode.rawValue] + size + mask + payload.enumerated().map { $1 ^ mask[$0 % 4] }
    }

    static func upgradeRequest(url: URL, lane: String, region: String?, pass: String, key: String) -> [UInt8] {
        let host = (url.host() ?? "") + (url.port.map { ":\($0)" } ?? "")
        return Array("""
            GET /mac?lane=\(lane)\(region.map { "&region=\($0)" } ?? "") HTTP/1.1\r
            Host: \(host)\r
            User-Agent: yawn-mac/1\r
            Upgrade: websocket\r
            Connection: Upgrade\r
            Sec-WebSocket-Key: \(key)\r
            Sec-WebSocket-Version: 13\r
            Authorization: Bearer \(pass)\r
            \r\n
            """.utf8)
    }

    static func isUpgraded(_ head: String, key: String) -> Bool {
        let hash = Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))
        let expected = Data(hash).base64EncodedString()
        let lines = head.components(separatedBy: "\r\n")
        return lines[0].hasPrefix("HTTP/1.1 101") && lines.dropFirst().contains {
            let parts = $0.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            return parts.count == 2 && parts[0].lowercased() == "sec-websocket-accept" && parts[1] == expected
        }
    }

    /// Collects bytes and hands out whole frames.
    struct Reader {
        var buffer: [UInt8] = []
        private var unfinished: [UInt8]?

        mutating func next() throws -> Frame? {
            guard buffer.count >= 2 else { return nil }
            let last = buffer[0] & 0x80 != 0, opcode = buffer[0] & 0x0f
            var size = Int(buffer[1]), start = 2
            if size == 126 {
                guard buffer.count >= 4 else { return nil }
                size = Int(buffer[2]) << 8 | Int(buffer[3])
                start = 4
            }
            // Also refuses masked frames (size over 127) and any extension, which a server must not send us.
            guard size != 127, start == 4 || size < 126, size <= WebSocket.maxSize, buffer[0] & 0x70 == 0 else {
                throw LinkFailure.badData
            }
            guard buffer.count >= start + size else { return nil }
            let payload = Array(buffer[start..<start + size])
            buffer.removeFirst(start + size)
            switch opcode {
            case 0, 1, 2:
                let whole = (opcode == 0 ? unfinished ?? [] : []) + payload
                guard whole.count <= WebSocket.maxSize else { throw LinkFailure.badData }
                unfinished = last ? nil : whole
                return last ? .text(String(decoding: whole, as: UTF8.self)) : .other
            case 8: return .close(size >= 2 ? Int(payload[0]) << 8 | Int(payload[1]) : nil)
            case 9: return .ping(payload)
            default: return .other
            }
        }
    }
}
