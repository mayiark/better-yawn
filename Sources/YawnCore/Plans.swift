import Foundation

/// When Claude Code goes on by itself, in all chats together.
struct Plans: Equatable {
    /// So much earlier the Mac wakes. Claude Code starts a loop within a second of the time it says, and goes on up to 2 minutes
    /// after the end of a used-up limit, but not by itself if a long sleep went on until after that.
    static let ahead = 60.0
    /// Sleeping isn't worth it for less.
    static let near = 600.0
    /// If nothing came until then, nothing will: the user stopped it, and Claude Code doesn't say so.
    static let late = 300.0

    private let times: [Date]
    init(_ times: [Date] = []) { self.times = times.sorted() }

    var isEmpty: Bool { times.isEmpty }
    /// The next one, or the one that is about to start.
    func next(at now: Date) -> Date? { times.first { now < $0 + Self.late } }
    /// Whether the Mac should be awake for it.
    func needMac(at now: Date) -> Bool { next(at: now).map { $0 - Self.near <= now } ?? false }
    /// The blocker takes no wake that is further away, and Claude Code plans nothing there.
    private static let furthest = 8 * 86_400.0
    /// When a sleeping Mac has to wake.
    func nextWake(after now: Date) -> Date? { times.map { $0 - Self.ahead }.first { $0 > now && $0 < now + Self.furthest } }
}
