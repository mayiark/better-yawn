import Darwin
import Dispatch
import dnssd

/// Has the Wi-Fi chip keep one connection alive while the Mac sleeps, so a message from the iPhone can wake it. macOS does
/// the same for Apple's own push connection, and any program may ask for it. macOS forgets the request when this ends or
/// Yawn quits.
///
/// Everything here runs on its own queue. If macOS is slow or says no, only waking from the iPhone stops working.
final class SleepKeepalive: @unchecked Sendable {
    /// Asks macOS and returns how to end that, or nil if macOS refused. Calls its last argument on the queue if macOS
    /// drops the request.
    typealias Ask = @Sendable (_ socket: Int32, DispatchQueue, _ gone: @escaping @Sendable () -> Void) -> (() -> Void)?

    private let queue = DispatchQueue(label: "sh.starlit.yawn.keepalive")
    private let ask: Ask, again: Double
    /// A copy, so the number can't already belong to another connection when macOS looks at it.
    private let socket: Int32
    private var letGo: (() -> Void)?, ended = false

    /// Asks `again` after so many seconds if macOS said no or forgot.
    init(_ connected: Int32, again: Double = 60, ask: @escaping Ask) {
        self.ask = ask; self.again = again
        socket = fcntl(connected, F_DUPFD_CLOEXEC, 0)
        queue.async { [self] in askNow() }
    }

    /// Call when the connection closes. It stays open until then.
    func end() {
        queue.async { [self] in
            guard !ended else { return }
            ended = true
            letGo?()
            letGo = nil
            close(socket)
        }
    }

    private func askNow() {
        guard !ended else { return }
        letGo = ask(socket, queue) { [weak self] in
            self?.letGo?()
            self?.letGo = nil
            self?.askLater()
        }
        if letGo == nil { askLater() }
    }

    private func askLater() { queue.asyncAfter(deadline: .now() + again) { [weak self] in self?.askNow() } }
}

// MARK: - The request to macOS

extension SleepKeepalive {
    /// How often the Wi-Fi chip checks. Some networks forget a connection after 5 quiet minutes.
    static let seconds: UInt32 = 180

    static let macOS: Ask = { socket, queue, gone in canKeep(socket) ? request(socket, on: queue, gone: gone) : nil }

    typealias Call = (UnsafeMutablePointer<DNSServiceRef?>, DNSServiceFlags, Int32, UInt32, DNSServiceSleepKeepaliveReply,
                      UnsafeMutableRawPointer?) -> DNSServiceErrorType

    static func request(_ socket: Int32, on queue: DispatchQueue, gone: @escaping @Sendable () -> Void,
                        call: Call = DNSServiceSleepKeepalive) -> (() -> Void)? {
        var ref: DNSServiceRef?
        // macOS never confirms, and its other answers are only about one sleep.
        guard call(&ref, 0, socket, seconds, { _, _, _ in }, nil) == kDNSServiceErr_NoError, let ref else {
            if let ref { DNSServiceRefDeallocate(ref) }     // a refusal can leave its socket open
            return nil
        }
        let news = DispatchSource.makeReadSource(fileDescriptor: DNSServiceRefSockFD(ref), queue: queue)
        // An error means macOS's Bonjour service restarted and forgot everything.
        news.setEventHandler { if DNSServiceProcessResult(ref) != kDNSServiceErr_NoError { gone() } }
        news.setCancelHandler { DNSServiceRefDeallocate(ref) }
        news.activate()
        return { news.cancel() }
    }

    /// IPv4 to port 443 on another computer. That is all that was ever seen to work.
    static func canKeep(_ socket: Int32) -> Bool {
        var server = sockaddr_in(), size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let found = withUnsafeMutablePointer(to: &server) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getpeername(socket, $0, &size) } }
        return found == 0 && canKeep(server)
    }

    static func canKeep(_ server: sockaddr_in) -> Bool {
        let first = UInt32(bigEndian: server.sin_addr.s_addr) >> 24
        return server.sin_family == sa_family_t(AF_INET) && UInt16(bigEndian: server.sin_port) == 443 && 1...223 ~= first && first != 127
    }
}
