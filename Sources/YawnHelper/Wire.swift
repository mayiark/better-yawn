// Everything the app can say to the root helper: the number of a `HelperOp`. `hold` also has a heat limit,
// `keepConnection` the two ends of a connection and `setWake` a time, all as plain numbers. The helper answers with
// true or false and its version.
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
    /// True beside a "no" if the only reason is that the sender isn't the user on screen. Helpers before version 2
    /// never send this.
    static let answerNotOnScreen = "away"
    static let answerVersion = "v"
    /// Only with `keepConnection`: all three, or none.
    static let mac = "mac", macPort = "port", server = "server"
    /// Only with `setWake`: seconds since 1970.
    static let time = "at"
    /// Only with `hold`: a `HeatLimit`. Anything else counts as `hot`, and so does a hold without one.
    static let heat = "heat"
}

/// How hot the Mac may get while it is held awake. At `veryHot` the helper always ends the hold, whatever the user
/// chose.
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
    /// Keep this connection of Yawn's alive while the Mac sleeps, in place of the previous one. Without a connection,
    /// only the previous request ends. Helpers before version 3 close the XPC connection when they get this, which
    /// would end a hold. So never send it over the connection that `hold` uses.
    case keepConnection = 3
    /// Wake the Mac at this time, in place of the time set before. Without a time, the planned wake is cancelled. It is
    /// also cancelled when this connection closes. Helpers before version 5 close the connection when they get this, so
    /// never send it over the connection that `hold` uses.
    case setWake = 4
    /// Turn normal sleep back on, no matter which app turned it off. Only sent if the user asked for exactly that. If
    /// the Mac is being held awake, normal sleep comes back when that ends. Helpers before version 5 close the
    /// connection when they get this, so never send it over the connection that `hold` uses.
    case allowSleep = 5
}

/// An IPv4 connection from this Mac. The far port is always 443, so it is never sent.
struct ConnectionEnds: Equatable, Sendable {
    static let serverPort: UInt16 = 443
    /// 1.2.3.4 is 0x01020304.
    var mac: UInt32
    var macPort: UInt16
    var server: UInt32

    /// True if the port isn't 0 and both addresses are ordinary ones: not empty, loopback, multicast or reserved.
    var isOrdinary: Bool {
        macPort != 0 && [mac, server].allSatisfy { 1...223 ~= $0 >> 24 && $0 >> 24 != 127 }
    }
}
