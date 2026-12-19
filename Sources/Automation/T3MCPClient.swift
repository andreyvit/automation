import AppKit
import CryptoKit
import Darwin
import Network

final class T3MCPClient: Sendable {
    enum Failure: LocalizedError {
        case needsAuthorization
        case unavailable(String)

        var errorDescription: String? {
            switch self {
            case .needsAuthorization: "Connect to T3 Code and retry."
            case .unavailable(let message): message
            }
        }
    }

    struct Credentials: Codable, Sendable {
        let clientId: String
        let bearer: String
        let expiresAt: Date?
    }

    protocol CredentialStore: Sendable {
        func read() throws -> Credentials?
        func save(_ credentials: Credentials?) throws
    }

    private let session: URLSession
    private let runtimeURL: URL
    private let credentials: any CredentialStore
    private let openBrowser: @MainActor @Sendable (URL) -> Bool

    init(session: URLSession = URLSession(configuration: .ephemeral),
         runtimeURL: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".t3/userdata/server-runtime.json"),
         credentials: any CredentialStore = T3CredentialFileStore(),
         openBrowser: @escaping @MainActor @Sendable (URL) -> Bool = { NSWorkspace.shared.open($0) }) {
        self.session = session
        self.runtimeURL = runtimeURL
        self.credentials = credentials
        self.openBrowser = openBrowser
    }

    private func origin() throws -> URL {
        struct Runtime: Decodable {
            let origin: URL
            let port: Int
            let pid: Int32
        }
        guard let runtime = try? MeetingStorage.readJSON(Runtime.self, from: runtimeURL),
              (1...65535).contains(runtime.port),
              let host = runtime.origin.host, ["127.0.0.1", "localhost", "[::1]"].contains(host),
              runtime.origin.absoluteString == "http://\(host):\(runtime.port)",
              runtime.pid > 0, kill(runtime.pid, 0) == 0 else {
            throw Failure.unavailable("T3 Code is not running. Start it and retry.")
        }
        return runtime.origin
    }

    private func bearer() throws -> String {
        guard let saved = try credentials.read(), !saved.bearer.isEmpty,
              saved.expiresAt.map({ $0 > Date() }) ?? true else { throw Failure.needsAuthorization }
        return saved.bearer
    }

    func connectionStatus() -> T3ConnectionStatus {
        do {
            _ = try origin()
            _ = try bearer()
            return .connected
        } catch Failure.needsAuthorization {
            return .needsAuthorization
        } catch {
            return .unavailable(error.localizedDescription)
        }
    }

    func authorize() async throws {
        let origin = try origin()
        let resource = origin.appendingPathComponent("mcp").absoluteString
        let protected = try await oauth(origin.appendingPathComponent(".well-known/oauth-protected-resource/mcp"))
        let server = try await oauth(origin.appendingPathComponent(".well-known/oauth-authorization-server"))
        guard protected["resource"] as? String == resource,
              (protected["authorization_servers"] as? [String])?.contains(origin.absoluteString) == true,
              server["issuer"] as? String == origin.absoluteString,
              (server["code_challenge_methods_supported"] as? [String])?.contains("S256") == true else {
            throw Failure.unavailable("Invalid T3 OAuth metadata.")
        }
        func endpoint(_ key: String, path: String) throws -> URL {
            let url = origin.appendingPathComponent("oauth/mcp/\(path)")
            guard server[key] as? String == url.absoluteString else {
                throw Failure.unavailable("Unexpected T3 OAuth endpoint for \(path).")
            }
            return url
        }
        let register = try endpoint("registration_endpoint", path: "register")
        let authorize = try endpoint("authorization_endpoint", path: "authorize")
        let token = try endpoint("token_endpoint", path: "token")

        let state = UUID().uuidString
        let callback = try T3OAuthCallback(state: state, issuer: origin.absoluteString)
        defer { callback.cancel() }
        let redirect = try await callback.start()
        let registration = try await oauth(register, body: JSONSerialization.data(withJSONObject: [
            "client_name": "Automation", "redirect_uris": [redirect], "token_endpoint_auth_method": "none"
        ]))
        guard let clientId = registration["client_id"] as? String, !clientId.isEmpty else {
            throw Failure.unavailable("T3 registration returned no client ID.")
        }
        func base64URL(_ data: Data) -> String {
            data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        }
        let verifier = SymmetricKey(size: .bits256).withUnsafeBytes { base64URL(Data($0)) }
        let challenge = base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        let common = [
            URLQueryItem(name: "client_id", value: clientId), URLQueryItem(name: "redirect_uri", value: redirect),
            URLQueryItem(name: "resource", value: resource)
        ]
        let url = authorize.appending(queryItems: common + [
            URLQueryItem(name: "response_type", value: "code"), URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "code_challenge_method", value: "S256"), URLQueryItem(name: "code_challenge", value: challenge)
        ])
        guard await openBrowser(url) else { throw Failure.unavailable("Could not open T3 Code in the browser.") }
        let (code, connection) = try await callback.receiveCode()
        var connected = false
        defer { T3OAuthCallback.reply(connection, connected: connected) }
        var form = URLComponents()
        form.queryItems = common + [
            URLQueryItem(name: "grant_type", value: "authorization_code"), URLQueryItem(name: "code", value: code),
            URLQueryItem(name: "code_verifier", value: verifier)
        ]
        guard let encoded = form.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B") else {
            throw Failure.unavailable("Cannot encode the T3 token request.")
        }
        let result = try await oauth(token, body: Data(encoded.utf8), contentType: "application/x-www-form-urlencoded")
        guard let access = result["access_token"] as? String, !access.isEmpty else { throw Failure.needsAuthorization }
        let expiresAt = (result["expires_in"] as? Double).map { Date().addingTimeInterval($0) }
        try credentials.save(Credentials(clientId: clientId, bearer: access, expiresAt: expiresAt))
        connected = true
    }

    private func oauth(_ url: URL, body: Data? = nil, contentType: String = "application/json") async throws -> [String: Any] {
        var request = URLRequest(url: url)
        if let body {
            request.httpMethod = "POST"
            request.httpBody = body
            request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await session.data(for: request, delegate: NoRedirects.shared)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let result = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Failure.unavailable("T3 OAuth failed at \(url.path).")
        }
        return result
    }

    func callTool(name: String, arguments: [String: Any]) async throws -> [String: Any] {
        let endpoint = try origin().appendingPathComponent("mcp")
        let token = try bearer()
        var request = URLRequest(url: endpoint)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpMethod = "POST"

        func send(_ method: String, id: Int? = nil, params: [String: Any] = [:]) async throws -> [String: Any] {
            var rpc: [String: Any] = ["jsonrpc": "2.0", "method": method, "params": params]
            rpc["id"] = id
            request.httpBody = try JSONSerialization.data(withJSONObject: rpc)
            let (bytes, response) = try await session.bytes(for: request, delegate: NoRedirects.shared)
            defer { bytes.task.cancel() }
            guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            if let sessionId = http.value(forHTTPHeaderField: "Mcp-Session-Id") {
                request.setValue(sessionId, forHTTPHeaderField: "Mcp-Session-Id")
            }
            if http.statusCode == 401 {
                if try credentials.read()?.bearer == token { try credentials.save(nil) }
                throw Failure.needsAuthorization
            }
            guard (200...299).contains(http.statusCode) else {
                throw Failure.unavailable("T3 \(method) returned HTTP \(http.statusCode).")
            }
            guard let id else { return [:] }
            return try await Self.result(from: bytes, sse: http.mimeType == "text/event-stream", id: id)
        }

        func close() async {
            guard request.value(forHTTPHeaderField: "Mcp-Session-Id") != nil else { return }
            request.httpMethod = "DELETE"
            request.httpBody = nil
            request.timeoutInterval = 5
            _ = try? await session.data(for: request, delegate: NoRedirects.shared)
        }

        do {
            let initialized = try await send("initialize", id: 1, params: [
                "protocolVersion": "2025-06-18", "capabilities": [:],
                "clientInfo": ["name": "Automation", "version": "1.0"]
            ])
            guard let version = initialized["protocolVersion"] as? String else {
                throw Failure.unavailable("T3 did not negotiate an MCP protocol version.")
            }
            request.setValue(version, forHTTPHeaderField: "MCP-Protocol-Version")
            _ = try await send("notifications/initialized")
            let result = try await send("tools/call", id: 2, params: ["name": name, "arguments": arguments])
            if result["isError"] as? Bool == true {
                let message = (result["content"] as? [[String: Any]])?.first?["text"] as? String
                throw Failure.unavailable(message ?? "T3 tool \(name) failed.")
            }
            await close()
            return result
        } catch {
            await close()
            throw error
        }
    }

    private static func result(from bytes: URLSession.AsyncBytes, sse: Bool, id: Int) async throws -> [String: Any] {
        func decode(_ data: Data) throws -> [String: Any]? {
            guard let rpc = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  rpc["id"] as? Int == id, rpc["method"] == nil else { return nil }
            if let error = rpc["error"] as? [String: Any] {
                throw Failure.unavailable(error["message"] as? String ?? "T3 MCP request failed.")
            }
            return rpc["result"] as? [String: Any]
        }
        // Return on the matching event even if the server keeps the stream open.
        var payload = Data()
        var line = Data()
        for try await byte in bytes {
            if !sse { payload.append(byte); continue }
            if byte == 13 { continue }
            if byte != 10 { line.append(byte); continue }
            if line.isEmpty {
                if !payload.isEmpty, let result = try decode(payload) { return result }
                payload.removeAll(keepingCapacity: true)
            } else if line.starts(with: "data:".utf8), line.count > 5 {
                if !payload.isEmpty { payload.append(10) }
                payload.append(line.dropFirst(5))
            }
            line.removeAll(keepingCapacity: true)
        }
        if line.starts(with: "data:".utf8) { payload.append(line.dropFirst(5)) }
        if !payload.isEmpty, let result = try decode(payload) { return result }
        throw Failure.unavailable("Missing T3 MCP response for request \(id).")
    }

    func launchMeetingIngestion(folder: URL, metadata: MeetingMetadata, clientRequestId: String) async throws -> String {
        let result = try await callTool(name: "t3_thread_launch", arguments: [
            "projectId": MeetingPaths.defaultMeProjectId,
            "title": "Meeting \(TranscriptMerger.localDate(metadata.startedAt))",
            "generateTitle": false,
            "modelSelection": ["instanceId": "antigravity", "model": "gemini-4-neon", "options": ["thought_level": "high"]],
            "runtimeMode": "full-access",
            "interactionMode": "default",
            "workspaceStrategy": ["type": "root"],
            "clientRequestId": clientRequestId,
            "message": "Use the ingest-meeting skill on \"\(folder.path)\"."
        ])
        if let content = result["structuredContent"] as? [String: Any],
           let id = content["threadId"] as? String, !id.isEmpty { return id }
        for part in result["content"] as? [[String: Any]] ?? [] {
            if let text = part["text"] as? String,
               let payload = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
               let id = payload["threadId"] as? String, !id.isEmpty { return id }
        }
        throw Failure.unavailable("T3 launch returned no thread ID.")
    }
}

