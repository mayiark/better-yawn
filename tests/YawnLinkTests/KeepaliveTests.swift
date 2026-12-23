import dnssd
import Foundation
import os
import Testing
@testable import YawnLink

/// Stands in for macOS and the Wi-Fi chip.
final class Chip: Sendable {
    /// The two ports of a connection.
    struct Ends: Equatable { var mac = 0, server = 0 }
    private struct State { var asked: [Ends] = [], kept: [Int: Ends] = [:], gone: [Int: @Sendable () -> Void] = [:], refusals = 0 }
    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    init(refusals: Int = 0) { state.withLock { $0.refusals = refusals } }
    var asked: [Ends] { state.withLock { $0.asked } }
    var kept: [Ends] { state.withLock { Array($0.kept.values) } }

    var ask: SleepKeepalive.Ask {
        { [self] socket, queue, gone in
            state.withLockUnchecked { state in
                state.asked.append(Ends(mac: port(socket, getsockname), server: port(socket, getpeername)))
                if state.refusals > 0 { state.refusals -= 1; return nil }
                let id = state.asked.count
                state.kept[id] = state.asked.last
                state.gone[id] = { queue.async { gone() } }
                return { [self] in self.state.withLock { $0.kept[id] = nil } }
            }
        }
    }
    /// As when macOS's Bonjour service restarts.
    func forget() { state.withLock { Array($0.gone.values) }.forEach { $0() } }

    func until(_ done: (Chip) -> Bool) async throws {
        for _ in 0..<2000 where !done(self) { try await Task.sleep(for: .milliseconds(5)) }
        #expect(done(self), "asked \(asked), kept \(kept)")
    }
}

private func port(_ socket: Int32, _ ask: (Int32, UnsafeMutablePointer<sockaddr>, UnsafeMutablePointer<socklen_t>) -> Int32) -> Int {
    var address = sockaddr_in(), size = socklen_t(MemoryLayout<sockaddr_in>.size)
    let found = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { ask(socket, $0, &size) } }
    return found == 0 ? Int(UInt16(bigEndian: address.sin_port)) : -1
}

/// Nothing here asks macOS to keep anything.
@Suite struct KeepaliveTests {
    /// A connection from this process to itself.
    private func connect() throws -> (near: Int32, far: Int32) {
        let listener = socket(AF_INET, SOCK_STREAM, 0), near = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(listener) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET); address.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
        let size = socklen_t(MemoryLayout<sockaddr_in>.size)
        try withUnsafeMutablePointer(to: &address) { address in
            try address.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                try #require(bind(listener, $0, size) == 0 && listen(listener, 1) == 0)
                address.pointee.sin_port = UInt16(port(listener, getsockname)).bigEndian
                try #require(Darwin.connect(near, $0, size) == 0)
            }
        }
        return (near, accept(listener, nil, nil))
    }

    @Test func aRefusalOrARestartOfMacOSServiceIsAskedAgain() async throws {
        let (near, far) = try connect(), chip = Chip(refusals: 2)
        defer { close(near); close(far) }
        let keepalive = SleepKeepalive(near, again: 0.01, ask: chip.ask)
        try await chip.until { $0.asked.count == 3 && $0.kept.count == 1 }
        chip.forget()
        try await chip.until { $0.asked.count == 4 && $0.kept.count == 1 }
        #expect(Set(chip.asked.map(\.mac)) == [port(near, getsockname)])
        keepalive.end(); keepalive.end()
        try await chip.until { $0.kept.isEmpty }
        try await Task.sleep(for: .milliseconds(50))
        #expect(chip.asked.count == 4)
    }

    @Test func nobodyIsAskedOnceTheConnectionIsClosed() async throws {
        let (near, far) = try connect(), chip = Chip(refusals: 1)
        defer { close(far) }
        let keepalive = SleepKeepalive(near, again: 0.05, ask: chip.ask)
        try await chip.until { $0.asked.count == 1 }
        keepalive.end()
        close(near)
        // Its own copy is closed too, so the other side sees the end at once.
        let (ended, end) = AsyncStream<Int>.makeStream()
        DispatchQueue.global().async {
            var wait = timeval(tv_sec: 5, tv_usec: 0), byte: UInt8 = 0
            setsockopt(far, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
            end.yield(read(far, &byte, 1))
        }
        for await result in ended { #expect(result == 0); break }
        try await Task.sleep(for: .milliseconds(150))
        #expect(chip.asked.count == 1)
    }

    @Test func onlyAServerElsewhereCanBeKept() throws {
        func canKeep(_ address: UInt32, _ port: UInt16, family: Int32 = AF_INET) -> Bool {
            var server = sockaddr_in()
            server.sin_family = sa_family_t(family); server.sin_addr.s_addr = address.bigEndian; server.sin_port = port.bigEndian
            return SleepKeepalive.canKeep(server)
        }
        #expect(canKeep(0x6812_0001, 443))
        #expect(!canKeep(0x6812_0001, 80) && !canKeep(0x6812_0001, 443, family: AF_INET6))
        for odd: UInt32 in [0, 0x7F00_0001, 0xE000_00FB, 0xFFFF_FFFF] { #expect(!canKeep(odd, 443)) }
        let (near, far) = try connect()
        #expect(!SleepKeepalive.canKeep(near) && SleepKeepalive.macOS(near, .main, {}) == nil)
        close(near); close(far)
        #expect(!SleepKeepalive.canKeep(-1))
    }

    /// Refusals come every minute, and each one would leave a socket open. This refusal is pretend, but the socket is
    /// real. It goes to macOS's Bonjour service and asks for nothing.
    @Test func aRefusalLeavesNothingOpen() {
        func sockets() -> Int {
            (0..<Int32(1024)).filter { file in
                var address = sockaddr_un(), size = socklen_t(MemoryLayout<sockaddr_un>.size)
                let found = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getpeername(file, $0, &size) } }
                guard found == 0, address.sun_family == sa_family_t(AF_UNIX) else { return false }
                return withUnsafeBytes(of: address.sun_path) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }.hasSuffix("mDNSResponder")
            }.count
        }
        var control: DNSServiceRef?
        #expect(DNSServiceCreateConnection(&control) == kDNSServiceErr_NoError)
        let before = sockets()
        #expect(before > 0, "this can see them")
        for _ in 0..<5 {
            let letGo = SleepKeepalive.request(-1, on: .main, gone: {}) { ref, _, _, _, _, _ in
                DNSServiceCreateConnection(ref)
                return DNSServiceErrorType(kDNSServiceErr_Refused)
            }
            #expect(letGo == nil)
        }
        #expect(sockets() == before)
        DNSServiceRefDeallocate(control)
    }
}
