import Darwin
import Dispatch

/// Lets the installed helper take itself off the Mac after Yawn was dragged to the Trash. Tests use a fake.
struct Leaving: Sendable {
    /// Yawn has to be missing twice in a row. An update replaces it within seconds, and the time in between only runs
    /// while the Mac is awake.
    var lookEvery = 600.0

    /// Only true if there is surely nothing at Yawn's place.
    var appIsMissing: @Sendable () -> Bool
    /// Deletes the helper's own files and has launchd unload it. Only called once normal sleep is confirmed back.
    var leave: @Sendable () -> Bool

    /// Any other error than "doesn't exist", or a missing Applications folder, says nothing about Yawn.
    static func isMissing(_ app: String) -> Bool {
        var info = stat()
        let folder = app.split(separator: "/").dropLast().map { "/" + $0 }.joined()
        guard lstat(folder, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return false }
        return lstat(app, &info) != 0 && errno == ENOENT
    }
}

extension RootFiles {
    /// Deletes the two files `AdminInstaller` put there. False if anything is wrong with their folders or if one stays.
    func deleteHelper() -> Bool {
        guard foldersAreIntact() else { return false }
        // Never follows a link. The order means a crash in between is made good after the restart.
        return [plist, helper].allSatisfy { unlink($0) == 0 || errno == ENOENT }
    }
}

extension Leaving {
    /// launchd ends this process as part of unloading it, so nothing may wait for that. If launchd refuses, the helper
    /// stays idle until the Mac restarts, and without its files it doesn't come back.
    static let real = Leaving(appIsMissing: { isMissing(HelperWire.appPath) }, leave: {
        guard RootFiles().deleteHelper() else { return false }
        DispatchQueue.global().async { _ = runTool("/bin/launchctl", ["bootout", "system/" + HelperWire.installedLabel], limit: 20) }
        return true
    })
}
