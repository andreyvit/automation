import Foundation

public enum TurnPolicy: String, Codable, Sendable, CaseIterable, Equatable {
    case brisk
    case patient
}

public struct BotProfile: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let threadId: String
    public let environmentId: String
    public let routeId: String?
    public let voiceId: String
    public let accentHex: String
    public let turnPolicy: TurnPolicy
    public let pinned: Bool

    public init(
        id: String,
        name: String,
        threadId: String,
        environmentId: String,
        voiceId: String,
        accentHex: String,
        turnPolicy: TurnPolicy,
        pinned: Bool,
        routeId: String? = nil
    ) {
        self.id = id
        self.name = name
        self.threadId = threadId
        self.environmentId = environmentId
        self.voiceId = voiceId
        self.accentHex = accentHex
        self.turnPolicy = turnPolicy
        self.pinned = pinned
        self.routeId = routeId
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, threadId, environmentId, routeId, voiceId, accentHex, turnPolicy, pinned
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id).trimmingCharacters(in: .whitespacesAndNewlines)
        self.name = try container.decode(String.self, forKey: .name).trimmingCharacters(in: .whitespacesAndNewlines)
        self.threadId = try container.decodeIfPresent(String.self, forKey: .threadId)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? id
        self.routeId = try container.decodeIfPresent(String.self, forKey: .routeId)
        self.environmentId = try container.decodeIfPresent(String.self, forKey: .environmentId)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.voiceId = try container.decode(String.self, forKey: .voiceId).trimmingCharacters(in: .whitespacesAndNewlines)
        self.accentHex = try container.decode(String.self, forKey: .accentHex).trimmingCharacters(in: .whitespacesAndNewlines)
        self.turnPolicy = try container.decode(TurnPolicy.self, forKey: .turnPolicy)
        self.pinned = try container.decode(Bool.self, forKey: .pinned)
    }
}

public enum MobileConfigError: Error, Sendable, Equatable, LocalizedError {
    case invalidBundleJSON(String)
    case invalidURL(String)
    case missingBots
    case duplicateBotID(String)
    case duplicateThreadID(String)
    case invalidBotField(String)
    case invalidPairingInput(String)

    public var errorDescription: String? {
        switch self {
        case .invalidBundleJSON(let reason):
            return "Invalid setup bundle JSON: \(reason)"
        case .invalidURL(let raw):
            return "Invalid URL: \(raw)"
        case .missingBots:
            return "Setup bundle must include at least one bot profile."
        case .duplicateBotID(let id):
            return "Duplicate bot ID in setup bundle: \(id)"
        case .duplicateThreadID(let threadId):
            return "Duplicate threadId in setup bundle: \(threadId)"
        case .invalidBotField(let detail):
            return "Invalid bot profile: \(detail)"
        case .invalidPairingInput(let detail):
            return "Invalid T3 pairing input: \(detail)"
        }
    }
}

public struct SetupBundle: Codable, Sendable, Equatable {
    public let t3BaseURL: String
    public let skirosBaseURL: String
    public let skirosToken: String
    public let elevenLabsKey: String
    public let jevKey: String
    public let bots: [BotProfile]

    public init(
        t3BaseURL: String,
        skirosBaseURL: String,
        skirosToken: String,
        elevenLabsKey: String,
        jevKey: String,
        bots: [BotProfile]
    ) {
        self.t3BaseURL = t3BaseURL
        self.skirosBaseURL = skirosBaseURL
        self.skirosToken = skirosToken
        self.elevenLabsKey = elevenLabsKey
        self.jevKey = jevKey
        self.bots = bots
    }

    private enum CodingKeys: String, CodingKey {
        case t3BaseURL
        case skirosBaseURL
        case skirosToken
        case elevenLabsKey
        case jevKey
        case bots
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.t3BaseURL = try container.decodeIfPresent(String.self, forKey: .t3BaseURL) ?? ""
        self.skirosBaseURL = try container.decodeIfPresent(String.self, forKey: .skirosBaseURL) ?? ""
        self.skirosToken = try container.decodeIfPresent(String.self, forKey: .skirosToken) ?? ""
        self.elevenLabsKey = try container.decodeIfPresent(String.self, forKey: .elevenLabsKey) ?? ""
        self.jevKey = try container.decodeIfPresent(String.self, forKey: .jevKey) ?? ""
        self.bots = try container.decode([BotProfile].self, forKey: .bots)
    }