final class NoRedirects: NSObject, URLSessionTaskDelegate {
    static let shared = NoRedirects()

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct T3CredentialFileStore: T3MCPClient.CredentialStore {
    static let defaultURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Automation", isDirectory: true)
        .appendingPathComponent("t3-mcp-credentials.json")

    private let url: URL

    init(url: URL = T3CredentialFileStore.defaultURL) {
        self.url = url
    }

    func read() throws -> T3MCPClient.Credentials? {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else {
            let code = errno
            if code == ENOENT { return nil }
            if code == ELOOP {
                throw T3MCPClient.Failure.unavailable("Refusing to read T3 credentials via a symlink.")
            }
            throw T3MCPClient.Failure.unavailable("Cannot open T3 credentials (\(posix(code).localizedDescription)).")
        }
        defer { Darwin.close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0 else {
            throw T3MCPClient.Failure.unavailable("Cannot stat T3 credentials (\(posix(errno).localizedDescription)).")
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw T3MCPClient.Failure.unavailable("T3 credential file is not a regular file.")
        }
        guard st.st_uid == geteuid() else {
            throw T3MCPClient.Failure.unavailable("T3 credential file is owned by another user.")
        }
        guard (st.st_mode & 0o077) == 0 else {
            throw T3MCPClient.Failure.unavailable("T3 credential file permissions must not be group or world accessible.")
        }

        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if n < 0 {
                if errno == EINTR { continue }
                throw T3MCPClient.Failure.unavailable("Cannot read T3 credentials (\(posix(errno).localizedDescription)).")
            }
            if n == 0 { break }
            data.append(contentsOf: buffer.prefix(n))
        }
        do {
            return try JSONDecoder().decode(T3MCPClient.Credentials.self, from: data)
        } catch {
            throw T3MCPClient.Failure.unavailable("Cannot read T3 credentials (\(error.localizedDescription)).")
        }
    }

    func save(_ credentials: T3MCPClient.Credentials?) throws {
        guard let credentials else {
            do {
                try FileManager.default.removeItem(at: url)
            } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileNoSuchFileError {
                return
            }
            return
        }
        try writeAtomically(try JSONEncoder().encode(credentials))
    }

    private func writeAtomically(_ data: Data) throws {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var dirStat = stat()
        guard lstat(dir.path, &dirStat) == 0 else { throw posix(errno) }
        if (dirStat.st_mode & S_IFMT) == S_IFLNK {
            throw T3MCPClient.Failure.unavailable("T3 credential directory must not be a symlink.")
        }
        guard (dirStat.st_mode & S_IFMT) == S_IFDIR else {
            throw T3MCPClient.Failure.unavailable("T3 credential directory is not a directory.")
        }
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)

        let tmp = dir.appendingPathComponent(".t3-mcp-credentials.\(UUID().uuidString)")
        let fd = Darwin.open(tmp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw posix(errno) }
        var wroteAll = false
        defer {
            Darwin.close(fd)
            if !wroteAll { unlink(tmp.path) }
        }
        try data.withUnsafeBytes { rawBuf in
            var remaining = rawBuf.count
            var ptr = rawBuf.baseAddress!
            while remaining > 0 {
                let written = Darwin.write(fd, ptr, remaining)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw posix(errno)
                }
                if written == 0 {
                    throw T3MCPClient.Failure.unavailable("Cannot write T3 credentials (no progress).")
                }
                remaining -= written
                ptr = ptr.advanced(by: written)
            }
        }
        guard fchmod(fd, 0o600) == 0 else { throw posix(errno) }
        wroteAll = true
        guard rename(tmp.path, url.path) == 0 else {
            unlink(tmp.path)
            throw posix(errno)
        }
    }

    private func posix(_ code: Int32) -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }
}

