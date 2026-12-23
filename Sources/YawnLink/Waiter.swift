import Foundation
import notify

/// Lets the connection's thread sleep until something happens, using almost no power.
final class Waiter {
    enum Readiness { case read, write }
    struct Event {
        var ready: [Int32] = []
        var networkChanged = false
    }

    private let queue = kqueue()
    private var networkFD: Int32 = -1, networkToken: Int32 = 0

    init(hearsNetwork: Bool = true) {
        // Ticks through sleep, so after a wake it is overdue and fires at once, even with the lid closed.
        // Asking macOS for sleep and wake notices instead would make it wait for our answer before sleeping.
        change(1, EVFILT_TIMER, EV_ADD, UInt32(NOTE_SECONDS) | UInt32(NOTE_MACH_CONTINUOUS_TIME) | UInt32(NOTE_LEEWAY), data: 60, leeway: 5)
        change(1, EVFILT_USER, EV_ADD | EV_CLEAR)
        if hearsNetwork, notify_register_file_descriptor(kNotifySCNetworkChange, &networkFD, 0, &networkToken) == NOTIFY_STATUS_OK {
            _ = fcntl(networkFD, F_SETFL, O_NONBLOCK)
            change(networkFD, EVFILT_READ, EV_ADD)
        }
    }

    deinit {
        if networkFD >= 0 { notify_cancel(networkToken) }
        close(queue)
    }

    /// Ends the current or next wait. Safe from any thread.
    func poke() { change(1, EVFILT_USER, 0, UInt32(NOTE_TRIGGER)) }

    /// `seconds` counts only time awake; nil waits for as long as it takes. News on `other` ends the wait too.
    func wait(for sockets: [Int32] = [], _ readiness: Readiness = .read, other: Int32? = nil, seconds: Double? = nil) -> Event {
        for fd in sockets { change(fd, readiness == .read ? EVFILT_READ : EVFILT_WRITE, EV_ADD | EV_ONESHOT) }
        if let other { change(other, EVFILT_READ, EV_ADD | EV_ONESHOT) }
        var limit = timespec()
        if let seconds = seconds.map({ max(0, $0) }) {
            limit = timespec(tv_sec: Int(seconds), tv_nsec: Int(seconds.truncatingRemainder(dividingBy: 1) * 1e9))
        }
        var found = [kevent64_s](repeating: kevent64_s(), count: 8)
        let count = withUnsafePointer(to: limit) { kevent64(queue, nil, 0, &found, 8, 0, seconds == nil ? nil : $0) }
        var event = Event()
        for one in found.prefix(Int(max(0, count))) where Int32(one.filter) != EVFILT_TIMER && Int32(one.filter) != EVFILT_USER {
            if Int32(one.ident) == networkFD {
                var tokens = [Int32](repeating: 0, count: 32)
                while Darwin.read(networkFD, &tokens, 128) > 0 {}
                event.networkChanged = true
            } else {
                event.ready.append(Int32(one.ident))
            }
        }
        return event
    }

    private func change(_ id: Int32, _ filter: Int32, _ flags: Int32, _ notes: UInt32 = 0, data: Int64 = 0, leeway: UInt64 = 0) {
        var one = kevent64_s(ident: UInt64(id), filter: Int16(filter), flags: UInt16(flags), fflags: notes, data: data, udata: 0, ext: (0, leeway))
        kevent64(queue, &one, 1, nil, 0, 0, nil)
    }
}

/// Time as the connection sees it. Tests replace `asleep` to pretend the Mac slept.
struct Clock: Sendable {
    /// False only in tests. Otherwise they fail now and then because the network of the Mac they run on really changed.
    var hearsNetwork = true
    /// Unix time. The only one that can jump.
    var now: @Sendable () -> Double = { Date().timeIntervalSince1970 }
    /// Seconds awake since the Mac started.
    var awake: @Sendable () -> Double = { Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9 }
    /// Seconds asleep since the Mac started.
    var asleep: @Sendable () -> Double = {
        let awake = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        return Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) - awake) / 1e9
    }
    /// Sleep included, unlike `awake`. Not affected by the clock being set.
    var uptime: Double { awake() + asleep() }
}
