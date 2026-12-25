import AppKit
import Security

/// Makes sure that each user runs only one Yawn. macOS releases the lock when the app ends, however it ends.
final class InstanceLock {
    private let file: Int32

    enum Problem: Error { case alreadyRunning, noLock }

    init(folder: URL) throws(Problem) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        file = Darwin.open(folder.appending(path: "running.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw .noLock }
        guard flock(file, LOCK_EX | LOCK_NB) == 0 else {
            throw errno == EWOULDBLOCK ? .alreadyRunning : .noLock
        }
    }

    @MainActor static func showProblem(folder: URL) {
        let sorry = NSAlert()
        sorry.messageText = "Yawn can't open"
        sorry.informativeText = "It can't save files in \((folder.path as NSString).abbreviatingWithTildeInPath). "
            + "Make sure your disk isn't full and you can change that folder, then open Yawn again."
        NSApp.activate()
        sorry.runModal()
    }

    /// Also runs when `init` throws, so nothing else may close the file.
    deinit { if file >= 0 { close(file) } }
}

/// The helper only works for /Applications/Yawn.app, so Yawn offers to put itself there.
enum MoveToApplications {
    static let home = URL(filePath: "/Applications/Yawn.app")

    static func isNeeded(bundlePath: String) -> Bool { bundlePath != home.path }

    /// What is in the way of the copy.
    enum Existing: Equatable {
        case nothing, sameOrOlder, newer(String), differentApp
        /// Exactly the same Yawn. The user may have opened an old download, although they meant to open a new one.
        case same(String)
    }
    struct DifferentApp: Error {}

    static func existing(at target: URL, comparedTo app: URL) -> Existing {
        var file = stat()
        guard lstat(target.path, &file) == 0 else { return .nothing }
        guard file.st_mode & S_IFMT == S_IFDIR, let old = info(target), old["CFBundleIdentifier"] as? String == Launch.bundleID
        else { return .differentApp }
        let new = info(app) ?? [:]
        for key in ["CFBundleShortVersionString", "CFBundleVersion"] {
            let there = old[key] as? String ?? "", here = new[key] as? String ?? ""
            switch there.compare(here, options: .numeric) {
            case .orderedDescending: return .newer(old["CFBundleShortVersionString"] as? String ?? there)
            case .orderedAscending: return .sameOrOlder
            case .orderedSame: continue
            }
        }
        let programs = [target, app].map { try? Data(contentsOf: $0.appending(path: "Contents/MacOS/Yawn")) }
        return programs[0] != nil && programs[0] == programs[1] ? .same(old["CFBundleShortVersionString"] as? String ?? "") : .sameOrOlder
    }

    /// Read from the file each time, because `Bundle` remembers old answers.
    static func info(_ app: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: app.appending(path: "Contents/Info.plist")) else { return nil }
        return try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
    }

    /// The copy loses its download mark, so macOS doesn't ask about it again. The user should know that before saying yes.
    static let explanation = "It can only keep your Mac awake from there. Because you have already opened Yawn, macOS "
        + "won't ask you again before it opens the moved copy."

    static func text(_ existing: Existing) -> String {
        switch existing {
        case .same(let version): "Applications already has Yawn \(version).\n\n" + explanation
        case .newer(let version): "Applications already has Yawn \(version). This copy is older.\n\n" + explanation
        case .nothing, .sameOrOlder, .differentApp: explanation
        }
    }

