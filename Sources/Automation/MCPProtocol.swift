import Foundation

/// Sendable JSON value used across MCP schemas, arguments, and structured tool results.
enum JSONValue: Equatable, Sendable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    var intValue: Int? {
        switch self {
        case .int(let value): return value
        case .double(let value) where value.rounded() == value && value >= Double(Int.min) && value <= Double(Int.max):
            return Int(value)
        default: return nil
        }
    }

    var doubleValue: Double? {
        switch self {
        case .double(let value): return value
        case .int(let value): return Double(value)
        default: return nil
        }
    }

    var arrayValue: [JSONValue]? {
        if case .array(let value) = self { return value }
        return nil
    }

    var objectValue: [String: JSONValue]? {
        if case .object(let value) = self { return value }
        return nil
    }

    var isNull: Bool {
        if case .null = self { return true }
        return false
    }

    static func encodeToString(_ value: JSONValue, pretty: Bool = false) throws -> String {
        let encoder = JSONEncoder()
        var formatting: JSONEncoder.OutputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        if pretty { formatting.insert(.prettyPrinted) }
        encoder.outputFormatting = formatting
        let data = try encoder.encode(value)
        return String(decoding: data, as: UTF8.self)
    }

    static func fromEncodable<T: Encodable>(_ value: T) throws -> JSONValue {
        let data = try JSONEncoder().encode(value)
        return try JSONDecoder().decode(JSONValue.self, from: data)
    }
}

extension JSONValue: Codable {
    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let bool = try? container.decode(Bool.self) {
            self = .bool(bool)
        } else if let int = try? container.decode(Int.self) {
            self = .int(int)
        } else if let double = try? container.decode(Double.self) {
            self = .double(double)
        } else if let string = try? container.decode(String.self) {
            self = .string(string)
        } else if let array = try? container.decode([JSONValue].self) {
            self = .array(array)
        } else if let object = try? container.decode([String: JSONValue].self) {
            self = .object(object)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON value")
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .int(let value): try container.encode(value)
        case .double(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }
}

extension JSONValue: ExpressibleByNilLiteral {
    init(nilLiteral: ()) { self = .null }
}

extension JSONValue: ExpressibleByBooleanLiteral {
    init(booleanLiteral value: Bool) { self = .bool(value) }
}

extension JSONValue: ExpressibleByIntegerLiteral {
    init(integerLiteral value: Int) { self = .int(value) }
}

extension JSONValue: ExpressibleByFloatLiteral {
    init(floatLiteral value: Double) { self = .double(value) }
}

extension JSONValue: ExpressibleByStringLiteral {
    init(stringLiteral value: String) { self = .string(value) }
}

extension JSONValue: ExpressibleByArrayLiteral {
    init(arrayLiteral elements: JSONValue...) { self = .array(elements) }
}

extension JSONValue: ExpressibleByDictionaryLiteral {
    init(dictionaryLiteral elements: (String, JSONValue)...) {
        self = .object(Dictionary(uniqueKeysWithValues: elements))
    }
}

/// Logical tool groups exposed by Automation's MCP server.
enum MCPToolScope: String, CaseIterable, Hashable, Sendable {
    case appleEvents = "apple-events"
    case appleContacts = "apple-contacts"
    case meetings = "meetings"
}

struct MCPToolAnnotations: Equatable, Sendable {
    var readOnlyHint: Bool?
    var destructiveHint: Bool?
    var idempotentHint: Bool?
    var openWorldHint: Bool?

    func toJSON() -> JSONValue {
        var obj: [String: JSONValue] = [:]
        if let readOnlyHint { obj["readOnlyHint"] = .bool(readOnlyHint) }
        if let destructiveHint { obj["destructiveHint"] = .bool(destructiveHint) }
        if let idempotentHint { obj["idempotentHint"] = .bool(idempotentHint) }
        if let openWorldHint { obj["openWorldHint"] = .bool(openWorldHint) }
        return .object(obj)
    }
}

struct MCPToolDefinition: Equatable, Sendable {
    var name: String
    var description: String
    var inputSchema: JSONValue
    var annotations: MCPToolAnnotations?

    func toJSON() -> JSONValue {
        var obj: [String: JSONValue] = [
            "name": .string(name),
            "description": .string(description),
            "inputSchema": inputSchema,
        ]
        if let annotations {
            obj["annotations"] = annotations.toJSON()
        }
        return .object(obj)
    }
}

struct MCPToolResult: Equatable, Sendable {
    var content: [String]
    var structuredContent: JSONValue?
    var isError: Bool

    static func text(_ text: String, isError: Bool = false) -> MCPToolResult {
        MCPToolResult(content: [text], structuredContent: nil, isError: isError)
    }

    static func error(_ message: String) -> MCPToolResult {
        MCPToolResult(content: [message], structuredContent: nil, isError: true)
    }

    func toJSON() -> JSONValue {
        var obj: [String: JSONValue] = [
            "content": .array(content.map { .object(["type": "text", "text": .string($0)]) }),
            "isError": .bool(isError),
        ]
        if let structuredContent {
            obj["structuredContent"] = structuredContent
        }
        return .object(obj)
    }
}

protocol MCPToolProvider: Sendable {
    var scope: MCPToolScope { get }
    var tools: [MCPToolDefinition] { get }
    func callTool(name: String, arguments: [String: JSONValue]) async -> MCPToolResult
}

/// Routes MCP JSON-RPC 2.0 requests across `/mcp` (all scopes) and scoped endpoints (`/apple-events`, `/apple-contacts`).
final class MCPRouter: Sendable {
    enum Endpoint: Equatable, Sendable {
        case all
        case scoped(MCPToolScope)

