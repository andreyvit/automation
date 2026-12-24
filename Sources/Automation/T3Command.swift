import Foundation

struct T3Error: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

enum T3Command {
    struct Model {
        let name: String
        let provider: String
        let aliases: [String]

        init(name: String, provider: String, aliases: [String] = []) {
            self.name = name
            self.provider = provider
            self.aliases = aliases
        }

        private func normalized(_ text: String) -> String {
            text.lowercased().split(whereSeparator: { $0.isWhitespace || $0 == "-" }).joined(separator: " ")
        }

        func matchesTrigger(_ label: String) -> Bool {
            let trigger = normalized(String(label.prefix { $0 != "," }))
            return ([name] + aliases).contains { trigger == normalized($0) }
        }

        // Two of the Grok models also appear under Cursor. Only match the
        // complete accessible name and provider of a starred row.
        func matchesRow(_ label: String) -> Bool {
            guard let comma = label.firstIndex(of: ","),
                  matchesTrigger(label) else { return false }
            let detail = normalized(String(label[label.index(after: comma)...]))
            return (detail + " ").hasPrefix(normalized(provider) + " ") &&
                detail.contains("remove from favorites") && !detail.contains("unavailable")
        }
    }

    enum Group {
        case effort, speed

        func matches(_ name: String, options: [String]) -> Bool {
            switch self {
            case .effort:
                return ["Reasoning", "Reasoning Effort", "Thinking Level", "Effort", "Thinking"].contains(name)
            case .speed:
                // Both Service Tier and the two-choice Fast Mode use radios.
                return options == ["Standard", "Fast"] || options == ["Standard", "Fast", "Ultrafast"]
            }
        }
    }

    case model(Model)
    case option(Group, String)

    init(_ command: String) throws {
        switch command {
        case "astra": self = .model(Model(name: "GPT-6.3-Astra", provider: "Codex"))
        case "sol": self = .model(Model(name: "GPT-6.2-Sol", provider: "Codex"))
        case "fable": self = .model(Model(name: "Claude Fable 5.2", provider: "Claude"))
        case "opus": self = .model(Model(name: "Claude Opus 5.6", provider: "Claude"))
        case "neon": self = .model(Model(name: "Gemini Neon", provider: "Antigravity", aliases: ["Gemini 4 Neon"]))
        case "grok": self = .model(Model(name: "Grok 4.6", provider: "Grok"))
        case "grok-alt": self = .model(Model(name: "Grok 4.7", provider: "Grok"))
        case "low", "medium", "high", "xhigh", "less", "more": self = .option(.effort, command)
        case "standard", "fast", "ultrafast", "toggle", "slower", "faster": self = .option(.speed, command)
        default: throw T3Error("Unknown T3 shortcut: \(command).")
        }
    }

    static func optionName(_ label: String) -> String {
        label.hasSuffix(" Default") ? String(label.dropLast(" Default".count)) : label
    }

    // T3 omits normal speed when other details are present. In particular,
    // "Standard" after the middle dot can be the Cyber Access setting.
    static func displayedOption(_ group: Group, trigger: String, choices: [String]) -> Int? {
        guard let comma = trigger.firstIndex(of: ",") else { return nil }
        let parts = trigger[trigger.index(after: comma)...].split(separator: "·")
            .map { $0.trimmingCharacters(in: .whitespaces) }
        switch group {
        case .effort:
            return choices.indices.first { i in
                parts.contains { $0 == choices[i] || $0 == choices[i] + " Fast" || $0 == choices[i] + " Ultrafast" }
            }
        case .speed:
            let speed = parts.compactMap { $0.split(separator: " ").last }.first { $0 == "Fast" || $0 == "Ultrafast" }
            return choices.firstIndex(of: speed.map(String.init) ?? "Standard")
        }
    }

    static func destination(_ command: String, choices: [String], current: Int) throws -> Int {
        guard choices.indices.contains(current) else { throw T3Error("No selected T3 option.") }
        switch command {
        case "less", "more":
            // Grok can list Extra High first. Keep the physical direction consistent.
            let levels = ["Low": 0, "Medium": 1, "High": 2, "Extra High": 3, "XHigh": 3, "Extra": 3]
            let ranks = choices.compactMap { levels[$0] }
            let descending = (ranks.first ?? 0) > (ranks.last ?? 0)
            let step = (command == "more") != descending ? 1 : -1
            return min(choices.count - 1, max(0, current + step))
        case "slower": return max(0, current - 1)
        case "faster": return min(choices.count - 1, current + 1)
        case "toggle": return current == 0 ? choices.count - 1 : 0
        default:
            let names = command == "xhigh" ? ["Extra High", "Extra", "XHigh"] : [command.capitalized]
            guard let index = choices.firstIndex(where: names.contains) else {
                throw T3Error("This model does not offer \(names[0]).")
            }
            return index
        }
    }
}
