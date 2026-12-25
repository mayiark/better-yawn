import Darwin
import Dispatch
import XPC

// Yawn's root helper, started by launchd. It can only hold the Mac awake for 15 s at a time, end that, put the Mac to
// sleep, keep one connection of Yawn's alive during sleep, have macOS wake the Mac once at a set time, turn normal
// sleep back on for the user, and remove itself once Yawn.app is gone.

func runHelper() -> Never {
    guard getuid() == 0, isInstalledHelper() else {
        fputs("YawnHelper is started by macOS, not by hand.\n", stderr)
        exit(1)
    }
    let label = HelperWire.installedLabel, queue = DispatchQueue(label: label)
    let server = HelperServer(
        listener: xpc_connection_create_mach_service(label, queue, UInt64(XPC_CONNECTION_MACH_SERVICE_LISTENER)),
        queue: queue,
        lease: Lease(power: SystemPower(marker: RootFiles().marker), now: steadySeconds),
        keeper: ConnectionKeeper(),
        wake: TimedWake(),
        leaving: .real,
        rules: .real,
        // If this process hangs while the Mac may be held awake, SIGALRM kills it. launchd then starts a new one,
        // which restores normal sleep before anything else.
        watchdog: { busy in alarm(busy ? 10 : 0) }
    )
    // launchd sends SIGTERM when the helper is replaced or removed, at shutdown, or when the user turns Yawn off in System Settings.
    signal(SIGTERM, SIG_IGN)
    let stopping = DispatchSource.makeSignalSource(signal: SIGTERM, queue: queue)
    stopping.setEventHandler { exit(server.stop() ? 0 : 1) }
    stopping.activate()

    // If anyone but root could have changed the installed files, only put sleep back and take no orders.
    server.start(listening: RootFiles().areIntact())
    withExtendedLifetime((server, stopping)) { dispatchMain() }
}

runHelper()