    public static func decodeJSON(_ text: String) throws -> SetupBundle {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = trimmed.data(using: .utf8), !data.isEmpty else {
            throw MobileConfigError.invalidBundleJSON("Input is empty.")
        }
        let bundle: SetupBundle
        do {
            bundle = try JSONDecoder().decode(SetupBundle.self, from: data)
        } catch {
            throw MobileConfigError.invalidBundleJSON(error.localizedDescription)
        }
        try bundle.validate()
        return bundle
    }

    public func validate() throws {
        _ = try Self.normalizeOriginURL(t3BaseURL.isEmpty ? skirosBaseURL : t3BaseURL)
        let trimmedSkiros = skirosBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedSkiros.isEmpty {
            _ = try Self.normalizeOriginURL(trimmedSkiros)
        }
        guard !bots.isEmpty else {
            throw MobileConfigError.missingBots
        }
        var seenIds = Set<String>()
        var seenThreadIds = Set<String>()
        for bot in bots {
            let trimmedId = bot.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedId.isEmpty else {
                throw MobileConfigError.invalidBotField("Bot id cannot be empty.")
            }
            guard bot.id == trimmedId else {
                throw MobileConfigError.invalidBotField("Bot id '\(bot.id)' must not have leading or trailing whitespace.")
            }
            guard !trimmedId.contains("/") else {
                throw MobileConfigError.invalidBotField("Bot id '\(trimmedId)' cannot contain '/'.")
            }
            guard seenIds.insert(trimmedId).inserted else {
                throw MobileConfigError.duplicateBotID(trimmedId)
            }
            guard !bot.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw MobileConfigError.invalidBotField("Bot '\(trimmedId)' name cannot be empty.")
            }
            let trimmedThreadId = bot.threadId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedThreadId.isEmpty else {
                throw MobileConfigError.invalidBotField("Bot '\(trimmedId)' threadId cannot be empty.")
            }
            guard seenThreadIds.insert(trimmedThreadId).inserted else {
                throw MobileConfigError.duplicateThreadID(trimmedThreadId)
            }
        }
    }

    public var t3OriginURL: URL? {
        try? Self.normalizeOriginURL(t3BaseURL)
    }

    public var pinnedBots: [BotProfile] {
        bots.filter(\.pinned)
    }

    public var overflowBots: [BotProfile] {
        bots.filter { !$0.pinned }
    }

    public static func normalizeOriginURL(_ raw: String) throws -> URL {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw MobileConfigError.invalidURL(raw)
        }
        let withScheme: String
        if trimmed.contains("://") {
            withScheme = trimmed
        } else {
            let scheme = isIPLiteralOrLocalhost(trimmed) ? "http" : "https"
            withScheme = "\(scheme)://\(trimmed)"
        }
        guard var components = URLComponents(string: withScheme),
              let scheme = components.scheme?.lowercased(),
              (scheme == "https" || scheme == "http"),
              let host = components.host,
              !host.isEmpty
        else {
            throw MobileConfigError.invalidURL(raw)
        }
        components.scheme = scheme
        components.path = ""
        components.query = nil
        components.fragment = nil
        guard let url = components.url else {
            throw MobileConfigError.invalidURL(raw)
        }
        return url
    }

    private static func isIPLiteralOrLocalhost(_ hostPort: String) -> Bool {
        let hostOnly: String
        if hostPort.hasPrefix("[") {
            hostOnly = hostPort
        } else if let slash = hostPort.firstIndex(of: "/") {
            hostOnly = String(hostPort[..<slash]).components(separatedBy: ":").first ?? hostPort
        } else {
            hostOnly = hostPort.components(separatedBy: ":").first ?? hostPort
        }
        if hostOnly.lowercased() == "localhost" || hostOnly.hasPrefix("[") {
            return true
        }
        let parts = hostOnly.split(separator: ".")
        return parts.count == 4 && parts.allSatisfy { Int($0).map { (0...255).contains($0) } ?? false }
    }
}

public struct T3PairingInput: Sendable, Equatable {
    public let baseURL: URL
    public let pairingCode: String

    public init(baseURL: URL, pairingCode: String) {
        self.baseURL = baseURL
        self.pairingCode = pairingCode
    }

