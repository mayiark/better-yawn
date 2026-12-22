// The part of the lid test that watches this Mac. run.mjs builds it, starts it and reads its lines.
//
//   recorder watch                       writes what happens until its input is closed
//   recorder displays                    one fresh reading of the displays
//   recorder keychain-add | keychain-read | keychain-remove    a dummy item, only with --keychain
//
// It only reads. It shows no window, changes no settings and never keeps the Mac awake or delays its sleep.
import AppKit
import IOKit
import Security

let powerRoot = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
func rootValue(_ key: String) -> Bool? {
    IORegistryEntryCreateCFProperty(powerRoot, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Bool
}
func lidIsClosed() -> Bool { rootValue("AppleClamshellState") ?? false }
func sleepIsBlocked() -> Bool { rootValue("SleepDisabled") ?? false }
/// Reads this one value and nothing else, because the same list also holds the user's name.
func isLocked() -> Bool {
    (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false
}

/// Seconds this Mac has been awake. Stands still during sleep.
func uptime() -> Double { Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9 }
/// Seconds this Mac has slept since it started up.
func timeAsleep() -> Double { Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1e9 - uptime() }

let printing = NSLock()
func write(_ kind: String, _ values: [String: Any] = [:]) {
    var line = values
    line["k"] = kind
    line["t"] = Int(Date().timeIntervalSince1970 * 1000)
    guard var data = try? JSONSerialization.data(withJSONObject: line, options: .sortedKeys) else { return }
    data.append(10)
    printing.withLock { FileHandle.standardOutput.write(data) }
}
func rounded(_ seconds: Double) -> Double { (seconds * 1000).rounded() / 1000 }

/// The same calls Yawn uses, plus the "online" list. No names or serial numbers.
func readDisplays() -> [[String: Any]] {
    func list(_ call: (UInt32, UnsafeMutablePointer<CGDirectDisplayID>?, UnsafeMutablePointer<UInt32>?) -> CGError) -> [CGDirectDisplayID] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16), count: UInt32 = 0
        return call(16, &ids, &count) == .success ? Array(ids.prefix(Int(count))) : []
    }
    let online = list(CGGetOnlineDisplayList), active = list(CGGetActiveDisplayList)
    return (online + active.filter { !online.contains($0) }).map { id in
        let size = CGDisplayScreenSize(id)
        return ["online": online.contains(id), "active": active.contains(id), "builtIn": CGDisplayIsBuiltin(id) != 0,
                "asleep": CGDisplayIsAsleep(id) != 0, "vendor": Int(CGDisplayVendorNumber(id)),
                "width": CGDisplayPixelsWide(id), "height": CGDisplayPixelsHigh(id),
                "mm": [Int(size.width), Int(size.height)]]
    }
}

