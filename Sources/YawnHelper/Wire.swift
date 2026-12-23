// Everything the app can say to the root helper: one number. Yawn's helper answers with true or false and its version.
// YawnPower uses this same file through a symbolic link, so both sides always agree.

enum HelperWire {
    /// Raise this when the helper changes. The app only asks for the password again if the running one is older.
    static let version: UInt64 = 3

    /// The launchd label, Mach service and file names of the copy that is installed with the user's password.
    static let installedLabel = "sh.starlit.yawn.roothelper"

    static let appIdentifier = "sh.starlit.yawn"
    static let appPath = "/Applications/Yawn.app"

    static let request = "op"
    static let answer = "ok"
    /// True beside a "no" that only means the sender isn't the user on screen. A helper before version 2 never says so.
    static let answerNotOnScreen = "away"
    static let answerVersion = "v"
}

enum HelperOp: UInt64, Sendable {
    /// Let the Mac sleep normally again.
    case release = 0
    /// Keep the Mac awake for `Lease.seconds`. Send it again to stay awake.
    case hold = 1
    /// Release, then put the Mac to sleep unless its lid is open.
    case sleepNow = 2
}
