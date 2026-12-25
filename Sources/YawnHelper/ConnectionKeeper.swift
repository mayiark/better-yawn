import Darwin
import Dispatch
import dnssd

/// Asks macOS to have the Wi-Fi chip keep Yawn's server connection alive while the Mac sleeps, so that a wake request
/// from the iPhone can wake the Mac. macOS does the same for Apple's own push notifications. Only one connection is
/// kept alive: a new request replaces the previous one.
///
/// This runs on its own queue, and `Lease` never waits for it. If macOS is slow, refuses or no longer has the function,
/// only waking from the iPhone stops working.
final class ConnectionKeeper: @unchecked Sendable {
    private let queue = DispatchQueue(label: "sh.starlit.yawn.keeper")
    private let isReal: (ConnectionEnds, pid_t) -> Bool
    private let request: (ConnectionEnds, DispatchQueue, @escaping () -> Void) -> (() -> Void)?
    private var kept: (id: Int, holder: ObjectIdentifier, ends: ConnectionEnds, letGo: () -> Void)?
    private var lastID = 0

    /// `isReal` checks that the process really has this network connection open. `request` asks macOS to keep it alive
    /// and returns a closure that ends the request, or nil if macOS refused. It calls its last argument, on the given
    /// queue, if macOS drops the request later.
    init(isReal: @escaping (ConnectionEnds, pid_t) -> Bool = { $0.isOrdinary && $0.belongs(to: $1) },
         request: @escaping (ConnectionEnds, DispatchQueue, @escaping () -> Void) -> (() -> Void)? = { SleepKeepalive.request($0, on: $1, gone: $2) }) {
        self.isReal = isReal; self.request = request
    }

    /// `holder` is the XPC connection that asks. Pass nil as `ends` to end its request. `answer` gets false if the
    /// connection isn't real or macOS refused.
    func keep(_ ends: ConnectionEnds?, for holder: ObjectIdentifier, process: pid_t, answer: @escaping @Sendable (Bool) -> Void) {
        queue.async { [self] in
            guard let ends, isReal(ends, process) else {
                if kept?.holder == holder { drop() }
                return answer(ends == nil)
            }
            if let kept, kept.holder == holder, kept.ends == ends { return answer(true) }
            drop()
            lastID += 1
            let id = lastID
            let letGo = request(ends, queue) { [weak self] in if self?.kept?.id == id { self?.drop() } }
            kept = letGo.map { (id, holder, ends, $0) }
            answer(letGo != nil)
        }
    }

    /// Yawn's XPC connection closed, so its request ends too.
    func lost(_ holder: ObjectIdentifier) {
        queue.async { [self] in if kept?.holder == holder { drop() } }
    }

    private func drop() {
        kept?.letGo()
        kept = nil
    }
}

/// The request to macOS. It lives until it is ended, or until this process does.
enum SleepKeepalive {
    /// Seconds between the packets that the Wi-Fi chip sends to keep the connection open. Some networks forget a
    /// connection after 5 quiet minutes.
    static let seconds: UInt32 = 180

    /// This function is in Apple's library and published source code, but not in the header. The header only has a
    /// variant that takes an open socket and sends the same request. The function is looked up at run time, so the
    /// helper still starts on a macOS that lacks it.
    typealias Call = @convention(c) (UnsafeMutablePointer<DNSServiceRef?>, DNSServiceFlags, UnsafePointer<sockaddr>,
                                     UnsafePointer<sockaddr>, UInt32, DNSServiceSleepKeepaliveReply, UnsafeMutableRawPointer?) -> DNSServiceErrorType
    static func find(_ name: String = "DNSServiceSleepKeepalive_sockaddr") -> Call? {
        let everywhere = UnsafeMutableRawPointer(bitPattern: -2)    // RTLD_DEFAULT
        return dlsym(everywhere, name).map { unsafeBitCast($0, to: Call.self) }
    }

    static func request(_ ends: ConnectionEnds, on queue: DispatchQueue, gone: @escaping () -> Void, call: Call? = find()) -> (() -> Void)? {
        guard let call else { return nil }
        var ref: DNSServiceRef?
        var mac = sockaddr_in(ends.mac, ends.macPort), server = sockaddr_in(ends.server, ConnectionEnds.serverPort)
        let error = withUnsafePointer(to: &mac) { mac in
            withUnsafePointer(to: &server) { server in
                mac.withMemoryRebound(to: sockaddr.self, capacity: 1) { mac in
                    // The callback is empty: macOS never confirms the request, and what it reports later is only about
                    // a single sleep.
                    server.withMemoryRebound(to: sockaddr.self, capacity: 1) { call(&ref, 0, mac, $0, seconds, { _, _, _ in }, nil) }
                }
            }
        }
        guard error == kDNSServiceErr_NoError, let ref else {
            if let ref { DNSServiceRefDeallocate(ref) }     // a refusal can leave its socket open
            return nil
        }
        let news = DispatchSource.makeReadSource(fileDescriptor: DNSServiceRefSockFD(ref), queue: queue)
        // An error means that macOS's Bonjour service restarted and lost the request. Yawn asks again every minute.
        news.setEventHandler { if DNSServiceProcessResult(ref) != kDNSServiceErr_NoError { gone() } }
        news.setCancelHandler { DNSServiceRefDeallocate(ref) }
        news.activate()
        return { news.cancel() }
    }
}

private extension sockaddr_in {
    init(_ address: UInt32, _ port: UInt16) {
        self.init()
        sin_len = UInt8(MemoryLayout<Self>.size)
        sin_family = sa_family_t(AF_INET)
        sin_addr.s_addr = address.bigEndian
        sin_port = port.bigEndian
    }
}

extension ConnectionEnds {
    /// Whether the process has exactly this connection open right now, according to the kernel. This also proves that
    /// `mac` is one of this Mac's own addresses.
    func belongs(to process: pid_t, serverPort: UInt16 = Self.serverPort) -> Bool {
        let entry = MemoryLayout<proc_fdinfo>.stride
        let space = proc_pidinfo(process, PROC_PIDLISTFDS, 0, nil, 0)
        guard space > 0 else { return false }
        var files = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(space) / entry)
        let used = proc_pidinfo(process, PROC_PIDLISTFDS, 0, &files, Int32(files.count * entry))
        return files.prefix(max(0, Int(used)) / entry).contains { file in
            guard file.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) else { return false }
            var info = socket_fdinfo()
            let size = Int32(MemoryLayout<socket_fdinfo>.size)
            guard proc_pidfdinfo(process, file.proc_fd, PROC_PIDFDSOCKETINFO, &info, size) == size,
                  info.psi.soi_kind == SOCKINFO_TCP else { return false }
            let tcp = info.psi.soi_proto.pri_tcp, ends = tcp.tcpsi_ini
            return tcp.tcpsi_state == TSI_S_ESTABLISHED && Int32(ends.insi_vflag) == INI_IPV4
                && ends.insi_laddr.ina_46.i46a_addr4.s_addr == mac.bigEndian && ends.insi_lport == Int32(macPort.bigEndian)
                && ends.insi_faddr.ina_46.i46a_addr4.s_addr == server.bigEndian && ends.insi_fport == Int32(serverPort.bigEndian)
        }
    }
}