final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var worst: [String: Double] = [:]
    private var lastMain = uptime()
    private let messages = DispatchQueue(label: "lid-messages", qos: .userInitiated)
    private let displays = DispatchQueue(label: "displays", qos: .userInitiated)
    private var port: IONotificationPortRef?
    private var notice: io_object_t = 0
    private var timer: DispatchSourceTimer?
    private var activity: NSObjectProtocol?

    func start() {
        // Yawn does the same while it holds the Mac awake. It keeps timers on time and does not stop sleep.
        activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Lid test")

        // The same lid messages Yawn listens to.
        port = IONotificationPortCreate(kIOMainPortDefault)
        IONotificationPortSetDispatchQueue(port, messages)
        IOServiceAddInterestNotification(port, powerRoot, kIOGeneralInterest, { _, _, type, _ in
            write("message", ["type": String(type, radix: 16), "closed": lidIsClosed()])
        }, nil, &notice)
        CGDisplayRegisterReconfigurationCallback({ _, flags, me in
            guard !flags.contains(.beginConfigurationFlag), let me else { return }
            Unmanaged<Recorder>.fromOpaque(me).takeUnretainedValue().snapshot("changed")
        }, Unmanaged.passUnretained(self).toOpaque())

        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
        timer.schedule(deadline: .now(), repeating: 0.5, leeway: .milliseconds(10))
        timer.setEventHandler { [self] in
            let now = uptime()
            let gap = lock.withLock { let gap = now - lastMain; lastMain = now; return gap }
            late("main", gap - 0.5)
        }
        timer.resume()
        self.timer = timer

        // A copy of how Yawn renews its hold: every 8 s, on the main actor.
        Task { @MainActor in
            while true {
                let began = uptime(), slept = timeAsleep()
                try? await Task.sleep(for: .seconds(8), tolerance: .seconds(0.5), clock: .continuous)
                if timeAsleep() - slept < 0.5 { late("renewal", uptime() - began - 8) }
            }
        }

        let watcher = Thread { self.watch() }
        watcher.qualityOfService = .userInteractive
        watcher.start()
    }

    private func late(_ name: String, _ seconds: Double) {
        lock.withLock { worst[name] = max(worst[name] ?? 0, seconds) }
        if seconds > 1 { write("late", ["timer": name, "seconds": rounded(seconds)]) }
    }

    private func snapshot(_ why: String) {
        displays.async { write("displays", ["why": why, "closed": lidIsClosed(), "list": readDisplays()]) }
    }

    /// Looks at the real state ten times a second, without waiting for any message.
    private func watch() {
        var closed = lidIsClosed(), blocked = sleepIsBlocked(), locked = isLocked()
        write("lid", ["closed": closed, "first": true])
        write("block", ["on": blocked])
        write("locked", ["on": locked])
        snapshot("start")
        var tick = 0, busyUntil = uptime() + 3
        var before = uptime(), asleep = timeAsleep(), wall = Date()
        while true {
            usleep(100_000)
            tick += 1
            let now = uptime(), asleepNow = timeAsleep()
            late("background", now - before - 0.1)
            if asleepNow - asleep > 0.5 {
                write("slept", ["from": Int(wall.timeIntervalSince1970 * 1000), "seconds": rounded(asleepNow - asleep)])
                busyUntil = now + 15
            }
            (before, asleep, wall) = (now, asleepNow, Date())
            if lidIsClosed() != closed {
                closed.toggle()
                write("lid", ["closed": closed])
                snapshot("lid")
                busyUntil = now + 15
            }
            if sleepIsBlocked() != blocked { blocked.toggle(); write("block", ["on": blocked]) }
            if tick % 10 == 0 {
                if isLocked() != locked { locked.toggle(); write("locked", ["on": locked]) }
                if now < busyUntil || tick % 100 == 0 { snapshot("regular") }
            }
            if tick % 50 == 0 {
                let line = lock.withLock {
                    // A main thread that is stuck right now has not reported anything yet.
                    worst["main"] = max(worst["main"] ?? 0, uptime() - lastMain - 0.5)
                    defer { worst = [:] }
                    return worst.mapValues { rounded($0) }
                }
                write("timers", line)
            }
        }
    }
}

/// Dummy item in the normal login keychain. Every question to the user is switched off, so it fails instead of asking.
func keychain(_ action: String) -> Int32 {
    SecKeychainSetUserInteractionAllowed(false)
    let item: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: "yawn-lid-test", kSecAttrAccount: "yawn-lid-test"]
    let secret = Data("pretend".utf8)
    switch action {
    case "keychain-add":
        SecItemDelete(item as CFDictionary)
        return SecItemAdd(item.merging([kSecValueData: secret]) { $1 } as CFDictionary, nil)
    case "keychain-read":
        var found: CFTypeRef?
        let result = SecItemCopyMatching(item.merging([kSecReturnData: true]) { $1 } as CFDictionary, &found)
        return result == errSecSuccess && found as? Data != secret ? errSecDecode : result
    default:
        let result = SecItemDelete(item as CFDictionary)
        return result == errSecItemNotFound ? errSecSuccess : result
    }
}

switch CommandLine.arguments.dropFirst().first ?? "" {
case "watch":
    // Ends when run.mjs ends, even if that crashed.
    Thread { while !FileHandle.standardInput.availableData.isEmpty {}; exit(0) }.start()
    // Yawn is a menu bar app too: no window and no Dock icon.
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let recorder = Recorder()
    recorder.start()
    withExtendedLifetime(recorder) { app.run() }
case "displays":
    write("displays", ["why": "fresh", "closed": lidIsClosed(), "list": readDisplays()])
case let action where action.hasPrefix("keychain-"):
    let result = keychain(action)
    write("keychain", ["code": Int(result)])
    exit(result == errSecSuccess ? 0 : 1)
default:
    exit(2)
}