        init?(path: String) {
            let trimmed = path.split(separator: "?").first.map(String.init) ?? path
            let normalized = trimmed.hasSuffix("/") && trimmed.count > 1 ? String(trimmed.dropLast()) : trimmed
            switch normalized {
            case "/mcp": self = .all
            case "/apple-events": self = .scoped(.appleEvents)
            case "/apple-contacts": self = .scoped(.appleContacts)
            case "/meetings": self = .scoped(.meetings)
            default: return nil
            }
        }

        var serverName: String {
            switch self {
            case .all: "automation-mcp"
            case .scoped(let scope): scope.rawValue
            }
        }
    }

    static let supportedProtocolVersions: Set<String> = [
        "2025-06-18",
        "2025-03-26",
        "2024-11-05",
    ]
    static let defaultProtocolVersion = "2025-03-26"

    private let providers: [any MCPToolProvider]

    init(providers: [any MCPToolProvider]) {
        self.providers = providers
    }

    func toolNames(for endpoint: Endpoint) -> [String] {
        providers(for: endpoint).flatMap { $0.tools.map(\.name) }
    }

    func handleHTTPBody(_ data: Data, endpoint: Endpoint) async -> (statusCode: Int, body: Data?) {
        let decoded: JSONValue
        do {
            decoded = try JSONDecoder().decode(JSONValue.self, from: data)
        } catch {
            let err = jsonRPCError(id: .null, code: -32700, message: "Parse error: \(error.localizedDescription)")
            return (200, encodeJSON(err))
        }

        switch decoded {
        case .object(let request):
            guard let response = await handleSingleRequest(request, endpoint: endpoint) else {
                return (202, nil)
            }
            return (200, encodeJSON(response))
        case .array(let batch):
            guard !batch.isEmpty else {
                let err = jsonRPCError(id: .null, code: -32600, message: "Invalid Request: empty batch")
                return (200, encodeJSON(err))
            }
            var responses: [JSONValue] = []
            for item in batch {
                guard case .object(let req) = item else {
                    responses.append(jsonRPCError(id: .null, code: -32600, message: "Invalid Request"))
                    continue
                }
                if let resp = await handleSingleRequest(req, endpoint: endpoint) {
                    responses.append(resp)
                }
            }
            if responses.isEmpty {
                return (202, nil)
            }
            return (200, encodeJSON(.array(responses)))
        default:
            let err = jsonRPCError(id: .null, code: -32600, message: "Invalid Request")
            return (200, encodeJSON(err))
        }
    }

    private func providers(for endpoint: Endpoint) -> [any MCPToolProvider] {
        switch endpoint {
        case .all:
            return providers
        case .scoped(let scope):
            return providers.filter { $0.scope == scope }
        }
    }

    private func handleSingleRequest(_ request: [String: JSONValue], endpoint: Endpoint) async -> JSONValue? {
        let id = request["id"]
        guard let method = request["method"]?.stringValue else {
            guard let id else { return nil }
            return jsonRPCError(id: id, code: -32600, message: "Invalid Request: missing method")
        }

        // JSON-RPC notifications omit `id` and expect no body (HTTP 202).
        if id == nil {
            return nil
        }
        let responseId = id ?? .null
        let params = request["params"]?.objectValue ?? [:]

        switch method {
        case "initialize":
            let requestedVersion = params["protocolVersion"]?.stringValue
            let negotiated = (requestedVersion.flatMap { Self.supportedProtocolVersions.contains($0) ? $0 : nil })
                ?? Self.defaultProtocolVersion
            return jsonRPCResult(id: responseId, result: [
                "protocolVersion": .string(negotiated),
                "capabilities": [
                    "tools": ["listChanged": false],
                ],
                "serverInfo": [
                    "name": .string(endpoint.serverName),
                    "version": "1.0.0",
                ],
            ])

        case "ping":
            return jsonRPCResult(id: responseId, result: .object([:]))

        case "tools/list":
            let defs = providers(for: endpoint).flatMap(\.tools).map { $0.toJSON() }
            return jsonRPCResult(id: responseId, result: ["tools": .array(defs)])

        case "tools/call":
            guard let name = params["name"]?.stringValue, !name.isEmpty else {
                return jsonRPCError(id: responseId, code: -32602, message: "Invalid params: missing tool name")
            }
            let arguments = params["arguments"]?.objectValue ?? [:]
            for provider in providers(for: endpoint) {
                if provider.tools.contains(where: { $0.name == name }) {
                    let result = await provider.callTool(name: name, arguments: arguments)
                    return jsonRPCResult(id: responseId, result: result.toJSON())
                }
            }
            return jsonRPCError(id: responseId, code: -32602, message: "Unknown tool: \(name)")

        default:
            return jsonRPCError(id: responseId, code: -32601, message: "Method not found: \(method)")
        }
    }

    private func jsonRPCResult(id: JSONValue, result: JSONValue) -> JSONValue {
        .object([
            "jsonrpc": "2.0",
            "id": id,
            "result": result,
        ])
    }

    private func jsonRPCError(id: JSONValue, code: Int, message: String) -> JSONValue {
        .object([
            "jsonrpc": "2.0",
            "id": id,
            "error": [
                "code": .int(code),
                "message": .string(message),
            ],
        ])
    }

    private func encodeJSON(_ value: JSONValue) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(value)) ?? Data("{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32603,\"message\":\"Internal encoding error\"}}".utf8)
    }
}
