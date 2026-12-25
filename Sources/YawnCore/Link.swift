import Foundation

// How the iPhone and this Mac's own sensors reach the rest of the app.

public enum PhoneEvent: Equatable, Sendable {
    /// The iPhone ran "Wake Mac". Only sent after the proof was checked. `byHand` is false for its automation, and for
    /// every press that doesn't say, because only the one with the key inside does, on iOS 27 or newer. `Coordinator` works out
    /// which of the two it was.
    case wake(Date, byHand: Bool = false)
    /// Whether the server can reach this Mac right now.
    case connected(Bool)
}

/// All that the Mac ever tells the iPhone.
public struct PhoneReply: Codable, Equatable, Sendable {
    public var awake = true
    public var battery: Int
    public var charging: Bool
    public var agents: [AgentKind]
    public var lastSleep: SleepReason?
    /// Only there when true: this is the first press by hand since Wake Mac was made, and setup waits for it. The iPhone then opens its list of automations.
    public var first: Bool?
    /// Only there when true: the Mac can't stay awake, and the last answer said so already. The automation then stays quiet.
    public var again: Bool?
    public init(battery: Int, charging: Bool, agents: [AgentKind], lastSleep: SleepReason?) {
        self.battery = battery; self.charging = charging; self.agents = agents; self.lastSleep = lastSleep
    }
}

/// The connection to the relay. `answer` is asked for when a genuine message arrives.
public protocol PhoneLinking: Sendable {
    func events() -> AsyncStream<PhoneEvent>
    /// The event the message brought comes along, because `events` may deliver it later than the question.
    func start(answer: @escaping @Sendable (PhoneEvent) async -> PhoneReply) async
    func stop() async
    /// Tests the connection now and repairs it if it died quietly. Doesn't wait for the result.
    func check()
}

/// Lid, battery and heat, sent whenever one of them changes.
public protocol MacSensing: Sendable {
    func states() -> AsyncStream<MacState>
    /// Looks now, because news about the lid may still be on its way. False at a desk with an external display.
    func lidIsClosed() async -> Bool
    /// Looks now. Nil if there is nothing to add to `states`.
    func look() async -> MacState?
}

extension MacSensing {
    public func look() async -> MacState? { nil }
}
