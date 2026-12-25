import Dispatch
import Foundation
import YawnCore
@preconcurrency import XPC

public enum HelperError: LocalizedError, Equatable {
    case refused, notOnScreen, noAnswer
    case switchedOff, cancelled, noHelperInApp, wrongPlace, unsafeFolder, wrongHelper, macOSRefused, notStopped, sleepStillOff, diskFull, leftBehind, failed(Int)
    public var errorDescription: String? {
        switch self {
        case .refused: "Yawn's helper couldn't do that."
        case .notOnScreen: "Yawn's helper only listens to the user on screen."
        case .noAnswer: "Yawn's helper isn't answering."
        case .switchedOff: "Yawn's helper is turned off in System Settings, under General > Login Items. Turn it on there, then try again."
        case .cancelled: "Nothing was changed."
        case .noHelperInApp: "This copy of Yawn was built without its helper."
        case .wrongPlace: "Quit Yawn, move it to the Applications folder and open it there."
        case .unsafeFolder: "A system folder on this Mac can be changed by other programs, so Yawn didn't touch it."
        case .wrongHelper: "The helper inside Yawn was changed or damaged. Download Yawn again."
        case .macOSRefused: "macOS didn't start Yawn's helper. If Yawn is turned off in System Settings, under General > Login Items, turn it on there, then try again."
        case .notStopped: "macOS didn't stop Yawn's helper."
        case .sleepStillOff: "Normal sleep couldn't be turned back on. Restart the Mac, then try again."
        case .diskFull: DiskIsFull.text
        case .leftBehind: "Part of Yawn's helper is still on this Mac. Try removing it again."
        case .failed(let code): "macOS couldn't finish this (\(code))."
        }
    }
}

/// Sends one request to the helper. Throws unless the helper says it worked. Returns the helper's version.
protocol HelperLinking: Sendable {
    @discardableResult func send(_ op: HelperOp, _ connection: ConnectionEnds?) async throws -> UInt64
    /// Sends `hold`. The helper refuses it from this heat on.
    func hold(until heat: HeatLimit) async throws -> UInt64
    /// Sends `setWake`. `time` is in seconds since 1970. Nil cancels the wake.
    func setWake(at time: UInt64?) async throws
}

extension HelperLinking {
    @discardableResult func send(_ op: HelperOp) async throws -> UInt64 { try await send(op, nil) }
    func hold(until heat: HeatLimit) async throws -> UInt64 { try await send(.hold) }
}

/// The connection to the helper. The helper ends a hold a few seconds after this connection
/// closes. If Yawn dies, macOS closes it.
final class XPCHelperLink: HelperLinking, @unchecked Sendable {
    private let queue = DispatchQueue(label: "sh.starlit.yawn.link")
    private let connect: @Sendable (DispatchQueue) -> xpc_connection_t
    private let timeout: Double
    private let holdTimeout: Double
    private var connection: xpc_connection_t?

    /// Three tries fit in 4 s, even with timers running 10% late.
    static let holdTimeout = 1.2

    /// The normal timeout is longer than the helper's slowest change (5 s). A hold gives up much sooner, because it can
    /// be repeated without harm, and after a wake the Mac may sleep again within 5 s. A timed wake gives up as soon as
    /// a hold does, because Yawn doesn't release the Mac before it has the answer.
    init(timeout: Double = 7, holdTimeout: Double = XPCHelperLink.holdTimeout, connect: @escaping @Sendable (DispatchQueue) -> xpc_connection_t) {
        self.timeout = timeout
        self.holdTimeout = holdTimeout
        self.connect = connect
    }

    convenience init(service: String) {
        // "Privileged" means only a root service can answer to this name.
        self.init { xpc_connection_create_mach_service(service, $0, UInt64(XPC_CONNECTION_MACH_SERVICE_PRIVILEGED)) }
    }

    deinit { if let connection { xpc_connection_cancel(connection) } }

    @discardableResult func send(_ op: HelperOp, _ ends: ConnectionEnds?) async throws -> UInt64 {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { self.send(op, ends, nil, nil, continuation) }
        }
    }

    func hold(until heat: HeatLimit) async throws -> UInt64 {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { self.send(.hold, nil, nil, heat, continuation) }
        }
    }

    func setWake(at time: UInt64?) async throws {
        _ = try await withCheckedThrowingContinuation { continuation in
            queue.async { self.send(.setWake, nil, time, nil, continuation) }
        }
    }

    private func send(_ op: HelperOp, _ ends: ConnectionEnds?, _ time: UInt64?, _ heat: HeatLimit?,
                      _ continuation: CheckedContinuation<UInt64, any Error>) {
        let connection = openConnection()
        let message = xpc_dictionary_create_empty()
        xpc_dictionary_set_uint64(message, HelperWire.request, op.rawValue)
        if let ends {
            xpc_dictionary_set_uint64(message, HelperWire.mac, UInt64(ends.mac))
            xpc_dictionary_set_uint64(message, HelperWire.macPort, UInt64(ends.macPort))
            xpc_dictionary_set_uint64(message, HelperWire.server, UInt64(ends.server))
        }
        if let time { xpc_dictionary_set_uint64(message, HelperWire.time, time) }
        if let heat { xpc_dictionary_set_uint64(message, HelperWire.heat, heat.rawValue) }
        // Both callbacks run on `queue`, and only the first one counts.
        let once = Once()
        let finish: @Sendable (Result<UInt64, HelperError>) -> Void = { [weak self] result in
            guard once.take() else { return }
            if case .failure(.noAnswer) = result { self?.drop(connection) }
            continuation.resume(with: result.mapError { $0 })
        }
        xpc_connection_send_message_with_reply(connection, message, queue) { reply in
            guard xpc_get_type(reply) == XPC_TYPE_DICTIONARY else { return finish(.failure(.noAnswer)) }
            if xpc_dictionary_get_bool(reply, HelperWire.answer) {
                finish(.success(xpc_dictionary_get_uint64(reply, HelperWire.answerVersion)))
            } else {
                finish(.failure(xpc_dictionary_get_bool(reply, HelperWire.answerNotOnScreen) ? .notOnScreen : .refused))
            }
        }
        queue.asyncAfter(deadline: .now() + ([.hold, .setWake].contains(op) ? holdTimeout : timeout)) { finish(.failure(.noAnswer)) }
    }

    private func openConnection() -> xpc_connection_t {
        if let connection { return connection }
        let new = connect(queue)
        xpc_connection_set_target_queue(new, queue)
        xpc_connection_set_event_handler(new) { _ in }   // errors reach the reply handler
        xpc_connection_activate(new)
        connection = new
        return new
    }

    private func drop(_ old: xpc_connection_t) {
        xpc_connection_cancel(old)
        if connection === old { connection = nil }
    }
}

/// Only used on the link's queue.
private final class Once: @unchecked Sendable {
    private var used = false
    func take() -> Bool {
        defer { used = true }
        return !used
    }
}