    /// True if a copy in /Applications was opened and this one should quit. The download itself is left alone.
    @MainActor static func offer() async -> Bool {
        guard isNeeded(bundlePath: Bundle.main.bundlePath) else { return false }
        let question = NSAlert()
        question.messageText = "Move Yawn to Applications?"
        let existing = existing(at: home, comparedTo: Bundle.main.bundleURL)
        question.informativeText = text(existing)
        question.addButton(withTitle: "Move and Reopen")
        question.addButton(withTitle: "Not Now")
        switch existing {
        case .nothing, .same, .sameOrOlder: break
        case .newer:
            question.messageText = "Replace the newer Yawn in Applications?"
            question.buttons[0].title = "Replace and Reopen"
            question.buttons[0].keyEquivalent = ""      // not by pressing Return without reading
        case .differentApp:
            showDifferentApp()
            return false
        }
        NSApp.activate()
        guard question.runModal() == .alertFirstButtonReturn else { return false }
        do {
            await quitOthers()
            try copy(from: Bundle.main.bundleURL, to: home)
            let open = NSWorkspace.OpenConfiguration()
            open.createsNewApplicationInstance = true
            _ = try await NSWorkspace.shared.openApplication(at: home, configuration: open)
            return true
        } catch is DifferentApp {
            showDifferentApp()
            return false
        } catch {
            let sorry = NSAlert()
            sorry.messageText = "Yawn couldn't move itself"
            sorry.informativeText = "Drag it to your Applications folder in Finder, then open it there."
            sorry.runModal()
            return false
        }
    }

    @MainActor private static func showDifferentApp() {
        let sorry = NSAlert()
        sorry.messageText = "Another app in Applications is called Yawn"
        sorry.informativeText = "Rename or move that app, then open this one again."
        NSApp.activate()
        sorry.runModal()
    }

    /// Asks other copies to quit, which gives sleep back first, and waits up to 22 s for them.
    @MainActor private static func quitOthers() async {
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: Launch.bundleID).filter { $0 != .current }
        others.forEach { $0.terminate() }
        for _ in 0..<110 where others.contains(where: { !$0.isTerminated }) { try? await Task.sleep(for: .milliseconds(200)) }
    }

    /// Copies beside the target first, so a failure never leaves half an app. Never replaces a different app.
    static func copy(from app: URL, to target: URL) throws {
        let files = FileManager.default
        let fresh = target.deletingLastPathComponent().appending(path: ".Yawn-\(UUID().uuidString).app")
        defer { try? files.removeItem(at: fresh) }
        try files.copyItem(at: app, to: fresh)
        // The user has already allowed this exact app. With the download mark still on it, macOS would run the copy
        // from a hidden temporary place instead of /Applications.
        let inside = files.enumerator(atPath: fresh.path)?.compactMap { $0 as? String } ?? []
        for path in [fresh.path] + inside.map({ fresh.appending(path: $0).path }) {
            removexattr(path, "com.apple.quarantine", XATTR_NOFOLLOW)
        }
        switch existing(at: target, comparedTo: app) {
        case .nothing: try files.moveItem(at: fresh, to: target)
        case .same, .sameOrOlder, .newer: _ = try files.replaceItemAt(target, withItemAt: fresh)
        case .differentApp: throw DifferentApp()
        }
    }
}

/// Notices when another Yawn was put in this one's place. install.sh and Yawn's own updates first ask the Yawn of the user who
/// runs them to quit. They can't ask the one of another user who is logged in too.
struct OwnPlace {
    private let app: URL, program: UInt64?
    private let isWhole: (URL) -> Bool

    /// Make it when Yawn starts, while its own program is surely still there.
    init(_ app: URL = Bundle.main.bundleURL, isWhole: @escaping (URL) -> Bool = Self.isWhole) {
        self.app = app
        self.isWhole = isWhole
        program = Self.program(in: app)
    }

    /// False while nothing is there, or only a part of it.
    var hasAnotherYawn: Bool {
        guard let program, let now = Self.program(in: app), now != program else { return false }
        return MoveToApplications.info(app)?["CFBundleIdentifier"] as? String == Launch.bundleID && isWhole(app)
    }

    /// The number of the file on the disk. A new copy gets another one, even if it's the same version.
    private static func program(in app: URL) -> UInt64? {
        var file = stat()
        return lstat(app.appending(path: "Contents/MacOS/Yawn").path, &file) == 0 ? file.st_ino : nil
    }

    static func isWhole(_ app: URL) -> Bool {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code else { return false }
        return SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSCheckNestedCode), nil) == errSecSuccess
    }
}
