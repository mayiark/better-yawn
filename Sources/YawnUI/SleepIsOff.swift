import YawnCore

// What the menu says while sleep is turned off on this Mac, and not by Yawn. The usual words would promise that the Mac
// goes to sleep. It may be meant that way, so Yawn asks once, and changes nothing by itself.

extension MenuWords {
    /// The pop-up shows it like this, without a full stop.
    static let sleepStaysOff = "Sleep is turned off on this Mac, so it stays awake"

    static func sleepIsOff(_ trouble: SleepTrouble?) -> MenuWords {
        let text = switch trouble {
        case nil: "It stays awake with the lid closed."
        case .offAgain: "Another app turned it off again."
        case .failed: "Yawn couldn’t turn it back on."
        }
        return .init(title: "Sleep is turned off on this Mac", text: text)
    }
}

extension YawnControlling {
    /// Whether the menu should say that sleep is turned off. Problems, a missing password and Yawn holding the Mac
    /// awake come first. An outdated helper doesn't: then the button just needs the password. That the closed Mac
    /// didn't go to sleep isn't a problem of its own here, because sleep being off explains it.
    var sleepIsOffNow: Bool {
        guard !needsPassword || oldHelperWorks && passwordProblem == nil, status.isFineBesidesSleep, case .allowSleep = status.decision else { return false }
        return sleepIsOffElsewhere
    }

    /// The user hasn't said yet whether sleep should stay off, or has just tried to turn it back on and it didn't work.
    /// An agent's open question comes first.
    var asksAboutSleep: Bool { sleepIsOffNow && status.questions.isEmpty && (!knowsSleepIsOff || sleepTrouble != nil) }

    /// Nil if the usual words are true.
    var wordsWhileSleepIsOff: MenuWords? {
        guard sleepIsOffNow, case .allowSleep(let reason) = status.decision else { return nil }
        if asksAboutSleep { return .sleepIsOff(sleepTrouble) }
        let short = MenuWords.sleepStaysOff + "."
        guard status.questions.isEmpty else { return .init(title: status.waiting, text: short) }
        switch reason {
        case .turnedOff: return .init(title: "Staying awake for agents is off", text: short)
        case .batteryFloor: return .init(title: "The battery is low", text: "It’s at \(status.mac.batteryPercent)%. \(short)", extra: .battery)
        case .heat: return .init(title: "Your Mac is too hot", text: short, extra: .heat)
        case .agentsDone, .yawnFailed, .choseSleep: return .init(title: "No agents are working", text: short)
        }
    }
}
