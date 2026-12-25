import Darwin
import Foundation
import OSLog

enum MCPHTTPServerError: LocalizedError {
    case socketCreationFailed(String, Int32)
    case bindFailed(String, UInt16, Int32)
    case listenFailed(String, UInt16, Int32)

    var errorDescription: String? {
        switch self {
        case .socketCreationFailed(let address, let err):
            "Failed to create socket for \(address): \(String(cString: strerror(err))) (\(err))"
        case .bindFailed(let address, let port, let err):
            "Failed to bind \(address):\(port): \(String(cString: strerror(err))) (\(err))"
        case .listenFailed(let address, let port, let err):
            "Failed to listen on \(address):\(port): \(String(cString: strerror(err))) (\(err))"
        }
    }
}

/// Pure Swift Streamable HTTP/1.1 server for Automation's embedded MCP endpoints.
///
/// Binds explicitly to each configured IPv4/IPv6 address (never `0.0.0.0` or `::`), enforces
/// constant-time Bearer token auth on every route, and routes JSON-RPC 2.0 requests to `MCPRouter`.
final class MCPHTTPServer: @unchecked Sendable {
    static let maxHeaderBytes = 64 * 1024
    static let maxBodyBytes = 4 * 1024 * 1024

    struct BoundEndpoint: Equatable, Sendable {
        var address: String
        var port: UInt16
    }

    private let config: MCPServerConfig
    private let router: MCPRouter
    private let log = Logger(subsystem: "com.andreyvit.Automation", category: "MCP")
    private let acceptQueue = DispatchQueue(label: "Automation.MCP.Accept", qos: .userInitiated)
    private let workerQueue = DispatchQueue(label: "Automation.MCP.Workers", qos: .userInitiated, attributes: .concurrent)

    private let lock = NSLock()
    private var listeners: [(fd: Int32, source: DispatchSourceRead, endpoint: BoundEndpoint)] = []
    private var running = false

    init(config: MCPServerConfig, router: MCPRouter) {
        self.config = config
        self.router = router
    }

    deinit {
        stop()
    }

    var boundEndpoints: [BoundEndpoint] {
        lock.lock()
        defer { lock.unlock() }
        return listeners.map(\.endpoint)
    }

    /// Starts listeners on all configured bind addresses. Rolls back any opened sockets on partial failure.
    func start() throws {
        lock.lock()
        guard !running else {
            lock.unlock()
            return
        }
        lock.unlock()

        let validated = try MCPServerConfig.validateBindAddresses(config.bindAddresses)
        var opened: [(fd: Int32, source: DispatchSourceRead, endpoint: BoundEndpoint)] = []
        var assignedPort = config.port

        do {
            for address in validated {
                let (fd, actualPort) = try openListeningSocket(address: address, port: assignedPort)
                if assignedPort == 0 { assignedPort = actualPort }
                let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: acceptQueue)
                source.setEventHandler { [weak self] in
                    self?.acceptPending(on: fd)
                }
                source.setCancelHandler {
                    Darwin.close(fd)
                }
                opened.append((fd, source, BoundEndpoint(address: address, port: actualPort)))
            }
        } catch {
            for item in opened {
                item.source.cancel()
            }
            throw error
        }

        lock.lock()
        listeners = opened
        running = true
        lock.unlock()

        for item in opened {
            item.source.resume()
        }

