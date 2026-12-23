import Foundation

/// The two ends of the connection that is up now, as numbers. For whatever keeps it alive while the Mac sleeps.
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

    private static func end(of fd: Int32, _ ask: (Int32, UnsafeMutablePointer<sockaddr>, UnsafeMutablePointer<socklen_t>) -> Int32) throws -> End {
        var storage = sockaddr_storage(), size = socklen_t(MemoryLayout<sockaddr_storage>.size)
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST)), port = [CChar](repeating: 0, count: Int(NI_MAXSERV))
        let worked = withUnsafeMutablePointer(to: &storage) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                ask(fd, $0, &size) == 0 && getnameinfo($0, size, &host, socklen_t(host.count), &port, socklen_t(port.count), NI_NUMERICHOST | NI_NUMERICSERV) == 0
            }
        }
        let text = { (chars: [CChar]) in String(decoding: chars.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self) }
        guard worked, let number = UInt16(text(port)) else { throw LinkFailure.closed }
        return End(address: text(host), port: number)
    }
}
