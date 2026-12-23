import Foundation
import os

/// Finds the relay's addresses on threads of their own, because macOS offers no way to give up on a slow lookup.
final class Resolver: Sendable {
    typealias Find = @Sendable (_ host: String, _ port: Int) -> [Data]
    typealias Answer = OSAllocatedUnfairLock<[Data]?>

    private struct State { var known: [Data] = [], running = 0 }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let find: Find

    init(find: @escaping Find = Resolver.ask) { self.find = find }

    /// What the last lookup that worked found. The certificate is checked, so an outdated address can do no harm.
    var known: [Data] { state.withLock { $0.known } }

    /// The answer stays nil until there is one. It is empty when nothing was found.
    func look(up host: String, port: Int, done: @escaping @Sendable () -> Void) -> Answer {
        let answer = Answer(initialState: nil)
        let mayRun = state.withLock { state in
            guard state.running < 8 else { return false }
            state.running += 1
            return true
        }
        if mayRun {
            Thread.detachNewThread { [self] in
                let found = find(host, port).filter { !Self.isLocal($0) }
                state.withLock { state in
                    state.running -= 1
                    if !found.isEmpty { state.known = found }
                }
                answer.withLock { $0 = found }
                done()
            }
        }
        return answer
    }

    /// The page where a Wi-Fi network asks people to sign in often answers for every name, with an address in that network.
    /// The server is never there, and macOS would ask the user whether Yawn may connect to devices on their network.
    static func isLocal(_ address: Data) -> Bool {
        address.withUnsafeBytes { bytes in
            switch bytes.count {
            case MemoryLayout<sockaddr_in>.size:
                let ip = UInt32(bigEndian: bytes.loadUnaligned(as: sockaddr_in.self).sin_addr.s_addr)
                return ip >> 24 == 10 || ip >> 20 == 0xAC1 || ip >> 16 == 0xC0A8    // 10.x, 172.16.x to 172.31.x, 192.168.x
                    || ip >> 16 == 0xA9FE || ip >> 22 == 0x191                      // 169.254.x, 100.64.x to 100.127.x
            case MemoryLayout<sockaddr_in6>.size:
                let first = withUnsafeBytes(of: bytes.loadUnaligned(as: sockaddr_in6.self).sin6_addr) { UInt16($0[0]) << 8 | UInt16($0[1]) }
                return first >> 9 == 0x7E || first >> 6 == 0x3FA                    // fc00::/7, fe80::/10
            default: return false
            }
        }
    }

    static let ask: Find = { host, port in
        var hints = addrinfo(), list: UnsafeMutablePointer<addrinfo>?
        hints.ai_socktype = SOCK_STREAM
        guard getaddrinfo(host, String(port), &hints, &list) == 0 else { return [] }
        defer { freeaddrinfo(list) }
        return sequence(first: list, next: { $0?.pointee.ai_next }).prefix(8).compactMap { entry in
            entry.map { Data(bytes: $0.pointee.ai_addr, count: Int($0.pointee.ai_addrlen)) }
        }
    }
}
