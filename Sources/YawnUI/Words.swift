import YawnCore

// Everything Yawn says. Short, plain, and never claiming more than has been checked.

extension AgentKind {
    var name: String { self == .claude ? "Claude Code" : "Codex" }
}

extension Array where Element == AgentKind {
    /// "Claude Code and Codex are working."
    var working: String {
        var names: [String] = []
        for agent in self where !names.contains(agent.name) { names.append(agent.name) }
        return switch names.count {
        case 0: "An agent is working."
        case 1: "\(names[0]) is working."
        default: "\(names.joined(separator: " and ")) are working."
        }
    }
}

func minutes(_ value: Double) -> String {
    value == 1 ? "1 minute" : "\(value.formatted(.number.precision(.fractionLength(0...1)))) minutes"
}

extension Heat {
    var name: String {
        switch self {
        case .normal: "Normal"
        case .warm: "Warm"
        case .serious: "Hot"
        case .critical: "Very hot"
        }
    }
}

extension SetupStep {
    /// For the steps about an agent.
    var agent: AgentKind { self == .claude ? .claude : .codex }
}
