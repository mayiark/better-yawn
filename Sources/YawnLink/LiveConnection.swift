import Foundation

/// The addresses and ports of both ends of the connection that is up now. The helper needs them to have macOS keep the
/// connection alive while the Mac sleeps.
public struct LiveConnection: Equatable, Sendable {
    public struct End: Equatable, Sendable {
        /// IPv4 or IPv6. Both ends have the same kind.
        public let address: String
        public let port: UInt16
    }
    public let mac: End, server: End
}

extension LiveConnection {
    init(socket fd: Int32) throws {
        mac = try Self.end(of: fd, getsockname)
        server = try Self.end(of: fd, getpeername)
    }

    /// Whether this Mac still has the address `own`, which a connection was made from. It is false once the Mac has
    /// left that network, but macOS doesn't end the connection then.
    static func isOnThisMac(_ own: String) -> Bool {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return true }
        defer { freeifaddrs(first) }
        return sequence(first: first) { $0?.pointee.ifa_next }.contains { entry in
            guard let address = entry?.pointee.ifa_addr, [AF_INET, AF_INET6].contains(Int32(address.pointee.sa_family)) else { return false }
            return (try? text(address, socklen_t(address.pointee.sa_len)).address) == own
        }
    }

    private static func end(of fd: Int32, _ ask: (Int32, UnsafeMutablePointer<sockaddr>, UnsafeMutablePointer<socklen_t>) -> Int32) throws -> End {
        var storage = sockaddr_storage(), size = socklen_t(MemoryLayout<sockaddr_storage>.size)
        return try withUnsafeMutablePointer(to: &storage) {
            try $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                guard ask(fd, $0, &size) == 0 else { throw LinkFailure.closed }
                return try text($0, size)
            }
        }
    }

    private static func text(_ address: UnsafePointer<sockaddr>, _ size: socklen_t) throws -> End {
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST)), port = [CChar](repeating: 0, count: Int(NI_MAXSERV))
        let worked = getnameinfo(address, size, &host, socklen_t(host.count), &port, socklen_t(port.count), NI_NUMERICHOST | NI_NUMERICSERV) == 0
        let text = { (chars: [CChar]) in String(decoding: chars.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self) }
        guard worked, let number = UInt16(text(port)) else { throw LinkFailure.closed }
        return End(address: text(host), port: number)
    }
}