private final class T3OAuthCallback: Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "Automation.T3OAuthCallback")
    private let ready = AsyncThrowingStream<String, Error>.makeStream()
    private let codes = AsyncThrowingStream<(String, NWConnection), Error>.makeStream()
    private let state: String
    private let issuer: String

    init(state: String, issuer: String) throws {
        self.state = state
        self.issuer = issuer
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: parameters)
    }

    func start() async throws -> String {
        listener.stateUpdateHandler = { [weak self] status in
            guard let self else { return }
            switch status {
            case .ready:
                if let port = listener.port {
                    ready.continuation.yield("http://127.0.0.1:\(port.rawValue)/callback")
                    ready.continuation.finish()
                }
            case .failed(let error):
                ready.continuation.finish(throwing: error)
                codes.continuation.finish(throwing: error)
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { connection.cancel(); return }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 30) { [weak connection] in connection?.cancel() }
            receive(connection, prefix: Data())
        }
        listener.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 300) { [weak self] in
            self?.ready.continuation.finish(throwing: URLError(.timedOut))
            self?.codes.continuation.finish(throwing: URLError(.timedOut))
        }
        for try await redirect in ready.stream { return redirect }
        throw CancellationError()
    }

    func cancel() {
        listener.cancel()
        ready.continuation.finish()
        codes.continuation.finish()
    }

    func receiveCode() async throws -> (String, NWConnection) {
        for try await result in codes.stream { return result }
        throw CancellationError()
    }

    private func receive(_ connection: NWConnection, prefix: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, complete, error in
            guard let self, let data, error == nil else { connection.cancel(); return }
            let request = prefix + data
            guard request.count <= 16384 else { connection.cancel(); return }
            guard let end = request.range(of: Data("\r\n".utf8)) else {
                if complete { connection.cancel() } else { receive(connection, prefix: request) }
                return
            }
            let fields = String(decoding: request[..<end.lowerBound], as: UTF8.self).split(separator: " ")
            guard fields.count == 3, fields[0] == "GET",
                  let url = URLComponents(string: String(fields[1])), url.path == "/callback",
                  let items = url.queryItems else { connection.cancel(); return }
            func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
            guard value("state") == state, value("iss") == issuer else {
                Self.reply(connection, connected: false)
                return
            }
            guard let code = value("code"), !code.isEmpty, value("error") == nil else {
                Self.reply(connection, connected: false)
                codes.continuation.finish(throwing: T3MCPClient.Failure.needsAuthorization)
                return
            }
            codes.continuation.yield((code, connection))
            codes.continuation.finish()
            listener.cancel()
        }
    }

    static func reply(_ connection: NWConnection, connected: Bool) {
        let message = connected ? "Connected to T3 Code — you can close this tab" : "Could not connect to T3 Code. Return to Automation and retry."
        let page = """
        <!doctype html><meta charset="utf-8"><title>Automation</title>
        <style>body{font:20px system-ui;text-align:center;margin:20vh auto;color-scheme:light dark}</style>
        <p>\(message)</p>
        """
        let status = connected ? "200 OK" : "400 Bad Request"
        let response = "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\nCache-Control: no-store\r\nConnection: close\r\nContent-Length: \(page.utf8.count)\r\n\r\n\(page)"
        connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
    }
}
