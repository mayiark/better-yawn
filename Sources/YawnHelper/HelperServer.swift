import Darwin
import Dispatch
@preconcurrency import XPC

/// Who may talk to the helper. Tests use fixed answers.
struct CallerRules: Sendable {
    /// Code signing requirement that every message must meet. Nil refuses everyone.
    var requirement: @Sendable () -> String?
    /// The user who is on screen. If nil, Yawn can only end what it asked for earlier.
    var consoleUser: @Sendable () -> uid_t?
    /// A second check of the sender, made for each message.
    var allows: @Sendable (xpc_object_t) -> Bool = { _ in true }
}

/// Receives Yawn's messages (see `HelperWire`) and passes them on to `Lease`, `ConnectionKeeper` or `TimedWake`.
/// `Lease` runs on `queue`, the other two on queues of their own.
final class HelperServer: @unchecked Sendable {
    let queue: DispatchQueue
    private let listener: xpc_connection_t
    private let lease: Lease<ObjectIdentifier>
    private let keeper: ConnectionKeeper
    private let wake: TimedWake
    private let leaving: Leaving?
    private let rules: CallerRules
    private let tickEvery: Double
    /// Called with true before each piece of work and false when idle. See `main.swift`.
    private let watchdog: (Bool) -> Void
    private var tickPlanned = false
    /// The open connections from Yawn that have sent at least one valid message.
    private(set) var yawns: Set<ObjectIdentifier> = []
    /// Yawn.app was missing at the last check, and Yawn hasn't sent anything since.
    private var wasMissing = false

    /// Without `leaving`, the helper never checks whether Yawn.app still exists. Only tests leave it out.
    init(listener: xpc_connection_t, queue: DispatchQueue, lease: Lease<ObjectIdentifier>, keeper: ConnectionKeeper, wake: TimedWake,
         leaving: Leaving? = nil, rules: CallerRules, tickEvery: Double = 1, watchdog: @escaping (Bool) -> Void) {
        self.listener = listener; self.queue = queue; self.lease = lease; self.keeper = keeper; self.wake = wake; self.leaving = leaving; self.rules = rules
        self.tickEvery = tickEvery; self.watchdog = watchdog
    }

    /// Restores normal sleep first, then starts listening.
    func start(listening: Bool = true) {
        // A `DispatchWorkItem`, because with a plain closure Swift would store the length of this file's path in the
        // helper. The built helper would then depend on the folder it was built in.
        queue.sync(execute: DispatchWorkItem { [self] in
            work { lease.recover() }
            wake.recover()
            if leaving != nil { lookForApp(in: 0) }
        })
        guard listening else { return }
        xpc_connection_set_target_queue(listener, queue)
        xpc_connection_set_event_handler(listener) { [weak self] event in
            if xpc_get_type(event) == XPC_TYPE_CONNECTION { self?.accept(event) }
        }
        xpc_connection_activate(listener)
    }

    /// Call on `queue` when the helper is being stopped. Returns false if normal sleep couldn't be turned back on.
    func stop() -> Bool {
        watchdog(true)
        let isRestored = lease.dropAll()
        wake.stop()
        return isRestored
    }

    private func accept(_ peer: xpc_connection_t) {
        let allowed = rules.requirement().map { xpc_connection_set_peer_code_signing_requirement(peer, $0) == 0 } ?? false
        xpc_connection_set_target_queue(peer, queue)
        // The handler keeps `peer` alive until it is cancelled, so its ObjectIdentifier stays unique.
        xpc_connection_set_event_handler(peer) { [weak self] event in
            if allowed { self?.receive(event, from: peer) }
        }
        xpc_connection_activate(peer)
        if !allowed { xpc_connection_cancel(peer) }
    }

