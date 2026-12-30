import Foundation
import ImageIO

struct MessageHTTPFailure: Error {
    let status: Int
    let retryAfter: Date?

    let rejected: Bool
    var transient: Bool { status == 408 || status == 429 || (500...599).contains(status) }

    init(_ response: HTTPURLResponse, data: Data = Data(), now: Date = Date()) {
        let body = try? JSONDecoder().decode([String: [String: String]].self, from: data)
        rejected = response.statusCode == 503 && body?["error"]?["code"] == "dispatch_rejected"
        status = response.statusCode
        let value = response.value(forHTTPHeaderField: "Retry-After") ?? ""
        if let seconds = UInt32(value) {
            retryAfter = now.addingTimeInterval(Double(seconds))
        } else if !value.isEmpty {
            let parser = DateFormatter()
            parser.locale = Locale(identifier: "en_US_POSIX")
            parser.timeZone = TimeZone(secondsFromGMT: 0)
            parser.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
            retryAfter = parser.date(from: value)
        } else {
            retryAfter = nil
        }
    }
}

// URLSession serializes delegate callbacks. Bound updates to ten per second
// and leave the last five percent for a validated server receipt.
final class PhotoTransferDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let report: @Sendable (Double) -> Void
    private let expected: Int64
    private var last: ContinuousClock.Instant?
    private var sent: Int64 = 0

    init(bytes: Int, report: @escaping @Sendable (Double) -> Void) {
        expected = Int64(bytes)
        self.report = report
    }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        task.priority = URLSessionTask.lowPriority
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        guard expected > 0, totalBytesSent > sent, sent < expected else { return }
        let now = ContinuousClock.now
        if let last, totalBytesSent < expected, last.duration(to: now) < .milliseconds(100) { return }
        last = now
        sent = min(totalBytesSent, expected)
        report(0.95 * Double(sent) / Double(expected))
    }
}

protocol PhotoMessageTransport: Sendable {
    func dispatchPhoto(threadId: String, routeID: String, text: String, commandId: String, messageId: String,
                       jpeg: Data, progress: @escaping @Sendable (Double) -> Void) async throws -> T3DispatchResult
}

public enum PhotoSendError: LocalizedError {
    case unavailable, sending, invalidImage, failed

    public var errorDescription: String? {
        switch self {
        case .unavailable: return "Return to the original chat to send this photo."
        case .sending: return "A photo is already sending."
        case .invalidImage: return "Choose a smaller JPEG photo."
        case .failed: return "Couldn’t confirm delivery. Try sending the photo again."
        }
    }
}


protocol BotLiveHistorySource: BotHistorySource {
    func observeHistory(botId: String, onFailure: @escaping @Sendable () async -> Void,
                        _ receive: @escaping @Sendable (BotHistorySnapshot) async -> Void) async
}

public struct BotQuestion: Codable, Equatable, Sendable {
    public let requestId, text: String
}

enum BotQuestionError: Error { case stale }

protocol BotQuestionTransport: Sendable {
    func answerQuestion(botId: String, requestId: String, text: String) async throws
}

struct BotHistorySnapshot: Sendable {
    let working: Bool?
    let question: BotQuestion?
    let turns: [VoiceTurn]
    let newAssistantIds: Set<String>
    let isBaseline: Bool

    init(turns: [VoiceTurn], newAssistantIds: Set<String>, isBaseline: Bool = false, question: BotQuestion? = nil, working: Bool? = nil) {
        self.working = working
        self.question = question
        self.turns = turns
        self.newAssistantIds = newAssistantIds
        self.isBaseline = isBaseline
    }
}

/// The voice engine calls its local routing key threadId. Only bot IDs cross the wire.
protocol RoutedVoiceTransport: Sendable {
    func dispatchVoice(_ item: VoiceOutboxItem, threadId: String) async throws -> T3DispatchResult
}