    public static func parse(host: String, code: String) throws -> T3PairingInput {
        let normalizedURL = try SetupBundle.normalizeOriginURL(host)
        let trimmedCode = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedCode.isEmpty else {
            throw MobileConfigError.invalidPairingInput("Pairing code is empty.")
        }
        return T3PairingInput(baseURL: normalizedURL, pairingCode: trimmedCode)
    }

    public static func parse(_ raw: String, fallbackBaseURL: URL? = nil) throws -> T3PairingInput {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw MobileConfigError.invalidPairingInput("Input is empty.")
        }

        // Handle multi-line `t3 pair` CLI output pasted directly.
        if trimmed.contains("\n") {
            var cliPairingURL: String?
            var cliAppLink: String?
            var cliToken: String?
            for line in trimmed.split(whereSeparator: \.isNewline) {
                let cleaned = line.trimmingCharacters(in: .whitespaces)
                if cleaned.hasPrefix("Pairing URL:") {
                    cliPairingURL = String(cleaned.dropFirst("Pairing URL:".count)).trimmingCharacters(in: .whitespaces)
                } else if cleaned.hasPrefix("App link:") {
                    cliAppLink = String(cleaned.dropFirst("App link:".count)).trimmingCharacters(in: .whitespaces)
                } else if cleaned.hasPrefix("Token:") {
                    cliToken = String(cleaned.dropFirst("Token:".count)).trimmingCharacters(in: .whitespaces)
                }
            }
            if let pairingURL = cliPairingURL, !pairingURL.isEmpty {
                return try parse(pairingURL, fallbackBaseURL: fallbackBaseURL)
            }
            if let appLink = cliAppLink, !appLink.isEmpty {
                return try parse(appLink, fallbackBaseURL: fallbackBaseURL)
            }
            if let token = cliToken, !token.isEmpty, let fallback = fallbackBaseURL {
                return T3PairingInput(baseURL: try SetupBundle.normalizeOriginURL(fallback.absoluteString), pairingCode: token)
            }
        }

        // Handle t3code://pair?pairingUrl=... (including t3code-dev:// etc.)
        if let components = URLComponents(string: trimmed),
           let scheme = components.scheme?.lowercased(),
           scheme.hasPrefix("t3code"),
           components.host?.lowercased() == "pair",
           let nested = components.queryItems?.first(where: { $0.name == "pairingUrl" })?.value,
           !nested.isEmpty {
            return try parse(nested, fallbackBaseURL: fallbackBaseURL)
        }

        // Handle HTTP(S) pairing URLs:
        // - https://host/pair#token=...
        // - https://host/pair?token=...
        // - Hosted web pairing URL with explicit host/origin/server param:
        //   https://app.example.com/pair?host=https%3A%2F%2Ftarget.ts.net#token=...
        if trimmed.contains("://"),
           let components = URLComponents(string: trimmed),
           let scheme = components.scheme?.lowercased(),
           (scheme == "https" || scheme == "http"),
           let host = components.host,
           !host.isEmpty {
            let token = extractParam(from: components, keys: ["token", "code"])
            guard let token, !token.isEmpty else {
                throw MobileConfigError.invalidPairingInput("Pairing URL does not contain a token parameter.")
            }
            let targetHost = extractParam(from: components, keys: ["host", "origin", "server"])
            let origin = try SetupBundle.normalizeOriginURL(targetHost ?? trimmed)
            return T3PairingInput(baseURL: origin, pairingCode: token)
        }

        // Handle bare pairing code with fallback host URL.
        if let fallback = fallbackBaseURL {
            guard !trimmed.contains(where: \.isWhitespace) else {
                throw MobileConfigError.invalidPairingInput("Unrecognized pairing code or URL.")
            }
            let origin = try SetupBundle.normalizeOriginURL(fallback.absoluteString)
            return T3PairingInput(baseURL: origin, pairingCode: trimmed)
        }

