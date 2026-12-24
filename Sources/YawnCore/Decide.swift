import Foundation

/// The one rule that decides between holding the Mac awake and letting it sleep.
/// Safety limits always win over agents and the phone. `settings.enabled` is only about the agents: a press on the iPhone
/// counts without it too.
public func decide(sessions: [AgentSession], phoneSeen: Date?, mac: MacState, settings: YawnSettings, runIsNear: Bool = false, now: Date) -> Decision {
    // `Coordinator` moves the dates with a clock that is set. Any still in the future must not hold the Mac for longer.
    func recent(_ date: Date, minutes: Double) -> Bool {
        let age = now.timeIntervalSince(date)
        return age < minutes * 60 && age > -60
    }
    let phone = phoneSeen.map { recent($0, minutes: settings.phoneMinutes) } ?? false
    guard settings.enabled || phone else { return .allowSleep(.turnedOff) }
    if mac.heat >= settings.heatLimit { return .allowSleep(.heat) }
    if mac.onBattery && mac.batteryPercent <= settings.batteryFloor { return .allowSleep(.batteryFloor) }
    if settings.enabled, sessions.contains(where: { $0.state == .working || $0.runningCommands > 0 }) { return .hold(.agentsWorking) }
    if phone { return .hold(.phoneInUse) }
    let waiting = sessions.filter { recent($0.since, minutes: settings.graceMinutes) }
    if !waiting.isEmpty { return .hold(waiting.allSatisfy(\.hasEnded) ? .agentEnded : .waitingForYou) }
    if settings.enabled, runIsNear { return .hold(.plannedRun) }
    return .allowSleep(.agentsDone)
}
