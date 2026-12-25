import Foundation
import IOKit
import IOKit.ps
import IOKit.pwr_mgt
import Security
import SystemConfiguration
import XPC
import notify

/// The real Mac. Nothing here takes input from the app.
struct SystemPower: PowerControl {
    /// The marker file's path, in a folder only root can change.
    let marker: String

    func hasMarker() -> Bool {
        var info = stat()
        return lstat(marker, &info) == 0 || errno != ENOENT
    }

    func setMarker(_ present: Bool) -> Bool {
        guard present else { return unlink(marker) == 0 || errno == ENOENT }
        let file = open(marker, O_WRONLY | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o644)
        guard file >= 0 else { return false }
        defer { close(file) }
        return fcntl(file, F_FULLFSYNC) == 0   // must survive a power cut, like the setting itself
    }

    func danger() -> Danger { Danger(battery: Self.battery(), heat: Self.heat()) }

    private static func battery() -> Danger.Battery {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return .unreadable }
        let all = sources.map { IOPSGetPowerSourceDescription(info, $0)?.takeUnretainedValue() as? [String: Any] ?? [:] }
        // Only a Mac without a lid can really have no battery. On a MacBook, a missing one counts as unreadable.
        return battery(in: all, hasLid: rootDomain(kAppleClamshellStateKey) != nil)
    }

    static func battery(in sources: [[String: Any]], hasLid: Bool) -> Danger.Battery {
        guard let battery = sources.first(where: { $0[kIOPSTypeKey] as? String == kIOPSInternalBatteryType }) else {
            // A desktop Mac with a UPS on USB lists only the UPS, which isn't the Mac's own battery.
            return hasLid || !sources.allSatisfy { $0[kIOPSTypeKey] as? String == kIOPSUPSType } ? .unreadable : .none
        }
        guard let charge = battery[kIOPSCurrentCapacityKey] as? Int, charge >= 0,
              let full = battery[kIOPSMaxCapacityKey] as? Int, full > 0 else { return .unreadable }
        return .percent(charge * 100 / full)
    }

    /// `ProcessInfo.thermalState` can't say "unknown", so this reads the system notification behind it.
    private static let heatNotice: Int32? = {
        var token: Int32 = 0
        return notify_register_check("com.apple.system.thermalpressurelevel", &token) == NOTIFY_STATUS_OK ? token : nil
    }()

    private static func heat() -> Danger.Heat? {
        var level: UInt64 = 0
        guard let heatNotice, notify_get_state(heatNotice, &level) == NOTIFY_STATUS_OK else { return nil }
        return heat(level: level)
    }

    /// Levels from Apple's OSThermalNotification.h: 0 nominal, 1 moderate, 2 heavy, 3 trapping, 4 sleeping.
    /// The app sees 3 as `serious` and 4 as `critical`.
    static func heat(level: UInt64) -> Danger.Heat { level >= 4 ? .veryHot : level == 3 ? .hot : .fine }

    func isSleepDisabled() -> Bool? { Self.rootDomain("SleepDisabled") as? Bool }

    func lidIsClosed() -> Bool? { Self.rootDomain(kAppleClamshellStateKey) as? Bool }

    /// Both values come from the kernel, so this also works when nobody is logged in. The second one already covers an
    /// external display: macOS sets it to No while closing the lid wouldn't cause sleep.
    func shouldSleepWithLid() -> Bool {
        Self.shouldSleep(lidIsClosed: lidIsClosed(),
                         lidCausesSleep: Self.rootDomain(kAppleClamshellCausesSleepKey) as? Bool)
    }

    static func shouldSleep(lidIsClosed: Bool?, lidCausesSleep: Bool?) -> Bool { lidIsClosed == true && lidCausesSleep == true }

    private static func rootDomain(_ key: String) -> Any? {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != 0 else { return nil }
        defer { IOObjectRelease(root) }
        return IORegistryEntryCreateCFProperty(root, key as CFString, nil, 0)?.takeRetainedValue()
    }

    /// `disablesleep` has no public call and isn't in pmset's manual, so the result is always read back.
    func setSleepDisabled(_ disabled: Bool) -> Bool {
        guard runTool("/usr/bin/pmset", ["-a", "disablesleep", disabled ? "1" : "0"], limit: 3) else { return false }
        for _ in 0..<20 {
            // If macOS ever stops showing the setting, trust pmset when turning it off, but never when turning it on.
            if (isSleepDisabled() ?? false) == disabled { return true }
            usleep(50_000)
        }
        return false
    }

    /// Apple's documented call for this. It allows root or the console user.
    func sleepNow() -> Bool {
        let port = IOPMFindPowerManagement(mach_port_t(MACH_PORT_NULL))
        guard port != 0 else { return false }
        defer { IOServiceClose(port) }
        // The kernel may need a moment to notice that sleep is allowed again.
        for _ in 0..<10 {
            if IOPMSleepSystem(port) == kIOReturnSuccess { return true }
            usleep(50_000)
        }
        return false
    }
}

/// Runs one of macOS's own tools with an empty environment, and kills it if it takes longer than `limit` seconds.
func runTool(_ path: String, _ arguments: [String], limit: Double) -> Bool {
    var argv = ([path] + arguments).map { strdup($0) } + [nil]
    defer { argv.forEach { free($0) } }
    var environment: [UnsafeMutablePointer<CChar>?] = [nil]
    var pid: pid_t = 0
    guard posix_spawn(&pid, path, nil, nil, &argv, &environment) == 0 else { return false }
    var status: Int32 = 0
    let deadline = steadySeconds() + limit
    while true {
        let done = waitpid(pid, &status, WNOHANG)
        if done == pid { return status == 0 }
        if done == -1 && errno != EINTR { return false }
        if steadySeconds() > deadline { break }
        usleep(10_000)
    }
    kill(pid, SIGKILL)
    waitpid(pid, &status, 0)
    return false
}

/// Seconds that keep counting during sleep and ignore clock changes.
func steadySeconds() -> Double { Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1e9 }

/// Whether this process runs from the place only root can write to, and not from inside the app.
func isInstalledHelper() -> Bool {
    var me: SecCode?
    return SecCodeCopySelf([], &me) == errSecSuccess && me.flatMap(codePath) == RootFiles().helper
}

extension CallerRules {
    /// Yawn has no Apple certificate, and its hash changes with every update. So this only checks the app's identifier
    /// and place. A program that can replace /Applications/Yawn.app would pass too.
    static let real = CallerRules(
        requirement: { "identifier \"\(HelperWire.appIdentifier)\"" },
        consoleUser: { currentConsoleUser() },
        allows: { isSender(of: $0, at: HelperWire.appPath) })
}

/// macOS itself attaches the sender to each message, so this can't be faked or confused by a reused process number.
func isSender(of message: xpc_object_t, at path: String) -> Bool {
    var sender: SecCode?
    guard SecCodeCreateWithXPCMessage(message, [], &sender) == errSecSuccess, let sender else { return false }
    return codePath(sender) == path
}

private func codePath(_ code: SecCode) -> String? {
    var file: SecStaticCode?, path: CFURL?
    guard SecCodeCopyStaticCode(code, [], &file) == errSecSuccess, let file,
          SecCodeCopyPath(file, [], &path) == errSecSuccess else { return nil }
    return (path as URL?)?.path
}

private func currentConsoleUser() -> uid_t? {
    var uid: uid_t = 0
    return SCDynamicStoreCopyConsoleUser(nil, &uid, nil) == nil ? nil : uid
}