        let summary = opened.map { "\($0.endpoint.address):\($0.endpoint.port)" }.joined(separator: ", ")
        log.notice("MCP HTTP server listening on \(summary, privacy: .public) (machine=\(self.config.machine.name, privacy: .public))")
    }

    func stop() {
        lock.lock()
        let active = listeners
        listeners = []
        running = false
        lock.unlock()

        for item in active {
            item.source.cancel()
        }
        if !active.isEmpty {
            log.notice("MCP HTTP server stopped")
        }
    }

    // MARK: - Socket setup

    private func openListeningSocket(address: String, port: UInt16) throws -> (Int32, UInt16) {
        var v4 = in_addr()
        if inet_pton(AF_INET, address, &v4) == 1 {
            guard v4.s_addr != INADDR_ANY else {
                throw MCPConfigError.invalidBindAddress(address)
            }
            let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { throw MCPHTTPServerError.socketCreationFailed(address, errno) }
            configureSocketOptions(fd, ipv6: false)

            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            addr.sin_addr = v4

            let bindRes = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard bindRes == 0 else {
                let err = errno
                Darwin.close(fd)
                throw MCPHTTPServerError.bindFailed(address, port, err)
            }
            guard Darwin.listen(fd, 64) == 0 else {
                let err = errno
                Darwin.close(fd)
                throw MCPHTTPServerError.listenFailed(address, port, err)
            }
            var bound = sockaddr_in()
            var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &bound) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.getsockname(fd, $0, &boundLen)
                }
            }
            return (fd, UInt16(bigEndian: bound.sin_port))
        }

        var v6 = in6_addr()
        if inet_pton(AF_INET6, address, &v6) == 1 {
            let bytes = withUnsafeBytes(of: &v6) { Array($0) }
            guard bytes.contains(where: { $0 != 0 }) else {
                throw MCPConfigError.invalidBindAddress(address)
            }
            let fd = Darwin.socket(AF_INET6, SOCK_STREAM, 0)
            guard fd >= 0 else { throw MCPHTTPServerError.socketCreationFailed(address, errno) }
            configureSocketOptions(fd, ipv6: true)

            var addr = sockaddr_in6()
            addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            addr.sin6_family = sa_family_t(AF_INET6)
            addr.sin6_port = port.bigEndian
            addr.sin6_addr = v6

            let bindRes = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
            guard bindRes == 0 else {
                let err = errno
                Darwin.close(fd)
                throw MCPHTTPServerError.bindFailed(address, port, err)
            }
            guard Darwin.listen(fd, 64) == 0 else {
                let err = errno
                Darwin.close(fd)
                throw MCPHTTPServerError.listenFailed(address, port, err)
            }
            var bound = sockaddr_in6()
            var boundLen = socklen_t(MemoryLayout<sockaddr_in6>.size)
            _ = withUnsafeMutablePointer(to: &bound) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.getsockname(fd, $0, &boundLen)
                }
            }
            return (fd, UInt16(bigEndian: bound.sin6_port))
        }

        throw MCPConfigError.invalidBindAddress(address)
    }

    private func configureSocketOptions(_ fd: Int32, ipv6: Bool) {
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
        if ipv6 {
            setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &yes, socklen_t(MemoryLayout<Int32>.size))
        }
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
    }

    private func acceptPending(on listenFD: Int32) {
        while true {
            var storage = sockaddr_storage()
            var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let clientFD = withUnsafeMutablePointer(to: &storage) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(listenFD, $0, &len)
                }
            }
            if clientFD < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK { break }
                break
            }

            // Ensure blocking I/O with sane timeouts on accepted connection.
            let flags = fcntl(clientFD, F_GETFL, 0)
            if flags >= 0 {
                _ = fcntl(clientFD, F_SETFL, flags & ~O_NONBLOCK)
            }
            var yes: Int32 = 1
            setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
            var timeout = timeval(tv_sec: 30, tv_usec: 0)
            setsockopt(clientFD, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            setsockopt(clientFD, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

            workerQueue.async { [weak self] in
                self?.handleConnection(clientFD)
            }
        }
    }

    // MARK: - Connection & HTTP parsing

    private struct HTTPRequest {
        var method: String
        var target: String
        var headers: [String: String]
        var body: Data
    }

    private enum ParseError: Error {
        case badRequest(String)
        case payloadTooLarge
        case incomplete
    }

    private func handleConnection(_ fd: Int32) {
        let request: HTTPRequest
        do {
            request = try readHTTPRequest(from: fd)
        } catch ParseError.payloadTooLarge {
            writeResponse(fd: fd, status: 413, reason: "Payload Too Large",
                          headers: ["Content-Type": "application/json"],
                          body: Data("{\"error\":\"payload_too_large\"}".utf8))
            Darwin.close(fd)
            return
        } catch ParseError.incomplete {
            Darwin.close(fd)
            return
        } catch {
            writeResponse(fd: fd, status: 400, reason: "Bad Request",
                          headers: ["Content-Type": "application/json"],
                          body: Data("{\"error\":\"bad_request\"}".utf8))
            Darwin.close(fd)
            return
        }

        // Enforce Bearer auth on every route before dispatching or revealing route existence.
        guard MCPServerConfig.isAuthorized(authorizationHeader: request.headers["authorization"],
                                           expectedToken: config.bearerToken) else {
            writeResponse(fd: fd, status: 401, reason: "Unauthorized",
                          headers: [
                            "Content-Type": "application/json",
                            "WWW-Authenticate": "Bearer",
                          ],
                          body: Data("{\"error\":\"unauthorized\"}".utf8))
            Darwin.close(fd)
            return
        }

        let pathOnly = request.target.split(separator: "?").first.map(String.init) ?? request.target
        let normalizedPath = pathOnly.hasSuffix("/") && pathOnly.count > 1 ? String(pathOnly.dropLast()) : pathOnly

        if normalizedPath == "/health" {
            guard request.method == "GET" else {
                writeResponse(fd: fd, status: 405, reason: "Method Not Allowed",
                              headers: ["Allow": "GET", "Content-Type": "application/json"],
                              body: Data("{\"error\":\"method_not_allowed\"}".utf8))
                Darwin.close(fd)
                return
            }
            let payload: JSONValue = [
                "ok": true,
                "app": "Automation",
                "machine": .string(config.machine.name),
                "endpoints": ["/mcp", "/apple-events", "/apple-contacts", "/meetings"],
                "tools": .array(router.toolNames(for: .all).map { .string($0) }),
            ]
            let body = (try? JSONValue.encodeToString(payload)).map { Data($0.utf8) } ?? Data("{\"ok\":true}".utf8)
            writeResponse(fd: fd, status: 200, reason: "OK",
                          headers: ["Content-Type": "application/json"],
                          body: body)
            Darwin.close(fd)
            return
        }

        guard let endpoint = MCPRouter.Endpoint(path: normalizedPath) else {
            writeResponse(fd: fd, status: 404, reason: "Not Found",
                          headers: ["Content-Type": "application/json"],
                          body: Data("{\"error\":\"not_found\"}".utf8))
            Darwin.close(fd)
            return
        }

        switch request.method {
        case "GET":
            writeResponse(fd: fd, status: 405, reason: "Method Not Allowed",
                          headers: ["Allow": "POST, DELETE", "Content-Type": "application/json"],
                          body: Data("{\"error\":\"method_not_allowed\"}".utf8))
            Darwin.close(fd)
            return

        case "DELETE":
            writeResponse(fd: fd, status: 200, reason: "OK",
                          headers: ["Content-Type": "application/json"],
                          body: Data("{\"ok\":true}".utf8))
            Darwin.close(fd)
            return

        case "POST":
            Task {
                defer { Darwin.close(fd) }
                let (statusCode, body) = await self.router.handleHTTPBody(request.body, endpoint: endpoint)
                if statusCode == 202 {
                    self.writeResponse(fd: fd, status: 202, reason: "Accepted", headers: [:], body: Data())
                } else {
                    self.writeResponse(fd: fd, status: statusCode, reason: "OK",
                                       headers: ["Content-Type": "application/json"],
                                       body: body ?? Data())
                }
            }

        default:
            writeResponse(fd: fd, status: 405, reason: "Method Not Allowed",
                          headers: ["Allow": "POST, DELETE", "Content-Type": "application/json"],
                          body: Data("{\"error\":\"method_not_allowed\"}".utf8))
            Darwin.close(fd)
        }
    }

    private func readHTTPRequest(from fd: Int32) throws -> HTTPRequest {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 16 * 1024)
        let headerSeparator = Data([13, 10, 13, 10]) // \r\n\r\n

        var headerEndRange: Range<Data.Index>?
        while headerEndRange == nil {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n < 0 {
                if errno == EINTR { continue }
                throw ParseError.incomplete
            }
            if n == 0 {
                throw ParseError.incomplete
            }
            buffer.append(contentsOf: chunk[0..<n])
            if let range = buffer.range(of: headerSeparator) {
                headerEndRange = range
                break
            }
            if buffer.count > Self.maxHeaderBytes {
                throw ParseError.payloadTooLarge
            }
        }

        guard let headerRange = headerEndRange else {
            throw ParseError.incomplete
        }

        let headerData = buffer[..<headerRange.lowerBound]
        guard let headerString = String(data: headerData, encoding: .utf8) ?? String(data: headerData, encoding: .isoLatin1) else {
            throw ParseError.badRequest("invalid header encoding")
        }

        let lines = headerString.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            throw ParseError.badRequest("missing request line")
        }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2 else {
            throw ParseError.badRequest("malformed request line")
        }
        let method = String(parts[0]).uppercased()
        let target = String(parts[1])

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if !key.isEmpty {
                headers[key] = val
            }
        }

        var bodyBuffer = Data(buffer[headerRange.upperBound...])
        let transferEncoding = headers["transfer-encoding"]?.lowercased() ?? ""

        let body: Data
        if transferEncoding.contains("chunked") {
            body = try readChunkedBody(fd: fd, initial: bodyBuffer)
        } else if let clString = headers["content-length"], let contentLength = Int(clString), contentLength >= 0 {
            if contentLength > Self.maxBodyBytes {
                throw ParseError.payloadTooLarge
            }
            while bodyBuffer.count < contentLength {
                let remaining = contentLength - bodyBuffer.count
                let n = Darwin.read(fd, &chunk, min(chunk.count, remaining))
                if n < 0 {
                    if errno == EINTR { continue }
                    throw ParseError.incomplete
                }
                if n == 0 {
                    throw ParseError.incomplete
                }
                bodyBuffer.append(contentsOf: chunk[0..<n])
            }
            body = bodyBuffer.prefix(contentLength)
        } else {
            body = Data()
        }

        return HTTPRequest(method: method, target: target, headers: headers, body: body)
    }

    private func readChunkedBody(fd: Int32, initial: Data) throws -> Data {
        var raw = initial
        var result = Data()
        var scratch = [UInt8](repeating: 0, count: 16 * 1024)
        let crlf = Data([13, 10])

        func ensure(_ needed: Int) throws {
            while raw.count < needed {
                let n = Darwin.read(fd, &scratch, scratch.count)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw ParseError.incomplete
                }
                if n == 0 { throw ParseError.incomplete }
                raw.append(contentsOf: scratch[0..<n])
                if result.count + raw.count > Self.maxBodyBytes + 4096 {
                    throw ParseError.payloadTooLarge
                }
            }
        }

        while true {
            var lineEnd = raw.range(of: crlf)
            while lineEnd == nil {
                try ensure(raw.count + 1)
                lineEnd = raw.range(of: crlf)
            }
            guard let endRange = lineEnd else { throw ParseError.incomplete }
            let sizeLine = String(decoding: raw[..<endRange.lowerBound], as: UTF8.self)
                .split(separator: ";").first.map(String.init)?
                .trimmingCharacters(in: .whitespaces) ?? ""
            guard let chunkSize = Int(sizeLine, radix: 16), chunkSize >= 0 else {
                throw ParseError.badRequest("invalid chunk size")
            }
            raw.removeSubrange(..<endRange.upperBound)
            if chunkSize == 0 {
                break
            }
            if result.count + chunkSize > Self.maxBodyBytes {
                throw ParseError.payloadTooLarge
            }
            try ensure(chunkSize + 2)
            result.append(raw.prefix(chunkSize))
            raw.removeSubrange(..<(chunkSize + 2))
        }
        return result
    }

    private func writeResponse(fd: Int32, status: Int, reason: String, headers: [String: String], body: Data) {
        var response = "HTTP/1.1 \(status) \(reason)\r\n"
        response += "Content-Length: \(body.count)\r\n"
        response += "Connection: close\r\n"
        response += "Cache-Control: no-store\r\n"
        for (key, value) in headers.sorted(by: { $0.key < $1.key }) {
            response += "\(key): \(value)\r\n"
        }
        response += "\r\n"

        var wire = Data(response.utf8)
        wire.append(body)

        wire.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var remaining = rawBuf.count
            var ptr = base
            while remaining > 0 {
                let written = Darwin.write(fd, ptr, remaining)
                if written < 0 {
                    if errno == EINTR { continue }
                    break
                }
                remaining -= written
                ptr = ptr.advanced(by: written)
            }
        }
    }
}
