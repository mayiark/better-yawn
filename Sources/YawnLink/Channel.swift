import Foundation
import Security

/// Bytes in and out of a connected, non-blocking socket, with or without TLS.
protocol Channel {
    /// True once ready for use. False means: call again when more has arrived.
    func handshake() throws -> Bool
    /// What has arrived, or an empty list. Never much at once, so a flood cannot fill the memory.
    func read() throws -> [UInt8]
    /// Removes what it sent from `bytes`. False means call again when the socket is writable.
    func write(_ bytes: inout [UInt8]) throws -> Bool
}

/// Without TLS. `PhoneLink` only allows this for a server on this Mac.
struct PlainChannel: Channel {
    let fd: Int32
    func handshake() -> Bool { true }

    func read() throws -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 4096)
        let count = Darwin.read(fd, &bytes, bytes.count)
        if count > 0 { return Array(bytes[..<count]) }
        if count < 0, errno == EAGAIN || errno == EINTR { return [] }
        throw LinkFailure.closed
    }

    func write(_ bytes: inout [UInt8]) throws -> Bool {
        while !bytes.isEmpty {
            let count = Darwin.write(fd, bytes, bytes.count)
            if count < 0, errno == EAGAIN || errno == EINTR { return false }
            guard count > 0 else { throw LinkFailure.closed }
            bytes.removeFirst(count)
        }
        return true
    }
}

/// TLS 1.2 through Secure Transport. It is deprecated, but it is the only TLS in macOS that runs over an ordinary
/// socket. Used through `Channel`, so the deprecation gives no warnings.
final class TLSChannel: Channel {
    private let fd: Int32, host: String, anchors: [SecCertificate]?
    private var context: SSLContext?
    /// If more than this arrives at once, `read` gives up. The server never has nearly that much waiting for one Mac.
    static let mostAtOnce = 65_536

    /// `anchors` replaces the system's trusted roots. Only tests use it.
    init(fd: Int32, host: String, anchors: [SecCertificate]?) {
        self.fd = fd; self.host = host; self.anchors = anchors
    }

    @available(macOS, deprecated: 10.15)
    func handshake() throws -> Bool {
        let context = try self.context ?? makeContext()
        while true {
            let status = SSLHandshake(context)
            switch status {
            case errSecSuccess: return true
            case errSSLPeerAuthCompleted: try checkCertificate(context)
            case errSSLWouldBlock: return false
            default: throw LinkFailure.tls(status)
            }
        }
    }

    @available(macOS, deprecated: 10.15)
    private func makeContext() throws -> SSLContext {
        guard let context = SSLCreateContext(nil, .clientSide, .streamType) else { throw LinkFailure.tls(errSSLInternal) }
        let steps = [
            SSLSetIOFuncs(context, receive, transmit),
            SSLSetConnection(context, UnsafeRawPointer(bitPattern: Int(fd))),
            SSLSetPeerDomainName(context, host, host.utf8.count),
            SSLSetProtocolVersionMin(context, .tlsProtocol12),
            SSLSetSessionOption(context, .breakOnServerAuth, true),  // so checkCertificate runs
        ]
        if let bad = steps.first(where: { $0 != errSecSuccess }) { throw LinkFailure.tls(bad) }
        self.context = context
        return context
    }

    @available(macOS, deprecated: 10.15)
    private func checkCertificate(_ context: SSLContext) throws {
        var trust: SecTrust?
        guard SSLCopyPeerTrust(context, &trust) == errSecSuccess, let trust else { throw LinkFailure.untrusted }
        let policy = SecPolicyCreateSSL(true, host as CFString)
        guard SecTrustSetPolicies(trust, policy) == errSecSuccess else { throw LinkFailure.untrusted }
        // No side trips to certificate servers: a closed Mac is only awake for a few seconds.
        SecTrustSetNetworkFetchAllowed(trust, false)
        if let anchors { SecTrustSetAnchorCertificates(trust, anchors as CFArray) }
        guard SecTrustEvaluateWithError(trust, nil) else { throw LinkFailure.untrusted }
    }

    @available(macOS, deprecated: 10.15)
    func read() throws -> [UInt8] {
        guard let context else { throw LinkFailure.closed }
        var bytes = [UInt8](repeating: 0, count: 4096), all: [UInt8] = []
        while all.count <= Self.mostAtOnce {
            var count = 0
            let status = SSLRead(context, &bytes, bytes.count, &count)
            all += bytes[..<count]
            if status == errSSLWouldBlock || (status != errSecSuccess && !all.isEmpty) { return all }
            guard status == errSecSuccess else { throw LinkFailure.closed }
        }
        throw LinkFailure.noisy
    }

    @available(macOS, deprecated: 10.15)
    func write(_ bytes: inout [UInt8]) throws -> Bool {
        guard let context else { throw LinkFailure.closed }
        while true {
            var count = 0
            let status = SSLWrite(context, bytes, bytes.count, &count)
            bytes.removeFirst(count)
            if status == errSSLWouldBlock { return false }
            guard status == errSecSuccess else { throw LinkFailure.closed }
            if bytes.isEmpty { return true }
        }
    }
}

// Secure Transport's way to the socket. The "connection" pointer is just the socket's number.
private func receive(_ connection: SSLConnectionRef, _ data: UnsafeMutableRawPointer, _ length: UnsafeMutablePointer<Int>) -> OSStatus {
    transfer(length) { Darwin.read(Int32(Int(bitPattern: connection)), data + $0, $1) }
}

private func transmit(_ connection: SSLConnectionRef, _ data: UnsafeRawPointer, _ length: UnsafeMutablePointer<Int>) -> OSStatus {
    transfer(length) { Darwin.write(Int32(Int(bitPattern: connection)), data + $0, $1) }
}

private func transfer(_ length: UnsafeMutablePointer<Int>, _ move: (_ offset: Int, _ count: Int) -> Int) -> OSStatus {
    let wanted = length.pointee
    length.pointee = 0
    while length.pointee < wanted {
        let count = move(length.pointee, wanted - length.pointee)
        if count == 0 { return errSSLClosedGraceful }
        if count < 0 {
            if errno == EINTR { continue }
            return errno == EAGAIN ? errSSLWouldBlock : errSSLClosedAbort
        }
        length.pointee += count
    }
    return errSecSuccess
}
