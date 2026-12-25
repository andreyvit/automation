import Foundation

/// Pure Swift stdio-to-Streamable-HTTP bridge (`Automation --mcp-stdio <mcp|apple-events|apple-contacts|meetings>`).
///
/// Runs before `NSApplication` starts so local stdio MCP clients (such as T3 Code) can talk to the
/// running `Automation.app` HTTP MCP server using its `0600` Bearer token without Node or exposing
/// secrets in process arguments or config files.
enum MCPStdioBridge {
    static func runIfRequested(arguments: [String] = CommandLine.arguments) -> Never? {
        guard let idx = arguments.firstIndex(of: "--mcp-stdio") else { return nil }
        let endpointArg = (idx + 1 < arguments.count) ? arguments[idx + 1] : "mcp"
        let normalizedPath = endpointArg.hasPrefix("/") ? endpointArg : "/\(endpointArg)"
        guard MCPRouter.Endpoint(path: normalizedPath) != nil else {
            fputs("Usage: Automation --mcp-stdio <mcp|apple-events|apple-contacts|meetings>\n", stderr)
            exit(2)
        }
        run(endpointPath: normalizedPath)
    }

    private static func run(endpointPath: String) -> Never {
        let config: MCPServerConfig
        do {
            config = try MCPServerConfig.load()
        } catch {
            fputs("Automation MCP bridge config error: \(error.localizedDescription)\n", stderr)
            exit(1)
        }

        let targetURL = URL(string: "http://127.0.0.1:\(config.port)\(endpointPath)")!
        let session = URLSession(configuration: .ephemeral)
        let semaphore = DispatchSemaphore(value: 0)

        while let line = readLine(strippingNewline: true) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }

            let requestData = Data(trimmed.utf8)
            var request = URLRequest(url: targetURL)
            request.httpMethod = "POST"
            request.timeoutInterval = 60
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
            request.setValue("Bearer \(config.bearerToken)", forHTTPHeaderField: "Authorization")
            request.httpBody = requestData

            var responseData: Data?
            var responseStatus = 0
            var requestError: Error?

            let task = session.dataTask(with: request) { data, response, error in
                responseData = data
                responseStatus = (response as? HTTPURLResponse)?.statusCode ?? 0
                requestError = error
                semaphore.signal()
            }
            task.resume()
            semaphore.wait()

            if let error = requestError {
                emitTransportError(requestData: requestData, message: "Automation.app MCP server unreachable on 127.0.0.1:\(config.port): \(error.localizedDescription)")
                continue
            }

            if responseStatus == 202 {
                // Notification acknowledged; stdio expects no output.
                continue
            }

            if responseStatus != 200 {
                let detail = responseData.flatMap { String(data: $0, encoding: .utf8) } ?? "HTTP \(responseStatus)"
                emitTransportError(requestData: requestData, message: "Automation.app MCP server returned HTTP \(responseStatus): \(detail)")
                continue
            }

            if let body = responseData, !body.isEmpty {
                var out = body
                if out.last != 0x0A { out.append(0x0A) }
                FileHandle.standardOutput.write(out)
            }
        }
        exit(0)
    }

    private static func emitTransportError(requestData: Data, message: String) {
        guard let decoded = try? JSONDecoder().decode(JSONValue.self, from: requestData),
              case .object(let obj) = decoded,
              let id = obj["id"]
        else {
            fputs("\(message)\n", stderr)
            return
        }
        let errorPayload: JSONValue = [
            "jsonrpc": "2.0",
            "id": id,
            "error": [
                "code": -32000,
                "message": .string(message),
            ],
        ]
        if let text = try? JSONValue.encodeToString(errorPayload) {
            FileHandle.standardOutput.write(Data((text + "\n").utf8))
        }
    }
}