    private func receive(_ event: xpc_object_t, from peer: xpc_connection_t) {
        let holder = ObjectIdentifier(peer)
        guard xpc_get_type(event) == XPC_TYPE_DICTIONARY else {
            // An error, usually because Yawn quit, crashed or closed the connection. Everything that was asked for over
            // this connection ends.
            yawns.remove(holder)
            keeper.lost(holder)
            wake.lost(holder)
            work { lease.lost(holder) }
            xpc_connection_cancel(peer)
            return
        }
        guard rules.allows(event), let value = xpc_dictionary_get_value(event, HelperWire.request), xpc_get_type(value) == XPC_TYPE_UINT64,
              let op = HelperOp(rawValue: xpc_uint64_get_value(value)),
              let connection = op == .keepConnection ? Self.connection(in: event) : .some(nil),
              let time = op == .setWake ? Self.time(in: event) : .some(nil),
              let reply = xpc_dictionary_create_reply(event) else {
            xpc_connection_cancel(peer)
            return
        }
        yawns.insert(holder)
        wasMissing = false
        let answer = { @Sendable (ok: Bool, mayAsk: Bool) in
            xpc_dictionary_set_bool(reply, HelperWire.answer, ok)
            xpc_dictionary_set_bool(reply, HelperWire.answerNotOnScreen, !mayAsk)
            xpc_dictionary_set_uint64(reply, HelperWire.answerVersion, HelperWire.version)
            xpc_connection_send_message(peer, reply)
        }
        work {
            let isAtTheMac = isAtTheMac(peer), mayAsk = op == .release || isAtTheMac
            // This Yawn's user is no longer on screen, so it may no longer ask for sleep. Its hold ends as if its
            // connection was lost, and `Lease` puts the Mac to sleep if the lid is closed.
            if !isAtTheMac, op != .keepConnection { lease.lost(holder) }
            switch op {
            case .release: answer(lease.release(holder), true)
            case .hold: answer(mayAsk && lease.hold(holder, until: Self.heatLimit(in: event)), mayAsk)
            case .sleepNow: answer(mayAsk && lease.sleepNow(holder), mayAsk)
            case .allowSleep: answer(mayAsk && lease.allowSleep(), mayAsk)
            // Ending an earlier request is always allowed, even if its user is no longer on screen.
            case .keepConnection where mayAsk || connection == nil:
                keeper.keep(connection, for: holder, process: xpc_connection_get_pid(peer)) { answer($0, true) }
            case .setWake where mayAsk || time == nil: wake.set(time, for: holder) { answer($0, true) }
            // This Yawn's user is no longer on screen, so the wake that it planned earlier is cancelled too.
            case .setWake: wake.set(nil, for: holder) { _ in answer(false, false) }
            case .keepConnection: answer(false, false)
            }
        }
    }

    /// Returns `.some(nil)` if the message names no connection, and nil if it is malformed: anything but three numbers
    /// in their ranges.
    private static func connection(in message: xpc_object_t) -> ConnectionEnds?? {
        let values = [HelperWire.mac, HelperWire.macPort, HelperWire.server].map { xpc_dictionary_get_value(message, $0) }
        if values.allSatisfy({ $0 == nil }) { return .some(nil) }
        let numbers = values.compactMap { $0 }.filter { xpc_get_type($0) == XPC_TYPE_UINT64 }.map(xpc_uint64_get_value)
        guard numbers.count == 3, let mac = UInt32(exactly: numbers[0]), let port = UInt16(exactly: numbers[1]),
              let server = UInt32(exactly: numbers[2]) else { return nil }
        return ConnectionEnds(mac: mac, macPort: port, server: server)
    }

    private static func heatLimit(in message: xpc_object_t) -> Danger.Heat {
        guard let value = xpc_dictionary_get_value(message, HelperWire.heat), xpc_get_type(value) == XPC_TYPE_UINT64 else { return .hot }
        return HeatLimit(rawValue: xpc_uint64_get_value(value)) == .veryHot ? .veryHot : .hot
    }

    /// Returns `.some(nil)` if the message names no time, and nil if the time isn't a number.
    private static func time(in message: xpc_object_t) -> UInt64?? {
        guard let value = xpc_dictionary_get_value(message, HelperWire.time) else { return .some(nil) }
        guard xpc_get_type(value) == XPC_TYPE_UINT64 else { return nil }
        return xpc_uint64_get_value(value)
    }

    private func isAtTheMac(_ peer: xpc_connection_t) -> Bool {
        guard let user = rules.consoleUser(), user != 0 else { return false }
        return xpc_connection_get_euid(peer) == user
    }

    private func work(_ body: () -> Void) {
        watchdog(true)
        body()
        guard lease.needsTicks else { return watchdog(false) }
        watchdog(true)
        guard !tickPlanned else { return }
        tickPlanned = true
        queue.asyncAfter(deadline: .now() + tickEvery) { [weak self] in
            guard let self else { return }
            tickPlanned = false
            work { self.lease.tick() }
        }
    }

    // MARK: Yawn in the Trash

    /// Time asleep doesn't count towards the delay.
    private func lookForApp(in seconds: Double) {
        queue.asyncAfter(deadline: .now() + seconds) { [weak self] in self?.lookForApp() }
    }

    func lookForApp() {
        guard let leaving else { return }
        var left = false
        work {
            // If Yawn is connected, it isn't gone, even if its file was moved or deleted.
            let isMissing = yawns.isEmpty && leaving.appIsMissing()
            // The helper only removes itself once it is confirmed that Yawn no longer keeps normal sleep off.
            if isMissing, wasMissing, lease.dropAll() { left = leaving.leave() }
            wasMissing = isMissing
        }
        if !left { lookForApp(in: leaving.lookEvery) }
    }
}