        throw MobileConfigError.invalidPairingInput("Provide a T3 pairing URL or specify a server host with the code.")
    }

    private static func extractParam(from components: URLComponents, keys: [String]) -> String? {
        // Parse percentEncodedFragment directly instead of assigning decoded `fragment`
        // to `URLComponents.percentEncodedQuery` (which crashes Foundation on decoded spaces).
        if let encodedFragment = components.percentEncodedFragment, !encodedFragment.isEmpty {
            if let value = parsePercentEncodedPairs(encodedFragment, keys: keys) {
                return value
            }
        }
        if let encodedQuery = components.percentEncodedQuery, !encodedQuery.isEmpty {
            if let value = parsePercentEncodedPairs(encodedQuery, keys: keys) {
                return value
            }
        }
        return nil
    }

    private static func parsePercentEncodedPairs(_ input: String, keys: [String]) -> String? {
        var valuesByKey: [String: String] = [:]
        for part in input.split(separator: "&", omittingEmptySubsequences: true) {
            let rawPair = String(part)
            let rawKey: String
            let rawValue: String
            if let eq = rawPair.firstIndex(of: "=") {
                rawKey = String(rawPair[..<eq])
                rawValue = String(rawPair[rawPair.index(after: eq)...])
            } else {
                continue
            }
            let decodedKey = decodeFormComponent(rawKey)
            let decodedValue = decodeFormComponent(rawValue)
            if !decodedValue.isEmpty, valuesByKey[decodedKey] == nil {
                valuesByKey[decodedKey] = decodedValue
            }
        }
        for key in keys {
            if let value = valuesByKey[key], !value.isEmpty {
                return value
            }
        }
        return nil
    }

    private static func decodeFormComponent(_ value: String) -> String {
        let withSpaces = value.replacingOccurrences(of: "+", with: " ")
        return withSpaces.removingPercentEncoding ?? withSpaces
    }
}

public struct SplitVoiceText: Sendable, Equatable {
    public let spoken: String
    public let full: String

    public init(spoken: String, full: String) {
        self.spoken = spoken
        self.full = full
    }
}

public enum VoiceTextSplitter {
    private static let pairedTagPattern = #"(?is)<screen_only>(.*?)</screen_only>"#
    private static let trailingOpenTagPattern = #"(?is)<screen_only>(.*)$"#
    private static let strayCloseTagPattern = #"(?i)</screen_only>"#
    private static let multiNewlinePattern = #"\n{3,}"#
    private static let multiSpacePattern = #"[ \t]{2,}"#

    public static func split(_ text: String) -> SplitVoiceText {
        var spoken = text
        var full = text

        if let pairedRegex = try? NSRegularExpression(pattern: pairedTagPattern) {
            let spokenRange = NSRange(spoken.startIndex..., in: spoken)
            spoken = pairedRegex.stringByReplacingMatches(in: spoken, range: spokenRange, withTemplate: "")

            let fullRange = NSRange(full.startIndex..., in: full)
            full = pairedRegex.stringByReplacingMatches(in: full, range: fullRange, withTemplate: "$1")
        }

        // Gracefully handle an unclosed trailing <screen_only> tag.
        if let openRegex = try? NSRegularExpression(pattern: trailingOpenTagPattern) {
            let spokenRange = NSRange(spoken.startIndex..., in: spoken)
            spoken = openRegex.stringByReplacingMatches(in: spoken, range: spokenRange, withTemplate: "")

            let fullRange = NSRange(full.startIndex..., in: full)
            full = openRegex.stringByReplacingMatches(in: full, range: fullRange, withTemplate: "$1")
        }

        if let strayClose = try? NSRegularExpression(pattern: strayCloseTagPattern) {
            let spokenRange = NSRange(spoken.startIndex..., in: spoken)
            spoken = strayClose.stringByReplacingMatches(in: spoken, range: spokenRange, withTemplate: "")

            let fullRange = NSRange(full.startIndex..., in: full)
            full = strayClose.stringByReplacingMatches(in: full, range: fullRange, withTemplate: "")
        }

        return SplitVoiceText(
            spoken: normalizeWhitespace(speechText(spoken)),
            // Spaces and tabs in copyable values are significant.
            full: full.contains("`") ? full : normalizeWhitespace(full)
        )
    }

    // Work on the speech copy only. A file target can contain spaces and balanced
    // parentheses, so stopping at the first ")" can read part of a path aloud.
    private static let definition = try! NSRegularExpression(
        pattern: #"(?m)^ {0,3}\[([^\]\r\n]+)\]:[ \t]*(?:<[^>\r\n]+>|\S+)(?:\s+(?:"[^"\r\n]*"|'[^'\r\n]*'|\([^()\r\n]*\)))?[ \t]*$"#
    )
    private static let address = try! NSRegularExpression(
        pattern: #"(?i)<(?:[a-z][a-z0-9+.\-]+:[^<>\s]+|[^<>\s@]+@[^<>\s@]+)>|(?<![a-z0-9_])(?:[a-z][a-z0-9+.\-]*://|www\.|mailto:|tel:)[^\s<>`“”「」。、，！？]+"#
    )

