import Darwin

/// Where the root-owned files live. Tests use a temporary folder and their own user as "root".
struct RootFiles: Sendable {
    var top = ""
    var owner: uid_t = 0

    var toolsFolder: String { top + "/Library/PrivilegedHelperTools" }
    var daemonsFolder: String { top + "/Library/LaunchDaemons" }
    var helper: String { toolsFolder + "/" + HelperWire.installedLabel }
    var plist: String { daemonsFolder + "/" + HelperWire.installedLabel + ".plist" }
    /// Exists only while Yawn itself has turned normal sleep off, so that a restarted helper knows it has to turn it
    /// back on.
    var marker: String { top + "/private/var/db/" + HelperWire.installedLabel + ".holding" }

    /// True if only root could have put the installed helper there, and only root can change it.
    func areIntact() -> Bool {
        foldersAreIntact() && [helper, plist].allSatisfy { isRootOnly($0, S_IFREG) }
    }

    func foldersAreIntact() -> Bool {
        [top + "/", top + "/Library", toolsFolder, daemonsFolder].allSatisfy { isRootOnly($0, S_IFDIR) }
    }

    /// Checks the path itself and not what it links to, so a symbolic link never passes. An access control list isn't
    /// allowed either.
    private func isRootOnly(_ path: String, _ type: mode_t) -> Bool {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == type, info.st_uid == owner,
              info.st_mode & (S_IWGRP | S_IWOTH) == 0 else { return false }
        guard let list = acl_get_link_np(path, ACL_TYPE_EXTENDED) else { return true }
        acl_free(UnsafeMutableRawPointer(list))
        return false
    }
}
