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
                let found = find(host, port)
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
