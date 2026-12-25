import Foundation

/// When Claude Code continues by itself, in all chats together.
struct Plans: Equatable {
    /// The Mac wakes this many seconds before a planned run. Claude Code starts a loop within a second
    /// of its time. After a usage limit resets, it continues within 2 minutes, but not by itself if the
    /// Mac was in a long sleep at that moment.
    static let ahead = 60.0
    /// If the next run is this many seconds away or less, the Mac stays awake, because sleeping isn't worth it.
    static let near = 600.0
    /// If a run hasn't started this many seconds after its time, Yawn stops waiting. Probably the user
    /// cancelled it, and Claude Code doesn't say so. It is this long because of the Claude app: if macOS doesn't tell
    /// the app that a closed Mac woke, the app continues after a usage limit only once it has run for 5 minutes.
    static let late = 420.0

    private let times: [Date]
    init(_ times: [Date] = []) { self.times = times.sorted() }

    var isEmpty: Bool { times.isEmpty }
    /// The next run. A run that is late still counts for a few minutes.
    func next(at now: Date) -> Date? { times.first { now < $0 + Self.late } }
    /// Whether the Mac should be awake now for the next run.
    func needMac(at now: Date) -> Bool { next(at: now).map { $0 - Self.near <= now } ?? false }
    /// The helper refuses a wake that is further away, and Claude Code plans nothing that far ahead.
    private static let furthest = 8 * 86_400.0
    /// When a sleeping Mac has to wake.
    func nextWake(after now: Date) -> Date? { times.map { $0 - Self.ahead }.first { $0 > now && $0 < now + Self.furthest } }
}
