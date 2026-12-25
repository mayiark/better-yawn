import Darwin
import Dispatch

/// Lets the installed helper take itself off the Mac after Yawn was dragged to the Trash. Tests use a fake.
struct Leaving: Sendable {
    /// Seconds between two checks. Yawn has to be missing twice in a row, because an update also removes it for a few
    /// seconds. Time asleep doesn't count.
    var lookEvery = 600.0

    /// True only if Yawn.app is certainly gone from its place.
    var appIsMissing: @Sendable () -> Bool
    /// Deletes the helper's own files and has launchd unload it. Only called once normal sleep is confirmed back.
    var leave: @Sendable () -> Bool

    /// True only if macOS says that the app doesn't exist and its folder does. Any other error proves nothing.
    static func isMissing(_ app: String) -> Bool {
        var info = stat()
        let folder = app.split(separator: "/").dropLast().map { "/" + $0 }.joined()
        guard lstat(folder, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return false }
        return lstat(app, &info) != 0 && errno == ENOENT
    }
}

extension RootFiles {
    /// Deletes the two files `AdminInstaller` put there. False if their folders aren't safe or if a file couldn't be
    /// deleted.
    func deleteHelper() -> Bool {
        guard foldersAreIntact() else { return false }
        // `unlink` never follows a link. The helper itself goes last: after a crash in between, launchd can still
        // restart it, and it then finishes the job.
        return [plist, helper].allSatisfy { unlink($0) == 0 || errno == ENOENT }
    }
}

extension Leaving {
    /// launchd ends this process while unloading it, so nothing here waits for the command. If launchd refuses, the
    /// helper stays idle until the Mac restarts. After that it doesn't start again, because its files are gone.
    static let real = Leaving(appIsMissing: { isMissing(HelperWire.appPath) }, leave: {
        guard RootFiles().deleteHelper() else { return false }
        DispatchQueue.global().async { _ = runTool("/bin/launchctl", ["bootout", "system/" + HelperWire.installedLabel], limit: 20) }
        return true
    })
}