    private static let inlineValue = try! NSRegularExpression(pattern: #"(?<![`\\])`([^`]+)`(?!`)"#)
    private static let listMarker = try! NSRegularExpression(pattern: #"(?m)^[ \t]*[0-9]{1,9}[.)][ \t]+"#)

    private static func speechText(_ input: String) -> String {
        var text = input
        var details: [Range<String.Index>] = []
        if input.contains("[") {
            let definitions = definition.matches(in: input, range: NSRange(input.startIndex..., in: input)).filter { match in
                // A standalone status such as "[Build]: OK" is also valid Markdown.
                // Only suppress a plain word destination if the reply uses its reference.
                guard let range = Range(match.range, in: input),
                      let id = Range(match.range(at: 1), in: input) else { return false }
                let value = input[range].drop(while: { $0 != "]" }).dropFirst(2)
                let key = "[\(input[id])]"
                return value.contains(where: { "/<>#".contains($0) }) || value.contains(".") && !value.hasSuffix(".")
                    || input[..<range.lowerBound].localizedCaseInsensitiveContains(key)
                    || input[range.upperBound...].localizedCaseInsensitiveContains(key)
            }
            let ids = Set(definitions.compactMap { match in
                Range(match.range(at: 1), in: input).map { input[$0].lowercased() }
            })
            for match in definitions.reversed() {
                if let range = Range(match.range, in: text) { text.removeSubrange(range) }
            }
            text = replacingLinks(text, references: ids, details: &details)
        }

        // Before flattening code or removing addresses, walk backwards over the
        // final group. Any prose between two items keeps the earlier item audible.
        let whole = NSRange(text.startIndex..., in: text)
        for pattern in [inlineValue, address] {
            details += pattern.matches(in: text, range: whole).compactMap { Range($0.range, in: text) }
        }
        // Consider the outer span first. An address inside a code value must
        // never make the words after that address look like ordinary prose.
        var suffix: String.Index?
        for detail in details.sorted(by: { $0.upperBound > $1.upperBound }) {
            let end = suffix ?? text.endIndex
            if detail.upperBound < end && !isSeparator(text[detail.upperBound..<end], startsLine: false) { break }
            suffix = min(end, detail.lowerBound)
        }
        if let end = suffix {
            var prefix = text[..<end]
            let lineStart = prefix.lastIndex(where: { $0.isNewline }).map { prefix.index(after: $0) } ?? prefix.startIndex
            if isSeparator(prefix[lineStart...]) { prefix = prefix[..<lineStart] }
            while let last = prefix.last, last.isWhitespace || ",:;–—-•|*(".contains(last) { prefix.removeLast() }
            text = String(prefix)
        }
        text = inlineValue.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "$1")
        let addresses = address.matches(in: text, range: NSRange(text.startIndex..., in: text))
        for match in addresses.reversed() {
            guard let range = Range(match.range, in: text) else { continue }
            var url = text[range]
            // Leave sentence punctuation and surrounding delimiters in place.
            while let last = url.last, ".,;:!?'\"’".contains(last) { url.removeLast() }
            for (open, close) in [("(", ")"), ("[", "]"), ("{", "}")] as [(Character, Character)] {
                guard url.last == close else { continue }
                let balance = url.reduce(0) { $0 + ($1 == open ? 1 : $1 == close ? -1 : 0) }
                if balance < 0 { url.removeLast() }
            }
            var start = url.startIndex
            var end = url.endIndex
            if let before = text[..<start].last, let after = text[end...].first,
               (before == "(" && after == ")") || (before == "[" && after == "]") {
                text.formIndex(before: &start)
                text.formIndex(after: &end)
            }
            if let next = text[end...].first, ",.;:!?。、，！？".contains(next) {
                while let previous = text[..<start].last, previous == " " || previous == "\t" {
                    text.formIndex(before: &start)
                }
            }
            text.removeSubrange(start..<end)
        }
        guard text != input else { return input }
        return text.contains(where: { !$0.isWhitespace && !$0.isPunctuation }) ? text : ""
    }

    private static func isSeparator(_ gap: Substring, startsLine: Bool = true) -> Bool {
        // A number immediately after a label may be prose ("version 2.").
        let text = String(gap)
        let start = startsLine ? text.startIndex : (text.firstIndex(where: { $0.isNewline }) ?? text.endIndex)
        let remainder = listMarker.stringByReplacingMatches(in: text, range: NSRange(start..., in: text), withTemplate: "")
        return remainder.allSatisfy { $0.isWhitespace || $0.isPunctuation || "+|>▪◦".contains($0) }
    }

    private static func replacingLinks(_ text: String, references: Set<String>, details: inout [Range<String.Index>]) -> String {
        var output = ""
        var openings: [String.Index] = []
        var cursor = text.startIndex
        while cursor < text.endIndex {
            let char = text[cursor]
            text.formIndex(after: &cursor)
            if char == "\\", cursor < text.endIndex {
                output.append(char)
                output.append(text[cursor])
                text.formIndex(after: &cursor)
                continue
            }
            if char == "[" { openings.append(output.endIndex) }
            guard char == "]", let start = openings.popLast() else {
                output.append(char)
                continue
            }
            let label = output[output.index(after: start)...]
            let rest = text[cursor...]
            if rest.first == "(", let end = targetEnd(rest) {
                cursor = end
            } else if !references.isEmpty, rest.first == "[", let end = rest.firstIndex(of: "]"),
                      references.contains((rest[..<end].count == 1 ? label : rest[..<end].dropFirst()).lowercased()) {
                cursor = text.index(after: end)
            } else if references.isEmpty || !references.contains(label.lowercased()) {
                output.append(char)
                continue
            }
            let image = start > output.startIndex && output[output.index(before: start)] == "!"
            let prefix = image ? output.index(before: start) : start
            let isAddress = label.contains("://") || label.lowercased().hasPrefix("www.")
            let urlOnly = isAddress && !label.contains(where: { $0.isWhitespace })
            // A linked image replaces the detail range of its nested image.
            while let previous = details.last, previous.lowerBound >= prefix { details.removeLast() }
            output.removeSubrange(prefix..<(urlOnly ? output.endIndex : output.index(after: start)))
            details.append(prefix..<output.endIndex)
        }
        return output
    }

    private static func targetEnd(_ target: Substring) -> String.Index? {
        var depth = 0
        var escaped = false
        var quote: Character?
        for index in target.indices {
            let char = target[index]
            if escaped { escaped = false; continue }
            if char == "\\" { escaped = true; continue }
            if let delimiter = quote {
                if char == delimiter { quote = nil }
            } else if char == "(" {
                depth += 1
            } else if char == ")" {
                depth -= 1
                if depth == 0 { return target.index(after: index) }
            } else if (char == "\"" || char == "'"), target[target.index(before: index)].isWhitespace {
                quote = char
            } else if char == "<" {
                quote = ">"
            } else if char.isNewline {
                return nil
            }
        }
        return nil
    }

    private static func normalizeWhitespace(_ input: String) -> String {
        var result = input.replacingOccurrences(of: "\r\n", with: "\n")
        if let spaceRegex = try? NSRegularExpression(pattern: multiSpacePattern) {
            let range = NSRange(result.startIndex..., in: result)
            result = spaceRegex.stringByReplacingMatches(in: result, range: range, withTemplate: " ")
        }
        // Trim trailing whitespace on each line.
        let lines = result.split(separator: "\n", omittingEmptySubsequences: false).map { line in
            line.replacingOccurrences(of: #"[ \t]+$"#, with: "", options: .regularExpression)
        }
        result = lines.joined(separator: "\n")
        if let newlineRegex = try? NSRegularExpression(pattern: multiNewlinePattern) {
            let range = NSRange(result.startIndex..., in: result)
            result = newlineRegex.stringByReplacingMatches(in: result, range: range, withTemplate: "\n\n")
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

extension SetupBundle {
    /// Previously enrolled devices may still have a direct T3 config in Keychain.
    /// Always route through the server's bot ID, even before the next config refresh.
    public var mobileBots: [BotProfile] {
        bots.map { bot in
            BotProfile(id: bot.id, name: bot.name, threadId: bot.id, environmentId: "",
                       voiceId: bot.voiceId, accentHex: bot.accentHex, turnPolicy: bot.turnPolicy, pinned: bot.pinned, routeId: bot.routeId)
        }
    }
}