public actor MobileBotTransport: T3VoiceTransport, RoutedVoiceTransport, BotLiveHistorySource, PhotoMessageTransport {
    private struct Message: Encodable {
        let commandId, messageId, text: String
        let imageJPEGBase64: String?
        let routeId: String?
    }
    private struct Receipt: Decodable { let runId: String; let queued: Bool; let userMessageId: String? }
    struct Update: Decodable {
        let messageId: String?
        let type: String
        let text: String?
        let openURL: String?
        let navigation: NavigatorDestination?

        enum Keys: CodingKey { case type, text, openURL, navigation, messageId }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Keys.self)
            type = try fields.decode(String.self, forKey: .type)
            messageId = try? fields.decode(String.self, forKey: .messageId)
            text = try fields.decodeIfPresent(String.self, forKey: .text)
            // A malformed destination must neither discard the answer nor open an alternate app.
            navigation = try? fields.decode(NavigatorDestination.self, forKey: .navigation)
            openURL = fields.contains(.navigation) ? nil : try? fields.decode(String.self, forKey: .openURL)
        }
    }
    private let origin: URL
    private let token: String
    private let session: URLSession
    private let photoSession: URLSession
    // Long-lived run and device streams must not occupy the connections
    // needed to load the selected chat or its one-shot recovery request.
    private let historySession: URLSession
    private let snapshotSession: URLSession
    private var observers: [UUID: AsyncStream<T3RunEvent>.Continuation] = [:]
    private var streams: [String: Task<Void, Never>] = [:]
    private var historyStreams: [UUID: Task<Void, Never>] = [:]
    private var owners: [String: String] = [:]
    private var generation = 0
    public private(set) var isConnected = false

    private let photos: (any MobilePhotoSource)?
    public init(origin: URL, token: String, photos: (@Sendable () -> any MobilePhotoSource)? = nil, probeHandler: (@MainActor @Sendable (URL) -> String)? = nil) {
        self.init(origin: origin, token: token, configuration: .ephemeral, photos: photos, probeHandler: probeHandler)
    }

    init(origin: URL, token: String, configuration config: URLSessionConfiguration, photos: (@Sendable () -> any MobilePhotoSource)? = nil, probeHandler: (@MainActor @Sendable (URL) -> String)? = nil) {
        self.photos = photos?()
        self.probeHandler = probeHandler
        self.origin = origin
        self.token = token
        config.urlCache = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        historySession = URLSession(configuration: config, delegate: SkirosNoRedirectSessionDelegate(), delegateQueue: nil)
        snapshotSession = URLSession(configuration: config, delegate: SkirosNoRedirectSessionDelegate(), delegateQueue: nil)
        photoSession = URLSession(configuration: config, delegate: SkirosNoRedirectSessionDelegate(), delegateQueue: nil)
        session = URLSession(configuration: config, delegate: SkirosNoRedirectSessionDelegate(), delegateQueue: nil)
    }

    deinit {
        session.invalidateAndCancel()
        photoSession.invalidateAndCancel()
        historySession.invalidateAndCancel()
        snapshotSession.invalidateAndCancel()
    }

    public func makeEventStream() -> AsyncStream<T3RunEvent> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<T3RunEvent>.makeStream()
        observers[id] = continuation
        continuation.onTermination = { [weak self] _ in Task { await self?.remove(id) } }
        return stream
    }

    private func remove(_ id: UUID) { observers[id] = nil }
    private func emit(_ event: T3RunEvent) { for observer in observers.values { observer.yield(event) } }

    private func request(_ parts: String...) throws -> URLRequest {
        guard origin.scheme == "https", !token.isEmpty else { throw URLError(.badURL) }
        var url = origin
        for part in parts {
            guard !part.isEmpty, part != ".", part != ".." else { throw URLError(.badURL) }
            url.append(component: part)
        }
        var request = URLRequest(url: url)
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        return request
    }

    private func validate(_ response: URLResponse) throws {
        let status = (response as? HTTPURLResponse)?.statusCode
        if status == 401 {
            isConnected = false
            emit(.authExpired)
            throw URLError(.userAuthenticationRequired)
        }
        guard status == 200 else { throw URLError(.badServerResponse) }
    }

    public func connect() async throws {
        let epoch = generation
        let (_, response) = try await session.data(for: request("healthz"))
        guard epoch == generation else { throw CancellationError() }
        try validate(response)
        isConnected = true
        emit(.reconnected)
    }

    public func disconnect() {
        generation += 1
        isConnected = false
        for task in streams.values { task.cancel() }
        streams.removeAll()
        owners.removeAll()
        for task in historyStreams.values { task.cancel() }
        historyStreams.removeAll()
    }

    public func reconnectAndResubscribe() async throws { try await connect() }
    public func subscribeThread(threadId: String, afterSequence: Int?) -> String { threadId }
    public func waitUntilSynchronized(threadId: String) {}

    public func dispatchUserMessage(threadId: String, text: String, commandId: String, messageId: String) async throws -> T3DispatchResult {
        try await sendText(threadId, text, commandId, messageId, routeID: nil)
    }

    func dispatchVoice(_ item: VoiceOutboxItem, threadId: String) async throws -> T3DispatchResult {
        guard !item.routeId.isEmpty else { throw URLError(.badURL) }
        return try await sendText(threadId, item.wrappedText, item.commandId, item.messageId, routeID: item.routeId)
    }

    private func sendText(_ threadId: String, _ text: String, _ commandId: String, _ messageId: String,
                          routeID: String?) async throws -> T3DispatchResult {
        var post = try messageRequest(threadId)
        post.networkServiceType = .responsiveData
        post.httpBody = try Self.body(text, commandId, messageId, routeID: routeID)
        let epoch = generation
        let start = ContinuousClock.now
        let (data, response) = try await session.data(for: post)
        guard epoch == generation else { throw CancellationError() }
        return try accept(data, response, threadId, commandId, messageId, start)
    }

    func dispatchPhoto(threadId: String, routeID: String, text: String, commandId: String, messageId: String,
                       jpeg: Data, progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> T3DispatchResult {
        guard !routeID.isEmpty else { throw PhotoSendError.unavailable }
        let epoch = generation
        var post = try messageRequest(threadId)
        post.networkServiceType = .background
        let encoding = Task.detached(priority: .utility) {
            try Task.checkCancellation()
            return try Self.photoBody(jpeg, routeID, text, commandId, messageId)
        }
        let bytes = try await withTaskCancellationHandler { try await encoding.value } onCancel: { encoding.cancel() }
        try Task.checkCancellation()
        guard epoch == generation else { throw CancellationError() }
        post.httpBody = bytes
        let delegate = PhotoTransferDelegate(bytes: bytes.count, report: progress)
        let start = ContinuousClock.now
        let (data, response) = try await photoSession.data(for: post, delegate: delegate)
        guard epoch == generation else { throw CancellationError() }
        return try accept(data, response, threadId, commandId, messageId, start)
    }

    private static func photoBody(_ jpeg: Data, _ routeID: String, _ text: String, _ commandId: String,
                                  _ messageId: String) throws -> Data {
        guard jpeg.count <= 4 * 1024 * 1024,
              let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
              CGImageSourceGetType(source) as String? == "public.jpeg",
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = info[kCGImagePropertyPixelWidth] as? Int,
              let height = info[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= 16_000_000 / height else { throw PhotoSendError.invalidImage }
        return try body(text, commandId, messageId, jpeg: jpeg, routeID: routeID)
    }

    private func messageRequest(_ threadId: String) throws -> URLRequest {
        var post = try request("v1", "mobile", "bots", threadId, "messages")
        post.httpMethod = "POST"
        post.setValue("1", forHTTPHeaderField: "X-Mobile-Accepted-Receipt")
        post.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return post
    }

    private static func body(_ text: String, _ commandId: String, _ messageId: String,
                             jpeg: Data? = nil, routeID: String? = nil) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        return try encoder.encode(Message(commandId: commandId, messageId: messageId, text: text,
                                          imageJPEGBase64: jpeg?.base64EncodedString(), routeId: routeID))
    }

    private func accept(_ data: Data, _ response: URLResponse, _ threadId: String, _ commandId: String,
                        _ messageId: String, _ start: ContinuousClock.Instant) throws -> T3DispatchResult {
        let epoch = generation
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            if http.statusCode == 202 {
                struct Accepted: Decodable { let accepted: Bool; let userMessageId: String }
                let receipt = try JSONDecoder().decode(Accepted.self, from: data)
                guard receipt.accepted, !receipt.userMessageId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                else { throw URLError(.cannotParseResponse) }
                VoiceDiagnostics.record("accepted", "\(messageId) HTTP 202 \(start.duration(to: .now))")
                return T3DispatchResult(commandId: commandId, messageId: messageId, sequence: 0,
                                        userMessageId: receipt.userMessageId)
            }
            if http.statusCode == 401 { try validate(response) }
            throw MessageHTTPFailure(http, data: data)
        }
        try validate(response)
        let receipt = try JSONDecoder().decode(Receipt.self, from: data)
        guard !receipt.runId.isEmpty else { throw URLError(.cannotParseResponse) }
        let run = receipt.runId
        VoiceDiagnostics.record("accepted", "\(messageId) \(run) \(start.duration(to: .now))")
        var get = try request("v1", "mobile", "bots", threadId, "runs", run)
        get.setValue("1", forHTTPHeaderField: "X-Mobile-Questions")
        // Steering transfers the final answer to the latest message on the same run.
        owners[run] = messageId
        emit(.working(threadId: threadId, runId: run, userMessageId: messageId))
        if streams[run] == nil {
            streams[run] = Task { await self.follow(get, bot: threadId, run: run, epoch: epoch) }
        }
        return T3DispatchResult(commandId: commandId, messageId: messageId, sequence: 0,
                                userMessageId: receipt.userMessageId, runId: run)
    }

    private let probeHandler: (@MainActor @Sendable (URL) -> String)?

    struct ProbeReply: Codable {
        let requestId: String
        let status: String
    }

    func deviceReply(_ query: MobilePhotoRequest, source: any MobilePhotoSource) async throws -> Data? {
        let encoder = JSONEncoder()
        if let type = query.type {
            guard type == "canOpenURL" else { return nil }
            var status = "unknown"
            if let url = query.url.flatMap(VoicePromptBuilder.mobileLink), let probeHandler {
                status = await probeHandler(url)
            }
            return try encoder.encode(ProbeReply(requestId: query.requestId, status: status))
        }
        guard query.url == nil else { return nil }
        let reply = await source.reply(to: query)
        guard reply.requestId == query.requestId else { return nil }
        let body = try encoder.encode(reply)
        return body.count < 8 * 1024 * 1024 ? body :
            try encoder.encode(MobilePhotoReply(query, error: "Request a smaller image."))
    }

    public func serveDeviceRequests() async {
        guard let source = photos else { return }
        let epoch = generation
        while !Task.isCancelled, epoch == generation {
            do {
                var get = try request("v1", "mobile", "photo-requests")
                get.url?.append(queryItems: [.init(name: "device", value: "1")])
                if probeHandler != nil { get.setValue("1", forHTTPHeaderField: "X-Mobile-Probes") }
                get.timeoutInterval = 65
                let (data, response) = try await session.data(for: get)
                try Task.checkCancellation()
                let code = (response as? HTTPURLResponse)?.statusCode
                if code == 204 { continue }
                if code == 408 || code == 429 || (code ?? 0) >= 500 { throw URLError(.badServerResponse) }
                guard code == 200 else { return }
                let query = try JSONDecoder().decode(MobilePhotoRequest.self, from: data)
                guard epoch == generation, !query.requestId.isEmpty else { continue }
                guard let body = try await deviceReply(query, source: source) else { continue }
                try Task.checkCancellation()
                guard epoch == generation else { return }
                var post = try request("v1", "mobile", "photo-replies")
                post.httpMethod = "POST"
                post.setValue("application/json", forHTTPHeaderField: "Content-Type")
                post.httpBody = body
                let (_, result) = try await session.data(for: post)
                if (result as? HTTPURLResponse)?.statusCode == 401 { return }
            } catch {
                guard !Task.isCancelled else { return }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private func follow(_ get: URLRequest, bot: String, run: String, epoch: Int) async {
        guard epoch == generation, !Task.isCancelled else { return }
        let started = ContinuousClock.now
        var message: String { owners[run] ?? "" }
        defer {
            if epoch == generation {
                owners[run] = nil
                streams[run] = nil
            }
        }
        // A broken stream resumes the same run. Never resubmit an accepted message.
        var delay = 0
        while !Task.isCancelled, epoch == generation {
            do {
                if delay > 0 { try await Task.sleep(for: .seconds(delay)) }
                try Task.checkCancellation()
                let (bytes, response) = try await session.bytes(for: get)
                try Task.checkCancellation()
                if let status = (response as? HTTPURLResponse)?.statusCode,
                   (400..<500).contains(status), ![401, 408, 429].contains(status) {
                    emit(.failed(threadId: bot, runId: run, userMessageId: message,
                                 reason: "The server cannot retrieve this reply (HTTP \(status))."))
                    return
                }
                try validate(response)
                for try await line in bytes.lines {
                    try Task.checkCancellation()
                    let event = try JSONDecoder().decode(Update.self, from: Data(line.utf8))
                    delay = 0
                    switch event.type {
                    case "progress":
                        if let id = event.messageId, !id.isEmpty, let text = event.text,
                           !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            emit(.commentary(threadId: bot, runId: run, userMessageId: message, messageId: id, text: text))
                        }
                    case "completed":
                        guard let answer = event.text else { throw URLError(.cannotParseResponse) }
                        VoiceDiagnostics.record("run.completed", "\(message) \(started.duration(to: .now))")
                        emit(.completed(threadId: bot, runId: run, userMessageId: message, answerText: answer, openURL: event.openURL, navigation: event.navigation, messageId: event.messageId))
                        return
                    case "failed":
                        emit(.failed(threadId: bot, runId: run, userMessageId: message, reason: event.text ?? "Bot failed"))
                        return
                    default: continue
                    }
                }
            } catch {
                if Task.isCancelled { return }
                VoiceDiagnostics.record("stream.error", "\(message) \((error as NSError).code)")
                if (error as? URLError)?.code == .userAuthenticationRequired || error is DecodingError { break }
            }
            // Keep the accepted run alive through network changes. A progress
            // heartbeat resets the delay. Disconnect cancels the sleep and GET.
            delay = min(30, max(1, delay * 2))
        }
        guard epoch == generation, !Task.isCancelled else { return }
        emit(.failed(threadId: bot, runId: run, userMessageId: message, reason: "Lost connection to the reply. Your message was accepted."))
    }
}

public struct MobileVoiceState: Decodable, Sendable {
    public let speedTenths: Int
    public let botId: String
    public let switchRevision: Int
}

extension MobileBotTransport {
    private struct History: Decodable {
        struct Message: Decodable {
            let id, role, text, createdAt: String
            let runId: String?
        }
        let type: String?
        let question: BotQuestion?
        let working: Bool?
        let newAssistantIds: [String]?
        let messages: [Message]
    }

    public func history(botId: String) async throws -> [VoiceTurn] {
        let epoch = generation
        var get = try request("v1", "mobile", "bots", botId, "messages")
        get.timeoutInterval = 14
        let (data, response) = try await snapshotSession.data(for: get)
        guard epoch == generation, !Task.isCancelled else { throw CancellationError() }
        try validate(response)
        let history = try JSONDecoder().decode(History.self, from: data)
        return Self.turns(history, botId: botId)
    }

    private static func turns(_ history: History, botId: String) -> [VoiceTurn] {
        var seen = Set<String>()
        return history.messages.compactMap { message in
            guard let role = VoiceTurn.Role(rawValue: message.role),
                  !message.id.isEmpty, !message.text.isEmpty, seen.insert(message.id).inserted else { return nil }
            let date = (try? Date(message.createdAt, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
                ?? (try? Date(message.createdAt, strategy: .iso8601)) ?? .distantPast
            // Both history endpoints already removed voice metadata. Remaining markup is user text.
            let split = role == .user
                ? SplitVoiceText(spoken: message.text, full: message.text)
                : VoiceTextSplitter.split(message.text)
            return VoiceTurn(id: "history-\(botId.utf8.count)-\(botId)-\(message.id)", role: role, botId: botId,
                             fullText: split.full,
                             spokenText: split.spoken, createdAt: date,
                             runId: message.runId, canonicalMessageId: message.id)
        }
    }

    func observeHistory(botId: String, onFailure: @escaping @Sendable () async -> Void = {},
                        _ receive: @escaping @Sendable (BotHistorySnapshot) async -> Void) async {
        guard !Task.isCancelled,
              let get = try? request("v1", "mobile", "bots", botId, "messages", "live") else { return }
        let id = UUID()
        let task = Task { await followHistory(get, botId: botId, onFailure: onFailure, receive: receive) }
        historyStreams[id] = task
        defer { historyStreams[id] = nil }
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func followHistory(_ get: URLRequest, botId: String, onFailure: @Sendable () async -> Void,
                               receive: @Sendable (BotHistorySnapshot) async -> Void) async {
        var delay = 1
        while !Task.isCancelled {
            let started = ContinuousClock.now
            do {
                let (bytes, response) = try await historySession.bytes(for: get)
                defer { bytes.task.cancel() }
                try Task.checkCancellation()
                if let status = (response as? HTTPURLResponse)?.statusCode,
                   (400..<500).contains(status), ![401, 408, 429].contains(status) {
                    VoiceDiagnostics.record("history.failure", "\(botId) live HTTP \(status)")
                    return
                }
                try validate(response)
                // Each connection starts with a silent baseline, even after a gap.
                var isBaseline = true
                var suppressed = Set<String>()
                for try await line in bytes.lines {
                    try Task.checkCancellation()
                    guard line != "{}" else { continue }
                    let snapshot = try JSONDecoder().decode(History.self, from: Data(line.utf8))
                    guard snapshot.type == "snapshot" else { continue }
                    let turns = Self.turns(snapshot, botId: botId)
                    let ids = Set(turns.compactMap { $0.role == .assistant ? $0.canonicalMessageId : nil })
                    var fresh = Set<String>()
                    if isBaseline {
                        VoiceDiagnostics.record("history.live", "\(botId) count=\(turns.count) bytes=\(line.utf8.count) \(started.duration(to: .now))")
                        suppressed = ids
                    } else {
                        delay = 1
                        // A reply can appear before its newAssistantIds notification.
                        fresh = ids.intersection(snapshot.newAssistantIds ?? []).subtracting(suppressed)
                        suppressed.formUnion(fresh)
                    }
                    await receive(BotHistorySnapshot(turns: turns, newAssistantIds: fresh, isBaseline: isBaseline,
                                                     question: snapshot.question, working: snapshot.working))
                    isBaseline = false
                }
                guard !Task.isCancelled else { return }
                VoiceDiagnostics.record("history.failure", "\(botId) live EOF")
            } catch {
                guard !Task.isCancelled else { return }
                VoiceDiagnostics.record("history.failure", "\(botId) live \((error as NSError).code)")
                if (error as? URLError)?.code == .userAuthenticationRequired { return }
            }
            await onFailure()
            VoiceDiagnostics.record("history.retry", "\(botId) live delay=\(delay)")
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            delay = min(30, delay * 2)
        }
    }

    public func updateState(speedTenths: Int? = nil, botId: String? = nil) async throws -> MobileVoiceState {
        struct Patch: Encodable { let speedTenths: Int?; let botId: String? }
        var patch = try request("v1", "mobile", "state")
        patch.httpMethod = "PATCH"
        patch.setValue("application/json", forHTTPHeaderField: "Content-Type")
        patch.httpBody = try JSONEncoder().encode(Patch(speedTenths: speedTenths, botId: botId))
        let (data, response) = try await session.data(for: patch)
        try validate(response)
        return try JSONDecoder().decode(MobileVoiceState.self, from: data)
    }

    public func observeState(_ receive: @Sendable (MobileVoiceState) async -> Void) async throws {
        let (bytes, response) = try await session.bytes(for: request("v1", "mobile", "state"))
        defer { bytes.task.cancel() }
        try validate(response)
        for try await line in bytes.lines {
            try Task.checkCancellation()
            guard line != "{}" else { continue }
            let state = try JSONDecoder().decode(MobileVoiceState.self, from: Data(line.utf8))
            await receive(state)
        }
    }
}

public struct NavigatorDestination: Decodable, Sendable, Equatable {
    let latitude: Double
    let longitude: Double

    var url: URL? {
        guard (-90...90).contains(latitude), (-180...180).contains(longitude) else { return nil }
        return URL(string: "yandexnavi://build_route_on_map?lat_to=\(latitude)&lon_to=\(longitude)")
    }
}

extension MobileBotTransport: BotQuestionTransport {
    func answerQuestion(botId: String, requestId: String, text: String) async throws {
        let epoch = generation
        var post = try request("v1", "mobile", "bots", botId, "answer")
        post.httpMethod = "POST"
        post.timeoutInterval = 20
        post.networkServiceType = .responsiveData
        post.setValue("application/json", forHTTPHeaderField: "Content-Type")
        post.httpBody = try JSONEncoder().encode(["requestId": requestId, "text": text])
        let (_, response) = try await snapshotSession.data(for: post)
        guard generation == epoch, !Task.isCancelled else { throw CancellationError() }
        switch (response as? HTTPURLResponse)?.statusCode {
        case 204: return
        case 409, 410: throw BotQuestionError.stale
        case 401: try validate(response)
        default: throw URLError(.badServerResponse)
        }
    }
}
