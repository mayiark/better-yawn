// Everything the app can say to the root helper: one number, and with `hold` also a level of heat, with `keepConnection` the
// two ends of a connection and with `setWake` a time, all as plain numbers. Yawn's helper answers with true or false and its
// version.
// YawnPower uses this same file through a symbolic link, so both sides always agree.

enum HelperWire {
    /// Raise this when the helper changes. The app only asks for the password again if the running one is older.
    static let version: UInt64 = 6

    /// The launchd label, Mach service and file names of the copy that is installed with the user's password.
    static let installedLabel = "sh.starlit.yawn.roothelper"

    static let appIdentifier = "sh.starlit.yawn"
    static let appPath = "/Applications/Yawn.app"

    static let request = "op"
    static let answer = "ok"
    /// True beside a "no" that only means the sender isn't the user on screen. A helper before version 2 never says so.
    static let answerNotOnScreen = "away"
    static let answerVersion = "v"
    /// Only with `keepConnection`: all three, or none.
    static let mac = "mac", macPort = "port", server = "server"
    /// Only with `setWake`: seconds since 1970.
    static let time = "at"
    /// Only with `hold`: a `HeatLimit`. Anything else counts as `hot`, and so does a hold without one.
    static let heat = "heat"
}

/// How hot the Mac may get while it is held awake. There is nothing above `veryHot`.
enum HeatLimit: UInt64, Sendable {
    case hot = 0, veryHot = 1
}

enum HelperOp: UInt64, Sendable {
    /// Let the Mac sleep normally again.
    case release = 0
    /// Keep the Mac awake for `Lease.seconds`. Send it again to stay awake.
    case hold = 1
    /// Release, then put the Mac to sleep unless its lid is open.
    case sleepNow = 2
    /// Keep this one connection of the asking Yawn alive while the Mac sleeps, in place of the one before. Without a
    /// connection it only lets go. A helper before version 3 hangs up on this, so it must not share a hold's connection.
    case keepConnection = 3
    /// Wake the Mac at this time, in place of the time before. Without a time it stays asleep. It ends with this connection
    /// to Yawn. A helper before version 5 hangs up on this, so it must not share a hold's connection either.
    case setWake = 4
    /// Turn off whatever keeps normal sleep off, whoever turned it off. Only after the user asked for exactly that. A Mac that
    /// is held awake now sleeps normally again once that ends. A helper before version 5 hangs up on this, so it must not
    /// share a hold's connection.
    case allowSleep = 5
}

/// An IPv4 connection from this Mac. The far port is always 443, so it is never sent.
struct ConnectionEnds: Equatable, Sendable {
    static let serverPort: UInt16 = 443
    /// 1.2.3.4 is 0x01020304.
    var mac: UInt32
    var macPort: UInt16
    var server: UInt32

    /// Neither end is empty, this Mac itself, multicast or reserved.
    var isOrdinary: Bool {
        macPort != 0 && [mac, server].allSatisfy { 1...223 ~= $0 >> 24 && $0 >> 24 != 127 }
    }
}
