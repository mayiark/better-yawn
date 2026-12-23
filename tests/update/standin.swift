import AppKit
import Sparkle

// A small app that updates itself with Yawn's own Updates.swift. It has no window, menu or Dock icon.
// The file "plan" beside it says what to do once a new version is ready. What happens is added to the file "log".

let folder = Bundle.main.bundleURL.deletingLastPathComponent()
let version = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
let plan = ((try? String(contentsOf: folder.appending(path: "plan"), encoding: .utf8)) ?? "").trimmingCharacters(in: .newlines)

@MainActor func log(_ words: String) {
    let file = folder.appending(path: "log")
    let old = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
    try? (old + "\(version) \(words)\n").write(to: file, atomically: true, encoding: .utf8)
}

extension SparkleUpdates {
    func updater(_ updater: SPUUpdater, willExtractUpdate item: SUAppcastItem) { if plan == "off early" { isOn = false; log("off") } }

    func updater(_ updater: SPUUpdater, didAbortWithError error: any Error) {
        var reasons: [String] = [], next: NSError? = error as NSError
        while let error = next { reasons.append("\(error.code) \(error.localizedDescription)"); next = error.userInfo[NSUnderlyingErrorKey] as? NSError }
        log("stopped: " + reasons.joined(separator: " | ").replacing("\n", with: " "))
    }
}

@MainActor final class Delegate: NSObject, NSApplicationDelegate {
    var updates: (any Updating)?
    var refusals = plan.hasPrefix("refuse once") ? 1 : 0

    func applicationDidFinishLaunching(_ notification: Notification) {
        log("started \(getpid())")
        updates = realUpdates()
        if updates == nil { log("no updates") }
        if plan == "off" { updates?.isOn = false }
        if plan.hasPrefix("off ") {       // long enough after switching off
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) { NSApp.terminate(nil) }
        }
        updates?.start { [self] install in
            log("ready")
            switch plan {
            case "refuse once":
                install()
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { install() }
            case "refuse once, then lose it":
                install()
                // Whatever the first try left behind has given up by then.
                DispatchQueue.main.asyncAfter(deadline: .now() + 14) { [self] in updates?.forget(); install() }
            case "lose it":
                updates?.forget()
                install()
            case "off, then on":
                updates?.isOn = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [self] in updates?.isOn = true; log("on") }
            case "off late":
                updates?.isOn = false
                log("off")
            case "quit": NSApp.terminate(nil)
            case "remove":      // like Yawn: first its files, then the app, then quit
                updates?.forget()
                try? FileManager.default.moveItem(at: Bundle.main.bundleURL, to: folder.appending(path: "trash.app"))
                NSApp.terminate(nil)
            default: break
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) { exit(0) }    // never stay behind
    }

    /// Someone opened it while it was running.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool { log("opened twice"); return false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        log(refusals > 0 ? "refused to quit" : "quits")
        refusals -= 1
        return refusals >= 0 ? .terminateCancel : .terminateNow
    }
}

let delegate = Delegate()
NSApplication.shared.setActivationPolicy(.prohibited)
NSApplication.shared.delegate = delegate
NSApplication.shared.run()
